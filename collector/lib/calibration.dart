/// Calibration: does quotabot's strand prediction actually come true?
///
/// quotabot predicts the probability that a provider's window is spent within a
/// horizon. This module grades those predictions against what really happened, by
/// replaying the predictor over the headroom history we already keep. No new
/// storage and no provider calls: it reads the same hourly buckets the analytics
/// use, so a user can inspect how well predicted probabilities agree with
/// outcomes and get a data-backed answer instead of a marketing claim.
///
/// All functions are pure. The method is a standard reliability analysis: bin
/// predictions by probability, compare each bin's mean predicted probability to
/// the observed frequency of the event, and summarize with the Brier score and
/// the expected calibration error (ECE). `calibration` is the bounded agreement
/// score `1 - ECE`, not the percentage of individual forecasts that were right.
library;

import 'dart:math' as math;

import 'analysis.dart';
import 'insights.dart';
import 'models.dart';

part 'src/calibration/rolling_origin.dart';

/// A public calibration headline needs more than a merely computable score.
/// Detailed JSON remains available below this threshold with its exact sample
/// count, but casual surfaces withhold a percentage that would look conclusive.
const int kMinCalibrationHeadlineSamples = 40;

/// Minimum resolved positive exhaustion events required before presenting a
/// calibration headline, so a zero-event or ultra-rare series never prints a
/// high agreement score without evidence on actual exhaustions.
const int kMinCalibrationHeadlineEvents = 5;

/// Tuning fits on the earlier history and must independently improve on this
/// later fraction. The forecast horizon is left as a gap between the partitions
/// so a fit outcome cannot consume an observation from the validation tail.
const double kCalibrationValidationFraction = 0.25;
const int kMinCalibrationFitSamples = 20;
const int kMinCalibrationValidationSamples = 10;

/// One bucket of a reliability diagram: predictions whose probability fell in a
/// [0.1)-wide band, with the mean predicted probability, the observed frequency
/// of the event, and how many predictions landed here.
class CalibrationBin {
  final double meanPredicted;
  final double observedFrequency;
  final int count;

  const CalibrationBin({
    required this.meanPredicted,
    required this.observedFrequency,
    required this.count,
  });

  Map<String, dynamic> toJson() => {
        'mean_predicted': meanPredicted,
        'observed_frequency': observedFrequency,
        'count': count,
      };
}

/// How well the strand predictor is calibrated over a history. [samples] is the
/// number of resolved predictions; [brier] the Brier score (lower is better, 0 is
/// perfect); [ece] the expected calibration error; [calibration] is the
/// agreement score `1 - ece` (higher is better, 1 is perfect). It is not an
/// accuracy rate. All score fields are null when there were no resolvable
/// predictions.
class CalibrationReport {
  final int samples;
  final int events;
  final double? baseRate;
  final double? brier;
  final double? brierSkill;
  final double? ece;
  final double? equalMassEce;
  final double? debiasedEce;
  final double? brierBlockSe;
  final int distinctBlocks;
  final double? calibration;
  final int spanDays;
  final int horizonHours;
  final List<CalibrationBin> bins;

  const CalibrationReport({
    required this.samples,
    this.events = 0,
    this.baseRate,
    required this.brier,
    this.brierSkill,
    required this.ece,
    this.equalMassEce,
    this.debiasedEce,
    this.brierBlockSe,
    this.distinctBlocks = 0,
    required this.calibration,
    required this.spanDays,
    required this.horizonHours,
    required this.bins,
  });

  bool get headlineReady =>
      samples >= kMinCalibrationHeadlineSamples &&
      events >= kMinCalibrationHeadlineEvents &&
      brierSkill != null &&
      brierSkill! > 0 &&
      calibration != null;

  /// The one-line headline shared by casual surfaces. It names the exact score
  /// instead of implying that `1 - ECE` is an individual-forecast hit rate, and
  /// remains absent until the minimum evidence threshold and positive skill
  /// over the base rate are met.
  String? get headline => headlineReady
      ? '${(calibration! * 100).round()}% calibration agreement across '
          '$samples resolved forecasts'
      : null;

  Map<String, dynamic> toJson() => {
        'samples': samples,
        'events': events,
        if (baseRate != null) 'base_rate': baseRate,
        if (brier != null) 'brier_score': brier,
        if (brierSkill != null) 'brier_skill': brierSkill,
        if (ece != null) 'expected_calibration_error': ece,
        if (equalMassEce != null) 'equal_mass_ece': equalMassEce,
        if (debiasedEce != null) 'debiased_ece': debiasedEce,
        if (brierBlockSe != null) 'brier_block_se': brierBlockSe,
        'distinct_blocks': distinctBlocks,
        if (calibration != null) 'calibration': calibration,
        'headline_ready': headlineReady,
        'minimum_headline_samples': kMinCalibrationHeadlineSamples,
        'minimum_headline_events': kMinCalibrationHeadlineEvents,
        'span_days': spanDays,
        'horizon_hours': horizonHours,
        'bins': bins.map((b) => b.toJson()).toList(),
      };
}

