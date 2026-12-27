/// The model registry: normalized candidates for providers represented in the
/// current snapshot, each tagged with the known budget gate that controls it.
/// It is not an exhaustive catalog: non-local providers without quota windows
/// and providers without catalog models are omitted.
///
/// [buildModelRegistry] is pure. Local-runtime models come from the snapshot
/// (filled live by the adapters); cloud models come from an injected [catalog]
/// (a committed, refreshable capability table - see `model_catalog.dart` and the
/// refresh tool), so runtime stays zero-extra-network and local-first. Each entry
/// carries the quota that gates that model: provider binding-window headroom for
/// most providers, and model-specific headroom when the provider exposes it.
library;

import 'dart:math' as math;

import 'analysis.dart';
import 'drift.dart';
import 'fitr_evidence.dart';
import 'insights.dart';
import 'model_catalog.dart';
import 'model_quota_matching.dart';
import 'models.dart';
import 'parsing.dart' show resetLabel;
import 'plan_evidence.dart';
import 'provider_ids.dart';
import 'util.dart';

const _mib = 1024 * 1024;
const _gib = 1024 * 1024 * 1024;

/// Advisory fit state for an on-device local model. Fit never changes runtime
/// availability: runtimes may split a model across RAM and VRAM, and model
/// format or context overhead can differ from this conservative estimate.
enum LocalHardwareFitStatus {
  loaded('loaded'),
  comfortable('comfortable'),
  tight('tight'),
  constrained('constrained'),
  unknown('unknown');

  const LocalHardwareFitStatus(this.wireName);

  final String wireName;

  static const wireValues = [
    'loaded',
    'comfortable',
    'tight',
    'constrained',
    'unknown',
  ];
}

/// The evidence behind one local model's passive hardware-fit estimate.
class LocalModelHardwareFit {
  final LocalHardwareFitStatus status;
  final String basis;
  final String? estimateBasis;
  final int? contextTokens;
  final int? estimatedMemoryBytes;
  final int? availableBytes;
  final int? totalBytes;
  final int? observedAt;

  const LocalModelHardwareFit({
    required this.status,
    required this.basis,
    this.estimateBasis,
    this.contextTokens,
    this.estimatedMemoryBytes,
    this.availableBytes,
    this.totalBytes,
    this.observedAt,
  });

  Map<String, dynamic> toJson() => {
        'hardware_fit': status.wireName,
        'hardware_fit_basis': basis,
        if (estimateBasis != null) 'hardware_fit_estimate_basis': estimateBasis,
        if (contextTokens != null) 'hardware_fit_context_tokens': contextTokens,
        if (estimatedMemoryBytes != null)
          'estimated_memory_bytes': estimatedMemoryBytes,
        if (availableBytes != null) 'fit_available_bytes': availableBytes,
        if (totalBytes != null) 'fit_total_bytes': totalBytes,
        if (observedAt != null) 'hardware_observed_at': observedAt,
      };
}

/// One routable model plus the live budget of the provider that gates it.
class ModelEntry {
  final ModelInfo model;
  final String provider;
  final String account;
  final bool local;
  final String? source;
  final ProviderSourceClass sourceClass;
  final bool quotaBacked;

  /// Combined shared and matching model-pool admission for this entry.
  final RequestAdmission requestAdmission;

  /// Passive fit evidence for an on-device local model. Null for cloud models
  /// and cloud-offloaded entries reached through a local daemon.
  final LocalModelHardwareFit? hardwareFit;

  /// Remaining headroom percent of the gating quota (null for local runtimes or
  /// when unknown). Providers with per-model quota expose model-specific
  /// headroom here; other cloud providers expose provider binding-window
  /// headroom.
  final double? headroomPercent;

  /// Reset epoch of the model's gating quota, when known.
  final int? resetsAt;

  /// Label of the gating quota window (e.g. "weekly"), when metered.
  final String? gatingWindow;

  /// True when the model is usable right now (provider has headroom, or local).
  final bool available;

  /// True when the gating provider's data is cached/stale.
  final bool stale;

  /// Why fresh provider evidence was rejected, when this model is gated by a
  /// stale last-trusted provider snapshot.
  final String? driftReason;

  /// Epoch seconds when [driftReason] was observed.
  final int? driftObservedAt;

  /// Unix epoch seconds when the gating provider snapshot was captured.
  final int asOf;

  /// True when the gating provider's quota is known to be machine-local state.
  final bool perMachine;

  /// Optional sealed fitr benchmark evidence verified at inspection time.
  final FitrModelEvidence? measuredEvidence;

  const ModelEntry({
    required this.model,
    required this.provider,
    required this.account,
    required this.local,
    required this.source,
    required this.sourceClass,
    required this.quotaBacked,
    this.requestAdmission = RequestAdmission.notReported,
    this.hardwareFit,
    required this.headroomPercent,
    required this.resetsAt,
    required this.gatingWindow,
    required this.available,
    required this.stale,
    required this.asOf,
    required this.perMachine,
    this.driftReason,
    this.driftObservedAt,
    this.measuredEvidence,
  });

  String? get localReadiness =>
      local && !model.hasLocalGenerationVeto && model.loadedStateKnown
          ? (model.loaded ? 'loaded' : 'cold')
          : null;

  Map<String, dynamic> toJson() => {
        ...model.toJson(),
        'provider': provider,
        'account': account,
        'local': local,
        if (local) 'loaded_state_known': model.loadedStateKnown,
        'available': available,
        'stale': stale,
        if (driftReason != null) 'drift_reason': driftReason,
        if (driftObservedAt != null) 'drift_observed_at': driftObservedAt,
        'quota_backed': quotaBacked,
        if (requestAdmission != RequestAdmission.notReported)
          'request_admission': requestAdmission.wireName,
        if (localReadiness != null) 'local_readiness': localReadiness,
        if (hardwareFit != null) ...hardwareFit!.toJson(),
        if (source != null) 'source': source,
        'source_class': sourceClass.wireName,
        if (headroomPercent != null) 'headroom_percent': headroomPercent,
        if (resetsAt != null) 'resets_at': resetsAt,
        if (gatingWindow != null) 'gating_window': gatingWindow,
        if (measuredEvidence != null)
          'measured_evidence': measuredEvidence!.toJson(),
      };
}

/// Fixed runtime overhead added to weights + KV cache when architecture
/// metadata is available for a context-aware memory estimate.
const int _kvFixedBufferBytes = 64 * _mib;

