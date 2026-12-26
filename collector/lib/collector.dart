import 'dart:async';
import 'dart:io';

import 'adapters/claude.dart';
import 'analysis.dart';
import 'auth/tokens.dart';
import 'cache.dart';
import 'credential_pool_store.dart';
import 'demo.dart';
import 'drift.dart';
import 'local_hardware.dart';
import 'manual_quota.dart';
import 'models.dart';
import 'profiles.dart';
import 'provider_adapters.dart';
import 'provider_id_migration.dart';
import 'provider_read_gate.dart';
import 'runtime_audit.dart';
import 'util.dart';
import 'verification.dart';

export 'alerts.dart';
export 'cache.dart'
    show
        loadHistory,
        loadCachedSnapshots,
        loadBuckets,
        recentBurnByProvider,
        recentBurnStatsByProvider,
        recentBurnStatsByQuota;
export 'calibration.dart';
export 'catalog_audit.dart';
export 'decision.dart';
export 'fitr_evidence.dart';
export 'insights.dart';
export 'leases.dart';
export 'litellm_metrics.dart';
export 'local_hardware.dart';
export 'manual_quota.dart';
export 'model_catalog.dart';
export 'models.dart';
export 'palette.dart';
export 'plan_evidence.dart';
export 'profiles.dart';
export 'provider_adapters.dart';
export 'provider_filters.dart';
export 'provider_ids.dart';
export 'registry.dart';
export 'report.dart';
export 'routing_context.dart';
export 'runtime_audit.dart';
export 'schema_contracts.dart';
export 'simulation.dart';
export 'tls_policy.dart';
export 'top_refresh.dart';
export 'verification.dart';
export 'wait_handoff.dart';

/// Whether the one-time temp-file sweep has run this process.
bool _sweptTemp = false;

/// Hard deadline for one adapter's full collect, beyond its own per-request
/// HTTP timeouts. A hung provider (accepted TCP, no bytes; stacked retries)
/// degrades to a truthful timeout error for that provider instead of wedging
/// the whole fleet, the desktop refresh loop, and MCP snapshot calls.
const Duration kAdapterDeadline = Duration(seconds: 30);

final _activeAdapterCollections = <Future<void>>{};

Future<List<ProviderQuota>> _collectAdapter(
  ProviderAdapterRegistration entry,
) {
  final settled = Completer<void>();
  _activeAdapterCollections.add(settled.future);
  void finish() {
    _activeAdapterCollections.remove(settled.future);
    settled.complete();
  }

  // A deadline bounds publication, not the adapter's original lifetime. An
  // ungated adapter may still own a native credential-refresh guard afterward.
  final original = Future<List<ProviderQuota>>.sync(entry.collect);
  unawaited(original.then<void>(
    (_) => finish(),
    onError: (Object error, StackTrace stack) => finish(),
  ));
  return original;
}

/// Waits for original adapter futures in this isolate, including reads whose
/// caller already received a deadline result. Owners must stop new dispatch and
/// await their outer fleet before this barrier, then drain grant refreshes and
/// provider read gates. Payloads and errors remain with the original caller;
/// this tracks settlement.
Future<void> drainActiveAdapterCollections() async {
  while (_activeAdapterCollections.isNotEmpty) {
    await Future.wait(_activeAdapterCollections.toList());
  }
}

/// Waits for original adapters, grant-refresh transactions, and metadata read
/// gates in this isolate. Callers must stop new dispatch first. A late grant
/// rotation can still persist after its publication deadline; this barrier
/// keeps that work before the pooled HTTP client is closed or retired.
Future<void> settleOwnedCollectionWork() async {
  await drainActiveAdapterCollections();
  await TokenStore.drainActiveRefreshTransactions();
  await ProviderReadGate.drainActive();
}

class CollectedQuotaSnapshot {
  final List<ProviderQuota> providers;
  final RuntimeAccessReport runtimeAccess;

  const CollectedQuotaSnapshot({
    required this.providers,
    required this.runtimeAccess,
  });
}

const quotabotDriftRecoveryV1SchemaId = 'quotabot.drift-recovery.v1';

/// Result of one explicit, targeted live verification and drift-baseline
/// recovery attempt. It contains quota metadata only.
class ProviderDriftRecoveryReport {
  final int generatedAt;
  final String provider;
  final String displayName;
  final String account;
  final bool recovered;
  final String status;
  final String detail;
  final ProviderVerification? verification;
  final RuntimeAccessReport? runtimeAccess;

  const ProviderDriftRecoveryReport({
    required this.generatedAt,
    required this.provider,
    required this.displayName,
    required this.account,
    required this.recovered,
    required this.status,
    required this.detail,
    this.verification,
    this.runtimeAccess,
  });