/// The (prediction, outcome) pairs a replay produced, kept separate from scoring
/// so several providers' pairs can be pooled before grading (merging their raw
/// headroom series would corrupt the per-provider burn estimate).
class _Samples {
  final List<double> predicted;
  final List<int> outcomes;
  final List<int> predictedAt;
  final List<String> series;
  final int spanDays;
  const _Samples(
    this.predicted,
    this.outcomes,
    this.predictedAt,
    this.series,
    this.spanDays,
  );
}

/// Replays the strand predictor over one provider's [buckets]. For each
/// historical hour with enough prior data to estimate burn and a fully elapsed
/// window/horizon ahead, it records the predicted probability the window is
/// spent before the next refill (capped at [horizonHours], matching what
/// [suggestRoute] passes to [strandProbability]) and the actual outcome (did
/// any bucket up to that deadline reach `min <= spentFloor` or `exhausted > 0`).
_Samples _replay(
  List<HeadroomBucket> buckets,
  int now,
  int horizonHours,
  int burnLookbackHours,
  double spentFloor,
  String series, {
  bool includeProcessNoise = kDefaultIncludeProcessNoise,
}) {
  final usable = buckets.where((b) => b.count > 0).toList()
    ..sort((a, b) => a.start.compareTo(b.start));
  final spanDays = usable.length < 2
      ? 0
      : ((usable.last.start - usable.first.start) / 86400).round();
  final horizonSecs = horizonHours * 3600;
  final predicted = <double>[];
  final outcomes = <int>[];
  final predictedAt = <int>[];
  final seriesKeys = <String>[];
  // Precompute indices where a refill jump occurred (usable[j] starts a new
  // window after usable[j - 1]).
  final refillStarts = <int>[];
  for (var j = 1; j < usable.length; j++) {
    if (usable[j].mean - usable[j - 1].mean > kResetRefillJumpPercent) {
      refillStarts.add(usable[j].start);
    }
  }
  var refillCursor = 0;
  for (var i = 0; i < usable.length; i++) {
    final t = usable[i].start;
    while (
        refillCursor < refillStarts.length && refillStarts[refillCursor] <= t) {
      refillCursor++;
    }
    final nextReset =
        refillCursor < refillStarts.length ? refillStarts[refillCursor] : null;
    final horizonEnd = t + horizonSecs;
    final deadline =
        nextReset != null && nextReset < horizonEnd ? nextReset : horizonEnd;
    // The forecast deadline must be fully in the past to resolve honestly.
    if (deadline > now) continue;
    final past = usable.sublist(0, i + 1);
    final burn = burnRateWithError(past, t, lookbackHours: burnLookbackHours);
    final p = strandProbability(
      usable[i].mean,
      burn.perHour,
      burn.sePerHour,
      deadline,
      t,
      processSd: includeProcessNoise ? burn.processSdPerHour : null,
    );
    if (p == null) continue; // no burn signal: nothing to grade
    final ahead =
        usable.where((b) => b.start > t && b.start <= deadline).toList();
    if (ahead.isEmpty) continue; // unobserved horizon: cannot resolve
    predicted.add(p);
    outcomes.add(
      ahead.any((b) => b.min <= spentFloor || b.exhausted > 0) ? 1 : 0,
    );
    predictedAt.add(t);
    seriesKeys.add(series);
  }
  return _Samples(predicted, outcomes, predictedAt, seriesKeys, spanDays);
}

({double? equalMassEce, double? debiasedEce}) _computeEqualMassAndDebiasedEce(
  List<double> predicted,
  List<int> outcomes,
  int bins,
) {
  final n = predicted.length;
  if (n == 0 || bins <= 0) {
    return (equalMassEce: null, debiasedEce: null);
  }
  final order = [for (var i = 0; i < n; i++) i]..sort((a, b) {
      final cmp = predicted[a].compareTo(predicted[b]);
      return cmp != 0 ? cmp : a.compareTo(b);
    });
  final k = math.min(bins, n);
  final baseSize = n ~/ k;
  final extra = n % k;

  var equalMass = 0.0;
  var multiTotal = 0;
  final binStats = <({int size, double diffSq, double bias})>[];
  var cursor = 0;
  for (var b = 0; b < k; b++) {
    final size = baseSize + (b < extra ? 1 : 0);
    var sumP = 0.0;
    var sumO = 0;
    for (var j = 0; j < size; j++) {
      final idx = order[cursor + j];
      sumP += predicted[idx];
      sumO += outcomes[idx];
    }
    cursor += size;
    final meanP = sumP / size;
    final obs = sumO / size;
    equalMass += (size / n) * (meanP - obs).abs();
    if (size >= 2) {
      multiTotal += size;
      final diff = obs - meanP;
      final bias = (obs * (1.0 - obs)) / (size - 1);
      binStats.add((size: size, diffSq: diff * diff, bias: bias));
    }
  }

  double? debiased;
  if (multiTotal > 0) {
    var correctedL2 = 0.0;
    for (final stat in binStats) {
      correctedL2 += (stat.size / multiTotal) * (stat.diffSq - stat.bias);
    }
    debiased = math.sqrt(math.max(0.0, correctedL2));
  }
  return (equalMassEce: equalMass, debiasedEce: debiased);
}

