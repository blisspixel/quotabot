part of '../../calibration.dart';

const _hour = 3600;
const _day = 24 * _hour;
const _horizon = 5 * _hour;
// Prefer the shipped lookback on a tie.
const _lookbacks = [kDefaultBurnLookbackHours, 3, 12, 24];

/// Immutable routing policy specification for offline rolling-origin
/// comparison. Never modifies live default routing scores or parameters.
class RollingRoutingPolicy {
  final String id;
  final double riskZ;
  final double comfortThreshold;
  final bool quotaStretch;
  final double quotaStretchThreshold;
  final bool preferLocal;
  final double leadHours;
  final int burnLookbackHours;
  final bool useRollingLookback;

  const RollingRoutingPolicy({
    required this.id,
    this.riskZ = 0.0,
    this.comfortThreshold = kDefaultComfortThreshold,
    this.quotaStretch = false,
    this.quotaStretchThreshold = kDefaultQuotaStretchThreshold,
    this.preferLocal = false,
    this.leadHours = 1.0,
    this.burnLookbackHours = kDefaultBurnLookbackHours,
    this.useRollingLookback = false,
  });
}

/// Default shadow policy suite compared against the shipped balanced baseline.
const List<RollingRoutingPolicy> kDefaultRollingRoutingPolicies = [
  RollingRoutingPolicy(id: 'balanced'),
  RollingRoutingPolicy(id: 'balanced_risk_z128', riskZ: 1.28),
  RollingRoutingPolicy(
    id: 'quota_stretch',
    quotaStretch: true,
    quotaStretchThreshold: kDefaultQuotaStretchThreshold,
  ),
  RollingRoutingPolicy(id: 'local_first', preferLocal: true),
];

class _DayLoss {
  final sums = {for (final hours in _lookbacks) hours: 0.0};
  final fallbacks = {for (final hours in _lookbacks) hours: 0};
  int samples = 0;
}

class _PolicyDayCounts {
  int stalls = 0;
  int fallbacks = 0;
  double strandedQuota = 0.0;
}

class _SanitizedSeries {
  final String key;
  final String provider;
  final String account;
  final List<HeadroomBucket> buckets;
  final Map<int, int> indexByStart;

  _SanitizedSeries({
    required this.key,
    required this.provider,
    required this.account,
    required this.buckets,
    required this.indexByStart,
  });
}

List<HeadroomBucket> _sanitizeSeries(List<HeadroomBucket> raw, int now) {
  final series = raw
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
  return series;
}

({String provider, String account}) _splitSeriesKey(String key) {
  final colon = key.indexOf(':');
  if (colon > 0 && colon < key.length - 1) {
    return (
      provider: key.substring(0, colon),
      account: key.substring(colon + 1),
    );
  }
  return (provider: key, account: 'default');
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

/// Unspent headroom above [kSpentHeadroomFloor] immediately before an observed
/// refill within the evaluation horizon, or 0.0 when no refill occurred.
double _preRefillUnspent(List<HeadroomBucket> series, int index) {
  for (var h = 1; h <= _horizon ~/ _hour; h++) {
    if (index + h >= series.length) return 0.0;
    final next = series[index + h];
    final previous = series[index + h - 1];
    if (next.start - previous.start != _hour) return 0.0;
    if (next.mean - previous.mean > kResetRefillJumpPercent) {
      final remaining = previous.mean.clamp(0.0, 100.0).toDouble();
      return remaining > kSpentHeadroomFloor ? remaining : 0.0;
    }
  }
  return 0.0;
}

/// Sample-weighted day-clustered standard error for paired per-day differences.
double _clusteredBlockSe(
  List<({int count, double sum})> differences,
  double delta,
  int total,
) {
  final n = differences.length;
  var residualSquares = 0.0;
  for (final block in differences) {
    final residual = block.sum - block.count * delta;
    residualSquares += residual * residual;
  }
  return math.sqrt(n / (n - 1) * residualSquares) / total;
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
    final series = _sanitizeSeries(byProvider[provider]!, now);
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
      'improvement_block_se': _clusteredBlockSe(differences, delta, total),
  };
}

