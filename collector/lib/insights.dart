import 'dart:math' as math;

import 'models.dart';

/// Historical quota analytics over compact, mergeable aggregate buckets.
///
/// Storing every raw snapshot for 90 days is wasteful, so headroom samples are
/// folded into fixed hourly buckets. Each bucket is a monoid: two buckets
/// combine by adding their fields, so any date range is just the sum of its
/// buckets and finer buckets roll up into coarser ones without loss of the
/// statistics we report. All logic here is pure and side-effect free.

const int kBucketSpan = 3600; // one hour
const int kHistBins = 20; // 5 percent per bin across 0..100
const int kRetentionDays = 90;
const int kBurnShrinkagePriorSamples = 4;
const int kReliabilityShrinkagePriorSamples = 4;
const int kHeatmapShrinkagePriorSamples = 4;
const double kWeekHourConsumptionPriorWeeks = 3.0;

/// Aligns an epoch second to the start of its hour bucket.
int bucketStart(int epoch) => epoch - (epoch % kBucketSpan);

/// A non-negative int from a JSON number, or 0. Non-finite and negative values
/// collapse to 0 so a hostile bucket count/histogram cannot throw in `.toInt()`
/// or skew the aggregate.
int _nonNegInt(Object? v) {
  final d = finiteOrNull(v);
  return d == null || d < 0 ? 0 : d.toInt();
}

/// A histogram of exactly [kHistBins] non-negative counts. A stored array of a
/// different length (a corrupt file, or a future change to kHistBins) is padded
/// or truncated rather than kept as-is, so `add`'s bounded bin index can never
/// fall outside the list.
List<int> _fixedHist(Object? raw) {
  final out = List<int>.filled(kHistBins, 0);
  if (raw is List) {
    for (var i = 0; i < kHistBins && i < raw.length; i++) {
      out[i] = _nonNegInt(raw[i]);
    }
  }
  return out;
}

/// One hour of headroom samples reduced to a fixed-size aggregate.
///
/// Tracks enough to recover mean, variance, extremes, an approximate
/// distribution (the histogram), and how often the provider was spent, none of
/// which need the original samples.
class HeadroomBucket {
  final int start; // aligned hour start, epoch seconds
  int count;
  double sum; // sum of headroom percents
  double sumSq; // sum of squares, for variance
  double min;
  double max;
  int exhausted; // samples with headroom at or below the spent floor
  final List<int> hist; // kHistBins counts across headroom 0..100

  HeadroomBucket({
    required this.start,
    this.count = 0,
    this.sum = 0,
    this.sumSq = 0,
    this.min = double.infinity,
    this.max = double.negativeInfinity,
    this.exhausted = 0,
    List<int>? hist,
  }) : hist = hist ?? List<int>.filled(kHistBins, 0);

  /// Folds one headroom reading (0..100) into the bucket.
  void add(double headroom, {double spentFloor = kSpentHeadroomFloor}) {
    final h = headroom.clamp(0.0, 100.0);
    count++;
    sum += h;
    sumSq += h * h;
    if (h < min) min = h;
    if (h > max) max = h;
    if (h <= spentFloor) exhausted++;
    final bin = (h / (100 / kHistBins)).floor().clamp(0, kHistBins - 1);
    hist[bin]++;
  }

  double get mean => count == 0 ? 0 : sum / count;

  double get variance {
    if (count == 0) return 0;
    final v = (sumSq / count) - (mean * mean);
    return v < 0 ? 0 : v; // guard floating-point error
  }

  double get stddev => math.sqrt(variance);

  Map<String, dynamic> toJson() => {
        's': start,
        'n': count,
        'sum': sum,
        'sq': sumSq,
        'min': count == 0 || !min.isFinite ? null : min,
        'max': count == 0 || !max.isFinite ? null : max,
        'x': exhausted,
        'h': hist,
      };

  // Every numeric is read through [finiteOrNull] so a corrupt or hostile bucket
  // file (an Infinity sum, a NaN mean, or missing min/max on a non-empty entry)
  // can neither throw in `.toInt()` nor survive to crash `jsonEncode` when the
  // analytics are later serialized. A bad entry degrades to a harmless finite
  // bucket instead of losing the whole history file.
  factory HeadroomBucket.fromJson(Map<String, dynamic> j) {
    final count = _nonNegInt(j['n']);
    final sum = finiteOrNull(j['sum']) ?? 0.0;
    final sumSq = finiteOrNull(j['sq']) ?? 0.0;
    final fallback =
        count > 0 ? (sum / count).clamp(0.0, 100.0).toDouble() : null;
    final minVal = finiteOrNull(j['min']) ?? fallback ?? double.infinity;
    final maxVal =
        finiteOrNull(j['max']) ?? fallback ?? double.negativeInfinity;
    return HeadroomBucket(
      start: finiteOrNull(j['s'])?.toInt() ?? 0,
      count: count,
      sum: sum,
      sumSq: sumSq,
      min: minVal,
      max: maxVal,
      exhausted: _nonNegInt(j['x']),
      hist: _fixedHist(j['h']),
    );
  }
}

/// Sums a set of buckets into one aggregate (the monoid fold). The result
/// carries the earliest start; callers use it only for distribution stats.
HeadroomBucket mergeBuckets(Iterable<HeadroomBucket> buckets) {
  final hist = List<int>.filled(kHistBins, 0);
  var count = 0, exhausted = 0, start = 0x7fffffffffffffff;
  var sum = 0.0,
      sumSq = 0.0,
      min = double.infinity,
      max = double.negativeInfinity;
  for (final b in buckets) {
    if (b.count == 0) continue;
    count += b.count;
    sum += b.sum;
    sumSq += b.sumSq;
    exhausted += b.exhausted;
    if (b.min < min) min = b.min;
    if (b.max > max) max = b.max;
    if (b.start < start) start = b.start;
    for (var i = 0; i < kHistBins && i < b.hist.length; i++) {
      hist[i] += b.hist[i];
    }
  }
  return HeadroomBucket(
    start: count == 0 ? 0 : start,
    count: count,
    sum: sum,
    sumSq: sumSq,
    min: min,
    max: max,
    exhausted: exhausted,
    hist: hist,
  );
}

/// Approximate percentile (0..100) of headroom from a merged histogram, using
/// linear interpolation inside the bin the rank falls in. Returns null when
/// there are no samples.
double? percentile(HeadroomBucket agg, double p) {
  if (agg.count == 0) return null;
  final target = (p / 100) * agg.count;
  const binWidth = 100 / kHistBins;
  var cumulative = 0;
  for (var i = 0; i < kHistBins; i++) {
    final next = cumulative + agg.hist[i];
    if (next >= target) {
      final within =
          agg.hist[i] == 0 ? 0.0 : (target - cumulative) / agg.hist[i];
      return (i + within) * binWidth;
    }
    cumulative = next;
  }
  return 100;
}

/// Mean headroom per calendar-day-aligned bucket, oldest first. Used as the
/// series for trend fitting.
List<({int day, double mean})> dailyMeans(Iterable<HeadroomBucket> buckets) {
  final byDay = <int, HeadroomBucket>{};
  for (final b in buckets) {
    if (b.count == 0) continue;
    final day = b.start - (b.start % 86400);
    (byDay[day] ??= HeadroomBucket(start: day))
      ..count += b.count
      ..sum += b.sum;
  }
  final out = byDay.entries
      .map((e) => (day: e.key, mean: e.value.sum / e.value.count))
      .toList()
    ..sort((a, b) => a.day.compareTo(b.day));
  return out;
}

/// Current consecutive sampled-day streaks through the latest sample.
///
/// A usable day has at least one sample and no spent samples. A spent day has at
/// least one sample and every sample spent. Mixed days or gaps break both
/// streaks. The result is based on local calendar days after [tzOffset].
({int sampledDays, int usableDays, int spentDays}) currentDayStreaks(
  Iterable<HeadroomBucket> buckets, {
  Duration tzOffset = Duration.zero,
}) {
  final byDay = <int, ({int count, int exhausted})>{};
  final offset = tzOffset.inSeconds;
  for (final b in buckets) {
    if (b.count == 0) continue;
    final day = (b.start + offset) ~/ 86400;
    final existing = byDay[day];
    byDay[day] = (
      count: (existing?.count ?? 0) + b.count,
      exhausted: (existing?.exhausted ?? 0) + b.exhausted,
    );
  }
  if (byDay.isEmpty) return (sampledDays: 0, usableDays: 0, spentDays: 0);

  final latest = byDay.keys.reduce(math.max);
  var usable = 0;
  for (var day = latest;; day--) {
    final sampled = byDay[day];
    if (sampled == null || sampled.exhausted != 0) break;
    usable++;
  }

  var spent = 0;
  for (var day = latest;; day--) {
    final sampled = byDay[day];
    if (sampled == null ||
        sampled.count == 0 ||
        sampled.exhausted != sampled.count) {
      break;
    }
    spent++;
  }

  return (sampledDays: byDay.length, usableDays: usable, spentDays: spent);
}

/// One sampled local day for the contribution calendar.
///
/// The day start is the UTC epoch second corresponding to local midnight under
/// the supplied fixed [tzOffset]. The calendar is intentionally based on the
/// existing hourly aggregate buckets, not raw logs.
class ContributionDay {
  final int dayStart;
  final int samples;
  final double meanFreePercent;
  final int spentSamples;