({int distinctBlocks, double? blockSe}) _computeBlockBrierSe(
  List<double> predicted,
  List<int> outcomes,
  List<String> blockKeys,
) {
  final n = predicted.length;
  if (n == 0 || blockKeys.length != n) {
    return (distinctBlocks: 0, blockSe: null);
  }
  final sums = <String, double>{};
  final counts = <String, int>{};
  for (var i = 0; i < n; i++) {
    final key = blockKeys[i];
    final err = predicted[i] - outcomes[i];
    sums[key] = (sums[key] ?? 0.0) + err * err;
    counts[key] = (counts[key] ?? 0) + 1;
  }
  final blockCount = sums.length;
  if (blockCount < 2) {
    return (distinctBlocks: blockCount, blockSe: null);
  }
  final blockMeans = [
    for (final entry in sums.entries) entry.value / counts[entry.key]!,
  ];
  final meanBlockBrier =
      blockMeans.fold<double>(0.0, (a, b) => a + b) / blockCount;
  var sqDevSum = 0.0;
  for (final mean in blockMeans) {
    final d = mean - meanBlockBrier;
    sqDevSum += d * d;
  }
  final variance = sqDevSum / (blockCount - 1);
  return (
    distinctBlocks: blockCount,
    blockSe: math.sqrt(variance / blockCount),
  );
}

/// Scores pooled prediction/outcome pairs into a [CalibrationReport] (Brier,
/// Brier skill over base rate, ECE, equal-mass/debiased ECE, block-clustered
/// Brier SE, and a [bins]-bucket reliability diagram). Pure.
CalibrationReport _score(
  _Samples s,
  int horizonHours,
  int bins, {
  List<String>? blockKeys,
}) {
  final predicted = s.predicted;
  final outcomes = s.outcomes;
  final n = predicted.length;
  if (n == 0) {
    return CalibrationReport(
      samples: 0,
      events: 0,
      baseRate: null,
      brier: null,
      brierSkill: null,
      ece: null,
      equalMassEce: null,
      debiasedEce: null,
      brierBlockSe: null,
      distinctBlocks: 0,
      calibration: null,
      spanDays: s.spanDays,
      horizonHours: horizonHours,
      bins: const [],
    );
  }
  var brierSum = 0.0;
  var events = 0;
  for (var i = 0; i < n; i++) {
    final outcome = outcomes[i];
    events += outcome;
    final d = predicted[i] - outcome;
    brierSum += d * d;
  }
  final brier = brierSum / n;
  final baseRate = events / n;
  final baseBrier = baseRate * (1.0 - baseRate);
  final double? brierSkill = baseBrier > 0 ? 1.0 - (brier / baseBrier) : null;
  final sumP = List<double>.filled(bins, 0);
  final sumO = List<int>.filled(bins, 0);
  final cnt = List<int>.filled(bins, 0);
  for (var i = 0; i < n; i++) {
    var idx = (predicted[i] * bins).floor();
    if (idx >= bins) idx = bins - 1; // p == 1.0 lands in the last bin
    sumP[idx] += predicted[i];
    sumO[idx] += outcomes[i];
    cnt[idx]++;
  }
  final diagram = <CalibrationBin>[];
  var ece = 0.0;
  for (var b = 0; b < bins; b++) {
    if (cnt[b] == 0) continue;
    final meanP = sumP[b] / cnt[b];
    final obs = sumO[b] / cnt[b];
    ece += (cnt[b] / n) * (meanP - obs).abs();
    diagram.add(CalibrationBin(
      meanPredicted: meanP,
      observedFrequency: obs,
      count: cnt[b],
    ));
  }
  final adaptive = _computeEqualMassAndDebiasedEce(predicted, outcomes, bins);
  final windowSecs = math.max(1, horizonHours) * 3600;
  final resolvedBlockKeys = blockKeys ??
      [
        for (var i = 0; i < n; i++)
          (i < s.predictedAt.length && i < s.series.length)
              ? '${s.series[i]}\u0000${s.predictedAt[i] ~/ windowSecs}'
              : '$i',
      ];
  final blockStats =
      _computeBlockBrierSe(predicted, outcomes, resolvedBlockKeys);
  return CalibrationReport(
    samples: n,
    events: events,
    baseRate: baseRate,
    brier: brier,
    brierSkill: brierSkill,
    ece: ece,
    equalMassEce: adaptive.equalMassEce,
    debiasedEce: adaptive.debiasedEce,
    brierBlockSe: blockStats.blockSe,
    distinctBlocks: blockStats.distinctBlocks,
    calibration: (1 - ece).clamp(0.0, 1.0).toDouble(),
    spanDays: s.spanDays,
    horizonHours: horizonHours,
    bins: diagram,
  );
}