  Map<String, dynamic> toJson() => {
        'schema': quotabotDriftRecoveryV1SchemaId,
        'generated_at': generatedAt,
        'provider': provider,
        'display_name': displayName,
        'account': account,
        'recovered': recovered,
        'status': status,
        'detail': detail,
        if (verification != null) 'verification': verification!.toJson(),
        if (runtimeAccess != null) 'runtime_access': runtimeAccess!.toJson(),
      };
}

ProviderDriftRecoveryReport _driftRecoveryFailure({
  required int generatedAt,
  required String provider,
  required String displayName,
  required String account,
  required String status,
  required String detail,
  ProviderVerification? verification,
  RuntimeAccessReport? runtimeAccess,
}) =>
    ProviderDriftRecoveryReport(
      generatedAt: generatedAt,
      provider: provider,
      displayName: displayName,
      account: account,
      recovered: false,
      status: status,
      detail: detail,
      verification: verification,
      runtimeAccess: runtimeAccess,
    );

ProviderQuota? _driftRecoveryBaseline(
  ProviderAdapterRegistration entry,
  String account,
) =>
    entry.accountScopedCache
        ? loadAccountSnapshotForAdmission(entry.id, account)
        : loadSnapshotForAdmission(entry.id);

/// Performs the only supported explicit drift-baseline recovery flow.
///
/// A recoverable exact baseline is required before any provider call. The
/// adapter is then invoked once under the ordinary collection deadline. One
/// exact provider/account row must pass the registered source contract, the
/// full targeted verification report, and the stricter cache trust boundary.
/// Only then may [recoverProviderDriftBaseline] replace that identity's local
/// baseline. No model endpoint is called by this flow.
Future<ProviderDriftRecoveryReport> verifyAndRecoverProviderDriftBaseline({
  required String provider,
  required String account,
  ProviderAdapterRegistration? registration,
  int? observedAt,
  int? observedAtMicros,
  Duration deadline = kAdapterDeadline,
}) async {
  await coordinateProviderIdCacheMigration();
  final resolved = providerAdapterById(provider);
  final entry = registration ?? resolved;
  final wallClockAtStart = nowEpoch();
  final inspectedAt = observedAt ?? wallClockAtStart;
  final observationTimeIsSafe = observedAt == null ||
      (observedAt >= wallClockAtStart - kQuotaEvidenceClockSkewSeconds &&
          observedAt <= wallClockAtStart + kQuotaEvidenceClockSkewSeconds);
  final cleanProvider = stripTerminalControl(provider.trim().toLowerCase());
  final targetProvider = entry?.id ??
      (cleanProvider.length <= 64
          ? cleanProvider
          : cleanProvider.substring(0, 64));
  final targetDisplayName = entry?.displayName ?? targetProvider;
  final accountIsSafe = account.trim().isNotEmpty &&
      account.length <= 512 &&
      stripTerminalControl(account) == account;
  final reportAccount = accountIsSafe ? account : 'invalid';
  if (!observationTimeIsSafe) {
    return _driftRecoveryFailure(
      generatedAt: wallClockAtStart,
      provider: targetProvider,
      displayName: targetDisplayName,
      account: reportAccount,
      status: 'invalid_live_evidence',
      detail: 'recovery observation time is outside the real-clock trust '
          'boundary',
    );
  }
  if (entry == null ||
      resolved == null ||
      resolved.id != entry.id ||
      !entry.cached ||
      entry.localRuntime ||
      !accountIsSafe ||
      deadline <= Duration.zero) {
    return _driftRecoveryFailure(
      generatedAt: inspectedAt,
      provider: targetProvider,
      displayName: targetDisplayName,
      account: reportAccount,
      status: 'unsupported_target',
      detail:
          'recovery requires one registered cached provider and exact account',
    );
  }

  final baseline = _driftRecoveryBaseline(entry, account);
  if (baseline == null ||
      baseline.provider != entry.id ||
      baseline.account != account) {
    return _driftRecoveryFailure(
      generatedAt: inspectedAt,
      provider: entry.id,
      displayName: entry.displayName,
      account: account,
      status: 'baseline_not_found',
      detail: 'no recoverable baseline exists for the exact provider account',
    );
  }
  if (!isLegacySuspectQuotaEvidence(baseline) &&
      attachProviderDriftObservation(baseline, now: inspectedAt).driftReason ==
          null) {
    return _driftRecoveryFailure(
      generatedAt: inspectedAt,
      provider: entry.id,
      displayName: entry.displayName,
      account: account,
      status: 'no_active_drift',
      detail: 'the exact provider account has no active drift quarantine',
    );
  }

  final generationMicros =
      observedAtMicros ?? DateTime.now().microsecondsSinceEpoch;
  RuntimeAccessReport attemptedRuntimeAccess(int generatedAt) =>
      buildRuntimeAccessReport(
        generatedAt: generatedAt,
        includeReads: true,
        includeNetwork: true,
        observedProviderIds: {entry.id},
        collectionExecuted: true,
      );
  late List<ProviderQuota> collected;
  try {
    collected = await _collectAdapter(entry).timeout(deadline);
  } on TimeoutException {
    final failedAt = observedAt ?? nowEpoch();
    return _driftRecoveryFailure(
      generatedAt: failedAt,
      provider: entry.id,
      displayName: entry.displayName,
      account: account,
      status: 'live_read_failed',
      detail: 'provider metadata read timed out before verification',
      runtimeAccess: attemptedRuntimeAccess(failedAt),
    );
  } catch (_) {
    final failedAt = observedAt ?? nowEpoch();
    return _driftRecoveryFailure(
      generatedAt: failedAt,
      provider: entry.id,
      displayName: entry.displayName,
      account: account,
      status: 'live_read_failed',
      detail: 'provider metadata read failed before verification',
      runtimeAccess: attemptedRuntimeAccess(failedAt),
    );
  }

  final verifiedAt = observedAt ?? nowEpoch();
  final runtimeAccess = attemptedRuntimeAccess(verifiedAt);
  final accountMatches = [
    for (final quota in collected)
      if (quota.account == account) quota,
  ];
  if (accountMatches.isEmpty) {
    return _driftRecoveryFailure(
      generatedAt: observedAt ?? nowEpoch(),
      provider: entry.id,
      displayName: entry.displayName,
      account: account,
      status: 'target_not_returned',
      detail: 'the live provider read did not return the exact account',
      runtimeAccess: runtimeAccess,
    );
  }
  if (accountMatches.length != 1) {
    return _driftRecoveryFailure(
      generatedAt: observedAt ?? nowEpoch(),
      provider: entry.id,
      displayName: entry.displayName,
      account: account,
      status: 'ambiguous_live_read',
      detail:
          'the live provider read returned the exact account more than once',
      runtimeAccess: runtimeAccess,
    );
  }

  final rawFresh = flagStalePassiveRolloverEvidence(
    accountMatches.single,
    verifiedAt,
  );
  final fresh = sanitizeProviderQuota(rawFresh);
  final verificationReport = buildVerificationReport(
    [fresh],
    verifiedAt,
    os: Platform.operatingSystem,
    filtered: true,
    requireLive: true,
    registry: [entry],
    runtimeAccess: runtimeAccess,
  );
  final verification = verificationReport.providers.single;
  final sourceViolation = registeredSourceClassViolation(
    rawFresh,
    entry,
    allowManual: false,
  );
  if (rawFresh.provider != entry.id ||
      rawFresh.account != account ||
      sourceViolation != null ||
      !isTrustedQuotaEvidenceAt(rawFresh, verifiedAt) ||
      !isTrustedQuotaEvidenceAt(fresh, verifiedAt) ||
      !verificationReport.passed ||
      !verification.liveReadSucceeded) {
    return _driftRecoveryFailure(
      generatedAt: verifiedAt,
      provider: entry.id,
      displayName: entry.displayName,
      account: account,
      status: 'live_verification_failed',
      detail: 'fresh provider evidence did not pass every recovery gate',
      verification: verification,
      runtimeAccess: runtimeAccess,
    );
  }

  final recovery = recoverProviderDriftBaseline(
    fresh,
    observedAt: verifiedAt,
    observedAtMicros: generationMicros,
  );
  if (!recovery.recovered) {
    return _driftRecoveryFailure(
      generatedAt: verifiedAt,
      provider: entry.id,
      displayName: entry.displayName,
      account: account,
      status: recovery.status,
      detail: recovery.detail,
      verification: verification,
      runtimeAccess: runtimeAccess,
    );
  }
  return ProviderDriftRecoveryReport(
    generatedAt: verifiedAt,
    provider: entry.id,
    displayName: entry.displayName,
    account: account,
    recovered: true,
    status: recovery.status,
    detail: recovery.detail,
    verification: verification,
    runtimeAccess: runtimeAccess,
  );
}

