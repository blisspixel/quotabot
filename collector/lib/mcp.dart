/// Response builders and JSON-Schema declarations for the quotabot MCP server
/// (`bin/mcp_server.dart`).
///
/// These are kept out of the bin, free of stdio and clock access, so the
/// response shapes and their output schemas can be unit tested directly and the
/// server itself stays a thin wiring shell (the repo's pure-core / thin-I/O
/// rule). Every builder takes an already-collected snapshot plus the current
/// epoch and returns a JSON-serializable map.
///
/// Each `*OutputSchema` is deliberately fail-soft. It documents the stable
/// fields agents depend on but never rejects a legitimate response: nullable
/// fields are typed `union(T, null)`, only always-present fields are marked
/// required, and additive fields are allowed (additionalProperties stays open).
/// This matters because the MCP server validates a tool's structuredContent
/// against its declared schema and turns any mismatch into a hard error; an
/// over-strict schema would break the fail-soft routing contract.
library;

import 'dart:async';
import 'dart:convert';

import 'package:mcp_dart/mcp_dart.dart';

import 'alerts.dart';
import 'analysis.dart';
import 'bounded_snapshot.dart';
import 'decision.dart';
import 'expiring_single_flight.dart';
import 'fitr_evidence.dart';
import 'identifiers.dart';
import 'leases.dart';
import 'litellm_metrics.dart';
import 'model_catalog.dart';
import 'models.dart';
import 'profiles.dart';
import 'provider_filters.dart';
import 'refresh_timer.dart';
import 'registry.dart';
import 'routing_context.dart';
import 'schema_contracts.dart';
import 'util.dart';

export 'bounded_snapshot.dart'
    show
        BoundedQuotaSnapshot,
        BoundedSnapshotProvider,
        CachedQuotaSnapshot,
        CachedSnapshotProvider,
        defaultBoundedSnapshotMaxAgeSeconds,
        emptyCachedSnapshot;
export 'expiring_single_flight.dart' show SnapshotAnswerSource;

const quotabotMcpName = 'quotabot';
const quotabotMcpVersion = '0.17.0';
const quotasCurrentResourceUri = 'quotas://current';
const quotasAlertsResourceUri = 'quotas://alerts';

/// A schema that accepts [schema] or an explicit null, for nullable fields.
JsonSchema _nullable(JsonSchema schema) =>
    JsonSchema.union([schema, JsonSchema.nullValue()]);

/// Full normalized quota snapshot. Shared by the `list_quotas` tool and the
/// `quotas://current` resource so both speak the exact same shape.
Map<String, dynamic> quotasSnapshot(
  List<ProviderQuota> providers,
  int now, {
  String? profile,
  String? accountFilter,
  String? error,
}) =>
    {
      'schema': quotabotV1SchemaId,
      if (profile != null) 'profile': profile,
      if (accountFilter != null) 'account_filter': accountFilter,
      if (error != null) 'error': error,
      'generated_at': now,
      'providers': providers.map((p) => p.toJson()).toList(),
    };

/// The connected provider with the most remaining headroom right now, or a
/// `{provider: null, reason: ...}` shape when nothing is usable.
Map<String, dynamic> mostHeadroomResponse(
  List<ProviderQuota> providers,
  int now,
) {
  final best = providerWithMostHeadroom(providers, now);
  if (best == null) {
    return {
      'schema': quotabotHeadroomV1SchemaId,
      'as_of': now,
      'provider': null,
      'reason': 'no live quota available',
    };
  }
  final a = providerCheckAvailability(best, now);
  return {
    'schema': quotabotHeadroomV1SchemaId,
    'as_of': now,
    'provider': best.provider,
    'account': best.account,
    'source_class': best.sourceClass.wireName,
    'headroom_percent': a.headroom,
    'resets_at': a.resetsAt,
    'stale': best.stale,
  };
}

/// The full routing recommendation, ranked alternatives, and guaranteed
/// fallback. [burnStatsByProvider] supplies each provider's recent burn and its
/// uncertainty; pass an empty map to rank on raw headroom.
Map<String, dynamic> suggestResponse(
  List<ProviderQuota> providers,
  int now, {
  Map<String, BurnStat> burnStatsByProvider = const {},
  List<RouteLease> activeLeases = const [],
  bool leaseStoreAvailable = true,
  String? leaseStoreReason,
  bool preferLocal = false,
  bool quotaStretch = false,
  double quotaStretchThreshold = kDefaultQuotaStretchThreshold,
  Map<String, double> costPenaltyByProvider = const {},
  double costWeight = kDefaultRoutingCostWeight,
  Map<String, double> pipePenaltyByProvider = const {},
  Map<String, List<ModelInfo>> catalog = kModelCatalog,
  ModelRequirements? routeRequirements,
  List<String> preferenceOrder = const [],
  Map<String, FitrModelEvidence> fitrEvidence = const {},
  String snapshotSource = 'live',
  int? snapshotAsOf,
  bool? snapshotStale,
}) {
  final response = decide(
    providers,
    now,
    context: providerRouteDecisionContext(
      providers,
      now,
      burnStatsByProvider: burnStatsByProvider,
      activeLeases: activeLeases,
      preferLocal: preferLocal,
      quotaStretch: quotaStretch,
      quotaStretchThreshold: quotaStretchThreshold,
      costPenaltyByProvider: costPenaltyByProvider,
      costWeight: costWeight,
      pipePenaltyByProvider: pipePenaltyByProvider,
      catalog: catalog,
      routeRequirements: routeRequirements,
      preferenceOrder: preferenceOrder,
      fitrEvidence: fitrEvidence,
      snapshotSource: snapshotSource,
      snapshotAsOf: snapshotAsOf,
      snapshotStale: snapshotStale,
    ),
  ).route.toJson();
  response['active_leases'] = leaseDiscounts(activeLeases)
      .where(
        (discount) => providers.any(
          (provider) =>
              provider.provider == discount.provider &&
              provider.account == discount.account,
        ),
      )
      .map((discount) => discount.toJson())
      .toList();
  response['lease_store_available'] = leaseStoreAvailable;
  if (!leaseStoreAvailable && leaseStoreReason != null) {
    response['lease_store_reason'] = leaseStoreReason;
  }
  return response;
}

Map<String, dynamic> alertsSnapshot(
  List<QuotaAlert> alerts,
  int now, {
  int? lastAlertAt,
}) =>
    {
      'schema': 'quotabot.alerts.v1',
      'generated_at': now,
      'last_alert_at': lastAlertAt,
      'alerts': alerts.map((alert) => alert.toJson()).toList(),
    };

Map<String, dynamic> decideNowResponse(
  CachedQuotaSnapshot cached,
  int now, {
  int maxAgeSeconds = 300,
  Map<String, BurnStat> burnStatsByProvider = const {},
  List<RouteLease> activeLeases = const [],
  bool leaseStoreAvailable = true,
  String? leaseStoreReason,
  bool preferLocal = false,
  bool quotaStretch = false,
  double quotaStretchThreshold = kDefaultQuotaStretchThreshold,
  Map<String, double> costPenaltyByProvider = const {},
  double costWeight = kDefaultRoutingCostWeight,
  Map<String, double> pipePenaltyByProvider = const {},
  Map<String, List<ModelInfo>> catalog = kModelCatalog,
  ModelRequirements? routeRequirements,
  List<String> preferenceOrder = const [],
  Map<String, FitrModelEvidence> fitrEvidence = const {},
}) {
  final age = cached.asOf == null
      ? null
      : (now - cached.asOf!).clamp(0, 1 << 31).toInt();
  final providers = cached.providers
      .map((provider) => cacheOnlyProvider(provider, now, maxAgeSeconds))
      .toList(growable: false);
  final stale = isSnapshotStaleAt(
    providers,
    cached.asOf,
    age,
    now,
    maxAgeSeconds,
  );
  // Same decide front door as suggest_provider so cache-only routing cannot
  // drift from the live recommendation engine (preference, capability, cost).
  final suggestion = decide(
    providers,
    now,
    context: providerRouteDecisionContext(
      providers,
      now,
      burnStatsByProvider: burnStatsByProvider,
      activeLeases: activeLeases,
      preferLocal: preferLocal,
      quotaStretch: quotaStretch,
      quotaStretchThreshold: quotaStretchThreshold,
      costPenaltyByProvider: costPenaltyByProvider,
      costWeight: costWeight,
      pipePenaltyByProvider: pipePenaltyByProvider,
      catalog: catalog,
      routeRequirements: routeRequirements,
      preferenceOrder: preferenceOrder,
      fitrEvidence: fitrEvidence,
      snapshotSource: cached.source,
      snapshotAsOf: cached.asOf,
      snapshotStale: stale,
    ),
  ).route.toJson();
  return {
    'schema': 'quotabot.decision.v1',
    'as_of': now,
    'decision_code': suggestion['decision_code'],
    'risk_z': suggestion['risk_z'],
    'routing_policy': suggestion['routing_policy'],
    'quota_stretch_threshold_percent':
        suggestion['quota_stretch_threshold_percent'],
    'waste_weight': suggestion['waste_weight'],
    'waste_threshold_percent': suggestion['waste_threshold_percent'],
    'waste_max_hours': suggestion['waste_max_hours'],
    'cost_weight': suggestion['cost_weight'],
    'source': cached.source,
    'snapshot_as_of': cached.asOf,
    'snapshot_age_seconds': age,
    'snapshot_stale': stale,
    'snapshot_stale_scope': RouteSnapshotReceipt.staleScope,
    'max_age_seconds': maxAgeSeconds,
    'recommended': suggestion['recommended'],
    'reason': suggestion['reason'],
    'explanation': suggestion['explanation'],
    'using_local_fallback': suggestion['using_local_fallback'],
    'fallback': suggestion['fallback'],
    'ranked': suggestion['ranked'],
    'receipt': suggestion['receipt'],
    'active_leases': leaseDiscounts(activeLeases)
        .where(
          (discount) => cached.providers.any(
            (provider) =>
                provider.provider == discount.provider &&
                provider.account == discount.account,
          ),
        )
        .map((discount) => discount.toJson())
        .toList(),
    'lease_store_available': leaseStoreAvailable,
    if (!leaseStoreAvailable && leaseStoreReason != null)
      'lease_store_reason': leaseStoreReason,
  };
}

/// Builds a [ModelRequirements] from `list_models` tool arguments: a coarse
/// `task` profile overlaid with explicit capability/tier/budget filters.
({ModelRequirements requirements, String? error}) _requirementsFromArgs(
    Map<String, dynamic> args,
    {ModelBudgetPolicy defaultBudgetPolicy = ModelBudgetPolicy.any}) {
  final rawBudget = args['budget'];
  final budget = rawBudget == null
      ? defaultBudgetPolicy
      : rawBudget is String && rawBudget.trim().isNotEmpty
          ? modelBudgetPolicyFromName(rawBudget.trim().toLowerCase())
          : null;
  if (budget == null) {
    final label = rawBudget == null ? 'null' : jsonEncode(rawBudget);
    return (
      requirements: const ModelRequirements(),
      error: 'unknown budget policy: $label',
    );
  }

  const taskChoices = {'simple', 'standard', 'hard', 'complex', 'reasoning'};
  final rawTask = args['task'];
  final task = rawTask is String ? rawTask.trim().toLowerCase() : null;
  if (rawTask != null &&
      (task == null || task.isEmpty || !taskChoices.contains(task))) {
    return (
      requirements: const ModelRequirements(),
      error: 'task must be simple, standard, hard, complex, or reasoning',
    );
  }

  final rawContext = args['min_context'];
  final contextValue = rawContext is num ? rawContext.toDouble() : null;
  final minContext = contextValue == null ||
          !contextValue.isFinite ||
          contextValue != contextValue.truncateToDouble()
      ? null
      : contextValue.toInt();
  if (rawContext != null &&
      (minContext == null || minContext <= 0 || minContext > 1 << 31)) {
    return (
      requirements: const ModelRequirements(),
      error: 'min_context must be a positive integer up to ${1 << 31}',
    );
  }

  const tiers = {'light': 0, 'standard': 1, 'flagship': 2};
  final rawTierFloor = args['tier_floor'];
  final rawTierCeiling = args['tier_ceiling'];
  final tierFloor =
      rawTierFloor is String ? rawTierFloor.trim().toLowerCase() : null;
  final tierCeiling =
      rawTierCeiling is String ? rawTierCeiling.trim().toLowerCase() : null;
  if (rawTierFloor != null && !tiers.containsKey(tierFloor)) {
    return (
      requirements: const ModelRequirements(),
      error: 'tier_floor must be light, standard, or flagship',
    );
  }
  if (rawTierCeiling != null && !tiers.containsKey(tierCeiling)) {
    return (
      requirements: const ModelRequirements(),
      error: 'tier_ceiling must be light, standard, or flagship',
    );
  }
  if (tierFloor != null &&
      tierCeiling != null &&
      tiers[tierFloor]! > tiers[tierCeiling]!) {
    return (
      requirements: const ModelRequirements(),
      error: 'tier_floor cannot be higher than tier_ceiling',
    );
  }

  final explicit = ModelRequirements(
    minContextTokens: minContext,
    requireTools: args['require_tools'] == true,
    requireVision: args['require_vision'] == true,
    requireReasoning: args['require_reasoning'] == true,
    tierFloor: tierFloor,
    tierCeiling: tierCeiling,
    budgetPolicy: budget,
  );
  return (
    requirements: taskProfile(task).merge(explicit),
    error: null,
  );
}

bool _hasRequirementArgs(Map<String, dynamic> args) {
  const keys = {
    'task',
    'min_context',
    'require_tools',
    'require_vision',
    'require_reasoning',
    'tier_floor',
    'tier_ceiling',
    'budget',
  };
  return keys.any((key) {
    final value = args[key];
    if (value == null) return false;
    if (value is bool) return value;
    if (value is String) return value.trim().isNotEmpty;
    return true;
  });
}

({ModelRequirements? requirements, String? error}) _routeRequirementsFromArgs(
  Map<String, dynamic> args,
) {
  if (!_hasRequirementArgs(args)) {
    return (requirements: null, error: null);
  }
  final parsed = _requirementsFromArgs(
    args,
    defaultBudgetPolicy: ModelBudgetPolicy.any,
  );
  if (parsed.error != null) {
    return (requirements: null, error: parsed.error);
  }
  if (parsed.requirements.isEmpty && args['budget'] == null) {
    return (requirements: null, error: null);
  }
  final requirements = args['budget'] == null
      ? const ModelRequirements(budgetPolicy: ModelBudgetPolicy.quota)
          .merge(parsed.requirements)
      : parsed.requirements;
  return (requirements: requirements, error: null);
}