  const ContributionDay({
    required this.dayStart,
    required this.samples,
    required this.meanFreePercent,
    required this.spentSamples,
  });

  double get usedPercent => (100 - meanFreePercent).clamp(0.0, 100.0);

  bool get spent => samples > 0 && spentSamples == samples;

  bool get mixed => spentSamples > 0 && spentSamples < samples;

  String get state {
    if (spent) return 'spent';
    if (mixed) return 'mixed';
    return 'usable';
  }

  /// ASCII intensity marker for compact terminal and markdown calendars.
  String get marker {
    if (spent) return 'x';
    if (mixed) return '!';
    final used = usedPercent;
    if (used >= 75) return '#';
    if (used >= 50) return '*';
    if (used >= 25) return '+';
    return '.';
  }

  int get intensity {
    if (spent) return 4;
    if (mixed) return 3;
    final used = usedPercent;
    if (used >= 75) return 4;
    if (used >= 50) return 3;
    if (used >= 25) return 2;
    if (used > 0) return 1;
    return 0;
  }

  Map<String, dynamic> toJson() => {
        'day_start': dayStart,
        'samples': samples,
        'mean_free_percent': double.parse(meanFreePercent.toStringAsFixed(2)),
        'spent_samples': spentSamples,
        'state': state,
        'intensity': intensity,
      };
}

/// Sampled local-day calendar, oldest first, capped to [maxDays].
List<ContributionDay> contributionCalendarDays(
  Iterable<HeadroomBucket> buckets, {
  Duration tzOffset = Duration.zero,
  int maxDays = kRetentionDays,
}) {
  final byDay = <int, ({int count, double sum, int exhausted})>{};
  final offset = tzOffset.inSeconds;
  for (final b in buckets) {
    if (b.count == 0) continue;
    final day = (b.start + offset) ~/ 86400;
    final existing = byDay[day];
    byDay[day] = (
      count: (existing?.count ?? 0) + b.count,
      sum: (existing?.sum ?? 0) + b.sum,
      exhausted: (existing?.exhausted ?? 0) + b.exhausted,
    );
  }
  final entries = byDay.entries.toList()
    ..sort((a, b) => a.key.compareTo(b.key));
  final capped = maxDays <= 0 || entries.length <= maxDays
      ? entries
      : entries.sublist(entries.length - maxDays);
  return [
    for (final entry in capped)
      ContributionDay(
        dayStart: entry.key * 86400 - offset,
        samples: entry.value.count,
        meanFreePercent: entry.value.sum / entry.value.count,
        spentSamples: entry.value.exhausted,
      ),
  ];
}

/// Legend for the [ContributionDay.marker] glyphs, light to heavy then the two
/// special states. Single source of truth so every surface (CLI stats, the
/// markdown report) describes the same glyph the same way.
const kContributionCalendarLegend = <(String, String)>[
  ('.', 'light'),
  ('+', 'moderate'),
  ('*', 'moderate-high'),
  ('#', 'heavy'),
  ('!', 'mixed'),
  ('x', 'spent'),
];

String contributionCalendarMarkers(
  List<ContributionDay> days, {
  int maxDays = kRetentionDays,
}) {
  if (days.isEmpty) return '';
  final visible = maxDays <= 0 || days.length <= maxDays
      ? days
      : days.sublist(days.length - maxDays);
  return visible.map((day) => day.marker).join();
}

/// Ordinary least squares fit of headroom against day index. Returns the slope
/// in percent-per-day, the intercept, and the coefficient of determination
/// (R squared, 0..1) as a confidence in the trend. Null with fewer than two
/// days of data.
({double slopePerDay, double intercept, double r2})? trend(
  List<({int day, double mean})> series,
) {
  if (series.length < 2) return null;
  final n = series.length;
  final x0 = series.first.day;
  final xs = series.map((e) => (e.day - x0) / 86400.0).toList();
  final ys = series.map((e) => e.mean).toList();
  final meanX = xs.reduce((a, b) => a + b) / n;
  final meanY = ys.reduce((a, b) => a + b) / n;
  var sxx = 0.0, sxy = 0.0, syy = 0.0;
  for (var i = 0; i < n; i++) {
    final dx = xs[i] - meanX, dy = ys[i] - meanY;
    sxx += dx * dx;
    sxy += dx * dy;
    syy += dy * dy;
  }
  if (sxx == 0) return null;
  final slope = sxy / sxx;
  final intercept = meanY - slope * meanX;
  final r2 = syy == 0 ? 1.0 : (sxy * sxy) / (sxx * syy);
  return (slopePerDay: slope, intercept: intercept, r2: r2);
}

/// Mean headroom by hour of day (local), length 24, null where no data. Reveals
/// the times a provider is typically tightest.
List<double?> hourOfDayProfile(
  Iterable<HeadroomBucket> buckets, {
  Duration tzOffset = Duration.zero,
}) {
  final sum = List<double>.filled(24, 0);
  final cnt = List<int>.filled(24, 0);
  final offsetSecs = tzOffset.inSeconds;
  for (final b in buckets) {
    if (b.count == 0) continue;
    final localHour = (((b.start + offsetSecs) % 86400) ~/ 3600) % 24;
    sum[localHour] += b.sum;
    cnt[localHour] += b.count;
  }
  return List<double?>.generate(
    24,
    (h) => cnt[h] == 0 ? null : sum[h] / cnt[h],
  );
}

/// Recent burn rate: how fast headroom is being drawn down, in percent of quota
/// per hour, estimated by least squares over the most recent [lookbackHours] of
/// hourly means. Positive means consuming; zero or negative means flat or
/// recovering. Null with fewer than two recent buckets.
double? burnRatePerHour(
  List<HeadroomBucket> buckets,
  int now, {
  int lookbackHours = 6,
}) =>
    burnRateWithError(buckets, now, lookbackHours: lookbackHours).perHour;

/// A single-step rise in headroom this large (percentage points, between two
/// time-adjacent buckets) is a window refill - a reset, scheduled or a redeemed
/// bonus - not the gradual give-back of a rolling window. The threshold is
/// deliberately conservative: a rolling window returns headroom slowly (bounded
/// by its refill rate, well under this in one step), so it is never mistaken for
/// a reset, while a real reset restores a large fraction of the cap at once and
/// clears it easily.
const double kResetRefillJumpPercent = 40;

/// Recent burn rate with an uncertainty estimate, from the last [lookbackHours]
/// of hourly buckets. Returns the burn (percent of quota per hour; negative when
/// headroom is easing) as the negated least-squares slope of headroom over time,
/// the standard error of that slope (`se = sqrt( (SSR / (n - 2)) / Sxx )`, the
/// textbook OLS slope error; null with fewer than three points, where it is
/// undefined), the sample standard deviation of hourly depletion increments
/// (`processSdPerHour`, null with fewer than three points), and the sample
/// count.
///
/// Reset-aware: it fits only the current draw-down run. If a refill (a headroom
/// jump over [kResetRefillJumpPercent]) falls inside the lookback, the fit
/// starts after it, so a mid-window reset is not read as "recovering" (a
/// spurious negative burn) and does not corrupt the runway. Pure.
BurnStat burnRateWithError(
  List<HeadroomBucket> buckets,
  int now, {
  int lookbackHours = 6,
}) {
  final cutoff = now - lookbackHours * 3600;
  final recent =
      (buckets.where((b) => b.count > 0 && b.start >= cutoff).toList()
        ..sort((a, b) => a.start.compareTo(b.start)));
  // Restrict to the current draw-down run: everything after the last refill.
  var runStart = 0;
  for (var i = 1; i < recent.length; i++) {
    if (recent[i].mean - recent[i - 1].mean > kResetRefillJumpPercent) {
      runStart = i;
    }
  }
  final run = runStart == 0 ? recent : recent.sublist(runStart);
  final n = run.length;
  if (n < 2) return BurnStat(samples: n);
  final x0 = run.first.start;
  var sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0, syy = 0.0;
  for (final b in run) {
    final x = (b.start - x0) / 3600.0;
    final y = b.mean;
    sx += x;
    sy += y;
    sxx += x * x;
    sxy += x * y;
    syy += y * y;
  }
  final sxxC = sxx - sx * sx / n; // centered sum of squares in x
  if (sxxC <= 0) return BurnStat(samples: n);
  final slope = (sxy - sx * sy / n) / sxxC;
  double? se;
  double? processSd;
  if (n >= 3) {
    final syyC = syy - sy * sy / n;
    final ssr = (syyC - slope * slope * sxxC).clamp(0.0, double.infinity);
    se = math.sqrt(ssr / (n - 2) / sxxC);
    // Estimate hourly increment standard deviation s_d within the draw-down run.
    // For equal 1h steps this is the exact sample sd of hourly drops
    // (run[i-1].mean - run[i].mean); for multi-hour gaps we normalize each
    // residual by sqrt(dt) so Brownian diffusion variance stays on a per-hour
    // scale.
    final steps = <({double drop, double dt})>[];
    var totalDrop = 0.0;
    var totalDt = 0.0;
    for (var i = 1; i < run.length; i++) {
      final dt = (run[i].start - run[i - 1].start) / 3600.0;
      if (dt <= 0) continue;
      final drop = run[i - 1].mean - run[i].mean;
      steps.add((drop: drop, dt: dt));
      totalDrop += drop;
      totalDt += dt;
    }
    if (steps.length >= 2 && totalDt > 0) {
      final meanRate = totalDrop / totalDt;
      var sumSq = 0.0;
      for (final step in steps) {
        final normalized =
            (step.drop - meanRate * step.dt) / math.sqrt(step.dt);
        sumSq += normalized * normalized;
      }
      processSd = math.sqrt(sumSq / (steps.length - 1));
    }
  }
  return BurnStat(
    perHour: -slope,
    sePerHour: se,
    processSdPerHour: processSd,
    samples: n,
  );
}