/// A single fail-soft error quota for [entry], shaped like a real read so
/// verify, routing, and display treat it consistently. Used for both a deadline
/// timeout and an unexpected throw in a provider's pipeline.
ProviderQuota _adapterErrorQuota(
  ProviderAdapterRegistration entry,
  String error,
) =>
    ProviderQuota(
      provider: entry.id,
      displayName: entry.displayName,
      account: 'unknown',
      asOf: nowEpoch(),
      ok: false,
      error: error,
      kind: entry.adapterClass.quotaKind,
      sourceClass: entry.sourceClasses.first,
    );

Future<List<ProviderQuota>> _listWithDeadline(
  ProviderAdapterRegistration entry,
) =>
    _collectAdapter(entry).timeout(
      kAdapterDeadline,
      onTimeout: () => [
        _adapterErrorQuota(
          entry,
          'timed out after ${kAdapterDeadline.inSeconds}s',
        ),
      ],
    );

/// Reports one provider adapter settling during a fleet collection, so a caller
/// can render live progress instead of a blank wait. [ok] is whether the adapter
/// produced at least one usable row; a false value still counts as done.
typedef CollectProgress = void Function(
  String providerId,
  String displayName,
  bool ok,
);

/// Runs every provider adapter concurrently and returns their snapshots.
/// Shared by the CLI (bin/collect.dart) and the desktop app. Adapters overlap
/// I/O on one worker isolate, including multi-account live reads inside a
/// provider. This is a metadata fleet poll, not a CPU-parallel compute job.
/// [onProviderDone] fires once per adapter as it settles, in completion order,
/// so an interactive caller can show which providers are in and which are still
/// outstanding.
Future<List<ProviderQuota>> collectAll({CollectProgress? onProviderDone}) =>
    _collectAllProviders(onProviderDone: onProviderDone);

