import 'dart:convert';
import 'dart:io';

import 'package:quotabot_collector/calibration.dart';
import 'package:quotabot_collector/insights.dart';
import 'package:test/test.dart';

const _day = 86400;
const _start = 20000 * _day;

void main() {
  final corpus = jsonDecode(
      File('test/fixtures/replay_corpus/v1_burn_histories.json')
          .readAsStringSync()) as Map;
  final profiles = corpus['profiles'] as Map;
  List<HeadroomBucket> history(List<String> days, {int offset = 0}) {
    final result = <HeadroomBucket>[];
    var t = _start + offset * _day;
    for (final name in days) {
      final values = profiles[name] as List;
      expect(values, hasLength(24));
      for (final value in values) {
        if (value != null) {
          result.add(HeadroomBucket(start: t)..add((value as num).toDouble()));
        }
        t += 3600;
      }
    }
    return result;
  }

  test('empty, duplicate, thin or open history cannot manufacture a score', () {
    expect(corpus['schema'], 'quotabot.burn_histories.v1');
    final three = history(List.filled(3, 'steady'));
    for (final buckets in [
      <HeadroomBucket>[],
      three,
      [...three, three.first]
    ]) {
      final report =
          rollingOriginBurnEvaluation({'p': buckets}, _start + 3 * _day - 1);
      expect(report['samples'], 0);
      expect(report['folds'], isEmpty);
      expect(report.containsKey('brier_improvement'), isFalse);
    }
    expect(
        rollingOriginBurnEvaluation({
          'p': [...three, ...three]
        }, _start + 3 * _day)['samples'],
        0);
  });

  test('daily embargo, paired loss and exact UTC origins across providers', () {
    final input = history(['steady', 'steady', 'steady', 'gap']);
    final report = rollingOriginBurnEvaluation({'a': input}, _start + 4 * _day);
    final folds = (report['folds'] as List).cast<Map<String, Object>>();
    expect(folds, hasLength(2));
    // Hours 2 through 18 have a slope with standard error and a complete
    // outcome inside this day. Missing hour 21 removes hours 16 through 18.
    expect(folds.first['origin'], _start + 2 * _day);
    expect(folds.first['fit_samples'], 34);
    expect(folds.first['samples'], 17);
    expect(folds.first['lookback_hours'], kDefaultBurnLookbackHours);
    expect(folds.last['samples'], 14);
    expect(report['samples'], 31);
    expect(report['brier_at_default'], 0.0);
    expect(report['brier_improvement'], 0.0);
    expect(report['improvement_block_se'], 0.0);
    final one = rollingOriginBurnEvaluation({'a': input}, _start + 3 * _day);
    expect(one.containsKey('improvement_block_se'), isFalse);
    expect(one['folds'], [folds.first]);
    final laterDuplicate = rollingOriginBurnEvaluation({
      'a': [...input, input.last],
    }, _start + 4 * _day);
    expect((laterDuplicate['folds'] as List).first, folds.first);
  });

  test(
      'later observations cannot change an earlier fold or its selected lookback',
      () {
    final training = List.filled(3, 'accelerating');
    final input = history([...training, 'pause', 'steady']);
    final late = history(['gap'], offset: 4);
    final now = _start + 5 * _day;
    final report =
        rollingOriginBurnEvaluation({'early': input, 'late': late}, now);
    final folds = (report['folds'] as List).cast<Map<String, Object>>();
    final changed = rollingOriginBurnEvaluation({
      'early': history([...training, 'accelerating', 'pause']),
    }, now);
    final alternate = (changed['folds'] as List).cast<Map<String, Object>>();
    expect(folds.first, alternate.first);
    expect(folds[1]['lookback_hours'], alternate[1]['lookback_hours']);
    expect(folds[1]['lookback_hours'], isNot(kDefaultBurnLookbackHours));
    expect(folds[1]['brier_selected'], isNot(alternate[1]['brier_selected']));
    expect(
        report,
        rollingOriginBurnEvaluation({
          'late': late,
          'early': input.reversed.toList(),
        }, now));
    var weighted = 0.0;
    for (final fold in folds) {
      weighted += (fold['samples'] as int) *
          ((fold['brier_at_default'] as double) -
              (fold['brier_selected'] as double));
    }
    expect(report['brier_improvement'],
        closeTo(weighted / (report['samples'] as int), 1e-12));
    expect(report['improvement_block_se'], greaterThan(0.0));
  });

  group('paired routing policy rolling evaluation', () {
    List<HeadroomBucket> fromValues(List<double?> values, {int offset = 0}) {
      final result = <HeadroomBucket>[];
      var t = _start + offset * _day;
      for (final value in values) {
        if (value != null) {
          result.add(HeadroomBucket(start: t)..add(value));
        }
        t += 3600;
      }
      return result;
    }

    test(
        'validates policy configuration and rejects empty, open or duplicate history',
        () {
      expect(
        () =>
            rollingOriginPolicyEvaluation(const {}, _start, policies: const []),
        throwsArgumentError,
      );
      expect(
        () => rollingOriginPolicyEvaluation(
          const {},
          _start,
          policies: const [
            RollingRoutingPolicy(id: 'dup'),
            RollingRoutingPolicy(id: 'dup'),
          ],
        ),
        throwsArgumentError,
      );
      expect(
        () => rollingOriginPolicyEvaluation(
          const {},
          _start,
          policies: const [RollingRoutingPolicy(id: ' ')],
        ),
        throwsArgumentError,
      );
      expect(
        () => rollingOriginPolicyEvaluation(
          const {},
          _start,
          minDaySamples: 0,
        ),
        throwsArgumentError,
      );

      final oneDay = history(['steady']);
      for (final input in [
        <String, List<HeadroomBucket>>{},
        {'codex': oneDay},
        {
          'codex': [...oneDay, ...oneDay],
        },
      ]) {
        final report = rollingOriginPolicyEvaluation(
          input,
          _start + _day - 1,
        );
        expect(report['samples'], 0);
        expect(report['folds'], isEmpty);
        expect(report.containsKey('policies'), isFalse);
      }
      expect(
        rollingOriginPolicyEvaluation(
          {
            'codex': [...oneDay, ...oneDay],
          },
          _start + _day,
        )['samples'],
        0,
      );
    });

    test(
        'measures stalls, fallback use and stranded quota across paired policies',
        () {
      // Mid-day refill after steady drawdown down to 20% leaves 20% unspent
      // before the refill jump at hour 10; later drawdown exhausts at hour 16.
      final dayWithRefillAndExhaustion = <double>[
        80,
        72,
        64,
        56,
        48,
        40,
        32,
        24,
        22,
        20,
        100,
        82,
        64,
        46,
        28,
        12,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
      ];
      final series = <HeadroomBucket>[
        ...fromValues(dayWithRefillAndExhaustion, offset: 0),
        ...fromValues(dayWithRefillAndExhaustion, offset: 1),
      ];
      final report = rollingOriginPolicyEvaluation(
        {'codex': series},
        _start + 2 * _day,
      );
      final folds = (report['folds'] as List).cast<Map<String, Object>>();
      expect(folds, hasLength(2));
      expect(folds[0]['origin'], _start);
      expect(folds[1]['origin'], _start + _day);
      // Hours 0..18 fit inside the 5h daily embargo (t + 5h + 1h <= day + 24h).
      expect(folds[0]['samples'], 19);
      expect(report['samples'], 38);
      expect(report['baseline_policy'], 'balanced');
      expect(report['include_local_fallback'], isTrue);

      final policies = report['policies'] as Map<String, Object>;
      final balanced = policies['balanced'] as Map<String, Object>;
      final riskAverse = policies['balanced_risk_z128'] as Map<String, Object>;
      final stretch = policies['quota_stretch'] as Map<String, Object>;
      final localFirst = policies['local_first'] as Map<String, Object>;

      // Local-first always uses local fallback, never stalls, and strands the
      // pre-refill unspent quota on hours approaching the hour-10 refill.
      expect(localFirst['stalls'], 0);
      expect(localFirst['fallback_rate'], 1.0);
      expect(
        localFirst['mean_stranded_quota_percent'] as double,
        greaterThan(0.0),
      );
      expect(
        localFirst['stranded_quota_delta'] as double,
        greaterThan(0.0),
      );
      expect(
        localFirst['stall_rate_reduction'] as double,
        greaterThan(0.0),
      );
      expect(
        localFirst['fallback_rate_delta'] as double,
        greaterThan(0.0),
      );

      // Balanced selects codex on comfortable hours, so it strands less quota
      // than quota_stretch and local_first while incurring stalls before hour 16.
      expect(
        balanced['mean_stranded_quota_percent'] as double,
        lessThan(stretch['mean_stranded_quota_percent'] as double),
      );
      expect(
        stretch['mean_stranded_quota_percent'] as double,
        lessThan(localFirst['mean_stranded_quota_percent'] as double),
      );
      expect(balanced['stalls'] as int, greaterThan(0));
      expect(balanced.containsKey('stall_rate_reduction'), isFalse);

      // Quota-stretch (25% reserve) falls back earlier than balanced (15%),
      // avoiding some stalls while increasing fallback use and stranded quota
      // right before the hour-10 refill.
      expect(
        stretch['fallbacks'] as int,
        greaterThan(balanced['fallbacks'] as int),
      );
      expect(
        stretch['stalls'] as int,
        lessThanOrEqualTo(balanced['stalls'] as int),
      );
      expect(stretch['stranded_quota_delta'] as double, greaterThan(0.0));

      // Risk-averse (z=1.28) never increases stalls compared to balanced.
      expect(
        riskAverse['stalls'] as int,
        lessThanOrEqualTo(balanced['stalls'] as int),
      );
      expect(
        riskAverse['fallbacks'] as int,
        greaterThanOrEqualTo(balanced['fallbacks'] as int),
      );

      // Two identical days yield zero day-clustered SE.
      expect(localFirst['stall_rate_reduction_block_se'], closeTo(0.0, 1e-12));
      expect(localFirst['fallback_rate_delta_block_se'], closeTo(0.0, 1e-12));
      expect(localFirst['stranded_quota_delta_block_se'], closeTo(0.0, 1e-12));
    });

    test(
        'respects daily embargo, strict causality, multi-provider pairing and rolling lookback',
        () {
      // Day 0..2: codex drains fast late; claude stays healthy then refills
      // with unspent quota on day 3.
      final fast = history(
        ['accelerating', 'accelerating', 'accelerating', 'pause'],
      );
      final steady = history(
        ['steady', 'steady', 'steady', 'steady'],
      );
      final now = _start + 4 * _day;
      const customPolicies = [
        RollingRoutingPolicy(id: 'balanced'),
        RollingRoutingPolicy(
          id: 'rolling_lookback',
          useRollingLookback: true,
        ),
        RollingRoutingPolicy(id: 'risk_z128', riskZ: 1.28),
      ];

      final report = rollingOriginPolicyEvaluation(
        {'codex:work': fast, 'claude:home': steady},
        now,
        policies: customPolicies,
      );
      final folds = (report['folds'] as List).cast<Map<String, Object>>();
      expect(folds, hasLength(4));
      expect(folds.first['rolling_lookback_hours'], kDefaultBurnLookbackHours);
      // After day 0+1 burn history accumulates (>= 20 fit samples), rolling
      // lookback can adapt strictly from earlier completed days.
      expect(folds[2]['rolling_lookback_hours'], isNotNull);

      // Order-independence: reversed buckets and swapped map key order match.
      expect(
        report,
        rollingOriginPolicyEvaluation(
          {
            'claude:home': steady.reversed.toList(),
            'codex:work': fast.reversed.toList(),
          },
          now,
          policies: customPolicies,
        ),
      );

      // Strict causality: mutating day 3 cannot change folds 0..2 or day 3's
      // frozen rolling lookback choice.
      final mutated = rollingOriginPolicyEvaluation(
        {
          'codex:work': history(
            ['accelerating', 'accelerating', 'accelerating', 'accelerating'],
          ),
          'claude:home': steady,
        },
        now,
        policies: customPolicies,
      );
      final mutatedFolds =
          (mutated['folds'] as List).cast<Map<String, Object>>();
      expect(mutatedFolds[0], folds[0]);
      expect(mutatedFolds[1], folds[1]);
      expect(mutatedFolds[2], folds[2]);
      expect(
        mutatedFolds[3]['rolling_lookback_hours'],
        folds[3]['rolling_lookback_hours'],
      );

      // Daily embargo: a single-day history whose exhaustion happens only on
      // hour 23 (outside the 5h embargo from hour 19) must not leak into day 0.
      final lateExhaustion = fromValues([
        ...List.filled(23, 80.0),
        0.0,
      ]);
      final embargoReport = rollingOriginPolicyEvaluation(
        {'codex': lateExhaustion},
        _start + _day,
        policies: const [
          RollingRoutingPolicy(id: 'balanced'),
          RollingRoutingPolicy(id: 'local_first', preferLocal: true),
        ],
      );
      final embargoFolds =
          (embargoReport['folds'] as List).cast<Map<String, Object>>();
      expect(embargoFolds, hasLength(1));
      expect(embargoFolds.single['samples'], 19);
      final embargoPolicies = embargoReport['policies'] as Map<String, Object>;
      final embargoBalanced =
          embargoPolicies['balanced'] as Map<String, Object>;
      // Hour 18 checks hours 19..23 (hour 23 is 0 -> stall at hour 18 only).
      // Hours 19..23 are embargoed because t + 5h + 1h > day + 24h.
      expect(embargoBalanced['stalls'], 1);
      // Single fold omits block_se.
      final embargoLocal =
          embargoPolicies['local_first'] as Map<String, Object>;
      expect(
          embargoLocal.containsKey('stall_rate_reduction_block_se'), isFalse);
    });

    test(
        'without local fallback, exhausted frames count as stalls and low-headroom picks count as fallback',
        () {
      // Starts at 10% (below 15% comfort, above 1.5% spent floor) then hits 0%.
      final lowAndSpent = fromValues([
        10,
        10,
        10,
        10,
        10,
        10,
        10,
        10,
        10,
        10,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
      ]);
      final report = rollingOriginPolicyEvaluation(
        {'codex': lowAndSpent},
        _start + _day,
        includeLocalFallback: false,
        policies: const [
          RollingRoutingPolicy(id: 'balanced'),
          RollingRoutingPolicy(id: 'quota_stretch', quotaStretch: true),
        ],
      );
      expect(report['include_local_fallback'], isFalse);
      final policies = report['policies'] as Map<String, Object>;
      final balanced = policies['balanced'] as Map<String, Object>;
      expect(balanced['fallbacks'], 19);
      // Hours 0..4 stay at 10% for 5h (no stall), hours 5..18 either hit 0%
      // within 5h or start at 0% (recommended == null -> stall).
      expect(balanced['stalls'], 14);
    });

    test(
        'day-clustered block SE matches sample-weighted paired differences across heterogeneous days',
        () {
      final day0 = fromValues([
        ...List.filled(14, 80.0),
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
      ], offset: 0);
      final day1 = fromValues([
        ...List.filled(18, 80.0),
        50,
        50,
        50,
        null,
        50,
        50,
      ], offset: 1);
      final report = rollingOriginPolicyEvaluation(
        {
          'codex': [...day0, ...day1]
        },
        _start + 2 * _day,
        policies: const [
          RollingRoutingPolicy(id: 'balanced'),
          RollingRoutingPolicy(id: 'local_first', preferLocal: true),
        ],
      );
      final folds = (report['folds'] as List).cast<Map<String, Object>>();
      expect(folds, hasLength(2));
      expect(folds[0]['samples'], 19);
      expect(folds[1]['samples'], 16);
      final policies = report['policies'] as Map<String, Object>;
      final localFirst = policies['local_first'] as Map<String, Object>;
      expect(
        localFirst['stall_rate_reduction_block_se'] as double,
        greaterThan(0.0),
      );
    });
  });
}