/// Whether a single named provider has quota available now, or an
/// `{error: 'unknown provider'}` shape when it is not connected.
Map<String, dynamic> availabilityResponse(
  List<ProviderQuota> providers,
  int now,
  Object? providerId,
  Object? accountId,
) {
  final parsedProvider = parseExactProviderSelector(providerId);
  final parsedAccount = parseExactAccountSelector(accountId);
  final name = parsedProvider.value;
  final account = parsedAccount.value;
  final argumentError = parsedProvider.error ??
      (name == null ? 'provider is required' : null) ??
      parsedAccount.error;
  if (argumentError != null) {
    return {
      'schema': quotabotCheckV1SchemaId,
      'as_of': now,
      'provider': name,
      if (account != null) 'account': account,
      'error': argumentError,
    };
  }
  final matches = providers.where((q) {
    if (q.provider != name) return false;
    return true;
  });
  final q = bestProviderAccountForCheck(
    matches,
    now,
    account: account,
  );
  if (q == null) {
    return {
      'schema': quotabotCheckV1SchemaId,
      'as_of': now,
      'provider': name,
      if (account != null) 'account': account,
      'error':
          account == null ? 'unknown provider' : 'unknown provider/account',
    };
  }
  final a = providerCheckAvailability(q, now);
  return {
    'schema': quotabotCheckV1SchemaId,
    'as_of': now,
    'provider': q.provider,
    'account': q.account,
    'source_class': q.sourceClass.wireName,
    'available': q.isLocal ? isLocalRuntimeAvailableAt(q, now) : a.available,
    if (!q.isLocal && a.partialPool) 'partial_pool': true,
    if (q.requestAdmission != RequestAdmission.notReported)
      'request_admission': q.requestAdmission.wireName,
    'headroom_percent': a.headroom,
    'resets_at': a.resetsAt,
    'stale': q.stale,
    if (q.error?.isNotEmpty == true) 'error': q.error,
    if (q.driftReason != null) 'drift_reason': q.driftReason,
    if (q.driftObservedAt != null) 'drift_observed_at': q.driftObservedAt,
    if (q.pendingConfirmationReason != null)
      'pending_confirmation_reason': q.pendingConfirmationReason,
    if (q.pendingConfirmationObservedAt != null)
      'pending_confirmation_observed_at': q.pendingConfirmationObservedAt,
  };
}

/// One rolling window inside a provider entry.
final _windowSchema = JsonSchema.object(
  description: 'A rolling limit window (e.g. 5h or weekly).',
  properties: {
    'label': JsonSchema.string(description: 'Short label, e.g. "5h".'),
    'used_percent':
        JsonSchema.number(description: 'Percent consumed (0..100).'),
    'used':
        JsonSchema.number(description: 'Absolute used count, when reported.'),
    'limit':
        JsonSchema.number(description: 'Absolute limit, paired with used.'),
    'resets_at': JsonSchema.integer(description: 'Reset epoch seconds.'),
  },
  required: ['label'],
);

/// One per-model quota entry, either an exhaustive model-facing gate such as
/// Antigravity or a sparse scoped overlay such as Claude Fable. Codex Spark
/// is the same overlay in JSON and doctor, not on the default glance.
/// Multiple gates can refer to one provider pool and must never be summed. The
/// shared `windows` summary stays the provider headline.
final _requestAdmissionSchema = JsonSchema.string(
  description: 'Provider request admission, independent of measured usage.',
  enumValues: RequestAdmission.wireValues,
);

final _modelQuotaSchema = JsonSchema.object(
  description: 'Per-model quota, when a provider meters models separately.',
  properties: {
    'model': JsonSchema.string(description: 'Provider model name.'),
    'request_admission': _requestAdmissionSchema,
    'used_percent': JsonSchema.number(
        description: 'Percent of the pool consumed (0..100).'),
    'resets_at': JsonSchema.integer(description: 'Reset epoch seconds.'),
    'window_label': JsonSchema.string(
      description: 'Provider window identity for this scoped quota.',
      minLength: 1,
      maxLength: kMaxModelQuotaWindowLabelCharacters,
      pattern: r'^\S(?:[\s\S]*\S)?$',
    ),
    'category':
        JsonSchema.string(description: 'Provider speed label, e.g. "Fast".'),
    'note':
        JsonSchema.string(description: 'Provider badge, e.g. "Limited time".'),
  },
  required: ['model'],
);

final _sourceClassSchema = JsonSchema.string(
  description: 'Normalized provenance class for the provider observation.',
  enumValues: ProviderSourceClass.wireValues,
);

final _localHardwareSchema = JsonSchema.object(
  description: 'Passive memory capacity for a reachable local runtime.',
  properties: {
    'as_of': JsonSchema.integer(description: 'Capture epoch seconds.'),
    'system_memory_total_bytes': JsonSchema.integer(),
    'system_memory_available_bytes': JsonSchema.integer(),
    'gpu_memory_total_bytes': JsonSchema.integer(
      description: 'Total memory on the largest single observed GPU.',
    ),
    'gpu_memory_available_bytes': JsonSchema.integer(
      description: 'Free memory on that same GPU.',
    ),
    'gpu_utilization_percent': JsonSchema.integer(
      description: 'Host GPU activity from 0 through 100, when supported.',
    ),
    'gpu_count': JsonSchema.integer(),
    'gpu_name': JsonSchema.string(
      description: 'Display name of the selected GPU, when reported.',
    ),
  },
  required: ['as_of'],
);

final _creditBalanceSchema = JsonSchema.object(
  description:
      'Optional non-window credit or prepaid currency balance reported separately from included windows.',
  properties: {
    'amount': JsonSchema.number(description: 'Non-negative balance amount.'),
    'unit': JsonSchema.string(description: 'Unit label (e.g. credits, USD).'),
    'currency': JsonSchema.string(description: 'Optional 3-letter currency.'),
    'scope': JsonSchema.string(enumValues: PoolScope.wireValues),
    'meter_type': JsonSchema.string(enumValues: PoolMeterType.wireValues),
    'paid_continuation':
        JsonSchema.string(enumValues: PaidContinuationMode.wireValues),
    'source': JsonSchema.string(description: 'Balance evidence source.'),
    'as_of': JsonSchema.integer(description: 'Capture epoch seconds.'),
    'expires_at': JsonSchema.integer(description: 'Optional expiry epoch.'),
    'spend_class':
        JsonSchema.string(description: 'Spend domain classification.'),
  },
  required: [
    'amount',
    'unit',
    'scope',
    'meter_type',
    'paid_continuation',
    'source',
    'as_of',
    'spend_class',
  ],
);

/// One provider entry inside a snapshot.
final _providerSchema = JsonSchema.object(
  description: 'A provider snapshot. Unlisted fields may be added over time.',
  properties: {
    'provider': JsonSchema.string(description: 'Stable provider id.'),
    'request_admission': _requestAdmissionSchema,
    'display_name': JsonSchema.string(description: 'Human display name.'),
    'account': JsonSchema.string(),
    'plan': JsonSchema.string(),
    'plan_evidence_source': JsonSchema.string(
      description: 'Where the plan label came from. host_credential is local '
          'diagnostic context; provider_metadata is current provider evidence.',
      enumValues: ProviderPlanEvidenceSource.wireValues,
    ),
    'plan_evidence_as_of': JsonSchema.integer(
      description: 'Epoch seconds when the plan label was captured.',
    ),
    'source_class': _sourceClassSchema,
    'kind': JsonSchema.string(description: '"subscription" or "local".'),
    'ok': JsonSchema.boolean(description: 'False when the read failed.'),
    'error': JsonSchema.string(description: 'Why a read failed, when it did.'),
    'as_of': JsonSchema.integer(description: 'Capture epoch seconds.'),
    'stale': JsonSchema.boolean(description: 'True when served from cache.'),
    'suspect': JsonSchema.string(
      description: 'Legacy non-fatal drift-canary annotation on a fresh read; '
          'current drift rejection uses drift_reason instead.',
    ),
    'drift_reason': JsonSchema.string(
      description: 'Why fresh provider evidence was rejected. Existing windows '
          'are stale last-trusted quota; a legacy quarantine can have none.',
    ),
    'drift_observed_at': JsonSchema.integer(
      description: 'Epoch seconds when provider drift was detected.',
    ),
    'per_machine': JsonSchema.boolean(
      description: 'True when the read reflects only this machine, not the '
          'account across all devices (a local-only source that can undercount).',
    ),
    'windows': JsonSchema.array(items: _windowSchema),
    'credit_balance': _creditBalanceSchema,
    'local_hardware': _localHardwareSchema,
    'model_quotas': JsonSchema.array(items: _modelQuotaSchema),
  },
  required: ['provider', 'account', 'source_class'],
);

final _deadlineMsProperty = JsonSchema.integer(
  description: 'Deadline ms (100..30000).',
);

final Map<String, JsonSchema> _deadlineMetaProperties = {
  'answered_from': JsonSchema.string(
    description: '"live", "partial", or "cache" when deadline_ms is used.',
    enumValues: const ['live', 'partial', 'cache'],
  ),
  'refreshing_providers': JsonSchema.array(
    items: JsonSchema.string(),
    description: 'Provider ids still refreshing in the background.',
  ),
  'snapshot_as_of': _nullable(JsonSchema.integer(
    description: 'Capture epoch seconds of the bounded snapshot.',
  )),
  'snapshot_age_seconds': _nullable(JsonSchema.integer(
    description: 'Seconds since snapshot_as_of.',
  )),
  'snapshot_stale': JsonSchema.boolean(
    description: 'Whether the bounded snapshot or any included row is stale.',
  ),
  'snapshot_stale_scope': JsonSchema.string(
    description: 'Scope of snapshot_stale: "snapshot".',
  ),
};

/// Output schema for `list_quotas` and the `quotas://current` resource.
final quotasSnapshotOutputSchema = JsonSchema.object(
  description: 'Normalized quota snapshot across all connected providers.',
  properties: {
    ..._deadlineMetaProperties,
    'schema':
        JsonSchema.string(description: 'Schema id, always "quotabot.v1".'),
    'generated_at':
        JsonSchema.integer(description: 'Epoch seconds when produced.'),
    'profile': JsonSchema.string(
      description: 'Named local profile applied to this snapshot, when any.',
    ),
    'account_filter': JsonSchema.string(
      description: 'Exact account filter applied to this snapshot, when any.',
    ),
    'error': JsonSchema.string(
      description: 'Set when a requested profile could not be loaded.',
    ),
    'providers': JsonSchema.array(
      description: 'One entry per connected provider.',
      items: _providerSchema,
    ),
  },
  required: ['schema', 'generated_at', 'providers'],
);

/// Output schema for `provider_with_most_headroom`.
/// Fields `_withProfileMeta` injects into every profile-aware tool response,
/// declared once so each output schema lists them instead of relying on
/// additive permissiveness.
final Map<String, JsonSchema> _profileMetaProperties = {
  'profile': JsonSchema.string(
    description: 'Named local profile applied to this response, when any.',
  ),
  'account_filter': JsonSchema.string(
    description: 'Exact account filter applied to this response, when any.',
  ),
  'error': JsonSchema.string(
    description: 'Profile, filter, or argument error note, when any.',
  ),
};

final mostHeadroomOutputSchema = JsonSchema.object(
  description: 'The connected provider with the most remaining headroom now.',
  properties: {
    ..._profileMetaProperties,
    ..._deadlineMetaProperties,
    'schema': JsonSchema.string(
      description: 'Schema id, always "quotabot.headroom.v1".',
    ),
    'as_of': JsonSchema.integer(description: 'Epoch seconds when produced.'),
    'provider': _nullable(JsonSchema.string(
      description: 'Provider id, or null when none is usable.',
    )),
    'account': JsonSchema.string(),
    'source_class': _sourceClassSchema,
    'headroom_percent': _nullable(JsonSchema.number(
      description: 'Remaining percent (0..100) of the binding window.',
    )),
    'resets_at': _nullable(JsonSchema.integer(
      description: 'Binding-window reset epoch seconds.',
    )),
    'stale': JsonSchema.boolean(),
    'reason': JsonSchema.string(
      description: 'Why there is no pick (only when provider is null).',
    ),
  },
  required: ['schema', 'as_of', 'provider'],
);

/// One ranked candidate inside a routing suggestion.
final _candidateSchema = JsonSchema.object(
  properties: {
    'request_admission': _requestAdmissionSchema,
    'provider': JsonSchema.string(),
    'account': JsonSchema.string(),
    'plan': JsonSchema.string(),
    'source_class': _sourceClassSchema,
    'local': JsonSchema.boolean(description: 'True for a local runtime.'),
    'headroom_percent': _nullable(JsonSchema.number(
      description:
          'Remaining percent for the provider binding-window quota gate.',
    )),
    'effective_headroom_percent': _nullable(JsonSchema.number(
      description: 'Headroom after discounting recent burn (and risk if set).',
    )),
    'lease_discount_percent': JsonSchema.number(
      description:
          'Temporary active lease discount applied to effective headroom.',
    ),
    'pipe_discount_percent': JsonSchema.number(
      description:
          'Recent LiteLLM or native pipe-health discount applied to effective headroom.',
    ),
    'burn_percent_per_hour': JsonSchema.number(),
    'burn_se_percent_per_hour': JsonSchema.number(
      description: 'Standard error of the burn estimate, when estimable.',
    ),
    'strand_probability': JsonSchema.number(
      description: 'Probability (0..1) the window is spent before it resets.',
    ),
    'confidence': JsonSchema.number(
      description: 'Trust in this candidate (0..1): freshness x sample '
          'adequacy x provenance confidence.',
    ),
    'routing_score': JsonSchema.number(
      description:
          'Confidence-weighted risk-adjusted runway score used to rank metered subscriptions.',
    ),
    'runway_hours': JsonSchema.number(
      description: 'Risk-adjusted runway hours before confidence is applied.',
    ),
    'projected_waste_percent': JsonSchema.number(
      description:
          'Included quota percent projected to expire unused at reset.',
    ),
    'waste_boost': JsonSchema.number(
      description: 'Use-it-or-lose-it multiplier applied to routing_score.',
    ),
    'cost_penalty': JsonSchema.number(
      description: 'Caller-supplied relative cost penalty for this provider.',
    ),
    'cost_discount': JsonSchema.number(
      description:
          'Multiplier applied to routing_score for explicit cost penalties.',
    ),
    'capability_limited': JsonSchema.boolean(
      description:
          'True when the default provider-route capability floor has no matching catalog model.',
    ),
    'capability_budget_limited': JsonSchema.boolean(
      description:
          'True when a matching capable model exists but its model budget gate is unavailable.',
    ),
    'binding_pool': JsonSchema.string(
      description: 'Stable label of the quota pool constraining this route.',
    ),
    'resets_at': JsonSchema.integer(
      description:
          'Reset epoch seconds for the route-limiting provider or model gate.',
    ),
    'stale': JsonSchema.boolean(),
    'drift_reason': JsonSchema.string(
      description: 'Why fresh provider evidence was rejected; this candidate '
          'is not routable and may have no trusted headroom.',
    ),
    'drift_observed_at': JsonSchema.integer(
      description: 'Epoch seconds when provider drift was detected.',
    ),
    'available': JsonSchema.boolean(),
    'local_readiness': JsonSchema.string(
      description: 'For local runtimes, "loaded" or "cold".',
    ),
  },
  required: [
    'provider',
    'account',
    'source_class',
    'local',
    'stale',
    'available'
  ],
);

final _leaseDiscountSchema = JsonSchema.object(
  description:
      'Active temporary routing reservations for one provider account.',
  properties: {
    'provider': JsonSchema.string(),
    'account': JsonSchema.string(),
    'discount_percent': JsonSchema.number(),
    'leases': JsonSchema.integer(),
    'expires_at': JsonSchema.integer(),
  },
  required: ['provider', 'account', 'discount_percent', 'leases'],
);