/// Runs a normal collection and also returns the audited runtime access surface
/// for the adapters that were invoked. The access records intentionally come
/// from the same static map as `quotabot explain`; the observation is which
/// adapters participated in this run.
Future<CollectedQuotaSnapshot> collectAllWithRuntimeAccess({
  Set<String>? adapterProviderIds,
  List<ProviderAdapterRegistration> registry = kProviderAdapterRegistry,
  CollectProgress? onProviderDone,
}) async {
  final selectedRegistry = _selectedAdapterRegistry(
    registry,
    adapterProviderIds,
  );
  if (Platform.environment['QUOTABOT_DEMO'] == '1') {
    final asOf = nowEpoch();
    final providers = demoProviders(asOf);
    final selectedIds = {
      for (final entry in selectedRegistry) entry.id,
    };
    return CollectedQuotaSnapshot(
      providers: adapterProviderIds == null
          ? providers
          : providers
              .where(
                (provider) => selectedIds.contains(provider.provider),
              )
              .toList(),
      runtimeAccess: buildRuntimeAccessReport(
        generatedAt: asOf,
        includeReads: true,
        includeNetwork: true,
        providers: const [],
      ),
    );
  }
  final results = await _collectAllProviders(
    skipDemoCheck: true,
    adapterProviderIds: adapterProviderIds,
    registry: registry,
    onProviderDone: onProviderDone,
  );
  return CollectedQuotaSnapshot(
    providers: results,
    runtimeAccess: buildRuntimeAccessReport(
      generatedAt: nowEpoch(),
      includeReads: true,
      includeNetwork: true,
      observedProviderIds: {
        for (final entry in selectedRegistry) entry.id,
      },
      collectionExecuted: true,
    ),
  );
}

/// Progress snapshot captured from an active [startIncrementalCollection].
class CollectionSnapshotProgress {
  final List<ProviderQuota> partialProviders;
  final List<String> refreshingProviders;

  const CollectionSnapshotProgress({
    required this.partialProviders,
    required this.refreshingProviders,
  });
}

/// Handle to an incremental fleet collection that lets bounded callers inspect
/// adapters settled so far without starting duplicate collection work.
class IncrementalQuotaCollection {
  final Future<List<ProviderQuota>> future;
  final CollectionSnapshotProgress Function() currentProgress;

  const IncrementalQuotaCollection({
    required this.future,
    required this.currentProgress,
  });
}

bool _needsLocalHardware(ProviderQuota quota) =>
    retainCollectedProviderQuota(quota) &&
    quota.isLocal &&
    quota.ok &&
    quota.models.any((model) => !model.hasLocalExecutionVeto);

Future<LocalHardwareInfo?> _readLocalHardwareSafe() async {
  try {
    return await readLocalHardware();
  } catch (_) {
    // Hardware fit is advisory. A failed metadata probe must never hide an
    // otherwise healthy local runtime or delay normal routing.
    return null;
  }
}

