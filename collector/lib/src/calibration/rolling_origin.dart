part of '../../calibration.dart';

const _hour = 3600;
const _day = 24 * _hour;
const _horizon = 5 * _hour;
// Prefer the shipped lookback on a tie.
const _lookbacks = [kDefaultBurnLookbackHours, 3, 12, 24];

class _DayLoss {
  final sums = {for (final hours in _lookbacks) hours: 0.0};
  final fallbacks = {for (final hours in _lookbacks) hours: 0};
  int samples = 0;
}

/// Resolve an hourly forecast only with complete coverage through its deadline
/// or an observed refill. A refill terminates the old window. Its new balance
/// cannot count as an exhaustion of that window.
int? _outcome(List<HeadroomBucket> series, int index) {
  var exhausted = false;
  for (var h = 1; h <= _horizon ~/ _hour; h++) {
    if (index + h >= series.length) return null;
    final next = series[index + h];
    final previous = series[index + h - 1];
    if (next.start - previous.start != _hour) return null;
    if (next.mean - previous.mean > kResetRefillJumpPercent) break;
    if (next.min <= kSpentHeadroomFloor || next.exhausted > 0) {
      exhausted = true;
    }
  }
  return exhausted ? 1 : 0;
}

/// Shadow evaluation with a common UTC origin across all provider histories.
/// Train on earlier days, freeze the choice for the next day and retain losses
/// even when the choice does worse. This never selects a live routing policy.
Map<String, Object> rollingOriginBurnEvaluation(
  Map<String, List<HeadroomBucket>> byProvider,
  int now,
) {
  final days = <int, _DayLoss>{};
  for (final provider in byProvider.keys.toList()..sort()) {
    final series = byProvider[provider]!
        .where((b) => b.count > 0 && b.start + _hour <= now)
        .toList()
      ..sort((a, b) => a.start.compareTo(b.start));
    // An ambiguous hour is missing. A later duplicate must not erase an
    // earlier fold from this provider.
    final duplicates = {
      for (var j = 1; j < series.length; j++)
        if (series[j].start == series[j - 1].start) series[j].start,
    };
    series.removeWhere((b) => duplicates.contains(b.start));
    for (var i = 0; i < series.length; i++) {
      final t = series[i].start;
      final day = t ~/ _day * _day;
      final deadline = t + _horizon;
      // Omit the open day and embargo forecasts crossing a fold boundary.
      if (day + _day > now || deadline + _hour > day + _day) continue;
      final outcome = _outcome(series, i);
      if (outcome == null) continue;
      final past = series.sublist(math.max(0, i - 24), i + 1);
      double? predict(int hours) {
        final burn = burnRateWithError(past, t, lookbackHours: hours);
        // The future refill is only an outcome boundary. Its timing is
        // unavailable at the forecast origin and must never enter the model.
        return strandProbability(
          series[i].mean,
          burn.perHour,
          burn.sePerHour,
          deadline,
          t,
          processSd: kDefaultIncludeProcessNoise ? burn.processSdPerHour : null,
        );
      }

      final baseline = predict(kDefaultBurnLookbackHours);
      if (baseline == null) continue;
      final block = days.putIfAbsent(day, _DayLoss.new);
      block.samples++;
      for (final hours in _lookbacks) {
        final p =
            hours == kDefaultBurnLookbackHours ? baseline : predict(hours);
        if (p == null) block.fallbacks[hours] = block.fallbacks[hours]! + 1;
        final error = (p ?? baseline) - outcome;
        block.sums[hours] = block.sums[hours]! + error * error;
      }
    }
  }

  final training = _DayLoss();
  final folds = <Map<String, Object>>[];
  final differences = <({int count, double sum})>[];
  var total = 0;
  var baseLoss = 0.0;
  var selectedLoss = 0.0;
  for (final day in days.keys.toList()..sort()) {
    final block = days[day]!;
    if (training.samples >= kMinCalibrationFitSamples &&
        block.samples >= kMinCalibrationValidationSamples) {
      var best = kDefaultBurnLookbackHours;
      for (final hours in _lookbacks) {
        if (training.sums[hours]! < training.sums[best]!) best = hours;
      }
      final base = block.sums[kDefaultBurnLookbackHours]!;
      final selected = block.sums[best]!;
      folds.add({
        'origin': day,
        'fit_samples': training.samples,
        'samples': block.samples,
        'lookback_hours': best,
        'default_fallbacks': block.fallbacks[best]!,
        'brier_at_default': base / block.samples,
        'brier_selected': selected / block.samples,
      });
      total += block.samples;
      baseLoss += base;
      selectedLoss += selected;
      differences.add((count: block.samples, sum: base - selected));
    }
    // The held-out day may train only subsequent choices.
    training.samples += block.samples;
    for (final hours in _lookbacks) {
      training.sums[hours] = training.sums[hours]! + block.sums[hours]!;
    }
  }
  final delta = total == 0 ? 0.0 : (baseLoss - selectedLoss) / total;
  // Cluster the paired loss difference by evaluation day while keeping
  // the point estimate sample-weighted when days have unequal coverage.
  var residualSquares = 0.0;
  for (final block in differences) {
    final residual = block.sum - block.count * delta;
    residualSquares += residual * residual;
  }
  final n = folds.length;
  return {
    'horizon_hours': _horizon ~/ _hour,
    'samples': total,
    'folds': folds,
    if (total > 0) ...{
      'brier_at_default': baseLoss / total,
      'brier_selected': selectedLoss / total,
      'brier_improvement': delta,
    },
    if (n > 1)
      'improvement_block_se': math.sqrt(n / (n - 1) * residualSquares) / total,
  };
}