final _routeLeaseSchema = JsonSchema.object(
  description: 'A temporary local routing reservation.',
  properties: {
    'id': JsonSchema.string(),
    'provider': JsonSchema.string(),
    'account': JsonSchema.string(),
    'created_at': JsonSchema.integer(),
    'expires_at': JsonSchema.integer(),
    'weight_percent': JsonSchema.number(),
    'client': JsonSchema.string(),
    'idempotency_key': JsonSchema.string(),
  },
  required: [
    'id',
    'provider',
    'account',
    'created_at',
    'expires_at',
    'weight_percent',
  ],
);

/// The always-present fail-soft fallback inside a routing suggestion.
final _fallbackSchema = JsonSchema.object(
  properties: {
    'kind': JsonSchema.string(
      description: '"local", "soonest_reset", or "passthrough".',
    ),
    'provider': JsonSchema.string(),
    'resets_at': JsonSchema.integer(),
    'reason': JsonSchema.string(),
  },
  required: ['kind', 'reason'],
);

final _receiptAdjustmentSchema = JsonSchema.object(
  properties: {
    'kind': JsonSchema.string(),
    'operation': JsonSchema.string(),
    'value': JsonSchema.number(),
  },
  required: ['kind', 'operation', 'value'],
);

final _receiptCandidateSchema = JsonSchema.object(
  properties: {
    'request_admission': _requestAdmissionSchema,
    'provider': JsonSchema.string(),
    'account': JsonSchema.string(),
    'source_class': _sourceClassSchema,
    'spend_class': JsonSchema.string(),
    'spend_risk': JsonSchema.string(),
    'binding_pool': JsonSchema.string(),
    'raw_headroom_percent': _nullable(JsonSchema.number()),
    'effective_headroom_percent': _nullable(JsonSchema.number()),
    'evidence_as_of': JsonSchema.integer(),
    'evidence_age_seconds': JsonSchema.integer(),
    'resets_at': JsonSchema.integer(),
    'available': JsonSchema.boolean(),
    'stale': JsonSchema.boolean(),
    'confidence': JsonSchema.number(),
    'confidence_reasons': JsonSchema.array(items: JsonSchema.string()),
    'verdict': JsonSchema.string(),
    'verdict_reason': JsonSchema.string(),
    'adjustments': JsonSchema.array(items: _receiptAdjustmentSchema),
  },
  required: [
    'provider',
    'account',
    'source_class',
    'spend_class',
    'spend_risk',
    'raw_headroom_percent',
    'effective_headroom_percent',
    'evidence_as_of',
    'evidence_age_seconds',
    'available',
    'stale',
    'confidence_reasons',
    'verdict',
    'verdict_reason',
    'adjustments',
  ],
);

final _decisionReceiptSchema = JsonSchema.object(
  description:
      'Content-blind, replay-stable provenance for the routing decision.',
  properties: {
    'schema': JsonSchema.string(
      description: 'Schema id, always "quotabot.receipt.v1".',
    ),
    'decision_id': JsonSchema.string(),
    'as_of': JsonSchema.integer(),
    'outcome': JsonSchema.string(),
    'explanation': JsonSchema.string(),
    'snapshot': JsonSchema.object(
      properties: {
        'source': JsonSchema.string(),
        'as_of': _nullable(JsonSchema.integer()),
        'age_seconds': _nullable(JsonSchema.integer()),
        'stale': JsonSchema.boolean(),
        'stale_scope': JsonSchema.string(
          description: 'Scope of stale: always "snapshot". Envelope age or '
              'any unsafe provider can set it. Profile, account, and exclude '
              'filters can narrow that whole snapshot; candidates carry their '
              'own provider-level stale flags.',
        ),
      },
      required: [
        'source',
        'as_of',
        'age_seconds',
        'stale',
        'stale_scope',
      ],
    ),
    'policy': JsonSchema.object(
      properties: {
        'routing': JsonSchema.string(),
        'spend_order': JsonSchema.array(items: JsonSchema.string()),
        'comfort_threshold_percent': JsonSchema.number(),
        'quota_stretch_threshold_percent': JsonSchema.number(),
        'lead_hours': JsonSchema.number(),
        'risk_z': JsonSchema.number(),
      },
      required: [
        'routing',
        'spend_order',
        'comfort_threshold_percent',
        'quota_stretch_threshold_percent',
        'lead_hours',
        'risk_z',
      ],
    ),
    'winner': _nullable(_receiptCandidateSchema),
    'alternatives': JsonSchema.array(items: _receiptCandidateSchema),
    'fallback': _fallbackSchema,
  },
  required: [
    'schema',
    'decision_id',
    'as_of',
    'outcome',
    'explanation',
    'snapshot',
    'policy',
    'winner',
    'alternatives',
    'fallback',
  ],
);

/// Output schema for `suggest_provider`.
final suggestOutputSchema = JsonSchema.object(
  description: 'A routing recommendation with ranked alternatives and a '
      'guaranteed fallback.',
  properties: {
    ..._profileMetaProperties,
    ..._deadlineMetaProperties,
    'schema': JsonSchema.string(),
    'as_of':
        JsonSchema.integer(description: 'Epoch seconds the decision was made.'),
    'decision_code': JsonSchema.string(),
    'risk_z': JsonSchema.number(description: 'Risk aversion used (0 = mean).'),
    'routing_policy': JsonSchema.string(
      description: '"balanced", "local_first", or "quota_stretch".',
    ),
    'quota_stretch_threshold_percent': JsonSchema.number(
      description:
          'Bounded effective-headroom reserve used by quota_stretch (20..50).',
    ),
    'waste_weight': JsonSchema.number(
      description: 'Projected-waste multiplier weight used for ranking.',
    ),
    'waste_threshold_percent': JsonSchema.number(
      description: 'Projected-waste floor required before a route is boosted.',
    ),
    'waste_max_hours': JsonSchema.integer(
      description: 'Maximum reset horizon for projected-waste boosting.',
    ),
    'cost_weight': JsonSchema.number(
      description: 'Explicit cost-penalty weight used for ranking.',
    ),
    'recommended': _nullable(_candidateSchema),
    'reason': JsonSchema.string(),
    'explanation': JsonSchema.string(),
    'using_local_fallback': JsonSchema.boolean(),
    'fallback': _fallbackSchema,
    'ranked': JsonSchema.array(items: _candidateSchema),
    'active_leases': JsonSchema.array(items: _leaseDiscountSchema),
    'lease_store_available': JsonSchema.boolean(
      description: 'Whether active_leases is a trusted complete local read.',
    ),
    'lease_store_reason': JsonSchema.string(),
    'receipt': _decisionReceiptSchema,
  },
  required: [
    'schema',
    'decision_code',
    'reason',
    'explanation',
    'using_local_fallback',
    'fallback',
    'ranked',
    'lease_store_available',
    'receipt',
  ],
);

final decideNowOutputSchema = JsonSchema.object(
  description:
      'A cache-only routing decision that never forces live collection.',
  properties: {
    ..._profileMetaProperties,
    'schema': JsonSchema.string(),
    'as_of': JsonSchema.integer(),
    'decision_code': JsonSchema.string(),
    'risk_z': JsonSchema.number(),
    'routing_policy': JsonSchema.string(),
    'quota_stretch_threshold_percent': JsonSchema.number(),
    'waste_weight': JsonSchema.number(),
    'waste_threshold_percent': JsonSchema.number(),
    'waste_max_hours': JsonSchema.integer(),
    'cost_weight': JsonSchema.number(),
    'source': JsonSchema.string(
      description: '"memory", "disk", or "empty".',
    ),
    'snapshot_as_of': _nullable(JsonSchema.integer()),
    'snapshot_age_seconds': _nullable(JsonSchema.integer()),
    'snapshot_stale': JsonSchema.boolean(),
    'snapshot_stale_scope': JsonSchema.string(
      description: 'Scope of snapshot_stale: always "snapshot", meaning the '
          'whole snapshot after profile, account, and exclude filters.',
    ),
    'max_age_seconds': JsonSchema.integer(),
    'recommended': _nullable(_candidateSchema),
    'reason': JsonSchema.string(),
    'explanation': JsonSchema.string(),
    'using_local_fallback': JsonSchema.boolean(),
    'fallback': _fallbackSchema,
    'ranked': JsonSchema.array(items: _candidateSchema),
    'active_leases': JsonSchema.array(items: _leaseDiscountSchema),
    'lease_store_available': JsonSchema.boolean(
      description: 'Whether active_leases is a trusted complete local read.',
    ),
    'lease_store_reason': JsonSchema.string(),
    'receipt': _decisionReceiptSchema,
  },
  required: [
    'schema',
    'as_of',
    'source',
    'snapshot_stale',
    'snapshot_stale_scope',
    'max_age_seconds',
    'reason',
    'decision_code',
    'explanation',
    'using_local_fallback',
    'fallback',
    'ranked',
    'lease_store_available',
    'receipt',
  ],
);

final reserveProviderOutputSchema = JsonSchema.object(
  description: 'Result of creating a temporary local routing reservation.',
  properties: {
    ..._profileMetaProperties,
    'schema': JsonSchema.string(),
    'as_of': JsonSchema.integer(),
    'reserved': JsonSchema.boolean(),
    'reused': JsonSchema.boolean(),
    'reason': JsonSchema.string(),
    'lease': _nullable(_routeLeaseSchema),
    'active_leases': JsonSchema.array(items: _leaseDiscountSchema),
    'lease_store_available': JsonSchema.boolean(),
    'lease_store_reason': JsonSchema.string(),
  },
  required: [
    'schema',
    'as_of',
    'reserved',
    'reused',
    'reason',
    'active_leases',
    'lease_store_available'
  ],
);

final reportOutcomeOutputSchema = JsonSchema.object(
  description: 'Content-free harness outcome write result.',
  properties: {
    'schema': JsonSchema.string(),
    'as_of': JsonSchema.integer(),
    'recorded': JsonSchema.boolean(),
    'reason': JsonSchema.string(),
    'provider': JsonSchema.string(),
    'account': JsonSchema.string(),
    'outcome': JsonSchema.string(),
    'harness': JsonSchema.string(),
    'http_status': JsonSchema.integer(),
    'retry_after_seconds': JsonSchema.integer(),
    'pipe_health': JsonSchema.string(),
    'routing_penalty_percent': JsonSchema.number(),
  },
  required: [
    'recorded',
    'pipe_health',
    'routing_penalty_percent',
  ],
);

final releaseProviderOutputSchema = JsonSchema.object(
  description: 'Result of releasing a temporary local routing reservation.',
  properties: {
    'schema': JsonSchema.string(),
    'as_of': JsonSchema.integer(),
    'released': JsonSchema.boolean(),
    'reason': JsonSchema.string(),
    'lease_id': JsonSchema.string(),
    'lease': _nullable(_routeLeaseSchema),
    'active_leases': JsonSchema.array(items: _leaseDiscountSchema),
    'lease_store_available': JsonSchema.boolean(),
    'lease_store_reason': JsonSchema.string(),
  },
  required: [
    'schema',
    'as_of',
    'released',
    'reason',
    'lease_id',
    'active_leases',
    'lease_store_available'
  ],
);

final renewLeaseOutputSchema = JsonSchema.object(
  description: 'Result of renewing a temporary local routing reservation.',
  properties: {
    'schema': JsonSchema.string(),
    'as_of': JsonSchema.integer(),
    'renewed': JsonSchema.boolean(),
    'reason': JsonSchema.string(),
    'lease_id': JsonSchema.string(),
    'lease': _nullable(_routeLeaseSchema),
    'active_leases': JsonSchema.array(items: _leaseDiscountSchema),
    'lease_store_available': JsonSchema.boolean(),
    'lease_store_reason': JsonSchema.string(),
  },
  required: [
    'schema',
    'as_of',
    'renewed',
    'reason',
    'lease_id',
    'active_leases',
    'lease_store_available'
  ],
);

/// One model entry in the registry: the model's capability fields plus the live
/// provider or model-specific budget that gates it. Permissive (additive fields
/// allowed).
final _modelEntrySchema = JsonSchema.object(
  description: 'A routable model plus the provider or model budget gating it.',
  properties: {
    'request_admission': _requestAdmissionSchema,
    'id': JsonSchema.string(description: 'Provider-native model id.'),
    'display_name': JsonSchema.string(),
    'provider': JsonSchema.string(),
    'account': JsonSchema.string(),
    'local': JsonSchema.boolean(),
    'available': JsonSchema.boolean(),
    'stale': JsonSchema.boolean(),
    'quota_backed': JsonSchema.boolean(),
    'loaded_state_known': JsonSchema.boolean(
      description: 'For local-runtime models, whether load state was observed. '
          'False omits local_readiness and cannot satisfy a context floor.',
    ),
    'local_readiness': JsonSchema.string(
      description: 'For local-runtime models: loaded or cold.',
    ),
    'hardware_fit': JsonSchema.string(
      description: 'Advisory metadata-only local fit: loaded, comfortable, '
          'tight, constrained, or unknown. Never an availability gate. Host '
          'memory and GPU counters do not prove on-device execution.',
      enumValues: LocalHardwareFitStatus.wireValues,
    ),
    'hardware_fit_basis': JsonSchema.string(
      description: 'Evidence pool used for local hardware fit: '
          'runtime_loaded, system_memory, gpu_memory, insufficient_evidence, '
          'load_state_unreported, or local_execution_unverified. The basis '
          'does not prove on-device execution.',
      enumValues: const [
        'runtime_loaded',
        'system_memory',
        'gpu_memory',
        'insufficient_evidence',
        'load_state_unreported',
        'local_execution_unverified',
      ],
    ),
    'hardware_fit_estimate_basis': JsonSchema.string(
      description: 'How estimated_memory_bytes was computed for an unloaded '
          'model: weights_and_kv_cache (context-aware using architecture '
          'metadata) or size_only (context-blind file-size heuristic).',
      enumValues: const ['weights_and_kv_cache', 'size_only'],
    ),
    'hardware_fit_context_tokens': JsonSchema.integer(
      description:
          'Context floor in tokens used when hardware_fit_estimate_basis '
          'is weights_and_kv_cache.',
    ),
    'estimated_memory_bytes': JsonSchema.integer(
      description: 'Conservative memory estimate derived from installed model '
          'size plus either KV-cache metadata at the route context or bounded '
          'runtime overhead.',
    ),
    'kv_bytes_per_token': JsonSchema.integer(
      description:
          'Estimated F16 KV-cache bytes per context token derived from '
          'runtime architecture metadata, when available.',
    ),
    'fit_available_bytes': JsonSchema.integer(
      description: 'Currently available bytes in the selected fit pool.',
    ),
    'fit_total_bytes': JsonSchema.integer(
      description: 'Total bytes in the selected fit pool.',
    ),
    'hardware_observed_at': JsonSchema.integer(
      description: 'Epoch seconds when passive hardware metadata was captured.',
    ),
    'context_tokens': JsonSchema.integer(),
    'max_output_tokens': JsonSchema.integer(),
    'tools': JsonSchema.boolean(),
    'vision': JsonSchema.boolean(),
    'reasoning': JsonSchema.string(),
    'tier': JsonSchema.string(
      description: "The provider's own tier: light, standard, or flagship.",
    ),
    'quota_included_until': JsonSchema.integer(
      description:
          'Epoch second when a temporary included-quota model stops being quota-backed.',
    ),
    'size_bytes': JsonSchema.integer(
      description: 'For local-runtime models: installed model size in bytes.',
    ),
    'vram_bytes': JsonSchema.integer(
      description:
          'For loaded local-runtime models: GPU-resident bytes when known. '
          'This is residency, not utilization.',
    ),
    'quant': JsonSchema.string(
      description: 'For local-runtime models: quantization label when known.',
    ),
    'loaded': JsonSchema.boolean(
      description: 'For local-runtime models: currently loaded in memory.',
    ),
    'cloud_offloaded': JsonSchema.boolean(
      description: 'True when a local daemon executes this model in its cloud.',
    ),
    'upstream_routing': JsonSchema.string(
      description: 'Bounded upstream configuration evidence, independent of '
          'public cloud or cost. Declared or unresolved excludes local/free '
          'capacity; not_reported or omission does not prove on-device execution.',
      enumValues: UpstreamRouting.wireValues,
    ),
    'execution_location': JsonSchema.string(
      description: 'Local-runtime execution claim. remote repeats a cloud or '
          'upstream veto. unknown keeps loopback eligibility and is not '
          'on-device proof. Loaded state, localhost, KV-cache GPU offload, '
          'and a host GPU counter do not change it. on_device is not emitted.',
      enumValues: ExecutionLocation.wireValues,
    ),
    'source': JsonSchema.string(
      description: 'Data source of the gating provider, e.g. "manual" for '
          'self-reported entries. Absent for built-in adapters.',
    ),
    'source_class': _sourceClassSchema,
    'headroom_percent': _nullable(JsonSchema.number(
      description:
          'Remaining percent for the model gate: provider-wide, model-specific, or provider-family.',
    )),
    'resets_at': JsonSchema.integer(
      description: 'Reset epoch seconds for the model gate, when known.',
    ),
    'gating_window': JsonSchema.string(
      description: 'Reset-window label for the model gate, when known.',
    ),
    'drift_reason': JsonSchema.string(
      description: 'Why fresh provider evidence was rejected; this model is '
          'gated by stale last-trusted quota and is not available.',
    ),
    'drift_observed_at': JsonSchema.integer(
      description: 'Epoch seconds when provider drift was detected.',
    ),
  },
  required: ['id', 'provider', 'source_class', 'local', 'available'],
);