/// Classifies a quota window's nominal period for burn-rate shrinkage pooling.
///
/// Burn is expressed in percent of that window per hour, so 5-hour windows and
/// weekly windows sit on different scales and must not share a shrinkage pool.
/// Returns null when the window has no recognized nominal length so unknown
/// windows stay unshrunk rather than pooling across mismatched scales.
String? burnShrinkageWindowClass(QuotaWindow? window) {
  if (window == null) return null;
  final raw = window.label.toLowerCase().trim();
  if (raw.isEmpty) return null;
  // Strip trailing parenthetical qualifiers such as "5h (models)".
  final base = raw.replaceFirst(RegExp(r'\s*\([^)]*\)\s*$'), '').trim();
  final slug = base.replaceAll(RegExp(r'[^a-z0-9]+'), '');
  switch (slug) {
    case '5h' || '5hour' || 'fivehour' || 'session':
      return '5h';
    case 'daily' || '1d' || '1day' || '24h' || '24hour':
      return 'daily';
    case 'weekly' || '7d' || '7day' || '168h':
      return 'weekly';
    case 'monthly' || '30d' || '30day':
      return 'monthly';
  }
  final hours = RegExp(r'^(\d+)(?:h|hr|hrs|hour|hours)$').firstMatch(slug);
  if (hours != null) {
    final value = int.tryParse(hours.group(1)!);
    if (value != null && value > 0) {
      if (value == 24) return 'daily';
      if (value == 168) return 'weekly';
      return '${value}h';
    }
  }
  final days = RegExp(r'^(\d+)(?:d|day|days)$').firstMatch(slug);
  if (days != null) {
    final value = int.tryParse(days.group(1)!);
    if (value != null && value > 0) {
      if (value == 1) return 'daily';
      if (value == 7) return 'weekly';
      if (value == 30) return 'monthly';
      return '${value}d';
    }
  }
  return null;
}

/// Empirical-Bayes shrinkage for recent burn estimates.
///
/// Each fitted provider/account burn is partially pooled toward the
/// sample-weighted mean of its window class (or the whole map when
/// [windowClassByKey] is omitted). Thin histories move more; large histories
/// mostly speak for themselves. A class shrinks only when it has at least three
/// usable members; entries with an unknown (null) class or a smaller class stay
/// unshrunk. Never invents a burn estimate for a stat with no fitted slope, and
/// keeps the original sample count so routing confidence still reflects how
/// much direct history the candidate has.
Map<String, BurnStat> shrinkBurnStats(
  Map<String, BurnStat> stats, {
  int priorSamples = kBurnShrinkagePriorSamples,
  Map<String, String?>? windowClassByKey,
}) {
  if (priorSamples <= 0) return Map<String, BurnStat>.of(stats);
  if (windowClassByKey == null) {
    return _shrinkBurnPool(stats, priorSamples: priorSamples);
  }
  final byClass = <String, Map<String, BurnStat>>{};
  final result = Map<String, BurnStat>.of(stats);
  for (final entry in stats.entries) {
    final windowClass = windowClassByKey[entry.key];
    if (windowClass == null || windowClass.isEmpty) continue;
    (byClass[windowClass] ??= <String, BurnStat>{})[entry.key] = entry.value;
  }
  for (final pool in byClass.values) {
    result.addAll(_shrinkBurnPool(pool, priorSamples: priorSamples));
  }
  return result;
}

Map<String, BurnStat> _shrinkBurnPool(
  Map<String, BurnStat> stats, {
  required int priorSamples,
}) {
  final usable = stats.entries.where((entry) {
    final burn = entry.value.perHour;
    return burn != null && burn.isFinite && entry.value.samples > 0;
  }).toList();
  if (usable.length < 3) return Map<String, BurnStat>.of(stats);

  var totalWeight = 0.0;
  var weightedBurn = 0.0;
  for (final entry in usable) {
    final weight = entry.value.samples.toDouble();
    totalWeight += weight;
    weightedBurn += entry.value.perHour! * weight;
  }
  if (totalWeight <= 0) return Map<String, BurnStat>.of(stats);
  final poolMean = weightedBurn / totalWeight;

  var between = 0.0;
  for (final entry in usable) {
    final diff = entry.value.perHour! - poolMean;
    between += entry.value.samples * diff * diff;
  }
  final betweenStd = math.sqrt(between / totalWeight);

  return {
    for (final entry in stats.entries)
      entry.key: _shrinkBurnStat(
        entry.value,
        poolMean,
        betweenStd,
        priorSamples,
      ),
  };
}

BurnStat _shrinkBurnStat(
  BurnStat stat,
  double poolMean,
  double betweenStd,
  int priorSamples,
) {
  final burn = stat.perHour;
  if (burn == null || !burn.isFinite || stat.samples <= 0) return stat;
  final directWeight = stat.samples / (stat.samples + priorSamples);
  final shrunk = directWeight * burn + (1 - directWeight) * poolMean;
  final se = stat.sePerHour ??
      (betweenStd > 0
          ? betweenStd / math.sqrt(stat.samples + priorSamples)
          : null);
  return BurnStat(
    perHour: shrunk,
    sePerHour: se,
    processSdPerHour: stat.processSdPerHour,
    samples: stat.samples,
  );
}

/// Beta-binomial shrinkage for provider/account reliability rates.
///
/// Reliability is a success rate: samples above the spent floor over total
/// samples. Thin histories are partially pooled toward the current fleet rate,
/// while mature histories mostly keep their direct observation. Unknown
/// reliability stays unknown, and the helper waits for a real pool before it
/// changes anything.
Map<String, Insights> shrinkInsightsReliability(
  Map<String, Insights> insights, {
  int priorSamples = kReliabilityShrinkagePriorSamples,
}) {
  if (priorSamples <= 0) return Map<String, Insights>.of(insights);
  final usable = insights.entries.where((entry) {
    final reliability = entry.value.reliability;
    return reliability != null &&
        reliability.isFinite &&
        entry.value.samples > 0;
  }).toList();
  if (usable.length < 3) return Map<String, Insights>.of(insights);

  var totalSamples = 0;
  var successes = 0.0;
  for (final entry in usable) {
    final samples = entry.value.samples;
    final reliability = entry.value.reliability!.clamp(0.0, 1.0).toDouble();
    totalSamples += samples;
    successes += reliability * samples;
  }
  if (totalSamples <= 0) return Map<String, Insights>.of(insights);
  final poolRate = successes / totalSamples;

  return {
    for (final entry in insights.entries)
      entry.key: _shrinkInsightsReliability(
        entry.value,
        poolRate,
        priorSamples,
      ),
  };
}

Insights _shrinkInsightsReliability(
  Insights insights,
  double poolRate,
  int priorSamples,
) {
  final reliability = insights.reliability;
  if (reliability == null || !reliability.isFinite || insights.samples <= 0) {
    return insights;
  }
  final observed = reliability.clamp(0.0, 1.0).toDouble();
  final shrunk = (observed * insights.samples + poolRate * priorSamples) /
      (insights.samples + priorSamples);
  return _insightsWithReliability(insights, shrunk);
}

Insights _insightsWithReliability(Insights insights, double reliability) =>
    Insights(
      samples: insights.samples,
      spanDays: insights.spanDays,
      sampledDays: insights.sampledDays,
      mean: insights.mean,
      stddev: insights.stddev,
      p10: insights.p10,
      p50: insights.p50,
      p90: insights.p90,
      reliability: reliability,
      trendPerDay: insights.trendPerDay,
      trendConfidence: insights.trendConfidence,
      tightestHour: insights.tightestHour,
      tightestDay: insights.tightestDay,
      usableDayStreak: insights.usableDayStreak,
      spentDayStreak: insights.spentDayStreak,
      contributionCalendar: insights.contributionCalendar,
      bestTimeWindows: insights.bestTimeWindows,
      burnPerHour: insights.burnPerHour,
      burnSePerHour: insights.burnSePerHour,
    );

/// Mean headroom by local day of week (0 = Monday .. 6 = Sunday), null where no
/// data. Surfaces which days a provider runs tightest.
List<double?> dayOfWeekProfile(
  Iterable<HeadroomBucket> buckets, {
  Duration tzOffset = Duration.zero,
}) {
  final sum = List<double>.filled(7, 0);
  final cnt = List<int>.filled(7, 0);
  final off = tzOffset.inSeconds;
  for (final b in buckets) {
    if (b.count == 0) continue;
    // 1970-01-01 was a Thursday (weekday index 3 in a Mon..Sun scale).
    final day = (((b.start + off) ~/ 86400) + 3) % 7;
    sum[day] += b.sum;
    cnt[day] += b.count;
  }
  return List<double?>.generate(7, (d) => cnt[d] == 0 ? null : sum[d] / cnt[d]);
}

