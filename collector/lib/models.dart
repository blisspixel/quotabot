/// Normalized quota model shared by every provider adapter and the UI.
library;

import 'dart:async';

import 'credential_identity.dart';
import 'model_quota_matching.dart';
import 'provider_source.dart';

export 'credential_identity.dart';
export 'provider_source.dart';

/// Conservative defaults for use-it-or-lose-it quota signals. These defaults
/// are shared by provider routing and concrete-model routing so both surfaces
/// agree on what counts as meaningful projected waste.
const double kDefaultExpiringQuotaWasteThreshold = 35.0;
const int kDefaultExpiringQuotaMaxHours = 24;

/// Remaining headroom at or below this percent is treated as spent.
///
/// Provider quota APIs and user-facing surfaces round differently near zero.
/// Keeping a 1.5 percent buffer avoids routing to a sliver that still renders as
/// "1% free" after whole-percent display rounding and may already be rejected.
const double kSpentHeadroomFloor = 1.5;

/// Inspectable model advice attached to a provider route, not an execution grant.
class LocalRouteModelAdvice {
  final int? contextTokens;
  final String? localReadiness;
  final String? hardwareFit;
  final String? modelId;
  final int minContextTokens;
  final bool meetsContextFloor;
  final String reason;

  const LocalRouteModelAdvice({
    this.contextTokens,
    this.localReadiness,
    this.hardwareFit,
    this.modelId,
    required this.minContextTokens,
    required this.meetsContextFloor,
    required this.reason,
  });

  Map<String, dynamic> toJson() => {
        if (contextTokens != null) 'context_tokens': contextTokens,
        if (localReadiness != null) 'local_readiness': localReadiness,
        if (hardwareFit != null) 'hardware_fit': hardwareFit,
        if (modelId != null) 'model_id': modelId,
        'min_context_tokens': minContextTokens,
        'meets_context_floor': meetsContextFloor,
        'reason': reason,
      };
}

/// Provider-declared request admission, separate from measured quota usage.
/// Positive or absent evidence never overrides other availability constraints.
enum RequestAdmission {
  notReported('not_reported'),
  allowed('allowed'),
  denied('denied'),
  unresolved('unresolved');

  const RequestAdmission(this.wireName);

  final String wireName;

  bool get blocksRequests =>
      this == RequestAdmission.denied || this == RequestAdmission.unresolved;

  static const wireValues = ['not_reported', 'allowed', 'denied', 'unresolved'];

  /// Unknown persisted declarations remain a veto rather than becoming absence.
  static RequestAdmission fromWire(Object? value) => switch (value) {
        'not_reported' => RequestAdmission.notReported,
        'allowed' => RequestAdmission.allowed,
        'denied' => RequestAdmission.denied,
        'unresolved' => RequestAdmission.unresolved,
        _ => RequestAdmission.unresolved,
      };

  /// Combines constraints without letting a healthier sibling erase a veto.
  RequestAdmission combine(RequestAdmission other) {
    if (this == RequestAdmission.denied || other == RequestAdmission.denied) {
      return RequestAdmission.denied;
    }
    if (this == RequestAdmission.unresolved ||
        other == RequestAdmission.unresolved) {
      return RequestAdmission.unresolved;
    }
    if (this == RequestAdmission.notReported ||
        other == RequestAdmission.notReported) {
      return RequestAdmission.notReported;
    }
    return RequestAdmission.allowed;
  }
}

RequestAdmission _requestAdmissionFromJson(Map<String, dynamic> json) =>
    json.containsKey('request_admission')
        ? RequestAdmission.fromWire(json['request_admission'])
        : RequestAdmission.notReported;

/// A finite double from a JSON-decoded number, or null. `jsonEncode` throws on
/// NaN and infinities, and the routing and analytics math assume finite input,
/// so a non-finite value read back from a corrupt or hostile cache/history file
/// is dropped here at the boundary rather than propagated into a later crash.
double? finiteOrNull(Object? v) =>
    v is num && v.toDouble().isFinite ? v.toDouble() : null;

/// A single rolling limit window for a provider (e.g. a 5-hour or weekly cap).
class QuotaWindow {
  /// Short human label, e.g. "5h", "weekly", "daily".
  final String label;

  /// Percent of the window consumed, 0..100. Null if the provider exposes
  /// absolute counts but no percent (then [used]/[limit] are set instead).
  final double? usedPercent;

  /// Absolute used count, when the provider reports raw units instead of %.
  final num? used;

  /// Absolute limit, paired with [used].
  final num? limit;

  /// Unix epoch seconds when this window resets. Null if unknown.
  final int? resetsAt;

  QuotaWindow({
    required this.label,
    this.usedPercent,
    this.used,
    this.limit,
    this.resetsAt,
  });

  /// Best-effort percent used, deriving from used/limit when needed.
  ///
  /// Intentionally NOT clamped: the trust boundary
  /// ([unusableQuotaEvidenceDriftReason]) and `quotabot verify` rely on seeing a
  /// raw out-of-range value (a negative percent, or `used > limit` giving
  /// >100%) so they can reject or flag the read as drift rather than route on it.
  /// Clamping here would hide that from those checks. Display-time consumers
  /// clamp separately (see `windowUsedPercent`).
  double? get percent {
    if (usedPercent != null) return usedPercent;
    if (used != null && limit != null && limit! > 0) {
      return (used! / limit!) * 100.0;
    }
    return null;
  }

  /// True when the window is effectively exhausted.
  bool get exhausted {
    final value = percent;
    if (value == null) return false;
    if (!value.isFinite || value < 0 || value > 100) return true;
    return value >= 100 - kSpentHeadroomFloor;
  }

  Map<String, dynamic> toJson() => {
        'label': label,
        if (usedPercent != null) 'used_percent': usedPercent,
        if (used != null) 'used': used,
        if (limit != null) 'limit': limit,
        if (resetsAt != null) 'resets_at': resetsAt,
      };

  factory QuotaWindow.fromJson(Map<String, dynamic> j) => QuotaWindow(
        label: j['label'] as String,
        // Keep finite out-of-range values intact so the quota trust boundary
        // can reject a corrupt cache entry. Clamping a negative value to zero
        // here would launder it into a trusted 100%-free balance. Non-finite
        // numbers are still dropped because they cannot be JSON-encoded again.
        usedPercent: finiteOrNull(j['used_percent']),
        used: finiteOrNull(j['used']),
        limit: finiteOrNull(j['limit']),
        resetsAt: finiteOrNull(j['resets_at'])?.toInt(),
      );
}

/// Live per-model quota for either an exhaustive provider pool or a scoped
/// allowance layered over shared provider windows. Antigravity reports every
/// model family independently; Claude can report an additional cap for one
/// model such as Fable. Consumers must preserve that provider-specific scope so
/// an optional model cap never blocks unrelated models.
const int kMaxModelQuotaWindowLabelCharacters = 96;

class ModelQuota {
  /// Model name as the provider labels it, e.g. "Gemini 3.5 Flash". Effort or
  /// mode variants that share a pool are rolled up to this base name.
  final String model;

  /// Percent of this model's pool consumed, 0..100. Null when unknown.
  final double? usedPercent;

  /// Unix epoch seconds when this model's pool resets. Null when unknown.
  final int? resetsAt;

  /// Provider window identity for this scoped pool, for example `weekly`.
  ///
  /// This is distinct from [resetsAt]: a reset timestamp alone cannot identify
  /// a rolling or re-rated provider window, and guessing from time remaining
  /// can mislabel the same pool near its reset boundary.
  final String? windowLabel;

  /// Provider speed/category label, e.g. "Fast". Null when not exposed.
  final String? category;

  /// Short provider badge, e.g. "Limited time". Null when not exposed.
  final String? note;

  /// Admission of this named pool only, not the provider's unrelated models.
  final RequestAdmission requestAdmission;

  const ModelQuota({
    required this.model,
    this.usedPercent,
    this.resetsAt,
    this.windowLabel,
    this.category,
    this.note,
    this.requestAdmission = RequestAdmission.notReported,
  });

  /// Remaining headroom percent (100 - used), 0..100. Null when unknown.
  double? get remainingPercent {
    final u = usedPercent;
    if (u == null || !u.isFinite || u < 0 || u > 100) return null;
    return 100 - u;
  }

  /// True when this model's pool is effectively spent.
  bool get exhausted {
    final used = usedPercent;
    if (used == null) return false;
    if (!used.isFinite || used < 0 || used > 100) return true;
    return used >= 100 - kSpentHeadroomFloor;
  }

  Map<String, dynamic> toJson() => {
        'model': model,
        if (usedPercent != null) 'used_percent': usedPercent,
        if (resetsAt != null) 'resets_at': resetsAt,
        if (windowLabel != null) 'window_label': windowLabel,
        if (category != null) 'category': category,
        if (note != null) 'note': note,
        if (requestAdmission != RequestAdmission.notReported)
          'request_admission': requestAdmission.wireName,
      };

  factory ModelQuota.fromJson(Map<String, dynamic> j) => ModelQuota(
        model: j['model'] as String,
        // Preserve finite invalid values for drift/admission validation. In
        // particular, a negative cached percent must not become 100% remaining.
        usedPercent: finiteOrNull(j['used_percent']),
        resetsAt: finiteOrNull(j['resets_at'])?.toInt(),
        windowLabel: j['window_label'] as String?,
        category: j['category'] as String?,
        note: j['note'] as String?,
        requestAdmission: _requestAdmissionFromJson(j),
      );
}

/// One provider account's quota snapshot.
const providerQuotaSubscriptionKind = 'subscription';
const providerQuotaLocalKind = 'local';
const providerPipeHealthHealthy = 'healthy';
const providerPipeHealthThrottled = 'throttled';
const providerPipeHealthDegraded = 'degraded';
const providerPipeHealthNoData = 'no_data';
const providerPipeThrottlePenaltyPercent = 60.0;
const providerPipeDegradedPenaltyPercent = 30.0;
const providerPipeRetryAfterPenaltyMaxPercent = 20.0;
const providerPipeRoutingPenaltyMaxPercent = 80.0;
const providerPipeHealthValues = [
  providerPipeHealthHealthy,
  providerPipeHealthThrottled,
  providerPipeHealthDegraded,
  providerPipeHealthNoData,
];

