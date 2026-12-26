# Restored-capacity wait and reservation admission qualification

Date: 2026-12-25
Baseline commit: `52ccf45d767d31ae80097d90b2b752fba8d08d5f`
Related issue: [#308](https://github.com/blisspixel/quotabot/issues/308)

## Scope and boundaries

This note records deterministic matched-replay evidence comparing wait-only
advisory behavior against composing `runQuotaWait` (`collector/lib/wait.dart`),
pure routing (`decide` in `collector/lib/decision.dart`), and atomic local lease
admission (`FileRouteLeaseStore.selectAndReserve` in
`collector/lib/leases.dart`) via `runWaitAndReserveHandoff` in
`collector/lib/wait_handoff.dart`.

Four distinct concepts remain explicitly separated:

1. **Observation (`QuotaWaitResult`):** `status == restored` establishes only
   that a provider read crossed `minFreePercent` at `as_of`. It grants no
   execution budget across multiple waiting callers.
2. **Recommendation (`Decision`):** `decide()` computes current effective
   headroom after subtracting active local leases and recent pipe penalties.
3. **Local reservation (`RouteLeaseReservation`):** `FileRouteLeaseStore`
   serializes callers on one machine with a file lock and atomic replacement and
   checks `effectiveHeadroom >= max(weightPercent, minimumEffectiveHeadroom)`.
4. **Provider admission:** External providers remain the final authority at
   request time. Local leases do not lock provider-side quota or coordinate
   across independent machines.

## Matched replay design

All simulations run offline against fake provider timelines, zero inference,
and content-free job identifiers (`job-1`..`job-4`) using a bounded 5-second
shared-read cache (`ExpiringSingleFlight`):

- **Wait-only arm:** Four concurrent waiters (`15%` nominal request weight each)
  observe the `restored` signal on the same timeline and dispatch directly
  without reserving a lease.
- **Wait + reserve arm:** The same four waiters call `runWaitAndReserveHandoff`
  backed by a single-host `FileRouteLeaseStore` (`weightPercent: 15`,
  `leaseSeconds: 60`), coalesced through `ExpiringSingleFlight` where shared.

## Scenarios and measured behavior

Executed in `collector/test/wait_lease_handoff_replay_test.dart`:

| Scenario | Wait-only arm | Wait + reserve arm (`runWaitAndReserveHandoff`) |
|---|---|---|
| Partial refill (`25%` free, 4 callers x `15%` weight) | `4` restored, `60%` dispatched vs `25%` pool (`3` avoidable oversubscription rejections) | `1` admitted (`15%` <= `25%` pool), `3` unadmitted cleanly, `0` avoidable rejections |
| Shared-read coalescing across `4` concurrent waiters | `4` per-waiter restored indications | Bounded shared source reads via `ExpiringSingleFlight` (`1` refill fetch during TTL) |
| Exhausted weekly window while `5h` refills | Binding window stays spent (`0%` free) | `0` admitted; exits `deadline_exceeded` |
| Flapping `5%` / `25%` read before steady refill | Premature wake on transient spike | Admits only after confirmed restoration (`1` valid admission at `15%`) |
| Lease expiry or crash recovery (`leaseSeconds: 15`) | N/A | Expired lease drops cleanly at expiry; next arrival admits `15%` without manual cleanup |
| Exhausted/throttled outcome (`HarnessOutcomeKind`) | No penalty feedback | Active pipe penalty suppresses blocked provider and shifts admission or refuses cleanly |
| Independent two-host case (`host-a`, `host-b` stores) | Separate host state | Explicitly labeled: each local store admits `1` (`30%` combined > `25%`), proving local leases do not coordinate globally |

No daemon, cross-machine sync, provider inference, paid routing, or hidden
global quota guarantee is introduced.