/// Mean headroom for every (weekday, hour) cell as a 7x24 grid, rows Monday..
/// Sunday and columns 0..23 local hour. Null cells have no data. This is the
/// "best time to run" map: where the grid is greenest, the provider is usually
/// freest. None of the comparable tools show both dimensions at once.
List<List<double?>> weekHourHeatmap(
  Iterable<HeadroomBucket> buckets, {
  Duration tzOffset = Duration.zero,
}) {
  final agg = _weekHourAggregates(buckets, tzOffset);
  return List.generate(
    7,
    (d) => List<double?>.generate(
      24,
      (h) => agg.count[d][h] == 0 ? null : agg.sum[d][h] / agg.count[d][h],
    ),
  );
}

/// A smoothed weekday/hour heatmap over the same 7x24 torus as
/// [weekHourHeatmap]. The smoothing is conservative: a target cell is populated
/// only when nearby sampled cells provide enough support, so sparse history does
/// not masquerade as a precise weekly pattern.
List<List<double?>> smoothedWeekHourHeatmap(
  Iterable<HeadroomBucket> buckets, {
  Duration tzOffset = Duration.zero,
  int dayRadius = 1,
  int hourRadius = 2,
  double daySigma = 0.75,
  double hourSigma = 1.25,
  int minSupportSamples = 2,
  int minSupportCells = 2,
}) {
  final agg = _weekHourAggregates(buckets, tzOffset);
  return List.generate(
    7,
    (day) => List<double?>.generate(
      24,
      (hour) => _smoothedCell(
        agg,
        day,
        hour,
        dayRadius: dayRadius,
        hourRadius: hourRadius,
        daySigma: daySigma,
        hourSigma: hourSigma,
        minSupportSamples: minSupportSamples,
        minSupportCells: minSupportCells,
      )?.meanFreePercent,
    ),
  );
}

const _weekdayLabels = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];

/// One populated local weekday/hour cell from the sampled history heatmap.
class WeekHourWindow {
  /// 0 = Monday .. 6 = Sunday.
  final int dayOfWeek;

  /// Local hour of day, 0..23.
  final int hour;

  final int samples;
  final double meanFreePercent;
  final double? smoothedFreePercent;
  final double? usableRate;
  final double? shrunkUsableRate;
  final int supportSamples;
  final int supportCells;

  const WeekHourWindow({
    required this.dayOfWeek,
    required this.hour,
    required this.samples,
    required this.meanFreePercent,
    this.smoothedFreePercent,
    this.usableRate,
    this.shrunkUsableRate,
    this.supportSamples = 0,
    this.supportCells = 0,
  });

  String get dayLabel => _weekdayLabels[dayOfWeek % 7];

  String get timeLabel => '$dayLabel ${hour.toString().padLeft(2, '0')}:00';

  double get scoreFreePercent => smoothedFreePercent ?? meanFreePercent;

  double get schedulingScore {
    final usable = (shrunkUsableRate ?? usableRate ?? 1).clamp(0.0, 1.0);
    return scoreFreePercent * usable;
  }

  String get summary {
    final smooth = smoothedFreePercent;
    final usable = shrunkUsableRate;
    final usableText = usable == null || usable >= 0.995
        ? ''
        : ', usable ~${(usable * 100).round()}%';
    if (smooth == null) {
      return '$timeLabel (${meanFreePercent.round()}% free, n=$samples'
          '$usableText)';
    }
    return '$timeLabel (~${smooth.round()}% free, '
        'raw ${meanFreePercent.round()}%, n=$samples, '
        'support=$supportSamples$usableText)';
  }

  Map<String, dynamic> toJson() => {
        'day_of_week': dayOfWeek,
        'day_label': dayLabel,
        'hour_local': hour,
        'samples': samples,
        'mean_free_percent': double.parse(meanFreePercent.toStringAsFixed(2)),
        if (smoothedFreePercent != null)
          'smoothed_free_percent':
              double.parse(smoothedFreePercent!.toStringAsFixed(2)),
        if (usableRate != null)
          'usable_rate': double.parse(usableRate!.toStringAsFixed(4)),
        if (shrunkUsableRate != null)
          'shrunk_usable_rate':
              double.parse(shrunkUsableRate!.toStringAsFixed(4)),
        'scheduling_score': double.parse(schedulingScore.toStringAsFixed(2)),
        if (supportSamples > 0) 'support_samples': supportSamples,
        if (supportCells > 0) 'support_cells': supportCells,
        'label': timeLabel,
      };
}

class WeekHourScheduleHint {
  final WeekHourWindow window;
  final int scheduledAt;
  final int waitSeconds;
  final int resetsAt;

  const WeekHourScheduleHint({
    required this.window,
    required this.scheduledAt,
    required this.waitSeconds,
    required this.resetsAt,
  });

  String get summary {
    final score = window.smoothedFreePercent == null
        ? '${window.meanFreePercent.round()}%'
        : '~${window.smoothedFreePercent!.round()}%';
    return '${window.timeLabel} in ${_compactWait(waitSeconds)} '
        '($score free before reset)';
  }

  Map<String, dynamic> toJson() => {
        'scheduled_at': scheduledAt,
        'wait_seconds': waitSeconds,
        'resets_at': resetsAt,
        'window': window.toJson(),
        'label': window.timeLabel,
        'summary': summary,
      };
}

/// Populated local weekday/hour cells, sorted Monday..Sunday then 00..23.
List<WeekHourWindow> weekHourWindows(
  Iterable<HeadroomBucket> buckets, {
  Duration tzOffset = Duration.zero,
}) {
  final agg = _weekHourAggregates(buckets, tzOffset);
  return _weekHourWindowsFromAggregates(agg);
}

/// Populated local weekday/hour cells with a neighborhood-smoothed score when
/// enough nearby samples exist. Raw `meanFreePercent` remains the observed
/// evidence; `smoothedFreePercent` is the scheduling score.
List<WeekHourWindow> smoothedWeekHourWindows(
  Iterable<HeadroomBucket> buckets, {
  Duration tzOffset = Duration.zero,
  int dayRadius = 1,
  int hourRadius = 2,
  double daySigma = 0.75,
  double hourSigma = 1.25,
  int minSupportSamples = 2,
  int minSupportCells = 2,
}) {
  final agg = _weekHourAggregates(buckets, tzOffset);
  return _weekHourWindowsFromAggregates(
    agg,
    smoothed: (day, hour) => _smoothedCell(
      agg,
      day,
      hour,
      dayRadius: dayRadius,
      hourRadius: hourRadius,
      daySigma: daySigma,
      hourSigma: hourSigma,
      minSupportSamples: minSupportSamples,
      minSupportCells: minSupportCells,
    ),
  );
}

List<WeekHourWindow> _weekHourWindowsFromAggregates(
  _WeekHourAggregates agg, {
  _SmoothedWeekHourCell? Function(int day, int hour)? smoothed,
}) {
  final out = <WeekHourWindow>[];
  final usablePoolRate = _weekHourUsablePoolRate(agg);
  for (var day = 0; day < 7; day++) {
    for (var hour = 0; hour < 24; hour++) {
      final samples = agg.count[day][hour];
      if (samples == 0) continue;
      final score = smoothed?.call(day, hour);
      final usable = agg.usable[day][hour];
      final usableRate = usable / samples;
      out.add(
        WeekHourWindow(
          dayOfWeek: day,
          hour: hour,
          samples: samples,
          meanFreePercent: agg.sum[day][hour] / samples,
          smoothedFreePercent: score?.meanFreePercent,
          usableRate: usableRate,
          shrunkUsableRate: _shrunkWeekHourUsableRate(
            usable,
            samples,
            usablePoolRate,
          ),
          supportSamples: score?.supportSamples ?? 0,
          supportCells: score?.supportCells ?? 0,
        ),
      );
    }
  }
  return out;
}

/// Highest-headroom sampled local weekday/hour windows.
///
/// Cells with at least [minSamples] win when any exist; otherwise sparse history
/// falls back to ranking every populated cell so the caller can still show the
/// best available evidence with its sample count.
List<WeekHourWindow> bestWeekHourWindows(
  Iterable<HeadroomBucket> buckets, {
  Duration tzOffset = Duration.zero,
  int limit = 3,
  int minSamples = 2,
}) {
  if (limit <= 0) return const [];
  final all = smoothedWeekHourWindows(
    buckets,
    tzOffset: tzOffset,
    minSupportSamples: minSamples,
  );
  if (all.isEmpty) return const [];
  final smoothedEligible = all
      .where((cell) =>
          cell.samples >= minSamples && cell.smoothedFreePercent != null)
      .toList();
  final eligible = smoothedEligible.isNotEmpty
      ? smoothedEligible
      : all.where((cell) => cell.samples >= minSamples).toList();
  final ranked = (eligible.isEmpty ? all : eligible).toList()
    ..sort((a, b) {
      final score = b.schedulingScore.compareTo(a.schedulingScore);
      if (score != 0) return score;
      final free = b.scoreFreePercent.compareTo(a.scoreFreePercent);
      if (free != 0) return free;
      final samples = b.samples.compareTo(a.samples);
      if (samples != 0) return samples;
      final support = b.supportSamples.compareTo(a.supportSamples);
      if (support != 0) return support;
      final day = a.dayOfWeek.compareTo(b.dayOfWeek);
      if (day != 0) return day;
      return a.hour.compareTo(b.hour);
    });
  return ranked.take(limit).toList();
}

