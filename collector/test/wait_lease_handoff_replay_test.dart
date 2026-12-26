import 'dart:async';
import 'dart:io';

import 'package:quotabot_collector/collector.dart';
import 'package:quotabot_collector/expiring_single_flight.dart';
import 'package:quotabot_collector/wait.dart';
import 'package:test/test.dart';

ProviderQuota _agQuota({
  required int asOf,
  required double weeklyUsedPercent,
  required double fiveHourUsedPercent,
  required int weeklyReset,
  required int fiveHourReset,
}) =>
    ProviderQuota(
      provider: codexProviderId,
      displayName: 'Codex',
      account: 'fictional-account',
      asOf: asOf,
      windows: [
        QuotaWindow(
          label: '5h',
          usedPercent: fiveHourUsedPercent,
          resetsAt: fiveHourReset,
        ),
        QuotaWindow(
          label: 'weekly',
          usedPercent: weeklyUsedPercent,
          resetsAt: weeklyReset,
        ),
      ],
    );

ProviderQuota _claudeQuota({
  required int asOf,
  required double weeklyUsedPercent,
  required int weeklyReset,
}) =>
    ProviderQuota(
      provider: claudeProviderId,
      displayName: 'Claude',
      account: 'fictional-claude',
      asOf: asOf,
      windows: [
        QuotaWindow(
          label: 'weekly',
          usedPercent: weeklyUsedPercent,
          resetsAt: weeklyReset,
        ),
      ],
    );

class _FakeProviderTimeline {
  int now;
  int reads = 0;
  final List<ProviderQuota> Function(int t) at;

  _FakeProviderTimeline({required int startAt, required this.at})
      : now = startAt;

  Future<List<ProviderQuota>> fetch() async {
    reads++;
    return at(now);
  }
}

class _WaveClock {
  final int participants;
  int _waiting = 0;
  Completer<void> _barrier = Completer<void>();

  _WaveClock({required this.participants});

  Future<void> waitStep(_FakeProviderTimeline timeline, Duration delay) {
    _waiting++;
    final barrier = _barrier;
    if (_waiting >= participants) {
      _waiting = 0;
      _barrier = Completer<void>();
      timeline.now += delay.inSeconds;
      barrier.complete();
    }
    return barrier.future;
  }
}