JsonSchema _providerSelectorInputSchema(String description) =>
    JsonSchema.string(
      minLength: 1,
      maxLength: maxExactProviderSelectorCharacters,
      pattern: r'^[A-Za-z0-9][A-Za-z0-9._-]*$',
      description: description,
    );

JsonSchema _accountSelectorInputSchema(String description) => JsonSchema.string(
      minLength: 1,
      maxLength: maxExactAccountSelectorCharacters,
      description: description,
    );

JsonSchema _idempotencyKeyInputSchema(String description) => JsonSchema.string(
      minLength: minIdempotencyKeyCharacters,
      maxLength: maxIdempotencyKeyCharacters,
      pattern: r'^[A-Za-z0-9_-]+$',
      description: description,
    );

/// Shared capability filter for `list_models` and `suggest_model`. quotabot never
/// reads the task; the caller supplies the requirements it needs.
final _capabilityFlags = {
  for (final entry in const {
    'require_tools': 'tool use',
    'require_vision': 'vision',
    'require_reasoning': 'reasoning',
  }.entries)
    entry.key: JsonSchema.boolean(
      description:
          'True requires ${entry.value} support. False or omitted leaves it unrestricted.',
    ),
};

final Map<String, JsonSchema> _modelFilterInputProperties = {
  'profile': JsonSchema.string(
    description: 'Optional local named profile to filter providers/accounts.',
  ),
  'account': _accountSelectorInputSchema(
    'Optional exact account label to route within after profile filtering.',
  ),
  'task': JsonSchema.string(
    description:
        'Coarse profile: simple, standard, hard, complex, or reasoning.',
  ),
  'min_context': JsonSchema.integer(
    description: 'Require a context window of at least this many tokens.',
  ),
  ..._capabilityFlags,
  'tier_floor': JsonSchema.string(
    description: 'Minimum provider tier: light, standard, or flagship.',
  ),
  'tier_ceiling': JsonSchema.string(
    description: 'Maximum provider tier: light, standard, or flagship.',
  ),
  'budget': JsonSchema.string(
    description:
        'Classification filter: any, quota, or local. list_models defaults to any for inspection; suggest_model defaults to quota and requires explicit any for credit-backed or paid API candidates. quota allows measured built-in quota plans plus local-runtime entries, but not self-reported manual quota. Runtime classification does not prove execution location or cost.',
  ),
  'exclude': JsonSchema.array(
    items: JsonSchema.string(),
    description:
        'Optional provider ids to ignore for this one request, after profile filtering.',
  ),
  'deadline_ms': _deadlineMsProperty,
};

final _modelFilterInputSchema = JsonSchema.object(
  description: 'Optional capability filter; all fields optional.',
  properties: _modelFilterInputProperties,
);

final _modelSuggestionInputSchema = JsonSchema.object(
  description: 'Optional capability and quota-use policy; all fields optional.',
  properties: {
    ..._modelFilterInputProperties,
    'use_expiring_quota': JsonSchema.boolean(
      description:
          'Prefer a qualifying measured quota plan when local burn analytics project that included quota would expire unused soon.',
    ),
  },
);

final _profileAndAccountInputSchema = JsonSchema.object(
  properties: {
    'profile': JsonSchema.string(
      description: 'Optional local named profile to filter providers/accounts.',
    ),
    'account': _accountSelectorInputSchema(
      'Optional exact account label to route within after profile filtering.',
    ),
    'exclude': JsonSchema.array(
      items: JsonSchema.string(),
      description:
          'Optional provider ids to ignore for this one request, after profile filtering.',
    ),
    'deadline_ms': _deadlineMsProperty,
  },
);

final _routingInputSchema = JsonSchema.object(
  properties: {
    'profile': JsonSchema.string(
      description: 'Optional local named profile to filter providers/accounts.',
    ),
    'account': _accountSelectorInputSchema(
      'Optional exact account label to route within after profile filtering.',
    ),
    'exclude': JsonSchema.array(
      items: JsonSchema.string(),
      description:
          'Optional provider ids to ignore for this one request, after profile filtering.',
    ),
    'deadline_ms': _deadlineMsProperty,
    'local_first': JsonSchema.boolean(
      description:
          'Prefer a local runtime before spending subscription quota when one is available.',
    ),
    'quota_stretch': JsonSchema.boolean(
      description:
          'Use measured included quota at or above the stretch threshold, then prefer an on-device runtime.',
    ),
    'quota_stretch_threshold_percent': JsonSchema.number(
      description: 'Quota-stretch reserve from 20 through 50; defaults to 25.',
    ),
    'task': JsonSchema.string(
      description:
          'Optional provider-route capability profile: simple, standard, hard, complex, or reasoning.',
    ),
    'min_context': JsonSchema.integer(
      description:
          'Require a provider with at least one model of this context.',
    ),
    ..._capabilityFlags,
    'tier_floor': JsonSchema.string(
      description: 'Minimum provider tier: light, standard, or flagship.',
    ),
    'tier_ceiling': JsonSchema.string(
      description: 'Maximum provider tier: light, standard, or flagship.',
    ),
    'budget': JsonSchema.string(
      description:
          'Provider-route model classification filter: any, quota, or local. Defaults to quota when any capability filter is supplied; runtime classification does not prove execution location or cost.',
    ),
    'cost_penalties': JsonSchema.object(
      description:
          'Optional provider-id to relative cost-penalty map. Values are explicit caller policy, not inferred prices.',
    ),
    'cost_weight': JsonSchema.number(
      description:
          'Optional cost penalty weight, 0..10. Defaults to 1 when cost_penalties is provided.',
    ),
  },
);

/// Output schema for `suggest_model`.
final suggestModelOutputSchema = JsonSchema.object(
  description: 'One concrete model recommended for a task profile.',
  properties: {
    ..._profileMetaProperties,
    ..._deadlineMetaProperties,
    'schema': JsonSchema.string(),
    'generated_at': JsonSchema.integer(),
    'budget_policy': JsonSchema.string(),
    'recommended': _nullable(_modelEntrySchema),
    'reason': JsonSchema.string(),
    'use_expiring_quota': JsonSchema.boolean(),
    'expiring_quota_threshold_percent': JsonSchema.number(),
    'expiring_quota_max_hours': JsonSchema.integer(),
    'expiring_quota': JsonSchema.object(
      properties: {
        'provider': JsonSchema.string(),
        'account': JsonSchema.string(),
        'projected_waste_percent': JsonSchema.number(),
        'resets_at': JsonSchema.integer(),
        'burn_percent_per_hour': JsonSchema.number(),
      },
      required: ['provider', 'account', 'projected_waste_percent', 'resets_at'],
    ),
    'ranked': JsonSchema.array(items: _modelEntrySchema),
  },
  required: ['schema', 'reason', 'ranked'],
);

/// Output schema for `list_models`.
final listModelsOutputSchema = JsonSchema.object(
  description:
      'Model candidates represented in the current registry, with the known '
      'budget gate for each entry.',
  properties: {
    ..._profileMetaProperties,
    ..._deadlineMetaProperties,
    'schema': JsonSchema.string(),
    'generated_at': JsonSchema.integer(),
    'catalog_updated': JsonSchema.string(
      description: 'Date the cloud capability catalog was last refreshed.',
    ),
    'budget_policy': JsonSchema.string(),
    'models': JsonSchema.array(items: _modelEntrySchema),
  },
  required: ['schema', 'generated_at', 'models'],
);

/// Output schema for `check_provider_availability`.
final availabilityOutputSchema = JsonSchema.object(
  description: 'Whether one named provider has quota available now.',
  properties: {
    'request_admission': _requestAdmissionSchema,
    ..._profileMetaProperties,
    ..._deadlineMetaProperties,
    'schema': JsonSchema.string(
      description: 'Schema id, always "quotabot.check.v1".',
    ),
    'as_of': JsonSchema.integer(description: 'Epoch seconds when produced.'),
    'provider': _nullable(JsonSchema.string()),
    'account': JsonSchema.string(),
    'source_class': _sourceClassSchema,
    'available': JsonSchema.boolean(),
    'partial_pool': JsonSchema.boolean(
      description: 'True when an account-level window is spent while '
          'another named model pool remains open.',
    ),
    'headroom_percent': _nullable(JsonSchema.number()),
    'resets_at': _nullable(JsonSchema.integer()),
    'stale': JsonSchema.boolean(),
    'error': JsonSchema.string(
      description: 'Plain reason a live read failed when stale last-known '
          'evidence is being shown.',
    ),
    'drift_reason': JsonSchema.string(
      description: 'Why fresh provider evidence was rejected. Headroom is '
          'last-trusted when present and null for a legacy quarantine.',
    ),
    'drift_observed_at': JsonSchema.integer(
      description: 'Epoch seconds when provider drift was detected.',
    ),
  },
  required: ['schema', 'as_of', 'provider'],
);

/// Returns the current quota snapshot. Injected so the server and its tests
/// share one wiring path while feeding real or fixture data respectively.
typedef SnapshotProvider = Future<List<ProviderQuota>> Function();

typedef ProfileLoader = QuotaProfile? Function(String name);

/// Returns recent burn and its uncertainty per provider id. Kept out of the pure
/// layer because the real implementation reads history from disk.
typedef BurnProvider = Map<String, BurnStat> Function(
  Iterable<ProviderQuota> providers,
  int now,
);

McpServer buildQuotabotMcpServer({
  bool compactDiscovery = false,
  required SnapshotProvider snapshot,
  BoundedSnapshotProvider? boundedSnapshot,
  required BurnProvider burnByProvider,
  CachedSnapshotProvider cachedSnapshot = emptyCachedSnapshot,
  RouteLeaseStore leaseStore = const NoopRouteLeaseStore(),
  bool enableSubscriptionTimers = true,
  Set<String> providersWithUsageCooldowns = const {},
  RefreshTimerFactory? subscriptionTimerFactory,
  int Function() now = nowEpoch,
  Map<String, List<ModelInfo>> catalog = kModelCatalog,
  ProfileLoader profileLoader = loadProfile,
}) {
  final server = McpServer(
    const Implementation(name: quotabotMcpName, version: quotabotMcpVersion),
    options: McpServerOptions(
      // One server accepts both eras. Legacy initialize locks that connection
      // to 2025-11-25. A metadata-bearing 2026-07-28 request does not.
      protocol: McpProtocol.stable,
      capabilities: ServerCapabilities(
        tools: ServerCapabilitiesTools(),
        resources: ServerCapabilitiesResources(),
      ),
    ),
  );

  registerQuotabotTools(
    server,
    compactDiscovery: compactDiscovery,
    snapshot: snapshot,
    boundedSnapshot: boundedSnapshot,
    burnByProvider: burnByProvider,
    cachedSnapshot: cachedSnapshot,
    leaseStore: leaseStore,
    enableSubscriptionTimers: enableSubscriptionTimers,
    providersWithUsageCooldowns: providersWithUsageCooldowns,
    subscriptionTimerFactory: subscriptionTimerFactory,
    now: now,
    catalog: catalog,
    profileLoader: profileLoader,
  );

  return server;
}

/// Live collection can refresh local cache, history, and OAuth state. The
/// Antigravity adapter may also perform provider-required account onboarding,
/// so these tools must not advertise read-only or retry-safe behavior.
const _liveCollection = ToolAnnotations(
  readOnlyHint: false,
  idempotentHint: false,
  destructiveHint: false,
  openWorldHint: true,
);

/// The cache-only decision avoids provider I/O, but reading active leases can
/// compact expired records in the local lease ledger.
const _localMaintenance = ToolAnnotations(
  readOnlyHint: false,
  idempotentHint: false,
  destructiveHint: false,
  openWorldHint: false,
);

const _localRelease = ToolAnnotations(
  readOnlyHint: false,
  idempotentHint: true,
  destructiveHint: false,
  openWorldHint: false,
);

class _ProfiledSnapshot {
  final List<ProviderQuota> providers;
  final String? profile;
  final String? accountFilter;
  final String? error;

  /// Provider preference from the loaded profile, most-preferred first.
  /// Empty when no profile was applied or the profile has no preference.
  final List<String> preferenceOrder;
  final ProfileRoutingPolicy routingPolicy;

  const _ProfiledSnapshot({
    required this.providers,
    this.profile,
    this.accountFilter,
    this.error,
    this.preferenceOrder = const [],
    this.routingPolicy = ProfileRoutingPolicy.balanced,
  });
}

({Map<String, double> penalties, double weight, String? error})
    _routingCostPolicy(Map<String, dynamic> args) {
  final parsed = parseProviderCostPenalties(args['cost_penalties']);
  if (!parsed.ok) {
    return (penalties: const {}, weight: 0.0, error: parsed.error);
  }
  final rawWeight = args['cost_weight'];
  var weight = parsed.penalties.isEmpty ? 0.0 : 1.0;
  if (rawWeight != null) {
    final parsedWeight = rawWeight is num ? rawWeight.toDouble() : null;
    if (parsedWeight == null ||
        !parsedWeight.isFinite ||
        parsedWeight < 0 ||
        parsedWeight > kMaxRoutingCostWeight) {
      return (
        penalties: const {},
        weight: 0.0,
        error: 'cost_weight must be between 0 and 10',
      );
    }
    weight = parsedWeight;
  }
  return (penalties: parsed.penalties, weight: weight, error: null);
}