/// Nearest high-headroom weekly slot before the active reset boundary.
///
/// The input [windows] must already be ranked by scheduling quality, typically
/// from [bestWeekHourWindows]. The returned slot is the next occurrence of one
/// of those high-quality weekly cells that starts before [resetsAt].
WeekHourScheduleHint? weekHourScheduleHint(
  List<WeekHourWindow> windows,
  int now, {
  required int? resetsAt,
  Duration tzOffset = Duration.zero,
  int candidateLimit = 6,
}) {
  if (windows.isEmpty || resetsAt == null || resetsAt <= now) return null;
  final candidates = <WeekHourScheduleHint>[];
  final limit = candidateLimit < 0 ? 0 : candidateLimit;
  for (final window in windows.take(limit)) {
    final scheduledAt = _nextWeekHourOccurrence(
      window,
      now,
      tzOffset: tzOffset,
    );
    if (scheduledAt >= resetsAt) continue;
    candidates.add(
      WeekHourScheduleHint(
        window: window,
        scheduledAt: scheduledAt,
        waitSeconds: scheduledAt - now,
        resetsAt: resetsAt,
      ),
    );
  }
  if (candidates.isEmpty) return null;
  candidates.sort((a, b) {
    final wait = a.scheduledAt.compareTo(b.scheduledAt);
    if (wait != 0) return wait;
    final score = b.window.schedulingScore.compareTo(a.window.schedulingScore);
    if (score != 0) return score;
    return b.window.samples.compareTo(a.window.samples);
  });
  return candidates.first;
}

class _WeekHourAggregates {
  final List<List<double>> sum;
  final List<List<int>> count;
  final List<List<int>> usable;

  const _WeekHourAggregates(this.sum, this.count, this.usable);
}

class _SmoothedWeekHourCell {
  final double meanFreePercent;
  final int supportSamples;
  final int supportCells;

  const _SmoothedWeekHourCell({
    required this.meanFreePercent,
    required this.supportSamples,
    required this.supportCells,
  });
}

_WeekHourAggregates _weekHourAggregates(
  Iterable<HeadroomBucket> buckets,
  Duration tzOffset,
) {
  final sum = List.generate(7, (_) => List<double>.filled(24, 0));
  final cnt = List.generate(7, (_) => List<int>.filled(24, 0));
  final usable = List.generate(7, (_) => List<int>.filled(24, 0));
  final off = tzOffset.inSeconds;
  for (final b in buckets) {
    if (b.count == 0) continue;
    final local = b.start + off;
    final day = (((local ~/ 86400) + 3) % 7);
    final hour = (local % 86400) ~/ 3600;
    sum[day][hour] += b.sum;
    cnt[day][hour] += b.count;
    usable[day][hour] += (b.count - b.exhausted).clamp(0, b.count).toInt();
  }
  return _WeekHourAggregates(sum, cnt, usable);
}

double? _weekHourUsablePoolRate(_WeekHourAggregates agg) {
  var cells = 0;
  var samples = 0;
  var usable = 0;
  for (var day = 0; day < 7; day++) {
    for (var hour = 0; hour < 24; hour++) {
      final count = agg.count[day][hour];
      if (count == 0) continue;
      cells++;
      samples += count;
      usable += agg.usable[day][hour];
    }
  }
  if (cells < 3 || samples == 0) return null;
  return usable / samples;
}

double? _shrunkWeekHourUsableRate(
  int usable,
  int samples,
  double? poolRate, {
  int priorSamples = kHeatmapShrinkagePriorSamples,
}) {
  if (samples <= 0 || poolRate == null || priorSamples <= 0) return null;
  final priorSuccesses = poolRate.clamp(0.0, 1.0) * priorSamples;
  return (usable + priorSuccesses) / (samples + priorSamples);
}

_SmoothedWeekHourCell? _smoothedCell(
  _WeekHourAggregates agg,
  int targetDay,
  int targetHour, {
  required int dayRadius,
  required int hourRadius,
  required double daySigma,
  required double hourSigma,
  required int minSupportSamples,
  required int minSupportCells,
}) {
  var weightedSum = 0.0;
  var weightTotal = 0.0;
  var supportSamples = 0;
  var supportCells = 0;

  for (var dd = -dayRadius; dd <= dayRadius; dd++) {
    final day = (targetDay + dd) % 7;
    final wrappedDay = day < 0 ? day + 7 : day;
    for (var dh = -hourRadius; dh <= hourRadius; dh++) {
      final hour = (targetHour + dh) % 24;
      final wrappedHour = hour < 0 ? hour + 24 : hour;
      final samples = agg.count[wrappedDay][wrappedHour];
      if (samples == 0) continue;
      final weight = math.exp(
        -0.5 *
            ((dd.abs() / daySigma) * (dd.abs() / daySigma) +
                (dh.abs() / hourSigma) * (dh.abs() / hourSigma)),
      );
      weightedSum += agg.sum[wrappedDay][wrappedHour] * weight;
      weightTotal += samples * weight;
      supportSamples += samples;
      supportCells++;
    }
  }

  if (weightTotal == 0 ||
      supportSamples < minSupportSamples ||
      supportCells < minSupportCells) {
    return null;
  }
  return _SmoothedWeekHourCell(
    meanFreePercent: weightedSum / weightTotal,
    supportSamples: supportSamples,
    supportCells: supportCells,
  );
}

int _nextWeekHourOccurrence(
  WeekHourWindow window,
  int now, {
  required Duration tzOffset,
}) {
  const weekSeconds = 7 * 86400;
  final offset = tzOffset.inSeconds;
  final localNow = now + offset;
  final currentHourStart = localNow - (localNow % 3600);
  final currentDay = (((currentHourStart ~/ 86400) + 3) % 7);
  final currentHour = (currentHourStart % 86400) ~/ 3600;
  final currentWeekHour = currentDay * 24 + currentHour;
  final targetWeekHour = (window.dayOfWeek % 7) * 24 + window.hour;
  var hoursAhead = targetWeekHour - currentWeekHour;
  if (hoursAhead < 0) hoursAhead += 7 * 24;
  var localTarget = currentHourStart + hoursAhead * 3600;
  var utcTarget = localTarget - offset;
  if (utcTarget < now) {
    localTarget += weekSeconds;
    utcTarget = localTarget - offset;
  }
  return utcTarget;
}

String _compactWait(int seconds) {
  if (seconds <= 0) return 'now';
  final days = seconds ~/ 86400;
  final hours = (seconds % 86400) ~/ 3600;
  final minutes = (seconds % 3600) ~/ 60;
  if (days > 0) return '${days}d${hours}h';
  if (hours > 0) return '${hours}h${minutes}m';
  return '${math.max(1, minutes)}m';
}

/// A forward-looking pace read for the current rolling window: how fast quota is
/// being spent and whether the user is on track to exhaust it early or leave it
/// unused before the reset. Pure result of [computePace].
class Pace {
  /// Percent of quota consumed per hour (>= 0).
  final double burnPerHour;

  /// Hours until headroom reaches zero at the current burn, null when not
  /// drawing down.
  final double? runwayHours;

  /// Projected percent used at the next reset (0..100), null when unknown.
  final double? projectedUsedAtReset;

  /// Hours the window is on track to run dry before its reset (> 0 means it
  /// will exhaust early), null when it will not exhaust.
  final double? hoursEarlyExhaust;

  /// Percent of quota on track to expire unused at reset, null when none.
  final double? wastedAtReset;

  /// One-line human read.
  final String verdict;

  const Pace({
    required this.burnPerHour,
    required this.runwayHours,
    required this.projectedUsedAtReset,
    required this.hoursEarlyExhaust,
    required this.wastedAtReset,
    required this.verdict,
  });

  Map<String, dynamic> toJson() => {
        'burn_percent_per_hour': double.parse(burnPerHour.toStringAsFixed(2)),
        'runway_hours': runwayHours,
        'projected_used_at_reset': projectedUsedAtReset,
        'hours_early_exhaust': hoursEarlyExhaust,
        'wasted_at_reset': wastedAtReset,
        'verdict': verdict,
      };
}

