/// The silent-drift admission boundary: compares a fresh provider reading
/// against the last trusted one and rejects implausible evidence.
///
/// 1.0 acceptance criterion 1 is that every provider either reads correctly or
/// fails with a plain message. Static bounds and staleness cover the "fails"
/// half, but a read that is *wrong yet does not fail* - a repurposed field, an
/// inverted value, a fuzzy-key match that grabs an unrelated number - slips
/// through. Rejected values never replace trusted cache or analytics evidence.
/// Callers instead receive the prior trusted snapshot marked stale with an
/// explicit additive drift diagnostic.
library;

import 'models.dart';
import 'provider_ids.dart';

/// Maximum tolerated provider snapshot clock lead. Cache validation and live
/// admission share this bound so neither path can bless evidence the other
/// rejects.
const int kQuotaEvidenceClockSkewSeconds = 60;

/// A reset may jitter by this many seconds before a backwards move counts as a
/// regression, absorbing minor clock and reporting noise.
const int _resetRegressToleranceSeconds = 300;

/// Generous upper bound for a provider-reported quota reset. Quota windows in
/// this project reset within hours, weeks, or occasionally months; a timestamp
/// more than 400 days from the observation is malformed evidence, not durable
/// account capacity.
const int _maxQuotaResetHorizonSeconds = 400 * 86400;

/// Used-percent must fall by more than this many points, within an unreset
/// window, before it counts as an implausible headroom gain (absorbs rounding).
const double _headroomGainTolerancePoints = 2.0;

/// Maximum public diagnostic length. Provider window/model labels are
/// untrusted metadata and must not be able to inflate CLI, MCP, desktop, or
/// persisted diagnostic output without bound.
const int kMaxQuotaDriftReasonCharacters = 512;
const int _maxQuotaDriftDimensionCharacters = 96;

/// Providers whose model-quota response can legitimately add or remove rows.
/// Claude and Codex expose optional scoped overlays, while Antigravity's live
/// model catalog varies with provider rollout and account availability. A
/// surviving row still receives the normal monotonicity checks. An empty or
/// malformed Antigravity response is rejected by the adapter before admission,
/// so allowing a removed row does not turn missing quota into trusted evidence.
const _optionalModelQuotaProviders = {
  antigravityProviderId,
  claudeProviderId,
  codexProviderId,
};

/// Claude Code briefly exposed scoped family caps in response shapes that older
/// quotabot builds normalized as provider-wide windows. Those labels are not
/// shared provider constraints. Let them leave the window set during migration
/// even when the current account no longer reports the optional scoped cap.
/// The shared `5h` and `weekly` windows keep the normal disappearance checks.
const _legacyClaudeScopedWindowLabels = {
  'fable',
  'opus',
  'sonnet',
  'haiku',
};

bool _isLegacyClaudeScopedWindow(ProviderQuota quota, QuotaWindow window) =>
    quota.provider == claudeProviderId &&
    _legacyClaudeScopedWindowLabels.contains(
      window.label.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), ''),
    );

/// Providers whose every window can be re-rated downward mid-window, so a
/// used-percent drop is expected rather than drift and the fresh (lower) number
/// is the latest truth to show. xAI does this to the whole Grok credit pool
/// (observed 100 -> 73 under an unchanged reset).
const _reRatingProviders = {grokProviderId};

/// Specific windows that can legitimately fall without a reset even though the
/// provider's other windows are normal consume-then-reset pools. Codex's weekly
/// window is non-monotonic (its used-percent is observed to fall without a hard
/// reset, consistent with a rolling window or a re-rated allowance), so holding a
/// stale higher value there would defeat the goal of showing current quota; its
/// 5 hour window stays a normal window whose unexplained drop is genuine drift.
const _reRatingWindows = <String, Set<String>>{
  codexProviderId: {'weekly'},
};

/// Providers that can legitimately start a new reset generation before the
/// prior reset boundary. Codex exposes redeemable banked resets, so
/// an advancing reset plus restored headroom can be a real refill. Because this
/// same shape also occurs on transient endpoint flaps (openusage #903), early
/// generation advances require confirmation (a second agreeing read or a drop in
/// reported reset credits) before replacing the trusted baseline.
const _earlyResetGenerationProviders = {codexProviderId};

/// Whether the vanished [gone] window is the exact observed Codex migration:
/// a shared 5 hour plus weekly shape collapsing to the surviving weekly pool.
/// Reset timestamps cannot establish window duration. Near a weekly reset, a
/// shorter 5 hour pool can reset later, so using reset order here could wrongly
/// admit the loss of the binding weekly cap.
bool _isKnownCodexWindowCollapse(
  QuotaWindow gone,
  ProviderQuota previous,
  ProviderQuota fresh,
) =>
    gone.label == '5h' &&
    previous.windows.any((window) => window.label == 'weekly') &&
    fresh.windows.any((window) => window.label == 'weekly');

/// Antigravity omits a `disabled: true` five-hour bucket. When the weekly
/// pool is the active limiter, the provider turns that short bucket off, so
/// the fresh account card is weekly-only. That is the documented omission,
/// not a parser dropping an in-progress 5h bar. The surviving weekly window
/// still has to pass the normal reset and usage checks. Losing weekly is
/// still drift.
bool _isKnownAntigravityDisabledShortWindow(
  QuotaWindow gone,
  ProviderQuota previous,
  ProviderQuota fresh,
) =>
    fresh.provider == antigravityProviderId &&
    gone.label == '5h' &&
    previous.windows.any((window) => window.label == 'weekly') &&
    fresh.windows.any((window) => window.label == 'weekly');