({bool enabled, double threshold, String? error}) _quotaStretchPolicy(
  Map<String, dynamic> args, {
  ProfileRoutingPolicy profilePolicy = ProfileRoutingPolicy.balanced,
}) {
  final localFirst = args['local_first'] == true;
  final explicitStretch = args['quota_stretch'] == true;
  if (localFirst && explicitStretch) {
    return (
      enabled: false,
      threshold: kDefaultQuotaStretchThreshold,
      error: 'local_first and quota_stretch are mutually exclusive',
    );
  }
  final profileStretch =
      profilePolicy.canonical == ProfileRoutingPolicy.quotaStretch;
  final enabled = !localFirst && (explicitStretch || profileStretch);
  final rawThreshold = args['quota_stretch_threshold_percent'];
  if (rawThreshold != null && !enabled) {
    return (
      enabled: false,
      threshold: kDefaultQuotaStretchThreshold,
      error: 'quota_stretch_threshold_percent requires quota_stretch=true or '
          'a quota-stretch profile',
    );
  }
  final threshold = rawThreshold is num
      ? rawThreshold.toDouble()
      : kDefaultQuotaStretchThreshold;
  if (rawThreshold != null &&
      (rawThreshold is! num ||
          !threshold.isFinite ||
          threshold < kMinQuotaStretchThreshold ||
          threshold > kMaxQuotaStretchThreshold)) {
    return (
      enabled: false,
      threshold: kDefaultQuotaStretchThreshold,
      error: 'quota_stretch_threshold_percent must be between '
          '${kMinQuotaStretchThreshold.round()} and '
          '${kMaxQuotaStretchThreshold.round()}',
    );
  }
  return (enabled: enabled, threshold: threshold, error: null);
}

ProfileRoutingPolicy _requestedProfilePolicy(
  Map<String, dynamic> args,
  ProfileLoader profileLoader,
) {
  final raw = args['profile'];
  if (raw is! String || raw.trim().isEmpty) {
    return ProfileRoutingPolicy.balanced;
  }
  return profileLoader(raw.trim())?.routingPolicy.canonical ??
      ProfileRoutingPolicy.balanced;
}

List<ProviderQuota> _filterAccount(
  List<ProviderQuota> providers,
  String? account,
) {
  if (account == null) return providers;
  return providers.where((provider) => provider.account == account).toList();
}

int? _filteredCachedSnapshotAsOf(
  CachedQuotaSnapshot cached,
  List<ProviderQuota> filteredProviders,
) {
  if (filteredProviders.length == cached.providers.length) return cached.asOf;
  int? newest;
  for (final provider in filteredProviders) {
    if (newest == null || provider.asOf > newest) newest = provider.asOf;
  }
  return newest;
}

Future<
    ({
      _ProfiledSnapshot profiled,
      Map<String, dynamic> deadlineMeta,
      BoundedQuotaSnapshot? bounded,
      int asOf,
    })> _resolveToolSnapshot(
  Map<String, dynamic> args,
  SnapshotProvider snapshot,
  BoundedSnapshotProvider boundedSnapshot,
  ProfileLoader profileLoader,
  int Function() now,
) async {
  final rawProfile = args['profile'];
  final requested = rawProfile is String ? rawProfile.trim() : null;
  final deadline = parseDeadlineMs(args['deadline_ms']);
  final parsedAccount = parseExactAccountSelector(args['account']);
  final exclude = parseProviderExclusions(args['exclude']);
  final profileName = requested == null || requested.isEmpty ? null : requested;
  final profile = profileName == null ? null : profileLoader(profileName);

  final preflightError = deadline.error ??
      parsedAccount.error ??
      exclude.error ??
      (profileName != null && profile == null
          ? 'unknown profile: $profileName'
          : null);
  if (preflightError != null) {
    return (
      profiled: _ProfiledSnapshot(
        providers: const [],
        profile: profile?.name ?? profileName,
        accountFilter: parsedAccount.value,
        preferenceOrder: profile?.preferenceOrder ?? const [],
        routingPolicy:
            profile?.routingPolicy.canonical ?? ProfileRoutingPolicy.balanced,
        error: preflightError,
      ),
      deadlineMeta: const <String, dynamic>{},
      bounded: null,
      asOf: now(),
    );
  }

  final account = parsedAccount.value;
  List<ProviderQuota> applyFilters(List<ProviderQuota> raw) {
    final base = profile == null ? raw : applyProfile(raw, profile);
    return filterExcludedProviders(
      _filterAccount(base, account),
      exclude.providers,
    );
  }

  if (deadline.deadlineMs == null) {
    final raw = await snapshot();
    final completedAt = now();
    return (
      profiled: _ProfiledSnapshot(
        providers: applyFilters(raw),
        profile: profile?.name,
        accountFilter: account,
        preferenceOrder: profile?.preferenceOrder ?? const [],
        routingPolicy:
            profile?.routingPolicy.canonical ?? ProfileRoutingPolicy.balanced,
      ),
      deadlineMeta: const <String, dynamic>{},
      bounded: null,
      asOf: completedAt,
    );
  }

  final bounded = await boundedSnapshot(
    Duration(milliseconds: deadline.deadlineMs!),
    maxAgeSeconds: defaultBoundedSnapshotMaxAgeSeconds,
  );
  final completedAt = now();
  final filteredProviders = applyFilters(bounded.providers);
  final allowedProviders = profile == null || profile.providers.isEmpty
      ? null
      : profile.providers
          .map((id) => normalizeProviderId(id) ?? id.trim().toLowerCase())
          .toSet();
  final filteredRefreshing = [
    for (final id in bounded.refreshingProviders)
      if (!exclude.providers.contains(id) &&
          (allowedProviders == null || allowedProviders.contains(id)) &&
          !(profile?.hiddenProviders.contains(id) ?? false))
        id,
  ];
  final sameScope = filteredProviders.length == bounded.providers.length &&
      filteredRefreshing.length == bounded.refreshingProviders.length;
  final filteredAsOf = filteredProviders.length == bounded.providers.length
      ? bounded.snapshotAsOf
      : oldestPositiveSnapshotAsOf(filteredProviders);
  final filteredAge = filteredAsOf == null
      ? null
      : (completedAt - filteredAsOf).clamp(0, 1 << 31).toInt();
  final filteredStale = sameScope
      ? bounded.snapshotStale
      : isSnapshotStaleAt(
          filteredProviders,
          filteredAsOf,
          filteredAge,
          completedAt,
          defaultBoundedSnapshotMaxAgeSeconds,
        );
  return (
    profiled: _ProfiledSnapshot(
      providers: filteredProviders,
      profile: profile?.name,
      accountFilter: account,
      preferenceOrder: profile?.preferenceOrder ?? const [],
      routingPolicy:
          profile?.routingPolicy.canonical ?? ProfileRoutingPolicy.balanced,
    ),
    deadlineMeta: {
      'answered_from': bounded.answeredFrom.wireName,
      'refreshing_providers': List<String>.unmodifiable(filteredRefreshing),
      'snapshot_as_of': filteredAsOf,
      'snapshot_age_seconds': filteredAge,
      'snapshot_stale': filteredStale,
      'snapshot_stale_scope': bounded.snapshotStaleScope,
    },
    bounded: bounded,
    asOf: completedAt,
  );
}

Future<_ProfiledSnapshot> _profiledSnapshot(
  Map<String, dynamic> args,
  SnapshotProvider snapshot,
  ProfileLoader profileLoader,
) async {
  final rawProfile = args['profile'];
  final requested = rawProfile is String ? rawProfile.trim() : null;
  final parsedAccount = parseExactAccountSelector(args['account']);
  final account = parsedAccount.value;
  if (parsedAccount.error != null) {
    return _ProfiledSnapshot(
      providers: const [],
      profile: requested == null || requested.isEmpty ? null : requested,
      error: parsedAccount.error,
    );
  }
  final exclude = parseProviderExclusions(args['exclude']);
  if (exclude.error != null) {
    return _ProfiledSnapshot(
      providers: const [],
      profile: requested == null || requested.isEmpty ? null : requested,
      accountFilter: account,
      error: exclude.error,
    );
  }
  if (requested == null || requested.isEmpty) {
    return _ProfiledSnapshot(
      providers: filterExcludedProviders(
        _filterAccount(await snapshot(), account),
        exclude.providers,
      ),
      accountFilter: account,
    );
  }
  final profile = profileLoader(requested);
  if (profile == null) {
    return _ProfiledSnapshot(
      providers: const [],
      profile: requested,
      accountFilter: account,
      error: 'unknown profile: $requested',
    );
  }
  final providers = filterExcludedProviders(
    _filterAccount(applyProfile(await snapshot(), profile), account),
    exclude.providers,
  );
  return _ProfiledSnapshot(
    providers: providers,
    profile: profile.name,
    accountFilter: account,
    // Same preference the CLI applies for a named profile on suggest.
    preferenceOrder: profile.preferenceOrder,
    routingPolicy: profile.routingPolicy.canonical,
  );
}

Map<String, dynamic> _withProfileMeta(
  Map<String, dynamic> response,
  _ProfiledSnapshot snapshot,
) {
  if (snapshot.profile != null) response['profile'] = snapshot.profile;
  if (snapshot.accountFilter != null) {
    response['account_filter'] = snapshot.accountFilter;
  }
  if (snapshot.error != null) response['error'] = snapshot.error;
  return response;
}

List<Map<String, dynamic>> _leaseDiscountJson(List<RouteLease> activeLeases) =>
    leaseDiscounts(activeLeases)
        .map((discount) => discount.toJson())
        .toList(growable: false);

Map<String, dynamic> _reserveJson(
  RouteLeaseReservation reservation,
  int now,
) {
  final storeAvailable = reservation.reason != 'lease store unavailable';
  return {
    'schema': 'quotabot.reserve.v1',
    'as_of': now,
    'reserved': reservation.reserved,
    'reused': reservation.reused,
    'reason': reservation.reason,
    'lease': reservation.lease?.toJson(),
    'active_leases': _leaseDiscountJson(reservation.activeLeases),
    'lease_store_available': storeAvailable,
    if (!storeAvailable) 'lease_store_reason': reservation.reason,
  };
}

Map<String, dynamic> _releaseJson(
  RouteLeaseRelease release,
  String leaseId,
  int now, {
  bool? leaseStoreAvailable,
  String? leaseStoreReason,
}) {
  final storeAvailable =
      leaseStoreAvailable ?? release.reason != 'lease store unavailable';
  return {
    'schema': 'quotabot.release.v1',
    'as_of': now,
    'released': release.released,
    'reason': release.reason,
    'lease_id': leaseId,
    'lease': release.lease?.toJson(),
    'active_leases': _leaseDiscountJson(release.activeLeases),
    'lease_store_available': storeAvailable,
    if (!storeAvailable)
      'lease_store_reason': leaseStoreReason ?? release.reason,
  };
}

Map<String, dynamic> _renewJson(
  RouteLeaseRenewal renewal,
  String leaseId,
  int now, {
  bool? leaseStoreAvailable,
  String? leaseStoreReason,
}) {
  final storeAvailable =
      leaseStoreAvailable ?? renewal.reason != 'lease store unavailable';
  return {
    'schema': 'quotabot.renew.v1',
    'as_of': now,
    'renewed': renewal.renewed,
    'reason': renewal.reason,
    'lease_id': leaseId,
    'lease': renewal.lease?.toJson(),
    'active_leases': _leaseDiscountJson(renewal.activeLeases),
    'lease_store_available': storeAvailable,
    if (!storeAvailable)
      'lease_store_reason': leaseStoreReason ?? renewal.reason,
  };
}

class _ModernResourceListener {
  final Set<String> uris;
  final Future<void> Function(JsonRpcNotification notification) send;

  const _ModernResourceListener(this.uris, this.send);
}

class QuotaResourceSubscriptionHub {
  final SnapshotProvider snapshot;
  final BurnProvider burnByProvider;
  final RouteLeaseStore leaseStore;
  final Map<String, List<ModelInfo>> catalog;
  final int Function() now;
  final Future<void> Function(String uri) notifyUpdated;
  final bool autoStart;

  /// Audited capabilities of the supplied collector, never snapshot claims.
  final Set<String> providersWithUsageCooldowns;
  final RefreshTimerFactory? _timerFactory;

  final Set<String> _subscribed = {};
  final Map<Object, _ModernResourceListener> _listeners = {};
  var _armed = <String>{};
  var _restoredArmed = <String>{};
  var _restoredBoundaries = <String, int>{};
  var _lastAlerts = <QuotaAlert>[];
  int? _lastAlertAt;
  var _lastSnapshot = <ProviderQuota>[];
  var _failStreak = 0;
  Timer? _timer;
  var _polling = false;
  var _disposed = false;

  QuotaResourceSubscriptionHub({
    required this.snapshot,
    required this.burnByProvider,
    this.leaseStore = const NoopRouteLeaseStore(),
    this.catalog = kModelCatalog,
    required this.now,
    required this.notifyUpdated,
    this.autoStart = true,
    Set<String> providersWithUsageCooldowns = const {},
    RefreshTimerFactory? timerFactory,
  })  : providersWithUsageCooldowns =
            Set<String>.unmodifiable(providersWithUsageCooldowns),
        _timerFactory = timerFactory;

  Map<String, dynamic> alertsResource() => alertsSnapshot(
        _lastAlerts,
        now(),
        lastAlertAt: _lastAlertAt,
      );

  Future<void> subscribe(String uri) async {
    _assertSubscribable(uri);
    _subscribed.add(uri);
    if (autoStart) _schedule(0);
  }

  Future<void> unsubscribe(String uri) async {
    _assertSubscribable(uri);
    _subscribed.remove(uri);
    if (!_watching) _timer?.cancel();
  }

  /// Registers one `subscriptions/listen` stream. Cancelling that stream does
  /// not remove any other listener for the same URI.
  void attachModernListener(
    Object id,
    Set<String> uris,
    Future<void> Function(JsonRpcNotification notification) send,
  ) {
    for (final uri in uris) {
      _assertSubscribable(uri);
    }
    _listeners[id] = _ModernResourceListener(uris, send);
    if (autoStart && uris.isNotEmpty) _schedule(0);
  }

  void detachModernListener(Object id) {
    _listeners.remove(id);
    if (!_watching) _timer?.cancel();
  }

  bool get _watching => _subscribed.isNotEmpty || _listeners.isNotEmpty;

