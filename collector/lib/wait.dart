import 'dart:math' as math;

import 'alerts.dart';
import 'analysis.dart';
import 'decision.dart';
import 'models.dart';
import 'profiles.dart';
import 'provider_adapters.dart';
import 'routing_context.dart';
import 'schema_contracts.dart';
import 'util.dart';

/// Maximum bounded duration accepted by `quotabot wait --deadline` (7 days).
const int kMaxWaitDeadlineSeconds = 7 * 86400;

/// Default wait deadline when the caller omits `--deadline` (30 minutes).
const int kDefaultWaitDeadlineSeconds = 30 * 60;

/// Outcome of `quotabot wait`: `restored` exits 0; `deadlineExceeded` and
/// `unconfirmed` both exit 69 (unavailable) while distinguishing why the wait
/// stopped.
enum QuotaWaitStatus {
  restored('restored'),
  deadlineExceeded('deadline_exceeded'),
  unconfirmed('unconfirmed');

  final String wireName;

  const QuotaWaitStatus(this.wireName);
}

/// Optional best current alternative route when waiting did not restore the
/// requested provider.
class QuotaWaitAlternativeRoute {
  final String provider;
  final String account;
  final ProviderSourceClass sourceClass;
  final double? freePercent;
  final bool openPool;
  final bool isLocal;
  final String reason;

  const QuotaWaitAlternativeRoute({
    required this.provider,
    required this.account,
    required this.sourceClass,
    required this.freePercent,
    required this.openPool,
    required this.isLocal,
    required this.reason,
  });

  Map<String, dynamic> toJson() => {
        'provider': provider,
        'account': account,
        'source_class': sourceClass.wireName,
        if (freePercent != null)
          'free_percent': double.parse(freePercent!.toStringAsFixed(1)),
        if (openPool) 'open_pool': true,
        'is_local': isLocal,
        'reason': reason,
      };
}

/// Typed result of a bounded quota wait (`quotabot.wait.v1`).
class QuotaWaitResult {
  final QuotaWaitStatus status;
  final String provider;
  final String? account;
  final ProviderSourceClass? sourceClass;
  final int asOf;
  final int? capturedAt;
  final String? window;
  final double? freePercent;
  final double minFreePercent;
  final int waitedSeconds;
  final String? reason;
  final QuotaWaitAlternativeRoute? alternativeRoute;

  const QuotaWaitResult({
    required this.status,
    required this.provider,
    required this.account,
    required this.sourceClass,
    required this.asOf,
    required this.capturedAt,
    required this.window,
    required this.freePercent,
    required this.minFreePercent,
    required this.waitedSeconds,
    this.reason,
    this.alternativeRoute,
  });

  bool get restored => status == QuotaWaitStatus.restored;

  Map<String, dynamic> toJson() => {
        'schema': quotabotWaitV1SchemaId,
        'status': status.wireName,
        'provider': provider,
        if (account != null) 'account': account,
        if (sourceClass != null) 'source_class': sourceClass!.wireName,
        'as_of': asOf,
        if (capturedAt != null) 'captured_at': capturedAt,
        if (window != null) 'window': window,
        if (freePercent != null)
          'free_percent': double.parse(freePercent!.toStringAsFixed(1)),
        'min_free_percent': double.parse(minFreePercent.toStringAsFixed(1)),
        'waited_seconds': waitedSeconds,
        if (reason != null) 'reason': reason,
        if (alternativeRoute != null)
          'alternative_route': alternativeRoute!.toJson(),
      };
}

/// Exception thrown for caller usage errors (`exitCode == 64`).
class QuotaWaitUsageError implements Exception {
  final String message;

  const QuotaWaitUsageError(this.message);
}

