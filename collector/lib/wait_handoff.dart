/// Qualified composition of confirmed quota restoration waiting (`wait.dart`),
/// pure routing evaluation (`decide`), and atomic local reservation
/// (`leases.dart`).
///
/// Design boundaries:
/// - Observation is not reservation: [QuotaWaitResult] with
///   [QuotaWaitStatus.restored] reports only that a provider passed a threshold
///   at observation time. Concurrent callers must still re-enter atomic
///   admission rather than treating one restoration signal as multi-caller
///   permission.
/// - Local reservation is not global quota: [FileRouteLeaseStore] coordinates
///   only callers sharing one local lease store directory. Separate hosts keep
///   separate stores and never claim cross-host capacity locking.
library;

import 'dart:math' as math;

import 'alerts.dart';
import 'analysis.dart';
import 'decision.dart';
import 'leases.dart';
import 'model_catalog.dart';
import 'models.dart';
import 'provider_ids.dart';
import 'routing_context.dart';
import 'util.dart';
import 'wait.dart';

/// Outcome of composing [runQuotaWait] with atomic local lease admission.
class WaitHandoffAdmission {
  final QuotaWaitResult waitResult;
  final RouteLeaseReservation? reservation;
  final Decision? decision;
  final double reservedWeightPercent;
  final String reason;

  const WaitHandoffAdmission({
    required this.waitResult,
    this.reservation,
    this.decision,
    required this.reservedWeightPercent,
    required this.reason,
  });

  bool get admitted => reservation?.reserved == true;
}

/// Metrics recorded across a deterministic wait-to-reserve replay.
class WaitHandoffReplayMetrics {
  final int sourceReads;
  final int restoredIndications;
  final int admittedDecisions;
  final int unadmittedDecisions;
  final double maxReservedWeightPercent;
  final double bindingPoolCapacityPercent;
  final int avoidableRejectionsOrRetries;
  final int? timeToFirstValidAdmissionSeconds;
  final int? timeWaitingUntilRefusalOrDeadlineSeconds;

  const WaitHandoffReplayMetrics({
    required this.sourceReads,
    required this.restoredIndications,
    required this.admittedDecisions,
    required this.unadmittedDecisions,
    required this.maxReservedWeightPercent,
    required this.bindingPoolCapacityPercent,
    required this.avoidableRejectionsOrRetries,
    this.timeToFirstValidAdmissionSeconds,
    this.timeWaitingUntilRefusalOrDeadlineSeconds,
  });
}

bool _matchesRequestedTarget(
  RouteCandidate candidate,
  String canonicalProvider,
  String? account,
) {
  if (canonicalizeProviderId(candidate.provider) != canonicalProvider) {
    return false;
  }
  if (account == null || account.trim().isEmpty) return true;
  return normalizeLeaseAccount(candidate.account) ==
      normalizeLeaseAccount(account);
}