/// Grades the strand predictor over one provider's history. Pure.
CalibrationReport calibrationFromHistory(
  List<HeadroomBucket> buckets,
  int now, {
  int horizonHours = 5,
  int burnLookbackHours = 6,
  double spentFloor = kSpentHeadroomFloor,
  int bins = 10,
  bool includeProcessNoise = kDefaultIncludeProcessNoise,
}) =>
    _score(
      _replay(
        buckets,
        now,
        horizonHours,
        burnLookbackHours,
        spentFloor,
        '',
        includeProcessNoise: includeProcessNoise,
      ),
      horizonHours,
      bins,
    );

/// Grades the predictor across providers, pooling each provider's prediction
/// pairs (not its raw series) so the headline "how often is quotabot right"
/// reflects every prediction it has made. Pure.
CalibrationReport calibrationAcross(
  Map<String, List<HeadroomBucket>> byProvider,
  int now, {
  int horizonHours = 5,
  int burnLookbackHours = 6,
  double spentFloor = kSpentHeadroomFloor,
  int bins = 10,
  bool includeProcessNoise = kDefaultIncludeProcessNoise,
}) {
  return _score(
    _replayAcross(
      byProvider,
      now,
      horizonHours,
      burnLookbackHours,
      spentFloor,
      includeProcessNoise: includeProcessNoise,
    ),
    horizonHours,
    bins,
  );
}

_Samples _replayAcross(
  Map<String, List<HeadroomBucket>> byProvider,
  int now,
  int horizonHours,
  int burnLookbackHours,
  double spentFloor, {
  bool includeProcessNoise = kDefaultIncludeProcessNoise,
}) {
  final predicted = <double>[];
  final outcomes = <int>[];
  final predictedAt = <int>[];
  final series = <String>[];
  var spanDays = 0;
  for (final entry in byProvider.entries) {
    final s = _replay(
      entry.value,
      now,
      horizonHours,
      burnLookbackHours,
      spentFloor,
      entry.key,
      includeProcessNoise: includeProcessNoise,
    );
    predicted.addAll(s.predicted);
    outcomes.addAll(s.outcomes);
    predictedAt.addAll(s.predictedAt);
    series.addAll(s.series);
    if (s.spanDays > spanDays) spanDays = s.spanDays;
  }
  return _Samples(predicted, outcomes, predictedAt, series, spanDays);
}

/// The shipped default burn lookback, in hours: the window `burnRateWithError`
/// fits recent burn over, and the parameter [tuneBurnLookback] fits on local
/// history.
const int kDefaultBurnLookbackHours = 6;

/// The result of fitting the strand predictor's burn lookback on the user's own
/// recorded history. When there are too few resolved predictions to fit
/// responsibly, [tuned] is false and [burnLookbackHours] is the shipped default:
/// quotabot never overfits a thin history.
class TunedParameters {
  /// The fitted burn lookback in hours (the shipped default when not [tuned]).
  final int burnLookbackHours;

  /// True when a candidate other than the default was accepted on enough data.
  final bool tuned;

  /// Resolved predictions graded at the default lookback - the sample size the
  /// fit rests on.
  final int samples;

  /// Earlier resolved predictions used to choose a candidate and later
  /// predictions reserved to validate it. A horizon-sized gap separates them.
  final int fitSamples;
  final int validationSamples;

  /// True when [brierAtDefault] and [brierTuned] are scores on the later
  /// temporal holdout rather than the full in-sample history.
  final bool temporalValidation;

  /// Brier at the shipped default and at the fitted value (lower is better).
  /// Null when nothing could be graded.
  final double? brierAtDefault;
  final double? brierTuned;

  const TunedParameters({
    required this.burnLookbackHours,
    required this.tuned,
    required this.samples,
    required this.fitSamples,
    required this.validationSamples,
    required this.temporalValidation,
    required this.brierAtDefault,
    required this.brierTuned,
  });

  /// Brier improvement from tuning (`brierAtDefault - brierTuned`), or null when
  /// not gradable. Never negative: the default is always a candidate, so the fit
  /// can only match or beat it.
  double? get brierImprovement => (brierAtDefault == null || brierTuned == null)
      ? null
      : brierAtDefault! - brierTuned!;

  Map<String, dynamic> toJson() => {
        'burn_lookback_hours': burnLookbackHours,
        'tuned': tuned,
        'samples': samples,
        'fit_samples': fitSamples,
        'validation_samples': validationSamples,
        'temporal_validation': temporalValidation,
        if (brierAtDefault != null) 'brier_at_default': brierAtDefault,
        if (brierTuned != null) 'brier_tuned': brierTuned,
        if (brierImprovement != null) 'brier_improvement': brierImprovement,
      };
}

typedef _SampleKey = ({String series, int predictedAt});

class _TemporalSplit {
  final Set<_SampleKey> fit;
  final Set<_SampleKey> validation;

  const _TemporalSplit(this.fit, this.validation);
}

class _PairedBrier {
  final double baseline;
  final double candidate;
  final int samples;

  const _PairedBrier(this.baseline, this.candidate, this.samples);
}

Map<_SampleKey, int> _sampleIndex(_Samples samples) => {
      for (var i = 0; i < samples.predicted.length; i++)
        (
          series: samples.series[i],
          predictedAt: samples.predictedAt[i],
        ): i,
    };