/// Shadow rolling-origin paired comparison of routing policies over recorded
/// headroom histories. Every policy runs through [suggestRoute] on identical
/// embargoed UTC-day decision frames without changing live default scores.
///
/// Tracks three deterministic outcomes per decision frame:
/// - stalls: the chosen subscription exhausted within the 5h horizon before a
///   refill, or no usable route existed.
/// - fallbacks: the policy used local fallback or had no comfortable
///   subscription route.
/// - stranded quota: pre-refill unspent headroom (above [kSpentHeadroomFloor])
///   on available subscriptions that reset within the 5h horizon and were not
///   selected at that decision hour.
Map<String, Object> rollingOriginPolicyEvaluation(
  Map<String, List<HeadroomBucket>> byProvider,
  int now, {
  List<RollingRoutingPolicy> policies = kDefaultRollingRoutingPolicies,
  bool includeLocalFallback = true,
  int minDaySamples = kMinCalibrationValidationSamples,
}) {
  if (policies.isEmpty) {
    throw ArgumentError.value(policies, 'policies', 'must not be empty');
  }
  if (minDaySamples <= 0) {
    throw ArgumentError.value(
      minDaySamples,
      'minDaySamples',
      'must be positive',
    );
  }
  final seenPolicyIds = <String>{};
  for (final policy in policies) {
    if (policy.id.trim().isEmpty || !seenPolicyIds.add(policy.id)) {
      throw ArgumentError.value(
        policy.id,
        'policies',
        'policy ids must be non-empty and unique',
      );
    }
  }

  final baselineId = policies.first.id;
  final sanitized = <_SanitizedSeries>[];
  final timestampsByDay = <int, Set<int>>{};
  for (final key in byProvider.keys.toList()..sort()) {
    final buckets = _sanitizeSeries(byProvider[key]!, now);
    if (buckets.isEmpty) continue;
    final parts = _splitSeriesKey(key);
    final indexByStart = <int, int>{};
    for (var i = 0; i < buckets.length; i++) {
      final t = buckets[i].start;
      indexByStart[t] = i;
      final day = t ~/ _day * _day;
      // Omit the open day and embargo decisions crossing a fold boundary.
      if (day + _day > now || t + _horizon + _hour > day + _day) continue;
      timestampsByDay.putIfAbsent(day, () => <int>{}).add(t);
    }
    sanitized.add(
      _SanitizedSeries(
        key: key,
        provider: parts.provider,
        account: parts.account,
        buckets: buckets,
        indexByStart: indexByStart,
      ),
    );
  }

  final anyRollingLookback = policies.any((p) => p.useRollingLookback);
  final burnTraining = _DayLoss();
  final folds = <Map<String, Object>>[];
  var totalSamples = 0;
  final totalStalls = {for (final p in policies) p.id: 0};
  final totalFallbacks = {for (final p in policies) p.id: 0};
  final totalStranded = {for (final p in policies) p.id: 0.0};
  final stallReductionDiffs = {
    for (final p in policies)
      if (p.id != baselineId) p.id: <({int count, double sum})>[],
  };
  final fallbackDeltaDiffs = {
    for (final p in policies)
      if (p.id != baselineId) p.id: <({int count, double sum})>[],
  };
  final strandedDeltaDiffs = {
    for (final p in policies)
      if (p.id != baselineId) p.id: <({int count, double sum})>[],
  };

  for (final day in timestampsByDay.keys.toList()..sort()) {
    var frozenLookback = kDefaultBurnLookbackHours;
    if (anyRollingLookback &&
        burnTraining.samples >= kMinCalibrationFitSamples) {
      for (final hours in _lookbacks) {
        if (burnTraining.sums[hours]! < burnTraining.sums[frozenLookback]!) {
          frozenLookback = hours;
        }
      }
    }

    final dayBurnLoss = _DayLoss();
    final dayCounts = {
      for (final p in policies) p.id: _PolicyDayCounts(),
    };
    var daySamples = 0;
    final dayTimes = timestampsByDay[day]!.toList()..sort();

    for (final t in dayTimes) {
      final resolvable = <({
        _SanitizedSeries series,
        int index,
        int outcome,
        double preRefill,
        ProviderQuota quota,
        String quotaKey,
      })>[];
      for (final series in sanitized) {
        final idx = series.indexByStart[t];
        if (idx == null) continue;
        final outcome = _outcome(series.buckets, idx);
        if (outcome == null) continue;
        final bucket = series.buckets[idx];
        final quota = ProviderQuota(
          provider: series.provider,
          displayName: series.key,
          account: series.account,
          asOf: t,
          windows: [
            QuotaWindow(
              label: '5h',
              usedPercent: (100.0 - bucket.mean).clamp(0.0, 100.0).toDouble(),
            ),
          ],
        );
        resolvable.add((
          series: series,
          index: idx,
          outcome: outcome,
          preRefill: _preRefillUnspent(series.buckets, idx),
          quota: quota,
          quotaKey: quotaIdentityKeyFor(quota),
        ));
      }
      if (resolvable.isEmpty) continue;

      final distinctLookbacks = <int>{
        for (final policy in policies)
          policy.useRollingLookback ? frozenLookback : policy.burnLookbackHours,
      };
      final burnStatsByLookback = <int, Map<String, BurnStat>>{
        for (final hours in distinctLookbacks) hours: <String, BurnStat>{},
      };
      final burnRatesByLookback = <int, Map<String, double?>>{
        for (final hours in distinctLookbacks) hours: <String, double?>{},
      };

      for (final item in resolvable) {
        final past = item.series.buckets.sublist(
          math.max(0, item.index - 24),
          item.index + 1,
        );
        for (final hours in distinctLookbacks) {
          final burn = burnRateWithError(past, t, lookbackHours: hours);
          burnStatsByLookback[hours]![item.quotaKey] = burn;
          burnRatesByLookback[hours]![item.quotaKey] = burn.perHour;
        }
        if (anyRollingLookback) {
          final deadline = t + _horizon;
          double? predict(int hours) {
            final burn = burnRateWithError(past, t, lookbackHours: hours);
            return strandProbability(
              item.series.buckets[item.index].mean,
              burn.perHour,
              burn.sePerHour,
              deadline,
              t,
              processSd:
                  kDefaultIncludeProcessNoise ? burn.processSdPerHour : null,
            );
          }

          final basePred = predict(kDefaultBurnLookbackHours);
          if (basePred != null) {
            dayBurnLoss.samples++;
            for (final hours in _lookbacks) {
              final pred = hours == kDefaultBurnLookbackHours
                  ? basePred
                  : predict(hours);
              final err = (pred ?? basePred) - item.outcome;
              dayBurnLoss.sums[hours] = dayBurnLoss.sums[hours]! + err * err;
            }
          }
        }
      }

      final observations = <ProviderQuota>[
        for (final item in resolvable) item.quota,
        if (includeLocalFallback)
          ProviderQuota(
            provider: 'ollama',
            displayName: 'Ollama',
            account: 'local',
            asOf: t,
            kind: ProviderQuotaKind.local,
            models: const [
              ModelInfo(
                id: 'local-fallback',
                local: true,
                loaded: true,
                loadedStateKnown: true,
              ),
            ],
          ),
      ];
      final itemByQuotaKey = {
        for (final item in resolvable) item.quotaKey: item,
      };

      daySamples++;
      for (final policy in policies) {
        final lookback = policy.useRollingLookback
            ? frozenLookback
            : policy.burnLookbackHours;
        final suggestion = suggestRoute(
          observations,
          t,
          comfortThreshold: policy.comfortThreshold,
          burnByProvider: burnRatesByLookback[lookback]!,
          leadHours: policy.leadHours,
          burnStatsByProvider: burnStatsByLookback[lookback]!,
          riskZ: policy.riskZ,
          preferLocal: policy.preferLocal,
          quotaStretch: policy.quotaStretch,
          quotaStretchThreshold: policy.quotaStretchThreshold,
        );
        final picked = suggestion.recommended;
        final pickedKey = picked != null && !picked.isLocal
            ? quotaIdentityKey(picked.provider, picked.account)
            : null;
        final pickedItem = pickedKey == null ? null : itemByQuotaKey[pickedKey];
        final isFallback = suggestion.usingLocalFallback ||
            pickedItem == null ||
            suggestion.decisionCode == RouteDecisionCode.lowQuota;
        final isStall =
            pickedItem != null ? pickedItem.outcome == 1 : picked == null;
        var stranded = 0.0;
        for (final item in resolvable) {
          if (item.quotaKey == pickedKey) continue;
          if (item.series.buckets[item.index].mean <= kSpentHeadroomFloor) {
            continue;
          }
          stranded += item.preRefill;
        }
        final counts = dayCounts[policy.id]!;
        if (isStall) counts.stalls++;
        if (isFallback) counts.fallbacks++;
        counts.strandedQuota += stranded;
      }
    }

    if (daySamples >= minDaySamples) {
      final base = dayCounts[baselineId]!;
      folds.add({
        'origin': day,
        'samples': daySamples,
        if (anyRollingLookback) 'rolling_lookback_hours': frozenLookback,
        'policies': {
          for (final policy in policies)
            policy.id: {
              'stalls': dayCounts[policy.id]!.stalls,
              'stall_rate': dayCounts[policy.id]!.stalls / daySamples,
              'fallbacks': dayCounts[policy.id]!.fallbacks,
              'fallback_rate': dayCounts[policy.id]!.fallbacks / daySamples,
              'mean_stranded_quota_percent':
                  dayCounts[policy.id]!.strandedQuota / daySamples,
            },
        },
      });
      totalSamples += daySamples;
      for (final policy in policies) {
        final counts = dayCounts[policy.id]!;
        totalStalls[policy.id] = totalStalls[policy.id]! + counts.stalls;
        totalFallbacks[policy.id] =
            totalFallbacks[policy.id]! + counts.fallbacks;
        totalStranded[policy.id] =
            totalStranded[policy.id]! + counts.strandedQuota;
        if (policy.id != baselineId) {
          stallReductionDiffs[policy.id]!.add((
            count: daySamples,
            sum: (base.stalls - counts.stalls).toDouble(),
          ));
          fallbackDeltaDiffs[policy.id]!.add((
            count: daySamples,
            sum: (counts.fallbacks - base.fallbacks).toDouble(),
          ));
          strandedDeltaDiffs[policy.id]!.add((
            count: daySamples,
            sum: counts.strandedQuota - base.strandedQuota,
          ));
        }
      }
    }

    if (anyRollingLookback) {
      burnTraining.samples += dayBurnLoss.samples;
      for (final hours in _lookbacks) {
        burnTraining.sums[hours] =
            burnTraining.sums[hours]! + dayBurnLoss.sums[hours]!;
      }
    }
  }

  final n = folds.length;
  final policySummary = <String, Object>{};
  if (totalSamples > 0) {
    final baseStallRate = totalStalls[baselineId]! / totalSamples;
    final baseFallbackRate = totalFallbacks[baselineId]! / totalSamples;
    final baseStrandedMean = totalStranded[baselineId]! / totalSamples;
    for (final policy in policies) {
      final stallRate = totalStalls[policy.id]! / totalSamples;
      final fallbackRate = totalFallbacks[policy.id]! / totalSamples;
      final strandedMean = totalStranded[policy.id]! / totalSamples;
      final stallReduction = baseStallRate - stallRate;
      final fallbackDelta = fallbackRate - baseFallbackRate;
      final strandedDelta = strandedMean - baseStrandedMean;
      policySummary[policy.id] = {
        'stalls': totalStalls[policy.id]!,
        'stall_rate': stallRate,
        'fallbacks': totalFallbacks[policy.id]!,
        'fallback_rate': fallbackRate,
        'mean_stranded_quota_percent': strandedMean,
        if (policy.id != baselineId) ...{
          'stall_rate_reduction': stallReduction,
          'fallback_rate_delta': fallbackDelta,
          'stranded_quota_delta': strandedDelta,
          if (n > 1) ...{
            'stall_rate_reduction_block_se': _clusteredBlockSe(
              stallReductionDiffs[policy.id]!,
              stallReduction,
              totalSamples,
            ),
            'fallback_rate_delta_block_se': _clusteredBlockSe(
              fallbackDeltaDiffs[policy.id]!,
              fallbackDelta,
              totalSamples,
            ),
            'stranded_quota_delta_block_se': _clusteredBlockSe(
              strandedDeltaDiffs[policy.id]!,
              strandedDelta,
              totalSamples,
            ),
          },
        },
      };
    }
  }

  return {
    'horizon_hours': _horizon ~/ _hour,
    'baseline_policy': baselineId,
    'include_local_fallback': includeLocalFallback,
    'samples': totalSamples,
    'folds': folds,
    if (totalSamples > 0) 'policies': policySummary,
  };
}