/// Antigravity's account `5h` and `weekly` windows are the tightest bucket
/// across named pools. When a different pool becomes the binding one, say the
/// Gemini weekly is spent while the Claude weekly still has room, the window's
/// reset can move earlier without any drift. The fresh window must match a
/// named pool row that did not back the previous window; each surviving pool
/// row keeps its own monotonicity checks below.
bool _isAntigravityBindingPoolSwitch(
  QuotaWindow fresh,
  QuotaWindow previous,
  ProviderQuota freshQuota,
  ProviderQuota previousQuota,
) {
  if (freshQuota.provider != antigravityProviderId) return false;
  final freshPool = _antigravityWindowPool(freshQuota, fresh);
  if (freshPool == null) return false;
  final previousPool = _antigravityWindowPool(previousQuota, previous);
  if (previousPool != null) return freshPool != previousPool;
  // Only the tightest bucket of each pool is stored. A previously hidden
  // weekly bucket can switch to a newly reported spent pool.
  return fresh.percent == 100 &&
      previousQuota.modelQuotas.isNotEmpty &&
      !previousQuota.modelQuotas.any((row) => row.model == freshPool) &&
      previousQuota.modelQuotas.any(
          (old) => freshQuota.modelQuotas.any((row) => row.model == old.model));
}

String? _antigravityWindowPool(ProviderQuota quota, QuotaWindow window) {
  final reset = window.resetsAt;
  final used = window.percent;
  if (reset == null || used == null) return null;
  for (final row in quota.modelQuotas) {
    final rowReset = row.resetsAt;
    final rowUsed = row.usedPercent;
    if (row.windowLabel != window.label ||
        rowReset == null ||
        rowUsed == null) {
      continue;
    }
    if ((rowReset - reset).abs() <= _resetRegressToleranceSeconds &&
        (rowUsed - used).abs() < 0.5) {
      return row.model;
    }
  }
  return null;
}

/// Claude's current session row can omit `resets_at` even though older
/// snapshots stored a 5h reset. The 5h window remains and weekly keeps its
/// reset. Treating that as "reset disappeared" froze last-known leftover,
/// including a green 5h bar, while the live weekly pool was already spent.
bool _isKnownClaudeSessionResetOmission({
  required String provider,
  required String? windowLabel,
  required int? freshReset,
  required int? previousReset,
}) =>
    provider == claudeProviderId &&
    windowLabel == '5h' &&
    freshReset == null &&
    previousReset != null;

/// Desktop history stores utilization only. A missing reset is the file's
/// shape, not a live response that dropped `resets_at`. Admit it when the
/// percent did not fall. A drop with no reset stays drift.
bool _isKnownClaudeDesktopHistoryResetOmission({
  required String? source,
  required double? freshUsed,
  required double? previousUsed,
}) =>
    source == claudeDesktopPlanUsageSource &&
    freshUsed != null &&
    previousUsed != null &&
    freshUsed + _headroomGainTolerancePoints >= previousUsed;

/// Live Claude usage can name the session pool as JSON null. The admitted card
/// is then weekly plus any scoped model rows. That is the provider's absence
/// statement, not a parser dropping an in-progress 5h bar. Losing weekly is
/// still drift.
bool _isKnownClaudeAbsentSessionWindow(
  QuotaWindow gone,
  ProviderQuota previous,
  ProviderQuota fresh,
) =>
    fresh.provider == claudeProviderId &&
    fresh.source != claudeDesktopPlanUsageSource &&
    gone.label == '5h' &&
    previous.windows.any((window) => window.label == 'weekly') &&
    fresh.windows.any((window) => window.label == 'weekly');

/// Desktop history leaves out a session percent it did not record. The weekly
/// percent is still the account seven-day pool. Losing weekly is still drift.
bool _isKnownClaudeDesktopHistoryShortWindow(
  QuotaWindow gone,
  ProviderQuota previous,
  ProviderQuota fresh,
) =>
    fresh.source == claudeDesktopPlanUsageSource &&
    fresh.provider == claudeProviderId &&
    gone.label == '5h' &&
    previous.windows.any((window) => window.label == 'weekly') &&
    fresh.windows.any((window) => window.label == 'weekly');

/// Whether a used-percent drop in [label] for [provider] is expected re-rating
/// rather than drift.
bool _isReRatingWindow(String provider, String? label) =>
    _reRatingProviders.contains(provider) ||
    (label != null && (_reRatingWindows[provider]?.contains(label) ?? false));

/// Whether [quota]'s status and window shape are structurally eligible for
/// trusted evidence. Time-aware persistence and routing must use
/// [isTrustedQuotaEvidenceAt] so missing or future capture provenance cannot
/// bypass this structural check.
bool isTrustedQuotaEvidence(ProviderQuota quota) =>
    quota.ok &&
    hasValidQuotaEvidenceShape(quota) &&
    !quota.stale &&
    quota.suspect == null &&
    quota.driftReason == null;

/// Structural metadata validity, independent of freshness or request admission.
/// This never proves that an observed pool is still current or available.
bool hasValidQuotaEvidenceShape(ProviderQuota quota) =>
    quota.hasWindows &&
    quota.sourceClassViolation == null &&
    quota.windows.every((window) {
      final percent = window.percent;
      return percent != null &&
          percent.isFinite &&
          percent >= 0 &&
          percent <= 100;
    }) &&
    quota.modelQuotas.every((modelQuota) =>
        _unusableModelQuotaReason(modelQuota, observedAt: null) == null);

/// Timestamp-aware trust boundary for routing, analytics, and direct cache
/// writes. [isTrustedQuotaEvidence] validates the evidence shape; this variant
/// also rejects missing epoch provenance and material clock lead.
bool isTrustedQuotaEvidenceAt(ProviderQuota quota, int observedAt) =>
    isTrustedQuotaEvidence(quota) &&
    quota.asOf > 0 &&
    quota.asOf <= observedAt + kQuotaEvidenceClockSkewSeconds &&
    !hasExpiredQuotaWindowAt(quota, observedAt) &&
    !hasImplausibleFutureQuotaWindowAt(quota, observedAt) &&
    quota.modelQuotas.every((modelQuota) =>
        _unusableModelQuotaReason(modelQuota, observedAt: observedAt) == null);