String? providerPipeHealthFromWire(Object? value) =>
    value is String && providerPipeHealthValues.contains(value) ? value : null;

String? providerPipeHealthForHttpStatus(int statusCode) {
  if (statusCode == 429) return providerPipeHealthThrottled;
  if (statusCode >= 500 && statusCode <= 599) return providerPipeHealthDegraded;
  return null;
}

/// Classifies a thrown live-read error. A timeout means the provider's metadata
/// endpoint did not answer in time, which is a slow or rate-limited pipe, not a
/// broken login or a bad response, so it is reported as throttled and the
/// retry-and-back-off path applies. Everything else stays unclassified.
String? providerPipeHealthForReadError(Object error) =>
    error is TimeoutException ? providerPipeHealthThrottled : null;

double providerPipeRetryAfterPenaltyPercent(int? retryAfterSeconds) =>
    retryAfterSeconds == null
        ? 0.0
        : (retryAfterSeconds / 60.0)
            .clamp(0.0, providerPipeRetryAfterPenaltyMaxPercent)
            .toDouble();

double providerPipeHealthRoutingPenaltyPercent(
  String? pipeHealth, {
  int? retryAfterSeconds,
}) {
  final basePenalty = switch (pipeHealth) {
    providerPipeHealthThrottled => providerPipeThrottlePenaltyPercent,
    providerPipeHealthDegraded => providerPipeDegradedPenaltyPercent,
    _ => 0.0,
  };
  if (basePenalty <= 0) return 0.0;
  return (basePenalty + providerPipeRetryAfterPenaltyPercent(retryAfterSeconds))
      .clamp(0.0, providerPipeRoutingPenaltyMaxPercent)
      .toDouble();
}

int? boundedIntFromWire(Object? value, {required int min, int? max}) {
  final number = finiteOrNull(value);
  if (number == null || number.truncateToDouble() != number) return null;
  final parsed = number.toInt();
  if (parsed < min || (max != null && parsed > max)) return null;
  return parsed;
}

enum ProviderQuotaKind {
  subscription(providerQuotaSubscriptionKind),
  local(providerQuotaLocalKind);

  const ProviderQuotaKind(this.wireName);

  final String wireName;

  bool get isLocal => this == ProviderQuotaKind.local;

  static ProviderQuotaKind fromWire(String? value) => switch (value) {
        null || providerQuotaSubscriptionKind => ProviderQuotaKind.subscription,
        providerQuotaLocalKind => ProviderQuotaKind.local,
        _ => throw FormatException('unknown provider quota kind: $value'),
      };
}

/// Where a provider plan label came from.
///
/// A host credential label is useful diagnostic context, but it is not current
/// entitlement proof. Provider metadata is the only class that can prove an
/// included-plan classification for a spend-sensitive routing decision.
enum ProviderPlanEvidenceSource {
  hostCredential('host_credential'),
  providerMetadata('provider_metadata');

  const ProviderPlanEvidenceSource(this.wireName);

  final String wireName;

  static ProviderPlanEvidenceSource? fromWire(Object? value) => switch (value) {
        'host_credential' => ProviderPlanEvidenceSource.hostCredential,
        'provider_metadata' => ProviderPlanEvidenceSource.providerMetadata,
        _ => null,
      };

  static const wireValues = ['host_credential', 'provider_metadata'];
}

/// Passive memory capacity observed on the machine hosting a local runtime.
///
/// These values come from operating-system memory metadata and, when present,
/// the local NVIDIA driver utility. They are not a benchmark, allocation, model
/// load, or inference request. Numeric GPU memory and activity describe the
/// largest single device with supported driver evidence, so fit estimates never
/// combine separate devices. Name-only fallback evidence does not identify the
/// largest GPU or establish its capacity or utilization.
class LocalHardwareInfo {
  /// Unix epoch seconds when the capacity metadata was captured.
  final int asOf;

  /// Total physical system memory in bytes, when available.
  final int? systemMemoryTotalBytes;

  /// Physical system memory currently available in bytes, when available.
  final int? systemMemoryAvailableBytes;

  /// Total memory on the largest observed GPU in bytes, when available.
  final int? gpuMemoryTotalBytes;

  /// Currently free memory on that same GPU in bytes, when available.
  final int? gpuMemoryAvailableBytes;

  /// Current host GPU activity from a supported driver or operating-system
  /// counter, when available. This is host-scoped and must not be attributed to
  /// one loaded model.
  final int? gpuUtilizationPercent;

  /// Number of GPUs represented by the driver metadata.
  final int gpuCount;

  /// Display name of the selected GPU, when the operating system reports one.
  final String? gpuName;

  const LocalHardwareInfo({
    required this.asOf,
    this.systemMemoryTotalBytes,
    this.systemMemoryAvailableBytes,
    this.gpuMemoryTotalBytes,
    this.gpuMemoryAvailableBytes,
    this.gpuUtilizationPercent,
    this.gpuCount = 0,
    this.gpuName,
  });

  bool get hasMemoryEvidence =>
      systemMemoryTotalBytes != null || gpuMemoryTotalBytes != null;

  Map<String, dynamic> toJson() => {
        'as_of': asOf,
        if (systemMemoryTotalBytes != null)
          'system_memory_total_bytes': systemMemoryTotalBytes,
        if (systemMemoryAvailableBytes != null)
          'system_memory_available_bytes': systemMemoryAvailableBytes,
        if (gpuMemoryTotalBytes != null)
          'gpu_memory_total_bytes': gpuMemoryTotalBytes,
        if (gpuMemoryAvailableBytes != null)
          'gpu_memory_available_bytes': gpuMemoryAvailableBytes,
        if (gpuUtilizationPercent != null)
          'gpu_utilization_percent': gpuUtilizationPercent,
        if (gpuCount > 0) 'gpu_count': gpuCount,
        if (gpuName != null) 'gpu_name': gpuName,
      };

  factory LocalHardwareInfo.fromJson(Map<String, dynamic> json) {
    // 16 PiB is deliberately far above current workstation capacity while
    // bounding corrupt or hostile local snapshot values.
    const maxMemoryBytes = 16 * 1024 * 1024 * 1024 * 1024 * 1024;
    final systemTotal = boundedIntFromWire(
      json['system_memory_total_bytes'],
      min: 1,
      max: maxMemoryBytes,
    );
    final systemAvailable = systemTotal == null
        ? null
        : boundedIntFromWire(
            json['system_memory_available_bytes'],
            min: 0,
            max: systemTotal,
          );
    final gpuTotal = boundedIntFromWire(
      json['gpu_memory_total_bytes'],
      min: 1,
      max: maxMemoryBytes,
    );
    final gpuAvailable = gpuTotal == null
        ? null
        : boundedIntFromWire(
            json['gpu_memory_available_bytes'],
            min: 0,
            max: gpuTotal,
          );
    final gpuNameRaw = json['gpu_name'];
    final gpuName = gpuNameRaw is String && gpuNameRaw.trim().isNotEmpty
        ? gpuNameRaw.trim()
        : null;
    return LocalHardwareInfo(
      asOf: boundedIntFromWire(json['as_of'], min: 0) ?? 0,
      systemMemoryTotalBytes: systemTotal,
      systemMemoryAvailableBytes: systemAvailable,
      gpuMemoryTotalBytes: gpuTotal,
      gpuMemoryAvailableBytes: gpuAvailable,
      gpuUtilizationPercent: boundedIntFromWire(
        json['gpu_utilization_percent'],
        min: 0,
        max: 100,
      ),
      gpuCount: gpuTotal == null && gpuName == null
          ? 0
          : boundedIntFromWire(json['gpu_count'], min: 0, max: 64) ??
              (gpuName == null ? 0 : 1),
      gpuName: gpuName,
    );
  }
}

/// A self-reported manual quota retained beside one exact built-in
/// provider/account identity. It is presentation metadata only: the enclosing
/// [ProviderQuota] remains the sole routing, availability, and analytics
/// evidence for that identity.
class SupplementalManualQuota {
  final String displayName;
  final String? plan;
  final int asOf;
  final List<QuotaWindow> windows;

  const SupplementalManualQuota({
    required this.displayName,
    required this.asOf,
    required this.windows,
    this.plan,
  });

  Map<String, dynamic> toJson() => {
        'source': providerQuotaManualSource,
        'source_class': ProviderSourceClass.manual.wireName,
        'display_name': displayName,
        if (plan != null) 'plan': plan,
        'as_of': asOf,
        'windows': windows.map((window) => window.toJson()).toList(),
      };

  factory SupplementalManualQuota.fromJson(Map<String, dynamic> json) {
    if (json['source'] != providerQuotaManualSource ||
        json['source_class'] != ProviderSourceClass.manual.wireName) {
      throw const FormatException(
        'supplemental manual quota has invalid provenance',
      );
    }
    return SupplementalManualQuota(
      displayName: json['display_name'] as String,
      plan: json['plan'] as String?,
      asOf: json['as_of'] as int? ?? 0,
      windows: ((json['windows'] as List?) ?? const [])
          .map((window) => QuotaWindow.fromJson(
                (window as Map).cast<String, dynamic>(),
              ))
          .toList(),
    );
  }
}

/// Scope of a quota pool or credit balance.
enum PoolScope {
  accountWide('account_wide'),
  workspaceShared('workspace_shared'),
  modelScoped('model_scoped'),
  keyScoped('key_scoped'),
  deviceLocal('device_local'),
  unknown('unknown');

  const PoolScope(this.wireName);

  final String wireName;

  static const wireValues = [
    'account_wide',
    'workspace_shared',
    'model_scoped',
    'key_scoped',
    'device_local',
    'unknown',
  ];