/// Waits via [runQuotaWait] and, only when restoration is confirmed, runs a
/// fresh [decide] evaluation inside an atomic [RouteLeaseStore.selectAndReserve]
/// transaction enforcing at least `max(weightPercent, minimumEffectiveHeadroom)`
/// remaining effective headroom.
Future<WaitHandoffAdmission> runWaitAndReserveHandoff({
  required String providerQuery,
  String? account,
  required RouteLeaseStore leaseStore,
  double minFreePercent = kAlertRedBelow,
  int deadlineSeconds = kDefaultWaitDeadlineSeconds,
  int? fixedIntervalSeconds,
  int leaseSeconds = defaultLeaseSeconds,
  double weightPercent = defaultLeaseWeightPercent,
  double? minimumEffectiveHeadroom,
  String? client,
  String? idempotencyKey,
  bool allowAlternativeRoute = false,
  required Future<List<ProviderQuota>> Function() readSnapshot,
  Future<List<ProviderQuota>> Function()? readAdmissionSnapshot,
  int Function()? clock,
  Future<void> Function(Duration)? waitForNextPoll,
  List<String> preferenceOrder = const [],
  Map<String, BurnStat> burnStatsByProvider = const {},
  Map<String, double> pipePenaltyByProvider = const {},
  Map<String, List<ModelInfo>> catalog = kModelCatalog,
  bool preferLocal = false,
  bool quotaStretch = false,
  int Function()? jitterSeconds,
  Set<String> Function()? providersWithUsageCooldowns,
  bool Function()? shouldCancel,
}) async {
  if (!weightPercent.isFinite ||
      weightPercent < minLeaseWeightPercent ||
      weightPercent > maxLeaseWeightPercent) {
    throw ArgumentError.value(
      weightPercent,
      'weightPercent',
      'must be between $minLeaseWeightPercent and $maxLeaseWeightPercent',
    );
  }
  if (leaseSeconds < minLeaseSeconds || leaseSeconds > maxLeaseSeconds) {
    throw ArgumentError.value(
      leaseSeconds,
      'leaseSeconds',
      'must be between $minLeaseSeconds and $maxLeaseSeconds',
    );
  }
  if (minimumEffectiveHeadroom != null &&
      (!minimumEffectiveHeadroom.isFinite ||
          minimumEffectiveHeadroom < 0 ||
          minimumEffectiveHeadroom > 100)) {
    throw ArgumentError.value(
      minimumEffectiveHeadroom,
      'minimumEffectiveHeadroom',
      'must be between 0 and 100',
    );
  }

  final nowFn = clock ?? nowEpoch;
  final waitResult = await runQuotaWait(
    providerQuery: providerQuery,
    account: account,
    minFreePercent: minFreePercent,
    deadlineSeconds: deadlineSeconds,
    fixedIntervalSeconds: fixedIntervalSeconds,
    readSnapshot: readSnapshot,
    clock: nowFn,
    waitForNextPoll: waitForNextPoll,
    preferenceOrder: preferenceOrder,
    jitterSeconds: jitterSeconds,
    providersWithUsageCooldowns: providersWithUsageCooldowns,
    shouldCancel: shouldCancel,
  );
  if (!waitResult.restored) {
    return WaitHandoffAdmission(
      waitResult: waitResult,
      reservedWeightPercent: 0,
      reason: waitResult.reason ?? waitResult.status.wireName,
    );
  }

  final admitNow = nowFn();
  final freshSnapshot = await (readAdmissionSnapshot ?? readSnapshot)();
  final canonicalTarget = canonicalizeProviderId(waitResult.provider);
  final targetAccount = account ?? waitResult.account;
  final requiredHeadroom =
      math.max(weightPercent, minimumEffectiveHeadroom ?? 0.0);

  Decision? capturedDecision;
  final reservation = leaseStore.selectAndReserve(
    select: (activeLeases) {
      final decision = decide(
        freshSnapshot,
        admitNow,
        context: providerRouteDecisionContext(
          freshSnapshot,
          admitNow,
          burnStatsByProvider: burnStatsByProvider,
          activeLeases: activeLeases,
          pipePenaltyByProvider: pipePenaltyByProvider,
          catalog: catalog,
          preferenceOrder: preferenceOrder,
          preferLocal: preferLocal,
          quotaStretch: quotaStretch,
        ),
      );
      capturedDecision = decision;

      final recommended = decision.recommended;
      RouteCandidate? chosen;
      if (allowAlternativeRoute) {
        chosen = recommended;
      } else if (recommended != null &&
          _matchesRequestedTarget(
              recommended, canonicalTarget, targetAccount)) {
        chosen = recommended;
      } else {
        for (final candidate in decision.forecasts) {
          if (_matchesRequestedTarget(
            candidate,
            canonicalTarget,
            targetAccount,
          )) {
            chosen = candidate;
            break;
          }
        }
      }

      if (chosen == null) {
        return RouteLeaseSelection.unavailable(
          'no admissible route for $canonicalTarget after wait',
        );
      }
      if (chosen.isLocal) {
        return const RouteLeaseSelection.unavailable(
          'local runtimes do not need quota leases',
        );
      }
      final effective = chosen.effectiveHeadroom;
      if (!chosen.available ||
          effective == null ||
          effective <= kSpentHeadroomFloor ||
          effective < requiredHeadroom) {
        return RouteLeaseSelection.unavailable(
          '${chosen.provider} has ${effective?.toStringAsFixed(1) ?? '0.0'}% '
          'effective headroom (requires ${requiredHeadroom.toStringAsFixed(1)}%)',
        );
      }
      return RouteLeaseSelection.selected(
        RouteLeaseTarget(
          provider: chosen.provider,
          account: chosen.account,
        ),
      );
    },
    now: admitNow,
    leaseSeconds: leaseSeconds,
    weightPercent: weightPercent,
    client: client,
    idempotencyKey: idempotencyKey,
  );

  return WaitHandoffAdmission(
    waitResult: waitResult,
    reservation: reservation,
    decision: capturedDecision,
    reservedWeightPercent: reservation.reserved
        ? (reservation.lease?.weightPercent ?? weightPercent)
        : 0,
    reason: reservation.reason,
  );
}