void main() {
  late Directory temp;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('quotabot_wait_handoff_');
  });

  tearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  test('validates weight, lease TTL, and headroom bounds', () async {
    final store = FileRouteLeaseStore(dirFactory: () => temp);
    var now = 1782000000;
    await expectLater(
      runWaitAndReserveHandoff(
        providerQuery: 'codex',
        leaseStore: store,
        weightPercent: 0,
        readSnapshot: () async => const [],
        clock: () => now,
        waitForNextPoll: (Duration d) async => now += d.inSeconds,
      ),
      throwsArgumentError,
    );
    await expectLater(
      runWaitAndReserveHandoff(
        providerQuery: 'codex',
        leaseStore: store,
        leaseSeconds: 5,
        readSnapshot: () async => const [],
        clock: () => now,
        waitForNextPoll: (Duration d) async => now += d.inSeconds,
      ),
      throwsArgumentError,
    );
    await expectLater(
      runWaitAndReserveHandoff(
        providerQuery: 'codex',
        leaseStore: store,
        minimumEffectiveHeadroom: 120,
        readSnapshot: () async => const [],
        clock: () => now,
        waitForNextPoll: (Duration d) async => now += d.inSeconds,
      ),
      throwsArgumentError,
    );
  });

  test(
      'matched replay: partial refill herd prevents oversubscription vs wait-only advisory and bounds shared reads',
      () async {
    const start = 1782000000;
    const refillAt = start + 10;
    // Provider refills only 25% free (enough for ONE 15% weight caller, NOT 4).
    const poolCapacity = 25.0;
    const requestWeight = 15.0;

    // 1. Wait-only arm: 4 concurrent callers observe the restored signal and
    // treat observation as permission to run without atomic reservation.
    final waitOnlyTimeline = _FakeProviderTimeline(
      startAt: start,
      at: (t) => [
        _agQuota(
          asOf: t,
          weeklyUsedPercent: t >= refillAt ? 75 : 100,
          fiveHourUsedPercent: t >= refillAt ? 75 : 100,
          weeklyReset: start + 3600,
          fiveHourReset: start + 1800,
        ),
      ],
    );
    final waitOnlyClock = _WaveClock(participants: 4);
    final waitOnlyFlight = ExpiringSingleFlight<List<ProviderQuota>>(
      load: waitOnlyTimeline.fetch,
      now: () => waitOnlyTimeline.now,
      ttlSeconds: 5,
    );
    final waitOnlyResults = await Future.wait([
      for (var i = 0; i < 4; i++)
        runQuotaWait(
          providerQuery: 'codex',
          minFreePercent: 10,
          deadlineSeconds: 30,
          fixedIntervalSeconds: 5,
          jitterSeconds: () => 0,
          readSnapshot: () => waitOnlyFlight.read(),
          clock: () => waitOnlyTimeline.now,
          waitForNextPoll: (Duration d) =>
              waitOnlyClock.waitStep(waitOnlyTimeline, d),
        ),
    ]);
    final waitOnlyRestored = waitOnlyResults.where((r) => r.restored).length;
    final waitOnlyDispatchedWeight = waitOnlyRestored * requestWeight;
    var remainingProviderPool = poolCapacity;
    var waitOnlyAvoidableRejections = 0;
    for (var i = 0; i < waitOnlyRestored; i++) {
      if (remainingProviderPool >= requestWeight) {
        remainingProviderPool -= requestWeight;
      } else {
        waitOnlyAvoidableRejections++;
      }
    }
    expect(waitOnlyRestored, 4);
    expect(waitOnlyDispatchedWeight, 60.0);
    expect(waitOnlyAvoidableRejections, 3);

    // 2. Wait + fresh decide() + FileRouteLeaseStore arm across 4 waiters.
    final handoffTimeline = _FakeProviderTimeline(
      startAt: start,
      at: (t) => [
        _agQuota(
          asOf: t,
          weeklyUsedPercent: t >= refillAt ? 75 : 100,
          fiveHourUsedPercent: t >= refillAt ? 75 : 100,
          weeklyReset: start + 3600,
          fiveHourReset: start + 1800,
        ),
      ],
    );
    final handoffClock = _WaveClock(participants: 4);
    final sharedFlight = ExpiringSingleFlight<List<ProviderQuota>>(
      load: handoffTimeline.fetch,
      now: () => handoffTimeline.now,
      ttlSeconds: 5,
    );
    var leaseId = 0;
    final store = FileRouteLeaseStore(
      dirFactory: () => temp,
      idFactory: () => 'handoff-lease-${++leaseId}',
    );
    final admissions = await Future.wait([
      for (var i = 1; i <= 4; i++)
        runWaitAndReserveHandoff(
          providerQuery: 'codex',
          leaseStore: store,
          minFreePercent: 10,
          deadlineSeconds: 30,
          fixedIntervalSeconds: 5,
          jitterSeconds: () => 0,
          leaseSeconds: 60,
          weightPercent: requestWeight,
          client: 'job-$i',
          idempotencyKey: 'wait-handoff-job-$i',
          readSnapshot: () => sharedFlight.read(),
          clock: () => handoffTimeline.now,
          waitForNextPoll: (Duration d) =>
              handoffClock.waitStep(handoffTimeline, d),
        ),
    ]);

    final admitted = admissions.where((a) => a.admitted).toList();
    final unadmitted = admissions.where((a) => !a.admitted).toList();
    final totalReservedWeight =
        admissions.fold<double>(0, (sum, a) => sum + a.reservedWeightPercent);
    final metrics = WaitHandoffReplayMetrics(
      sourceReads: handoffTimeline.reads,
      restoredIndications:
          admissions.where((a) => a.waitResult.restored).length,
      admittedDecisions: admitted.length,
      unadmittedDecisions: unadmitted.length,
      maxReservedWeightPercent: totalReservedWeight,
      bindingPoolCapacityPercent: poolCapacity,
      avoidableRejectionsOrRetries: totalReservedWeight > poolCapacity ? 1 : 0,
      timeToFirstValidAdmissionSeconds: admitted.first.waitResult.waitedSeconds,
      timeWaitingUntilRefusalOrDeadlineSeconds:
          unadmitted.last.waitResult.waitedSeconds,
    );

    expect(metrics.restoredIndications, 4);
    expect(metrics.admittedDecisions, 1);
    expect(metrics.unadmittedDecisions, 3);
    expect(metrics.maxReservedWeightPercent, 15.0);
    expect(
      metrics.maxReservedWeightPercent,
      lessThanOrEqualTo(metrics.bindingPoolCapacityPercent),
    );
    expect(metrics.avoidableRejectionsOrRetries, 0);
    // Shared single-flight coalesced all 4 waiters across the timeline instead
    // of 4x per-waiter polling storms.
    expect(metrics.sourceReads, lessThanOrEqualTo(4));
    expect(metrics.timeToFirstValidAdmissionSeconds, greaterThanOrEqualTo(10));
    expect(metrics.timeWaitingUntilRefusalOrDeadlineSeconds,
        greaterThanOrEqualTo(10));
    expect(
        unadmitted.every((a) => a.reason.contains('requires 15.0%')), isTrue);
  });

  test(
      'exhausted longer weekly window keeps admission closed even when 5h window refills',
      () async {
    const start = 1782001000;
    var clock = start;
    final store = FileRouteLeaseStore(dirFactory: () => temp);
    final admission = await runWaitAndReserveHandoff(
      providerQuery: 'codex',
      leaseStore: store,
      minFreePercent: 10,
      deadlineSeconds: 10,
      fixedIntervalSeconds: 5,
      jitterSeconds: () => 0,
      weightPercent: 15,
      readSnapshot: () async => [
        _agQuota(
          asOf: clock,
          weeklyUsedPercent: 100, // binding weekly stays spent
          fiveHourUsedPercent: clock >= start + 5 ? 0 : 100, // 5h refills
          weeklyReset: start + 86400,
          fiveHourReset: start + 1800,
        ),
      ],
      clock: () => clock,
      waitForNextPoll: (Duration d) async => clock += d.inSeconds,
    );

    expect(admission.waitResult.status, QuotaWaitStatus.deadlineExceeded);
    expect(admission.admitted, isFalse);
    expect(admission.reservedWeightPercent, 0);
    expect(store.active(clock), isEmpty);
  });

  test(
      'transient flapping source requires confirmed restoration and blocks unconfirmed spikes',
      () async {
    const start = 1782002000;
    var clock = start;
    var poll = 0;
    final store = FileRouteLeaseStore(
      dirFactory: () => temp,
      idFactory: () => 'flap-lease-0001',
    );
    // Poll 1: spent (0%), Poll 2: transient flap below threshold or drifted,
    // Poll 3: drops back to 0%, Poll 4: steady refill to 25%.
    final admission = await runWaitAndReserveHandoff(
      providerQuery: 'codex',
      leaseStore: store,
      minFreePercent: 20,
      deadlineSeconds: 25,
      fixedIntervalSeconds: 5,
      jitterSeconds: () => 0,
      weightPercent: 15,
      readSnapshot: () async {
        poll++;
        final used = switch (poll) {
          1 => 100.0,
          2 => 85.0, // brief partial flap (15% < 20% threshold)
          3 => 100.0,
          _ => 75.0, // confirmed 25% free
        };
        return [
          _agQuota(
            asOf: clock,
            weeklyUsedPercent: used,
            fiveHourUsedPercent: used,
            weeklyReset: start + 3600,
            fiveHourReset: start + 1800,
          ),
        ];
      },
      clock: () => clock,
      waitForNextPoll: (Duration d) async => clock += d.inSeconds,
    );

    expect(admission.waitResult.restored, isTrue);
    expect(poll, greaterThanOrEqualTo(4));
    expect(admission.admitted, isTrue);
    expect(admission.reservedWeightPercent, 15.0);
  });

  test('accepted lease expiry or caller crash releases capacity cleanly',
      () async {
    const start = 1782003000;
    var clock = start;
    var nextId = 0;
    final store = FileRouteLeaseStore(
      dirFactory: () => temp,
      idFactory: () => 'expiry-lease-${++nextId}',
    );
    List<ProviderQuota> snapshot() => [
          _agQuota(
            asOf: clock,
            weeklyUsedPercent: 75, // 25% free
            fiveHourUsedPercent: 75,
            weeklyReset: start + 3600,
            fiveHourReset: start + 1800,
          ),
        ];

    final first = await runWaitAndReserveHandoff(
      providerQuery: 'codex',
      leaseStore: store,
      minFreePercent: 10,
      deadlineSeconds: 20,
      fixedIntervalSeconds: 5,
      leaseSeconds: minLeaseSeconds, // 15s lease
      weightPercent: 15,
      client: 'crashed-worker',
      readSnapshot: () async => snapshot(),
      clock: () => clock,
      waitForNextPoll: (Duration d) async => clock += d.inSeconds,
    );
    expect(first.admitted, isTrue);

    // Before TTL expires, a second waiter sees only 10% left (< 15%).
    final blocked = await runWaitAndReserveHandoff(
      providerQuery: 'codex',
      leaseStore: store,
      minFreePercent: 10,
      deadlineSeconds: 20,
      fixedIntervalSeconds: 5,
      leaseSeconds: minLeaseSeconds,
      weightPercent: 15,
      client: 'second-worker',
      readSnapshot: () async => snapshot(),
      clock: () => clock,
      waitForNextPoll: (Duration d) async => clock += d.inSeconds,
    );
    expect(blocked.admitted, isFalse);

    // Advance past lease expiry without explicit release (simulated crash).
    clock += minLeaseSeconds + 1;
    final recovered = await runWaitAndReserveHandoff(
      providerQuery: 'codex',
      leaseStore: store,
      minFreePercent: 10,
      deadlineSeconds: 20,
      fixedIntervalSeconds: 5,
      leaseSeconds: 30,
      weightPercent: 15,
      client: 'recovered-worker',
      readSnapshot: () async => snapshot(),
      clock: () => clock,
      waitForNextPoll: (Duration d) async => clock += d.inSeconds,
    );
    expect(recovered.admitted, isTrue);
    expect(recovered.reservation?.lease?.client, 'recovered-worker');
  });

  test(
      'throttled outcome triggers pipe penalty that suppresses or reroutes subsequent handoff',
      () async {
    const start = 1782004000;
    var clock = start;
    var nextId = 0;
    final store = FileRouteLeaseStore(
      dirFactory: () => temp,
      idFactory: () => 'penalty-lease-${++nextId}',
    );
    List<ProviderQuota> snapshot() => [
          _agQuota(
            asOf: clock,
            weeklyUsedPercent: 60, // 40% free nominal
            fiveHourUsedPercent: 60,
            weeklyReset: start + 3600,
            fiveHourReset: start + 1800,
          ),
          _claudeQuota(
            asOf: clock,
            weeklyUsedPercent: 50, // 50% free alternative
            weeklyReset: start + 7200,
          ),
        ];

    final summaryWithThrottle = summarizeRoutedRequests(
      const [],
      harnessOutcomes: [
        HarnessOutcomeRecord(
          at: clock,
          provider: codexProviderId,
          outcome: HarnessOutcomeKind.rateLimit,
          httpStatus: 429,
          retryAfterSeconds: 120,
        ),
      ],
    );
    final penalties = summaryWithThrottle.pipePenaltyByProvider(now: clock);
    expect(penalties[codexProviderId], greaterThanOrEqualTo(30));

    // Codex has 40% nominal - 30% pipe penalty = 10% effective (< 15% weight),
    // so target-only handoff declines and alternative-enabled handoff shifts cleanly.
    final sameTargetBlocked = await runWaitAndReserveHandoff(
      providerQuery: 'codex',
      leaseStore: store,
      minFreePercent: 10,
      deadlineSeconds: 20,
      fixedIntervalSeconds: 5,
      weightPercent: 15,
      pipePenaltyByProvider: penalties,
      readSnapshot: () async => snapshot(),
      clock: () => clock,
      waitForNextPoll: (Duration d) async => clock += d.inSeconds,
    );
    expect(sameTargetBlocked.admitted, isFalse);

    final rerouted = await runWaitAndReserveHandoff(
      providerQuery: 'codex',
      leaseStore: store,
      minFreePercent: 10,
      deadlineSeconds: 20,
      fixedIntervalSeconds: 5,
      weightPercent: 15,
      allowAlternativeRoute: true,
      pipePenaltyByProvider: penalties,
      readSnapshot: () async => snapshot(),
      clock: () => clock,
      waitForNextPoll: (Duration d) async => clock += d.inSeconds,
    );
    expect(rerouted.admitted, isTrue);
    expect(rerouted.reservation?.lease?.provider, claudeProviderId);
  });

  test(
      'separate two-host case explicitly demonstrates local leases do not coordinate globally',
      () async {
    const start = 1782005000;
    final hostADir = Directory('${temp.path}/host-a')..createSync();
    final hostBDir = Directory('${temp.path}/host-b')..createSync();
    var idA = 0;
    var idB = 0;
    final storeHostA = FileRouteLeaseStore(
      dirFactory: () => hostADir,
      idFactory: () => 'host-a-lease-${++idA}',
    );
    final storeHostB = FileRouteLeaseStore(
      dirFactory: () => hostBDir,
      idFactory: () => 'host-b-lease-${++idB}',
    );
    List<ProviderQuota> sharedAccountSnapshot(int t) => [
          _agQuota(
            asOf: t,
            weeklyUsedPercent: 75, // 25% free globally
            fiveHourUsedPercent: 75,
            weeklyReset: start + 3600,
            fiveHourReset: start + 1800,
          ),
        ];

    var clockA = start;
    var clockB = start;
    final results = await Future.wait([
      runWaitAndReserveHandoff(
        providerQuery: 'codex',
        leaseStore: storeHostA,
        minFreePercent: 10,
        deadlineSeconds: 20,
        fixedIntervalSeconds: 5,
        weightPercent: 15,
        client: 'host-a-caller',
        readSnapshot: () async => sharedAccountSnapshot(clockA),
        clock: () => clockA,
        waitForNextPoll: (Duration d) async => clockA += d.inSeconds,
      ),
      runWaitAndReserveHandoff(
        providerQuery: 'codex',
        leaseStore: storeHostB,
        minFreePercent: 10,
        deadlineSeconds: 20,
        fixedIntervalSeconds: 5,
        weightPercent: 15,
        client: 'host-b-caller',
        readSnapshot: () async => sharedAccountSnapshot(clockB),
        clock: () => clockB,
        waitForNextPoll: (Duration d) async => clockB += d.inSeconds,
      ),
    ]);

    // Explicitly bounded honesty: each host serializes its own callers, so the
    // combined two-host dispatch (30%) exceeds the 25% pool because no global
    // lock exists across hosts.
    expect(results.every((r) => r.admitted), isTrue);
    expect(
      results.fold<double>(0, (sum, r) => sum + r.reservedWeightPercent),
      30.0,
    );
    expect(storeHostA.active(clockA), hasLength(1));
    expect(storeHostB.active(clockB), hasLength(1));
  });
}