  static PoolScope fromWire(Object? value) => switch (value) {
        'account_wide' => PoolScope.accountWide,
        'workspace_shared' => PoolScope.workspaceShared,
        'model_scoped' => PoolScope.modelScoped,
        'key_scoped' => PoolScope.keyScoped,
        'device_local' => PoolScope.deviceLocal,
        _ => PoolScope.unknown,
      };
}

/// Metering structure of a pool or credit balance.
enum PoolMeterType {
  rollingWindow('rolling_window'),
  calendarWindow('calendar_window'),
  weightedSharedCredits('weighted_shared_credits'),
  prepaidCurrency('prepaid_currency'),
  mediaCredits('media_credits'),
  unknown('unknown');

  const PoolMeterType(this.wireName);

  final String wireName;

  static const wireValues = [
    'rolling_window',
    'calendar_window',
    'weighted_shared_credits',
    'prepaid_currency',
    'media_credits',
    'unknown',
  ];

  static PoolMeterType fromWire(Object? value) => switch (value) {
        'rolling_window' => PoolMeterType.rollingWindow,
        'calendar_window' => PoolMeterType.calendarWindow,
        'weighted_shared_credits' => PoolMeterType.weightedSharedCredits,
        'prepaid_currency' => PoolMeterType.prepaidCurrency,
        'media_credits' => PoolMeterType.mediaCredits,
        _ => PoolMeterType.unknown,
      };
}

/// How predictably usage reduces a pool's remaining allowance.
enum ConsumptionPredictability {
  linear('linear'),
  computeWeighted('compute_weighted'),
  variable('variable'),
  unknown('unknown');

  const ConsumptionPredictability(this.wireName);

  final String wireName;

  static const wireValues = [
    'linear',
    'compute_weighted',
    'variable',
    'unknown',
  ];

  static ConsumptionPredictability fromWire(Object? value) => switch (value) {
        'linear' => ConsumptionPredictability.linear,
        'compute_weighted' => ConsumptionPredictability.computeWeighted,
        'variable' => ConsumptionPredictability.variable,
        _ => ConsumptionPredictability.unknown,
      };
}

/// Whether exhaustion permits paid continuation or fail-closes.
enum PaidContinuationMode {
  disabled('disabled'),
  boundedPrepaid('bounded_prepaid'),
  unboundedMetered('unbounded_metered'),
  unknown('unknown');

  const PaidContinuationMode(this.wireName);

  final String wireName;

  static const wireValues = [
    'disabled',
    'bounded_prepaid',
    'unbounded_metered',
    'unknown',
  ];

  static PaidContinuationMode fromWire(Object? value) => switch (value) {
        'disabled' => PaidContinuationMode.disabled,
        'bounded_prepaid' => PaidContinuationMode.boundedPrepaid,
        'unbounded_metered' => PaidContinuationMode.unboundedMetered,
        _ => PaidContinuationMode.unknown,
      };
}

const int kMaxCreditBalanceUnitLength = 32;
const int kMaxCreditBalanceSourceLength = 64;
const int kMaxCreditBalanceSpendClassLength = 32;
final RegExp _creditCurrencyPattern = RegExp(r'^[A-Z]{3}$');

/// Authoritative non-window credit or currency balance reported separately from
/// included subscription [QuotaWindow] rows. Never enters coding headroom,
/// quota stretch, or default included-quota routing.
class CreditBalance {
  final double amount;
  final String unit;
  final String? currency;
  final PoolScope scope;
  final PoolMeterType meterType;
  final PaidContinuationMode paidContinuation;
  final String source;
  final int asOf;
  final int? expiresAt;
  final String spendClass;

  const CreditBalance({
    required this.amount,
    required this.unit,
    this.currency,
    required this.scope,
    required this.meterType,
    required this.paidContinuation,
    required this.source,
    required this.asOf,
    this.expiresAt,
    required this.spendClass,
  });

  static String? _cleanField(Object? raw, int maxLength) {
    if (raw is! String) return null;
    final clean = stripTerminalControl(raw).trim();
    if (clean.isEmpty || clean.length > maxLength) return null;
    return clean;
  }

  /// Fail-closed boundary parser. Returns null when required evidence is
  /// missing, negative, non-finite, or malformed rather than guessing zero.
  static CreditBalance? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final rawAmount = raw['amount'];
    if (rawAmount is! num || !rawAmount.isFinite || rawAmount < 0) return null;
    final unit = _cleanField(raw['unit'], kMaxCreditBalanceUnitLength);
    final source = _cleanField(raw['source'], kMaxCreditBalanceSourceLength);
    final spendClass =
        _cleanField(raw['spend_class'], kMaxCreditBalanceSpendClassLength);
    if (unit == null || source == null || spendClass == null) return null;

    String? currency;
    if (raw.containsKey('currency') && raw['currency'] != null) {
      final rawCurrency = raw['currency'];
      if (rawCurrency is! String) return null;
      final cleanCurrency = stripTerminalControl(rawCurrency).trim();
      if (!_creditCurrencyPattern.hasMatch(cleanCurrency)) return null;
      currency = cleanCurrency;
    }

    final asOf = boundedIntFromWire(raw['as_of'], min: 1);
    if (asOf == null) return null;

    int? expiresAt;
    if (raw.containsKey('expires_at') && raw['expires_at'] != null) {
      expiresAt = boundedIntFromWire(raw['expires_at'], min: 1);
      if (expiresAt == null) return null;
    }

    return CreditBalance(
      amount: rawAmount.toDouble(),
      unit: unit,
      currency: currency,
      scope: PoolScope.fromWire(raw['scope']),
      meterType: PoolMeterType.fromWire(raw['meter_type']),
      paidContinuation: PaidContinuationMode.fromWire(raw['paid_continuation']),
      source: source,
      asOf: asOf,
      expiresAt: expiresAt,
      spendClass: spendClass,
    );
  }

  CreditBalance sanitized() => CreditBalance(
        amount: amount,
        unit: stripTerminalControl(unit),
        currency: currency == null ? null : stripTerminalControl(currency!),
        scope: scope,
        meterType: meterType,
        paidContinuation: paidContinuation,
        source: stripTerminalControl(source),
        asOf: asOf,
        expiresAt: expiresAt,
        spendClass: stripTerminalControl(spendClass),
      );

  Map<String, dynamic> toJson() => {
        'amount': amount,
        'unit': unit,
        if (currency != null) 'currency': currency,
        'scope': scope.wireName,
        'meter_type': meterType.wireName,
        'paid_continuation': paidContinuation.wireName,
        'source': source,
        'as_of': asOf,
        if (expiresAt != null) 'expires_at': expiresAt,
        'spend_class': spendClass,
      };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CreditBalance &&
          amount == other.amount &&
          unit == other.unit &&
          currency == other.currency &&
          scope == other.scope &&
          meterType == other.meterType &&
          paidContinuation == other.paidContinuation &&
          source == other.source &&
          asOf == other.asOf &&
          expiresAt == other.expiresAt &&
          spendClass == other.spendClass;

  @override
  int get hashCode => Object.hash(
        amount,
        unit,
        currency,
        scope,
        meterType,
        paidContinuation,
        source,
        asOf,
        expiresAt,
        spendClass,
      );
}

const supplementalManualQuotaDetail =
    'Self-reported manual quota is also configured for this exact account; '
    'built-in measured or status evidence remains primary.';

class ProviderQuota {
  /// Original capture reused under the credential-scoped successful read gate.
  /// This never advances [asOf] or turns failed-read fallback into fresh quota.
  final int? sharedFromCaptureAt;

  /// Stable provider id: "codex", "claude", "grok", "antigravity".
  final String provider;

  /// Human display name, e.g. "Codex", "Claude".
  final String displayName;

  /// Account identifier (email, plan, or "default").
  final String account;

  /// Plan/tier string when known, e.g. "pro", "max".
  final String? plan;

  /// Provenance for [plan]. A locally stored host-credential label is
  /// deliberately distinct from a current provider-metadata entitlement.
  final ProviderPlanEvidenceSource? planEvidenceSource;

  /// Unix epoch seconds when [plan] was captured from [planEvidenceSource].
  /// This is separate from [asOf], which is the quota observation time.
  final int? planEvidenceAsOf;

  /// Data source hint. Null means a built-in adapter or local runtime produced
  /// the snapshot; [providerQuotaManualSource] means the user entered the quota
  /// themselves.
  final String? source;

  /// Normalized provenance class describing what this observation proves.
  /// Unlike [source], this is present for every current producer and survives
  /// routing, caching, and verification as a machine-readable trust boundary.
  final ProviderSourceClass sourceClass;

  /// A same-identity manual entry retained without creating a duplicate route,
  /// analytics key, or desktop card. It never changes this row's source class,
  /// windows, availability, or spend classification.
  final SupplementalManualQuota? supplementalManualQuota;

  /// Provider class. [ProviderQuotaKind.subscription] is a metered paid/free
  /// account whose headroom governs routing. [ProviderQuotaKind.local] is an
  /// always-available local runtime used as fallback capacity and never counted
  /// as the "most headroom" winner.
  final ProviderQuotaKind kind;

  /// Short status line for providers that have no quota windows, such as a
  /// local runtime ("qwen3-coder loaded" / "ready - no model loaded").
  /// Null otherwise.
  final String? status;

  /// True when a local runtime currently has a model loaded in memory. This is
  /// residency evidence, not proof that the model is busy. Always false for
  /// metered subscriptions.
  final bool active;

  /// Extra human-readable detail lines. Local runtimes use this for loaded
  /// model size, quantization, and disk usage. Subscriptions may add
  /// usage-view extras from the same metadata those tools' `/usage` panels
  /// show (category splits, extra-usage credits) that are not routing windows.
  final List<String> details;

  /// The models this provider exposes, when known. Local runtimes fill this live
  /// from their own model list; cloud providers are populated from the catalog by
  /// the registry. Empty when the model set is unknown.
  final List<ModelInfo> models;