/// Projects the current rolling window forward. [headroom] is the live remaining
/// percent, [resetsAt] the binding window reset (epoch seconds, may be null),
/// [burnPerHour] the recent burn estimate, [now] the current epoch.
Pace? computePace({
  required double headroom,
  required int? resetsAt,
  required double? burnPerHour,
  required int now,
}) {
  if (burnPerHour == null) return null;
  final burn = burnPerHour < 0 ? 0.0 : burnPerHour;
  String fmtH(double h) {
    final totalMins = (h * 60).round();
    if (totalMins < 60) return '${totalMins}m';
    final hh = totalMins ~/ 60;
    final mm = totalMins % 60;
    return mm == 0 ? '${hh}h' : '${hh}h${mm}m';
  }

  if (burn < 0.2) {
    if (resetsAt == null || resetsAt <= now) {
      return const Pace(
        burnPerHour: 0,
        runwayHours: null,
        projectedUsedAtReset: null,
        hoursEarlyExhaust: null,
        wastedAtReset: null,
        verdict: 'steady; not drawing down right now',
      );
    }
    final toReset = (resetsAt - now) / 3600.0;
    final used = (100 - headroom).clamp(0.0, 100.0).toDouble();
    final projected = (used + burn * toReset).clamp(0.0, 100.0).toDouble();
    final wasted = (100 - projected).clamp(0.0, 100.0).toDouble();
    return Pace(
      burnPerHour: 0,
      runwayHours: null,
      projectedUsedAtReset: projected,
      hoursEarlyExhaust: null,
      wastedAtReset: wasted,
      verdict: 'steady; not drawing down right now',
    );
  }
  final runway = headroom / burn;
  if (resetsAt == null || resetsAt <= now) {
    return Pace(
      burnPerHour: burn,
      runwayHours: runway,
      projectedUsedAtReset: null,
      hoursEarlyExhaust: null,
      wastedAtReset: null,
      verdict: 'about ${fmtH(runway)} of runway at this pace',
    );
  }
  final toReset = (resetsAt - now) / 3600.0;
  final used = 100 - headroom;
  final projected = (used + burn * toReset).clamp(0.0, 100.0);
  if (runway < toReset) {
    final early = toReset - runway;
    return Pace(
      burnPerHour: burn,
      runwayHours: runway,
      projectedUsedAtReset: 100,
      hoursEarlyExhaust: early,
      wastedAtReset: null,
      verdict:
          'on pace to run dry ~${fmtH(early)} before reset; spread work or slow down',
    );
  }
  final wasted = 100 - projected;
  return Pace(
    burnPerHour: burn,
    runwayHours: runway,
    projectedUsedAtReset: projected,
    hoursEarlyExhaust: null,
    wastedAtReset: wasted,
    verdict:
        'on pace to use ${projected.round()}% by reset; ~${wasted.round()}% would expire unused',
  );
}

/// Cross-provider ("portfolio") read: which subscriptions you lean on and which
/// you barely touch, to spot ones worth downgrading or cancelling. Pure result
/// of [portfolioInsight].
class PortfolioInsight {
  /// Providers ranked by typical peak usage, heaviest first.
  final List<({String provider, double peakUsed, int spanDays})> ranked;

  /// Providers used so little over a meaningful span that a lower tier may do.
  final List<({String provider, double peakUsed})> underused;

  const PortfolioInsight({required this.ranked, required this.underused});

  ({String provider, double peakUsed, int spanDays})? get mostUsed =>
      ranked.isEmpty ? null : ranked.first;
  ({String provider, double peakUsed, int spanDays})? get leastUsed =>
      ranked.isEmpty ? null : ranked.last;

  Map<String, dynamic> toJson() => {
        'ranked': [
          for (final r in ranked)
            {
              'provider': r.provider,
              'typical_peak_used': r.peakUsed,
              'span_days': r.spanDays,
            },
        ],
        'underused': [
          for (final u in underused)
            {'provider': u.provider, 'typical_peak_used': u.peakUsed},
        ],
      };
}

/// Ranks metered providers by how hard they are typically pushed and flags ones
/// barely used. A provider counts as underused when its typical peak usage is
/// below [underusedPeak] percent and it has at least [minDays] of history (so a
/// brand-new account is not prematurely flagged).
PortfolioInsight portfolioInsight(
  Map<String, Insights> byProvider, {
  double underusedPeak = 25,
  int minDays = 7,
}) {
  final entries = <({String provider, double peakUsed, int spanDays})>[];
  byProvider.forEach((provider, ins) {
    final peak = ins.typicalPeakUsed;
    if (peak != null && ins.samples > 0) {
      entries.add((provider: provider, peakUsed: peak, spanDays: ins.spanDays));
    }
  });
  entries.sort((a, b) => b.peakUsed.compareTo(a.peakUsed));
  final underused = [
    for (final e in entries)
      if (e.peakUsed < underusedPeak && e.spanDays >= minDays)
        (provider: e.provider, peakUsed: e.peakUsed),
  ];
  return PortfolioInsight(ranked: entries, underused: underused);
}

/// Caller-supplied candidate plan tier for explicit tier-fit analysis.
///
/// [capPercentOfCurrent] is the candidate quota cap as a percent of the
/// currently observed plan capacity. A lower tier might be 50, the current
/// tier is usually 100, and an upgrade might be 200. Prices are optional and
/// never inferred by quotabot.
class TierPlanOption {
  final String name;
  final double capPercentOfCurrent;
  final double? monthlyPrice;

  const TierPlanOption({
    required this.name,
    required this.capPercentOfCurrent,
    this.monthlyPrice,
  });

  Map<String, dynamic> toJson() => {
        'name': name,
        'cap_percent_of_current': capPercentOfCurrent,
        if (monthlyPrice != null) 'monthly_price': monthlyPrice,
      };
}

/// Observed fit for one explicit plan tier against local quota history.
class TierFit {
  final String name;
  final double capPercentOfCurrent;
  final double breachProbability;
  final double? breachUpperBound;
  final int windows;
  final int sampleCount;
  final bool meetsRiskTolerance;
  final bool censored;
  final double? monthlyPrice;
  final double? monthlyDelta;

  const TierFit({
    required this.name,
    required this.capPercentOfCurrent,
    required this.breachProbability,
    this.breachUpperBound,
    this.windows = 0,
    required this.sampleCount,
    required this.meetsRiskTolerance,
    this.censored = false,
    this.monthlyPrice,
    this.monthlyDelta,
  });

  Map<String, dynamic> toJson() => {
        'name': name,
        'cap_percent_of_current': capPercentOfCurrent,
        'breach_probability': breachProbability,
        if (breachUpperBound != null) 'breach_upper_bound': breachUpperBound,
        'windows': windows,
        'sample_count': sampleCount,
        'meets_risk_tolerance': meetsRiskTolerance,
        if (censored) 'censored': true,
        if (monthlyPrice != null) 'monthly_price': monthlyPrice,
        if (monthlyDelta != null) 'monthly_delta': monthlyDelta,
      };
}

/// Tier-fit result for one provider/account history.
class TierFitAnalysis {
  final double maxBreachProbability;
  final int windows;
  final int sampleCount;
  final bool insufficientWindows;
  final List<TierFit> options;
  final TierFit? recommended;

  const TierFitAnalysis({
    required this.maxBreachProbability,
    this.windows = 0,
    required this.sampleCount,
    this.insufficientWindows = false,
    required this.options,
    required this.recommended,
  });

  Map<String, dynamic> toJson() => {
        'max_breach_probability': maxBreachProbability,
        'windows': windows,
        'sample_count': sampleCount,
        if (insufficientWindows) 'insufficient_windows': true,
        'recommended': recommended?.toJson(),
        'options': options.map((option) => option.toJson()).toList(),
      };
}

typedef _UsageWindowSummary = ({double peakUsed, bool hitCurrentCap});

/// Segments hourly buckets into usage windows separated by refill jumps over
/// [kResetRefillJumpPercent], returning each window's peak usage and whether it
/// hit the current plan cap (which censors larger candidate plans).
List<_UsageWindowSummary> _segmentUsageWindows(List<HeadroomBucket> buckets) {
  final sorted = buckets.where((b) => b.count > 0).toList()
    ..sort((a, b) => a.start.compareTo(b.start));
  if (sorted.isEmpty) return const [];
  final out = <_UsageWindowSummary>[];
  var minHeadroom = sorted.first.min.isFinite
      ? sorted.first.min.clamp(0.0, 100.0).toDouble()
      : sorted.first.mean.clamp(0.0, 100.0).toDouble();
  var hitCap = minHeadroom <= kSpentHeadroomFloor || sorted.first.exhausted > 0;
  for (var i = 1; i < sorted.length; i++) {
    final prev = sorted[i - 1];
    final curr = sorted[i];
    if (curr.mean - prev.mean > kResetRefillJumpPercent) {
      out.add((
        peakUsed: (100.0 - minHeadroom).clamp(0.0, 100.0).toDouble(),
        hitCurrentCap: hitCap,
      ));
      minHeadroom = curr.min.isFinite
          ? curr.min.clamp(0.0, 100.0).toDouble()
          : curr.mean.clamp(0.0, 100.0).toDouble();
      hitCap = minHeadroom <= kSpentHeadroomFloor || curr.exhausted > 0;
    } else {
      final h = curr.min.isFinite
          ? curr.min.clamp(0.0, 100.0).toDouble()
          : curr.mean.clamp(0.0, 100.0).toDouble();
      if (h < minHeadroom) minHeadroom = h;
      if (h <= kSpentHeadroomFloor || curr.exhausted > 0) hitCap = true;
    }
  }
  out.add((
    peakUsed: (100.0 - minHeadroom).clamp(0.0, 100.0).toDouble(),
    hitCurrentCap: hitCap,
  ));
  return out;
}

/// Exact one-sided Clopper-Pearson upper confidence bound (default 95%,
/// `alpha = 0.05`) for `k` breaches in `n` observed windows.
double? clopperPearsonUpperBound(int k, int n, {double alpha = 0.05}) {
  if (n <= 0 || alpha <= 0 || alpha >= 1) return null;
  if (k >= n) return 1.0;
  if (k <= 0) {
    return (1.0 - math.pow(alpha, 1.0 / n)).clamp(0.0, 1.0).toDouble();
  }
  // Solve P(Binomial(n, p) <= k) = alpha by bisection on [k/n, 1].
  var lo = k / n;
  var hi = 1.0;
  for (var iter = 0; iter < 64; iter++) {
    final mid = 0.5 * (lo + hi);
    if (_binomialCdf(k, n, mid) > alpha) {
      lo = mid;
    } else {
      hi = mid;
    }
  }
  return hi.clamp(0.0, 1.0).toDouble();
}