/// Computes a conservative metadata-only hardware-fit estimate for a local
/// model. When [requiredContext] and [ModelInfo.kvBytesPerToken] are both
/// known for an unloaded model, estimates weights plus the F16 KV cache at
/// [requiredContext] plus a fixed runtime buffer (`weights_and_kv_cache`).
/// Otherwise falls back to the context-blind `size + max(512 MiB, size / 4)`
/// estimate and labels `estimateBasis` as `size_only`. Does not load the
/// model, reserve memory, or run inference.
LocalModelHardwareFit localModelHardwareFit(
  ModelInfo model,
  LocalHardwareInfo? hardware, {
  int? requiredContext,
}) {
  if (model.hasLocalExecutionVeto) {
    return const LocalModelHardwareFit(
      status: LocalHardwareFitStatus.unknown,
      basis: 'local_execution_unverified',
    );
  }
  if (!model.loadedStateKnown) {
    return LocalModelHardwareFit(
      status: LocalHardwareFitStatus.unknown,
      basis: 'load_state_unreported',
      observedAt: hardware?.asOf,
    );
  }
  if (model.loaded) {
    return LocalModelHardwareFit(
      status: LocalHardwareFitStatus.loaded,
      basis: 'runtime_loaded',
      observedAt: hardware?.asOf,
    );
  }
  final size = model.sizeBytes;
  final kvPerToken = model.kvBytesPerToken;
  final contextAware = size != null &&
      size > 0 &&
      kvPerToken != null &&
      kvPerToken > 0 &&
      requiredContext != null &&
      requiredContext > 0;
  final int? estimate = size == null || size <= 0
      ? null
      : contextAware
          ? size + kvPerToken * requiredContext + _kvFixedBufferBytes
          : size + math.max(512 * _mib, (size + 3) ~/ 4);
  final String? estimateBasis = estimate == null
      ? null
      : contextAware
          ? 'weights_and_kv_cache'
          : 'size_only';
  final int? fitContextTokens = contextAware ? requiredContext : null;
  if (estimate == null || hardware == null || !hardware.hasMemoryEvidence) {
    return LocalModelHardwareFit(
      status: LocalHardwareFitStatus.unknown,
      basis: 'insufficient_evidence',
      estimateBasis: estimateBasis,
      contextTokens: fitContextTokens,
      estimatedMemoryBytes: estimate,
      observedAt: hardware?.asOf,
    );
  }

  final pools = <_FitPool>[];
  final systemTotal = hardware.systemMemoryTotalBytes;
  if (systemTotal != null && systemTotal > 0) {
    pools.add(_evaluateFitPool(
      estimate: estimate,
      total: systemTotal,
      available: hardware.systemMemoryAvailableBytes,
      reserveFloor: 2 * _gib,
      basis: 'system_memory',
    ));
  }
  final gpuTotal = hardware.gpuMemoryTotalBytes;
  if (gpuTotal != null && gpuTotal > 0) {
    pools.add(_evaluateFitPool(
      estimate: estimate,
      total: gpuTotal,
      available: hardware.gpuMemoryAvailableBytes,
      reserveFloor: _gib,
      basis: 'gpu_memory',
    ));
  }
  if (pools.isEmpty) {
    return LocalModelHardwareFit(
      status: LocalHardwareFitStatus.unknown,
      basis: 'insufficient_evidence',
      estimateBasis: estimateBasis,
      contextTokens: fitContextTokens,
      estimatedMemoryBytes: estimate,
      observedAt: hardware.asOf,
    );
  }
  pools.sort(_fitPoolCompare);
  final best = pools.first;
  return LocalModelHardwareFit(
    status: best.status,
    basis: best.basis,
    estimateBasis: estimateBasis,
    contextTokens: fitContextTokens,
    estimatedMemoryBytes: estimate,
    availableBytes: best.available,
    totalBytes: best.total,
    observedAt: hardware.asOf,
  );
}

typedef _FitPool = ({
  LocalHardwareFitStatus status,
  String basis,
  int total,
  int? available,
  int comparisonCapacity,
});

_FitPool _evaluateFitPool({
  required int estimate,
  required int total,
  required int? available,
  required int reserveFloor,
  required String basis,
}) {
  final reserve = math.max(reserveFloor, (total + 9) ~/ 10);
  final tightCapacity = math.max(0, total - reserve);
  final boundedAvailable = available?.clamp(0, total).toInt();
  final comfortableCapacity = boundedAvailable == null
      ? 0
      : math.max(0, math.min(boundedAvailable, total) - reserve);
  final status = estimate <= comfortableCapacity
      ? LocalHardwareFitStatus.comfortable
      : estimate <= tightCapacity
          ? LocalHardwareFitStatus.tight
          : LocalHardwareFitStatus.constrained;
  return (
    status: status,
    basis: basis,
    total: total,
    available: boundedAvailable,
    comparisonCapacity: status == LocalHardwareFitStatus.comfortable
        ? comfortableCapacity
        : tightCapacity,
  );
}

int _fitPoolCompare(_FitPool a, _FitPool b) {
  final status = _hardwareFitRank(a.status).compareTo(
    _hardwareFitRank(b.status),
  );
  if (status != 0) return status;
  final capacity = b.comparisonCapacity.compareTo(a.comparisonCapacity);
  if (capacity != 0) return capacity;
  if (a.basis != b.basis) return a.basis == 'gpu_memory' ? -1 : 1;
  return 0;
}

int _hardwareFitRank(LocalHardwareFitStatus? status) => switch (status) {
      LocalHardwareFitStatus.loaded => 0,
      LocalHardwareFitStatus.comfortable => 1,
      LocalHardwareFitStatus.tight => 2,
      LocalHardwareFitStatus.unknown => 3,
      LocalHardwareFitStatus.constrained => 4,
      null => 5,
    };

/// Tier ordering for floor/ceiling comparisons. Unknown and local tiers rank
/// lowest, so a tier floor excludes them and a tier ceiling always admits them.
int _tierRank(String? tier) {
  switch (tier) {
    case 'flagship':
      return 2;
    case 'standard':
      return 1;
    default: // 'light', null, local runtimes
      return 0;
  }
}

/// Caller-selected budget envelope for concrete-model routing.
///
/// `any` preserves the historic registry behavior. `local` keeps entries
/// classified as local runtimes, but current Ollama inventory cannot prove that
/// a reachable model is not cloud-offloaded. `quota` allows local-runtime entries
/// and measured built-in quota plans, but rejects self-reported manual quotas
/// because quotabot cannot verify that those plans have overages disabled.
enum ModelBudgetPolicy {
  any('any'),
  quota('quota'),
  local('local');

  final String wireName;
  const ModelBudgetPolicy(this.wireName);
}

/// Evidence that a measured quota-backed provider is likely to leave included
/// quota unused at its imminent reset. This never applies to local runtimes,
/// manual quota entries, or request-metered paid APIs.
class ExpiringQuotaSignal {
  final String provider;
  final String account;
  final double wastedAtReset;
  final int resetsAt;
  final double burnPerHour;

  const ExpiringQuotaSignal({
    required this.provider,
    required this.account,
    required this.wastedAtReset,
    required this.resetsAt,
    required this.burnPerHour,
  });

  Map<String, dynamic> toJson() => {
        'provider': provider,
        'account': account,
        'projected_waste_percent':
            double.parse(wastedAtReset.toStringAsFixed(1)),
        'resets_at': resetsAt,
        'burn_percent_per_hour': double.parse(burnPerHour.toStringAsFixed(2)),
      };
}

/// Computes opt-in expiring-quota signals from the live snapshot and already
/// local burn statistics. A signal means the provider is measured, quota-backed,
/// available now, close to reset, and on pace to leave at least [thresholdPercent]
/// of included quota unused. Multi-account providers require account-scoped burn
/// evidence; a provider-level burn estimate is allowed only when the current
/// snapshot has a single measured account for that provider. Pure, so CLI/MCP
/// callers share the same boundary.
Map<String, ExpiringQuotaSignal> expiringQuotaSignals(
  List<ProviderQuota> providers,
  int now, {
  Map<String, BurnStat> burnStatsByProvider = const {},
  double thresholdPercent = kDefaultExpiringQuotaWasteThreshold,
  int maxHoursToReset = kDefaultExpiringQuotaMaxHours,
}) {
  final threshold = thresholdPercent.clamp(0.0, 100.0).toDouble();
  final maxSeconds = maxHoursToReset.clamp(0, 24 * 14).toInt() * 3600;
  final measuredProviderCounts = <String, int>{};
  for (final q in providers) {
    if (q.isLocal || q.isManual || q.windows.isEmpty) continue;
    measuredProviderCounts[q.provider] =
        (measuredProviderCounts[q.provider] ?? 0) + 1;
  }
  final out = <String, ExpiringQuotaSignal>{};
  for (final q in providers) {
    if (q.isLocal || q.isManual || q.stale || q.windows.isEmpty) {
      continue;
    }
    final availability = providerAvailability(q, now);
    final headroom = availability.headroom;
    final reset = availability.resetsAt;
    if (!availability.available || headroom == null || reset == null) continue;
    final secondsToReset = reset - now;
    if (secondsToReset <= 0 || secondsToReset > maxSeconds) continue;
    final accountBurn = burnStatsByProvider[quotaIdentityKeyFor(q)];
    final providerBurn = (measuredProviderCounts[q.provider] ?? 0) == 1
        ? burnStatsByProvider[q.provider]
        : null;
    final burn = (accountBurn ?? providerBurn)?.perHour;
    final pace = computePace(
      headroom: headroom,
      resetsAt: reset,
      burnPerHour: burn,
      now: now,
    );
    final waste = pace?.wastedAtReset;
    if (waste == null || waste < threshold) continue;
    out[_quotaSignalKey(q.provider, q.account)] = ExpiringQuotaSignal(
      provider: q.provider,
      account: q.account,
      wastedAtReset: waste,
      resetsAt: reset,
      burnPerHour: pace!.burnPerHour,
    );
  }
  return out;
}