  /// Passive capacity metadata for the machine hosting a local runtime. Null
  /// for subscriptions and when the operating system exposes no usable value.
  final LocalHardwareInfo? localHardware;

  /// Live per-model quota. Antigravity uses an exhaustive set of model-facing
  /// gates that can share a provider pool; Claude may use sparse overlays on
  /// its shared [windows]. Empty when the provider exposes only shared quota.
  final List<ModelQuota> modelQuotas;

  /// True when data was read successfully.
  final bool ok;

  /// Error detail when [ok] is false.
  final String? error;

  /// Rolling windows for this provider.
  final List<QuotaWindow> windows;

  /// Unix epoch seconds when this snapshot was taken/last known good.
  final int asOf;

  /// True when [asOf] is older data served from cache (e.g. logged-out account).
  final bool stale;

  /// A non-fatal plausibility concern raised by the drift canary when this read
  /// is implausible versus the last one (e.g. a window's reset moved earlier, or
  /// usage fell with no reset for a provider that only consumes). Null when the
  /// read looks consistent. The reading is still shown; this only annotates it,
  /// so a silently drifted provider is flagged rather than trusted blindly.
  final String? suspect;

  /// Why a fresh provider observation was rejected by the drift canary. The
  /// quota windows in this object remain the prior trusted snapshot and are
  /// marked [stale]; the rejected values are never stored here.
  final String? driftReason;

  /// Unix epoch seconds when [driftReason] was observed. This is deliberately
  /// separate from [asOf], which remains the capture time of the trusted quota
  /// windows being shown.
  final int? driftObservedAt;

  /// True when this reading reflects only this machine's local usage rather than
  /// the account's usage across every device. Local IDE state (Cursor, Windsurf,
  /// Kiro), Antigravity's local cache, and Claude desktop history can undercount
  /// when the same account is used on another computer. Authoritative
  /// server-side reads (Claude live OAuth, Grok, Antigravity live, Codex live)
  /// leave this false.
  final bool perMachine;

  /// Native adapter pipe-health classification when a metadata read reached the
  /// provider but could not return quota. This distinguishes throttling or
  /// provider-side degradation from generic no-data without exposing response
  /// bodies or secrets.
  final String? pipeHealth;

  /// Sanitized HTTP status from the metadata endpoint, when available.
  final int? httpStatus;

  /// Sanitized Retry-After delay in seconds from the metadata endpoint, when
  /// available and parseable.
  final int? retryAfterSeconds;

  /// Count of redeemable off-cycle resets the provider reports as available now
  /// (for example Codex's banked resets). Zero when none are offered
  /// or the provider does not expose them. This is a live, fresh-read signal, so
  /// it is deliberately not asserted from stale, drifted, or degraded snapshots.
  final int resetCreditsAvailable;

  /// True when the provider response explicitly included reset-credit metadata
  /// (including an explicit zero count). Keeps absent credit metadata distinct
  /// from zero available credits during early-reset admission.
  final bool resetCreditsReported;

  /// Non-fatal diagnostic reason when a fresh early-reset reading is held
  /// pending confirmation instead of replacing the trusted baseline. Unlike
  /// [driftReason], this leaves the trusted baseline live and routable.
  final String? pendingConfirmationReason;

  /// Unix epoch seconds when [pendingConfirmationReason] was first observed.
  final int? pendingConfirmationObservedAt;

  /// Admission for shared provider requests. A veto preserves measured windows
  /// and their trust while independently making this account unavailable.
  final RequestAdmission requestAdmission;

  /// Optional non-window credit or prepaid currency balance reported separately
  /// from included [windows]. Never enters included headroom or coding routes.
  final CreditBalance? creditBalance;

  /// Explicitly reported reset credit count, or null when the provider did not
  /// report credit metadata on this snapshot.
  int? get observedResetCredits =>
      resetCreditsReported ? resetCreditsAvailable : null;

  ProviderQuota({
    this.sharedFromCaptureAt,
    required this.provider,
    required this.displayName,
    required this.account,
    required this.asOf,
    this.plan,
    this.planEvidenceSource,
    this.planEvidenceAsOf,
    this.source,
    this.ok = true,
    this.error,
    this.windows = const [],
    this.stale = false,
    this.kind = ProviderQuotaKind.subscription,
    this.status,
    this.active = false,
    this.details = const [],
    this.models = const [],
    this.localHardware,
    this.modelQuotas = const [],
    this.suspect,
    this.driftReason,
    this.driftObservedAt,
    bool perMachine = false,
    this.pipeHealth,
    this.httpStatus,
    this.retryAfterSeconds,
    this.resetCreditsAvailable = 0,
    bool? resetCreditsReported,
    this.pendingConfirmationReason,
    this.pendingConfirmationObservedAt,
    this.requestAdmission = RequestAdmission.notReported,
    ProviderSourceClass? sourceClass,
    this.supplementalManualQuota,
    this.creditBalance,
  })  : resetCreditsReported =
            resetCreditsReported ?? (resetCreditsAvailable > 0),
        perMachine =
            perMachine || claudeDesktopHistoryIsMachineScoped(provider, source),
        sourceClass = resolveProviderSourceClass(
          provider: provider,
          source: source,
          isLocal: kind.isLocal,
          perMachine: perMachine ||
              claudeDesktopHistoryIsMachineScoped(provider, source),
          explicit: sourceClass,
        );

  /// True when this is a local, always-available runtime rather than a metered
  /// remote subscription.
  bool get isLocal => kind.isLocal;

  Iterable<ModelInfo> get _eligibleLocalGenerationModels => models.where(
        (model) =>
            !model.hasLocalGenerationVeto &&
            !requestAdmissionForModel(model).blocksRequests,
      );

  /// A represented generation candidate after execution and admission vetoes.
  /// Inventory eligibility is independent of whether residency was observed.
  bool get hasEligibleLocalGenerationModel =>
      isLocal && _eligibleLocalGenerationModels.isNotEmpty;

  /// Known runtime generation readiness after execution and capability vetoes.
  /// Missing load observations do not establish cold capacity. A non-null value
  /// is not proof of physical on-device execution.
  String? get localGenerationReadiness {
    if (!isLocal) return null;
    final eligible = _eligibleLocalGenerationModels.toList();
    if (eligible.isEmpty) return null;
    if (eligible.any((model) => model.loaded)) return 'loaded';
    return eligible.every((model) => model.loadedStateKnown) ? 'cold' : null;
  }

  /// Shared matching keeps local availability and model-budget routing on the
  /// same named constraints, including equally specific reported variants.
  List<ModelQuota> matchingModelQuotas(ModelInfo model) =>
      bestModelQuotaMatches(
        modelQuotas,
        provider: provider,
        modelId: model.id,
        displayName: model.displayName,
        modelLabel: (quota) => quota.model,
      );

  /// Negative shared or model-scoped admission vetoes this model only. Positive
  /// and missing declarations cannot override other eligibility constraints.
  RequestAdmission requestAdmissionForModel(ModelInfo model) =>
      matchingModelQuotas(model).fold(
        requestAdmission,
        (admission, quota) => admission.combine(quota.requestAdmission),
      );

  /// True when this is a self-reported manual quota entry, not measured data.
  bool get isManual => source == providerQuotaManualSource;

  /// A plain reason when provenance contradicts the observation shape.
  ///
  /// This check is independent of the provider registry so routing, cache, and
  /// analytics can fail closed even when they do not load adapter code.
  String? get sourceClassViolation {
    if (localHardware != null && !isLocal) {
      return 'local hardware evidence requires kind=local';
    }
    if (creditBalance != null && (isLocal || isManual)) {
      return 'credit balance requires a non-manual provider subscription or status row';
    }
    final classifiedManual = sourceClass == ProviderSourceClass.manual;
    if (supplementalManualQuota != null && (isManual || isLocal)) {
      return 'supplemental manual quota requires a built-in subscription row';
    }
    if (isManual != classifiedManual) {
      return classifiedManual
          ? 'manual source class requires source=manual'
          : 'source=manual requires the manual source class';
    }
    final allowed = builtInProviderSourceClasses(provider);
    if (!classifiedManual &&
        allowed != null &&
        !allowed.contains(sourceClass)) {
      return '${sourceClass.label} is not admitted for $provider';
    }
    switch (sourceClass) {
      case ProviderSourceClass.authoritativeLive:
        if (isLocal) return 'authoritative live evidence cannot be local';
        if (perMachine) {
          return 'authoritative live evidence cannot be machine-scoped';
        }
      case ProviderSourceClass.thisMachineFallback:
        if (isLocal) return 'this-machine fallback cannot be a local runtime';
        if (ok && hasWindows && !perMachine) {
          return 'this-machine fallback quota must be machine-scoped';
        }
      case ProviderSourceClass.passiveLocalEvidence:
        if (isLocal) return 'passive local evidence cannot be a local runtime';
        if (ok && hasWindows && !perMachine) {
          return 'passive local quota must be machine-scoped';
        }
      case ProviderSourceClass.localRuntime:
        if (!isLocal) return 'local runtime evidence requires kind=local';
        if (hasWindows) return 'local runtime evidence cannot carry quota';
        if (driftReason != null) {
          return 'local runtime evidence cannot carry provider drift';
        }
      case ProviderSourceClass.statusOnly:
        if (isLocal) return 'status-only evidence cannot be a local runtime';
        if (hasWindows) return 'status-only evidence cannot carry quota';
        if (driftReason != null) {
          return 'status-only evidence cannot carry provider drift';
        }
      case ProviderSourceClass.manual:
        if (isLocal) return 'manual quota cannot be a local runtime';
        if (perMachine) return 'manual quota cannot claim machine scope';
        if (driftReason != null) {
          return 'manual quota cannot carry provider drift';
        }
    }
    return null;
  }

