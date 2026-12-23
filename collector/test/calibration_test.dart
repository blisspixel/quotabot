import 'dart:math' as math;

import 'package:quotabot_collector/analysis.dart';
import 'package:quotabot_collector/calibration.dart';
import 'package:quotabot_collector/insights.dart';
import 'package:quotabot_collector/models.dart';
import 'package:test/test.dart';

const _t0 = 1700000000;

HeadroomBucket _bucket(int start, double headroom) =>
    HeadroomBucket(start: start)..add(headroom);

/// A sawtooth history: headroom falls from 100 to 0 over [declineHours], sits at
/// 0 for [flatHours], then resets, repeated [cycles] times. Hourly buckets.
List<HeadroomBucket> _sawtooth({
  int cycles = 5,
  int declineHours = 10,
  int flatHours = 2,
}) {
  final period = declineHours + flatHours;
  final out = <HeadroomBucket>[];
  for (var h = 0; h < cycles * period; h++) {
    final inCycle = h % period;
    final headroom =
        inCycle < declineHours ? 100.0 * (1 - inCycle / declineHours) : 0.0;
    out.add(_bucket(_t0 + h * 3600, headroom));
  }
  return out;
}

void main() {
  test('no history grades nothing, honestly', () {
    final r = calibrationFromHistory(const [], _t0);
    expect(r.samples, 0);
    expect(r.brier, isNull);
    expect(r.calibration, isNull);
    expect(r.bins, isEmpty);
  });

  test('a flat, idle history makes no gradable predictions (no burn)', () {
    final flat = [for (var h = 0; h < 24; h++) _bucket(_t0 + h * 3600, 100)];
    final r = calibrationFromHistory(flat, _t0 + 48 * 3600);
    expect(r.samples, 0);
  });

  test('a tracking predictor scores well on a clean declining history', () {
    final buckets = _sawtooth();
    final now = buckets.last.start + 6 * 3600; // horizons fully elapsed
    final r = calibrationFromHistory(buckets, now);
    expect(r.samples, greaterThan(0));
    expect(
        r.brier, lessThan(0.2)); // near-deterministic decline -> sharp, right
    expect(r.calibration!, greaterThan(0.8));
    expect(r.ece! + r.calibration!, closeTo(1.0, 1e-9));
    expect(r.spanDays, greaterThan(0));
  });

  test('reliability bins partition the samples', () {
    final buckets = _sawtooth();
    final now = buckets.last.start + 6 * 3600;
    final r = calibrationFromHistory(buckets, now);
    final counted = r.bins.fold<int>(0, (s, b) => s + b.count);
    expect(counted, r.samples);
    for (final b in r.bins) {
      expect(b.meanPredicted, inInclusiveRange(0, 1));
      expect(b.observedFrequency, inInclusiveRange(0, 1));
    }
  });

  test('the horizon must be elapsed: a too-recent now grades less', () {
    final buckets = _sawtooth();
    final full = calibrationFromHistory(buckets, buckets.last.start + 6 * 3600);
    final recent = calibrationFromHistory(buckets, buckets.first.start + 3600);
    expect(recent.samples, lessThan(full.samples));
  });

  test('calibrationAcross pools providers without merging their series', () {
    final a = _sawtooth(cycles: 4);
    final b = _sawtooth(cycles: 4);
    final now = _t0 + (4 * 12 + 6) * 3600;
    final pooled = calibrationAcross({'a': a, 'b': b}, now);
    final single = calibrationFromHistory(a, now);
    expect(pooled.samples, single.samples * 2);
  });

  test('the headline waits for enough evidence and names its exact score', () {
    final rich =
        calibrationFromHistory(_sawtooth(cycles: 6), _t0 + (6 * 12 + 6) * 3600);
    expect(rich.samples, greaterThan(0));
    expect(rich.headline, contains('calibration agreement'));
    expect(rich.headline, contains('${rich.samples} resolved forecasts'));
    expect(rich.headline, isNot(contains('% calibrated')));
    final thin = calibrationFromHistory(
      _sawtooth(cycles: 1),
      _t0 + (12 + 6) * 3600,
    );
    expect(thin.samples, lessThan(kMinCalibrationHeadlineSamples));
    expect(thin.headline, isNull);
    expect(thin.toJson(), containsPair('headline_ready', false));
    expect(
      thin.toJson(),
      containsPair(
        'minimum_headline_samples',
        kMinCalibrationHeadlineSamples,
      ),
    );
    expect(calibrationFromHistory(const [], _t0).headline, isNull);
  });

  group('self-tuning the burn lookback on local history', () {
    test('a thin history keeps the shipped default, never overfitting', () {
      final thin = _sawtooth(cycles: 1); // only a handful of predictions
      final t = tuneBurnLookback({'p': thin}, thin.last.start + 6 * 3600);
      expect(t.tuned, isFalse);
      expect(t.burnLookbackHours, kDefaultBurnLookbackHours);
      expect(t.samples, lessThan(40));
    });

    test('a rich history validates any fitted candidate on a later tail', () {
      final rich = _sawtooth(cycles: 15); // plenty of resolved predictions
      final now = rich.last.start + 6 * 3600;
      final t = tuneBurnLookback({'p': rich}, now);
      expect(t.samples, greaterThanOrEqualTo(40));
      expect(const [3, 6, 12, 24], contains(t.burnLookbackHours));
      expect(t.temporalValidation, isTrue);
      expect(t.fitSamples, greaterThanOrEqualTo(kMinCalibrationFitSamples));
      expect(
        t.validationSamples,
        greaterThanOrEqualTo(kMinCalibrationValidationSamples),
      );
      expect(t.brierTuned, lessThanOrEqualTo(t.brierAtDefault!));
      if (t.tuned) {
        expect(t.brierImprovement, greaterThan(0));
        expect(t.burnLookbackHours, isNot(kDefaultBurnLookbackHours));
      }
    });

    test('serializes with the improvement metric', () {
      final rich = _sawtooth(cycles: 15);
      final j =
          tuneBurnLookback({'p': rich}, rich.last.start + 6 * 3600).toJson();
      expect(j['burn_lookback_hours'], isA<int>());
      expect(j['tuned'], isA<bool>());
      expect(j.containsKey('samples'), isTrue);
      expect(j['fit_samples'], isA<int>());
      expect(j['validation_samples'], isA<int>());
      expect(j['temporal_validation'], isTrue);
    });
  });

  group('replay alignment and skill gating (#263)', () {
    test(
        'window resetting inside the horizon matches suggestRoute strand probability',
        () {
      // Three declining hours followed by a refill 1 hour later (inside 5h horizon).
      // Burn is noisy enough to give positive se, then refill jumps > 40 points.
      final buckets = [
        _bucket(_t0 + 0 * 3600, 72),
        _bucket(_t0 + 1 * 3600, 58),
        _bucket(_t0 + 2 * 3600, 52),
        _bucket(_t0 + 3 * 3600, 40),
        _bucket(_t0 + 4 * 3600, 100), // refill 1h after t0+3h
      ];
      final t = _t0 + 3 * 3600;
      final resetAt = _t0 + 4 * 3600;
      final burn = burnRateWithError(buckets.sublist(0, 4), t);
      final route = suggestRoute(
        [
          ProviderQuota(
            provider: 'claude',
            displayName: 'Claude',
            account: 'work',
            asOf: t,
            windows: [
              QuotaWindow(label: '5h', usedPercent: 60, resetsAt: resetAt),
            ],
          ),
        ],
        t,
        burnStatsByProvider: {'claude': burn},
      );
      final routeProb = route.ranked.single.strandProbability!;

      // Replay with horizon=5h grades t0+2h (reset in 2h) and t0+3h (reset in 1h).
      // Check the last sample (at t0+3h) by passing only a single gradable point:
      // 3 prior points (t0, t0+1, t0+2) have se only at index 2 (t0+2h).
      final singlePointBuckets = [
        _bucket(_t0 + 0 * 3600, 72),
        _bucket(_t0 + 1 * 3600, 58),
        _bucket(_t0 + 2 * 3600, 40),
        _bucket(_t0 + 3 * 3600, 100), // refill 1h after t0+2h
      ];
      final t2 = _t0 + 2 * 3600;
      final resetAt2 = _t0 + 3 * 3600;
      final burn2 = burnRateWithError(singlePointBuckets.sublist(0, 3), t2);
      final route2 = suggestRoute(
        [
          ProviderQuota(
            provider: 'claude',
            displayName: 'Claude',
            account: 'work',
            asOf: t2,
            windows: [
              QuotaWindow(label: '5h', usedPercent: 60, resetsAt: resetAt2),
            ],
          ),
        ],
        t2,
        burnStatsByProvider: {'claude': burn2},
      );
      final report = calibrationFromHistory(
        singlePointBuckets,
        _t0 + 10 * 3600,
        horizonHours: 5,
      );
      expect(report.samples, 1);
      expect(
        report.bins.single.meanPredicted,
        closeTo(route2.ranked.single.strandProbability!, 1e-9),
      );
      expect(routeProb, lessThan(0.5));
    });

    test('hour that reaches 0 and refills inside the same hour resolves as 1',
        () {
      final refillHour = HeadroomBucket(start: _t0 + 3 * 3600);
      for (final h in const [20.0, 10.0, 5.0, 0.0, 0.0, 0.0]) {
        refillHour.add(h);
      }
      for (var i = 0; i < 6; i++) {
        refillHour.add(100.0);
      }
      expect(refillHour.mean, greaterThan(50));
      expect(refillHour.min, 0.0);
      expect(refillHour.exhausted, 3);

      final buckets = [
        _bucket(_t0 + 0 * 3600, 80),
        _bucket(_t0 + 1 * 3600, 50),
        _bucket(_t0 + 2 * 3600, 10),
        refillHour,
      ];
      final report = calibrationFromHistory(
        buckets,
        _t0 + 10 * 3600,
        horizonHours: 5,
      );
      expect(report.samples, 1);
      expect(report.events, 1);
      expect(report.baseRate, 1.0);
    });

    test('zero-event or negative-skill history withholds the headline', () {
      // 25 repeating 4h windows that decline 90 -> 45 and refill to 90:
      // never hits 0, so events == 0 even with >= 40 resolved forecasts.
      final buckets = <HeadroomBucket>[];
      var h = 0;
      for (var c = 0; c < 30; c++) {
        for (final v in const [90.0, 75.0, 60.0, 45.0]) {
          buckets.add(_bucket(_t0 + h * 3600, v));
          h++;
        }
      }
      final report = calibrationFromHistory(
        buckets,
        _t0 + (h + 10) * 3600,
        horizonHours: 5,
      );
      expect(
          report.samples, greaterThanOrEqualTo(kMinCalibrationHeadlineSamples));
      expect(report.events, 0);
      expect(report.baseRate, 0.0);
      expect(report.brierSkill, isNull);
      expect(report.headlineReady, isFalse);
      expect(report.headline, isNull);
      final json = report.toJson();
      expect(json['headline_ready'], isFalse);
      expect(json['events'], 0);
      expect(json['base_rate'], 0.0);
      expect(json.containsKey('brier_skill'), isFalse);
    });
  });

  group('process noise uncertainty (#264)', () {
    double nextGauss(math.Random rng) {
      final u1 = math.max(1e-12, rng.nextDouble());
      final u2 = rng.nextDouble();
      return math.sqrt(-2.0 * math.log(u1)) * math.cos(2.0 * math.pi * u2);
    }

    test('white-noise residuals add only the expected diffusion term', () {
      const se = 1.5;
      const sd = 4.0;
      const tHours = 3.0;
      final expectedSpread =
          math.sqrt(se * se * tHours * tHours + sd * sd * tHours);
      final withProc = riskAdjustedHeadroom(
        80,
        5,
        se,
        tHours,
        1.0,
        processSd: sd,
      );
      expect(withProc, closeTo(80 - 5 * tHours - expectedSpread, 1e-9));

      final strandWith = strandProbability(
        30,
        10,
        se,
        _t0 + (tHours * 3600).round(),
        _t0,
        processSd: sd,
      )!;
      final strandWithout = strandProbability(
        30,
        10,
        se,
        _t0 + (tHours * 3600).round(),
        _t0,
      )!;
      // At mean spend == headroom (10*3 == 30), symmetric CDF is 0.5 either way;
      // below mean spend (headroom 40), wider spread yields a larger tail prob.
      expect(strandWith, closeTo(0.5, 1e-6));
      expect(strandWithout, closeTo(0.5, 1e-6));
      final tailWith = strandProbability(
        40,
        10,
        se,
        _t0 + (tHours * 3600).round(),
        _t0,
        processSd: sd,
      )!;
      final tailWithout = strandProbability(
        40,
        10,
        se,
        _t0 + (tHours * 3600).round(),
        _t0,
      )!;
      expect(tailWith, greaterThan(tailWithout));
    });

    test(
        'random-walk reported spread at T=1h is within 20% of realized spend sd',
        () {
      final rng = math.Random(42);
      const trials = 2000;
      const drift = 10.0;
      const incSd = 4.0;
      var spreadSum = 0.0;
      final realizedErrors = <double>[];
      for (var trial = 0; trial < trials; trial++) {
        final buckets = <HeadroomBucket>[];
        var h = 100.0;
        for (var i = 0; i < 6; i++) {
          buckets.add(_bucket(_t0 + i * 3600, h));
          h -= drift + incSd * nextGauss(rng);
        }
        final stat = burnRateWithError(buckets, _t0 + 5 * 3600);
        final se = stat.sePerHour!;
        final sD = stat.processSdPerHour!;
        spreadSum += math.sqrt(se * se + sD * sD);
        // Realized next-hour spend minus predicted burn.
        final nextDrop = drift + incSd * nextGauss(rng);
        realizedErrors.add(nextDrop - stat.perHour!);
      }
      final meanReported = spreadSum / trials;
      final errMean =
          realizedErrors.reduce((a, b) => a + b) / realizedErrors.length;
      final errVar = realizedErrors
              .map((e) => (e - errMean) * (e - errMean))
              .reduce((a, b) => a + b) /
          (realizedErrors.length - 1);
      final realizedSd = math.sqrt(errVar);
      expect(
        (meanReported - realizedSd).abs() / realizedSd,
        lessThan(0.20),
        reason: 'reported=$meanReported vs realizedSd=$realizedSd',
      );
    });

    test('riskZ=0 produces identical suggestions and dscore/dz <= 0 holds', () {
      final provider = ProviderQuota(
        provider: 'claude',
        displayName: 'Claude',
        account: 'work',
        asOf: _t0,
        windows: [
          QuotaWindow(label: '5h', usedPercent: 20, resetsAt: _t0 + 7200)
        ],
      );
      const stats = {
        'claude': BurnStat(
          perHour: 10,
          sePerHour: 1.0,
          processSdPerHour: 4.0,
          samples: 6,
        ),
      };
      final z0With = suggestRoute(
        [provider],
        _t0,
        burnStatsByProvider: stats,
        riskZ: 0,
        includeProcessNoise: true,
      );
      final z0Without = suggestRoute(
        [provider],
        _t0,
        burnStatsByProvider: stats,
        riskZ: 0,
        includeProcessNoise: false,
      );
      expect(
        z0With.ranked.single.effectiveHeadroom,
        z0Without.ranked.single.effectiveHeadroom,
      );
      expect(
        z0With.ranked.single.routingScore,
        z0Without.ranked.single.routingScore,
      );

      double? prevScore;
      for (final z in const [0.0, 0.5, 1.0, 1.28, 2.0]) {
        final s = suggestRoute(
          [provider],
          _t0,
          burnStatsByProvider: stats,
          riskZ: z,
          includeProcessNoise: true,
        ).ranked.single.routingScore!;
        if (prevScore != null) {
          expect(s, lessThanOrEqualTo(prevScore));
        }
        prevScore = s;
      }
    });

    test(
        'held-out Brier improves with process noise on stochastic session fixture',
        () {
      List<HeadroomBucket> simSession(int seed, int days) {
        final rng = math.Random(seed);
        final buckets = <int, HeadroomBucket>{};
        var inSession = false;
        var remain = -math.log(math.max(1e-9, rng.nextDouble())) * 120.0;
        var headroom = 100.0;
        var winStart = 0;
        for (var m = 0; m < days * 24 * 60; m += 5) {
          if (m - winStart >= 300) {
            winStart = m;
            headroom = 100.0;
          }
          remain -= 5.0;
          while (remain <= 0) {
            inSession = !inSession;
            remain += -math.log(math.max(1e-9, rng.nextDouble())) *
                (inSession ? 90.0 : 120.0);
          }
          if (inSession && headroom > 0) {
            final l = math.exp(-45.0 / 12.0);
            var k = 0;
            var p = 1.0;
            do {
              k++;
              p *= rng.nextDouble();
            } while (p > l);
            for (var r = 0; r < k - 1; r++) {
              final cost =
                  math.exp(math.log(0.6) - 0.32 + 0.8 * nextGauss(rng));
              headroom = (headroom - cost).clamp(0.0, 100.0);
            }
          }
          final bs = bucketStart(_t0 + m * 60);
          (buckets[bs] ??= HeadroomBucket(start: bs)).add(headroom);
        }
        return buckets.values.toList()
          ..sort((a, b) => a.start.compareTo(b.start));
      }

      final byUser = {
        for (var u = 0; u < 4; u++) 'u$u': simSession(200 + u, 40),
      };
      final first = byUser['u0']!.first.start;
      final last = byUser['u0']!.last.start;
      final cutoff = first + ((last - first) * 0.75).round();
      final heldOut = {
        for (final e in byUser.entries)
          e.key: e.value.where((b) => b.start >= cutoff).toList(),
      };
      final now = last + 6 * 3600;
      final olsOnly =
          calibrationAcross(heldOut, now, includeProcessNoise: false);
      final withProcess =
          calibrationAcross(heldOut, now, includeProcessNoise: true);
      expect(withProcess.brier!, lessThan(olsOnly.brier!));
      expect(kDefaultIncludeProcessNoise, isTrue);
    });
  });

  group('long-horizon reset grading and shadow week-hour profile (#297)', () {
    test(
        'strandProbabilityFromExpectedBurn matches strandProbability when rates equal slope',
        () {
      final profile = WeekHourConsumptionProfile(); // empty -> recovers slope
      const headroom = 45.0;
      const slope = 6.5;
      const se = 1.2;
      const sd = 2.0;
      const resetAt = _t0 + 36 * 3600;
      final expectedBurn = profile.projectedBurn(
        _t0,
        resetAt,
        fallbackSlope: slope,
      );
      final fromProfile = strandProbabilityFromExpectedBurn(
        headroom,
        expectedBurn,
        se,
        resetAt,
        _t0,
        processSd: sd,
      );
      final fromShipped = strandProbability(
        headroom,
        slope,
        se,
        resetAt,
        _t0,
        processSd: sd,
      );
      expect(fromProfile, closeTo(fromShipped!, 1e-12));
    });

    test(
        'single weekly exhaustion cannot satisfy episode gate despite >40 hourly origins',
        () {
      // One 168h weekly cycle that burns steadily to exhaustion: yields >40
      // overlapping hourly origins in over_48h, but only 1 distinct episode.
      final buckets = <HeadroomBucket>[];
      for (var h = 0; h < 168; h++) {
        final free = (100.0 - h * 0.7).clamp(0.0, 100.0);
        buckets.add(_bucket(_t0 + h * 3600, free));
      }
      // Refill at hour 168 terminates the single episode.
      buckets.add(_bucket(_t0 + 168 * 3600, 100.0));
      // Add an open tail with no refill to check openTailCensored tracking.
      buckets.add(_bucket(_t0 + 169 * 3600, 95.0));

      final report = horizonCalibrationAcross(
        {'weekly_provider': buckets},
        _t0 + 170 * 3600,
      );
      final over48 = report.horizonBuckets
          .firstWhere((b) => b.kind == HorizonBucketKind.over48h);
      expect(
          over48.samples, greaterThanOrEqualTo(kMinCalibrationHeadlineSamples));
      expect(
          over48.events, greaterThanOrEqualTo(kMinCalibrationHeadlineEvents));
      expect(over48.distinctEpisodes, 1);
      expect(over48.distinctExhaustedEpisodes, 1);
      expect(over48.meetsGate, isFalse);
      expect(report.openTailCensored, greaterThan(0));
    });

    test(
        'weekly-rhythm workload grades all horizon buckets and evaluates causal shadow profile',
        () {
      // Simulate 10 weekly cycles (10 * 168h = 70 days): heavy Monday/Tuesday
      // burn followed by quiet midweek/weekend, alternating between heavy weeks
      // (exhausting) and moderate weeks (surviving) so baseRate is non-trivial.
      final buckets = <HeadroomBucket>[];
      const baseMonday = 1700438400; // 2023-11-20 00:00 UTC (Monday)
      for (var week = 0; week < 10; week++) {
        var free = 100.0;
        final heavyWeek = week.isOdd;
        for (var h = 0; h < 168; h++) {
          buckets.add(_bucket(baseMonday + (week * 168 + h) * 3600, free));
          final day = h ~/ 24;
          final hour = h % 24;
          final isWorkHour = day < 2 && hour >= 9 && hour < 17;
          final burn =
              isWorkHour ? (heavyWeek ? 7.0 : 4.2) : (day >= 5 ? 0.05 : 0.25);
          free = (free - burn).clamp(0.0, 100.0);
        }
      }
      final endEpoch = baseMonday + 10 * 168 * 3600;
      buckets.add(_bucket(endEpoch, 100.0)); // close final week

      final report = horizonCalibrationAcross(
        {'weekly': buckets},
        endEpoch + 3600,
      );
      expect(report.accountsWithThreeWeeks, 1);
      expect(report.totalAccounts, 1);
      expect(report.totalSamples, greaterThan(200));

      final over48 = report.horizonBuckets
          .firstWhere((b) => b.kind == HorizonBucketKind.over48h);
      expect(over48.distinctEpisodes, greaterThanOrEqualTo(5));
      expect(over48.brier, isNotNull);

      final shadow48 = report.shadowProfileComparison
          .firstWhere((s) => s.kind == HorizonBucketKind.over48h);
      expect(shadow48.pairedSamples, over48.samples);
      expect(shadow48.shippedBrier, isNotNull);
      expect(shadow48.profileBrier, isNotNull);
      expect(shadow48.profileBrier!, lessThan(shadow48.shippedBrier!));
      expect(report.next24hBenchmark.samples, greaterThan(0));
      expect(report.next24hBenchmark.seasonalNaiveBeatsSlope, isTrue);

      final json = report.toJson();
      expect(json['horizon_buckets'], hasLength(4));
      expect(json['shadow_profile_comparison'], hasLength(4));
      expect(json['next_24h_benchmark'], isA<Map<String, dynamic>>());
    });
  });
}