List<ProviderQuota> _finalizeCollectedProviders(
  Iterable<ProviderQuota> raw, {
  LocalHardwareInfo? hardware,
}) {
  // A local runtime that is not running is not ok; drop it so users who do not
  // run one never see an empty card. Cloud providers stay even when empty.
  // Every snapshot is sanitized last, so no provider-sourced string can carry
  // terminal control bytes to any display surface.
  final retained = raw.where(retainCollectedProviderQuota).toList();
  final sanitized = [
    for (final quota in retained)
      sanitizeProviderQuota(
        hardware != null &&
                quota.isLocal &&
                quota.models.any((model) => !model.hasLocalExecutionVeto)
            ? quota.withLocalHardware(
                hardware,
                detailLines: _localHardwareDetails(hardware),
              )
            : quota,
      ),
  ];
  return coalesceSupplementalManualQuotas(sanitized);
}

/// Starts one concurrent fleet collection while reporting settled adapters and
/// remaining adapter ids to [currentProgress]. Analytics are recorded only
/// once when the complete collection settles.
IncrementalQuotaCollection startIncrementalCollection({
  bool skipDemoCheck = false,
  Set<String>? adapterProviderIds,
  List<ProviderAdapterRegistration> registry = kProviderAdapterRegistry,
  CollectProgress? onProviderDone,
}) {
  final selectedRegistry = _selectedAdapterRegistry(
    registry,
    adapterProviderIds,
  );
  // Demo mode: synthetic data for previews and screenshots. Returns before any
  // adapter call or analytics write, so it touches no account and no history.
  if (!skipDemoCheck && Platform.environment['QUOTABOT_DEMO'] == '1') {
    final providers = demoProviders(nowEpoch());
    final selectedIds = {
      for (final entry in selectedRegistry) entry.id,
    };
    final filtered = List<ProviderQuota>.unmodifiable(
      adapterProviderIds == null
          ? providers
          : providers
              .where(
                (provider) => selectedIds.contains(provider.provider),
              )
              .toList(),
    );
    return IncrementalQuotaCollection(
      future: Future.value(filtered),
      currentProgress: () => CollectionSnapshotProgress(
        partialProviders: filtered,
        refreshingProviders: const [],
      ),
    );
  }

  final pendingIds = {for (final entry in selectedRegistry) entry.id};
  final settledByProvider = <String, List<ProviderQuota>>{};
  List<ProviderQuota>? manual;
  LocalHardwareInfo? resolvedHardware;
  Future<LocalHardwareInfo?>? hardwareFuture;

  Future<LocalHardwareInfo?> startHardwareProbeIfNeeded() {
    return hardwareFuture ??= _readLocalHardwareSafe().then((info) {
      resolvedHardware = info;
      return info;
    });
  }

  CollectionSnapshotProgress currentProgress() {
    final refreshing = pendingIds.toList()..sort();
    if (settledByProvider.isEmpty) {
      return CollectionSnapshotProgress(
        partialProviders: const [],
        refreshingProviders: List<String>.unmodifiable(refreshing),
      );
    }
    final partialRaw = <ProviderQuota>[
      for (final entry in selectedRegistry) ...?settledByProvider[entry.id],
      ...?manual,
    ];
    return CollectionSnapshotProgress(
      partialProviders: List<ProviderQuota>.unmodifiable(
        _finalizeCollectedProviders(partialRaw, hardware: resolvedHardware),
      ),
      refreshingProviders: List<String>.unmodifiable(refreshing),
    );
  }

  Future<List<ProviderQuota>> run() async {
    await coordinateProviderIdCacheMigration();
    if (!_sweptTemp) {
      _sweptTemp = true;
      sweepStaleTempFiles(); // once per process, clear any crash leftovers
    }
    manual = loadManualProviderQuotas();
    final collected = await Future.wait([
      for (final entry in selectedRegistry)
        _collectRegistered(entry).then((group) {
          settledByProvider[entry.id] = group;
          pendingIds.remove(entry.id);
          if (group.any(_needsLocalHardware)) {
            unawaited(startHardwareProbeIfNeeded());
          }
          if (onProviderDone != null) {
            onProviderDone(
              entry.id,
              entry.displayName,
              group.any((quota) => quota.ok),
            );
          }
          return group;
        }),
    ]);
    final raw = <ProviderQuota>[
      for (final group in collected) ...group,
      ...?manual,
    ];
    if (hardwareFuture == null && raw.any(_needsLocalHardware)) {
      unawaited(startHardwareProbeIfNeeded());
    }
    final hardware = hardwareFuture == null ? null : await hardwareFuture;
    final results = _finalizeCollectedProviders(raw, hardware: hardware);
    _recordAnalytics(
        results.where((q) => q.sharedFromCaptureAt == null).toList());
    return results;
  }

  return IncrementalQuotaCollection(
    future: run(),
    currentProgress: currentProgress,
  );
}