  factory ProviderQuota.error(
    String provider,
    String displayName,
    String error,
    int asOf, {
    String account = 'unknown',
    String? plan,
    ProviderPlanEvidenceSource? planEvidenceSource,
    int? planEvidenceAsOf,
    String? pipeHealth,
    int? httpStatus,
    int? retryAfterSeconds,
  }) =>
      ProviderQuota(
        provider: provider,
        displayName: displayName,
        account: account,
        plan: plan,
        planEvidenceSource: planEvidenceSource,
        planEvidenceAsOf: planEvidenceAsOf,
        asOf: asOf,
        ok: false,
        error: error,
        pipeHealth: pipeHealth,
        httpStatus: httpStatus,
        retryAfterSeconds: retryAfterSeconds,
      );

  Map<String, dynamic> toJson() => {
        'provider': provider,
        'display_name': displayName,
        'account': account,
        if (sharedFromCaptureAt != null && !stale)
          'shared_from_capture_at': sharedFromCaptureAt,
        if (plan != null) 'plan': plan,
        if (planEvidenceSource != null)
          'plan_evidence_source': planEvidenceSource!.wireName,
        if (planEvidenceAsOf != null) 'plan_evidence_as_of': planEvidenceAsOf,
        if (source != null) 'source': source,
        'source_class': sourceClass.wireName,
        if (supplementalManualQuota != null)
          'supplemental_manual_quota': supplementalManualQuota!.toJson(),
        if (requestAdmission != RequestAdmission.notReported)
          'request_admission': requestAdmission.wireName,
        'kind': kind.wireName,
        if (status != null) 'status': status,
        if (active) 'active': active,
        if (details.isNotEmpty) 'details': details,
        'ok': ok,
        if (error != null) 'error': error,
        'as_of': asOf,
        'stale': stale,
        if (suspect != null) 'suspect': suspect,
        if (driftReason != null) 'drift_reason': driftReason,
        if (driftObservedAt != null) 'drift_observed_at': driftObservedAt,
        if (pendingConfirmationReason != null)
          'pending_confirmation_reason': pendingConfirmationReason,
        if (pendingConfirmationObservedAt != null)
          'pending_confirmation_observed_at': pendingConfirmationObservedAt,
        if (perMachine) 'per_machine': true,
        if (pipeHealth != null) 'pipe_health': pipeHealth,
        if (httpStatus != null) 'http_status': httpStatus,
        if (retryAfterSeconds != null) 'retry_after_seconds': retryAfterSeconds,
        if (resetCreditsAvailable > 0)
          'reset_credits_available': resetCreditsAvailable,
        if (creditBalance != null) 'credit_balance': creditBalance!.toJson(),
        'windows': windows.map((w) => w.toJson()).toList(),
        if (models.isNotEmpty)
          'models': [
            for (final model in models)
              {
                ...model.toJson(),
                if (isLocal) 'loaded_state_known': model.loadedStateKnown,
              },
          ],
        if (localHardware != null) 'local_hardware': localHardware!.toJson(),
        if (modelQuotas.isNotEmpty)
          'model_quotas': modelQuotas.map((m) => m.toJson()).toList(),
      };

  factory ProviderQuota.fromJson(Map<String, dynamic> j) => ProviderQuota(
        sharedFromCaptureAt:
            boundedIntFromWire(j['shared_from_capture_at'], min: 1),
        provider: j['provider'] as String,
        displayName: j['display_name'] as String,
        account: j['account'] as String,
        plan: j['plan'] as String?,
        planEvidenceSource: _providerPlanEvidenceSourceFromJson(j),
        planEvidenceAsOf: _providerPlanEvidenceSourceFromJson(j) == null
            ? null
            : boundedIntFromWire(j['plan_evidence_as_of'], min: 1),
        source: j['source'] as String?,
        sourceClass: _providerSourceClassFromJson(j),
        requestAdmission: _requestAdmissionFromJson(j),
        supplementalManualQuota: j['supplemental_manual_quota'] is Map
            ? SupplementalManualQuota.fromJson(
                (j['supplemental_manual_quota'] as Map).cast<String, dynamic>(),
              )
            : null,
        ok: j['ok'] as bool? ?? true,
        error: j['error'] as String?,
        asOf: j['as_of'] as int? ?? 0,
        stale: j['stale'] as bool? ?? false,
        kind: ProviderQuotaKind.fromWire(j['kind'] as String?),
        status: j['status'] as String?,
        active: j['active'] as bool? ?? false,
        suspect: j['suspect'] as String?,
        driftReason: j['drift_reason'] as String?,
        driftObservedAt: boundedIntFromWire(j['drift_observed_at'], min: 0),
        pendingConfirmationReason:
            _nonBlankStringFromWire(j['pending_confirmation_reason']),
        pendingConfirmationObservedAt:
            boundedIntFromWire(j['pending_confirmation_observed_at'], min: 0),
        perMachine: j['per_machine'] as bool? ?? false,
        pipeHealth: providerPipeHealthFromWire(j['pipe_health']),
        httpStatus: boundedIntFromWire(j['http_status'], min: 100, max: 599),
        retryAfterSeconds: boundedIntFromWire(j['retry_after_seconds'], min: 0),
        resetCreditsAvailable: boundedIntFromWire(j['reset_credits_available'],
                min: 0, max: 1000) ??
            0,
        creditBalance: CreditBalance.tryFromJson(j['credit_balance']),
        details: ((j['details'] as List?) ?? const []).cast<String>(),
        windows: ((j['windows'] as List?) ?? const [])
            .map((w) => QuotaWindow.fromJson(w as Map<String, dynamic>))
            .toList(),
        models: ((j['models'] as List?) ?? const [])
            .map((m) => ModelInfo.fromJson(m as Map<String, dynamic>))
            .toList(),
        localHardware: j['local_hardware'] is Map
            ? LocalHardwareInfo.fromJson(
                (j['local_hardware'] as Map).cast<String, dynamic>(),
              )
            : null,
        modelQuotas: ((j['model_quotas'] as List?) ?? const [])
            .map((m) => ModelQuota.fromJson(m as Map<String, dynamic>))
            .toList(),
      );

  /// Returns a copy marked stale, preserving the original capture time.
  /// If [metadataFrom] is supplied, current identity/status labels are used
  /// while the cached quota windows remain intact.
  ProviderQuota asStale(String note, {ProviderQuota? metadataFrom}) =>
      ProviderQuota(
        provider: provider,
        displayName: displayName,
        account: _staleMetadataAccount(metadataFrom, account),
        plan: metadataFrom?.plan ?? plan,
        planEvidenceSource: metadataFrom?.plan != null
            ? metadataFrom?.planEvidenceSource
            : planEvidenceSource,
        planEvidenceAsOf: metadataFrom?.plan != null
            ? metadataFrom?.planEvidenceAsOf
            : planEvidenceAsOf,
        source: metadataFrom?.source ?? source,
        sourceClass: sourceClass,
        supplementalManualQuota: supplementalManualQuota,
        ok: true,
        error: note,
        asOf: asOf,
        stale: true,
        kind: kind,
        status: metadataFrom?.status ?? status,
        active: metadataFrom?.active ?? active,
        details: metadataFrom != null && metadataFrom.details.isNotEmpty
            ? metadataFrom.details
            : details,
        windows: windows,
        models: metadataFrom != null && metadataFrom.models.isNotEmpty
            ? metadataFrom.models
            : models,
        localHardware: metadataFrom?.localHardware ?? localHardware,
        // Per-model budget is quota evidence, not presentation metadata. A
        // failed or windowless fresh read must never graft untrusted pools onto
        // otherwise trusted cached windows.
        modelQuotas: modelQuotas,
        requestAdmission: requestAdmission,
        creditBalance: creditBalance,
        // The concern belongs to these cached windows, so it rides along when
        // they are served stale, regardless of fresh metadata.
        suspect: suspect,
        driftReason: driftReason,
        driftObservedAt: driftObservedAt,
        pendingConfirmationReason: pendingConfirmationReason,
        pendingConfirmationObservedAt: pendingConfirmationObservedAt,
        perMachine: perMachine,
        pipeHealth: metadataFrom?.pipeHealth ?? pipeHealth,
        httpStatus: metadataFrom?.httpStatus ?? httpStatus,
        retryAfterSeconds: metadataFrom?.retryAfterSeconds ?? retryAfterSeconds,
      );

  /// Drops account windows whose labels are in [labels]. Model rows stay.
  /// Used when an idle window's reset tracks the clock and must not remain the
  /// account card beside pools that recorded real usage.
  ProviderQuota withoutWindowLabels(Set<String> labels) {
    if (labels.isEmpty ||
        windows.every((window) => !labels.contains(window.label))) {
      return this;
    }
    return ProviderQuota(
      sharedFromCaptureAt: sharedFromCaptureAt,
      provider: provider,
      displayName: displayName,
      account: account,
      asOf: asOf,
      plan: plan,
      planEvidenceSource: planEvidenceSource,
      planEvidenceAsOf: planEvidenceAsOf,
      source: source,
      sourceClass: sourceClass,
      supplementalManualQuota: supplementalManualQuota,
      ok: ok,
      error: error,
      windows: [
        for (final window in windows)
          if (!labels.contains(window.label)) window,
      ],
      stale: stale,
      kind: kind,
      status: status,
      active: active,
      details: details,
      models: models,
      localHardware: localHardware,
      modelQuotas: modelQuotas,
      requestAdmission: requestAdmission,
      creditBalance: creditBalance,
      suspect: suspect,
      driftReason: driftReason,
      driftObservedAt: driftObservedAt,
      pendingConfirmationReason: pendingConfirmationReason,
      pendingConfirmationObservedAt: pendingConfirmationObservedAt,
      perMachine: perMachine,
      pipeHealth: pipeHealth,
      httpStatus: httpStatus,
      retryAfterSeconds: retryAfterSeconds,
      resetCreditsAvailable: resetCreditsAvailable,
      resetCreditsReported: resetCreditsReported,
    );
  }