const String modelBudgetPolicyChoices = 'any, quota, local';

ModelBudgetPolicy? modelBudgetPolicyFromName(String? name) {
  final normalized = name?.trim().toLowerCase();
  if (normalized == null || normalized.isEmpty) return ModelBudgetPolicy.any;
  return switch (normalized) {
    'any' => ModelBudgetPolicy.any,
    'quota' ||
    'subscription' ||
    'subscriptions' ||
    'included' =>
      ModelBudgetPolicy.quota,
    'local' || 'free' => ModelBudgetPolicy.local,
    _ => null,
  };
}

/// A caller-supplied task profile: the objective capabilities a task needs. It is
/// never derived from the task itself, because quotabot does not read prompts; the
/// caller, which legitimately knows the task, supplies it.
class ModelRequirements {
  /// Caller-selected profile for matching evidence. Never derived from content.
  final String? task;
  final int? minContextTokens;
  final bool requireTools;
  final bool requireVision;
  final bool requireReasoning;
  final String? tierFloor;
  final String? tierCeiling;
  final ModelBudgetPolicy budgetPolicy;

  const ModelRequirements({
    this.task,
    this.minContextTokens,
    this.requireTools = false,
    this.requireVision = false,
    this.requireReasoning = false,
    this.tierFloor,
    this.tierCeiling,
    this.budgetPolicy = ModelBudgetPolicy.any,
  });

  bool get isEmpty =>
      minContextTokens == null &&
      !requireTools &&
      !requireVision &&
      !requireReasoning &&
      tierFloor == null &&
      tierCeiling == null &&
      budgetPolicy == ModelBudgetPolicy.any;

  /// Overlays [o] onto this: [o]'s set fields win, booleans OR together. Used to
  /// layer explicit flags on top of a coarse task profile.
  ModelRequirements merge(ModelRequirements o) => ModelRequirements(
        task: o.task ?? task,
        minContextTokens: o.minContextTokens ?? minContextTokens,
        requireTools: requireTools || o.requireTools,
        requireVision: requireVision || o.requireVision,
        requireReasoning: requireReasoning || o.requireReasoning,
        tierFloor: o.tierFloor ?? tierFloor,
        tierCeiling: o.tierCeiling ?? tierCeiling,
        budgetPolicy: o.budgetPolicy == ModelBudgetPolicy.any
            ? budgetPolicy
            : o.budgetPolicy,
      );
}

/// Default provider advice uses a 32K context heuristic, without changing
/// provider eligibility or the existing explicit concrete-model ordering.
Map<String, LocalRouteModelAdvice> localRouteModelAdvice(
  List<ProviderQuota> snapshot,
  int now, {
  ModelRequirements? requirements,
  Map<String, FitrModelEvidence> fitrEvidence = const {},
  String? expectedDeviceClass,
  String? requestedTask,
}) {
  final needs =
      requirements ?? const ModelRequirements(minContextTokens: 32768);
  final floor = needs.minContextTokens ?? 0;
  final inventory = buildModelRegistry(
    snapshot,
    now,
    requirements:
        const ModelRequirements(budgetPolicy: ModelBudgetPolicy.local),
    fitContextTokens: needs.minContextTokens,
    fitrEvidence: fitrEvidence,
    expectedDeviceClass: expectedDeviceClass,
    requestedTask: requestedTask ?? needs.task,
  );
  final result = <String, LocalRouteModelAdvice>{};
  for (final quota in snapshot.where((q) => q.isLocal)) {
    final available = inventory
        .where((entry) =>
            entry.provider == quota.provider &&
            entry.account == quota.account &&
            entry.available &&
            !entry.model.hasLocalGenerationVeto)
        .toList();
    final matching =
        available.where((entry) => meetsRequirements(entry, needs)).toList();
    matching.sort((a, b) {
      final fit = _hardwareFitRank(a.hardwareFit?.status)
          .compareTo(_hardwareFitRank(b.hardwareFit?.status));
      if (fit != 0) return fit;
      final tier = _tierRank(a.model.tier).compareTo(_tierRank(b.model.tier));
      if (tier != 0) return tier;
      if (a.model.loaded != b.model.loaded) return a.model.loaded ? -1 : 1;
      return a.model.id.compareTo(b.model.id);
    });
    final selected = matching.firstOrNull;
    final limited = available.where((entry) =>
        entry.model.loaded &&
        (entry.model.contextTokens == null ||
            entry.model.contextTokens! < floor));
    final notes = <String>[
      if (selected != null)
        _recommendReason(selected)
      else
        'No available model meets the ${formatContextTokens(floor)} context floor and requested capabilities; inspect quotabot models or relax the requirements.',
      for (final entry in limited.take(3))
        '${entry.model.id} is loaded with ${entry.model.contextTokens == null ? 'unknown' : formatContextTokens(entry.model.contextTokens!)} running context, below the requested floor.',
    ];
    result[quotaIdentityKeyFor(quota)] = LocalRouteModelAdvice(
      contextTokens: selected?.model.contextTokens,
      localReadiness: selected?.localReadiness,
      hardwareFit: selected?.hardwareFit?.status.wireName,
      modelId: selected?.model.id,
      minContextTokens: floor,
      meetsContextFloor: selected != null,
      reason: notes.join(' '),
    );
  }
  return result;
}

/// Maps a coarse task label to a default requirement set: a documented heuristic,
/// fully overridable by explicit requirements. Public surfaces validate labels;
/// unknown internal values add nothing as a final fail-soft guard.
ModelRequirements taskProfile(String? task) {
  switch (task?.toLowerCase()) {
    case 'simple':
      return const ModelRequirements(task: 'simple', tierCeiling: 'standard');
    case 'standard':
      return const ModelRequirements(
          task: 'standard', tierFloor: 'standard', tierCeiling: 'standard');
    case 'hard':
    case 'complex':
      return const ModelRequirements(
          task: 'hard', requireReasoning: true, tierFloor: 'standard');
    case 'reasoning':
      return const ModelRequirements(task: 'reasoning', requireReasoning: true);
    default:
      return const ModelRequirements();
  }
}

/// Whether [e] satisfies [r]. A capability the model does not declare fails a
/// requirement for it: we never assume an unstated capability.
bool meetsRequirements(ModelEntry e, ModelRequirements r) =>
    requirementGate(e, r) == null;

