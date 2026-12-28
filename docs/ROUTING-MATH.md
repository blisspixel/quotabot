# The mathematics of quotabot routing and quota analytics

Design note combining implemented equations and research directions. Only rows
marked `shipped` in the code map describe current behavior. Classical models in
the research sections are analogies and hypotheses until their assumptions are
derived and an outcome benchmark validates them; this document makes no
optimality guarantee. The aim is to turn quotabot's local history into routing
decisions with stated assumptions and honest uncertainty. Everything here uses
data we
already collect (`insights.dart`: burn, pace, reliability, percentiles, trend,
week-hour heatmap) and the routing primitive we already ship (`analysis.dart`:
`effectiveHeadroom`, `suggestRoute`). Where a section proposes new math it states
how it reduces to the shipped heuristic, so nothing is a rewrite, only a deepening.

The shipped `effectiveHeadroom = clamp(headroom - max(0, burn) * lead, 0, 100)` is
the starting heuristic. The sections below identify careful extensions and the
evidence each would need before becoming product behavior.

---

## 1. The roundtable

Four people want different things from the same numbers. Their wishes are the
requirements; the math is how we grant all of them at once.

**Maya, operations researcher (efficiency).** "Two failure modes, and they are not
symmetric. Stalling mid-flow on a spent cap is expensive; leaving paid quota
unspent at reset is pure waste I already paid for. I want an objective that prices
both and a policy evaluated against it, not a vibe. Show me the marginal value of
one more request on each provider and test whether routing to the maximum helps."

**Dev, the SRE (reliability).** "I think in tail risk and capacity. Don't tell me
the mean; tell me P(this provider strands me before its reset). When several
agents fan out, they will dogpile the same pick and self-inflict a limit. I want
leases with the queueing math behind them, and a confidence label on every number
so a stale or thin estimate is never trusted like a fresh one."

**Sol, decision theory / ML.** "This is sequential decision-making under
uncertainty with replenishing resources and deadlines: a restless multi-armed
bandit with knapsack constraints. That may suggest useful index policies, but we
should prove the assumptions and compare them against simpler policies. Forecast
with predictive intervals, not point estimates - quantify what we don't know."

**Pip, broke hobbyist coder.** "I have almost no money and barely any history.
Verified zero-cost capacity first; only spend quota when the task truly needs it
or the window is about to reset and would be wasted anyway. A local-daemon label
is not enough without execution and cost evidence. And please don't make me
collect a month of data before the tool is smart - borrow strength from the
providers that do have history."

Synthesis of requirements:

| Want | Owner | Math that delivers it |
|---|---|---|
| Price stall vs waste | Maya | utility / expected-loss objective (S5) |
| Marginal value, route to max | Maya | auditable runway score; water-filling as research (S6) |
| Tail risk, P(strand) | Dev | first-passage / survival (S4) |
| No dogpile | Dev | expiring local leases; queueing models as research (S9) |
| Confidence on everything | Dev, Sol | predictive intervals, shrinkage (S3, S11) |
| Sequential allocation | Sol | offline policy comparison and replay (S6) |
| Free-first, spend only when needed | Pip | cost term + reset-aware pacing (S5, S7) |
| Smart with little data | Pip | hierarchical Bayes shrinkage (S11) |

---

## 2. Data model and notation

For one provider `i` and one rolling window `w` (e.g. 5h, weekly):

- Capacity is normalized to 1. Let `u_i(t) in [0,1]` be the fraction used and
  `h_i(t) = 1 - u_i(t)` the remaining headroom (we store percent; here a fraction).
- The window resets at epoch `r_i`. Time-to-reset `T_i = r_i - t >= 0`.
- History is compact hourly buckets `{(t_b, h_b)}` retained 90 days. Buckets are
  keyed by provider/account when account identity is available, with legacy
  provider-only buckets used only for unambiguous snapshots. From these
  `insights.dart` derives mean, p10/p50/p90, reliability, least-squares trend,
  and the weekday-by-hour profile. We treat the bucket series as samples of a
  piecewise-smooth depletion process reset to ~1 at each `r_i`.