Future<List<ProviderQuota>> _collectAllProviders({
  bool skipDemoCheck = false,
  Set<String>? adapterProviderIds,
  List<ProviderAdapterRegistration> registry = kProviderAdapterRegistry,
  CollectProgress? onProviderDone,
}) =>
    startIncrementalCollection(
      skipDemoCheck: skipDemoCheck,
      adapterProviderIds: adapterProviderIds,
      registry: registry,
      onProviderDone: onProviderDone,
    ).future;

/// Coalesces one valid self-reported manual row into one exact, specific
/// built-in subscription identity. The built-in row remains primary, so provider
/// windows, status, errors, availability, routing, and analytics are unchanged.
/// The manual values remain structured supplemental provenance for display and
/// JSON consumers. Placeholder labels, ambiguous duplicates, and local-runtime
/// collisions remain separate so verification can report them instead of
/// hiding a producer bug.
List<ProviderQuota> coalesceSupplementalManualQuotas(
  List<ProviderQuota> providers,
) {
  String exactIdentity(ProviderQuota quota) =>
      '${quota.provider}\u0000${quota.account}';

  final builtInIndices = <String, List<int>>{};
  final manualIndices = <String, List<int>>{};
  for (var i = 0; i < providers.length; i++) {
    final quota = providers[i];
    if (!hasSpecificQuotaAccount(quota.account)) continue;
    final key = exactIdentity(quota);
    if (quota.isManual &&
        quota.sourceClass == ProviderSourceClass.manual &&
        quota.sourceClassViolation == null &&
        quota.displayName.trim().isNotEmpty &&
        quota.windows.isNotEmpty &&
        quota.asOf >= 0) {
      manualIndices.putIfAbsent(key, () => <int>[]).add(i);
    } else if (!quota.isManual &&
        !quota.isLocal &&
        quota.sourceClassViolation == null) {
      builtInIndices.putIfAbsent(key, () => <int>[]).add(i);
    }
  }

  final replacements = <int, ProviderQuota>{};
  final removed = <int>{};
  for (final entry in manualIndices.entries) {
    final primary = builtInIndices[entry.key];
    if (entry.value.length != 1 || primary?.length != 1) continue;
    final manual = providers[entry.value.single];
    final primaryIndex = primary!.single;
    replacements[primaryIndex] =
        providers[primaryIndex].withSupplementalManualQuota(
      SupplementalManualQuota(
        displayName: manual.displayName,
        plan: manual.plan,
        asOf: manual.asOf,
        windows: manual.windows,
      ),
    );
    removed.add(entry.value.single);
  }

  return [
    for (var i = 0; i < providers.length; i++)
      if (!removed.contains(i)) replacements[i] ?? providers[i],
  ];
}

List<ProviderAdapterRegistration> _selectedAdapterRegistry(
  List<ProviderAdapterRegistration> registry,
  Set<String>? adapterProviderIds,
) {
  if (adapterProviderIds == null) return List.of(registry);
  final selected = adapterProviderIds
      .map((provider) => normalizeProviderId(provider))
      .nonNulls
      .toSet();
  return [
    for (final entry in registry)
      if (selected.contains(entry.id)) entry,
  ];
}

/// The host hardware facts as separate lines.
///
/// These are independent observations - system memory, adapter memory, adapter
/// name, utilization - and joining them into one sentence produced a string no
/// surface could render whole, so each one stands on its own row.
List<String> _localHardwareDetails(LocalHardwareInfo hardware) {
  final parts = <String>[];
  final systemTotal = hardware.systemMemoryTotalBytes;
  final systemAvailable = hardware.systemMemoryAvailableBytes;
  if (systemTotal != null) {
    parts.add(systemAvailable == null
        ? 'Local host RAM ${formatCompactBytes(systemTotal)} total'
        : 'Local host RAM '
            '${formatCompactBytes(systemTotal - systemAvailable)} of '
            '${formatCompactBytes(systemTotal)} used '
            '(${_usedPercent(systemTotal, systemAvailable)}%)');
  }
  final gpuName = hardware.gpuName?.trim();
  final gpuTotal = hardware.gpuMemoryTotalBytes;
  final gpuAvailable = hardware.gpuMemoryAvailableBytes;
  final gpuUtilization = hardware.gpuUtilizationPercent;
  if (gpuName != null && gpuName.isNotEmpty) {
    if (gpuTotal != null) {
      parts.add(gpuAvailable == null
          ? 'Local host GPU $gpuName . ${formatCompactBytes(gpuTotal)} memory'
          : 'Local host VRAM '
              '${formatCompactBytes(gpuTotal - gpuAvailable)} of '
              '${formatCompactBytes(gpuTotal)} used '
              '(${_usedPercent(gpuTotal, gpuAvailable)}%) . $gpuName');
    } else {
      parts.add('Local host GPU $gpuName');
    }
  } else if (gpuTotal != null) {
    parts.add(gpuAvailable == null
        ? 'Local host GPU memory ${formatCompactBytes(gpuTotal)} total'
        : 'Local host VRAM '
            '${formatCompactBytes(gpuTotal - gpuAvailable)} of '
            '${formatCompactBytes(gpuTotal)} used '
            '(${_usedPercent(gpuTotal, gpuAvailable)}%)');
  }
  if (gpuUtilization != null) {
    parts.add('Local host GPU utilization $gpuUtilization%');
  }
  return parts;
}