/// Whether persisted evidence was trustworthy at its own capture time.
///
/// This is intentionally weaker than evaluating the same row at the current
/// time: a reset that passed after capture makes the evidence non-routable now,
/// but does not erase the last observed value or invalidate a historical
/// sample. Callers must still use [isTrustedQuotaEvidenceAt] with the current
/// observation time for availability and routing decisions.
bool isTrustedQuotaEvidenceAtCapture(ProviderQuota quota) =>
    isTrustedQuotaEvidenceAt(quota, quota.asOf);

/// Whether a model-scoped quota still describes the active pool at
/// [observedAt]. A passed reset preserves useful last-observed display evidence,
/// but cannot prove how much of the replacement pool remains.
bool isCurrentModelQuotaEvidenceAt(ModelQuota quota, int observedAt) {
  final reset = quota.resetsAt;
  return reset == null || reset > observedAt;
}

/// Whether a shared quota window has crossed its reset boundary without a new
/// provider observation that names the next window. A reset timestamp proves
/// when the old pool ended, not how much account-wide quota remains afterward.
/// Treating it as zero usage would synthesize 100% headroom and can miss work
/// performed on another machine between the reset and this read.
bool hasExpiredQuotaWindowAt(ProviderQuota quota, int observedAt) =>
    quota.windows.any((window) {
      final reset = window.resetsAt;
      return reset != null && reset <= observedAt;
    });

/// The longest a cached percentage with no reset boundary may still be drawn as
/// a meter. Seven days is one full weekly window, the longest shared window
/// quotabot models, so evidence older than this cannot be asserted to describe
/// whatever pool is current now.
const int kUnboundedStaleMeterCeilingSeconds = 7 * 86400;

/// Whether a stale row's last known percentage may still be drawn as a meter.
///
/// A window that carries a reset boundary is already withdrawn by
/// [hasExpiredQuotaWindowAt] the moment that boundary passes. Evidence with no
/// reset boundary anywhere - a credit balance, a metered pool, a window a
/// provider reports without a reset - has no such trigger, so nothing bounds how
/// long a seven-week-old reading keeps rendering as a confident bar.
///
/// Past [kUnboundedStaleMeterCeilingSeconds] the value is still reported as last
/// known, with its age: the number is the most useful thing left. Only the meter
/// is withdrawn, because a filled or empty bar asserts a currency this evidence
/// cannot support. Fresh evidence and evidence still inside a live window are
/// unaffected.
bool hasDisplayableStaleMeterAt(ProviderQuota quota, int observedAt) {
  if (!quota.stale) return true;
  // Only a boundary still ahead of the observation bounds the reading: it will
  // arrive and expire the value on its own. A boundary that already passed
  // constrains nothing going forward - [hasExpiredQuotaWindowAt] withdraws
  // trust at that point, but trust is not the meter, and a long-passed reset
  // otherwise left a months-old percentage drawing a full-width bar.
  final boundedByLiveReset = quota.windows.any(
        (window) => window.resetsAt != null && window.resetsAt! > observedAt,
      ) ||
      quota.modelQuotas.any(
        (model) => model.resetsAt != null && model.resetsAt! > observedAt,
      );
  if (boundedByLiveReset) return true;
  final capturedAt = quota.asOf;
  if (capturedAt <= 0) return false;
  final age = observedAt - capturedAt;
  return age <= kUnboundedStaleMeterCeilingSeconds;
}

/// Whether a shared quota reset is too far from its observation to be credible.
/// This mirrors the model-scoped reset boundary so cache-only and live routing
/// cannot trust a malformed year-9999 timestamp indefinitely.
bool hasImplausibleFutureQuotaWindowAt(
  ProviderQuota quota,
  int observedAt,
) =>
    quota.windows.any((window) {
      final reset = window.resetsAt;
      return reset != null && reset > observedAt + _maxQuotaResetHorizonSeconds;
    });

/// Returns a bounded drift diagnostic when an otherwise successful fresh read
/// contains a quota window that cannot produce a finite percent in 0..100.
///
/// A window with unknown evidence is materially different from a failed or
/// windowless read: the provider claimed to return quota, but that quota cannot
/// safely govern routing. Treating it as an ordinary cache fallback would hide
/// a parser or upstream-shape regression.
String? unusableQuotaEvidenceDriftReason(
  ProviderQuota quota, {
  int? observedAt,
}) {
  if (!quota.ok ||
      quota.stale ||
      quota.suspect != null ||
      quota.driftReason != null ||
      !quota.hasWindows) {
    return null;
  }
  final sourceClassViolation = quota.sourceClassViolation;
  if (sourceClassViolation != null) {
    return boundedQuotaDriftReason(sourceClassViolation);
  }
  if (observedAt != null) {
    if (quota.asOf <= 0) {
      return 'quota snapshot timestamp is non-positive';
    }
    if (quota.asOf > observedAt + kQuotaEvidenceClockSkewSeconds) {
      return 'quota snapshot timestamp is materially in the future';
    }
  }
  for (final window in quota.windows) {
    final rawLabel = stripTerminalControl(window.label).trim();
    final label = rawLabel.length <= _maxQuotaDriftDimensionCharacters
        ? rawLabel
        : '${rawLabel.substring(0, _maxQuotaDriftDimensionCharacters - 3)}...';
    final namedWindow =
        label.isEmpty ? 'unnamed quota window' : '$label quota window';
    final percent = window.percent;
    if (percent == null) {
      return boundedQuotaDriftReason(
        '$namedWindow has no usable percent or used/limit ratio',
      );
    }
    if (!percent.isFinite || percent < 0 || percent > 100) {
      return boundedQuotaDriftReason(
        '$namedWindow produced a percent outside 0..100',
      );
    }
    final reset = window.resetsAt;
    if (reset != null && reset <= 0) {
      return boundedQuotaDriftReason(
        '$namedWindow has a non-positive reset timestamp',
      );
    }
    if (reset != null && observedAt != null && reset <= observedAt) {
      return boundedQuotaDriftReason(
        '$namedWindow reset passed without a new quota window',
      );
    }
    if (reset != null &&
        observedAt != null &&
        reset > observedAt + _maxQuotaResetHorizonSeconds) {
      return boundedQuotaDriftReason(
        '$namedWindow reset is implausibly far in the future',
      );
    }
  }
  for (final modelQuota in quota.modelQuotas) {
    final reason = _unusableModelQuotaReason(
      modelQuota,
      observedAt: observedAt,
    );
    if (reason != null) return boundedQuotaDriftReason(reason);
  }
  return null;
}