double _binomialCdf(int k, int n, double p) {
  if (k < 0) return 0.0;
  if (k >= n) return 1.0;
  if (p <= 0.0) return 1.0;
  if (p >= 1.0) return 0.0;
  final logP = math.log(p);
  final logQ = math.log(1.0 - p);
  final logNFact = _logGamma(n + 1.0);
  if (k <= n ~/ 2) {
    var sum = 0.0;
    for (var j = 0; j <= k; j++) {
      final logTerm = logNFact -
          _logGamma(j + 1.0) -
          _logGamma(n - j + 1.0) +
          j * logP +
          (n - j) * logQ;
      sum += math.exp(logTerm);
    }
    return sum.clamp(0.0, 1.0).toDouble();
  }
  var upper = 0.0;
  for (var j = k + 1; j <= n; j++) {
    final logTerm = logNFact -
        _logGamma(j + 1.0) -
        _logGamma(n - j + 1.0) +
        j * logP +
        (n - j) * logQ;
    upper += math.exp(logTerm);
  }
  return (1.0 - upper).clamp(0.0, 1.0).toDouble();
}

/// Lanczos approximation to `ln(Gamma(z))` for positive real `z`.
double _logGamma(double z) {
  const coefficients = <double>[
    0.99999999999980993,
    676.5203681218851,
    -1259.1392167224028,
    771.32342877765313,
    -176.61502916214059,
    12.507343278686905,
    -0.13857109526572012,
    9.9843695780195716e-6,
    1.5056327351493116e-7,
  ];
  final x = z - 1.0;
  var acc = coefficients[0];
  for (var i = 1; i < coefficients.length; i++) {
    acc += coefficients[i] / (x + i);
  }
  final t = x + 7.5;
  return 0.5 * math.log(2.0 * math.pi) +
      (x + 0.5) * math.log(t) -
      t +
      math.log(acc);
}

/// Fits explicit plan-tier candidates to local headroom history.
///
/// Segments history into windows at refills and evaluates each window's peak
/// usage against candidate caps, certifying a recommendation only when the
/// one-sided 95% Clopper-Pearson upper bound on breach probability stays within
/// [maxBreachProbability]. Windows that hit the current cap are censored for
/// larger candidate plans (`cap > 100`). This is a secondary FinOps-style
/// advisory, not routing input. It never guesses provider prices or plan caps;
/// callers must provide those values.
TierFitAnalysis tierFitAnalysis(
  List<HeadroomBucket> buckets,
  List<TierPlanOption> plans, {
  double maxBreachProbability = 0.05,
  double? currentMonthlyPrice,
}) {
  final used = buckets.where((bucket) => bucket.count > 0).toList();
  final agg = mergeBuckets(used);
  final windows = _segmentUsageWindows(used);
  final risk = maxBreachProbability.isFinite
      ? maxBreachProbability.clamp(0.0, 1.0).toDouble()
      : 0.05;
  final fits = [
    for (final plan in plans)
      _fitTierPlan(
        windows,
        agg.count,
        plan,
        maxBreachProbability: risk,
        currentMonthlyPrice: currentMonthlyPrice,
      ),
  ];
  final eligible =
      fits.where((fit) => fit.meetsRiskTolerance).toList(growable: false);
  final recommended = _recommendedTier(eligible);
  final insufficientWindows = recommended == null &&
      windows.isNotEmpty &&
      fits.any(
        (fit) => !fit.censored && fit.breachProbability <= risk,
      );
  return TierFitAnalysis(
    maxBreachProbability: risk,
    windows: windows.length,
    sampleCount: agg.count,
    insufficientWindows: insufficientWindows,
    options: fits,
    recommended: recommended,
  );
}

TierFit _fitTierPlan(
  List<_UsageWindowSummary> windows,
  int sampleCount,
  TierPlanOption plan, {
  required double maxBreachProbability,
  double? currentMonthlyPrice,
}) {
  final cap = plan.capPercentOfCurrent.isFinite
      ? plan.capPercentOfCurrent.clamp(0.0, 1000.0).toDouble()
      : 0.0;
  final n = windows.length;
  final censored = cap > 100.0 && windows.any((window) => window.hitCurrentCap);
  var breaches = 0;
  if (!censored) {
    for (final window in windows) {
      if (window.peakUsed > cap) breaches++;
    }
  }
  final breach = n == 0 ? 0.0 : breaches / n;
  final upperBound = censored ? null : clopperPearsonUpperBound(breaches, n);
  final delta = plan.monthlyPrice == null || currentMonthlyPrice == null
      ? null
      : plan.monthlyPrice! - currentMonthlyPrice;
  return TierFit(
    name: plan.name,
    capPercentOfCurrent: cap,
    breachProbability: breach,
    breachUpperBound: upperBound,
    windows: n,
    sampleCount: sampleCount,
    meetsRiskTolerance: n > 0 &&
        !censored &&
        upperBound != null &&
        upperBound <= maxBreachProbability,
    censored: censored,
    monthlyPrice: plan.monthlyPrice,
    monthlyDelta: delta,
  );
}

TierFit? _recommendedTier(List<TierFit> eligible) {
  if (eligible.isEmpty) return null;
  final priced = eligible.every((fit) => fit.monthlyPrice != null);
  final ranked = List<TierFit>.of(eligible)
    ..sort((a, b) {
      if (priced) {
        final byPrice = a.monthlyPrice!.compareTo(b.monthlyPrice!);
        if (byPrice != 0) return byPrice;
      }
      final byCap = a.capPercentOfCurrent.compareTo(b.capPercentOfCurrent);
      if (byCap != 0) return byCap;
      return a.name.compareTo(b.name);
    });
  return ranked.first;
}

/// A computed analytics summary for one provider over a window of buckets.
class Insights {
  final int samples;
  final int spanDays;
  final int sampledDays;
  final double? mean;
  final double? stddev;
  final double? p10;
  final double? p50;
  final double? p90;

  /// Fraction of samples above the spent floor (1 - spent rate), 0..1.
  final double? reliability;

  /// Headroom drift in percent per day, with R squared confidence, when there
  /// are at least two days of data.
  final double? trendPerDay;
  final double? trendConfidence;

  /// Local hour of day (0..23) at which headroom is typically lowest, or null.
  final int? tightestHour;

  /// Local day of week (0 = Monday .. 6 = Sunday) that runs tightest, or null.
  final int? tightestDay;

  /// Consecutive sampled local days through the latest sample with no spent
  /// readings. Gaps or mixed days break the streak.
  final int usableDayStreak;

  /// Consecutive sampled local days through the latest sample where every
  /// reading was spent. Gaps or mixed days break the streak.
  final int spentDayStreak;

  /// Oldest-first sampled local days for compact contribution-calendar views.
  final List<ContributionDay> contributionCalendar;

  /// Highest-headroom sampled local weekday/hour windows for scheduling.
  final List<WeekHourWindow> bestTimeWindows;

  /// Recent burn rate in percent of quota per hour (>= 0), null when unknown.
  final double? burnPerHour;

  /// Standard error of [burnPerHour] (same units), null with fewer than three
  /// recent points where it is undefined. Carried so a consumer can turn the
  /// burn into a strand probability instead of a point estimate.
  final double? burnSePerHour;

  /// Typical peak usage per cycle: the 90th percentile of used percent
  /// (100 - p10 free). How high usage usually climbs.
  double? get typicalPeakUsed => p10 == null ? null : 100 - p10!;

  /// Typical unused headroom at the tight end (the p10 of free). Money left on
  /// the table if a cycle ends here.
  double? get typicalUnused => p10;

  const Insights({
    required this.samples,
    required this.spanDays,
    this.sampledDays = 0,
    this.mean,
    this.stddev,
    this.p10,
    this.p50,
    this.p90,
    this.reliability,
    this.trendPerDay,
    this.trendConfidence,
    this.tightestHour,
    this.tightestDay,
    this.usableDayStreak = 0,
    this.spentDayStreak = 0,
    this.contributionCalendar = const [],
    this.bestTimeWindows = const [],
    this.burnPerHour,
    this.burnSePerHour,
  });