int _usedPercent(int total, int available) =>
    (((total - available) * 100) / total).round().clamp(0, 100).toInt();

/// Folds the current binding headroom of each live subscription into the
/// long-term analytics buckets. Local runtimes are skipped (their headroom is a
/// constant), and so are providers with no usable windows.
void _recordAnalytics(List<ProviderQuota> results) {
  final now = nowEpoch();
  final seen = <String>{};
  for (final q in results) {
    if (q.isLocal || !isTrustedQuotaEvidenceAt(q, now)) continue;
    if (q.isManual) continue;
    if (!seen.add(quotaIdentityKeyFor(q))) continue;
    final h = providerHeadroom(q, now);
    if (h != null) {
      recordHeadroomSample(q.provider, h, now, account: q.account);
    }
  }
}

Future<List<ProviderQuota>> _collectRegistered(
  ProviderAdapterRegistration entry,
) async {
  try {
    // This generation identifies when collection began, not when a provider
    // eventually returned. Otherwise an earlier slow request can finish after a
    // later fast request and overwrite the genuinely newer observation.
    final evidenceGenerationMicros = DateTime.now().microsecondsSinceEpoch;
    final now = nowEpoch();
    final collected = await _listWithDeadline(entry);
    final results = <ProviderQuota>[];
    for (final q in collected) {
      // Passive-local reads whose window predates its own reset are stale, not a
      // fresh full balance; mark them so before admission, so the fabricated
      // rolled-over headroom never enters the trusted cache or routing.
      results.add(
        admitRegisteredProviderObservation(
          entry,
          flagStalePassiveRolloverEvidence(q, now),
          evidenceGenerationMicros: evidenceGenerationMicros,
        ),
      );
    }
    if (entry.accountScopedCache) {
      final currentAccounts = Set<String>.of(entry.currentAccounts!());
      if (entry.id == ClaudeAdapter.id) {
        final credentials = ClaudeAdapter.currentCredentialGenerations();
        final associations = CredentialPoolStore(ClaudeAdapter.id);
        for (final quota in results) {
          if (!isTrustedQuotaEvidenceAt(quota, now) ||
              !credentials.contains(quota.account)) {
            continue;
          }
          // A successful usage read without a current profile stays keyed to
          // its exact credential. Its prior pool may aid a future failed read,
          // but adding that stale alias now would duplicate this same account.
          final alias = associations.lookup(quota.account)?.pool;
          if (alias != null) currentAccounts.remove(alias);
        }
      }
      results.addAll(currentAccountFallbacks(
        liveResults: results,
        cachedSnapshots: loadAccountSnapshots(entry.id),
        currentAccounts: currentAccounts,
      ));
    }
    return results;
  } catch (_) {
    // Per-provider isolation: an unexpected throw anywhere in this provider's
    // collect, admission, or account-fallback pipeline must not fail the whole
    // Future.wait fleet read. Adapters already return error quotas rather than
    // throwing, so this is defense in depth against a future regression.
    return [_adapterErrorQuota(entry, 'read failed')];
  }
}