String? _unusableModelQuotaReason(
  ModelQuota quota, {
  required int? observedAt,
}) {
  final rawModel = quota.model.trim();
  final model = stripTerminalControl(rawModel).trim();
  if (model.isEmpty ||
      model.length > _maxQuotaDriftDimensionCharacters ||
      model != rawModel) {
    return 'model quota has an invalid model identifier';
  }
  final percent = quota.usedPercent;
  if (percent != null && (!percent.isFinite || percent < 0 || percent > 100)) {
    return '$model model quota produced a percent outside 0..100';
  }
  final rawWindowLabel = quota.windowLabel;
  if (rawWindowLabel != null &&
      (rawWindowLabel.isEmpty ||
          rawWindowLabel.length > kMaxModelQuotaWindowLabelCharacters ||
          rawWindowLabel.trim() != rawWindowLabel ||
          stripTerminalControl(rawWindowLabel) != rawWindowLabel)) {
    return '$model model quota has an invalid window label';
  }
  final reset = quota.resetsAt;
  if (reset != null && reset <= 0) {
    return '$model model quota has a non-positive reset timestamp';
  }
  if (reset != null &&
      observedAt != null &&
      reset > observedAt + _maxQuotaResetHorizonSeconds) {
    return '$model model quota reset is implausibly far in the future';
  }
  return null;
}

/// A cache shape written by the pre-quarantine drift canary. Its windows were
/// annotated as suspect but not kept apart from last-known-good evidence, so an
/// upgrade must retain it only as a comparison baseline, never as routable
/// quota or history.
bool isLegacySuspectQuotaEvidence(ProviderQuota quota) =>
    quota.ok &&
    quota.hasWindows &&
    !quota.stale &&
    quota.suspect != null &&
    quota.driftReason == null;

/// Sanitizes and bounds a provider-drift diagnostic for every output surface.
String boundedQuotaDriftReason(String reason) {
  final clean = stripTerminalControl(reason).trim();
  if (clean.length <= kMaxQuotaDriftReasonCharacters) return clean;
  return '${clean.substring(0, kMaxQuotaDriftReasonCharacters - 3)}...';
}

/// Whether two snapshots describe the same evidence class closely enough for
/// monotonic drift checks. Identity, plan, or source transitions establish a
/// new baseline rather than producing a false drift warning.
bool isComparableQuotaEvidence(
  ProviderQuota fresh,
  ProviderQuota previous,
) =>
    fresh.provider == previous.provider &&
    fresh.account == previous.account &&
    fresh.kind == previous.kind &&
    fresh.plan == previous.plan &&
    fresh.source == previous.source &&
    fresh.sourceClass == previous.sourceClass &&
    fresh.perMachine == previous.perMachine;

/// Pure result of applying the quota-evidence admission policy.
class QuotaEvidenceAdmission {
  final ProviderQuota snapshot;
  final bool shouldPersist;
  final String? driftReason;
  final String? pendingConfirmationReason;
  final ProviderQuota? candidateSnapshot;

  const QuotaEvidenceAdmission({
    required this.snapshot,
    required this.shouldPersist,
    this.driftReason,
    this.pendingConfirmationReason,
    this.candidateSnapshot,
  });
}