/// Parses a duration such as `30`, `45s`, `15m`, `2h`, or `1d` into bounded
/// seconds in `[1, kMaxWaitDeadlineSeconds]`, or returns null when invalid.
int? parseWaitDuration(String raw) {
  final trimmed = raw.trim();
  final match = RegExp(r'^([0-9]+)([smhdSMHD]?)$').firstMatch(trimmed);
  if (match == null) return null;
  final amount = int.tryParse(match.group(1)!);
  if (amount == null || amount <= 0) return null;
  final multiplier = switch (match.group(2)!.toLowerCase()) {
    '' || 's' => 1,
    'm' => 60,
    'h' => 3600,
    'd' => 86400,
    _ => 0,
  };
  if (multiplier <= 0 || amount > kMaxWaitDeadlineSeconds ~/ multiplier) {
    return null;
  }
  return amount * multiplier;
}

ProviderAdapterRegistration? _adapterForWaitName(String raw) {
  final byId = providerAdapterById(raw);
  if (byId != null) return byId;
  final normalized = raw.trim().toLowerCase();
  for (final entry in kProviderAdapterRegistry) {
    if (entry.displayName.toLowerCase() == normalized) return entry;
  }
  return null;
}

QuotaWaitAlternativeRoute? _alternativeRouteFrom(
  List<ProviderQuota> snapshot,
  int now, {
  required String excludeProvider,
  String? excludeAccount,
  List<String> preferenceOrder = const [],
  RouteSuggestion Function(List<ProviderQuota> snapshot, int now)?
      suggestAlternative,
}) {
  final suggestion = suggestAlternative != null
      ? suggestAlternative(snapshot, now)
      : decide(
          snapshot,
          now,
          context: providerRouteDecisionContext(
            snapshot,
            now,
            preferenceOrder: preferenceOrder,
          ),
        ).route;
  final rec = suggestion.recommended;
  if (rec == null || !rec.available) return null;
  if (rec.provider == excludeProvider &&
      (excludeAccount == null || rec.account == excludeAccount)) {
    return null;
  }
  return QuotaWaitAlternativeRoute(
    provider: rec.provider,
    account: rec.account,
    sourceClass: rec.sourceClass,
    freePercent: rec.headroom,
    openPool: rec.bindingPool == 'model_budget',
    isLocal: rec.isLocal,
    reason: suggestion.reason,
  );
}