  Future<void> pollOnce() async {
    if (_disposed || !_watching || _polling) return;
    _polling = true;
    try {
      final data = await snapshot();
      _lastSnapshot = data;
      final n = now();
      final anyLive = data.any((q) => q.ok && q.hasWindows && !q.stale);
      _failStreak = anyLive ? 0 : _failStreak + 1;
      if (_wants(quotasCurrentResourceUri)) {
        await _publish(quotasCurrentResourceUri);
      }
      final burnStats = burnByProvider(data, n);
      final leaseState = leaseStore.activeState(n);
      // Alert routing uses the same decide front door as live suggestions so
      // route_to recommendations cannot drift if DecisionContext gains fields.
      final suggestion = decide(
        data,
        n,
        context: providerRouteDecisionContext(
          data,
          n,
          burnStatsByProvider: burnStats,
          activeLeases: leaseState.activeLeases,
          pipePenaltyByProvider:
              loadRoutedRequestSummary().pipePenaltyByProvider(now: n),
          catalog: catalog,
          fitrEvidence: loadFitrEvidenceMap(now: n),
        ),
      ).route;
      final alerts = computeAlerts(
        snapshot: data,
        suggestion: suggestion,
        now: n,
        armed: _armed,
        alertOn: const {AlertSeverity.amber, AlertSeverity.red},
      );
      _armed = alerts.armed;
      final restored = computeCapacityRestoredAlerts(
        snapshot: data,
        now: n,
        armed: _restoredArmed,
        lastRestoredBoundaries: _restoredBoundaries,
      );
      _restoredArmed = restored.armed;
      _restoredBoundaries = restored.lastRestoredBoundaries;
      final combinedAlerts = [...alerts.fired, ...restored.fired];
      if (combinedAlerts.isNotEmpty) {
        _lastAlerts = combinedAlerts;
        _lastAlertAt = n;
        if (_wants(quotasAlertsResourceUri)) {
          await _publish(quotasAlertsResourceUri);
        }
      }
    } catch (_) {
      _failStreak++;
    } finally {
      _polling = false;
    }
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _subscribed.clear();
    _listeners.clear();
  }

  bool _wants(String uri) =>
      _subscribed.contains(uri) ||
      _listeners.values.any((listener) => listener.uris.contains(uri));

  Future<void> _publish(String uri) async {
    if (_subscribed.contains(uri)) {
      await notifyUpdated(uri);
    }
    for (final listener
        in List<_ModernResourceListener>.of(_listeners.values)) {
      if (!listener.uris.contains(uri)) continue;
      try {
        await listener.send(
          JsonRpcResourceUpdatedNotification(
            updatedParams: ResourceUpdatedNotification(uri: uri),
          ),
        );
      } catch (_) {
        // A closed listen stream cannot block the other listeners.
      }
    }
  }

  void _schedule(int seconds) {
    if (_disposed || !_watching) return;
    _timer?.cancel();
    _timer = RefreshTimer.seconds(seconds, () async {
      await pollOnce();
      if (_disposed || !_watching) return;
      final nextSeconds = _lastSnapshot.isEmpty
          ? 60
          : nextRefreshSeconds(
              _lastSnapshot,
              now(),
              failStreak: _failStreak,
              providersWithUsageCooldowns: providersWithUsageCooldowns,
            );
      _schedule(nextSeconds);
    }, timerFactory: _timerFactory);
  }

  void _assertSubscribable(String uri) {
    if (uri == quotasCurrentResourceUri || uri == quotasAlertsResourceUri) {
      return;
    }
    throw McpError(
      ErrorCode.invalidParams.value,
      'resource is not subscribable',
    );
  }
}

void _registerQuotaResourceSubscriptions(
  McpServer server,
  QuotaResourceSubscriptionHub hub,
) {
  server.server.registerCapabilities(
    const ServerCapabilities(
      resources: ServerCapabilitiesResources(subscribe: true),
    ),
  );
  server.server.assertCanSetRequestHandler(Method.resourcesSubscribe);
  server.server.setRequestHandler<JsonRpcSubscribeRequest>(
    Method.resourcesSubscribe,
    (request, extra) async {
      await hub.subscribe(request.subParams.uri);
      return const EmptyResult();
    },
    (id, params, meta) => JsonRpcSubscribeRequest(
      id: id,
      subParams: SubscribeRequest.fromJson(params ?? const {}),
      meta: meta,
    ),
  );
  server.server.assertCanSetRequestHandler(Method.resourcesUnsubscribe);
  server.server.setRequestHandler<JsonRpcUnsubscribeRequest>(
    Method.resourcesUnsubscribe,
    (request, extra) async {
      await hub.unsubscribe(request.unsubParams.uri);
      return const EmptyResult();
    },
    (id, params, meta) => JsonRpcUnsubscribeRequest(
      id: id,
      unsubParams: UnsubscribeRequest.fromJson(params ?? const {}),
      meta: meta,
    ),
  );
  server.server.onclose = hub.dispose;
}

void _registerModernQuotaSubscriptions(
  McpServer server,
  QuotaResourceSubscriptionHub hub,
) {
  server.server.assertCanSetRequestHandler(Method.subscriptionsListen);
  server.server.setRequestHandler<JsonRpcSubscriptionsListenRequest>(
    Method.subscriptionsListen,
    (request, extra) async {
      final allowed = request.listenParams.notifications
          .acknowledgedBy(server.server.getCapabilities())
          .resourceSubscriptions
          ?.where((uri) =>
              uri == quotasCurrentResourceUri || uri == quotasAlertsResourceUri)
          .toList(growable: false);
      final acknowledged = SubscriptionFilter(
        resourceSubscriptions:
            allowed == null || allowed.isEmpty ? null : allowed,
      );
      await extra.sendSubscriptionAcknowledged(acknowledged);
      if (allowed == null || allowed.isEmpty) return const EmptyResult();
      final id = extra.requestId;
      if (id is Object) {
        hub.attachModernListener(
          id,
          allowed.toSet(),
          extra.sendSubscriptionNotification,
        );
      }
      final closed = Completer<void>();
      StreamSubscription<void>? abort;
      if (extra.signal.aborted) {
        closed.complete();
      } else {
        abort = extra.signal.onAbort.listen((_) {
          if (!closed.isCompleted) closed.complete();
        });
      }
      try {
        await closed.future;
      } finally {
        await abort?.cancel();
        if (id is Object) hub.detachModernListener(id);
      }
      return const EmptyResult();
    },
    (id, params, meta) => JsonRpcSubscriptionsListenRequest(
      id: id,
      listenParams: SubscriptionsListenRequest.fromJson(params ?? const {}),
      meta: meta,
    ),
  );
}

RouteCandidate? _explicitReserveTarget(
  List<ProviderQuota> providers,
  int now,
  String requestedProvider,
  String? requestedAccount,
  List<RouteLease> activeLeases,
  Map<String, BurnStat> burnStatsByProvider,
  Map<String, double> pipePenaltyByProvider,
  Map<String, List<ModelInfo>> catalog, {
  List<String> preferenceOrder = const [],
  bool preferLocal = false,
  bool quotaStretch = false,
  double quotaStretchThreshold = kDefaultQuotaStretchThreshold,
  Map<String, FitrModelEvidence> fitrEvidence = const {},
}) {
  final matches = providers.where((provider) {
    if (provider.provider != requestedProvider) return false;
    if (requestedAccount == null) return true;
    return provider.account == requestedAccount;
  }).toList();
  if (matches.isEmpty) return null;
  // Ranking among account matches for one provider is usually one row; still
  // use the shared engine so multi-account preference stays consistent.
  final ranked = decide(
    matches,
    now,
    context: providerRouteDecisionContext(
      matches,
      now,
      burnStatsByProvider: burnStatsByProvider,
      activeLeases: activeLeases,
      pipePenaltyByProvider: pipePenaltyByProvider,
      catalog: catalog,
      preferenceOrder: preferenceOrder,
      preferLocal: preferLocal,
      quotaStretch: quotaStretch,
      quotaStretchThreshold: quotaStretchThreshold,
      fitrEvidence: fitrEvidence,
    ),
  ).route.ranked;
  return ranked.isEmpty ? null : ranked.first;
}

Map<String, dynamic> _reserveUnavailable(
  String reason,
  int now, {
  RouteLeaseState? leaseState,
}) {
  final activeLeases = leaseState?.activeLeases ?? const <RouteLease>[];
  final storeAvailable = leaseState?.available ?? true;
  return {
    'schema': 'quotabot.reserve.v1',
    'as_of': now,
    'reserved': false,
    'reused': false,
    'reason': reason,
    'lease': null,
    'active_leases': _leaseDiscountJson(activeLeases),
    'lease_store_available': storeAvailable,
    if (!storeAvailable && leaseState?.reason != null)
      'lease_store_reason': leaseState!.reason,
  };
}

Map<String, dynamic> _modelRegistryError(int now, String error) => {
      'schema': 'quotabot.models.v1',
      'generated_at': now,
      'catalog_updated': kCatalogUpdated,
      'budget_policy': ModelBudgetPolicy.any.wireName,
      'models': const <Object?>[],
      'error': error,
    };

Map<String, dynamic> _modelSuggestionError(int now, String error) => {
      'schema': 'quotabot.suggest_model.v1',
      'generated_at': now,
      'budget_policy': ModelBudgetPolicy.quota.wireName,
      'recommended': null,
      'reason': error,
      'ranked': const <Object?>[],
      'error': error,
    };