  /// Returns a copy carrying a non-fatal pending-confirmation notice while
  /// keeping the trusted baseline live and routable.
  ProviderQuota withPendingConfirmation(String reason, int observedAt) =>
      ProviderQuota(
        sharedFromCaptureAt: sharedFromCaptureAt,
        provider: provider,
        displayName: displayName,
        account: account,
        asOf: asOf,
        plan: plan,
        planEvidenceSource: planEvidenceSource,
        planEvidenceAsOf: planEvidenceAsOf,
        source: source,
        sourceClass: sourceClass,
        supplementalManualQuota: supplementalManualQuota,
        ok: ok,
        error: error,
        windows: windows,
        stale: stale,
        kind: kind,
        status: status,
        active: active,
        details: details,
        models: models,
        localHardware: localHardware,
        modelQuotas: modelQuotas,
        requestAdmission: requestAdmission,
        creditBalance: creditBalance,
        suspect: suspect,
        pendingConfirmationReason: reason,
        pendingConfirmationObservedAt: observedAt,
        perMachine: perMachine,
        pipeHealth: pipeHealth,
        httpStatus: httpStatus,
        retryAfterSeconds: retryAfterSeconds,
        resetCreditsAvailable: resetCreditsAvailable,
        resetCreditsReported: resetCreditsReported,
      );

  /// Returns a copy annotated with a drift/plausibility [reason], leaving the
  /// reading itself intact so it is shown, not hidden.
  ProviderQuota withSuspect(String reason) => ProviderQuota(
        provider: provider,
        displayName: displayName,
        account: account,
        asOf: asOf,
        plan: plan,
        planEvidenceSource: planEvidenceSource,
        planEvidenceAsOf: planEvidenceAsOf,
        source: source,
        sourceClass: sourceClass,
        supplementalManualQuota: supplementalManualQuota,
        ok: ok,
        error: error,
        windows: windows,
        stale: stale,
        kind: kind,
        status: status,
        active: active,
        details: details,
        models: models,
        localHardware: localHardware,
        modelQuotas: modelQuotas,
        requestAdmission: requestAdmission,
        creditBalance: creditBalance,
        suspect: reason,
        driftReason: driftReason,
        driftObservedAt: driftObservedAt,
        pendingConfirmationReason: pendingConfirmationReason,
        pendingConfirmationObservedAt: pendingConfirmationObservedAt,
        perMachine: perMachine,
        pipeHealth: pipeHealth,
        httpStatus: httpStatus,
        retryAfterSeconds: retryAfterSeconds,
      );

  /// Returns the trusted quota evidence marked stale after a rejected fresh
  /// observation. [asOf] and all quota windows stay unchanged; only the
  /// additive drift diagnostic and stale explanation are attached.
  ProviderQuota withProviderDrift(String reason, int observedAt) =>
      ProviderQuota(
        provider: provider,
        displayName: displayName,
        account: account,
        asOf: asOf,
        plan: plan,
        planEvidenceSource: planEvidenceSource,
        planEvidenceAsOf: planEvidenceAsOf,
        source: source,
        sourceClass: sourceClass,
        supplementalManualQuota: supplementalManualQuota,
        ok: true,
        error: 'provider drift detected; showing last trusted snapshot',
        windows: windows,
        stale: true,
        kind: kind,
        status: status,
        active: active,
        details: details,
        models: models,
        localHardware: localHardware,
        modelQuotas: modelQuotas,
        requestAdmission: requestAdmission,
        creditBalance: creditBalance,
        driftReason: reason,
        driftObservedAt: observedAt,
        perMachine: perMachine,
        pipeHealth: pipeHealth,
        httpStatus: httpStatus,
        retryAfterSeconds: retryAfterSeconds,
      );

  /// Returns a fail-closed provider-drift result when an upgraded cache contains
  /// only legacy suspect evidence and therefore has no last-known-good windows
  /// that can be shown safely. Identity and current adapter diagnostics remain
  /// visible, but quota/model data is deliberately removed until every retained
  /// reset advances or an evidence-class transition establishes a trustworthy
  /// baseline.
  ProviderQuota asProviderDriftQuarantine(
    String reason,
    int observedAt, {
    ProviderQuota? metadataFrom,
  }) =>
      ProviderQuota(
        provider: provider,
        displayName: metadataFrom?.displayName ?? displayName,
        account: _staleMetadataAccount(metadataFrom, account),
        asOf: metadataFrom != null && metadataFrom.asOf > 0
            ? metadataFrom.asOf
            : asOf,
        plan: metadataFrom?.plan ?? plan,
        planEvidenceSource: metadataFrom?.plan != null
            ? metadataFrom?.planEvidenceSource
            : planEvidenceSource,
        planEvidenceAsOf: metadataFrom?.plan != null
            ? metadataFrom?.planEvidenceAsOf
            : planEvidenceAsOf,
        source: metadataFrom?.source ?? source,
        sourceClass: sourceClass,
        supplementalManualQuota: supplementalManualQuota,
        ok: false,
        error: 'provider drift detected; legacy quota evidence is quarantined '
            'because no trusted snapshot is available',
        requestAdmission: requestAdmission,
        stale: true,
        kind: kind,
        status: metadataFrom?.status ?? status,
        localHardware: metadataFrom?.localHardware ?? localHardware,
        driftReason: reason,
        driftObservedAt: observedAt,
        perMachine: perMachine,
        pipeHealth: metadataFrom?.pipeHealth ?? pipeHealth,
        httpStatus: metadataFrom?.httpStatus ?? httpStatus,
        retryAfterSeconds: metadataFrom?.retryAfterSeconds ?? retryAfterSeconds,
      );

  /// Returns a local-runtime copy carrying a fresh passive hardware snapshot.
  /// [detail] is an optional already-formatted display line for human surfaces.
  /// Attaches host hardware evidence plus its rendered lines.
  ///
  /// [detailLines] is a list rather than one joined string: the host memory,
  /// adapter, and utilization facts are separate observations, and joining them
  /// produced the longest string in the product, which no card or terminal row
  /// could render whole.
  ProviderQuota withLocalHardware(
    LocalHardwareInfo hardware, {
    List<String> detailLines = const [],
  }) =>
      ProviderQuota(
        provider: provider,
        displayName: displayName,
        account: account,
        asOf: asOf,
        plan: plan,
        planEvidenceSource: planEvidenceSource,
        planEvidenceAsOf: planEvidenceAsOf,
        source: source,
        sourceClass: sourceClass,
        supplementalManualQuota: supplementalManualQuota,
        ok: ok,
        error: error,
        windows: windows,
        stale: stale,
        kind: kind,
        status: status,
        active: active,
        details: detailLines.isEmpty ? details : [...details, ...detailLines],
        models: models,
        localHardware: hardware,
        modelQuotas: modelQuotas,
        requestAdmission: requestAdmission,
        creditBalance: creditBalance,
        suspect: suspect,
        driftReason: driftReason,
        driftObservedAt: driftObservedAt,
        pendingConfirmationReason: pendingConfirmationReason,
        pendingConfirmationObservedAt: pendingConfirmationObservedAt,
        perMachine: perMachine,
        pipeHealth: pipeHealth,
        httpStatus: httpStatus,
        retryAfterSeconds: retryAfterSeconds,
        resetCreditsAvailable: resetCreditsAvailable,
        resetCreditsReported: resetCreditsReported,
      );

  /// Retains one exact same-identity manual entry as non-routing provenance.
  /// Every primary evidence field is preserved and one disclosure detail is
  /// added for human CLI surfaces.
  ProviderQuota withSupplementalManualQuota(
    SupplementalManualQuota supplement,
  ) =>
      ProviderQuota(
        sharedFromCaptureAt: sharedFromCaptureAt,
        provider: provider,
        displayName: displayName,
        account: account,
        asOf: asOf,
        plan: plan,
        planEvidenceSource: planEvidenceSource,
        planEvidenceAsOf: planEvidenceAsOf,
        source: source,
        sourceClass: sourceClass,
        supplementalManualQuota: supplement,
        ok: ok,
        error: error,
        windows: windows,
        stale: stale,
        kind: kind,
        status: status,
        active: active,
        details: details.contains(supplementalManualQuotaDetail)
            ? details
            : [...details, supplementalManualQuotaDetail],
        models: models,
        localHardware: localHardware,
        modelQuotas: modelQuotas,
        requestAdmission: requestAdmission,
        creditBalance: creditBalance,
        suspect: suspect,
        driftReason: driftReason,
        driftObservedAt: driftObservedAt,
        pendingConfirmationReason: pendingConfirmationReason,
        pendingConfirmationObservedAt: pendingConfirmationObservedAt,
        perMachine: perMachine,
        pipeHealth: pipeHealth,
        httpStatus: httpStatus,
        retryAfterSeconds: retryAfterSeconds,
        resetCreditsAvailable: resetCreditsAvailable,
        resetCreditsReported: resetCreditsReported,
      );

  /// True when this snapshot carries usable quota windows.
  bool get hasWindows => windows.isNotEmpty;
}

ProviderSourceClass _providerSourceClassFromJson(Map<String, dynamic> json) {
  if (json.containsKey('source_class')) {
    return ProviderSourceClass.fromWire(json['source_class'] as String?);
  }
  final provider = json['provider'] as String;
  final source = json['source'] as String?;
  if (source != providerQuotaManualSource &&
      builtInProviderSourceClasses(provider) == null) {
    throw FormatException(
      'legacy provider source class is required for unregistered provider: '
      '$provider',
    );
  }
  final kind = ProviderQuotaKind.fromWire(json['kind'] as String?);
  return inferProviderSourceClass(
    provider: provider,
    source: source,
    isLocal: kind.isLocal,
    perMachine: json['per_machine'] as bool? ?? false,
  );
}