  /// Computes insights from a provider's bucket series. [now] bounds the window
  /// and [tzOffset] localizes the hour-of-day profile (defaults to UTC).
  factory Insights.from(
    List<HeadroomBucket> buckets,
    int now, {
    Duration tzOffset = Duration.zero,
  }) {
    final used = buckets.where((b) => b.count > 0).toList();
    if (used.isEmpty) {
      return const Insights(samples: 0, spanDays: 0);
    }
    final agg = mergeBuckets(used);
    final earliest = used.map((b) => b.start).reduce(math.min);
    final spanDays = ((now - earliest) / 86400).ceil().clamp(1, kRetentionDays);
    final t = trend(dailyMeans(used));
    final tightest = _argMin(hourOfDayProfile(used, tzOffset: tzOffset));
    final tightestDay = _argMin(dayOfWeekProfile(used, tzOffset: tzOffset));
    final streaks = currentDayStreaks(used, tzOffset: tzOffset);
    final calendar = contributionCalendarDays(used, tzOffset: tzOffset);
    final bestTime = bestWeekHourWindows(used, tzOffset: tzOffset);
    final burn = burnRateWithError(used, now);
    return Insights(
      samples: agg.count,
      spanDays: spanDays,
      sampledDays: streaks.sampledDays,
      mean: agg.mean,
      stddev: agg.stddev,
      p10: percentile(agg, 10),
      p50: percentile(agg, 50),
      p90: percentile(agg, 90),
      reliability: 1 - (agg.exhausted / agg.count),
      trendPerDay: t?.slopePerDay,
      trendConfidence: t?.r2,
      tightestHour: tightest,
      tightestDay: tightestDay,
      usableDayStreak: streaks.usableDays,
      spentDayStreak: streaks.spentDays,
      contributionCalendar: calendar,
      bestTimeWindows: bestTime,
      burnPerHour: burn.perHour,
      burnSePerHour: burn.sePerHour,
    );
  }

  /// Index of the smallest non-null entry, or null when all are null.
  static int? _argMin(List<double?> values) {
    int? idx;
    double worst = double.infinity;
    for (var i = 0; i < values.length; i++) {
      final v = values[i];
      if (v != null && v < worst) {
        worst = v;
        idx = i;
      }
    }
    return idx;
  }

  Map<String, dynamic> toJson() => {
        'samples': samples,
        'span_days': spanDays,
        'sampled_days': sampledDays,
        'mean_free_percent': mean,
        'stddev': stddev,
        'p10_free': p10,
        'p50_free': p50,
        'p90_free': p90,
        'reliability': reliability,
        'trend_percent_per_day': trendPerDay,
        'trend_confidence_r2': trendConfidence,
        'tightest_hour_local': tightestHour,
        'tightest_day_local': tightestDay,
        'usable_day_streak': usableDayStreak,
        'spent_day_streak': spentDayStreak,
        'contribution_calendar':
            contributionCalendar.map((day) => day.toJson()).toList(),
        'best_time_windows':
            bestTimeWindows.map((window) => window.toJson()).toList(),
        'burn_percent_per_hour': burnPerHour,
        'burn_se_percent_per_hour': burnSePerHour,
        'typical_peak_used': typicalPeakUsed,
        'typical_unused': typicalUnused,
      };
}

int _weekdayIndexUtcOrShifted(int epoch) => ((epoch / 86400.0).floor() + 3) % 7;

int _hourOfDayUtcOrShifted(int epoch) => (epoch % 86400) ~/ 3600;

/// Average non-negative hourly consumption rate across local `(weekday, hour)`
/// cells built from headroom bucket deltas while skipping refill jumps.
///
/// Shrinking toward [fallbackSlope] recovers the shipped 6h OLS burn when
/// cell history is empty (`n == 0`).
class WeekHourConsumptionProfile {
  final List<List<double>> _sumRate;
  final List<List<int>> _count;
  final Duration tzOffset;
  final double maxGapHours;

  WeekHourConsumptionProfile({
    this.tzOffset = Duration.zero,
    this.maxGapHours = 6.0,
  })  : _sumRate = List.generate(7, (_) => List<double>.filled(24, 0.0)),
        _count = List.generate(7, (_) => List<int>.filled(24, 0));

  factory WeekHourConsumptionProfile.fromBuckets(
    Iterable<HeadroomBucket> buckets, {
    Duration tzOffset = Duration.zero,
    double maxGapHours = 6.0,
  }) {
    final profile = WeekHourConsumptionProfile(
      tzOffset: tzOffset,
      maxGapHours: maxGapHours,
    );
    final usable = buckets.where((b) => b.count > 0).toList()
      ..sort((a, b) => a.start.compareTo(b.start));
    for (var i = 1; i < usable.length; i++) {
      profile.addTransition(usable[i - 1], usable[i]);
    }
    return profile;
  }

  /// Incorporates one sequential pair `(prev, curr)` from sorted usable buckets,
  /// skipping refill jumps above [kResetRefillJumpPercent] and gaps over
  /// [maxGapHours].
  void addTransition(HeadroomBucket prev, HeadroomBucket curr) {
    if (prev.count == 0 || curr.count == 0) return;
    final dtHours = (curr.start - prev.start) / 3600.0;
    if (dtHours <= 0 || dtHours > maxGapHours) return;
    if (curr.mean - prev.mean > kResetRefillJumpPercent) return;
    final rate = math.max(0.0, (prev.mean - curr.mean) / dtHours);
    final off = tzOffset.inSeconds;
    final wholeHours = dtHours.round().clamp(1, 24);
    for (var step = 0; step < wholeHours; step++) {
      final shifted = prev.start + step * kBucketSpan + off;
      final day = _weekdayIndexUtcOrShifted(shifted);
      final hour = _hourOfDayUtcOrShifted(shifted);
      _sumRate[day][hour] += rate;
      _count[day][hour]++;
    }
  }

  int cellCount(int dayOfWeek, int hour) => _count[dayOfWeek % 7][hour % 24];

  double? rawCellRate(int dayOfWeek, int hour) {
    final d = dayOfWeek % 7;
    final h = hour % 24;
    final n = _count[d][h];
    return n == 0 ? null : _sumRate[d][h] / n;
  }

  /// Cell consumption rate shrunk toward [fallbackSlope]. When [cellCount] is
  /// zero, returns [fallbackSlope] identically.
  double? blendedHourlyRate(
    int dayOfWeek,
    int hour, {
    required double? fallbackSlope,
    double priorWeeks = kWeekHourConsumptionPriorWeeks,
  }) {
    if (fallbackSlope == null || !fallbackSlope.isFinite) return null;
    final d = dayOfWeek % 7;
    final h = hour % 24;
    final n = _count[d][h];
    if (n == 0 || priorWeeks < 0) return fallbackSlope;
    final cellMean = _sumRate[d][h] / n;
    final weight = n / (n + priorWeeks);
    return weight * cellMean + (1.0 - weight) * fallbackSlope;
  }

  /// Integrates blended hourly consumption rates across `[startEpoch, endEpoch)`.
  /// Reduces exactly to `fallbackSlope * T` when cells are empty.
  double? projectedBurn(
    int startEpoch,
    int endEpoch, {
    required double? fallbackSlope,
    double priorWeeks = kWeekHourConsumptionPriorWeeks,
  }) {
    if (fallbackSlope == null ||
        !fallbackSlope.isFinite ||
        endEpoch <= startEpoch) {
      return null;
    }
    var cursor = startEpoch;
    var total = 0.0;
    final off = tzOffset.inSeconds;
    while (cursor < endEpoch) {
      final shifted = cursor + off;
      final rem = shifted % kBucketSpan;
      final toHourEnd = kBucketSpan - rem;
      final nextStop =
          cursor + toHourEnd < endEpoch ? cursor + toHourEnd : endEpoch;
      final stepHours = (nextStop - cursor) / 3600.0;
      final day = _weekdayIndexUtcOrShifted(shifted);
      final hour = _hourOfDayUtcOrShifted(shifted);
      final rate = blendedHourlyRate(
        day,
        hour,
        fallbackSlope: fallbackSlope,
        priorWeeks: priorWeeks,
      );
      if (rate == null) return null;
      total += rate * stepHours;
      cursor = nextStop;
    }
    return total;
  }
}

/// Seasonal naive hourly consumption benchmark from the exact same time window
/// 7 days earlier (`[startEpoch - 7d, endEpoch - 7d)`). Skips refill jumps and
/// returns null when fewer than 2 non-refill pairs exist in the prior-week
/// span.
double? seasonalNaiveConsumptionRate(
  List<HeadroomBucket> sortedUsable,
  int startEpoch,
  int endEpoch, {
  double maxGapHours = 6.0,
}) {
  if (endEpoch <= startEpoch || sortedUsable.length < 2) return null;
  const weekSeconds = 7 * 86400;
  final lagStart = startEpoch - weekSeconds;
  final lagEnd = endEpoch - weekSeconds;
  var totalDrop = 0.0;
  var totalHours = 0.0;
  var transitions = 0;
  for (var i = 1; i < sortedUsable.length; i++) {
    final prev = sortedUsable[i - 1];
    final curr = sortedUsable[i];
    if (prev.start < lagStart || curr.start > lagEnd) continue;
    final dtHours = (curr.start - prev.start) / 3600.0;
    if (dtHours <= 0 || dtHours > maxGapHours) continue;
    if (curr.mean - prev.mean > kResetRefillJumpPercent) continue;
    totalDrop += math.max(0.0, prev.mean - curr.mean);
    totalHours += dtHours;
    transitions++;
  }
  if (transitions < 2 || totalHours <= 0) return null;
  return totalDrop / totalHours;
}

/// True when usable buckets span at least [weeks] full weeks.
bool hasMinimumHistoryWeeks(
  Iterable<HeadroomBucket> buckets, {
  int weeks = 3,
}) {
  int? minStart;
  int? maxStart;
  for (final b in buckets) {
    if (b.count == 0) continue;
    minStart = minStart == null ? b.start : math.min(minStart, b.start);
    maxStart = maxStart == null ? b.start : math.max(maxStart, b.start);
  }
  if (minStart == null || maxStart == null) return false;
  return maxStart - minStart >= weeks * 7 * 86400;
}