/// Registers quotabot's tools and quota resources on [server].
///
/// This is the single wiring point shared by `bin/mcp_server.dart` (which feeds
/// live data) and the tests (which feed fixtures), so there is exactly one
/// definition of each tool's schema, annotations, and behavior. [snapshot] and
/// [burnByProvider] are injected; [now] defaults to the wall clock and is
/// overridden in tests for determinism.
QuotaResourceSubscriptionHub registerQuotabotTools(
  McpServer server, {
  bool compactDiscovery = false,
  required SnapshotProvider snapshot,
  BoundedSnapshotProvider? boundedSnapshot,
  required BurnProvider burnByProvider,
  CachedSnapshotProvider cachedSnapshot = emptyCachedSnapshot,
  RouteLeaseStore leaseStore = const NoopRouteLeaseStore(),
  bool enableSubscriptionTimers = true,
  Set<String> providersWithUsageCooldowns = const {},
  RefreshTimerFactory? subscriptionTimerFactory,
  int Function() now = nowEpoch,
  Map<String, List<ModelInfo>> catalog = kModelCatalog,
  ProfileLoader profileLoader = loadProfile,
}) {
  ExpiringSingleFlight<List<ProviderQuota>>? fallbackSingleFlight;
  final effectiveBoundedSnapshot = boundedSnapshot ??
      (deadline, {maxAgeSeconds = defaultBoundedSnapshotMaxAgeSeconds}) {
        fallbackSingleFlight ??= ExpiringSingleFlight<List<ProviderQuota>>(
          load: snapshot,
          now: now,
        );
        return resolveBoundedQuotaSnapshot(
          singleFlight: fallbackSingleFlight!,
          cachedSnapshot: cachedSnapshot,
          now: now,
          deadline: deadline,
          maxAgeSeconds: maxAgeSeconds,
        );
      };
  late final QuotaResourceSubscriptionHub subscriptionHub;
  subscriptionHub = QuotaResourceSubscriptionHub(
    snapshot: snapshot,
    burnByProvider: burnByProvider,
    leaseStore: leaseStore,
    catalog: catalog,
    now: now,
    autoStart: enableSubscriptionTimers,
    providersWithUsageCooldowns: providersWithUsageCooldowns,
    timerFactory: subscriptionTimerFactory,
    notifyUpdated: (uri) async {
      if (!server.isConnected) return;
      try {
        await server.server.notification(
          JsonRpcResourceUpdatedNotification(
            updatedParams: ResourceUpdatedNotification(uri: uri),
          ),
        );
      } catch (_) {}
    },
  );

  final listQuotasTool = server.registerTool(
    'list_quotas',
    title: 'List quotas',
    description:
        'Return normalized quota and runtime evidence for every connected '
        'provider as JSON. Per provider: account, plan, source_class, ok/stale, '
        'and rolling windows (label, used_percent or used/limit, resets_at). '
        'Longer windows that are spent are the binding constraint.',
    inputSchema: _profileAndAccountInputSchema,
    outputSchema: quotasSnapshotOutputSchema,
    annotations: _liveCollection,
    callback: (args, extra) async {
      final resolved = await _resolveToolSnapshot(
        args,
        snapshot,
        effectiveBoundedSnapshot,
        profileLoader,
        now,
      );
      final n = resolved.asOf;
      return CallToolResult.fromStructuredContent({
        ...resolved.deadlineMeta,
        ...quotasSnapshot(
          resolved.profiled.providers,
          n,
          profile: resolved.profiled.profile,
          accountFilter: resolved.profiled.accountFilter,
          error: resolved.profiled.error,
        ),
      });
    },
  );

  final providerWithMostHeadroomTool = server.registerTool(
    'provider_with_most_headroom',
    title: 'Provider with most headroom',
    description: 'Return the connected provider with the most remaining quota '
        'headroom (binding window governs availability; spent longer windows '
        'block use).',
    inputSchema: _profileAndAccountInputSchema,
    outputSchema: mostHeadroomOutputSchema,
    annotations: _liveCollection,
    callback: (args, extra) async {
      final resolved = await _resolveToolSnapshot(
        args,
        snapshot,
        effectiveBoundedSnapshot,
        profileLoader,
        now,
      );
      final n = resolved.asOf;
      return CallToolResult.fromStructuredContent(
        _withProfileMeta(
          {
            ...resolved.deadlineMeta,
            ...mostHeadroomResponse(resolved.profiled.providers, n),
          },
          resolved.profiled,
        ),
      );
    },
  );

  final suggestProviderTool = server.registerTool(
    'suggest_provider',
    title: 'Suggest provider',
    description:
        'Recommend which provider to route the next request to using remaining '
        'headroom after burn and active leases, falling back to local runtimes '
        'when subscriptions are low. Supports local_first, quota_stretch, and '
        'explicit cost_penalties.',
    inputSchema: _routingInputSchema,
    outputSchema: suggestOutputSchema,
    annotations: _liveCollection,
    callback: (args, extra) async {
      final costPolicy = _routingCostPolicy(args);
      final routeRequirements = _routeRequirementsFromArgs(args);
      final stretchPolicy = _quotaStretchPolicy(
        args,
        profilePolicy: _requestedProfilePolicy(args, profileLoader),
      );
      if (routeRequirements.error != null ||
          costPolicy.error != null ||
          stretchPolicy.error != null) {
        final profiled = await _profiledSnapshot(
          args,
          () async => const <ProviderQuota>[],
          profileLoader,
        );
        final n = now();
        final response = decide(const [], n).route.toJson();
        response['error'] =
            routeRequirements.error ?? costPolicy.error ?? stretchPolicy.error;
        // This validation error returns before any lease read, so the empty
        // active_leases is a complete view, matching the schema's required flag.
        response['lease_store_available'] = true;
        return CallToolResult.fromStructuredContent(
          _withProfileMeta(response, profiled),
        );
      }
      final resolved = await _resolveToolSnapshot(
        args,
        snapshot,
        effectiveBoundedSnapshot,
        profileLoader,
        now,
      );
      final n = resolved.asOf;
      final profiled = resolved.profiled;
      if (profiled.error != null) {
        final response = decide(const [], n).route.toJson();
        response['error'] = profiled.error;
        response['lease_store_available'] = true;
        return CallToolResult.fromStructuredContent(
          _withProfileMeta(response, profiled),
        );
      }
      final results = profiled.providers;
      final leaseState = leaseStore.activeState(n);
      return CallToolResult.fromStructuredContent(
        _withProfileMeta(
          {
            ...suggestResponse(
              results,
              n,
              burnStatsByProvider: burnByProvider(results, n),
              activeLeases: leaseState.activeLeases,
              leaseStoreAvailable: leaseState.available,
              leaseStoreReason: leaseState.reason,
              preferLocal: args['local_first'] == true,
              quotaStretch: stretchPolicy.enabled,
              quotaStretchThreshold: stretchPolicy.threshold,
              costPenaltyByProvider: costPolicy.penalties,
              costWeight: costPolicy.weight,
              pipePenaltyByProvider:
                  loadRoutedRequestSummary().pipePenaltyByProvider(now: n),
              catalog: catalog,
              routeRequirements: routeRequirements.requirements,
              preferenceOrder: profiled.preferenceOrder,
              fitrEvidence: loadFitrEvidenceMap(now: n),
              snapshotSource: resolved.bounded == null
                  ? 'live'
                  : resolved.bounded!.answeredFrom.wireName,
              snapshotAsOf: resolved.deadlineMeta['snapshot_as_of'] as int?,
              snapshotStale: resolved.deadlineMeta['snapshot_stale'] as bool?,
            ),
            ...resolved.deadlineMeta,
          },
          profiled,
        ),
      );
    },
  );

  final decideNowTool = server.registerTool(
    'decide_now',
    title: 'Decide now from cache',
    description:
        'Return a routing decision from the latest cached quota snapshot without '
        'forcing a live provider collection. The response always states the '
        'cache source, snapshot_as_of, snapshot_age_seconds, snapshot_stale, '
        'and snapshot_stale_scope. The scope is the whole snapshot after any '
        'profile, account, and exclude filters, while ranked candidates carry '
        'provider-level staleness. This lets a router decide whether the answer '
        'is fresh enough for a per-request path. Active temporary leases are applied to effective '
        'headroom; reading them may compact expired records in the local lease '
        'ledger. Accepts the same local_first, quota_stretch, and explicit '
        'cost_penalties routing policy as suggest_provider.',
    inputSchema: JsonSchema.object(
      properties: {
        'profile': JsonSchema.string(
          description:
              'Optional local named profile to filter providers/accounts.',
        ),
        'account': _accountSelectorInputSchema(
          'Optional exact account label to route within after profile filtering.',
        ),
        'exclude': JsonSchema.array(
          items: JsonSchema.string(),
          description:
              'Optional provider ids to ignore for this one request, after profile filtering.',
        ),
        'max_age_seconds': JsonSchema.integer(
          description:
              'Age above which snapshot_stale becomes true. Defaults to 300.',
        ),
        'local_first': JsonSchema.boolean(
          description:
              'Prefer a local runtime before spending subscription quota when one is available.',
        ),
        'quota_stretch': JsonSchema.boolean(
          description:
              'Use measured included quota at or above the stretch threshold, then prefer an on-device runtime.',
        ),
        'quota_stretch_threshold_percent': JsonSchema.number(
          description:
              'Quota-stretch reserve from 20 through 50; defaults to 25.',
        ),
        'task': JsonSchema.string(
          description:
              'Optional provider-route capability profile: simple, standard, hard, complex, or reasoning.',
        ),
        'min_context': JsonSchema.integer(
          description:
              'Require a provider with at least one model of this context.',
        ),
        ..._capabilityFlags,
        'tier_floor': JsonSchema.string(
          description: 'Minimum provider tier: light, standard, or flagship.',
        ),
        'tier_ceiling': JsonSchema.string(
          description: 'Maximum provider tier: light, standard, or flagship.',
        ),
        'budget': JsonSchema.string(
          description:
              'Provider-route model classification filter: any, quota, or local. Defaults to quota when any capability filter is supplied; runtime classification does not prove execution location or cost.',
        ),
        'cost_penalties': JsonSchema.object(
          description:
              'Optional provider-id to relative cost-penalty map. Values are explicit caller policy, not inferred prices.',
        ),
        'cost_weight': JsonSchema.number(
          description:
              'Optional cost penalty weight, 0..10. Defaults to 1 when cost_penalties is provided.',
        ),
      },
    ),
    outputSchema: decideNowOutputSchema,
    annotations: _localMaintenance,
    callback: (args, extra) async {
      final n = now();
      final rawMaxAge = args['max_age_seconds'];
      final maxAge =
          rawMaxAge is num && rawMaxAge.isFinite ? rawMaxAge.toInt() : 300;
      final boundedMaxAge = maxAge.clamp(0, 86400).toInt();
      final costPolicy = _routingCostPolicy(args);
      final routeRequirements = _routeRequirementsFromArgs(args);
      final preflight = await _profiledSnapshot(
        args,
        () async => const <ProviderQuota>[],
        profileLoader,
      );
      final stretchPolicy = _quotaStretchPolicy(
        args,
        profilePolicy: preflight.routingPolicy,
      );
      final argumentError = preflight.error ??
          routeRequirements.error ??
          costPolicy.error ??
          stretchPolicy.error;
      if (argumentError != null) {
        final response = decideNowResponse(
          const CachedQuotaSnapshot.empty(),
          n,
          maxAgeSeconds: boundedMaxAge,
          catalog: catalog,
        );
        response['error'] = argumentError;
        return CallToolResult.fromStructuredContent(
          _withProfileMeta(response, preflight),
        );
      }
      final cached = await cachedSnapshot();
      final profiled = await _profiledSnapshot(
        args,
        () async => cached.providers,
        profileLoader,
      );
      if (profiled.error != null) {
        final response = decideNowResponse(
          const CachedQuotaSnapshot.empty(),
          n,
          maxAgeSeconds: boundedMaxAge,
          catalog: catalog,
        );
        response['error'] = profiled.error;
        return CallToolResult.fromStructuredContent(
          _withProfileMeta(response, profiled),
        );
      }
      final leaseState = leaseStore.activeState(n);
      return CallToolResult.fromStructuredContent(
        _withProfileMeta(
          decideNowResponse(
            CachedQuotaSnapshot(
              providers: profiled.providers,
              asOf: _filteredCachedSnapshotAsOf(cached, profiled.providers),
              source: cached.source,
            ),
            n,
            maxAgeSeconds: boundedMaxAge,
            burnStatsByProvider: burnByProvider(profiled.providers, n),
            activeLeases: leaseState.activeLeases,
            leaseStoreAvailable: leaseState.available,
            leaseStoreReason: leaseState.reason,
            preferLocal: args['local_first'] == true,
            quotaStretch: stretchPolicy.enabled,
            quotaStretchThreshold: stretchPolicy.threshold,
            costPenaltyByProvider: costPolicy.penalties,
            costWeight: costPolicy.weight,
            pipePenaltyByProvider:
                loadRoutedRequestSummary().pipePenaltyByProvider(now: n),
            catalog: catalog,
            preferenceOrder: profiled.preferenceOrder,
            fitrEvidence: loadFitrEvidenceMap(now: n),
            routeRequirements: routeRequirements.requirements,
          ),
          profiled,
        ),
      );
    },
  );

  final reserveProviderTool = server.registerTool(
    'reserve_provider',
    title: 'Reserve provider',
    description:
        'Create a short local routing lease for the current best subscription, '
        'or for an explicit provider/account. The lease reduces that account'
        "'s effective headroom for later suggestions so parallel agents do not all "
        'choose the same provider at once. The lease write is local and expires '
        'automatically. Target selection performs live metadata collection, '
        'which can contact provider endpoints, refresh local state, and run '
        'Antigravity onboarding, but never calls a model.',
    inputSchema: JsonSchema.object(
      properties: {
        'provider': _providerSelectorInputSchema(
          'Optional provider id to reserve. If omitted, quotabot reserves '
          'the current best subscription.',
        ),
        'account': _accountSelectorInputSchema(
          'Optional account disambiguator for provider.',
        ),
        'profile': JsonSchema.string(
          description:
              'Optional local named profile to filter providers/accounts.',
        ),
        'exclude': JsonSchema.array(
          items: JsonSchema.string(),
          description:
              'Optional provider ids to ignore for this one request, after profile filtering.',
        ),
        'lease_seconds': JsonSchema.integer(
          description:
              'Lease TTL in seconds, 15 through 3600. Out of range is rejected.',
        ),
        'weight_percent': JsonSchema.number(
          description:
              'Effective-headroom discount, 1 through 50. Out of range is rejected.',
        ),
        'client': JsonSchema.string(
          description: 'Optional caller label stored with the local lease.',
        ),
        'idempotency_key': _idempotencyKeyInputSchema(
          'Optional retry key; a matching active lease is reused.',
        ),
      },
    ),
    outputSchema: reserveProviderOutputSchema,
    annotations: _liveCollection,
    callback: (args, extra) async {
      final providerSelection = parseExactProviderSelector(args['provider']);
      final idempotencySelection = parseIdempotencyKey(
        args['idempotency_key'],
      );
      final stretchPolicy = _quotaStretchPolicy(
        args,
        profilePolicy: _requestedProfilePolicy(args, profileLoader),
      );
      final leaseSeconds = parseLeaseSeconds(args['lease_seconds']);
      final weightPercent = parseLeaseWeight(args['weight_percent']);
      final client = parseLeaseClient(args['client']);
      final requestError =
          providerSelection.error ?? idempotencySelection.error;
      if (requestError != null) {
        return CallToolResult.fromStructuredContent(
          _reserveUnavailable(requestError, now()),
        );
      }
      final fieldError = stretchPolicy.error ??
          leaseSeconds.error ??
          weightPercent.error ??
          client.error;
      if (fieldError != null) {
        final profiled = await _profiledSnapshot(
          args,
          () async => const <ProviderQuota>[],
          profileLoader,
        );
        return CallToolResult.fromStructuredContent(
          _withProfileMeta(
            _reserveUnavailable(profiled.error ?? fieldError, now()),
            profiled,
          ),
        );
      }
      final profiled = await _profiledSnapshot(args, snapshot, profileLoader);
      final n = now();
      if (profiled.error != null) {
        return CallToolResult.fromStructuredContent(
          _withProfileMeta(
            _reserveUnavailable(profiled.error!, n),
            profiled,
          ),
        );
      }

      final results = profiled.providers;
      final resolvedStretchPolicy = _quotaStretchPolicy(
        args,
        profilePolicy: profiled.routingPolicy,
      );
      if (resolvedStretchPolicy.error != null) {
        return CallToolResult.fromStructuredContent(
          _withProfileMeta(
            _reserveUnavailable(resolvedStretchPolicy.error!, n),
            profiled,
          ),
        );
      }
      final burnStats = burnByProvider(results, n);
      final pipePenalties =
          loadRoutedRequestSummary().pipePenaltyByProvider(now: n);
      final requestedProvider = providerSelection.value;
      final admissionGates = providerRouteCapabilityGates(
        results,
        n,
        catalog: catalog,
      ).requestAdmissionByQuotaKey;
      bool admissionAllowsReuse(ProviderQuota quota) =>
          !quota.requestAdmission.blocksRequests &&
          !(admissionGates[quotaIdentityKeyFor(quota)]?.blocksRequests ??
              false);
      final requestedAccount = profiled.accountFilter;
      final explicit = requestedProvider != null;
      final idempotencyKey = idempotencySelection.value;
      final preferLocal = args['local_first'] == true;
      final fitrEvidence = loadFitrEvidenceMap(now: n);

      if (!explicit) {
        final reservation = leaseStore.selectAndReserve(
          select: (activeLeases) {
            final target = decide(
              results,
              n,
              context: providerRouteDecisionContext(
                results,
                n,
                burnStatsByProvider: burnStats,
                activeLeases: activeLeases,
                pipePenaltyByProvider: pipePenalties,
                catalog: catalog,
                preferenceOrder: profiled.preferenceOrder,
                preferLocal: preferLocal,
                quotaStretch: resolvedStretchPolicy.enabled,
                quotaStretchThreshold: resolvedStretchPolicy.threshold,
                fitrEvidence: fitrEvidence,
              ),
            ).route.recommended;
            if (target == null) {
              return const RouteLeaseSelection.unavailable(
                'no reservable provider available',
              );
            }
            if (target.isLocal) {
              return const RouteLeaseSelection.unavailable(
                'local runtimes do not need quota leases',
              );
            }
            if (!target.available || (target.effectiveHeadroom ?? 0) <= 0) {
              return RouteLeaseSelection.unavailable(
                '${target.provider} has no effective headroom available',
              );
            }
            return RouteLeaseSelection.selected(
              RouteLeaseTarget(
                provider: target.provider,
                account: target.account,
              ),
            );
          },
          now: n,
          leaseSeconds: leaseSeconds.value!,
          weightPercent: weightPercent.value!,
          client: client.value,
          idempotencyKey: idempotencyKey,
          reuseWhere: (lease) => results.any(
            (quota) =>
                normalizeLeaseProvider(quota.provider) == lease.provider &&
                normalizeLeaseAccount(quota.account) == lease.account &&
                admissionAllowsReuse(quota),
          ),
        );
        return CallToolResult.fromStructuredContent(
          _withProfileMeta(_reserveJson(reservation, n), profiled),
        );
      }

      final reservation = leaseStore.selectAndReserve(
        select: (activeLeases) {
          final target = _explicitReserveTarget(
            results,
            n,
            requestedProvider,
            requestedAccount,
            activeLeases,
            burnStats,
            pipePenalties,
            catalog,
            preferenceOrder: profiled.preferenceOrder,
            preferLocal: preferLocal,
            quotaStretch: resolvedStretchPolicy.enabled,
            quotaStretchThreshold: resolvedStretchPolicy.threshold,
            fitrEvidence: fitrEvidence,
          );
          if (target == null) {
            return const RouteLeaseSelection.unavailable(
              'requested provider/account unavailable',
            );
          }
          if (target.isLocal) {
            return const RouteLeaseSelection.unavailable(
              'local runtimes do not need quota leases',
            );
          }
          if (!target.available || (target.effectiveHeadroom ?? 0) <= 0) {
            return RouteLeaseSelection.unavailable(
              '${target.provider} has no effective headroom available',
            );
          }
          return RouteLeaseSelection.selected(
            RouteLeaseTarget(
              provider: target.provider,
              account: target.account,
            ),
          );
        },
        now: n,
        leaseSeconds: leaseSeconds.value!,
        weightPercent: weightPercent.value!,
        client: client.value,
        idempotencyKey: idempotencyKey,
        reuseWhere: (lease) => results.any(
          (quota) =>
              quota.provider == requestedProvider &&
              (requestedAccount == null || quota.account == requestedAccount) &&
              normalizeLeaseProvider(quota.provider) == lease.provider &&
              normalizeLeaseAccount(quota.account) == lease.account &&
              admissionAllowsReuse(quota),
        ),
      );
      return CallToolResult.fromStructuredContent(
        _withProfileMeta(_reserveJson(reservation, n), profiled),
      );
    },
  );

  final releaseProviderTool = server.registerTool(
    'release_provider',
    title: 'Release provider reservation',
    description: 'Idempotently release a local routing lease before expiry.',
    inputSchema: JsonSchema.object(
      properties: {
        'lease_id': JsonSchema.string(
            description: 'Lease id returned by reserve_provider.'),
      },
      required: ['lease_id'],
    ),
    outputSchema: releaseProviderOutputSchema,
    annotations: _localRelease,
    callback: (args, extra) async {
      final n = now();
      final parsedId = parseLeaseId(args['lease_id']);
      final leaseId = parsedId.value;
      if (parsedId.error != null || leaseId == null) {
        final leaseState = leaseStore.activeState(n);
        return CallToolResult.fromStructuredContent(
          _releaseJson(
            RouteLeaseRelease(
              released: false,
              reason: parsedId.error ?? 'lease_id is required',
              lease: null,
              activeLeases: leaseState.activeLeases,
            ),
            '',
            n,
            leaseStoreAvailable: leaseState.available,
            leaseStoreReason: leaseState.reason,
          ),
        );
      }
      final release = leaseStore.release(leaseId: leaseId, now: n);
      return CallToolResult.fromStructuredContent(
        _releaseJson(release, leaseId, n),
      );
    },
  );

  final renewLeaseTool = server.registerTool(
    'renew_lease',
    title: 'Renew provider lease',
    description: 'Extend an active local routing lease TTL.',
    inputSchema: JsonSchema.object(
      properties: {
        'lease_id': JsonSchema.string(description: 'Active lease id.'),
        'lease_seconds': JsonSchema.integer(
          description: 'New TTL seconds ($minLeaseSeconds..$maxLeaseSeconds).',
        ),
      },
      required: ['lease_id'],
      additionalProperties: false,
    ),
    outputSchema: renewLeaseOutputSchema,
    annotations: _localMaintenance,
    callback: (args, extra) async {
      final n = now();
      final parsedId = parseLeaseId(args['lease_id']);
      final parsedSeconds = parseLeaseSeconds(args['lease_seconds']);
      final error = parsedId.error ?? parsedSeconds.error;
      if (error != null ||
          parsedId.value == null ||
          parsedSeconds.value == null) {
        final leaseState = leaseStore.activeState(n);
        return CallToolResult.fromStructuredContent(
          _renewJson(
            RouteLeaseRenewal(
              renewed: false,
              reason: error ?? 'lease_id is invalid',
              lease: null,
              activeLeases: leaseState.activeLeases,
            ),
            parsedId.value ?? '',
            n,
            leaseStoreAvailable: leaseState.available,
            leaseStoreReason: leaseState.reason,
          ),
        );
      }
      final leaseId = parsedId.value!;
      final renewal = leaseStore.renew(
        leaseId: leaseId,
        now: n,
        leaseSeconds: parsedSeconds.value!,
      );
      return CallToolResult.fromStructuredContent(
        _renewJson(renewal, leaseId, n),
      );
    },
  );

  final reportOutcomeTool = server.registerTool(
    'report_outcome',
    title: 'Report harness outcome',
    description: 'Record a content-free harness outcome enum locally.',
    inputSchema: JsonSchema.object(
      properties: {
        'provider': JsonSchema.string(),
        'outcome': JsonSchema.string(
          enumValues: HarnessOutcomeKind.values
              .map((kind) => kind.wireName)
              .toList(growable: false),
        ),
        'account': JsonSchema.string(),
        'lease_id': JsonSchema.string(),
        'http_status': JsonSchema.integer(minimum: 100, maximum: 599),
        'retry_after_seconds': JsonSchema.integer(minimum: 0, maximum: 86400),
        'harness': JsonSchema.string(
          enumValues: HarnessSourceKind.values
              .map((kind) => kind.wireName)
              .toList(growable: false),
        ),
      },
      required: ['provider', 'outcome'],
      additionalProperties: false,
    ),
    outputSchema: reportOutcomeOutputSchema,
    annotations: _localMaintenance,
    callback: (args, extra) async {
      const allowedFields = {
        'provider',
        'outcome',
        'account',
        'lease_id',
        'http_status',
        'retry_after_seconds',
        'harness',
      };
      String? unknown;
      for (final key in args.keys) {
        if (!allowedFields.contains(key)) {
          unknown = 'unknown field: $key';
          break;
        }
      }
      final n = now();
      if (unknown != null) {
        final payload = HarnessOutcomeWriteResult(
          recorded: false,
          reason: unknown,
          pipeHealth: litellmPipeHealthNoData,
          routingPenaltyPercent: 0,
          asOf: n,
        ).toJson();
        return CallToolResult(
          content: [TextContent(text: jsonEncode(payload))],
          structuredContent: payload,
          isError: true,
        );
      }
      final result = recordHarnessOutcome(
        provider: args['provider'],
        outcome: args['outcome'],
        account: args['account'],
        leaseId: args['lease_id'],
        httpStatus: args['http_status'],
        retryAfterSeconds: args['retry_after_seconds'],
        harness: args['harness'],
        leaseStore: leaseStore,
        now: n,
      );
      final payload = result.toJson();
      if (!result.recorded) {
        return CallToolResult(
          content: [TextContent(text: jsonEncode(payload))],
          structuredContent: payload,
          isError: true,
        );
      }
      return CallToolResult.fromStructuredContent(payload);
    },
  );

  final listModelsTool = server.registerTool(
    'list_models',
    title: 'List models',
    description:
        'Return model candidates for providers represented in the current '
        'registry, each tagged with its known budget gate and capability hints. '
        'Eligible local-runtime entries include passive hardware-fit evidence. '
        'Non-local providers without quota windows and providers without catalog '
        'models are omitted; known entries may remain with available=false. '
        'Local-runtime inventory is read live and cloud capability hints come '
        'from a refreshable catalog. budget=local excludes cloud-offloaded '
        'models and declared or unresolved upstream routing. Local models '
        'carry execution_location remote or unknown. unknown preserves legacy '
        'eligibility and does not prove execution location. budget=quota '
        'allows measured quota plans plus eligible local-runtime models.',
    inputSchema: _modelFilterInputSchema,
    outputSchema: listModelsOutputSchema,
    annotations: _liveCollection,
    callback: (args, extra) async {
      final requirements = _requirementsFromArgs(args);
      if (requirements.error != null) {
        final profiled = await _profiledSnapshot(
          args,
          () async => const <ProviderQuota>[],
          profileLoader,
        );
        return CallToolResult.fromStructuredContent(
          _withProfileMeta(
            _modelRegistryError(now(), requirements.error!),
            profiled,
          ),
        );
      }
      final resolved = await _resolveToolSnapshot(
        args,
        snapshot,
        effectiveBoundedSnapshot,
        profileLoader,
        now,
      );
      final n = resolved.asOf;
      return CallToolResult.fromStructuredContent(
        _withProfileMeta(
          {
            ...resolved.deadlineMeta,
            ...modelRegistryJson(
              resolved.profiled.providers,
              n,
              catalog: catalog,
              requirements: requirements.requirements,
              fitrEvidence: loadFitrEvidenceMap(now: n),
            ),
          },
          resolved.profiled,
        ),
      );
    },
  );

  final suggestModelTool = server.registerTool(
    'suggest_model',
    title: 'Suggest model',
    description:
        'Recommend one concrete model that meets caller-supplied requirements '
        'and has budget. Available entries lead; optional expiring-quota policy '
        'can override local preference, otherwise local-runtime entries lead, '
        'on-device before cloud-offloaded, loaded before cold, then passive '
        'hardware fit, provider-declared tier, and headroom. quotabot '
        'does not compare model prices or infer quality, and never reads the task. '
        'The default budget is quota, which admits measured included quota and '
        'on-device local runtimes. Takes the same filter as list_models; pass '
        'budget=any explicitly to admit credit-backed or paid API candidates.',
    inputSchema: _modelSuggestionInputSchema,
    outputSchema: suggestModelOutputSchema,
    annotations: _liveCollection,
    callback: (args, extra) async {
      final requirements = _requirementsFromArgs(
        args,
        defaultBudgetPolicy: ModelBudgetPolicy.quota,
      );
      if (requirements.error != null) {
        final profiled = await _profiledSnapshot(
          args,
          () async => const <ProviderQuota>[],
          profileLoader,
        );
        return CallToolResult.fromStructuredContent(
          _withProfileMeta(
            _modelSuggestionError(now(), requirements.error!),
            profiled,
          ),
        );
      }
      final resolved = await _resolveToolSnapshot(
        args,
        snapshot,
        effectiveBoundedSnapshot,
        profileLoader,
        now,
      );
      final n = resolved.asOf;
      final burnStats = burnByProvider(resolved.profiled.providers, n);
      final useExpiringQuota = args['use_expiring_quota'] == true;
      return CallToolResult.fromStructuredContent(
        _withProfileMeta(
          {
            ...resolved.deadlineMeta,
            ...suggestModel(
              resolved.profiled.providers,
              n,
              catalog: catalog,
              requirements: requirements.requirements,
              useExpiringQuota: useExpiringQuota,
              expiringQuotaByProvider: useExpiringQuota
                  ? expiringQuotaSignals(
                      resolved.profiled.providers,
                      n,
                      burnStatsByProvider: burnStats,
                    )
                  : const <String, ExpiringQuotaSignal>{},
              fitrEvidence: loadFitrEvidenceMap(now: n),
            ).toJson(n),
          },
          resolved.profiled,
        ),
      );
    },
  );

  final checkProviderAvailabilityTool = server.registerTool(
    'check_provider_availability',
    title: 'Check provider availability',
    description:
        'Check whether a provider has usable quota right now, its headroom '
        'percent, and binding reset time.',
    inputSchema: JsonSchema.object(
      properties: {
        'provider': _providerSelectorInputSchema(
          'Provider id: codex, claude, grok, antigravity, kiro, cursor, '
          'windsurf, or a local runtime.',
        ),
        'account': _accountSelectorInputSchema(
          'Optional exact account label for providers with multiple accounts.',
        ),
        'profile': JsonSchema.string(
          description:
              'Optional local named profile to filter providers/accounts.',
        ),
        'deadline_ms': _deadlineMsProperty,
      },
      required: ['provider'],
    ),
    outputSchema: availabilityOutputSchema,
    annotations: _liveCollection,
    callback: (args, extra) async {
      final providerSelection = parseExactProviderSelector(args['provider']);
      final accountSelection = parseExactAccountSelector(args['account']);
      if (providerSelection.error != null ||
          providerSelection.value == null ||
          accountSelection.error != null) {
        return CallToolResult.fromStructuredContent(
          availabilityResponse(
            const [],
            now(),
            args['provider'],
            args['account'],
          ),
        );
      }
      final resolved = await _resolveToolSnapshot(
        args,
        snapshot,
        effectiveBoundedSnapshot,
        profileLoader,
        now,
      );
      final n = resolved.asOf;
      if (resolved.profiled.error != null) {
        return CallToolResult.fromStructuredContent(
          _withProfileMeta(
            {
              'schema': quotabotCheckV1SchemaId,
              'as_of': n,
              'provider': providerSelection.value,
              if (accountSelection.value != null)
                'account': accountSelection.value,
              'error': resolved.profiled.error,
            },
            resolved.profiled,
          ),
        );
      }
      return CallToolResult.fromStructuredContent(
        _withProfileMeta(
          {
            ...resolved.deadlineMeta,
            ...availabilityResponse(
              resolved.profiled.providers,
              n,
              providerSelection.value,
              accountSelection.value,
            ),
          },
          resolved.profiled,
        ),
      );
    },
  );

  server.registerResource(
    'quotas',
    quotasCurrentResourceUri,
    (
      description: 'Full live normalized quota snapshot across all providers. '
          'JSON object with schema, generated_at, and a providers list. Each '
          'provider has account, plan, ok, stale, and windows (label, '
          'used_percent, resets_at). Binding longer windows override shorter '
          'ones for availability.',
      mimeType: 'application/json',
    ),
    (uri, extra) async => ReadResourceResult(
      ttlMs: 0,
      cacheScope: CacheScope.private,
      contents: [
        TextResourceContents(
          uri: uri.toString(),
          mimeType: 'application/json',
          text: const JsonEncoder.withIndent('  ')
              .convert(quotasSnapshot(await snapshot(), now())),
        ),
      ],
    ),
  );
  server.registerResource(
    'quota_alerts',
    quotasAlertsResourceUri,
    (
      description: 'Last MCP quota alerts fired by the subscription loop. '
          'JSON object with schema quotabot.alerts.v1 and alert metadata only.',
      mimeType: 'application/json',
    ),
    (uri, extra) async => ReadResourceResult(
      ttlMs: 0,
      cacheScope: CacheScope.private,
      contents: [
        TextResourceContents(
          uri: uri.toString(),
          mimeType: 'application/json',
          text: const JsonEncoder.withIndent('  ')
              .convert(subscriptionHub.alertsResource()),
        ),
      ],
    ),
  );
  if (compactDiscovery) {
    _registerCompactDiscovery(server, [
      listQuotasTool,
      providerWithMostHeadroomTool,
      suggestProviderTool,
      decideNowTool,
      reserveProviderTool,
      releaseProviderTool,
      renewLeaseTool,
      reportOutcomeTool,
      listModelsTool,
      suggestModelTool,
      checkProviderAvailabilityTool,
    ]);
  }
  _registerQuotaResourceSubscriptions(server, subscriptionHub);
  if (_serverAcceptsStatelessSubscriptions(server)) {
    _registerModernQuotaSubscriptions(server, subscriptionHub);
  }
  return subscriptionHub;
}

