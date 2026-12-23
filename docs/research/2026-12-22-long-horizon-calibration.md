# Long-horizon calibration grading and week-hour shadow profile benchmark

Date: 2026-12-22. Dated evidence note evaluating `calibrationAcross(..., horizonHours: 5)`
against uncapped real reset-horizon grading (`horizonCalibrationAcross`) and a
strictly causal shadow `WeekHourConsumptionProfile` (#297). No account or
provider-identifying strings or raw usage logs are included. Dated evidence only;
[ROADMAP.md](../../ROADMAP.md#next) owns the execution queue.

## Why horizon binning matters

The default `calibration.dart` ledger scores `strandProbability` over a capped
`5h` horizon (`calibrationAcross`). That leaves two open questions for weekly
and multi-day quota windows:

1. Does extrapolating short-horizon 6h OLS burn stay calibrated across real reset
   horizons longer than 6 hours, or does constant-slope extrapolation degrade
   on `6h_to_48h` and `over_48h` cycles?
2. Since multi-day cycles contain dozens of overlapping hourly origins within the
   same reset episode, sample counts alone overstate statistical independence
   unless gated on distinct exhausted episodes as well as sample counts.

## Shipped instrumentation (#297)

Implemented in `collector/lib/insights.dart`, `collector/lib/analysis.dart`,
`collector/lib/calibration.dart`, and `collector/bin/collect.dart`:

- **`HorizonBucketKind` & `horizonCalibrationAcross`**: Grades predictions at
  actual observed refill boundaries across `under_1h`, `1h_to_6h`, `6h_to_48h`,
  and `over_48h`, tracking `distinct_episodes`, `distinct_exhausted_episodes`,
  and `open_tail_censored` counts cleanly in `O(N)` causal order without peeking
  into future buckets.
- **Episode gate (`meetsGate`)**: Requires at least 40 samples, 5 events, and
  5 distinct exhausted episodes before treating a horizon bucket's metrics as
  report-ready.
- **Shadow `WeekHourConsumptionProfile` & 24h seasonal naive benchmark**:
  Builds a 7x24 local weekday/hour consumption-rate profile cumulatively prior
  to each origin `t`, shrinking sparse cells toward the fallback OLS slope,
  alongside a matched-hour 7-day lag `next_24h_benchmark`. Routing scores remain
  unchanged (`shadow` mode only).

## Local host aggregate benchmark (2026-12-22)

Command run (local anonymized `calibration --json` aggregate summary across
4 local series spanning 90 days of history; 0 usage tokens):

- Overall 5h calibration (`overall`): `1603` resolved forecasts, `384` events
  (base rate `0.240`), Brier `0.105`, Brier skill `0.421`, ECE `0.084` (`92%`
  agreement), `headline_ready: true`.
- Uncapped real-reset horizon grading (`horizon_grading`): `1510` graded
  forecasts, `1161` events, `239` `open_tail_censored`, `4/4` series with >= 3
  weeks of history:

| Horizon bucket | Samples | Distinct episodes (exhausted) | Meets gate | Shipped Brier | Brier skill | Shadow profile Brier | Profile Brier delta |
|---|---:|---:|---|---:|---:|---:|---:|
| `under_1h` | 12 | 12 (5) | false | 0.303 | -0.247 | 0.288 | +0.015 |
| `1h_to_6h` | 54 | 18 (10) | true | 0.153 | +0.387 | 0.144 | +0.008 |
| `6h_to_48h` | 401 | 25 (18) | true | 0.203 | +0.099 | 0.179 | +0.024 |
| `over_48h` | 1043 | 33 (29) | true | 0.189 | -0.324 | 0.189 | -0.0004 |

- 24h consumption MAE benchmark (`next_24h_benchmark`, `728` samples):
  constant 6h OLS slope MAE `35.72` vs matched prior-week seasonal-naive MAE
  `25.60` (`seasonal_naive_beats_slope: true`).

## Synthetic multi-week validation

`collector/test/calibration_test.dart` verifies under controlled multi-week
synthetic histories:
- Strong weekly diurnal weekday consumption (`4` weeks, Monday-Friday workday
  draws + weekend reset refills) produces lower shadow `profile_brier` than
  constant-slope `shipped_brier` on gated long horizons (`brier_improvement > 0`)
  and lowers `seasonal_naive_mae` relative to `slope_mae`.
- Sparse/single-episode cycles with high hourly count (`> 40` samples in one
  episode) fail `meetsGate` because `distinct_exhausted_episodes < 5`.
- Trailing buckets without a subsequent observed refill increment
  `open_tail_censored` rather than emitting optimistic false negatives.

## Conclusions and routing status

1. Constant-slope 6h OLS remains calibrated through `6h_to_48h` (`+0.099` skill)
   and strong on `1h_to_6h` (`+0.387` skill), but loses skill (`-0.324`) when
   extrapolated directly across multi-day `over_48h` reset horizons.
2. Causal week-hour profiling improved Brier in `under_1h` (`+0.015`),
   `1h_to_6h` (`+0.008`), and `6h_to_48h` (`+0.024`), and 7-day seasonal matching
   cut 24h consumption MAE by ~10.1 points (`25.60` vs `35.72`), while `over_48h`
   remained flat (`-0.0004`) when shrunk toward the 6h OLS slope.
3. Keeping `horizon_grading` and `WeekHourConsumptionProfile` in shadow/reporting
   mode today prevents promoting an unvalidated `over_48h` regressor into live
   routing while giving ongoing multi-week measurements on every `calibration` run.