/// The first requirement [e] fails, or null when it satisfies [r].
///
/// Order matches the historical [meetsRequirements] checks: budget, context,
/// tools, vision, reasoning, then tier floor and ceiling.
String? requirementGate(ModelEntry e, ModelRequirements r) {
  final m = e.model;
  if (!meetsBudgetPolicy(e, r.budgetPolicy)) return 'budget';
  // Without load evidence, an advertised maximum may hide a smaller running
  // configuration. Inventory still qualifies fallback without a context floor.
  if (r.minContextTokens != null &&
      ((e.local && !m.loadedStateKnown) ||
          m.contextTokens == null ||
          m.contextTokens! < r.minContextTokens!)) {
    return 'context';
  }
  if (r.requireTools && m.tools != true) return 'tools';
  if (r.requireVision && m.vision != true) return 'vision';
  if (r.requireReasoning && m.reasoning == null) return 'reasoning';
  if (r.tierFloor != null && _tierRank(m.tier) < _tierRank(r.tierFloor)) {
    return 'tier';
  }
  if (r.tierCeiling != null && _tierRank(m.tier) > _tierRank(r.tierCeiling)) {
    return 'tier';
  }
  return null;
}

bool meetsBudgetPolicy(ModelEntry e, ModelBudgetPolicy policy) {
  // Known upstream configuration, including unresolved declarations, cannot
  // satisfy a local/free budget. Its absence preserves legacy eligibility;
  // it does not prove on-device execution or free upstream service.
  final localFree = e.local && !e.model.hasLocalExecutionVeto;
  return switch (policy) {
    ModelBudgetPolicy.any => true,
    ModelBudgetPolicy.local => localFree,
    ModelBudgetPolicy.quota => localFree || e.quotaBacked,
  };
}

/// Default capability floor for provider-level route surfaces. It reflects the
/// common agentic coding case without reading the task: require a measured
/// included-quota provider to have at least one standard-or-better reasoning
/// model with budget before that provider can win the default route.
const kDefaultProviderRouteRequirements = ModelRequirements(
  requireReasoning: true,
  tierFloor: 'standard',
  budgetPolicy: ModelBudgetPolicy.quota,
);

/// Default spend envelope for choosing one concrete model. Listing remains
/// unrestricted for inspection, but a recommendation must not opt a caller into
/// credit-backed or paid API use without `budget=any` being explicit.
const kDefaultModelSuggestionRequirements = ModelRequirements(
  budgetPolicy: ModelBudgetPolicy.quota,
);

class ModelCapabilityGates {
  /// Provider/account keys with at least one catalog model that satisfies the
  /// capability floor, regardless of whether its quota gate currently has
  /// headroom.
  final Set<String> knownQuotaKeys;

  /// Provider/account keys with at least one satisfying model whose own budget
  /// gate is available now.
  final Set<String> availableQuotaKeys;

  /// Provider/account keys with known matching capability but no available
  /// model budget, mapped to the earliest known reset of a matching model gate.
  final Map<String, int> budgetResetByQuotaKey;

  /// Conservative current headroom for an available capability gate, keyed by
  /// provider/account. This is populated only for providers whose provider-wide
  /// window is a synthetic summary over exhaustive model-facing gates.
  /// Callers may use it instead of that summary for a capability-scoped route.
  final Map<String, double> headroomByQuotaKey;

  /// Unambiguous non-null reset epoch for an overridden capability headroom
  /// gate, populated only when every eligible available model row shares one
  /// reset timestamp.
  final Map<String, int> headroomResetByQuotaKey;

  /// Admission veto when every matching capability alternative is blocked.
  /// One denied model never blocks another eligible alternative.
  final Map<String, RequestAdmission> requestAdmissionByQuotaKey;

  /// Readiness of local models that satisfy an explicit provider-route profile.
  final Map<String, String> localReadinessByQuotaKey;

  const ModelCapabilityGates({
    required this.knownQuotaKeys,
    required this.availableQuotaKeys,
    this.budgetResetByQuotaKey = const {},
    this.headroomByQuotaKey = const {},
    this.headroomResetByQuotaKey = const {},
    this.requestAdmissionByQuotaKey = const {},
    this.localReadinessByQuotaKey = const {},
  });
}

ModelCapabilityGates modelCapabilityGates(
  List<ProviderQuota> snapshot,
  int now, {
  Map<String, List<ModelInfo>> catalog = const {},
  ModelRequirements requirements = kDefaultProviderRouteRequirements,
  bool includeLocal = false,
}) {
  final known = <String>{};
  final available = <String>{};
  final budgetResets = <String, int>{};
  final routeHeadroom = <String, double>{};
  final availableResetsByKey = <String, Set<int?>>{};
  final admissions = <String, List<RequestAdmission>>{};
  final localReadiness = <String, String>{};
  final unknownLocalReadiness = <String>{};
  for (final entry in buildModelRegistry(snapshot, now, catalog: catalog)) {
    if ((entry.local && (!includeLocal || entry.model.hasLocalExecutionVeto)) ||
        entry.model.embedding == true ||
        entry.model.textGeneration == false ||
        !meetsRequirements(entry, requirements)) {
      continue;
    }
    final key = quotaIdentityKey(entry.provider, entry.account);
    known.add(key);
    admissions.putIfAbsent(key, () => []).add(entry.requestAdmission);
    if (entry.available) {
      available.add(key);
      if (entry.local) {
        final readiness = entry.localReadiness;
        if (readiness == 'loaded') {
          localReadiness[key] = 'loaded';
        } else if (readiness == 'cold') {
          localReadiness.putIfAbsent(key, () => 'cold');
        } else {
          unknownLocalReadiness.add(key);
        }
      }
      // Antigravity's provider window is the tightest display summary across
      // model-facing gates. It must not gate an unrelated eligible model.
      // Among eligible available pools, retain the lowest measured headroom so
      // provider-level routing never advertises more budget than every viable
      // model represented by this capability gate can support.
      final headroom = entry.headroomPercent;
      if (entry.provider == antigravityProviderId && headroom != null) {
        routeHeadroom.update(
          key,
          (previous) => math.min(previous, headroom),
          ifAbsent: () => headroom,
        );
        availableResetsByKey
            .putIfAbsent(key, () => <int?>{})
            .add(entry.resetsAt);
      }
    } else {
      final reset = entry.resetsAt;
      if (reset != null) {
        budgetResets.update(
          key,
          (previous) => previous <= reset ? previous : reset,
          ifAbsent: () => reset,
        );
      }
    }
  }
  // A matching loaded observation proves residency. Otherwise every eligible
  // matching model must be observed unloaded before the provider reads cold.
  for (final key in unknownLocalReadiness) {
    if (localReadiness[key] != 'loaded') localReadiness.remove(key);
  }
  final routeHeadroomResets = <String, int>{};
  for (final key in routeHeadroom.keys) {
    final resets = availableResetsByKey[key];
    if (resets != null && resets.length == 1 && resets.single != null) {
      routeHeadroomResets[key] = resets.single!;
    }
  }
  return ModelCapabilityGates(
    knownQuotaKeys: known,
    availableQuotaKeys: available,
    budgetResetByQuotaKey: budgetResets,
    headroomByQuotaKey: routeHeadroom,
    headroomResetByQuotaKey: routeHeadroomResets,
    requestAdmissionByQuotaKey: {
      for (final entry in admissions.entries)
        if (entry.value.every((admission) => admission.blocksRequests))
          entry.key: entry.value
                  .every((admission) => admission == RequestAdmission.denied)
              ? RequestAdmission.denied
              : RequestAdmission.unresolved,
    },
    localReadinessByQuotaKey: localReadiness,
  );
}