_TemporalSplit _temporalSplit(_Samples samples, int horizonHours) {
  final bySeries = <String, List<int>>{};
  for (var i = 0; i < samples.predicted.length; i++) {
    bySeries.putIfAbsent(samples.series[i], () => []).add(i);
  }
  final fit = <_SampleKey>{};
  final validation = <_SampleKey>{};
  final horizonSeconds = horizonHours * 3600;
  for (final indices in bySeries.values) {
    indices.sort(
      (left, right) =>
          samples.predictedAt[left].compareTo(samples.predictedAt[right]),
    );
    final validationCount =
        (indices.length * kCalibrationValidationFraction).ceil().clamp(
              1,
              indices.length,
            );
    final splitAt = indices.length - validationCount;
    if (splitAt <= 0) continue;
    final validationStartsAt = samples.predictedAt[indices[splitAt]];
    for (var position = 0; position < indices.length; position++) {
      final index = indices[position];
      final key = (
        series: samples.series[index],
        predictedAt: samples.predictedAt[index],
      );
      if (position >= splitAt) {
        validation.add(key);
      } else if (samples.predictedAt[index] + horizonSeconds <
          validationStartsAt) {
        fit.add(key);
      }
    }
  }
  return _TemporalSplit(fit, validation);
}

double? _brierForKeys(_Samples samples, Set<_SampleKey> keys) {
  if (keys.isEmpty) return null;
  final index = _sampleIndex(samples);
  var sum = 0.0;
  var count = 0;
  for (final key in keys) {
    final sampleIndex = index[key];
    if (sampleIndex == null) continue;
    final difference =
        samples.predicted[sampleIndex] - samples.outcomes[sampleIndex];
    sum += difference * difference;
    count++;
  }
  return count == 0 ? null : sum / count;
}

_PairedBrier? _pairedBrier(
  _Samples baseline,
  _Samples candidate,
  Set<_SampleKey> keys, {
  required int minimumSamples,
}) {
  final baselineIndex = _sampleIndex(baseline);
  final candidateIndex = _sampleIndex(candidate);
  var baselineSum = 0.0;
  var candidateSum = 0.0;
  var count = 0;
  for (final key in keys) {
    final left = baselineIndex[key];
    final right = candidateIndex[key];
    if (left == null || right == null) continue;
    if (baseline.outcomes[left] != candidate.outcomes[right]) return null;
    final outcome = baseline.outcomes[left];
    final baselineDifference = baseline.predicted[left] - outcome;
    final candidateDifference = candidate.predicted[right] - outcome;
    baselineSum += baselineDifference * baselineDifference;
    candidateSum += candidateDifference * candidateDifference;
    count++;
  }
  final comparableMinimum =
      (keys.length * 0.8).ceil().clamp(minimumSamples, keys.length);
  if (count < comparableMinimum) return null;
  return _PairedBrier(
    baselineSum / count,
    candidateSum / count,
    count,
  );
}

/// Fits on earlier resolved forecasts, then accepts a non-default burn lookback
/// only when it also improves Brier on a later temporal holdout. The forecast
/// horizon is excluded between fit and validation, so fit outcomes never consume
/// observations from the holdout. Candidate and baseline scores use the same
/// provider/timestamp pairs, preventing an easier subset from winning.
///
/// Pure: it only grades recorded history through the same replay. It never
/// touches the live decision, sends anything, or spends a token; a caller decides
/// whether to adopt the fitted value.
TunedParameters tuneBurnLookback(
  Map<String, List<HeadroomBucket>> byProvider,
  int now, {
  List<int> lookbackCandidates = const [3, 6, 12, 24],
  int minSamples = 40,
  int defaultLookbackHours = kDefaultBurnLookbackHours,
  int horizonHours = 5,
}) {
  final baseline = _replayAcross(
    byProvider,
    now,
    horizonHours,
    defaultLookbackHours,
    kSpentHeadroomFloor,
  );
  final baseReport = _score(baseline, horizonHours, 10);
  if (baseReport.samples < minSamples || baseReport.brier == null) {
    return TunedParameters(
      burnLookbackHours: defaultLookbackHours,
      tuned: false,
      samples: baseReport.samples,
      fitSamples: 0,
      validationSamples: 0,
      temporalValidation: false,
      brierAtDefault: baseReport.brier,
      brierTuned: baseReport.brier,
    );
  }

  final split = _temporalSplit(baseline, horizonHours);
  final baseValidationBrier = _brierForKeys(baseline, split.validation);
  if (split.fit.length < kMinCalibrationFitSamples ||
      split.validation.length < kMinCalibrationValidationSamples ||
      baseValidationBrier == null) {
    return TunedParameters(
      burnLookbackHours: defaultLookbackHours,
      tuned: false,
      samples: baseReport.samples,
      fitSamples: split.fit.length,
      validationSamples: split.validation.length,
      temporalValidation: false,
      brierAtDefault: baseReport.brier,
      brierTuned: baseReport.brier,
    );
  }

  var bestLookback = defaultLookbackHours;
  _Samples? bestSamples;
  var bestFitImprovement = 0.0;
  for (final candidate in lookbackCandidates) {
    if (candidate <= 0 || candidate == defaultLookbackHours) continue;
    final candidateSamples = _replayAcross(
      byProvider,
      now,
      horizonHours,
      candidate,
      kSpentHeadroomFloor,
    );
    final fitComparison = _pairedBrier(
      baseline,
      candidateSamples,
      split.fit,
      minimumSamples: kMinCalibrationFitSamples,
    );
    if (fitComparison == null) continue;
    final improvement = fitComparison.baseline - fitComparison.candidate;
    if (improvement > bestFitImprovement) {
      bestFitImprovement = improvement;
      bestLookback = candidate;
      bestSamples = candidateSamples;
    }
  }

  if (bestSamples == null) {
    return TunedParameters(
      burnLookbackHours: defaultLookbackHours,
      tuned: false,
      samples: baseReport.samples,
      fitSamples: split.fit.length,
      validationSamples: split.validation.length,
      temporalValidation: true,
      brierAtDefault: baseValidationBrier,
      brierTuned: baseValidationBrier,
    );
  }

  final validationComparison = _pairedBrier(
    baseline,
    bestSamples,
    split.validation,
    minimumSamples: kMinCalibrationValidationSamples,
  );
  final accepted = validationComparison != null &&
      validationComparison.candidate < validationComparison.baseline;
  return TunedParameters(
    burnLookbackHours: accepted ? bestLookback : defaultLookbackHours,
    tuned: accepted,
    samples: baseReport.samples,
    fitSamples: split.fit.length,
    validationSamples: validationComparison?.samples ?? split.validation.length,
    temporalValidation: true,
    brierAtDefault: validationComparison?.baseline ?? baseValidationBrier,
    brierTuned: accepted
        ? validationComparison.candidate
        : validationComparison?.baseline ?? baseValidationBrier,
  );
}

