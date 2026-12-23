import 'dart:convert';

import 'package:quotabot_collector/insights.dart';
import 'package:test/test.dart';

void main() {
  group('contribution calendar legend', () {
    ContributionDay day(double meanFree, int samples, int spentSamples) =>
        ContributionDay(
          dayStart: 0,
          samples: samples,
          meanFreePercent: meanFree,
          spentSamples: spentSamples,
        );

    test('every glyph a day can emit has exactly one legend entry', () {
      // Cover each branch of ContributionDay.marker so the legend can never
      // drift from the glyphs a surface actually prints.
      final emitted = {
        day(90, 4, 0).marker, // . light
        day(65, 4, 0).marker, // + moderate
        day(40, 4, 0).marker, // * moderate-high
        day(10, 4, 0).marker, // # heavy
        day(50, 4, 2).marker, // ! mixed
        day(0, 4, 4).marker, // x spent
      };
      final legendGlyphs = kContributionCalendarLegend.map((e) => e.$1).toSet();
      expect(emitted, equals(legendGlyphs));
      expect(kContributionCalendarLegend.length, legendGlyphs.length,
          reason: 'no duplicate glyphs in the legend');
    });
  });

  group('HeadroomBucket', () {
    test('add accumulates mean, extremes, and exhausted count', () {
      final b = HeadroomBucket(start: 0);
      for (final h in [100.0, 50.0, 0.0]) {
        b.add(h);
      }
      expect(b.count, 3);
      expect(b.mean, closeTo(50, 0.001));
      expect(b.min, 0);
      expect(b.max, 100);
      expect(b.exhausted, 1); // only the 0.0 sample is spent
    });

    test('counts rounded-one-percent headroom as exhausted', () {
      final b = HeadroomBucket(start: 0)..add(1.4);

      expect(b.exhausted, 1);
    });

    test('stddev is zero for identical samples and positive otherwise', () {
      final flat = HeadroomBucket(start: 0)
        ..add(40)
        ..add(40);
      expect(flat.stddev, closeTo(0, 0.001));
      final spread = HeadroomBucket(start: 0)
        ..add(0)
        ..add(100);
      expect(spread.stddev, closeTo(50, 0.001));
    });

    test('round-trips through json', () {
      final b = HeadroomBucket(start: 3600)
        ..add(80)
        ..add(20);
      final back = HeadroomBucket.fromJson(b.toJson());
      expect(back.start, 3600);
      expect(back.count, 2);
      expect(back.mean, closeTo(50, 0.001));
      expect(back.max, 80);
    });

    test('fromJson normalizes a wrong-length histogram to kHistBins', () {
      // A short array (a corrupt file or a future change to kHistBins) must not
      // make add() index out of range or silently keep the wrong length.
      final short = HeadroomBucket.fromJson({
        's': 3600,
        'n': 1,
        'sum': 50.0,
        'sq': 2500.0,
        'h': [1, 2],
      });
      expect(short.hist.length, kHistBins);
      expect(short.hist.take(2), [1, 2]);
      expect(() => short.add(95), returnsNormally);

      final long = HeadroomBucket.fromJson({
        's': 3600,
        'h': List<int>.filled(kHistBins + 5, 1),
      });
      expect(long.hist.length, kHistBins);
    });

    test('fromJson sanitizes non-finite and negative fields from a bad file',
        () {
      // A corrupt or hostile cache file: 1e400 decodes to Infinity, which would
      // otherwise make the mean Infinity and throw when the analytics are later
      // serialized, or throw directly in .toInt().
      final b = HeadroomBucket.fromJson({
        's': 3600,
        'n': double.infinity,
        'sum': double.infinity,
        'sq': double.nan,
        'min': double.nan,
        'max': double.infinity,
        'x': -5,
        'h': [double.infinity, -3, 4],
      });
      expect(b.mean.isFinite, isTrue);
      expect(b.stddev.isFinite, isTrue);
      expect(b.count, 0);
      expect(b.exhausted, 0);
      expect(b.hist.length, kHistBins);
      expect(b.hist.take(3), [0, 0, 4]);
      // The whole analytics path must be JSON-encodable, not just this bucket.
      expect(
        () => jsonEncode(Insights.from([b], 7200).toJson()),
        returnsNormally,
      );

      // A non-empty bucket missing min/max must still encode as finite JSON.
      final partial = HeadroomBucket.fromJson({
        's': 3600,
        'n': 2,
        'sum': 120,
        'sq': 7200,
      });
      expect(partial.min.isFinite, isTrue);
      expect(partial.max.isFinite, isTrue);
      expect(() => jsonEncode(partial.toJson()), returnsNormally);

      // Hours rounding across a 60m boundary formats as whole hours, not 1h60m.
      final pace = computePace(
        headroom: 20,
        resetsAt: 1000 + 3600 * 10,
        burnPerHour: 20 / 8.001, // early exhaust = 1.999h -> 2h
        now: 1000,
      );
      expect(pace, isNotNull);
      expect(pace!.verdict, isNot(contains('h60m')));
      expect(pace.verdict, contains('~2h'));
    });
  });

  group('mergeBuckets', () {
    test('sums counts and histograms', () {
      final a = HeadroomBucket(start: 0)..add(90);
      final b = HeadroomBucket(start: 3600)..add(10);
      final m = mergeBuckets([a, b]);
      expect(m.count, 2);
      expect(m.min, 10);
      expect(m.max, 90);
      expect(m.start, 0); // earliest
    });

    test('empty input yields a zero-count aggregate', () {
      expect(mergeBuckets(const []).count, 0);
    });
  });

  group('percentile', () {
    test('median of a uniform 0..100 spread is near 50', () {
      final b = HeadroomBucket(start: 0);
      for (var h = 0; h <= 100; h += 5) {
        b.add(h.toDouble());
      }
      expect(percentile(b, 50), closeTo(50, 7));
      expect(percentile(b, 10), lessThan(percentile(b, 90)!));
    });

    test('is null with no samples', () {
      expect(percentile(HeadroomBucket(start: 0), 50), isNull);
    });
  });

  group('trend', () {
    test('detects a steady decline with high confidence', () {
      final series = [
        (day: 0, mean: 100.0),
        (day: 86400, mean: 90.0),
        (day: 172800, mean: 80.0),
        (day: 259200, mean: 70.0),
      ];
      final t = trend(series)!;
      expect(t.slopePerDay, closeTo(-10, 0.001));
      expect(t.r2, closeTo(1, 0.001));
    });

    test('is null with fewer than two days', () {
      expect(trend([(day: 0, mean: 50.0)]), isNull);
    });
  });

  group('currentDayStreaks', () {
    test('counts usable days through the latest contiguous sampled day', () {
      final buckets = [
        HeadroomBucket(start: 0)..add(0),
        HeadroomBucket(start: 86400)..add(80),
        HeadroomBucket(start: 2 * 86400)..add(60),
        HeadroomBucket(start: 2 * 86400 + 3600)..add(50),
      ];
      final streaks = currentDayStreaks(buckets);
      expect(streaks.sampledDays, 3);
      expect(streaks.usableDays, 2);
      expect(streaks.spentDays, 0);
    });

    test('counts spent days and stops both streaks on gaps or mixed days', () {
      final mixed = currentDayStreaks([
        HeadroomBucket(start: 0)..add(80),
        HeadroomBucket(start: 2 * 86400)
          ..add(0)
          ..add(40),
      ]);
      expect(mixed.sampledDays, 2);
      expect(mixed.usableDays, 0);
      expect(mixed.spentDays, 0);

      final spent = currentDayStreaks([
        HeadroomBucket(start: 0)..add(90),
        HeadroomBucket(start: 86400)..add(0),
        HeadroomBucket(start: 2 * 86400)..add(0),
      ]);
      expect(spent.usableDays, 0);
      expect(spent.spentDays, 2);
    });
  });

  group('hourOfDayProfile', () {
    test('buckets headroom by local hour', () {
      // Two samples in hour 0 (low) and hour 12 (high), UTC.
      final buckets = [
        HeadroomBucket(start: 0)..add(10),
        HeadroomBucket(start: 12 * 3600)..add(90),
      ];
      final p = hourOfDayProfile(buckets);
      expect(p[0], closeTo(10, 0.001));
      expect(p[12], closeTo(90, 0.001));
      expect(p[5], isNull);
    });
  });

  group('burnRatePerHour', () {
    test('positive when headroom is falling', () {
      final now = 10 * 3600;
      final buckets = [
        for (var i = 0; i < 6; i++)
          HeadroomBucket(start: (4 + i) * 3600)..add(100.0 - i * 5),
      ];
      final burn = burnRatePerHour(buckets, now);
      expect(burn, isNotNull);
      expect(burn, closeTo(5, 0.001)); // 5% per hour
    });

    test('null with too little recent data', () {
      expect(
        burnRatePerHour([HeadroomBucket(start: 0)..add(50)], 3600),
        isNull,
      );
    });

    test('non-positive when headroom recovers', () {
      // A provider whose reported usage drops without a reset (Grok can revise
      // its shared weekly pool percent downward mid-window) reads as rising
      // headroom. Burn must be treated as recovery, never as consumption, so
      // it cannot fabricate a strand risk from a usage decrease.
      final now = 10 * 3600;
      final buckets = [
        for (var i = 0; i < 6; i++)
          HeadroomBucket(start: (4 + i) * 3600)..add(0.0 + i * 5),
      ];
      final burn = burnRatePerHour(buckets, now);
      expect(burn, isNotNull);
      expect(burn, lessThanOrEqualTo(0));
    });

    test('a mid-window reset does not read as recovery (reset-aware)', () {
      // Headroom declines, a reset refills it (a large single-step jump up),
      // then it declines again. Burn must reflect the current draw-down run
      // (100 -> 60 over 2h = 20%/h consuming), not average across the refill
      // into a spurious near-zero or negative "recovering" reading.
      final now = 10 * 3600;
      final buckets = [
        HeadroomBucket(start: 4 * 3600)..add(60),
        HeadroomBucket(start: 5 * 3600)..add(40),
        HeadroomBucket(start: 6 * 3600)..add(20),
        HeadroomBucket(start: 7 * 3600)..add(100), // reset refill (+80)
        HeadroomBucket(start: 8 * 3600)..add(80),
        HeadroomBucket(start: 9 * 3600)..add(60),
      ];
      final burn = burnRatePerHour(buckets, now); // 6h lookback covers all
      expect(burn, isNotNull);
      expect(burn, closeTo(20, 0.001));
    });
  });

  group('computePace', () {
    test('warns when on track to exhaust before reset', () {
      final now = 0;
      final pace = computePace(
        headroom: 20,
        resetsAt: 5 * 3600,
        burnPerHour: 10,
        now: now,
      );
      expect(pace, isNotNull);
      expect(pace!.hoursEarlyExhaust, isNotNull); // runway 2h < 5h to reset
      expect(pace.verdict, contains('run dry'));
    });

    test('reports projected waste when pace is under budget', () {
      final now = 0;
      final pace = computePace(
        headroom: 90,
        resetsAt: 10 * 3600,
        burnPerHour: 2,
        now: now,
      );
      // used 10 + 2*10 = 30 projected -> 70 wasted
      expect(pace!.projectedUsedAtReset, closeTo(30, 0.001));
      expect(pace.wastedAtReset, closeTo(70, 0.001));
      expect(pace.verdict, contains('expire unused'));
    });

    test('reports steady when not drawing down', () {
      final pace = computePace(
        headroom: 80,
        resetsAt: 3600,
        burnPerHour: 0.05,
        now: 0,
      );
      expect(pace!.burnPerHour, 0);
      expect(pace.verdict, contains('steady'));
    });

    test('is null without a burn estimate', () {
      expect(
        computePace(headroom: 50, resetsAt: 100, burnPerHour: null, now: 0),
        isNull,
      );
    });
  });

  group('portfolioInsight', () {
    Insights insightsWithPeak(double peakUsed, int spanDays) {
      // p10 free = 100 - peakUsed; build a bucket series that yields it.
      final freeP10 = 100 - peakUsed;
      final buckets = <HeadroomBucket>[];
      for (var d = 0; d < spanDays; d++) {
        buckets.add(HeadroomBucket(start: d * 86400)..add(freeP10));
      }
      return Insights.from(buckets, spanDays * 86400);
    }

    test('ranks heaviest first and flags an underused provider', () {
      final p = portfolioInsight({
        'claude': insightsWithPeak(85, 30), // heavily used
        'grok': insightsWithPeak(12, 30), // barely used, long span
        'codex': insightsWithPeak(50, 30),
      });
      expect(p.mostUsed!.provider, 'claude');
      expect(p.leastUsed!.provider, 'grok');
      expect(p.underused.map((u) => u.provider), contains('grok'));
      expect(p.underused.map((u) => u.provider), isNot(contains('codex')));
    });

    test('does not flag a barely-used but brand-new account', () {
      final p = portfolioInsight({
        'grok': insightsWithPeak(5, 2), // low use but only 2 days of history
      });
      expect(p.underused, isEmpty);
    });

    test('is empty without data', () {
      expect(portfolioInsight({}).ranked, isEmpty);
      expect(portfolioInsight({}).mostUsed, isNull);
    });
  });

  group('tierFitAnalysis', () {
    List<HeadroomBucket> buildWindows({
      required int count,
      required int hoursPerWindow,
      required double peakUsed,
      double startHeadroom = 100,
      int samplesPerHour = 1,
    }) {
      final out = <HeadroomBucket>[];
      var hour = 0;
      final totalSteps = hoursPerWindow * samplesPerHour;
      for (var w = 0; w < count; w++) {
        for (var h = 0; h < hoursPerWindow; h++) {
          final bucket = HeadroomBucket(start: hour * 3600);
          for (var s = 0; s < samplesPerHour; s++) {
            final step = h * samplesPerHour + s;
            final frac = totalSteps <= 1 ? 1.0 : step / (totalSteps - 1);
            final headroom =
                (startHeadroom - peakUsed * frac).clamp(0.0, 100.0);
            bucket.add(headroom);
          }
          out.add(bucket);
          hour++;
        }
      }
      return out;
    }

    test('recommends the cheapest explicit plan certified under breach risk',
        () {
      // 65 five-hour windows climbing from 0% to 48% used (100% -> 52% free),
      // so every window refill jump exceeds kResetRefillJumpPercent (41.2 > 40)
      // while staying under the 50% Lite cap.
      final buckets = buildWindows(
        count: 65,
        hoursPerWindow: 5,
        peakUsed: 48,
        samplesPerHour: 3,
      );

      final fit = tierFitAnalysis(
        buckets,
        const [
          TierPlanOption(
            name: 'Starter',
            capPercentOfCurrent: 30,
            monthlyPrice: 5,
          ),
          TierPlanOption(
            name: 'Lite',
            capPercentOfCurrent: 50,
            monthlyPrice: 10,
          ),
          TierPlanOption(
            name: 'Current',
            capPercentOfCurrent: 100,
            monthlyPrice: 20,
          ),
        ],
        currentMonthlyPrice: 20,
        maxBreachProbability: 0.05,
      );

      expect(fit.windows, 65);
      expect(fit.sampleCount, 65 * 5 * 3);
      expect(fit.recommended?.name, 'Lite');
      expect(fit.recommended?.breachProbability, 0.0);
      expect(fit.recommended?.breachUpperBound, lessThanOrEqualTo(0.05));
      expect(fit.recommended?.monthlyDelta, -10);
      expect(fit.toJson()['windows'], 65);
      expect(
        (fit.recommended!.toJson())['breach_upper_bound'],
        lessThanOrEqualTo(0.05),
      );
      final starter =
          fit.options.firstWhere((option) => option.name == 'Starter');
      expect(starter.breachProbability, 1.0);
      expect(starter.meetsRiskTolerance, isFalse);
    });

    test(
        '30d 5h 0-to-60% climb recommends no plan below 60% and reports breach 1.0',
        () {
      // 30 days = 144 five-hour windows, sampled every 5 minutes (12/hour).
      final buckets = buildWindows(
        count: 144,
        hoursPerWindow: 5,
        peakUsed: 60,
        samplesPerHour: 12,
      );
      final fit = tierFitAnalysis(
        buckets,
        const [
          TierPlanOption(name: 'cap20', capPercentOfCurrent: 20),
          TierPlanOption(name: 'cap50', capPercentOfCurrent: 50),
          TierPlanOption(name: 'cap57', capPercentOfCurrent: 57),
          TierPlanOption(name: 'cap100', capPercentOfCurrent: 100),
        ],
        maxBreachProbability: 0.05,
      );

      expect(fit.windows, 144);
      expect(fit.recommended?.name, 'cap100');
      for (final name in const ['cap20', 'cap50', 'cap57']) {
        final opt = fit.options.firstWhere((o) => o.name == name);
        expect(opt.breachProbability, closeTo(1.0, 1e-9), reason: name);
        expect(opt.meetsRiskTolerance, isFalse, reason: name);
      }
    });

    test('13 clean weekly windows report insufficient windows at 5% tolerance',
        () {
      final buckets = buildWindows(
        count: 13,
        hoursPerWindow: 168,
        peakUsed: 45,
      );
      final fit = tierFitAnalysis(
        buckets,
        const [
          TierPlanOption(name: 'Lite', capPercentOfCurrent: 50),
          TierPlanOption(name: 'Current', capPercentOfCurrent: 100),
        ],
        maxBreachProbability: 0.05,
      );

      expect(fit.windows, 13);
      expect(fit.recommended, isNull);
      expect(fit.insufficientWindows, isTrue);
      expect(fit.toJson()['insufficient_windows'], isTrue);
      final lite = fit.options.firstWhere((o) => o.name == 'Lite');
      expect(lite.breachProbability, 0.0);
      expect(lite.breachUpperBound, closeTo(0.2058, 0.001));
      expect(lite.meetsRiskTolerance, isFalse);
    });

    test('over 400 five-hour windows recommends normally', () {
      final buckets = buildWindows(
        count: 420,
        hoursPerWindow: 5,
        peakUsed: 45,
      );
      final fit = tierFitAnalysis(
        buckets,
        const [
          TierPlanOption(name: 'Starter', capPercentOfCurrent: 30),
          TierPlanOption(name: 'Lite', capPercentOfCurrent: 50),
          TierPlanOption(name: 'Current', capPercentOfCurrent: 100),
        ],
        maxBreachProbability: 0.05,
      );

      expect(fit.windows, 420);
      expect(fit.insufficientWindows, isFalse);
      expect(fit.recommended?.name, 'Lite');
      expect(fit.recommended?.breachUpperBound, lessThan(0.01));
    });

    test('windows hitting current cap censor larger candidate plans', () {
      final buckets = buildWindows(
        count: 80,
        hoursPerWindow: 5,
        peakUsed: 100,
      );
      final fit = tierFitAnalysis(
        buckets,
        const [
          TierPlanOption(name: 'Current', capPercentOfCurrent: 100),
          TierPlanOption(name: 'Double', capPercentOfCurrent: 200),
        ],
        maxBreachProbability: 0.05,
      );

      final dbl = fit.options.firstWhere((o) => o.name == 'Double');
      expect(dbl.censored, isTrue);
      expect(dbl.meetsRiskTolerance, isFalse);
      expect(dbl.breachUpperBound, isNull);
      expect(dbl.toJson()['censored'], isTrue);
      expect(fit.recommended?.name, isNot('Double'));
    });

    test('clopperPearsonUpperBound matches exact one-sided 95% values', () {
      expect(clopperPearsonUpperBound(0, 13), closeTo(0.2058, 0.001));
      expect(clopperPearsonUpperBound(0, 58), greaterThan(0.05));
      expect(clopperPearsonUpperBound(0, 59), lessThanOrEqualTo(0.05));
      expect(clopperPearsonUpperBound(10, 400), closeTo(0.0417, 0.002));
      expect(clopperPearsonUpperBound(5, 5), 1.0);
      expect(clopperPearsonUpperBound(0, 0), isNull);
    });

    test('does not recommend a tier without history', () {
      final fit = tierFitAnalysis(
        const [],
        const [TierPlanOption(name: 'Lite', capPercentOfCurrent: 50)],
      );

      expect(fit.windows, 0);
      expect(fit.sampleCount, 0);
      expect(fit.recommended, isNull);
      expect(fit.options.single.meetsRiskTolerance, isFalse);
    });
  });

  group('weekHourHeatmap', () {
    test('places samples in the right weekday and hour cells', () {
      // 1970-01-01 00:00 UTC is a Thursday (row index 3), hour 0.
      final grid = weekHourHeatmap([
        HeadroomBucket(start: 0)..add(80), // Thu 00:00
        HeadroomBucket(start: 13 * 3600)..add(40), // Thu 13:00
      ]);
      expect(grid.length, 7);
      expect(grid[0].length, 24);
      expect(grid[3][0], closeTo(80, 0.001));
      expect(grid[3][13], closeTo(40, 0.001));
      expect(grid[3][5], isNull);
      expect(grid[0][0], isNull); // Monday untouched
    });

    test('smoothed heatmap wraps weekday and hour neighbors', () {
      // Sunday 23:00 and Monday 00:00 are adjacent on the local week/hour torus.
      final sunday23 = 3 * 86400 + 23 * 3600;
      final monday00 = 4 * 86400;
      final grid = smoothedWeekHourHeatmap([
        HeadroomBucket(start: sunday23)
          ..add(90)
          ..add(90),
        HeadroomBucket(start: monday00)
          ..add(70)
          ..add(70),
      ]);

      expect(grid[6][23], closeTo(85, 1));
      expect(grid[0][0], closeTo(75, 1));
      expect(grid[3][12], isNull);
    });

    test('weekday-hour windows carry beta-binomial usable-rate shrinkage', () {
      final thinSpent = HeadroomBucket(start: 0)
        ..add(0)
        ..add(100);
      final steadyA = HeadroomBucket(start: 3600)
        ..add(80)
        ..add(80)
        ..add(80)
        ..add(80);
      final steadyB = HeadroomBucket(start: 7200)
        ..add(70)
        ..add(70)
        ..add(70)
        ..add(70);

      final windows = weekHourWindows([thinSpent, steadyA, steadyB]);
      final thin = windows.firstWhere((window) => window.hour == 0);
      final steady = windows.firstWhere((window) => window.hour == 1);

      expect(thin.usableRate, 0.5);
      expect(thin.shrunkUsableRate, closeTo(0.767, 0.001));
      expect(steady.usableRate, 1);
      expect(steady.shrunkUsableRate, closeTo(0.95, 0.01));
      expect(thin.toJson()['shrunk_usable_rate'], isA<double>());
    });
  });

  group('shrinkInsightsReliability', () {
    test('pulls thin reliability rates toward the fleet rate', () {
      final shrunk = shrinkInsightsReliability(const {
        'thin': Insights(samples: 2, spanDays: 1, reliability: 0),
        'steady-a': Insights(samples: 20, spanDays: 10, reliability: 0.8),
        'steady-b': Insights(samples: 20, spanDays: 10, reliability: 0.9),
      });

      expect(shrunk['thin']!.reliability, greaterThan(0.5));
      expect(shrunk['thin']!.reliability, lessThan(0.6));
      expect(shrunk['steady-a']!.reliability, closeTo(0.802, 0.002));
      expect(shrunk['steady-a']!.samples, 20);
    });

    test('does not invent reliability without a rate or pool', () {
      final noPool = shrinkInsightsReliability(const {
        'a': Insights(samples: 2, spanDays: 1, reliability: 0),
        'b': Insights(samples: 20, spanDays: 10, reliability: 0.8),
      });
      expect(noPool['a']!.reliability, 0);

      final withNull = shrinkInsightsReliability(const {
        'none': Insights(samples: 1, spanDays: 1),
        'a': Insights(samples: 2, spanDays: 1, reliability: 0),
        'b': Insights(samples: 20, spanDays: 10, reliability: 0.8),
        'c': Insights(samples: 20, spanDays: 10, reliability: 0.9),
      });
      expect(withNull['none']!.reliability, isNull);
      expect(withNull['none']!.samples, 1);
    });
  });

  group('Insights.from', () {
    test('summarizes a multi-day declining series', () {
      final now = 4 * 86400;
      final buckets = <HeadroomBucket>[];
      for (var day = 0; day < 4; day++) {
        buckets.add(HeadroomBucket(start: day * 86400)..add(100.0 - day * 10));
      }
      final ins = Insights.from(buckets, now);
      expect(ins.samples, 4);
      expect(ins.sampledDays, 4);
      expect(ins.mean, closeTo(85, 0.001)); // (100+90+80+70)/4
      expect(ins.trendPerDay, lessThan(0)); // declining
      expect(ins.reliability, 1); // never spent
      expect(ins.usableDayStreak, 4);
      expect(ins.spentDayStreak, 0);
      expect(ins.spanDays, inInclusiveRange(4, 5));
      expect(ins.toJson()['sampled_days'], 4);
      expect(ins.toJson()['usable_day_streak'], 4);
    });

    test('reports zero samples for an empty series', () {
      final ins = Insights.from(const [], 1000);
      expect(ins.samples, 0);
      expect(ins.mean, isNull);
    });

    test('reliability drops when samples are spent', () {
      final b = HeadroomBucket(start: 0)
        ..add(0) // spent
        ..add(0) // spent
        ..add(100);
      final ins = Insights.from([b], 86400);
      expect(ins.reliability, closeTo(1 / 3, 0.001));
    });
  });

  group('WeekHourConsumptionProfile', () {
    test('empty cells reduce identically to the fallback slope', () {
      final profile = WeekHourConsumptionProfile();
      expect(
        profile.blendedHourlyRate(0, 12, fallbackSlope: 7.5),
        7.5,
      );
      expect(
        profile.projectedBurn(1000, 1000 + 5 * 3600 + 1800, fallbackSlope: 7.5),
        closeTo(7.5 * 5.5, 1e-12),
      );
      expect(
        profile.blendedHourlyRate(0, 12, fallbackSlope: null),
        isNull,
      );
    });

    test('skips refill jumps and large gaps while learning week-hour rates',
        () {
      // 1970-01-01 00:00 UTC is Thursday (day 3).
      final buckets = [
        HeadroomBucket(start: 0)..add(90),
        HeadroomBucket(start: 3600)..add(70), // Thu 00:xx drop = 20%/h
        HeadroomBucket(start: 7200)
          ..add(100), // refill (+30, under 40? no, try +50)
      ];
      // Verify > kResetRefillJumpPercent (+50) is skipped cleanly.
      final withRefill = [
        HeadroomBucket(start: 0)..add(90),
        HeadroomBucket(start: 3600)..add(40), // Thu 00:xx drop = 50%/h
        HeadroomBucket(start: 7200)..add(100), // +60 refill (> 40), skipped
        HeadroomBucket(start: 10800)..add(90), // Thu 02:xx drop = 10%/h
        HeadroomBucket(start: 50000)..add(10), // huge gap (> 6h), skipped
      ];
      final profile = WeekHourConsumptionProfile.fromBuckets(withRefill);
      expect(profile.cellCount(3, 0), 1);
      expect(profile.rawCellRate(3, 0), closeTo(50.0, 1e-9));
      expect(profile.cellCount(3, 1), 0); // refill excluded
      expect(profile.cellCount(3, 2), 1);
      expect(profile.rawCellRate(3, 2), closeTo(10.0, 1e-9));

      // Empty cell shrinks identically to fallback; populated cell shrinks by n/(n+prior).
      expect(profile.blendedHourlyRate(3, 1, fallbackSlope: 5.0), 5.0);
      expect(
        profile.blendedHourlyRate(3, 0, fallbackSlope: 5.0, priorWeeks: 3.0),
        closeTo((1 * 50.0 + 3 * 5.0) / 4.0, 1e-9),
      );
      expect(buckets.length, 3);
    });

    test('hasMinimumHistoryWeeks checks span of usable buckets', () {
      const threeWeeks = 3 * 7 * 86400;
      expect(
        hasMinimumHistoryWeeks([
          HeadroomBucket(start: 1000)..add(90),
          HeadroomBucket(start: 1000 + threeWeeks - 3600)..add(80),
        ]),
        isFalse,
      );
      expect(
        hasMinimumHistoryWeeks([
          HeadroomBucket(start: 1000)..add(90),
          HeadroomBucket(start: 1000 + threeWeeks)..add(80),
        ]),
        isTrue,
      );
    });
  });
}