ModelCapabilityGates providerRouteCapabilityGates(
  List<ProviderQuota> snapshot,
  int now, {
  Map<String, List<ModelInfo>> catalog = const {},
  ModelRequirements? requirements,
}) =>
    modelCapabilityGates(
      snapshot,
      now,
      catalog: catalog,
      requirements: requirements ?? kDefaultProviderRouteRequirements,
      includeLocal: requirements != null,
    );

/// Builds the registry from a snapshot. For each provider, local models come from
/// `q.models` (live) and cloud models from `catalog[provider]`; every model
/// gets the provider-wide, model-specific, or provider-family budget gate that
/// controls it. Optionally filtered to models meeting [requirements]. Sorted so
/// the most routable models lead: available first, cloud before local (local is
/// the fallback), then by most headroom.
List<ModelEntry> buildModelRegistry(
  List<ProviderQuota> snapshot,
  int now, {
  Map<String, List<ModelInfo>> catalog = const {},
  ModelRequirements requirements = const ModelRequirements(),
  int? fitContextTokens,
  Map<String, FitrModelEvidence> fitrEvidence = const {},
  Map<String, String> modelDigestsByKey = const {},
  String? expectedDeviceClass,
  String? requestedTask,
}) {
  final entries = <ModelEntry>[];
  for (final q in snapshot) {
    if (!q.isLocal && q.windows.isEmpty) continue;
    final models = q.isLocal ? q.models : (catalog[q.provider] ?? const []);
    if (models.isEmpty) continue;
    final a = providerAvailability(q, now);
    final binding = bindingWindow(q, now);
    final providerQuotaBacked = !q.isLocal &&
        !q.isManual &&
        q.windows.isNotEmpty &&
        kQuotaPlanProviders.contains(q.provider);
    for (final m in models) {
      final admission = q.requestAdmissionForModel(m);
      final sparseScopedQuota =
          q.provider == claudeProviderId || q.provider == codexProviderId
              ? _matchingModelQuota(q, m, now)
              : null;
      final requiresLiveScopedQuota = _requiresLiveScopedQuota(q.provider, m);
      final budget = q.isLocal
          ? null
          : _modelBudgetFor(
              q,
              m,
              providerHeadroom: a.headroom,
              providerAvailable: a.available,
              providerResetsAt: a.resetsAt,
              bindingLabel: binding?.label,
              now: now,
            );
      final quotaBacked = providerQuotaBacked &&
          (m.quotaIncludedUntil == null || now < m.quotaIncludedUntil!) &&
          _modelPlanIsIncludedQuota(q, m, now) &&
          (!requiresLiveScopedQuota ||
              (sparseScopedQuota != null && isTrustedQuotaEvidenceAt(q, now)));
      final fitrEval = fitrEvidence.isNotEmpty &&
              isLocalRuntimeAvailableAt(q, now) &&
              q.driftReason == null &&
              q.suspect == null &&
              !admission.blocksRequests &&
              !m.hasLocalGenerationVeto
          ? matchFitrEvidenceForModel(
              fitrEvidence,
              runtime: q.provider,
              model: m.id,
              modelDigest: m.artifactDigest ??
                  modelDigestsByKey[fitrEvidenceKey(q.provider, m.id)],
              expectedDeviceClass:
                  expectedDeviceClass ?? fitrDeviceClass(q.localHardware, now),
              requestedTask: requestedTask ?? requirements.task,
              now: now,
            )
          : null;
      final measuredEvidence =
          fitrEval != null && fitrEval.isUsablePass ? fitrEval.evidence : null;
      entries.add(ModelEntry(
        model: m,
        provider: q.provider,
        account: q.account,
        local: q.isLocal,
        source: q.source,
        sourceClass: q.sourceClass,
        quotaBacked: quotaBacked,
        requestAdmission: admission,
        hardwareFit: q.isLocal && !m.hasLocalExecutionVeto
            ? localModelHardwareFit(
                m,
                q.localHardware,
                requiredContext:
                    fitContextTokens ?? requirements.minContextTokens,
              )
            : null,
        headroomPercent: budget?.headroomPercent,
        resetsAt: budget?.resetsAt,
        gatingWindow: budget?.gatingWindow,
        available: !admission.blocksRequests &&
            (q.isLocal
                ? m.upstreamRouting == UpstreamRouting.unresolved
                    ? false
                    : m.hasLocalExecutionVeto
                        ? isLocalRuntimeReachableAt(q, now)
                        : isLocalRuntimeAvailableAt(q, now)
                : budget?.available ?? false),
        stale: q.stale,
        driftReason: q.driftReason,
        driftObservedAt: q.driftObservedAt,
        asOf: q.asOf,
        perMachine: q.perMachine,
        measuredEvidence: measuredEvidence,
      ));
    }
  }

  final filtered = requirements.isEmpty
      ? entries
      : entries.where((e) => meetsRequirements(e, requirements)).toList();
  filtered.sort((x, y) {
    if (x.available != y.available) return x.available ? -1 : 1;
    if (x.local != y.local) return x.local ? 1 : -1; // cloud before local
    if (x.local &&
        y.local &&
        x.model.hasLocalGenerationVeto != y.model.hasLocalGenerationVeto) {
      return x.model.hasLocalGenerationVeto ? 1 : -1;
    }
    if (_localFallbackEntry(x) &&
        _localFallbackEntry(y) &&
        x.model.loaded != y.model.loaded) {
      return x.model.loaded ? -1 : 1;
    }
    if (x.local && y.local) {
      final fit = _hardwareFitRank(x.hardwareFit?.status)
          .compareTo(_hardwareFitRank(y.hardwareFit?.status));
      if (fit != 0) return fit;
    }
    final hx = x.headroomPercent ?? (x.local ? 100.0 : -1.0);
    final hy = y.headroomPercent ?? (y.local ? 100.0 : -1.0);
    if (hx != hy) return hy.compareTo(hx);
    return x.model.id.compareTo(y.model.id);
  });
  return filtered;
}