/// Admits a trustworthy fresh baseline, holds suspicious early resets pending
/// confirmation, or returns the prior trusted evidence as a stale drift result.
/// Untrusted fresh inputs are never made cacheable.
QuotaEvidenceAdmission admitQuotaEvidence(
  ProviderQuota fresh,
  ProviderQuota? previous, {
  required int observedAt,
  int? previousObservedResetCredits,
  String? rejectionReason,
}) {
  final forcedRejection = rejectionReason != null;
  final unusableReason = forcedRejection
      ? boundedQuotaDriftReason(rejectionReason)
      : unusableQuotaEvidenceDriftReason(
          fresh,
          observedAt: observedAt,
        );
  if (unusableReason != null) {
    if (previous != null &&
        isTrustedQuotaEvidenceAtCapture(previous) &&
        (forcedRejection || isComparableQuotaEvidence(fresh, previous))) {
      return QuotaEvidenceAdmission(
        snapshot: previous.withProviderDrift(unusableReason, observedAt),
        shouldPersist: false,
        driftReason: unusableReason,
      );
    }
    if (previous != null &&
        isLegacySuspectQuotaEvidence(previous) &&
        (forcedRejection || isComparableQuotaEvidence(fresh, previous))) {
      final quarantine = quarantineLegacyQuotaEvidence(
        previous,
        observedAt: observedAt,
        metadataFrom: fresh,
      );
      return QuotaEvidenceAdmission(
        snapshot: quarantine,
        shouldPersist: false,
        driftReason: quarantine.driftReason,
      );
    }
    return QuotaEvidenceAdmission(
      snapshot: quarantineUnusableQuotaEvidence(
        fresh,
        unusableReason,
        observedAt,
      ),
      shouldPersist: false,
      driftReason: unusableReason,
    );
  }
  if (!isTrustedQuotaEvidenceAt(fresh, observedAt)) {
    final reason = fresh.suspect ?? fresh.driftReason;
    return QuotaEvidenceAdmission(
      snapshot: fresh,
      shouldPersist: false,
      driftReason: reason == null ? null : boundedQuotaDriftReason(reason),
    );
  }
  if (previous == null) {
    return QuotaEvidenceAdmission(snapshot: fresh, shouldPersist: true);
  }
  if (isLegacySuspectQuotaEvidence(previous)) {
    if (!isComparableQuotaEvidence(fresh, previous) ||
        _hasAdvancedResetEvidence(fresh, previous, observedAt)) {
      return QuotaEvidenceAdmission(snapshot: fresh, shouldPersist: true);
    }
    final quarantine = quarantineLegacyQuotaEvidence(
      previous,
      observedAt: observedAt,
      metadataFrom: fresh,
    );
    return QuotaEvidenceAdmission(
      snapshot: quarantine,
      shouldPersist: false,
      driftReason: quarantine.driftReason,
    );
  }
  if (!isTrustedQuotaEvidenceAtCapture(previous) ||
      !isComparableQuotaEvidence(fresh, previous)) {
    return QuotaEvidenceAdmission(snapshot: fresh, shouldPersist: true);
  }
  final omitted = idleClockTrackingWindowLabels(
    fresh,
    previous,
    observedAt: observedAt,
  );
  final stripped = omitted.isEmpty ? fresh : fresh.withoutWindowLabels(omitted);
  // Dropping every account window would hide the model rows on the card.
  // Keep the original snapshot so a sliding-only weekly allowance still drifts.
  final compared = stripped.windows.isEmpty ? fresh : stripped;
  final ignored = identical(compared, fresh) ? const <String>{} : omitted;
  final detected = detectQuotaDrift(
    compared,
    previous,
    observedAt: observedAt,
    ignoredMissingLabels: ignored,
  );
  final reason = detected == null ? null : boundedQuotaDriftReason(detected);
  if (reason == null) {
    final pending = detectPendingQuotaConfirmation(
      compared,
      previous,
      observedAt: observedAt,
      previousObservedResetCredits: previousObservedResetCredits,
    );
    if (pending != null) {
      final boundedPending = boundedQuotaDriftReason(pending);
      return QuotaEvidenceAdmission(
        snapshot: previous.withPendingConfirmation(boundedPending, observedAt),
        shouldPersist: false,
        pendingConfirmationReason: boundedPending,
        candidateSnapshot: compared,
      );
    }
    return QuotaEvidenceAdmission(snapshot: compared, shouldPersist: true);
  }
  return QuotaEvidenceAdmission(
    snapshot: previous.withProviderDrift(reason, observedAt),
    shouldPersist: false,
    driftReason: reason,
  );
}

/// Produces a visible, non-routable result when a fresh successful read carries
/// unusable quota windows and no comparable trusted baseline can be shown.
ProviderQuota quarantineUnusableQuotaEvidence(
  ProviderQuota fresh,
  String reason,
  int observedAt,
) {
  final validTimestamp = fresh.asOf > 0 &&
      fresh.asOf <= observedAt + kQuotaEvidenceClockSkewSeconds;
  return ProviderQuota(
    provider: fresh.provider,
    displayName: fresh.displayName,
    account: fresh.account,
    asOf: validTimestamp ? fresh.asOf : observedAt,
    plan: fresh.plan,
    planEvidenceSource: fresh.planEvidenceSource,
    planEvidenceAsOf: fresh.planEvidenceAsOf,
    source: fresh.source,
    sourceClass: fresh.sourceClass,
    requestAdmission: fresh.requestAdmission,
    ok: false,
    error: 'provider drift detected; fresh quota evidence is unusable and '
        'no trusted snapshot is available',
    stale: true,
    kind: fresh.kind,
    status: fresh.status,
    active: fresh.active,
    details: fresh.details,
    models: fresh.models,
    driftReason: boundedQuotaDriftReason(reason),
    driftObservedAt: observedAt,
    perMachine: fresh.perMachine,
    pipeHealth: fresh.pipeHealth,
    httpStatus: fresh.httpStatus,
    retryAfterSeconds: fresh.retryAfterSeconds,
  );
}

/// Produces a visible, non-routable migration result from legacy suspect cache
/// evidence. No quota windows survive because the old format cannot prove which
/// values, if any, were last known good.
ProviderQuota quarantineLegacyQuotaEvidence(
  ProviderQuota legacy, {
  required int observedAt,
  ProviderQuota? metadataFrom,
}) {
  final detail = boundedQuotaDriftReason(
    'unresolved legacy provider drift: '
    '${legacy.suspect ?? 'suspect quota evidence'}',
  );
  return legacy.asProviderDriftQuarantine(
    detail,
    observedAt,
    metadataFrom: metadataFrom,
  );
}

/// Legacy suspect evidence is allowed to establish a new trusted baseline only
/// after every retained quota dimension has unambiguously rolled forward.
/// Merely repeating the same suspicious values must never launder them.
bool _hasAdvancedResetEvidence(
  ProviderQuota fresh,
  ProviderQuota legacy,
  int observedAt,
) {
  var compared = false;
  final freshWindows = {
    for (final window in fresh.windows) window.label: window
  };
  for (final previous in legacy.windows) {
    if (_isLegacyClaudeScopedWindow(legacy, previous)) continue;
    final current = freshWindows[previous.label];
    final previousReset = previous.resetsAt;
    final freshReset = current?.resetsAt;
    if (previousReset == null ||
        freshReset == null ||
        observedAt < previousReset - _resetRegressToleranceSeconds ||
        freshReset <= previousReset + _resetRegressToleranceSeconds) {
      return false;
    }
    compared = true;
  }
  final freshModels = {
    for (final model in fresh.modelQuotas) model.model: model
  };
  for (final previous in legacy.modelQuotas) {
    final current = freshModels[previous.model];
    if (current == null &&
        _optionalModelQuotaProviders.contains(fresh.provider)) {
      continue;
    }
    final previousReset = previous.resetsAt;
    final freshReset = current?.resetsAt;
    if (previousReset == null ||
        freshReset == null ||
        observedAt < previousReset - _resetRegressToleranceSeconds ||
        freshReset <= previousReset + _resetRegressToleranceSeconds) {
      return false;
    }
    compared = true;
  }
  return compared;
}

