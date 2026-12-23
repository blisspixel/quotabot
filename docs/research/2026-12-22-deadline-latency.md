# Deadline-bounded revalidating cache latency measurement

Date: 2026-12-22. Dated evidence note measuring Windows stdio MCP cold/warm
latencies, concurrent local hardware probing, and bounded deadline fallback
under a stalled adapter (#293). Dated evidence only;
[ROADMAP.md](../../ROADMAP.md#next) owns the execution queue.

## Why bounded responses matter

Before #293, every live MCP tool waited for all adapters under `Future.wait`
plus a serial `readLocalHardware()` call afterward, bounded per adapter by
`kAdapterDeadline = 30s`. One hung endpoint delayed every provider by ~30s,
threatening 30s client timeouts in OpenCode 1, OpenClaw, and Hermes recipes,
while `decide_now` remained strictly cache-only without triggering refreshes.

## Shipped design (#293)

- `collector.dart` starts `readLocalHardware()` concurrently as soon as the
  first healthy, non-vetoed local runtime adapter settles instead of waiting for
  the slowest cloud adapter first, and exposes `startIncrementalCollection(...)`
  to observe settled adapters and sorted `refreshingProviders`.
- `expiring_single_flight.dart` adds `readBounded(deadline: ...)` with
  `SnapshotAnswerSource` (`live`, `partial`, `cache`). On timeout, the active
  in-flight load keeps running cleanly in the background (with safe unhandled
  error observation) so subsequent callers coalesce onto the same single read.
- `bounded_snapshot.dart` merges settled live rows with cached fallback rows
  normalized through `cacheOnlyProvider` (300s max age + reset expiry), sharing
  `isSnapshotStaleAt` with `decide_now` so cached staleness verdicts never
  weaken.
- `mcp.dart` and `local_server.dart` expose opt-in `deadline_ms` (`100..30000`)
  on read-only advisory surfaces while keeping `decide_now` cache-only and
  `reserve_provider` / `POST /leases/reserve` strictly full live.

## Measurements on Windows (2026-12-22)

1. **Compiled AOT native CLI (`collect.exe mcp`) over stdio (isolated sandbox with local mock Ollama):**
   - Cold uncached `list_quotas` (full adapter sweep + hardware probe): `7,392 ms`.
   - Warm TTL hits (`list_quotas`, `suggest_provider`, `decide_now`): `p50 2 ms`
     (`list_quotas`, max `2 ms`), `p50 5 ms` (`suggest_provider`, max `6 ms`),
     `p50 5 ms` (`decide_now`, max `6 ms`). Note `suggest_provider` (`7 ms`) and
     `decide_now` (`6 ms`) in the same session hit the already-populated 5s
     single-flight/memory cache immediately following cold `list_quotas`.
2. **Stalled-adapter JSON-RPC fixture (100 sequential `suggest_provider` calls while `codex` never completes):**
   - Call 1 with `deadline_ms: 1500`: `1,584 ms`, `answered_from: "partial"`,
     `refreshing_providers: ["codex"]`, `snapshot_stale: true` (400s-old cached
     Codex fallback row flagged stale under the 300s max-age rule alongside
     fresh Claude).
   - Calls 2..100 with `deadline_ms: 200`: `p50 215 ms`, `p95 217 ms`, `max 220 ms`.
   - Total underlying collection loads across all 100 calls: `1`.
3. **Unit / integration parity checks (`collector/test/`):**
   - `mcp_test.dart` verifies `decide_now` and timed-out `suggest_provider`
     agree identically on `recommended.provider` and `snapshot_stale` on the
     same snapshot, and rejects out-of-range `deadline_ms` (`50`) with `0` loads.
   - `expiring_single_flight_test.dart` verifies 100 concurrent bounded callers
     coalesce into `1` load, late background errors clear `_inFlight` cleanly,
     and `stopAdmitting()` + `settle()` drain active bounded work on shutdown.
   - `local_server_test.dart` confirms HTTP GET `/`, `/suggest`, and
     `/providers/<id>` honor `?deadline_ms=100` within margin while rejecting
     out-of-range parameters with HTTP 400.
