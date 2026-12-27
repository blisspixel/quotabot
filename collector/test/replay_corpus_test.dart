import 'dart:convert';
import 'dart:io';

import 'package:quotabot_collector/calibration.dart';
import 'package:quotabot_collector/decision.dart';
import 'package:quotabot_collector/insights.dart';
import 'package:quotabot_collector/models.dart';
import 'package:test/test.dart';

const _t0 = 1700000000;

HeadroomBucket _bucket(int start, double mean,
        {double? min, int exhausted = 0}) =>
    HeadroomBucket(
      start: start,
      count: 2,
      min: min ?? mean,
      max: mean,
      sum: mean * 2,
      sumSq: mean * mean * 2,
      exhausted: exhausted,
    );

List<HeadroomBucket> _sawtoothEpisodes({int episodes = 8}) {
  final out = <HeadroomBucket>[];
  var t = _t0;
  for (var cycle = 0; cycle < episodes; cycle++) {
    for (var step = 0; step < 6; step++) {
      final headroom = (100 - step * 18).clamp(0, 100).toDouble();
      final hitFloor = headroom <= 10;
      out.add(
        _bucket(
          t,
          headroom,
          min: hitFloor ? 0.0 : headroom,
          exhausted: hitFloor ? 1 : 0,
        ),
      );
      t += 3600;
    }
    // Add an extra 2 hours of zero before reset to create varied horizons.
    out.add(_bucket(t, 0.0, min: 0.0, exhausted: 1));
    t += 3600;
  }
  return out;
}

void main() {
  group('Versioned replay corpus conformance', () {
    test(
        'replays quotabot.replay_corpus.v1 deterministically and preserves invariants',
        () {
      final fixtureFile = File('test/fixtures/replay_corpus/v1_scenarios.json');
      expect(fixtureFile.existsSync(), isTrue);
      final rawText = fixtureFile.readAsStringSync();
      //Corpus must remain free of credential-shaped literals.
      expect(rawText, isNot(contains('sk-')));
      expect(rawText, isNot(contains('AIza')));

      final corpus = jsonDecode(rawText) as Map<String, dynamic>;
      expect(corpus['schema'], 'quotabot.replay_corpus.v1');
      final scenarios =
          (corpus['scenarios'] as List).cast<Map<String, dynamic>>();
      expect(scenarios.length, greaterThanOrEqualTo(6));

      for (final scenario in scenarios) {
        final scenarioId = scenario['id'] as String;
        final rawFrames =
            (scenario['frames'] as List).cast<Map<String, dynamic>>();
        final frames = <DecisionFrame>[];
        for (final frame in rawFrames) {
          final providers = ((frame['providers'] as List?) ?? const [])
              .map((p) => ProviderQuota.fromJson(p as Map<String, dynamic>))
              .toList();
          final discounts = ((frame['lease_discounts'] as Map?) ?? const {})
              .cast<String, dynamic>();
          frames.add((
            observations: providers,
            now: frame['now'] as int,
            context: DecisionContext(
              quotaStretch: frame['quota_stretch'] as bool? ?? false,
              leaseDiscountFor: (provider, _) =>
                  (discounts[provider] as num?)?.toDouble() ?? 0.0,
            ),
          ));
        }

        final runA = replay(frames);
        final runB = replay(frames);
        expect(runA.length, rawFrames.length, reason: scenarioId);

        for (var i = 0; i < rawFrames.length; i++) {
          final frame = rawFrames[i];
          expect(
            runA[i].recommended?.provider,
            frame['expected_winner'],
            reason: '$scenarioId frame $i winner',
          );
          final winner = runA[i].recommended?.provider;
          final runnerUp = runA[i]
              .forecasts
              .where((c) => c.available && c.provider != winner)
              .firstOrNull
              ?.provider;
          expect(
            runnerUp,
            frame['expected_fallback'],
            reason: '$scenarioId frame $i fallback',
          );
          expect(
            runA[i].alertsBelow(15).map((a) => a.provider).toList(),
            frame['expected_alerts'],
            reason: '$scenarioId frame $i alerts',
          );
          // Determinism across identical replays.
          expect(
            runB[i].recommended?.provider,
            runA[i].recommended?.provider,
            reason: '$scenarioId frame $i deterministic winner',
          );
        }
      }
    });
  });

  group('Extended calibration evaluation metrics', () {
    test('computes equal_mass_ece, debiased_ece, and block-clustered Brier SE',
        () {
      final singleSeries = _sawtoothEpisodes(episodes: 6);
      final now = singleSeries.last.start + 6 * 3600;
      final single = calibrationFromHistory(singleSeries, now);

      expect(single.samples, greaterThan(15));
      expect(single.equalMassEce, isNotNull);
      expect(single.equalMassEce!, inInclusiveRange(0.0, 1.0));
      expect(single.debiasedEce, isNotNull);
      expect(single.debiasedEce!, inInclusiveRange(0.0, 1.0));
      expect(single.distinctBlocks, greaterThan(1));
      expect(single.brierBlockSe, isNotNull);
      expect(single.brierBlockSe!, greaterThanOrEqualTo(0.0));

      final json = single.toJson();
      expect(json['equal_mass_ece'], single.equalMassEce);
      expect(json['debiased_ece'], single.debiasedEce);
      expect(json['brier_block_se'], single.brierBlockSe);
      expect(json['distinct_blocks'], single.distinctBlocks);

      final horizon = horizonCalibrationAcross(
        {
          'claude': singleSeries,
          'codex': [
            for (final b in singleSeries)
              _bucket(b.start + 12 * 3600, b.mean,
                  min: b.min, exhausted: b.exhausted),
          ],
        },
        now + 24 * 3600,
      );
      final bucket = horizon.horizonBuckets.firstWhere((b) => b.samples >= 12);
      expect(bucket.equalMassEce, isNotNull);
      expect(bucket.debiasedEce, isNotNull);
      expect(bucket.brierBlockSe, isNotNull);
      final bucketJson = bucket.toJson();
      expect(bucketJson['equal_mass_ece'], bucket.equalMassEce);
      expect(bucketJson['debiased_ece'], bucket.debiasedEce);
      expect(bucketJson['brier_block_se'], bucket.brierBlockSe);
    });

    test('single block yields distinctBlocks == 1 and null brierBlockSe', () {
      // Only two hourly points within one 24h horizon block.
      final shortRun = [
        _bucket(_t0, 90),
        _bucket(_t0 + 3600, 70),
        _bucket(_t0 + 7200, 50),
        _bucket(_t0 + 10800, 30),
        _bucket(_t0 + 14400, 10, min: 0.0, exhausted: 1),
      ];
      final report = calibrationFromHistory(
        shortRun,
        _t0 + 72 * 3600,
        horizonHours: 48,
      );
      expect(report.samples, greaterThan(0));
      expect(report.distinctBlocks, 1);
      expect(report.brierBlockSe, isNull);
    });

    test('alertsBelow excludes drifted candidates independently of stale flag',
        () {
      const now = 1700000000;
      final driftedLow = ProviderQuota(
        provider: 'claude',
        displayName: 'Claude',
        account: 'acct-1',
        asOf: now - 5,
        ok: true,
        stale: false,
        driftReason: 'reset boundary moved earlier',
        driftObservedAt: now,
        windows: [QuotaWindow(label: 'weekly', usedPercent: 95)],
      );
      final decision = decide([driftedLow], now);
      expect(decision.alertsBelow(20), isEmpty);
    });
  });
}