/// Account windows whose reset advances with the clock while that window
/// records no usage, when some other window or model row did record usage.
///
/// Those windows are not a fixed allowance. Leaving them on the account card
/// shows a permanent full bar and, if the whole snapshot is quarantined, hides
/// the rows that recorded spend. A snapshot with no other usage still drifts.
Set<String> idleClockTrackingWindowLabels(
  ProviderQuota fresh,
  ProviderQuota previous, {
  required int observedAt,
}) {
  if (!isComparableQuotaEvidence(fresh, previous)) return const {};
  final prevWindows = {
    for (final window in previous.windows) window.label: window
  };
  final labels = <String>{};
  for (final window in fresh.windows) {
    final prior = prevWindows[window.label];
    if (prior == null) continue;
    final never = _resetNeverApproaches(
      freshUsed: window.percent,
      freshReset: window.resetsAt,
      prevUsed: prior.percent,
      prevReset: prior.resetsAt,
      observedAt: observedAt,
      previousObservedAt: previous.asOf,
      windowLabel: window.label,
    );
    if (never != null && _hasRecordedUsageOutside(fresh, window.label)) {
      labels.add(window.label);
    }
  }
  return labels;
}

bool _hasRecordedUsageOutside(ProviderQuota fresh, String label) {
  for (final window in fresh.windows) {
    if (window.label == label) continue;
    final used = window.percent;
    if (used != null && used > _neverApproachesIdleUsedPercent) return true;
  }
  for (final model in fresh.modelQuotas) {
    final used = model.usedPercent;
    if (used != null && used > _neverApproachesIdleUsedPercent) return true;
  }
  return false;
}

/// Returns a short reason when [fresh] is implausible versus [previous] - the
/// signature of a silently drifted read rather than normal consumption or a
/// reset - or null when the reading is consistent. Windows are matched by label
/// and per-model pools by model name, so only like is compared with like.
String? detectQuotaDrift(
  ProviderQuota fresh,
  ProviderQuota previous, {
  int? observedAt,
  Set<String> ignoredMissingLabels = const {},
}) {
  final observation = observedAt ?? fresh.asOf;
  // A boundary that never approaches invalidates the provider's own window.
  // Deliberately not applied to model-scoped pools. A scoped allowance gates
  // its own model; letting one degenerate scoped boundary quarantine the whole
  // provider would discard a healthy shared subscription window, which is
  // exactly what "scoped limits stay scoped" forbids.
  final prevWindows = {for (final w in previous.windows) w.label: w};
  for (final w in fresh.windows) {
    final p = prevWindows[w.label];
    if (p == null) continue;
    final never = _resetNeverApproaches(
      freshUsed: w.percent,
      freshReset: w.resetsAt,
      prevUsed: p.percent,
      prevReset: p.resetsAt,
      observedAt: observation,
      previousObservedAt: previous.asOf,
      windowLabel: w.label,
    );
    if (never != null) {
      return boundedQuotaDriftReason('${w.label} $never');
    }
  }
  final freshLabels = {for (final w in fresh.windows) w.label};
  for (final prior in previous.windows) {
    if (freshLabels.contains(prior.label) ||
        ignoredMissingLabels.contains(prior.label)) {
      continue;
    }
    if (_isLegacyClaudeScopedWindow(previous, prior)) continue;
    // Admitted short-window omissions: Codex collapsed 5h plus weekly into
    // weekly, Antigravity disables the 5h bucket while weekly remains,
    // Claude desktop history omits a session percent it did not record, and
    // a live Claude body can set five_hour to JSON null. Losing weekly is
    // always drift, even when its reset is sooner than a surviving 5h reset.
    if (fresh.provider == codexProviderId &&
        _isKnownCodexWindowCollapse(prior, previous, fresh)) {
      continue;
    }
    if (_isKnownAntigravityDisabledShortWindow(prior, previous, fresh)) {
      continue;
    }
    if (_isKnownClaudeDesktopHistoryShortWindow(prior, previous, fresh)) {
      continue;
    }
    // A live Claude body can set five_hour to JSON null. The parser admits
    // that as weekly-only and does not invent a 5h bar. Losing weekly is
    // still drift. A body that omits the five_hour key is rejected before
    // it can reach this check.
    if (_isKnownClaudeAbsentSessionWindow(prior, previous, fresh)) {
      continue;
    }
    return boundedQuotaDriftReason(
      '${prior.label} quota window disappeared',
    );
  }
  for (final w in fresh.windows) {
    final p = prevWindows[w.label];
    if (p == null) continue;
    if (_isAntigravityBindingPoolSwitch(w, p, fresh, previous)) continue;
    final reason = _pairDrift(
      fresh.provider,
      w.percent,
      w.resetsAt,
      p.percent,
      p.resetsAt,
      observation,
      windowLabel: w.label,
      source: fresh.source,
    );
    if (reason != null) {
      return boundedQuotaDriftReason('${w.label} $reason');
    }
  }
  // Per-model pools keep the same monotonicity checks when a model survives in
  // both snapshots. Providers with dynamic or optional rows can add or remove
  // a model without invalidating every surviving quota dimension.
  final prevModels = {
    for (final m in previous.modelQuotas) _modelQuotaDriftKey(m): m,
  };
  final freshModelKeys = {
    for (final m in fresh.modelQuotas) _modelQuotaDriftKey(m),
  };
  for (final prior in previous.modelQuotas) {
    if (!freshModelKeys.contains(_modelQuotaDriftKey(prior)) &&
        !_optionalModelQuotaProviders.contains(fresh.provider)) {
      return boundedQuotaDriftReason(
        '${prior.model} model quota disappeared',
      );
    }
  }
  for (final m in fresh.modelQuotas) {
    final p = prevModels[_modelQuotaDriftKey(m)];
    if (p == null) continue;
    final reason = _pairDrift(
      fresh.provider,
      m.usedPercent,
      m.resetsAt,
      p.usedPercent,
      p.resetsAt,
      observation,
      windowLabel: m.windowLabel,
      source: fresh.source,
    );
    if (reason != null) {
      return boundedQuotaDriftReason('${m.model} $reason');
    }
  }
  return null;
}