ProviderPlanEvidenceSource? _providerPlanEvidenceSourceFromJson(
  Map<String, dynamic> json,
) {
  if (json['plan'] is! String ||
      boundedIntFromWire(json['plan_evidence_as_of'], min: 1) == null) {
    return null;
  }
  return ProviderPlanEvidenceSource.fromWire(json['plan_evidence_source']);
}

String _staleMetadataAccount(
    ProviderQuota? metadataFrom, String cachedAccount) {
  final fresh = metadataFrom?.account;
  if (fresh == null || fresh == 'unknown') return cachedAccount;
  return fresh;
}

String? _nonBlankStringFromWire(Object? value) {
  if (value is! String) return null;
  final trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}

/// Strips terminal control bytes (C0 controls, DEL, and C1 controls) from
/// provider-sourced text, so a malicious provider response or rogue local
/// runtime can never inject escape sequences into an interactive terminal
/// (screen rewrites, hidden text, OSC 52 clipboard writes). Printable text
/// and non-control Unicode pass through unchanged.
String stripTerminalControl(String s) {
  bool isControl(int c) => c <= 0x1F || (c >= 0x7F && c <= 0x9F);
  if (!s.codeUnits.any(isControl)) return s;
  final b = StringBuffer();
  for (final c in s.runes) {
    if (!isControl(c)) b.writeCharCode(c);
  }
  return b.toString();
}

/// Returns a copy of [q] with every provider-sourced text field cleared of
/// terminal control bytes. Applied once where snapshots are collected, so no
/// adapter, cache, or runtime string can smuggle escape sequences to any
/// display surface.
ProviderQuota sanitizeProviderQuota(ProviderQuota q) {
  final t = stripTerminalControl;
  return ProviderQuota(
    sharedFromCaptureAt: q.sharedFromCaptureAt,
    provider: t(q.provider),
    displayName: t(q.displayName),
    account: t(q.account),
    plan: q.plan == null ? null : t(q.plan!),
    planEvidenceSource: q.planEvidenceSource,
    planEvidenceAsOf: q.planEvidenceAsOf,
    source: q.source == null ? null : t(q.source!),
    sourceClass: q.sourceClass,
    requestAdmission: q.requestAdmission,
    creditBalance: q.creditBalance?.sanitized(),
    supplementalManualQuota: q.supplementalManualQuota == null
        ? null
        : SupplementalManualQuota(
            displayName: t(q.supplementalManualQuota!.displayName),
            plan: q.supplementalManualQuota!.plan == null
                ? null
                : t(q.supplementalManualQuota!.plan!),
            asOf: q.supplementalManualQuota!.asOf,
            windows: [
              for (final window in q.supplementalManualQuota!.windows)
                QuotaWindow(
                  label: t(window.label),
                  usedPercent: window.usedPercent,
                  used: window.used,
                  limit: window.limit,
                  resetsAt: window.resetsAt,
                ),
            ],
          ),
    ok: q.ok,
    error: q.error == null ? null : t(q.error!),
    asOf: q.asOf,
    stale: q.stale,
    kind: q.kind,
    status: q.status == null ? null : t(q.status!),
    active: q.active,
    details: [for (final d in q.details) t(d)],
    windows: [
      for (final w in q.windows)
        QuotaWindow(
          label: t(w.label),
          usedPercent: w.usedPercent,
          used: w.used,
          limit: w.limit,
          resetsAt: w.resetsAt,
        ),
    ],
    models: [
      for (final m in q.models)
        ModelInfo(
          id: t(m.id),
          artifactDigest: m.artifactDigest,
          displayName: m.displayName == null ? null : t(m.displayName!),
          contextTokens: m.contextTokens,
          maxOutputTokens: m.maxOutputTokens,
          tools: m.tools,
          vision: m.vision,
          embedding: m.embedding,
          textGeneration: m.textGeneration,
          reasoning: m.reasoning == null ? null : t(m.reasoning!),
          tier: m.tier == null ? null : t(m.tier!),
          quotaIncludedUntil: m.quotaIncludedUntil,
          local: m.local,
          loaded: m.loaded,
          loadedStateKnown: m.loadedStateKnown,
          sizeBytes: m.sizeBytes,
          vramBytes: m.vramBytes,
          quant: m.quant == null ? null : t(m.quant!),
          // Must be carried: sanitize runs on every collected snapshot, and
          // dropping this would reset a cloud-offloaded model to on-device,
          // letting a remotely executed daemon route satisfy local/free budgets.
          cloudOffloaded: m.cloudOffloaded,
          upstreamRouting: m.upstreamRouting,
          kvBytesPerToken: m.kvBytesPerToken,
        ),
    ],
    localHardware: q.localHardware == null
        ? null
        : LocalHardwareInfo(
            asOf: q.localHardware!.asOf,
            systemMemoryTotalBytes: q.localHardware!.systemMemoryTotalBytes,
            systemMemoryAvailableBytes:
                q.localHardware!.systemMemoryAvailableBytes,
            gpuMemoryTotalBytes: q.localHardware!.gpuMemoryTotalBytes,
            gpuMemoryAvailableBytes: q.localHardware!.gpuMemoryAvailableBytes,
            gpuUtilizationPercent: q.localHardware!.gpuUtilizationPercent,
            gpuCount: q.localHardware!.gpuCount,
            gpuName: q.localHardware!.gpuName == null
                ? null
                : t(q.localHardware!.gpuName!),
          ),
    modelQuotas: [
      for (final m in q.modelQuotas)
        ModelQuota(
          model: t(m.model),
          usedPercent: m.usedPercent,
          resetsAt: m.resetsAt,
          windowLabel: m.windowLabel == null ? null : t(m.windowLabel!),
          category: m.category == null ? null : t(m.category!),
          note: m.note == null ? null : t(m.note!),
          requestAdmission: m.requestAdmission,
        ),
    ],
    suspect: q.suspect == null ? null : t(q.suspect!),
    driftReason: q.driftReason == null ? null : t(q.driftReason!),
    driftObservedAt: q.driftObservedAt,
    pendingConfirmationReason: q.pendingConfirmationReason == null
        ? null
        : t(q.pendingConfirmationReason!),
    pendingConfirmationObservedAt: q.pendingConfirmationObservedAt,
    perMachine: q.perMachine,
    pipeHealth: q.pipeHealth == null ? null : t(q.pipeHealth!),
    httpStatus: q.httpStatus,
    retryAfterSeconds: q.retryAfterSeconds,
    resetCreditsAvailable: q.resetCreditsAvailable,
    resetCreditsReported: q.resetCreditsReported,
  );
}

/// A short escape-hatch message when [q] reports redeemable off-cycle resets, or
/// null when none are. Shared by every surface for consistent wording. Never
/// asserted from stale or drifted evidence, since [resetCreditsAvailable] is a
/// fresh-read signal.
String? resetAvailableMessage(ProviderQuota q) {
  final n = q.resetCreditsAvailable;
  // Never assert a redeemable reset from any degraded snapshot: stale, drifted,
  // or plausibility-flagged (suspect). This does not rely on the reconstruction
  // paths happening to zero the field.
  if (n <= 0 || q.stale || q.driftReason != null || q.suspect != null) {
    return null;
  }
  final unit = n == 1 ? 'banked reset' : 'banked resets';
  return '$n $unit available in ${q.displayName} - redeem now';
}

/// True when an account string names a specific identity rather than a generic
/// placeholder used by providers that do not expose account metadata.
bool hasSpecificQuotaAccount(String account) {
  final normalized = account.trim().toLowerCase();
  return normalized.isNotEmpty &&
      !const {'unknown', 'default', 'installed', 'cli'}.contains(normalized);
}

final _localInventoryAccountPattern =
    RegExp(r'^\d+\s+models?$', caseSensitive: false);

/// True when [account] is a local runtime inventory summary such as `14 models`,
/// not a login identity.
bool isLocalInventoryAccount(String account) =>
    _localInventoryAccountPattern.hasMatch(account.trim());

/// True when a compact glance row can show this account. Irreversible
/// credential digests and local inventory counts belong in JSON, verify, and
/// opened card detail, not in doctor, top, suggest, collapsed card titles, or
/// group headers.
bool quotaAccountBelongsOnGlance(String account) =>
    hasSpecificQuotaAccount(account) &&
    !isOpaqueCredentialIdentity(account) &&
    !isLocalInventoryAccount(account);

/// Internal key used when local analytics need account-specific history. Public
/// JSON keeps provider and account as separate fields; this is only for maps.
String quotaIdentityKey(String provider, String account) =>
    hasSpecificQuotaAccount(account) ? '$provider\u0000$account' : provider;

String quotaIdentityKeyFor(ProviderQuota quota) =>
    quotaIdentityKey(quota.provider, quota.account);

BurnStat? burnStatForQuota(Map<String, BurnStat> stats, ProviderQuota quota) =>
    stats[quotaIdentityKeyFor(quota)] ?? stats[quota.provider];

/// Returns the clamped active routing penalty percentage `[0, 100]` for
/// [quota] from [penalties], checking the account-scoped identity key first
/// and falling back to the provider key.
double pipePenaltyForQuota(
  ProviderQuota quota,
  Map<String, double> penalties,
) {
  double normalize(double? value) {
    if (value == null || !value.isFinite) return 0;
    return value.clamp(0.0, 100.0).toDouble();
  }

  final accountScoped = normalize(penalties[quotaIdentityKeyFor(quota)]);
  if (accountScoped > 0) return accountScoped;
  return normalize(penalties[quota.provider]);
}

/// A recent burn-rate estimate with its uncertainty, the input routing uses to
/// forecast headroom. [perHour] is percent of quota consumed per hour (negative
/// when headroom is easing), [sePerHour] the standard error of that estimate
/// (null when too few points to estimate it), [processSdPerHour] the optional
/// estimated standard deviation of hourly depletion increments (process noise
/// `s_d` over the current draw-down run), and [samples] the number of points it
/// was fit from. Produced by `burnRateWithError`; consumed by `suggestRoute`.
class BurnStat {
  final double? perHour;
  final double? sePerHour;
  final double? processSdPerHour;
  final int samples;
  const BurnStat({
    this.perHour,
    this.sePerHour,
    this.processSdPerHour,
    this.samples = 0,
  });
}