// Only the standalone server opts into this discovery view. The original
// registrations still validate both arguments and structured results on calls.
void _registerCompactDiscovery(
    McpServer server, List<RegisteredTool> registered) {
  List<Tool> definitions({required bool modern}) {
    final tools = [
      for (final tool in registered)
        Tool(
          name: tool.name,
          title: tool.title,
          description: tool.description,
          inputSchema: tool.inputSchema!,
          outputSchema: _compactOutput(tool.outputSchema!),
          annotations: tool.annotations,
          execution: modern ? null : tool.execution,
        ),
    ];
    if (modern) tools.sort((a, b) => a.name.compareTo(b.name));
    return List.unmodifiable(tools);
  }

  final legacyTools = definitions(modern: false);
  final modernTools = definitions(modern: true);
  server.server.setRequestHandler<JsonRpcListToolsRequest>(
    Method.toolsList,
    (request, extra) async {
      final version = request.meta?[McpMetaKey.protocolVersion];
      final modern = version is String && isStatelessProtocolVersion(version);
      return ListToolsResult(tools: modern ? modernTools : legacyTools);
    },
    (id, params, meta) => JsonRpcListToolsRequest.fromJson({
      'jsonrpc': jsonRpcVersion,
      'id': id,
      'method': Method.toolsList,
      'params': params,
      if (meta != null) '_meta': meta,
    }),
  );
}

JsonObject _compactOutput(JsonObject full) {
  const decisionFields = {
    'provider',
    'available',
    'headroom_percent',
    'resets_at',
    'next_step',
    'recommended',
    'answered_from',
    'refreshing_providers',
    'error',
  };
  return JsonSchema.object(
    properties: {
      for (final field in full.properties!.entries)
        if ((full.required?.contains(field.key) ?? false) ||
            decisionFields.contains(field.key))
          field.key: _advertisedType(field.value),
    },
    required: full.required,
  );
}

JsonSchema _advertisedType(JsonSchema schema) {
  if (schema is JsonUnion) {
    return JsonSchema.union(schema.schemas.map(_advertisedType).toList());
  }
  final type = schema.toJson()['type'];
  return JsonSchema.fromJson({if (type != null) 'type': type});
}

/// Legacy profiles reject the stateless acknowledgment notification. Stable
/// profiles accept it before any connection has negotiated a revision.
bool _serverAcceptsStatelessSubscriptions(McpServer server) {
  try {
    server.server.assertNotificationCapability(
      Method.notificationsSubscriptionsAcknowledged,
    );
    return true;
  } on StateError {
    return false;
  }
}
