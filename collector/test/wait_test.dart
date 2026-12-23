import 'package:quotabot_collector/models.dart';
import 'package:quotabot_collector/wait.dart';
import 'package:test/test.dart';

const int _baseNow = 1800000000;

ProviderQuota _claudeQuota({
  required double usedPercent,
  required int asOf,
  required int resetsAt,
  bool earlyPending = false,
  String account = 'acct-1',
}) =>
    ProviderQuota(
      provider: 'claude',
      displayName: 'Claude',
      account: account,
      asOf: asOf,
      pendingConfirmationReason:
          earlyPending ? '5h early reset pending confirmation' : null,
      pendingConfirmationObservedAt: earlyPending ? asOf : null,
      windows: [
        QuotaWindow(
          label: '5h',
          usedPercent: usedPercent,
          resetsAt: resetsAt,
        ),
      ],
    );

void main() {
  group('parseWaitDuration', () {
    test('parses bounded integer and suffixed durations', () {
      expect(parseWaitDuration('45'), 45);
      expect(parseWaitDuration('30s'), 30);
      expect(parseWaitDuration('15m'), 900);
      expect(parseWaitDuration('2H'), 7200);
      expect(parseWaitDuration('7d'), 7 * 86400);
    });

    test('rejects invalid, zero, negative, or oversized durations', () {
      expect(parseWaitDuration(''), isNull);
      expect(parseWaitDuration('0s'), isNull);
      expect(parseWaitDuration('-5m'), isNull);
      expect(parseWaitDuration('8d'), isNull);
      expect(parseWaitDuration('10w'), isNull);
    });
  });

  group('runQuotaWait', () {
    test('exits immediately on trusted capacity at or above minFree', () async {
      var now = _baseNow;
      var polls = 0;
      final result = await runQuotaWait(
        providerQuery: 'claude',
        minFreePercent: 15,
        deadlineSeconds: 300,
        readSnapshot: () async {
          polls++;
          return [
            _claudeQuota(
              usedPercent: 80,
              asOf: now,
              resetsAt: now + 3600,
            ),
          ];
        },
        clock: () => now,
        jitterSeconds: () => 0,
      );

      expect(polls, 1);
      expect(result.status, QuotaWaitStatus.restored);
      expect(result.restored, isTrue);
      expect(result.window, '5h');
      expect(result.freePercent, 20.0);
      expect(result.toJson()['schema'], 'quotabot.wait.v1');
      expect(result.toJson()['status'], 'restored');
    });

    test(
        'waits past pending early-reset confirmation and stale reset until confirmed',
        () async {
      var now = _baseNow;
      final firstReset = _baseNow + 20;
      final delays = <int>[];
      var step = 0;

      final result = await runQuotaWait(
        providerQuery: 'claude',
        minFreePercent: 10,
        deadlineSeconds: 600,
        fixedIntervalSeconds: 30,
        readSnapshot: () async {
          step++;
          if (step == 1) {
            return [
              _claudeQuota(
                usedPercent: 100,
                asOf: now,
                resetsAt: firstReset,
              ),
            ];
          }
          if (step == 2) {
            // Stale read captured before firstReset cannot confirm after it passes.
            return [
              _claudeQuota(
                usedPercent: 0,
                asOf: firstReset - 5,
                resetsAt: firstReset,
              ),
            ];
          }
          if (step == 3) {
            // Unconfirmed early reset also keeps waiting.
            return [
              _claudeQuota(
                usedPercent: 0,
                asOf: now,
                resetsAt: firstReset + 18000,
                earlyPending: true,
              ),
            ];
          }
          return [
            _claudeQuota(
              usedPercent: 0,
              asOf: now,
              resetsAt: firstReset + 18000,
            ),
          ];
        },
        clock: () => now,
        jitterSeconds: () => 0,
        waitForNextPoll: (duration) async {
          delays.add(duration.inSeconds);
          now += duration.inSeconds;
        },
      );

      expect(step, 4);
      expect(delays, [30, 30, 30]);
      expect(result.restored, isTrue);
      expect(result.freePercent, 100.0);
      expect(result.waitedSeconds, 90);
    });

    test('returns deadline_exceeded with alternative_route when time expires',
        () async {
      var now = _baseNow;
      final result = await runQuotaWait(
        providerQuery: 'claude',
        deadlineSeconds: 40,
        fixedIntervalSeconds: 25,
        readSnapshot: () async => [
          _claudeQuota(
            usedPercent: 100,
            asOf: now,
            resetsAt: _baseNow + 3600,
          ),
          ProviderQuota(
            provider: 'grok',
            displayName: 'Grok',
            account: 'default',
            asOf: now,
            windows: [
              QuotaWindow(
                label: 'weekly',
                usedPercent: 25,
                resetsAt: _baseNow + 86400,
              ),
            ],
          ),
        ],
        clock: () => now,
        jitterSeconds: () => 0,
        waitForNextPoll: (duration) async {
          now += duration.inSeconds;
        },
      );

      expect(result.status, QuotaWaitStatus.deadlineExceeded);
      expect(result.restored, isFalse);
      expect(result.waitedSeconds, 40);
      expect(result.alternativeRoute?.provider, 'grok');
      expect(result.alternativeRoute?.freePercent, 75.0);
    });

    test('returns unconfirmed immediately for passive and manual sources',
        () async {
      final result = await runQuotaWait(
        providerQuery: 'kiro',
        deadlineSeconds: 300,
        readSnapshot: () async => [
          ProviderQuota(
            provider: 'kiro',
            displayName: 'Kiro',
            account: 'default',
            source: 'local',
            perMachine: true,
            sourceClass: ProviderSourceClass.passiveLocalEvidence,
            asOf: _baseNow,
            windows: [
              QuotaWindow(
                label: 'credits',
                usedPercent: 100,
                resetsAt: _baseNow + 86400,
              ),
            ],
          ),
        ],
        clock: () => _baseNow,
      );

      expect(result.status, QuotaWaitStatus.unconfirmed);
      expect(result.reason, 'per_machine_unconfirmed');
    });

    test('throws usage error on unknown, local, or ambiguous multi-account',
        () async {
      await expectLater(
        runQuotaWait(
          providerQuery: 'ollama',
          readSnapshot: () async => const [],
        ),
        throwsA(isA<QuotaWaitUsageError>()),
      );

      await expectLater(
        runQuotaWait(
          providerQuery: 'nonexistent-ai',
          readSnapshot: () async => const [],
        ),
        throwsA(isA<QuotaWaitUsageError>()),
      );

      await expectLater(
        runQuotaWait(
          providerQuery: 'claude',
          readSnapshot: () async => [
            _claudeQuota(
              usedPercent: 100,
              asOf: _baseNow,
              resetsAt: _baseNow + 3600,
              account: 'acct-a',
            ),
            _claudeQuota(
              usedPercent: 100,
              asOf: _baseNow,
              resetsAt: _baseNow + 3600,
              account: 'acct-b',
            ),
          ],
          clock: () => _baseNow,
        ),
        throwsA(isA<QuotaWaitUsageError>()),
      );
    });
  });
}