String _modelQuotaDriftKey(ModelQuota quota) =>
    '${quota.model}\u0000${quota.windowLabel ?? ''}';

bool _isEarlyResetJump({
  required double? freshUsed,
  required int? freshReset,
  required double? prevUsed,
  required int? prevReset,
  required int observedAt,
}) =>
    freshReset != null &&
    prevReset != null &&
    freshReset > prevReset + _resetRegressToleranceSeconds &&
    observedAt < prevReset - _resetRegressToleranceSeconds &&
    freshUsed != null &&
    prevUsed != null &&
    freshUsed < prevUsed - _headroomGainTolerancePoints;

bool _explainedByResetCreditDrop(
  ProviderQuota fresh,
  ProviderQuota previous, {
  int? previousObservedResetCredits,
}) {
  final prevCredits =
      previousObservedResetCredits ?? previous.observedResetCredits;
  final freshCredits = fresh.observedResetCredits;
  return prevCredits != null &&
      freshCredits != null &&
      freshCredits < prevCredits;
}

/// Returns a bounded diagnostic reason when an early reset advance on a
/// reset-credit provider should be held pending confirmation before replacing
/// [previous]. Same-generation re-rating drops and post-reset rollovers return
/// null. A drop in reported reset credits explains the early reset and also
/// returns null so legitimate banked resets are admitted immediately.
String? detectPendingQuotaConfirmation(
  ProviderQuota fresh,
  ProviderQuota previous, {
  int? observedAt,
  int? previousObservedResetCredits,
}) {
  if (!_earlyResetGenerationProviders.contains(fresh.provider)) return null;
  if (!isComparableQuotaEvidence(fresh, previous)) return null;
  if (_explainedByResetCreditDrop(
    fresh,
    previous,
    previousObservedResetCredits: previousObservedResetCredits,
  )) {
    return null;
  }
  final observation = observedAt ?? fresh.asOf;
  final prevWindows = {for (final w in previous.windows) w.label: w};
  for (final w in fresh.windows) {
    final p = prevWindows[w.label];
    if (p == null) continue;
    if (_isEarlyResetJump(
      freshUsed: w.percent,
      freshReset: w.resetsAt,
      prevUsed: p.percent,
      prevReset: p.resetsAt,
      observedAt: observation,
    )) {
      return boundedQuotaDriftReason(
        '${w.label} early reset pending confirmation',
      );
    }
  }
  final prevModels = {
    for (final m in previous.modelQuotas) _modelQuotaDriftKey(m): m,
  };
  for (final m in fresh.modelQuotas) {
    final p = prevModels[_modelQuotaDriftKey(m)];
    if (p == null) continue;
    if (_isEarlyResetJump(
      freshUsed: m.usedPercent,
      freshReset: m.resetsAt,
      prevUsed: p.usedPercent,
      prevReset: p.resetsAt,
      observedAt: observation,
    )) {
      return boundedQuotaDriftReason(
        '${m.model} early reset pending confirmation',
      );
    }
  }
  return null;
}

/// True when [fresh] confirms the held early-reset [candidate] against
/// [baseline]: [fresh] has no drift versus [candidate] and every early-jumping
/// window or model quota agrees with [candidate]'s reset boundary within
/// [_resetRegressToleranceSeconds].
bool matchesPendingResetCandidate(
  ProviderQuota fresh,
  ProviderQuota candidate,
  ProviderQuota baseline, {
  required int observedAt,
}) {
  if (!isComparableQuotaEvidence(fresh, candidate) ||
      !isTrustedQuotaEvidenceAt(fresh, observedAt)) {
    return false;
  }
  if (detectQuotaDrift(fresh, candidate, observedAt: observedAt) != null) {
    return false;
  }
  final prevWindows = {for (final w in baseline.windows) w.label: w};
  final candidateWindows = {for (final w in candidate.windows) w.label: w};
  var matchedEarlyJump = false;
  for (final w in fresh.windows) {
    final prev = prevWindows[w.label];
    if (prev == null) continue;
    if (!_isEarlyResetJump(
      freshUsed: w.percent,
      freshReset: w.resetsAt,
      prevUsed: prev.percent,
      prevReset: prev.resetsAt,
      observedAt: observedAt,
    )) {
      continue;
    }
    final held = candidateWindows[w.label];
    if (held == null ||
        held.resetsAt == null ||
        w.resetsAt == null ||
        (w.resetsAt! - held.resetsAt!).abs() > _resetRegressToleranceSeconds ||
        held.percent == null ||
        prev.percent == null ||
        held.percent! >= prev.percent! - _headroomGainTolerancePoints) {
      return false;
    }
    matchedEarlyJump = true;
  }
  final prevModels = {
    for (final m in baseline.modelQuotas) _modelQuotaDriftKey(m): m,
  };
  final candidateModels = {
    for (final m in candidate.modelQuotas) _modelQuotaDriftKey(m): m,
  };
  for (final m in fresh.modelQuotas) {
    final key = _modelQuotaDriftKey(m);
    final prev = prevModels[key];
    if (prev == null) continue;
    if (!_isEarlyResetJump(
      freshUsed: m.usedPercent,
      freshReset: m.resetsAt,
      prevUsed: prev.usedPercent,
      prevReset: prev.resetsAt,
      observedAt: observedAt,
    )) {
      continue;
    }
    final held = candidateModels[key];
    if (held == null ||
        held.resetsAt == null ||
        m.resetsAt == null ||
        (m.resetsAt! - held.resetsAt!).abs() > _resetRegressToleranceSeconds ||
        held.usedPercent == null ||
        prev.usedPercent == null ||
        held.usedPercent! >= prev.usedPercent! - _headroomGainTolerancePoints) {
      return false;
    }
    matchedEarlyJump = true;
  }
  return matchedEarlyJump;
}