enum HorizonBucketKind {
  under1h('under_1h'),
  from1hTo6h('1h_to_6h'),
  from6hTo48h('6h_to_48h'),
  over48h('over_48h');

  final String wireName;
  const HorizonBucketKind(this.wireName);

  static HorizonBucketKind classify(double horizonHours) {
    if (horizonHours <= 1.0) return HorizonBucketKind.under1h;
    if (horizonHours <= 6.0) return HorizonBucketKind.from1hTo6h;
    if (horizonHours <= 48.0) return HorizonBucketKind.from6hTo48h;
    return HorizonBucketKind.over48h;
  }
}

class HorizonCalibrationBucket {
  final HorizonBucketKind kind;
  final int samples;
  final int events;
  final int distinctEpisodes;
  final int distinctExhaustedEpisodes;
  final double? baseRate;
  final double? brier;
  final double? brierSkill;
  final double? ece;
  final double? equalMassEce;
  final double? debiasedEce;
  final double? brierBlockSe;
  final double? calibration;

  const HorizonCalibrationBucket({
    required this.kind,
    required this.samples,
    required this.events,
    required this.distinctEpisodes,
    required this.distinctExhaustedEpisodes,
    this.baseRate,
    this.brier,
    this.brierSkill,
    this.ece,
    this.equalMassEce,
    this.debiasedEce,
    this.brierBlockSe,
    this.calibration,
  });

  /// Long-horizon buckets span many overlapping hours per reset cycle, so
  /// gating requires distinct exhausted episodes as well as sample count.
  bool get meetsGate =>
      samples >= kMinCalibrationHeadlineSamples &&
      events >= kMinCalibrationHeadlineEvents &&
      distinctExhaustedEpisodes >= kMinCalibrationHeadlineEvents;

  bool get positiveSkill => brierSkill != null && brierSkill! > 0;

  Map<String, dynamic> toJson() => {
        'bucket': kind.wireName,
        'samples': samples,
        'events': events,
        'distinct_episodes': distinctEpisodes,
        'distinct_exhausted_episodes': distinctExhaustedEpisodes,
        'meets_gate': meetsGate,
        'positive_skill': positiveSkill,
        if (baseRate != null) 'base_rate': baseRate,
        if (brier != null) 'brier_score': brier,
        if (brierSkill != null) 'brier_skill': brierSkill,
        if (ece != null) 'expected_calibration_error': ece,
        if (equalMassEce != null) 'equal_mass_ece': equalMassEce,
        if (debiasedEce != null) 'debiased_ece': debiasedEce,
        if (brierBlockSe != null) 'brier_block_se': brierBlockSe,
        if (calibration != null) 'calibration': calibration,
      };
}

class HorizonShadowComparisonBucket {
  final HorizonBucketKind kind;
  final int pairedSamples;
  final int distinctEpisodes;
  final int distinctExhaustedEpisodes;
  final double? shippedBrier;
  final double? profileBrier;

  const HorizonShadowComparisonBucket({
    required this.kind,
    required this.pairedSamples,
    required this.distinctEpisodes,
    required this.distinctExhaustedEpisodes,
    this.shippedBrier,
    this.profileBrier,
  });

  double? get brierImprovement => (shippedBrier == null || profileBrier == null)
      ? null
      : shippedBrier! - profileBrier!;