- Usage arrives as a marked point process: requests at times `{tau_k}` each
  consuming `c_k` of capacity. Aggregated, the **burn rate** is the intensity
  `beta_i(t) = E[d u_i / dt]` in units of capacity per hour.

The binding-window rule (a spent longer window overrides a healthy shorter one) is
the constraint `h_i = min over w of h_{i,w}`, with `r_i` the reset of the argmin
window. Everything below operates on the binding window unless said otherwise.

---

## 3. Burn-rate estimation, with uncertainty

`insights.burnPerHour` today is essentially a recent slope. Make it a proper
estimator with a variance, because Dev and Sol both need the error bar.

Let consecutive in-window bucket diffs be `d_j = (u(t_j) - u(t_{j-1})) /
(t_j - t_{j-1})`, dropping any interval that crosses a reset (a reset is not burn).

**EWMA mean and variance.** With smoothing `alpha = 1 - 2^{-1/H}` for half-life
`H` hours (recency without noise):

```
beta_hat   <- alpha * d_j + (1 - alpha) * beta_hat
s2         <- alpha * (d_j - beta_hat)^2 + (1 - alpha) * s2      # EWMA variance
```

The effective sample size of an EWMA is `n_eff = (2 - alpha) / alpha`, so the
standard error of the mean burn is `se(beta) = sqrt(s2 / n_eff)`.

**Robustness.** Usage is bursty and heavy-tailed, so a single huge bucket should
not dominate. Use the median of diffs as a robust center and the MAD for scale:
`beta_med = median(d_j)`, `sigma_rob = 1.4826 * MAD(d_j)`. Report
`beta = beta_med` when `|beta_hat - beta_med| > 2 se` (outlier-contaminated),
else the EWMA. This is a soft Huberization; the PhD board cares that we did not
let one spike masquerade as a trend.

Output: a burn estimate `beta_i` with standard error `se_i` and hourly process
increment deviation `s_d` (`BurnStat`).

**Shipped estimator (`insights.dart` `burnRateWithError`):** unweighted OLS on
hourly bucket means over the lookback window (default 6 h), restricted to the
current draw-down run after any refill jump over `kResetRefillJumpPercent` (40
points), with textbook OLS slope standard error `se = sqrt((SSR / (n - 2)) /
Sxx)` and sample standard deviation of hourly depletion increments
`processSdPerHour` (`s_d`). The EWMA and median/MAD robust switch above remain
planned, not shipped.

---

## 4. Forecasting headroom and the probability of stranding

Dev's question - "will this strand me before reset?" - is a first-passage problem.

**Mean forecast.** Over a planning horizon `L` (lead time), expected headroom is

```
h_hat_i(L) = clamp(h_i - beta_i * L, 0, 1).
```

This is exactly the shipped `effectiveHeadroom` (with `L = leadHours`, `beta` the
burn). So the heuristic is the conditional mean of a depletion forecast - good, but
silent about risk.

**Predictive interval.** Treating cumulative burn over `L` as approximately
Gaussian with mean `beta_i L` and variance `(se_i^2 + sigma_rob^2/n) L^2 + sigma_rob^2 L`
(parameter uncertainty plus process noise; the `L^2` term is parameter error, the
linear term is diffusion), the headroom at horizon `L` has sd `s_i(L)`. Then a
risk-adjusted headroom at confidence level `z` (e.g. z=1.28 for the 10th
percentile) is

```
h_risk_i(L) = clamp(h_i - beta_i L - z * s_i(L), 0, 1).
```

Maya routes on the mean; Dev routes on `h_risk` with a `z` set by his risk
appetite. One knob, `z`, slides continuously from optimistic to paranoid, and
`z = 0` recovers today's behavior exactly. That continuity is the design win.

**Probability of stranding before reset.** The chance the binding window is spent
before it resets (first passage of `h` to 0 within `T_i`):

```
p_strand_i = P( h_i - B_i(T_i) <= 0 ),   B_i(T) = cumulative burn over T,
           ~= Phi( (beta_i T_i - h_i) / s_i(T_i) ).
```