({
  double? headroomPercent,
  int? resetsAt,
  String? gatingWindow,
  bool available,
}) _modelBudgetFor(
  ProviderQuota q,
  ModelInfo model, {
  required double? providerHeadroom,
  required bool providerAvailable,
  required int? providerResetsAt,
  required String? bindingLabel,
  required int now,
}) {
  if (q.modelQuotas.isEmpty) {
    if (_requiresLiveScopedQuota(q.provider, model)) {
      return (
        headroomPercent: null,
        resetsAt: null,
        gatingWindow: null,
        available: false,
      );
    }
    return (
      headroomPercent: providerHeadroom,
      resetsAt: providerResetsAt,
      gatingWindow: bindingLabel,
      available: providerAvailable,
    );
  }
  final quota = _matchingModelQuota(q, model, now);
  if (q.provider == claudeProviderId || q.provider == codexProviderId) {
    // Claude and Codex model quotas are sparse overlays on account-wide shared
    // windows. They are not exhaustive catalogs, so an unmatched model still
    // inherits the shared provider budget. A matching model must satisfy both
    // gates and reports whichever one is tighter.
    if (quota == null) {
      // Some scoped products differ by plan. Without their live named pool
      // there is no evidence that this account can use them from included
      // quota.
      if (_requiresLiveScopedQuota(q.provider, model)) {
        return (
          headroomPercent: null,
          resetsAt: null,
          gatingWindow: null,
          available: false,
        );
      }
      return (
        headroomPercent: providerHeadroom,
        resetsAt: providerResetsAt,
        gatingWindow: bindingLabel,
        available: providerAvailable,
      );
    }
    final scopedHeadroom = quota.remainingPercent;
    final scopedCurrent = isCurrentModelQuotaEvidenceAt(quota, now);
    if (providerHeadroom == null) {
      return (
        headroomPercent: null,
        resetsAt: providerResetsAt,
        gatingWindow: bindingLabel,
        available: false,
      );
    }
    if (scopedHeadroom == null) {
      final reset = quota.resetsAt;
      return (
        headroomPercent: null,
        resetsAt: reset,
        gatingWindow: _trustedModelQuotaWindowLabel(quota) ??
            (reset == null ? null : resetLabel(reset, q.asOf)),
        available: false,
      );
    }
    final headroom = math.min(scopedHeadroom, providerHeadroom);
    // Every spent constraint must clear before this model can be used again.
    // An unknown reset remains unknown even when the other pool names a time.
    final bothSpent = scopedHeadroom <= kSpentHeadroomFloor &&
        providerHeadroom <= kSpentHeadroomFloor;
    final scopedIsBinding = bothSpent
        ? providerResetsAt != null &&
            (quota.resetsAt == null || quota.resetsAt! > providerResetsAt)
        : scopedHeadroom < providerHeadroom;
    final reset = scopedIsBinding ? quota.resetsAt : providerResetsAt;
    return (
      headroomPercent: headroom,
      resetsAt: reset,
      gatingWindow: scopedIsBinding
          ? (_trustedModelQuotaWindowLabel(quota) ??
              (reset == null ? null : resetLabel(reset, q.asOf)))
          : bindingLabel,
      available:
          scopedCurrent && providerAvailable && headroom > kSpentHeadroomFloor,
    );
  }
  final headroom = quota?.remainingPercent;
  final reset = quota?.resetsAt;
  final modelQuotaCurrent =
      quota != null && isCurrentModelQuotaEvidenceAt(quota, now);
  // Antigravity's model_quotas are exhaustive model-facing gates. Its synthetic
  // provider window intentionally shows the tightest pool for a truthful glance,
  // but an exhausted sibling cannot make this matched pool unavailable. Provider
  // integrity and freshness still gate every model, so stale or drifted evidence
  // cannot be revived by a healthy-looking per-model value.
  final providerGateAvailable = q.provider == antigravityProviderId
      ? isTrustedQuotaEvidenceAt(q, now)
      : providerAvailable;
  return (
    headroomPercent: headroom,
    resetsAt: reset,
    gatingWindow: _trustedModelQuotaWindowLabel(quota) ??
        (reset == null ? null : resetLabel(reset, q.asOf)),
    available: providerGateAvailable &&
        modelQuotaCurrent &&
        headroom != null &&
        headroom > kSpentHeadroomFloor,
  );
}

String? _trustedModelQuotaWindowLabel(ModelQuota? quota) {
  final label = quota?.windowLabel;
  if (label == null ||
      label.isEmpty ||
      label.length > kMaxModelQuotaWindowLabelCharacters ||
      label.trim() != label ||
      stripTerminalControl(label) != label) {
    return null;
  }
  return label;
}

ModelQuota? _matchingModelQuota(
  ProviderQuota quota,
  ModelInfo model,
  int now,
) {
  final best = quota.matchingModelQuotas(model);
  if (best.isEmpty) return null;
  if (best.length == 1) return best.single;
  return _conservativeModelQuota(best, now);
}

/// Combines equally specific quota matches without depending on provider row
/// order. A base catalog model can match several effort or mode variants. Until
/// the caller names a variant, the safe budget is the tightest known headroom;
/// an unknown percent or an expired variant fails closed for that base entry.
ModelQuota _conservativeModelQuota(List<ModelQuota> matches, int now) {
  final ordered = List<ModelQuota>.of(matches)
    ..sort((a, b) {
      final byKey = modelQuotaIdentityKey(a.model)
          .compareTo(modelQuotaIdentityKey(b.model));
      return byKey != 0 ? byKey : a.model.compareTo(b.model);
    });
  final representative = ordered.first;

  double? usedPercent;
  if (ordered.every((quota) => quota.usedPercent != null)) {
    usedPercent = ordered.map((quota) => quota.usedPercent!).reduce(math.max);
  }

  final expiredResets = ordered
      .map((quota) => quota.resetsAt)
      .whereType<int>()
      .where((reset) => reset <= now)
      .toList();
  int? resetsAt;
  if (expiredResets.isNotEmpty) {
    // Any expired equal-best variant makes the unspecialized base entry
    // non-current. Keep the latest expired reset for deterministic diagnostics.
    resetsAt = expiredResets.reduce(math.max);
  } else if (ordered.every((quota) => quota.resetsAt != null)) {
    // With all resets known and current, the later constraint is conservative.
    resetsAt = ordered.map((quota) => quota.resetsAt!).reduce(math.max);
  }

  return ModelQuota(
    model: representative.model,
    requestAdmission: ordered
        .map((quota) => quota.requestAdmission)
        .reduce((current, next) => current.combine(next)),
    usedPercent: usedPercent,
    resetsAt: resetsAt,
    windowLabel: ordered.every(
      (quota) => quota.windowLabel == representative.windowLabel,
    )
        ? representative.windowLabel
        : null,
    category: representative.category,
    note: representative.note,
  );
}

String? _claudeScopedFamily(ModelInfo model) {
  final keys = modelQuotaIdentityKeys(model.id, model.displayName);
  for (final family in claudeScopedQuotaFamilies) {
    if (keys.any((key) => key.contains(family))) return family;
  }
  return null;
}

bool _requiresLiveScopedQuota(String provider, ModelInfo model) {
  if (provider == claudeProviderId) {
    return _claudeScopedFamily(model) == 'fable';
  }
  if (provider == codexProviderId) {
    final keys = modelQuotaIdentityKeys(model.id, model.displayName);
    return keys.any((key) => key.contains('codexspark'));
  }
  return false;
}

/// Whether provider plan metadata proves this model belongs to included quota.
///
/// Fable is unusual: Anthropic exposes a measured scoped balance to plans where
/// use can be credit-backed as well as plans where it is included. A scoped row
/// therefore proves availability and headroom, but not the spend class. Only an
/// explicit Max or Team Premium entitlement returned by a current provider
/// response at or after the announced policy boundary may enter the no-surprise
/// `quota` budget. A plan label copied from
/// this machine's host credential is diagnostic only because it can outlive an
/// account downgrade. Pro, Team Standard, missing, and unproven labels remain
/// visible under `any`.
bool _modelPlanIsIncludedQuota(
  ProviderQuota quota,
  ModelInfo model,
  int now,
) {
  if (quota.provider != claudeProviderId ||
      _claudeScopedFamily(model) != 'fable') {
    return true;
  }
  final evidence = claudeFableSpendEvidenceAt(
    quota,
    model.displayName ?? model.id,
    now,
  );
  return evidence?.includedQuota ?? false;
}

/// The registry as the `quotabot.models.v1` JSON envelope, shared by the CLI
/// `models` command and the MCP `list_models` tool so both speak one shape.
Map<String, dynamic> modelRegistryJson(
  List<ProviderQuota> providers,
  int now, {
  Map<String, List<ModelInfo>> catalog = const {},
  ModelRequirements requirements = const ModelRequirements(),
  Map<String, FitrModelEvidence> fitrEvidence = const {},
}) =>
    {
      'schema': 'quotabot.models.v1',
      'generated_at': now,
      'catalog_updated': kCatalogUpdated,
      'budget_policy': requirements.budgetPolicy.wireName,
      'models': buildModelRegistry(
        providers,
        now,
        catalog: catalog,
        requirements: requirements,
        fitrEvidence: fitrEvidence,
      ).map((e) => e.toJson()).toList(),
    };