  Map<String, dynamic> toJson() => {
        'bucket': kind.wireName,
        'paired_samples': pairedSamples,
        'distinct_episodes': distinctEpisodes,
        'distinct_exhausted_episodes': distinctExhaustedEpisodes,
        if (shippedBrier != null) 'shipped_brier': shippedBrier,
        if (profileBrier != null) 'profile_brier': profileBrier,
        if (brierImprovement != null) 'brier_improvement': brierImprovement,
      };
}

class Next24hConsumptionBenchmark {
  final int samples;
  final double? slopeMae;
  final double? seasonalNaiveMae;

  const Next24hConsumptionBenchmark({
    required this.samples,
    this.slopeMae,
    this.seasonalNaiveMae,
  });

  bool get seasonalNaiveBeatsSlope =>
      slopeMae != null &&
      seasonalNaiveMae != null &&
      seasonalNaiveMae! < slopeMae!;

  Map<String, dynamic> toJson() => {
        'samples': samples,
        if (slopeMae != null) 'slope_mae': slopeMae,
        if (seasonalNaiveMae != null) 'seasonal_naive_mae': seasonalNaiveMae,
        'seasonal_naive_beats_slope': seasonalNaiveBeatsSlope,
      };
}

class LongHorizonCalibrationReport {
  final int totalSamples;
  final int totalEvents;
  final int openTailCensored;
  final int accountsWithThreeWeeks;
  final int totalAccounts;
  final List<HorizonCalibrationBucket> horizonBuckets;
  final List<HorizonShadowComparisonBucket> shadowProfileComparison;
  final Next24hConsumptionBenchmark next24hBenchmark;

  const LongHorizonCalibrationReport({
    required this.totalSamples,
    required this.totalEvents,
    required this.openTailCensored,
    required this.accountsWithThreeWeeks,
    required this.totalAccounts,
    required this.horizonBuckets,
    required this.shadowProfileComparison,
    required this.next24hBenchmark,
  });

  Map<String, dynamic> toJson() => {
        'total_samples': totalSamples,
        'total_events': totalEvents,
        'open_tail_censored': openTailCensored,
        'accounts_with_three_weeks': accountsWithThreeWeeks,
        'total_accounts': totalAccounts,
        'horizon_buckets': [for (final b in horizonBuckets) b.toJson()],
        'shadow_profile_comparison': [
          for (final s in shadowProfileComparison) s.toJson(),
        ],
        'next_24h_benchmark': next24hBenchmark.toJson(),
      };
}

class _HorizonAccumulator {
  final List<double> shipped = [];
  final List<double> profile = [];
  final List<int> outcomes = [];
  final List<String> sampleEpisodes = [];
  final Set<String> episodes = {};
  final Set<String> exhaustedEpisodes = {};
}