`p_strand` is the honest, comparable risk number Dev asked for, and it feeds both
the routing penalty (S5) and the confidence label on the UI.

**Shipped spread (`analysis.dart` `riskAdjustedHeadroom`, `strandProbability`):**
`sd(T) = sqrt((se * T)^2 + s_d^2 * T)`, combining OLS slope standard error
(`se`) with the draw-down run's hourly depletion increment deviation (`s_d`)
validated on the corrected calibration ledger (#263, #264). The separate
`sigma_rob^2 / n` robust parameter-variance term above remains planned.

---

## 5. The routing objective: pricing stall against waste

Maya insists the policy optimize a stated objective. Define, for routing the next
request to provider `i`, an expected utility (all terms in comparable units of
"value of a served request"):

```
U_i = V_served * (1 - p_strand_i)          # got the work done
      - C_stall  * p_strand_i              # stalled mid-flow (asymmetric, large)
      - C_money  * cost_penalty_i          # caller-supplied cost policy
      + W_reset  * waste_relief_i          # spending quota that would otherwise be wasted
      - C_risk   * z_penalty_i.            # variance aversion (Dev's z)
```

- `cost_penalty_i = 0` unless a caller supplies an explicit relative penalty.
  quotabot does not infer prices from provider names or plan labels, so Pip's
  "free-first" still comes from local-first and budget policy instead of a hidden
  spend ledger.
- `waste_relief_i` rewards consuming quota that the forecast says will be unused at
  reset (S7). For a flat-rate plan with projected waste, the marginal request
  has negative effective cost near reset: use-it-or-lose-it, derived, not hacked.

The policy is `argmax_i U_i` subject to the binding-window feasibility
(`h_i > floor`). With `C_stall` dominant and the other weights zero, `argmax U_i`
collapses to "most headroom that clears the comfort floor" - today's `suggestRoute`.
So the shipped policy is the corner of this objective where only stalls are priced;
turning on the other weights is a smooth generalization.

The shipped `quota_stretch` option does not secretly change `U_i` or invent a
price. It adds one explicit winner-qualification boundary after normal candidate
scoring:

```text
tau = clamp(caller reserve or 25, 20, 50)
if best fresh measured included-quota h_effective >= tau: choose it
else if an on-device runtime is reachable: choose loaded, then cold
else: fail soft to the best usable included-quota candidate
```

The exact boundary is inclusive. The default 25 percent reserve is the same as
the shipped amber threshold and remains at least five points above the balanced
15 percent comfort floor. Stale, drifted, manual, non-quota metered, and
cloud-offloaded evidence cannot qualify. This keeps the policy inspectable and
leaves both balanced scoring and always-local ordering unchanged.

---

## 6. Allocation across providers: shipped heuristic and research analogies

For one decision, the shipped policy ranks eligible providers with an auditable
confidence-weighted runway score. When work is a stream, an offline model can
also study an allocation `{x_i}` across providers, but quotabot does not split a
live request stream itself.

Water-filling and restless-bandit models are useful research analogies because
provider capacity depletes, resets, and competes for work. They do not establish
that the current system is indexable or that the shipped score is a Whittle
index. Establishing either claim would require a formal state/action model,
transition assumptions, an indexability derivation, and replay against simpler
policies.

The shipped score has this conceptual shape:

```
score_i = ( h_risk_i / max(beta_i, beta_floor) ) # hours of runway, risk-adjusted
          * confidence_i                         # bounded evidence quality
          * (1 + W_reset * waste_fraction_i)     # bounded near-reset boost
          / (1 + C_money * cost_penalty_i).      # explicit caller cost discount
```

Route one request to the eligible maximum. `score_i` is derived from projected
runway and bounded multipliers, degrades as evidence weakens, and reduces toward
headroom ordering when history and optional policy inputs are absent.
`cost_penalty_i` is explicit caller policy rather than a price quotabot infers,
preserving the no-cost-ledger boundary.

Over a horizon spanning multiple resets, an offline evaluator can formulate
allocation as a deadline and capacity problem. No competitive ratio is claimed
for the current greedy policy. Dynamic programming or other oracle policies may
serve as replay baselines when their assumptions match the recorded data.

---

## 7. Use-it-or-lose-it and reset-anchored pacing

Maya and Pip's shared wish: never waste flat-rate quota, never overspend it early.

**Projected waste.** For a flat-rate window, expected unused capacity at reset is

```
waste_i = E[ h_i - B_i(T_i) ]_+ ~= h_i - beta_i T_i,   when beta_i T_i < h_i.
```

If `waste_i` exceeds a threshold, the quota is on track to expire unused: raise an
alert and, in the index, set `waste_fraction_i = waste_i / h_i` so routing leans
into that provider precisely when spending is free value.

**Reset-anchored pacing (a reverse token bucket).** To consume remaining headroom
smoothly by reset, the target burn is `beta_target = h_i / T_i`. Compare to actual:

```
pace_ratio = beta_i / beta_target.
```

`pace_ratio < 1` means under-using (waste risk; bias toward this provider);
`> 1` means on track to strand early (bias away). This is a proportional
controller whose setpoint is "finish exactly at reset," the textbook way to
exhaust a renewing budget without starving or stranding. `insights.computePace`
computes runway vs reset and projected waste continuously across the 0.2%/h
steady-pace display floor (#266), while retaining the calm pace sentence below
0.2%/h.

---

## 8. Tier ROI: should Pip downgrade, or upgrade?

Decide a plan tier from the fitted usage distribution, not anecdotes.

Let `q_p` be the p-th percentile of in-window peak usage (we already compute
p10/p50/p90 via a histogram). For a candidate tier with cap `K` and price `m`:

```
P(breach) = P(peak_usage > K) ~= 1 - F_hat(K)      # from the fitted CDF
E[overage_cost] = m_overage * E[(peak_usage - K)_+]  # newsvendor-style tail integral
ROI(downgrade) = (m_current - m_lower) - E[overage_cost at K_lower].
```

Recommend the cheapest tier whose `P(breach) <= epsilon` (Pip sets `epsilon`, her
risk tolerance), reporting `$/mo saved` and the breach probability so the decision
is hers with the tail laid bare. The shipped "barely used, a lower tier may be
enough" flag is the `q_90 << K` special case; this generalizes it to a costed,
risk-bounded recommendation. (Strictly post-1.0, and optional/secondary per the
roadmap's no-cost-ledger stance - it informs, it does not become the main view.)

Shipped slice (`insights.dart` `tierFitAnalysis`): `quotabot stats
--tier-plan=NAME:CAP[:PRICE]` accepts explicit caller-supplied tier caps, where
`CAP` is a percent of the current plan, and optional monthly prices. It segments
history into usage windows at refills (`kResetRefillJumpPercent`), takes each
window's peak usage (`100 - min headroom`), computes breach rate `k / n` across
windows plus the exact one-sided 95% Clopper-Pearson upper bound (#265),
certifies a recommendation only when that upper bound stays within the risk
tolerance (reporting `insufficient_windows` otherwise), and censors larger
candidate plans (`cap > 100`) when any window hit the current cap. It reports an
optional monthly delta only when `--current-price` is supplied. No plan cap or
price is inferred; the overage-cost newsvendor ROI integral remains planned.

---

## 9. Reliability and concurrency leases (queueing)

**Reliability as availability.** Define `A_i = fraction of recent buckets with
h_i > floor` - the probability a provider is usable when asked. With sparse data
use a Beta-Binomial posterior (S11) so `A_i` is a credible interval, not a brittle
ratio. Reliability enters the index as a multiplier on `V_served`.

**Leases for the dogpile (Dev's headline).** N agents reading the same snapshot
can pick the same provider and collectively overcommit it. The shipped fix is a
bounded `reserve`/`release` lease with idempotency and TTL expiry. The caller
chooses an explicit bounded reservation amount; quotabot does not infer job size
because it does not read the task.

Queueing or newsvendor models could help choose a reservation policy in future,
but only after arrival, service, and consumption assumptions are measured. One
candidate research form is:

```
reserve_quantile = C_stall / (C_stall + W_reset),
c_reserve = F_consumption^{-1}( reserve_quantile ).
```

Leases are decremented from effective headroom before the next routing decision,
so concurrent deciders see each other's intent. Today that behavior is a local
coordination heuristic, not an Erlang-C or newsvendor implementation.

---

## 10. Best-time-to-run: a periodic intensity model

The weekday-by-hour heatmap (`weekHourHeatmap`) is samples of a periodic intensity
`lambda(weekday, hour)` - the typical tightness at each of the 168 weekly bins.
Model each bin as a Poisson/Beta rate with hierarchical smoothing across adjacent
bins (a 2-D circular smoother on the (day, hour) torus) so a single quiet Tuesday
3am does not read as a reliable trough. "Best time to run" is then
`argmin_bin lambda_hat`, with a credible band. For deferrable work the scheduler
recommends the nearest low-contention bin before the relevant reset - capacity
planning, exactly as Dev would do it for a datacenter, scaled to one developer.

Shipped subset: `smoothedWeekHourHeatmap` and `smoothedWeekHourWindows` now use
a conservative wrapped Gaussian neighborhood on the 7x24 local weekday/hour
torus. Best-time entries keep the observed `mean_free_percent` and sample count,
and add `smoothed_free_percent` plus support counts only when enough neighboring
evidence exists. Sparse history still falls back to raw sampled cells rather
than pretending the smoothed estimate is strong. `weekHourScheduleHint` now uses
those ranked windows plus the active reset to return the nearest strong slot
that starts before reset, preserving the same raw and support evidence.

Shipped beta-binomial hook: best-time entries now also treat each weekday/hour
cell as a usable/not-usable rate. `usable_rate` is the direct cell observation,
`shrunk_usable_rate` partially pools sparse cells toward the current heatmap's
usable rate, and `scheduling_score` multiplies the smoothed free-percent score
by that shrunk usable rate. Raw free-percent evidence remains visible, but a
sparse quiet cell with spent samples no longer wins on raw free percent alone.

---

## 11. Doing it well with almost no data (Pip's problem)

A new user, or a rarely used provider, has a handful of buckets. Naive estimates
are wild. Borrow strength.

**Hierarchical shrinkage.** Treat each provider's mean headroom `mu_i` as drawn
from a population `N(mu_0, tau^2)`. The posterior mean shrinks the noisy
per-provider estimate toward the global mean by its unreliability:

```
mu_i_shrunk = lambda_i * mu_i_hat + (1 - lambda_i) * mu_0,
lambda_i    = n_i / (n_i + sigma^2 / tau^2).
```

This is the James-Stein / empirical-Bayes estimator: with `n_i` small, `lambda_i`
is near 0 and we lean on the fleet; as history accrues, `lambda_i -> 1` and the
provider speaks for itself. The same Beta-Binomial shrinkage stabilizes reliability
`A_i` and the heatmap rates. The practical payoff for Pip: quotabot is sensible on
day one and sharpens automatically, never demanding a month of data to be useful.

Shipped first hook (`insights.dart` `shrinkBurnStats` via `cache.dart`
`recentBurnStatsByQuota`): routing burn estimates use a fixed prior of 4 samples
(`kBurnShrinkagePriorSamples = 4`) pooled only within matching nominal window
classes (such as 5h, daily, weekly) when that class has at least three usable
members (#267). Smaller classes, unknown window lengths, and stats with no
fitted slope stay unshrunk, and raw history buckets are not rewritten. The
empirical variance-ratio prior `sigma^2 / tau^2` above remains planned.

Shipped second hook: provider analytics now use conservative beta-binomial
shrinkage for reliability rates. Stats, reports, and desktop analytics compute
each provider/account usable rate from local buckets, then partially pool thin
rates toward the current fleet usable rate. Unknown reliability stays unknown,
and raw history buckets are not rewritten.

Shipped third hook: weekday/hour heatmap rates now use the same beta-binomial
shape at the bin level. The heatmap keeps raw and smoothed free-percent evidence
for auditability, then uses the shrunk usable rate only as scheduling evidence.

**Confidence as a first-class output.** Every routed number carries
`n_eff`/`freshness`/credible-interval width, surfaced as a confidence tag
(`fresh` / `thin` / `stale`). Routing already prefers live over stale; this makes
the preference quantitative and visible, satisfying the roadmap's provenance goal.

---

## 12. The unified routing score (implementable today)

Collapsing S3-S11 into one comparable score per provider, with the shipped
heuristic as the `z=0`, neutral-weights limit:

```
runway_i      = h_risk_i(L) / max(beta_i, beta_floor)         # S3, S4
score_i       = runway_i
                * reliability_i                               # S9, shrunk (S11)
                * freshness_i                                 # S11
                * (1 + W_reset * waste_fraction_i)            # S7
                / (1 + C_money * cost_penalty_i)              # S5, explicit policy
route         = argmax_i feasible(i) ? score_i : -inf         # binding-window floor
fallback      = local runtime, else soonest reset, else passthrough   # shipped
```

Properties we can state and defend:
- **Shipped route score (`analysis.dart` `routingScoreBreakdown`).** The code
  computes `runway_hours * confidence * waste_boost * cost_discount`, where
  `confidence = freshness * adequacy * provenance` (`freshness` is 1.0 live or
  0.5 stale; `adequacy` is `n / (n + 4)` whenever a fitted burn exists and 0.6
  without a fitted sample count (#266); `provenance` discounts machine-scoped
  evidence). Shrunk reliability (`shrinkInsightsReliability`) is computed for
  `stats`, reports, and desktop analytics, and does **not** enter the route
  score today.
- **Reduces to today.** Set `z=0`, `W_reset=0`, `C_money=0`, `confidence=1`:
  `score_i = h_i / max(beta_i, beta_floor)`, monotone in headroom and inverse
  burn.
- **Risk-monotone.** `dscore/dz <= 0`: more caution never increases a pick's score.
- **Fail-soft.** Stale cloud snapshots are ineligible for live routing, and every
  decision carries fallback or explicit no-safe-route behavior. Policy tests,
  not the formula alone, pin this invariant.
- **Units.** `score` is risk-adjusted, confidence-weighted runway-hours after
  explicit waste and cost-policy multipliers: a quantity a board can interrogate,
  not an arbitrary index.

---

## 13. Worked example

Two paid providers and a local runtime, `L = 1h`, `z = 1.28` (10th-pctile caution):

| Provider | h | beta (/h) | se | T_reset | price |
|---|---|---|---|---|---|
| Claude | 0.25 | 0.20 | 0.05 | 3h | 0 (flat) |
| Codex  | 0.60 | 0.05 | 0.02 | 30h | 0 (flat) |
| Ollama | 1.00 | 0    | -   | -   | 0 |

- Claude: `h_risk = 0.25 - 0.20*1 - 1.28*s ~= 0.02`; `p_strand ~ Phi((0.20*3 -
  0.25)/s_T)` is high -> low runway, high strand risk.
- Codex: `h_risk ~= 0.60 - 0.05 - 1.28*small ~= 0.53`; runway `~10.6h` -> clear winner.
- A reachable, locally executed runtime model can be the fallback. Models that
  Ollama or Lemonade marks cloud-offloaded require separate classification and
  cannot be assumed free.

Mean-only (`z=0`) would still pick Codex here, but near a boundary (Claude at
0.35 instead of 0.25) the risk term can flip the pick. This illustrates an
expected effect; replay and calibration must establish whether it improves
realized outcomes.

---

## 14. Mapping to code, and build order

Every row distinguishes what the code actually computes today (**Shipped as**)
from stronger forms described in the design sections above (**Planned / not
shipped**).

| Section | Lands in | Shipped as | Planned / not shipped |
|---|---|---|---|
| S3 burn + uncertainty | `insights.dart` `burnRateWithError` -> `BurnStat` | Unweighted OLS over current draw-down run (6 h lookback, 40-point refill cut) with OLS slope `se` and hourly increment `s_d` (#264) | EWMA mean/variance and median/MAD robust switch |
| S4 `h_risk`, `p_strand` | `analysis.dart` `riskAdjustedHeadroom`, `strandProbability` | Gaussian spread `sqrt((se * T)^2 + s_d^2 * T)` (#264) | Robust `sigma_rob^2 / n` parameter-variance term |
| S4/S15 calibration ledger | `calibration.dart` `calibrationFromHistory`, `calibrationAcross`, `horizonCalibrationAcross`, `tuneBurnLookback`, `rollingOriginBurnEvaluation`, `rollingOriginPolicyEvaluation` | Refill-aligned deadline, `min`/`exhausted` outcomes, `events`, `base_rate`, `brier_skill`, headline gated on samples + events + positive skill (#263); un-capped horizon grading across `under_1h`, `1h_to_6h`, `6h_to_48h`, `over_48h` with distinct exhausted-episode gating, open-tail censoring count, shadow `WeekHourConsumptionProfile`, and 24h seasonal-naive benchmark (#297); daily rolling-origin burn forecast evaluation and paired routing policy evaluation measuring stalls, fallback use, and stranded quota without changing default scores | Promoting long-horizon profile models or tuned parameters into live routing only once field and held-out skill turn reliably positive |
| S11/S12 confidence + provenance | `analysis.dart` `_confidence`, `RouteCandidate.confidence`, `as_of`/`risk_z` | `freshness * adequacy * provenance` with `n / (n + 4)` for fitted burns (#266) | Credible-interval width tags and reliability multiplier in route score |
| S4 `p_strand` surfaced in `top` | `top.dart` `_forecast` | Strand % or time-to-empty | - |
| S4 `--risk` opt-in | `analysis.dart` `suggestRoute` `riskZ` | `z * sd(L)` risk discount | - |
| S6/S12 unified route score | `analysis.dart` `routingScoreBreakdown` | `runway_hours * confidence * waste_boost * cost_discount` (reliability excluded from score) | Reliability term in route score; offline water-filling / bandit baselines |
| S7 projected-waste route boost | `insights.dart` `computePace`, `analysis.dart` `_projectedWastePercent` | Continuous `100 - (used + burn * T)` across 0.2%/h floor with calm verdict below 0.2%/h (#266) | Full proportional reset-anchored pacing controller |
| S5 explicit cost discount | `analysis.dart` `RoutingScoreBreakdown.costDiscount` | Opt-in caller `cost_penalty` discount `1 / (1 + C_money * cost_penalty)` | - |
| S5 quota-stretch qualification | `analysis.dart` `kDefaultQuotaStretchThreshold`, `suggestRoute` | Opt-in bounded reserve (20..50%, default 25%) | - |
| S11 burn shrinkage | `insights.dart` `shrinkBurnStats`, `cache.dart` `recentBurnStatsByQuota` | Fixed 4-sample prior pooled within nominal window classes (`>= 3` members per class) (#267) | Empirical variance-ratio prior `sigma^2 / tau^2` |
| S11 reliability shrinkage | `insights.dart` `shrinkInsightsReliability` | Fixed 4-sample beta-binomial shrinkage for stats, reports, and desktop analytics | Wiring shrunk reliability into route score |
| S10/S11 heatmap smoothing & shrinkage | `insights.dart` `smoothedWeekHourHeatmap`, `weekHourWindows`, `weekHourScheduleHint` | Wrapped Gaussian torus smoothing, beta-binomial usable-rate shrinkage, and reset-aware hint | Full hierarchical Poisson/Beta credible bands |
| S9 concurrency leases | `leases.dart` + MCP `reserve_provider`/`release_provider` | Bounded TTL local reservation heuristic | Queueing / newsvendor consumption-quantile sizing |
| S8 tier fit | `insights.dart` `tierFitAnalysis` | Refill-segmented window peaks, `k / n` breach rate, one-sided 95% Clopper-Pearson upper bound, larger-plan censoring (#265) | Newsvendor overage-cost ROI integral |

Build order honors the roadmap: OLS burn + `se` + process noise `s_d`, `h_risk`,
risk (`z`), leases, the confidence-weighted runway score, window-class burn
shrinkage, reliability shrinkage, heatmap smoothing/shrinkage, continuous
projected-waste boosting, refill-aligned skill-gated calibration, and
window-peak Clopper-Pearson tier fit are shipped. Each step is a one-knob,
reduces-to-previous change with its own tests.

---

### Rolling evaluation

`quotabot calibration --json` reports a shadow comparison independent of the
single holdout used for tuning. Pool the squared errors for lookbacks of 6,
3, 12 and 24 hours on earlier completed UTC days. Once 20 training forecasts
exist, choose the lowest cumulative loss before each new day, preferring six
hours on ties. Grade the frozen choice only on days with at least ten
forecasts. Every completed day can inform the next choice.

At each hour, fit only the provider's own past and predict over five hours.
Future refill times cannot enter the prediction. An observed refill ends the
outcome window before the new balance. Omit horizons crossing a day boundary,
gaps before resolution, duplicate hours and the current open day. Both
policies use identical provider-hour pairs. Where the default can forecast
but the selected fit cannot, count a fallback and charge it the default loss.

For each evaluated day let `D` be summed default loss minus summed selected
loss and `n` the paired count. With `N = sum(n)` the improvement is
`d = sum(D) / N`. For `K >= 2` days, report
`sqrt(K / (K - 1) * sum((D - n*d)^2)) / N`. This groups overlapping outcomes
within each day and preserves sample weighting. Shared training history and
cross-day dependence can still affect uncertainty. These scores describe
forecast errors, without changing the routing policy.

Paired routing policy evaluation (`rolling_origin_policies`,
`rollingOriginPolicyEvaluation`) applies the same UTC-day embargo and strict
causality to routing decisions through `suggestRoute` without modifying live
default routing scores. By default it compares `balanced` (the shipped baseline)
against `balanced_risk_z128` (`riskZ = 1.28`), `quota_stretch` (25 percent
reserve), and `local_first` over identical embargoed decision hours on each
completed UTC day with at least ten paired samples. Optional policies may also
use a rolling burn lookback frozen from strictly earlier completed days once 20
training forecasts exist. At every decision hour each policy records three
deterministic outcomes:

- **Stall (`stalls`, `stall_rate`):** the chosen subscription exhausted within
  the five-hour horizon before any observed refill, or no usable route existed.
- **Fallback use (`fallbacks`, `fallback_rate`):** the policy routed to local
  fallback, dropped to a low-headroom fallback, or had no comfortable
  subscription route.
- **Stranded quota (`mean_stranded_quota_percent`):** pre-refill unspent
  headroom above `kSpentHeadroomFloor` on available subscriptions that reset
  within the five-hour horizon and were not selected by the policy at that hour.

For every non-baseline policy, paired differences against the baseline
(`stall_rate_reduction`, `fallback_rate_delta`, and `stranded_quota_delta`) use
the same sample-weighted day-clustered standard error when two or more days
qualify. Empty, open-day, duplicate, or thin histories report zero samples and
no fabricated policy scores.

## 15. Design principles

- Every shipped uncertainty adjustment exposes its evidence, bounds, or
  confidence where the implementation can support it. Missing bounds stay
  unknown rather than implied.
- Classical models motivate hypotheses, not guarantees. A policy earns a product
  claim through declared assumptions, invariant tests, and replay or outcome
  evaluation.
- Calibration agreement is `1 - ECE`, not forecast accuracy. Casual output waits
  for 40 resolved forecasts, at least 5 resolved exhaustion events, and positive
  Brier skill over the base rate (#263). Parameter tuning selects on earlier
  history only when the candidate also improves on a later temporal holdout.
- No optimality or competitive-ratio claim is made for the shipped routing score.
- The shipped heuristic is recovered as an explicit limit, so each deepening is
  non-regressive.
- It stays honest under uncertainty: confidence is an output, missing data fails
  soft, and a stale 99% never beats a live 80%.

The point is not to be clever. "Route to whichever has budget" becomes an
auditable policy: filter unsafe candidates, compare projected runway with bounded
evidence and caller policy adjustments, and coordinate concurrent callers with
expiring leases. Replay and calibration, not mathematical naming, determine
whether a deeper policy is actually better.