/// Polls on the adaptive cooldown-aware cadence until fresh trusted evidence
/// confirms capacity >= [minFreePercent] for [providerQuery], the bounded
/// [deadlineSeconds] elapses, or an unconfirmable non-live source is seen.
Future<QuotaWaitResult> runQuotaWait({
  required String providerQuery,
  String? account,
  double minFreePercent = kAlertRedBelow,
  int deadlineSeconds = kDefaultWaitDeadlineSeconds,
  int? fixedIntervalSeconds,
  required Future<List<ProviderQuota>> Function() readSnapshot,
  int Function()? clock,
  Future<void> Function(Duration)? waitForNextPoll,
  int Function()? jitterSeconds,
  bool Function()? shouldCancel,
  Set<String> Function()? providersWithUsageCooldowns,
  List<String> preferenceOrder = const [],
  List<String> knownProviderNames = const [],
  RouteSuggestion Function(List<ProviderQuota> snapshot, int now)?
      suggestAlternative,
}) async {
  if (providerQuery.trim().isEmpty ||
      providerQuery.length > 128 ||
      stripTerminalControl(providerQuery) != providerQuery) {
    throw const QuotaWaitUsageError('wait requires a safe provider name');
  }
  if (account != null &&
      (account.trim().isEmpty ||
          account.length > 512 ||
          stripTerminalControl(account) != account)) {
    throw const QuotaWaitUsageError(
      '--account requires a non-empty bounded account identity',
    );
  }
  if (!minFreePercent.isFinite || minFreePercent < 0 || minFreePercent > 100) {
    throw const QuotaWaitUsageError('--min-free must be between 0 and 100');
  }
  if (deadlineSeconds < 1 || deadlineSeconds > kMaxWaitDeadlineSeconds) {
    throw const QuotaWaitUsageError(
      '--deadline must be between 1s and 7d',
    );
  }
  if (fixedIntervalSeconds != null &&
      (fixedIntervalSeconds < 2 || fixedIntervalSeconds > 86400)) {
    throw const QuotaWaitUsageError('--interval must be between 2 and 86400');
  }

  final nowFn = clock ?? nowEpoch;
  final delayFn = waitForNextPoll ?? Future<void>.delayed;
  final randomJitter = math.Random.secure();
  final jitterFn = jitterSeconds ?? () => randomJitter.nextInt(4);

  final targetAdapter = _adapterForWaitName(providerQuery);
  if (targetAdapter != null && targetAdapter.localRuntime) {
    throw QuotaWaitUsageError(
      'local runtime "${targetAdapter.displayName}" has no quota reset to wait for',
    );
  }

  final rawKey = providerQuery.trim().toLowerCase();
  final key = targetAdapter?.id ?? normalizeProviderId(providerQuery) ?? rawKey;
  final startEpoch = nowFn();

  bool matchesTarget(ProviderQuota row) {
    if (targetAdapter != null) return row.provider == targetAdapter.id;
    return row.provider == key || row.displayName.toLowerCase() == rawKey;
  }

  while (true) {
    final snapshot = await readSnapshot();
    final pollNow = nowFn();
    final waited = math.max(0, pollNow - startEpoch);
    var matches = snapshot.where(matchesTarget).toList();

    if (matches.isEmpty) {
      if (targetAdapter == null) {
        final known = {
          ...knownProviderNames,
          for (final entry in kProviderAdapterRegistry) entry.id,
          for (final row in snapshot) row.provider,
        }.toList()
          ..sort();
        throw QuotaWaitUsageError(
          'no provider named "$providerQuery" (known: ${known.join(', ')})',
        );
      }
      if (pollNow - startEpoch >= deadlineSeconds ||
          shouldCancel?.call() == true) {
        return QuotaWaitResult(
          status: QuotaWaitStatus.deadlineExceeded,
          provider: key,
          account: account,
          sourceClass: null,
          asOf: pollNow,
          capturedAt: null,
          window: null,
          freePercent: null,
          minFreePercent: minFreePercent,
          waitedSeconds: waited,
          reason: shouldCancel?.call() == true
              ? 'interrupted'
              : 'provider_not_returned',
          alternativeRoute: _alternativeRouteFrom(
            snapshot,
            pollNow,
            excludeProvider: key,
            excludeAccount: account,
            preferenceOrder: preferenceOrder,
            suggestAlternative: suggestAlternative,
          ),
        );
      }
    } else {
      if (account == null) {
        final distinctAccounts = matches.map((m) => m.account).toSet();
        if (distinctAccounts.length > 1) {
          throw QuotaWaitUsageError(
            'provider "$key" has multiple accounts; pass --account=EXACT to wait on one',
          );
        }
      } else {
        matches = matches.where((m) => m.account == account).toList();
        if (matches.isEmpty) {
          throw QuotaWaitUsageError(
            'no account "$account" for provider "$key" in the current view',
          );
        }
      }

      final q = matches.first;
      if (q.isLocal) {
        throw QuotaWaitUsageError(
          'local runtime "${q.displayName}" has no quota reset to wait for',
        );
      }
      if (q.isManual ||
          q.perMachine ||
          q.sourceClass == ProviderSourceClass.passiveLocalEvidence ||
          q.sourceClass == ProviderSourceClass.statusOnly) {
        return QuotaWaitResult(
          status: QuotaWaitStatus.unconfirmed,
          provider: q.provider,
          account: q.account,
          sourceClass: q.sourceClass,
          asOf: pollNow,
          capturedAt: q.asOf > 0 ? q.asOf : null,
          window: bindingWindow(q, pollNow)?.label,
          freePercent: providerHeadroom(q, pollNow),
          minFreePercent: minFreePercent,
          waitedSeconds: waited,
          reason: q.isManual
              ? 'manual_source_unconfirmed'
              : q.perMachine
                  ? 'per_machine_unconfirmed'
                  : 'non_authoritative_source',
          alternativeRoute: _alternativeRouteFrom(
            snapshot,
            pollNow,
            excludeProvider: q.provider,
            excludeAccount: q.account,
            preferenceOrder: preferenceOrder,
            suggestAlternative: suggestAlternative,
          ),
        );
      }

      if (isCapacityRestored(
        q,
        pollNow,
        minFreePercent: minFreePercent,
      )) {
        final bw = bindingWindow(q, pollNow)!;
        final free = quotaWindowHeadroom(q, bw, pollNow);
        return QuotaWaitResult(
          status: QuotaWaitStatus.restored,
          provider: q.provider,
          account: q.account,
          sourceClass: q.sourceClass,
          asOf: pollNow,
          capturedAt: q.asOf > 0 ? q.asOf : null,
          window: bw.label,
          freePercent: free,
          minFreePercent: minFreePercent,
          waitedSeconds: waited,
        );
      }

      if (pollNow - startEpoch >= deadlineSeconds ||
          shouldCancel?.call() == true) {
        final bw = bindingWindow(q, pollNow);
        return QuotaWaitResult(
          status: QuotaWaitStatus.deadlineExceeded,
          provider: q.provider,
          account: q.account,
          sourceClass: q.sourceClass,
          asOf: pollNow,
          capturedAt: q.asOf > 0 ? q.asOf : null,
          window: bw?.label,
          freePercent: providerHeadroom(q, pollNow),
          minFreePercent: minFreePercent,
          waitedSeconds: waited,
          reason: shouldCancel?.call() == true
              ? 'interrupted'
              : q.pendingConfirmationReason != null
                  ? 'early_reset_confirmation_pending'
                  : q.error != null && q.error!.isNotEmpty
                      ? 'provider_error'
                      : 'deadline_exceeded',
          alternativeRoute: _alternativeRouteFrom(
            snapshot,
            pollNow,
            excludeProvider: q.provider,
            excludeAccount: q.account,
            preferenceOrder: preferenceOrder,
            suggestAlternative: suggestAlternative,
          ),
        );
      }
    }

    final cooldowns = providersWithUsageCooldowns?.call() ?? const <String>{};
    final stepBase = fixedIntervalSeconds ??
        (nextRefreshSeconds(
              snapshot,
              pollNow,
              providersWithUsageCooldowns: cooldowns,
            ) +
            jitterFn().clamp(0, 3));
    final remaining = (startEpoch + deadlineSeconds) - pollNow;
    final sleepSeconds = remaining <= 1 ? 1 : math.min(stepBase, remaining);
    await delayFn(Duration(seconds: sleepSeconds));
    if (shouldCancel?.call() == true) {
      final cancelNow = nowFn();
      final waitedAfterCancel = math.max(0, cancelNow - startEpoch);
      final q = matches.isEmpty ? null : matches.first;
      return QuotaWaitResult(
        status: QuotaWaitStatus.deadlineExceeded,
        provider: q?.provider ?? key,
        account: q?.account ?? account,
        sourceClass: q?.sourceClass,
        asOf: cancelNow,
        capturedAt: q != null && q.asOf > 0 ? q.asOf : null,
        window: q == null ? null : bindingWindow(q, cancelNow)?.label,
        freePercent: q == null ? null : providerHeadroom(q, cancelNow),
        minFreePercent: minFreePercent,
        waitedSeconds: waitedAfterCancel,
        reason: 'interrupted',
        alternativeRoute: _alternativeRouteFrom(
          snapshot,
          cancelNow,
          excludeProvider: q?.provider ?? key,
          excludeAccount: q?.account ?? account,
          preferenceOrder: preferenceOrder,
          suggestAlternative: suggestAlternative,
        ),
      );
    }
  }
}