/// Grades predictions at the real reset deadline across horizon buckets with no
/// 5h cap, tracks distinct reset episodes and open-tail censoring, and runs a
/// strictly causal rolling-origin comparison of the week-hour consumption
/// profile and 24h seasonal naive benchmark. Pure.
LongHorizonCalibrationReport horizonCalibrationAcross(
  Map<String, List<HeadroomBucket>> byProvider,
  int now, {
  int burnLookbackHours = kDefaultBurnLookbackHours,
  double spentFloor = kSpentHeadroomFloor,
  int bins = 10,
  bool includeProcessNoise = kDefaultIncludeProcessNoise,
  double profilePriorWeeks = kWeekHourConsumptionPriorWeeks,
  Duration tzOffset = Duration.zero,
}) {
  final accumulators = {
    for (final kind in HorizonBucketKind.values) kind: _HorizonAccumulator(),
  };
  var openTailCensored = 0;
  var accountsWithThreeWeeks = 0;
  var benchSamples = 0;
  var slopeErrSum = 0.0;
  var naiveErrSum = 0.0;

  for (final entry in byProvider.entries) {
    final series = entry.key;
    final usable = entry.value.where((b) => b.count > 0).toList()
      ..sort((a, b) => a.start.compareTo(b.start));
    if (hasMinimumHistoryWeeks(usable, weeks: 3)) {
      accountsWithThreeWeeks++;
    }
    if (usable.isEmpty) continue;

    final byStart = {for (final b in usable) b.start: b};
    final refillStarts = <int>[];
    for (var j = 1; j < usable.length; j++) {
      if (usable[j].mean - usable[j - 1].mean > kResetRefillJumpPercent) {
        refillStarts.add(usable[j].start);
      }
    }
    final profile = WeekHourConsumptionProfile(tzOffset: tzOffset);
    var refillCursor = 0;
    for (var i = 0; i < usable.length; i++) {
      if (i > 0) {
        profile.addTransition(usable[i - 1], usable[i]);
      }
      final t = usable[i].start;
      while (refillCursor < refillStarts.length &&
          refillStarts[refillCursor] <= t) {
        refillCursor++;
      }
      final nextReset = refillCursor < refillStarts.length
          ? refillStarts[refillCursor]
          : null;
      if (nextReset == null) {
        openTailCensored++;
        continue;
      }
      if (nextReset > now) continue;
      final horizonHours = (nextReset - t) / 3600.0;
      if (horizonHours <= 0) continue;
      final past = usable.sublist(0, i + 1);
      final burn = burnRateWithError(past, t, lookbackHours: burnLookbackHours);
      final pShipped = strandProbability(
        usable[i].mean,
        burn.perHour,
        burn.sePerHour,
        nextReset,
        t,
        processSd: includeProcessNoise ? burn.processSdPerHour : null,
      );
      if (pShipped == null) continue;
      final ahead =
          usable.where((b) => b.start > t && b.start <= nextReset).toList();
      if (ahead.isEmpty) continue;
      final outcome =
          ahead.any((b) => b.min <= spentFloor || b.exhausted > 0) ? 1 : 0;

      final expectedProfileBurn = profile.projectedBurn(
        t,
        nextReset,
        fallbackSlope: burn.perHour,
        priorWeeks: profilePriorWeeks,
      );
      final pProfile = strandProbabilityFromExpectedBurn(
            usable[i].mean,
            expectedProfileBurn,
            burn.sePerHour,
            nextReset,
            t,
            processSd: includeProcessNoise ? burn.processSdPerHour : null,
            allowZeroBurn: true,
          ) ??
          pShipped;

      final kind = HorizonBucketKind.classify(horizonHours);
      final acc = accumulators[kind]!;
      final episodeKey = '$series\u0000$nextReset';
      acc.shipped.add(pShipped);
      acc.profile.add(pProfile);
      acc.outcomes.add(outcome);
      acc.sampleEpisodes.add(episodeKey);
      acc.episodes.add(episodeKey);
      if (outcome == 1) acc.exhaustedEpisodes.add(episodeKey);

      final horizon24 = t + 24 * 3600;
      if (nextReset >= horizon24 && burn.perHour != null) {
        final target = byStart[horizon24];
        if (target != null) {
          final naiveRate = seasonalNaiveConsumptionRate(past, t, horizon24);
          if (naiveRate != null) {
            final actualDrop = math.max(0.0, usable[i].mean - target.mean);
            final slopePred = math.max(0.0, burn.perHour!) * 24.0;
            final naivePred = math.max(0.0, naiveRate) * 24.0;
            slopeErrSum += (actualDrop - slopePred).abs();
            naiveErrSum += (actualDrop - naivePred).abs();
            benchSamples++;
          }
        }
      }
    }
  }

  final bucketReports = <HorizonCalibrationBucket>[];
  final shadowReports = <HorizonShadowComparisonBucket>[];
  var totalSamples = 0;
  var totalEvents = 0;

  for (final kind in HorizonBucketKind.values) {
    final acc = accumulators[kind]!;
    final n = acc.shipped.length;
    totalSamples += n;
    if (n == 0) {
      bucketReports.add(HorizonCalibrationBucket(
        kind: kind,
        samples: 0,
        events: 0,
        distinctEpisodes: 0,
        distinctExhaustedEpisodes: 0,
      ));
      shadowReports.add(HorizonShadowComparisonBucket(
        kind: kind,
        pairedSamples: 0,
        distinctEpisodes: 0,
        distinctExhaustedEpisodes: 0,
      ));
      continue;
    }
    final scored = _score(
      _Samples(acc.shipped, acc.outcomes, const [], const [], 0),
      0,
      bins,
      blockKeys: acc.sampleEpisodes,
    );
    totalEvents += scored.events;
    var profileBrierSum = 0.0;
    for (var i = 0; i < n; i++) {
      final d = acc.profile[i] - acc.outcomes[i];
      profileBrierSum += d * d;
    }
    bucketReports.add(HorizonCalibrationBucket(
      kind: kind,
      samples: n,
      events: scored.events,
      distinctEpisodes: acc.episodes.length,
      distinctExhaustedEpisodes: acc.exhaustedEpisodes.length,
      baseRate: scored.baseRate,
      brier: scored.brier,
      brierSkill: scored.brierSkill,
      ece: scored.ece,
      equalMassEce: scored.equalMassEce,
      debiasedEce: scored.debiasedEce,
      brierBlockSe: scored.brierBlockSe,
      calibration: scored.calibration,
    ));
    shadowReports.add(HorizonShadowComparisonBucket(
      kind: kind,
      pairedSamples: n,
      distinctEpisodes: acc.episodes.length,
      distinctExhaustedEpisodes: acc.exhaustedEpisodes.length,
      shippedBrier: scored.brier,
      profileBrier: profileBrierSum / n,
    ));
  }

  return LongHorizonCalibrationReport(
    totalSamples: totalSamples,
    totalEvents: totalEvents,
    openTailCensored: openTailCensored,
    accountsWithThreeWeeks: accountsWithThreeWeeks,
    totalAccounts: byProvider.length,
    horizonBuckets: bucketReports,
    shadowProfileComparison: shadowReports,
    next24hBenchmark: Next24hConsumptionBenchmark(
      samples: benchSamples,
      slopeMae: benchSamples == 0 ? null : slopeErrSum / benchSamples,
      seasonalNaiveMae: benchSamples == 0 ? null : naiveErrSum / benchSamples,
    ),
  );
}