/// Upstream configuration evidence, never an inference observation or a claim
/// about physical execution location, public cloud, or price. Missing evidence
/// preserves legacy behavior; it does not establish on-device execution.
enum UpstreamRouting {
  notReported('not_reported'),
  declared('declared'),
  unresolved('unresolved');

  const UpstreamRouting(this.wireName);

  final String wireName;

  static const wireValues = ['not_reported', 'declared', 'unresolved'];

  /// Present but unrecognized cache evidence cannot remove an execution veto.
  static UpstreamRouting fromWire(Object? value) => switch (value) {
        'not_reported' => notReported,
        'declared' => declared,
        _ => unresolved,
      };

  UpstreamRouting combine(UpstreamRouting other) {
    if (this == unresolved || other == unresolved) return unresolved;
    if (this == declared || other == declared) return declared;
    return notReported;
  }
}

/// Where current metadata can place execution of a local-runtime model.
///
/// `remote` repeats a cloud-offloaded route or an upstream configuration veto.
/// `unknown` keeps the existing loopback safety net. It is not an on-device
/// claim. Localhost, a loaded instance, KV-cache GPU offload, residency bytes,
/// and a host GPU counter are not a producer-device field, so no `on_device`
/// value is emitted or accepted from cache.
enum ExecutionLocation {
  unknown('unknown'),
  remote('remote');

  const ExecutionLocation(this.wireName);

  final String wireName;

  static const wireValues = ['unknown', 'remote'];
}

/// A negative local-execution check shared by raw and normalized model records.
/// Its absence is not positive evidence that execution stays on this device.
bool localExecutionVeto({
  required bool cloudOffloaded,
  required UpstreamRouting upstreamRouting,
}) =>
    cloudOffloaded || upstreamRouting != UpstreamRouting.notReported;

/// One normalized model candidate represented by the current provider snapshot
/// and catalog. Capability fields are hints, null when unknown; local-only fields
/// ([loaded], [sizeBytes], [vramBytes], [quant]) are null/false for cloud models.
class ModelInfo {
  /// Provider-native model id, e.g. "claude-opus-5" or "llama3.1:8b".
  final String id;

  /// Live artifact identity for matching optional local measurements.
  /// Deliberately absent from snapshot JSON and never restored from cache.
  final String? artifactDigest;

  /// Human display name when it differs usefully from [id].
  final String? displayName;

  /// Context window in tokens, when known.
  final int? contextTokens;

  /// Maximum output tokens, when known.
  final int? maxOutputTokens;

  /// Whether the model supports tool/function calling, when known.
  final bool? tools;

  /// Whether the model accepts image input, when known.
  final bool? vision;

  /// True when the source declares this an embedding model rather than a text
  /// generator. Such a model stays listed for inspection but is never
  /// recommended as a route, because quotabot routes generation requests and an
  /// embedding model cannot serve one. Null means undeclared, which is never
  /// treated as non-generative.
  final bool? embedding;

  /// Whether the runtime declares a text-generation deployment. Explicit false
  /// keeps non-chat models inspectable without admitting a generation route.
  /// Missing evidence preserves older inventory compatibility.
  final bool? textGeneration;

  /// Reasoning-tier hint (e.g. "reasoning"), when known.
  final String? reasoning;

  /// Curated tier for capability-profile ordering: light, standard, or flagship.
  /// This is a catalog heuristic, not account entitlement or measured model
  /// quality. Null when no tier has been curated.
  final String? tier;

  /// Last epoch second when this model is known to be included in the
  /// provider's subscription quota. Null means it follows the provider's normal
  /// quota semantics.
  final int? quotaIncludedUntil;

  /// True for a local-runtime model (Ollama/LM Studio/Lemonade).
  final bool local;

  /// True when a model reached through a local runtime actually executes in the
  /// provider's cloud rather than on this machine, such as an Ollama `-cloud`
  /// model or Lemonade cloud-provider route. It is still [local] in the sense of
  /// being reached via the local daemon. It cannot establish on-device or free
  /// capacity, so local and quota budget policies exclude it.
  final bool cloudOffloaded;

  /// Bounded upstream configuration evidence. Neither target URLs nor upstream
  /// model identifiers are retained. Private upstreams are not labelled paid or
  /// public cloud. Unresolved declarations exclude local/free capacity too.
  final UpstreamRouting upstreamRouting;

  bool get hasLocalExecutionVeto => localExecutionVeto(
        cloudOffloaded: cloudOffloaded,
        upstreamRouting: upstreamRouting,
      );

  /// Published execution claim. [ExecutionLocation.remote] repeats
  /// [hasLocalExecutionVeto]. [ExecutionLocation.unknown] preserves legacy
  /// loopback eligibility and is not on-device proof.
  ExecutionLocation get executionLocation => hasLocalExecutionVeto
      ? ExecutionLocation.remote
      : ExecutionLocation.unknown;

  /// Generation routing excludes explicitly declared non-text deployments.
  bool get hasLocalGenerationVeto =>
      hasLocalExecutionVeto || embedding == true || textGeneration == false;

  /// Local only: currently loaded into memory.
  final bool loaded;

  /// Whether residency was established by a usable runtime observation. False
  /// distinguishes an unknown load state from a confirmed cold model.
  /// Trusted constructor callers must pass false for unobserved residency;
  /// wire decoding never treats an omitted legacy flag as cold evidence.
  final bool loadedStateKnown;

  /// Local only: on-disk size in bytes.
  final int? sizeBytes;

  /// Local only: bytes resident on a GPU when loaded. This does not measure
  /// compute utilization.
  final int? vramBytes;

  /// Local only: quantization label, e.g. "Q4_K_M".
  final String? quant;

  /// Local only: estimated F16 KV-cache bytes per context token derived from
  /// runtime architecture metadata (e.g. Ollama `/api/show` `model_info`).
  /// Null when architecture keys are absent or invalid.
  final int? kvBytesPerToken;

  const ModelInfo({
    required this.id,
    this.artifactDigest,
    this.displayName,
    this.contextTokens,
    this.maxOutputTokens,
    this.tools,
    this.vision,
    this.embedding,
    this.textGeneration,
    this.reasoning,
    this.tier,
    this.quotaIncludedUntil,
    this.local = false,
    this.cloudOffloaded = false,
    this.upstreamRouting = UpstreamRouting.notReported,
    bool loaded = false,
    this.loadedStateKnown = true,
    this.sizeBytes,
    this.vramBytes,
    this.quant,
    this.kvBytesPerToken,
  }) : loaded = loaded && loadedStateKnown;

  Map<String, dynamic> toJson() => {
        'id': id,
        if (displayName != null) 'display_name': displayName,
        if (contextTokens != null) 'context_tokens': contextTokens,
        if (maxOutputTokens != null) 'max_output_tokens': maxOutputTokens,
        if (tools != null) 'tools': tools,
        if (vision != null) 'vision': vision,
        if (embedding != null) 'embedding': embedding,
        if (textGeneration != null) 'text_generation': textGeneration,
        if (reasoning != null) 'reasoning': reasoning,
        if (tier != null) 'tier': tier,
        if (quotaIncludedUntil != null)
          'quota_included_until': quotaIncludedUntil,
        if (local) 'local': local,
        if (local) 'loaded_state_known': loadedStateKnown,
        if (cloudOffloaded) 'cloud_offloaded': cloudOffloaded,
        if (upstreamRouting != UpstreamRouting.notReported)
          'upstream_routing': upstreamRouting.wireName,
        if (local) 'execution_location': executionLocation.wireName,
        if (loaded) 'loaded': loaded,
        if (sizeBytes != null) 'size_bytes': sizeBytes,
        if (vramBytes != null) 'vram_bytes': vramBytes,
        if (quant != null) 'quant': quant,
        if (kvBytesPerToken != null) 'kv_bytes_per_token': kvBytesPerToken,
      };

  factory ModelInfo.fromJson(Map<String, dynamic> j) {
    final local = j['local'] as bool? ?? false;
    final rawLoaded = j['loaded'];
    final validLoaded = !j.containsKey('loaded') || rawLoaded is bool;
    // Older snapshots omit false loaded values. Only a positive observation
    // survives without an explicit certainty flag; absence cannot prove cold.
    final loadedStateKnown = validLoaded &&
        (j.containsKey('loaded_state_known')
            ? j['loaded_state_known'] == true
            : rawLoaded == true);
    return ModelInfo(
      id: j['id'] as String,
      displayName: j['display_name'] as String?,
      contextTokens: (j['context_tokens'] as num?)?.toInt(),
      maxOutputTokens: (j['max_output_tokens'] as num?)?.toInt(),
      tools: j['tools'] as bool?,
      vision: j['vision'] as bool?,
      embedding: j['embedding'] as bool?,
      textGeneration: j['text_generation'] as bool?,
      reasoning: j['reasoning'] as String?,
      tier: j['tier'] as String?,
      quotaIncludedUntil: (j['quota_included_until'] as num?)?.toInt(),
      local: local,
      cloudOffloaded: j['cloud_offloaded'] as bool? ?? false,
      upstreamRouting: j.containsKey('upstream_routing')
          ? UpstreamRouting.fromWire(j['upstream_routing'])
          : UpstreamRouting.notReported,
      // execution_location is not an input. A cached on_device value, or a
      // remote value without a veto flag, cannot become stored proof.
      loaded: rawLoaded == true,
      loadedStateKnown: loadedStateKnown,
      sizeBytes: (j['size_bytes'] as num?)?.toInt(),
      vramBytes: (j['vram_bytes'] as num?)?.toInt(),
      quant: j['quant'] as String?,
      kvBytesPerToken: boundedIntFromWire(
        j['kv_bytes_per_token'],
        min: 1,
        max: 1000000000,
      ),
    );
  }
}