/// The monotonicity checks shared by windows and per-model pools, given a fresh
/// and previous `(usedPercent, resetsAt)` pair.
String? _pairDrift(
  String provider,
  double? freshUsed,
  int? freshReset,
  double? prevUsed,
  int? prevReset,
  int observedAt, {
  String? windowLabel,
  String? source,
}) {
  final reRating = _isReRatingWindow(provider, windowLabel);
  final fr = freshReset;
  final pr = prevReset;
  // (1) A reset only ever advances or holds; one that moved earlier by more
  // than the tolerance is implausible for any provider.
  if (fr != null && pr != null && fr < pr - _resetRegressToleranceSeconds) {
    return 'reset moved earlier';
  }
  if (fr == null &&
      pr != null &&
      !_isKnownClaudeSessionResetOmission(
        provider: provider,
        windowLabel: windowLabel,
        freshReset: fr,
        previousReset: pr,
      ) &&
      !_isKnownClaudeDesktopHistoryResetOmission(
        source: source,
        freshUsed: freshUsed,
        previousUsed: prevUsed,
      )) {
    return 'reset disappeared';
  }
  // (2) Within one window instance (same reset, none passed) usage can only
  // rise: you consume, you do not regain - unless the provider re-rates its
  // pool, which is accepted, not drift.
  if (!reRating &&
      ((fr == null && pr == null) ||
          (fr != null &&
              pr != null &&
              (fr - pr).abs() <= _resetRegressToleranceSeconds))) {
    if (freshUsed != null &&
        prevUsed != null &&
        freshUsed < prevUsed - _headroomGainTolerancePoints) {
      return 'usage fell ${prevUsed.round()}% to ${freshUsed.round()}% '
          'with no reset';
    }
  }
  if (!reRating &&
      !_earlyResetGenerationProviders.contains(provider) &&
      fr != null &&
      pr != null &&
      fr > pr + _resetRegressToleranceSeconds &&
      observedAt < pr - _resetRegressToleranceSeconds &&
      freshUsed != null &&
      prevUsed != null &&
      freshUsed < prevUsed - _headroomGainTolerancePoints) {
    return 'usage fell ${prevUsed.round()}% to ${freshUsed.round()}% before '
        'the prior reset';
  }
  return null;
}

/// The smallest gap between two observations that can distinguish a boundary
/// holding still from one advancing with the clock.
const int _neverApproachesMinElapsedSeconds = 60;

/// How much of the elapsed time a reset must consume before it counts as
/// tracking the clock rather than holding a fixed position.
const double _neverApproachesAdvanceRatio = 0.5;

/// Usage at or below this is treated as nothing consumed, so nothing can age
/// out of a rolling pool.
const double _neverApproachesIdleUsedPercent = 0.5;

/// A reset that advances with the clock while nothing has been consumed.
///
/// A window boundary is only meaningful because it approaches: a fixed reset
/// holds its timestamp until it passes, and a genuine rolling window only moves
/// as recorded usage ages out of it. A provider that reports zero usage and a
/// reset that keeps pace with the clock is describing neither. The boundary
/// never arrives, so it can never expire the reading, and a permanent full
/// balance keeps winning routing on evidence that cannot be checked.
///
/// Zero usage is what makes this decidable. With consumption present, a moving
/// reset is exactly what a healthy rolling window looks like, so this only
/// fires when there is nothing that could be aging out.
String? _resetNeverApproaches({
  required double? freshUsed,
  required int? freshReset,
  required double? prevUsed,
  required int? prevReset,
  required int observedAt,
  required int? previousObservedAt,
  String? windowLabel,
}) {
  // An unused five-hour rolling burst stays about five hours out until first
  // use. That is a real idle 5h pool, not a weekly labeled as a sliding reset.
  if (windowLabel == '5h') return null;
  if (freshReset == null || prevReset == null) return null;
  if (previousObservedAt == null || previousObservedAt <= 0) return null;
  if (freshUsed == null || prevUsed == null) return null;
  // A boundary that had already passed is allowed to move: naming the next
  // window after a rollover is exactly what a healthy idle provider does. Only
  // a boundary that moves while it is still ahead of the observation is failing
  // to approach.
  if (prevReset <= observedAt + _resetRegressToleranceSeconds) return null;
  if (freshUsed > _neverApproachesIdleUsedPercent ||
      prevUsed > _neverApproachesIdleUsedPercent) {
    return null;
  }
  final elapsed = observedAt - previousObservedAt;
  if (elapsed < _neverApproachesMinElapsedSeconds) return null;
  final advanced = freshReset - prevReset;
  if (advanced < elapsed * _neverApproachesAdvanceRatio) return null;
  return 'reset never approaches: it advanced ${advanced}s across ${elapsed}s '
      'with no usage recorded';
}