/// Applies one adapter registration's identity and provenance contract before
/// evidence can touch cache, history, analytics, or routing.
///
/// An adapter that emits another provider id is represented under the expected
/// registration identity. This makes the failure visible without allowing the
/// untrusted id to read or poison an unrelated provider's cache.
ProviderQuota admitRegisteredProviderObservation(
  ProviderAdapterRegistration entry,
  ProviderQuota quota, {
  required int evidenceGenerationMicros,
  int? observedAt,
}) {
  final violation = registeredSourceClassViolation(
    quota,
    entry,
    allowManual: false,
  );
  final rejectionReason =
      violation == null ? null : 'invalid provider source class: $violation';
  final evidence = quota.provider == entry.id
      ? quota
      : _expectedAdapterIdentityFailure(entry, quota, observedAt ?? nowEpoch());
  if (entry.cached) {
    if (rejectionReason == null &&
        quota.sharedFromCaptureAt == quota.asOf &&
        isTrustedQuotaEvidenceAt(quota, observedAt ?? nowEpoch())) {
      return quota;
    }
    return _cacheResult(
      evidence,
      evidenceGenerationMicros: evidenceGenerationMicros,
      rejectionReason: rejectionReason,
      observedAt: observedAt,
    );
  }
  if (rejectionReason == null) return evidence;
  return quarantineUnusableQuotaEvidence(
    evidence,
    rejectionReason,
    observedAt ?? nowEpoch(),
  );
}

ProviderQuota _expectedAdapterIdentityFailure(
  ProviderAdapterRegistration entry,
  ProviderQuota emitted,
  int observedAt,
) {
  final account = entry.accountScopedCache &&
          entry.currentAccounts!().contains(emitted.account)
      ? emitted.account
      : 'unknown';
  return ProviderQuota(
    provider: entry.id,
    displayName: entry.displayName,
    account: account,
    asOf: emitted.asOf > 0 ? emitted.asOf : observedAt,
    ok: false,
    error: 'adapter returned a noncanonical provider identity',
    kind: entry.adapterClass.quotaKind,
    sourceClass: entry.sourceClasses.first,
  );
}

ProviderQuota _cacheResult(
  ProviderQuota result, {
  required int evidenceGenerationMicros,
  String? rejectionReason,
  int? observedAt,
}) {
  if (rejectionReason != null ||
      isTrustedQuotaEvidence(result) ||
      unusableQuotaEvidenceDriftReason(result) != null) {
    // Only admitted fresh evidence may replace last-known-good cache or enter
    // burn history. A drifted read returns the prior trusted snapshot stale and
    // records its diagnostic separately without storing rejected quota values.
    return admitAndCacheQuotaEvidence(
      result,
      observedAt: observedAt ?? nowEpoch(),
      observedAtMicros: evidenceGenerationMicros,
      rejectionReason: rejectionReason,
    );
  }
  // Read failed, returned no windows, or supplied already-stale/untrusted
  // evidence. Serve only a trusted last-known snapshot when one exists.
  final cached = _loadCachedSnapshot(result);
  if (cached != null && cached.hasWindows) {
    final entry = providerAdapterById(result.provider);
    if (entry?.accountScopedCache == true &&
        !entry!.currentAccounts!().contains(cached.account)) {
      return result;
    }
    final withDrift = attachProviderDriftObservation(cached);
    if (withDrift.driftReason != null) return withDrift;
    return cached.asStale(result.error ?? 'cached', metadataFrom: result);
  }
  final legacy = _loadCachedAdmissionBaseline(result);
  if (legacy != null && isLegacySuspectQuotaEvidence(legacy)) {
    final entry = providerAdapterById(result.provider);
    if (entry?.accountScopedCache == true &&
        !entry!.currentAccounts!().contains(legacy.account)) {
      return result;
    }
    return quarantineLegacyQuotaEvidence(
      legacy,
      observedAt: nowEpoch(),
      metadataFrom: result,
    );
  }
  return result;
}

/// Keeps actionable provenance failures visible while hiding ordinary offline
/// local runtimes and uninstalled tools from the product surface.
bool retainCollectedProviderQuota(ProviderQuota quota) {
  if (quota.status == 'undetected') return false;
  return !quota.isLocal || quota.ok || quota.sourceClassViolation != null;
}

/// Loads the last-known snapshot for [result]'s provider and account.
/// Account-scoped providers are loaded by account rather than from the generic
/// provider file, because one machine can hold several provider logins. A
/// generic identity ('default' and friends) is served from the plain provider
/// file by [loadAccountSnapshot] itself, mirroring where the write side
/// stores it.
ProviderQuota? _loadCachedSnapshot(ProviderQuota result) =>
    providerAdapterById(result.provider)?.accountScopedCache == true
        ? loadAccountSnapshot(result.provider, result.account)
        : loadSnapshot(result.provider);

/// Admission-only loader that preserves legacy suspect cache as a quarantine
/// baseline. Its windows never escape [_cacheResult] as usable evidence.
ProviderQuota? _loadCachedAdmissionBaseline(ProviderQuota result) =>
    providerAdapterById(result.provider)?.accountScopedCache == true
        ? loadAccountSnapshotForAdmission(result.provider, result.account)
        : loadSnapshotForAdmission(result.provider);
