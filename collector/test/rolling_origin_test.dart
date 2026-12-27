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
}