ExpiringQuotaSignal? _entryExpiringSignal(
  ModelEntry e,
  Map<String, ExpiringQuotaSignal> signals,
) =>
    !e.local && e.quotaBacked && e.available
        ? signals[_quotaSignalKey(e.provider, e.account)]
        : null;

String _quotaSignalKey(String provider, String account) =>
    '$provider\u0000$account';

bool _localFallbackEntry(ModelEntry e) =>
    e.local && !e.model.hasLocalGenerationVeto;

/// Recommendation order for picking one model: usable now first, then optionally
/// soon-expiring included quota, then on-device local-runtime before cloud, then loaded
/// local readiness, the lightest provider-declared tier, and remaining headroom.
int _recommendCompare(
  ModelEntry a,
  ModelEntry b, {
  Map<String, ExpiringQuotaSignal> expiringQuotaByProvider = const {},
}) {
  if (a.available != b.available) return a.available ? -1 : 1;
  if (expiringQuotaByProvider.isNotEmpty) {
    final aw = _entryExpiringSignal(a, expiringQuotaByProvider);
    final bw = _entryExpiringSignal(b, expiringQuotaByProvider);
    if ((aw != null) != (bw != null)) return aw != null ? -1 : 1;
    if (aw != null && bw != null) {
      final tier = _tierRank(a.model.tier).compareTo(_tierRank(b.model.tier));
      if (tier != 0) return tier;
      final waste = bw.wastedAtReset.compareTo(aw.wastedAtReset);
      if (waste != 0) return waste;
    }
  }
  final aOnDevice = _localFallbackEntry(a);
  final bOnDevice = _localFallbackEntry(b);
  if (aOnDevice != bOnDevice) return aOnDevice ? -1 : 1;
  if (aOnDevice && bOnDevice && a.model.loaded != b.model.loaded) {
    return a.model.loaded ? -1 : 1;
  }
  if (aOnDevice && bOnDevice) {
    final fit = _hardwareFitRank(a.hardwareFit?.status)
        .compareTo(_hardwareFitRank(b.hardwareFit?.status));
    if (fit != 0) return fit;
  }
  final tier = _tierRank(a.model.tier).compareTo(_tierRank(b.model.tier));
  if (tier != 0) return tier;
  // Unknown budget is not full budget. Both entries are already ordered by
  // availability above; among unavailable matches, keep measured headroom
  // ahead of entries with no governing quota evidence.
  final ha = a.headroomPercent ?? -1.0;
  final hb = b.headroomPercent ?? -1.0;
  final headroom = hb.compareTo(ha);
  if (headroom != 0) return headroom;
  final modelId = a.model.id.compareTo(b.model.id);
  if (modelId != 0) return modelId;
  final provider = a.provider.compareTo(b.provider);
  if (provider != 0) return provider;
  return a.account.compareTo(b.account);
}

String _recommendReason(
  ModelEntry e, {
  ExpiringQuotaSignal? expiringQuota,
}) {
  if (e.local && e.model.upstreamRouting != UpstreamRouting.notReported) {
    return '${e.model.id} on ${e.provider} reports '
        '${e.model.upstreamRouting.wireName} upstream routing; '
        'execution location and cost are unverified.';
  }
  if (e.local && e.model.cloudOffloaded) {
    return '${e.model.id} on ${e.provider} is reachable through a local '
        'daemon but executes in the provider cloud; it is not on-device '
        'capacity.';
  }
  if (e.local) {
    final readiness = switch (e.localReadiness) {
      'loaded' => 'loaded and ready now',
      'cold' => 'installed locally; cold start may be required',
      _ => 'reported in runtime inventory; load state is unknown',
    };
    final evidence = _localModelEvidence(e.model);
    final fit = _localHardwareFitReason(e.hardwareFit);
    final measured = e.measuredEvidence == null
        ? ''
        : e.measuredEvidence!.measuredTokensPerSecond != null
            ? '; measured pass via fitr (${e.measuredEvidence!.measuredTokensPerSecond!.toStringAsFixed(0)} tok/s)'
            : '; measured pass via fitr';
    return '${e.model.id} (local-runtime entry) is $readiness'
        '${evidence.isEmpty ? '' : ' (${evidence.join(', ')})'}'
        '${fit == null ? '' : '; $fit'}$measured '
        'and has no tracked subscription window; verify execution location and '
        'cost separately.';
  }
  final h = e.headroomPercent?.round();
  final tier = e.model.tier ?? 'available';
  if (expiringQuota != null) {
    return '${e.model.id} on ${e.provider} uses included quota projected to '
        'expire ${expiringQuota.wastedAtReset.round()}% unused at reset'
        '${h == null ? '' : ' ($h% free)'}.';
  }
  if (!e.quotaBacked) {
    return '${e.model.id} on ${e.provider} is available under the unrestricted '
        'budget, but included quota is not proven'
        '${h == null ? '' : ' ($h% measured headroom)'}.';
  }
  return '${e.model.id} on ${e.provider} - lightest $tier tier with budget'
      '${h == null ? '' : ' ($h% free)'}.';
}

List<String> _localModelEvidence(ModelInfo model) {
  final evidence = <String>[];
  if (model.loaded && model.vramBytes != null) {
    evidence.add('${formatCompactBytes(model.vramBytes!)} GPU resident');
  } else if (!model.loaded && model.sizeBytes != null) {
    evidence.add('${formatCompactBytes(model.sizeBytes!)} on disk');
  }
  if (model.contextTokens != null) {
    final contextKind = !model.loadedStateKnown
        ? 'declared context; running context unverified'
        : model.loaded
            ? 'running context'
            : 'max context';
    evidence.add(
      '${formatContextTokens(model.contextTokens!)} $contextKind',
    );
  }
  if (model.quant != null) evidence.add(model.quant!);
  return evidence;
}

String? _localHardwareFitReason(LocalModelHardwareFit? fit) {
  if (fit == null || fit.status == LocalHardwareFitStatus.loaded) return null;
  final estimate = fit.estimatedMemoryBytes;
  if (fit.status == LocalHardwareFitStatus.unknown) {
    if (fit.basis == 'load_state_unreported') {
      return 'hardware fit is unknown because runtime load state is unavailable';
    }
    return estimate == null
        ? 'hardware fit is unknown because model size is unavailable'
        : 'hardware fit is unknown because machine capacity is unavailable '
            '(${formatCompactBytes(estimate)} estimated)';
  }
  final pool = fit.basis == 'gpu_memory' ? 'GPU memory' : 'system RAM';
  final capacity = fit.availableBytes == null
      ? '${formatCompactBytes(fit.totalBytes!)} total'
      : '${formatCompactBytes(fit.availableBytes!)} available of '
          '${formatCompactBytes(fit.totalBytes!)}';
  final label = switch (fit.status) {
    LocalHardwareFitStatus.comfortable => 'comfortable',
    LocalHardwareFitStatus.tight => 'tight',
    LocalHardwareFitStatus.constrained => 'constrained',
    _ => fit.status.wireName,
  };
  return '$label metadata-only hardware fit '
      '(${formatCompactBytes(estimate!)} estimated against $capacity $pool)';
}

/// One model a requirement filter rejected. [local] stays off the JSON wire.
class ModelExclusion {
  final String model;
  final String provider;
  final String gate;
  final bool local;

  const ModelExclusion(this.model, this.provider, this.gate, this.local);

  Map<String, dynamic> toJson() => {
        'model': model,
        'provider': provider,
        'gate': gate,
      };
}

/// A concrete-model recommendation for a task profile.
class ModelSuggestion {
  /// The recommended model, or null when none with budget meets the profile.
  final ModelEntry? recommended;

  /// All qualifying models in recommendation order (best first).
  final List<ModelEntry> ranked;

  /// Budget envelope applied before ranking.
  final ModelBudgetPolicy budgetPolicy;

  /// One-line human explanation.
  final String reason;

  /// True when the recommendation was allowed to prefer soon-expiring included
  /// quota over a local model.
  final bool useExpiringQuota;

  /// The waste floor used for opt-in expiring-quota preference.
  final double expiringQuotaThresholdPercent;

  /// The reset horizon used for opt-in expiring-quota preference.
  final int expiringQuotaMaxHours;

  /// Evidence used when the recommendation preferred expiring included quota.
  final ExpiringQuotaSignal? expiringQuotaUsed;

  /// Requirement failures when [ranked] is empty because every generation model
  /// missed a filter. Empty for a successful pick, a drift refusal, or a fleet
  /// with no generation models.
  final List<ModelExclusion> excluded;

  const ModelSuggestion(
    this.recommended,
    this.ranked,
    this.reason, {
    this.budgetPolicy = ModelBudgetPolicy.any,
    this.useExpiringQuota = false,
    this.expiringQuotaThresholdPercent = kDefaultExpiringQuotaWasteThreshold,
    this.expiringQuotaMaxHours = kDefaultExpiringQuotaMaxHours,
    this.expiringQuotaUsed,
    this.excluded = const [],
  });

  Map<String, dynamic> toJson(int now) => {
        'schema': 'quotabot.suggest_model.v1',
        'generated_at': now,
        'budget_policy': budgetPolicy.wireName,
        if (useExpiringQuota) ...{
          'use_expiring_quota': true,
          'expiring_quota_threshold_percent': expiringQuotaThresholdPercent,
          'expiring_quota_max_hours': expiringQuotaMaxHours,
        },
        'recommended': recommended?.toJson(),
        if (expiringQuotaUsed != null)
          'expiring_quota': expiringQuotaUsed!.toJson(),
        'reason': reason,
        if (excluded.isNotEmpty)
          'excluded': excluded.take(20).map((e) => e.toJson()).toList(),
        'ranked': ranked.map((e) => e.toJson()).toList(),
      };
}

/// Recommends one concrete model for a task: available first, optional expiring
/// included quota, local-runtime readiness, provider-declared tier, then
/// headroom. Pure.
ModelSuggestion suggestModel(
  List<ProviderQuota> snapshot,
  int now, {
  Map<String, List<ModelInfo>> catalog = const {},
  ModelRequirements requirements = kDefaultModelSuggestionRequirements,
  bool useExpiringQuota = false,
  Map<String, ExpiringQuotaSignal> expiringQuotaByProvider = const {},
  double expiringQuotaThresholdPercent = kDefaultExpiringQuotaWasteThreshold,
  int expiringQuotaMaxHours = kDefaultExpiringQuotaMaxHours,
  Map<String, FitrModelEvidence> fitrEvidence = const {},
}) {
  final matched = buildModelRegistry(
    snapshot,
    now,
    catalog: catalog,
    requirements: requirements,
    fitrEvidence: fitrEvidence,
  )..sort((a, b) => _recommendCompare(
        a,
        b,
        expiringQuotaByProvider: expiringQuotaByProvider,
      ));
  // A model the source declares as non-text cannot serve a generation
  // request, so it is never a routing candidate. It stays visible in listings,
  // which are inspection rather than a recommendation. An undeclared kind is
  // never treated as non-generative.
  final ranked = [
    for (final e in matched)
      if (e.model.embedding != true && e.model.textGeneration != false) e
  ];
  final nonGenerationOnly = ranked.isEmpty && matched.isNotEmpty;
  final embeddingOnly = nonGenerationOnly &&
      matched.every((entry) => entry.model.embedding == true);
  ModelEntry? pick;
  for (final e in ranked) {
    if (e.available) {
      pick = e;
      break;
    }
  }
  final exclusions =
      ranked.isEmpty && !nonGenerationOnly && !requirements.isEmpty
          ? _requirementExclusions(snapshot, now, catalog, requirements)
          : const <ModelExclusion>[];
  final drifted = snapshot.any((quota) => quota.driftReason != null);
  final reason = pick == null
      ? (ranked.isEmpty
          ? nonGenerationOnly
              ? 'The only models that match are ${embeddingOnly ? 'embedding models' : 'non-text deployments'}, which cannot '
                  'serve a generation request.'
              : drifted
                  ? 'Provider drift leaves no trusted model-budget evidence; run '
                      'quotabot verify before routing.'
                  : exclusions.isNotEmpty
                      ? _exclusionReason(exclusions, requirements)
                      : 'No model meets the requirements; relax them or connect a provider.'
          : ranked.every((entry) => entry.driftReason != null)
              ? 'Models match, but provider drift leaves only stale '
                  'last-trusted quota evidence; run quotabot verify before '
                  'routing.'
              : ranked.any((entry) =>
                      !entry.stale &&
                      entry.driftReason == null &&
                      entry.requestAdmission.blocksRequests &&
                      (entry.headroomPercent ?? 0) > kSpentHeadroomFloor)
                  ? 'Models match, but request admission is denied or unresolved '
                      'for routes with measured quota. Check the provider before '
                      'retrying.'
                  : 'Models match but none has budget right now; wait for a reset.')
      : _recommendReason(
          pick,
          expiringQuota: _entryExpiringSignal(
            pick,
            expiringQuotaByProvider,
          ),
        );
  return ModelSuggestion(
    pick,
    ranked,
    reason,
    budgetPolicy: requirements.budgetPolicy,
    useExpiringQuota: useExpiringQuota,
    expiringQuotaThresholdPercent: expiringQuotaThresholdPercent,
    expiringQuotaMaxHours: expiringQuotaMaxHours,
    expiringQuotaUsed: pick == null
        ? null
        : _entryExpiringSignal(pick, expiringQuotaByProvider),
    excluded: pick == null &&
            ranked.isEmpty &&
            !nonGenerationOnly &&
            !drifted &&
            exclusions.isNotEmpty
        ? exclusions
        : const [],
  );
}

List<ModelExclusion> _requirementExclusions(
  List<ProviderQuota> snapshot,
  int now,
  Map<String, List<ModelInfo>> catalog,
  ModelRequirements requirements,
) {
  final all = buildModelRegistry(snapshot, now, catalog: catalog);
  final found = <ModelExclusion>[];
  for (final entry in all) {
    if (entry.model.embedding == true || entry.model.textGeneration == false) {
      continue;
    }
    final gate = requirementGate(entry, requirements);
    if (gate == null) continue;
    found.add(ModelExclusion(
      entry.model.id,
      entry.provider,
      gate,
      entry.local,
    ));
  }
  return found;
}

String _exclusionReason(
  List<ModelExclusion> excluded,
  ModelRequirements requirements,
) {
  final first = excluded.first;
  final detail = switch (first.gate) {
    'budget' =>
      'it is outside the ${requirements.budgetPolicy.wireName} budget',
    'context' => 'its context is below the requested floor',
    'tools' => 'it does not declare tools',
    'vision' => 'it does not declare vision',
    'reasoning' => 'it does not declare reasoning',
    'tier' => first.local && requirements.tierFloor != null
        ? 'local models have no tier, so a tier floor such as --task=hard excludes them'
        : requirements.tierFloor != null
            ? 'its tier is below ${requirements.tierFloor}'
            : 'its tier is above the requested ceiling',
    _ => 'it failed the ${first.gate} requirement',
  };
  final more = excluded.length - 1;
  final extra = more == 0 ? '' : ' $more more also failed.';
  return '${first.model} on ${first.provider} was excluded: $detail.$extra '
      'Try --task=simple or --budget=local --require-tools, or connect a provider.';
}
