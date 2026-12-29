# Changelog

Notable changes to quotabot. Newest first.

## Unreleased

- Extend shadow rolling-origin evaluation (`rollingOriginPolicyEvaluation` and
  additive `rolling_origin_policies` in `quotabot calibration --json`) from
  burn forecasts to paired routing policies (`balanced`, `balanced_risk_z128`,
  `quota_stretch`, and `local_first`), measuring stalls, fallback use, and
  stranded quota with day-clustered standard errors without changing default
  routing scores.
- Expand bounded lease verification (`collector/test/lease_state_test.dart`,
  `setLeaseWriteObserverForTesting` in `collector/lib/leases.dart`) to 256
  seeded 32-step three-caller schedules (8,192 transitions), concurrent
  isolate waves, and deterministic injected crashes before write, before
  atomic replacement, and after atomic replacement.
- Expand `tools/mutation_check.py` from 18 to 30 curated semantic mutants
  covering authentication (`tokens.dart`, `provider_disconnect.dart`,
  `oauth_util.dart`), recovery (`file_guard.dart`,
  `exclusive_create_collision.dart`, `leases.dart`), and paired rolling policy
  evaluation boundaries with a 100% kill rate.

## 0.18.0 - 2026-12-27

- Compare quota forecasts against later, unseen days with
  `quotabot calibration --json`. The new `rolling_origin` section reports
  paired errors, fallback counts and day-level uncertainty. This offline
  comparison leaves live routing unchanged.
- Protect active reservations when a lease file is incomplete, oversized
  or contains duplicate identities. Conflicting updates fail and the
  original file stays intact for recovery.
- Check optional fitr measurements against the live Ollama artifact, a
  recent single-GPU observation, task coverage and the validity interval.
  Replacing a model under the same tag can no longer carry a measurement
  across artifacts. The upstream exporter is still pending.
- Add a route-only first question to the desktop activity study with
  `--activity-study --route-only`. A separate offline tool checks successive
  account reports and an optional independent count without printing raw
  activity. The default dashboard stays unchanged.
- Exercise 4,096 reservation histories, require all 18 semantic mutations
  to be caught in Linux CI, and enforce coverage floors for ten collector
  modules. Isolate Windows coverage workers and check every suite's output
  before combining results. Refresh SQLite, native build tools and desktop
  notifications.

## 0.17.0 - 2026-12-27

- Document typed shared-pool semantics in
  [docs/adr/0001-typed-shared-pools.md](docs/adr/0001-typed-shared-pools.md) and
  add an additive, fail-closed `CreditBalance` (`credit_balance`) contract
  across `ProviderQuota`, JSON Schema (`quotabot.v1`), MCP
  (`_creditBalanceSchema`), and live `Higgsfield` status-only reads while
  keeping media and prepaid credits excluded from coding route recommendations
  (`collector/test/typed_pool_and_credit_test.dart`).
- Upgrade `collector/lib/calibration.dart`, `quotabot calibration`, and
  `quotabot.calibration.v1` with additive equal-mass ECE (`equal_mass_ece`),
  Roelofs bias-corrected L2 ECE (`debiased_ece`), clustered block standard
  errors (`brier_block_se`), and `distinct_blocks`, backed by a versioned
  sanitized replay corpus
  (`collector/test/fixtures/replay_corpus/v1_scenarios.json`,
  `collector/test/replay_corpus_test.dart`).
- Add per-module LCOV line-coverage floors (`tools/check_lcov.py
  --module-floor`) across eight core and adapter targets in `tools/check.ps1`,
  `tools/check.sh`, and CI, alongside a curated pure-core semantic mutation
  runner (`tools/mutation_check.py`) that kills all 13 boundary mutants.
- Add the reproducible POSIX contributor gate (`tools/check.sh`,
  `tools/test-check-sh.sh`), expand strict `mypy` (`mypy.ini`) across all 13
  Python tooling and integration modules, and tighten boundary type validation
  without altering public wire or release contracts.

## 0.16.0 - 2026-12-26

- Add built-in status-only Higgsfield subscription credit reporting
  (`higgsfieldProviderId`, `collector/lib/adapters/higgsfield.dart`,
  `collector/lib/src/parsing/higgsfield.dart`) reading remaining media credits,
  subscription plan (`ultra`, etc.), and latest positive subscription grant via
  read-only `higgsfield account status --json` and
  `higgsfield account transactions --size 20 --json` without calling generation
  or cost-estimate endpoints and while keeping media credits excluded from
  coding route recommendations.
- Add `Higgsfield` branded icon (`_HiggsfieldH`), first-run catalog entry,
  setup guidance, sanitized shape fixture
  (`collector/test/fixtures/provider_shapes/higgsfield_account.json`), runtime
  access audit manifest (`collector/lib/runtime_audit.dart`), and unit/widget
  tests (`collector/test/higgsfield_adapter_test.dart`,
  `app/test/provider_tile_test.dart`).

## 0.15.1 - 2026-12-26

- Surface named-pool breakdowns directly on `cached` partial Antigravity
  `quotabot` / `quotabot doctor` headlines (`last known: <pools>`) while
  omitting redundant `pools` sub-rows when the headline already shows the
  split (`doctorHeadlineShowsNamedPools`).
- Keep stale refresh recovery notes visible in `doctor` and `top` when a
  cached partial-pool provider has an open pool instead of suppressing the
  note behind a spent secondary window (`staleRefreshRepeatsSpentWindow`).

## 0.15.0 - 2026-12-25

- Overhaul Antigravity named-pool presentation across Desktop (`ProviderTile`),
  CLI (`quotabot` / `quotabot doctor`), and `quotabot top`: replace duplicated
  synthetic aggregate bars and crushed narrow labels with dedicated full-width
  named-pool rows ordered open-pool-first with aligned secondary window notes on
  desktop cards, and replace redundant `PARTIAL` `pools` sub-rows in `doctor` and
  anomalous secondary `top` bars with direct ordered named-pool summaries.
- Qualify restored-capacity wait-to-reserve handoffs (`collector/lib/wait_handoff.dart`,
  `runWaitAndReserveHandoff`) and add deterministic matched replay tests
  (`collector/test/wait_lease_handoff_replay_test.dart`,
  `docs/research/2026-12-25-wait-lease-handoff.md`) verifying weight-bounded
  atomic lease admission (`effectiveHeadroom >= weightPercent`), shared-read
  coalescing, flapping/spent-window guards, lease expiry recovery, pipe-penalty
  feedback, and explicit non-global two-host lease boundaries (#308).
- Qualify outbound post-quantum TLS capability against RFC 10024
  (`collector/lib/tls_policy.dart`), wire optional fail-closed
  `QUOTABOT_TLS_PROFILE=strict_pq` inspection into `sendMetadataRequest` and
  `postOAuthTokenRequest` before credential transmission while keeping local
  loopback unchanged, add synthetic TLS endpoint verification tests
  (`collector/test/tls_policy_test.dart`), and document Dart 3.14.0 / BoringSSL
  inventory and limitations (`docs/research/2026-12-25-pq-tls-qualification.md`,
  `SECURITY.md`) (#307).

## 0.14.1 - 2026-12-25

- Retain the secondary active window (`weekly` or `5h`) on open named
  Antigravity pools (`ModelQuota.note`) in `antigravityQuotaSummaryModelQuotas`
  and surface it in `disagreementPoolSummary` and collapsed desktop
  `ProviderTile` cards so Gemini weekly headroom stays visible when the 5-hour
  bucket is tighter.
- Prepend `<N>% open; ` to `PARTIAL` Antigravity lines in `quotabot` /
  `quotabot doctor` via `doctorProviderDetail`.
- Render partial Antigravity cards with `<N>% open - <window> pool spent`,
  amber status indicators, `spent pool resets ...` copy, open pools ordered
  above spent pools, `spent` labels instead of `0% free` on spent named
  pools, and open-pool headroom in compact chips, `FleetScreen`,
  `trustedPoolHeadroom`, and `orderProvidersForDisplay`.

## 0.14.0 - 2026-12-24

- Normalize minor Antigravity refill overshoot above 1.0 (up to 1.05) in
  grouped summary and `agy usage --json` parsers, fix equal-fraction bucket
  tie-breaking, restore untouched-only `agy usage` pools, preserve better
  named pools alongside model rows, and tolerate minor reset jitter.
- Align partial-pool exhaustion across `quotabot check` (`available: true`,
  `"partial_pool": true`, exit 0 when an open pool remains), MCP availability
  and most-headroom tools, `quotabot report`, `quotabot verify`, alert
  grading, and `headroomResetByQuotaKey` routing resets when eligible open pools
  share one reset.
- Keep `llamacpp` `n_ctx_train` strictly in installed model metadata rather
  than active loaded context when `/props` is absent or unmatched, emit
  `--harness=claude_code` from `quotabot connect claude` while accepting `claude`
  as a wire alias in outcome ingestion, and update Claude `auth_required`
  guidance to suggest re-running `claude`.
- Fix Windsurf pool-specific reset precedence and breakdown `resetDate`
  retention in local state parsing and projection, and handle proto3
  zero-percent omitted pool totals in Grok billing responses while failing
  closed on inconsistent breakdowns.
- Wire read-only `loadFitrEvidenceMap` loading (`fitr.quotabot.evidence.v1`)
  across CLI, MCP, loopback HTTP, and desktop routing and model-inspection
  surfaces while skipping demo and simulation modes.
- Harden runtime, storage, and setup boundaries: strip terminal controls and
  bound lengths in user themes and markdown reports; randomize theme staging
  directories; route loopback runtime probes through `sharedLoopbackHttpClient`
  (`DIRECT` proxy); reject shell metacharacters and quote spaced executables in
  `quotabot connect` outcome hooks with categorical self-check errors; enforce
  owner-only permissions, symlink-safe reads, and atomic writes across outcome
  logs, cache scans, digest/disconnect locks, POSIX token reads, and
  `secret-tool` lookup; harden OAuth loopback capture (`GET`-only, loopback
  `Host`, constant-time state comparison); Base64-encode generated Windows
  launcher paths and resolve `%SystemRoot%` PowerShell in `tools/local-setup.ps1`;
  fix `install.sh` desktop rollback link restoration; enforce TLS 1.2+ and
  dot-segment repository validation across installers and `updater.dart`; and
  validate Windows system roots in local hardware probes.
- Update pinned CI, release, signing rehearsal, and LiteLLM Python versions
  from 3.15.2 to 3.15.3.

## 0.13.0 - 2026-12-23

- Add read-only `quotabot connect [<harness>] [--transport=stdio|http] [--verify] [--json]`
  discovering installed agent harnesses (`claude`, `codex`, `opencode-1`,
  `opencode-2`, `openclaw`, `hermes`, `antigravity`, `litellm`), rendering
  copy-only MCP configs and content-free `report-outcome` hooks without
  modifying host files, and running an in-memory MCP `tools/list` self-check.
- Surface active harness and LiteLLM pipe penalties consistently across
  `quotabot suggest` route candidates (`(-N% pipe penalty)`), `quotabot top`
  status tags and detail rows (`-N% pipe`), `quotabot doctor` JSON and human
  warnings (`pipe_penalty_percent`), and the desktop Quota Analytics
  Routed Requests card.
- Add bounded loopback `llamacpp` (`llama-server`) local runtime adapter reading
  `GET /v1/models` and optional `GET /props` (`LLAMACPP_HOST`, `LLAMACPP_PORT`
  defaulting to `8080`), stripping directory prefixes from `model_path`, plus
  runtime audit manifest entries and a dedicated monochrome vector mark in
  `app/lib/logos.dart`.
- Add opt-in, fail-closed `fitr.quotabot.evidence.v1` benchmark evidence reader
  for local models under `~/.fitr/results/*.quotabot.json` (read-only,
  symlink-refusing, 64 KiB cap, 64-file cap, failing closed on stale, future,
  digest/runtime/device mismatch, or unmapped task filters).
- Add cross-agent lease renewal: `RouteLeaseStore.renew` (`renew_lease` MCP
  tool returning `quotabot.renew.v1`, authenticated `POST /leases/renew` on
  the local HTTP server, and `quotabot lease [list|reserve|renew|release]` CLI)
  and deny `quotabot_renew_lease` alongside reserve/release/report hooks in
  OpenCode advisory presets.
- Add typed `FailureCategory` classification (`failure_category` in
  `doctor --json`) and plain-English drift/failure explanations in `doctor` and
  `quotabot top`, preserving distinct treatment of 5xx service errors versus 429
  throttling.
- Distinguish Antigravity partial pool exhaustion from full account exhaustion
  when at least one named pool still has remaining quota (`PARTIAL` in
  `doctor`, `partial (N% open)` in `top`, amber `partial` badge and
  `weekly pool spent` in the desktop card, and `FailureCategory.none` instead of
  `quota_exhausted`), keeping `providerHeadroom` fail-closed at the tightest
  pool.

## 0.12.0 - 2026-12-23

- Answer deadline-bounded advice calls (`collect`, `suggest`, `models`, and MCP)
  from fresh healthy cache while background revalidation refreshes slow adapters.
- Require confirmation before accepting an unexpectedly early Codex reset over a
  trusted baseline, and keep Antigravity pool resets visible across `agy usage`
  and live model tables without triggering false drift.
- Add uncapped real-reset `horizon_grading` (`under_1h`, `1h_to_6h`, `6h_to_48h`,
  `over_48h`) with distinct exhausted-episode gating, causal shadow
  `WeekHourConsumptionProfile`, 24-hour seasonal-naive benchmark in
  `quotabot calibration --json`, and benchmark note in
  `docs/research/2026-12-22-long-horizon-calibration.md`.
- Add `quotabot wait <provider>` (`quotabot.wait.v1`), `quotabot watch --on-restore`,
  `isCapacityRestored` / `capacity_restored` alert detection, and stale runtime
  lock pruning.
- Add content-free outcome reporting via `quotabot report-outcome`, MCP
  `report_outcome`, loopback HTTP `POST /outcomes/report`, OpenCode denial hooks, and
  bounded `harness-outcomes.jsonl` storage.
- Add bounded local-model comparison views in `quotabot top` (`c`) and desktop
  model inspection dialogs.
- Harden local HTTP/MCP header validation against duplicate `Host`,
  `Authorization`, and `mcp-session-id` headers, add pre-collection validation
  and post-snapshot clock capture in MCP tools, bound shared `agy usage` CLI
  timeouts, reject symlinks on Grok and local SQLite reads, forward POSIX
  permission hooks in `util.dart`, add `NaN` interval and inode-safe lock
  checks in the Omarchy plugin, and enforce `timeout=5` on LiteLLM Windows
  `icacls.exe` calls.
- Upgrade pinned dependencies and schemas: MCP TypeScript SDK `1.32.3`,
  TypeScript `7.1.2`, Node types `26.6.12`, tsx `4.23.16`, Agent Plugins schemas
  `1.1.0`, LiteLLM `1.115.0` (replacing `orjson` with `meteorjson`), MCP Python
  SDK `2.4.1`, `ruff` `0.17.8`, `mypy` `2.5.0`, and refreshed Dart/Flutter locks.

## 0.11.28 - 2026-12-19

- Antigravity keeps Gemini's reset visible after you switch to Opus. When
  the provider omits a spent pool, quotabot restores it from `agy usage`
  or the live model table. The CLI shows each spent pool's reset, even
  when both pools are spent. Switching pools no longer triggers a false
  warning when the weekly reset moves earlier.
- Open Settings from the tray or right-click a card to change visibility
  and alerts. In Cards, see how many cards are visible, restore hidden
  cards with Show all, or manage provider accounts. The section menu
  describes each page and reopens on the current selection. Home and End
  move to the first and last menu items.

## 0.11.27 - 2026-12-17

- Claude desktop usage history is labeled this-machine fallback. It is not an
  account-wide live read. An older snapshot that stamped that file as
  authoritative is corrected when it is loaded. Doctor says to open Claude
  to refresh the account reading. A live OAuth read stays authoritative.
- A Grok CLI file that only holds a Cursor session is named as such. That
  bearer is not sent to the xAI billing host.
- Antigravity reads the agy CLI token file
  `~/.gemini/antigravity-cli/antigravity-oauth-token` when the OS keyring
  is unavailable. The host file is not rewritten.
- Claude keeps a live weekly window and a scoped model row such as Fable when
  the usage body sets `five_hour` to null. No 5h bar is invented. A body that
  omits `five_hour` entirely is still rejected. A later read that drops the
  weekly window is still provider drift.
- `quotabot manual set` names the rejected field. `--used` above `--limit` is
  refused instead of being stored as the limit. `--reset` accepts a date, an
  ISO-8601 date-time, or a Unix epoch in seconds. A manual reset that is
  already past says to set a new time.
- Check for updates and Install latest update install the packaged archive
  for this operating system. They do not open a release page. A build that
  is already current, or newer than the published release, stays in place.
- Antigravity no longer quarantines a live weekly reading as provider drift
  when the five-hour bucket is disabled. The account card keeps that weekly
  pool, including a spent Gemini week, and still shows an open Claude and GPT
  pool separately.
- Settings is grouped by the visit: Cards, Window, Route, Alerts, and
  Updates. Check for updates lives on the Updates page. Manage profiles and
  the webhook return to the page that opened them. Section navigation,
  provider context menus, and chrome buttons share one compact menu treatment.
- Claude shows the desktop app's saved seven-day usage when the host access
  token is expired and quotabot has no grant. A missing session window is left
  off the card. Model-scoped rows such as Fable stay on the live usage read,
  which this history file does not store. A spent week keeps the last live
  weekly reset, stepped forward seven days at a time, so the card can say
  when that week returns.

- Security and trust-boundary hardening:
  - `webhook.dart` unconditionally disables HTTP redirects (including when
    `allowExternal` is enabled), rejects URLs with `userInfo` or empty hosts,
    cancels in-flight deliveries on timeout with `AbortableRequest`, and forces
    `DIRECT` routing for loopback webhooks so ambient proxy variables cannot
    redirect local alerts off-host.
  - `oauth_util.dart` and `xai_auth.dart` reject `userInfo`, whitespace, quotes,
    and angle brackets in browser and device-login URLs, restrict xAI device
    verification hosts to `x.ai` / `*.x.ai`, launch detached browser processes
    with absolute/PATH-validated executables, and fail closed on fixed-port
    IPv6 loopback bind errors outside the explicit IPv6-unsupported allowlist.
  - `util.dart` restricts Windows `PATH` executable resolution to local
    drive-rooted directories (rejecting UNC shares and skipping malformed
    entries without throwing) and enforces a single-handle `maxBytes + 1` cap
    in `readBoundedLocalFile`.
  - `profiles.dart`, `user_theme_store.dart`, `claude_session_projection.dart`,
    `adapters/grok.dart`, `auth/tokens.dart`, `local_http_auth.dart`,
    `provider_read_gate.dart`, and `leases.dart` enforce UTF-8 byte-length
    limits, owner-only hardening on desktop preference rewrites, single-read
    theme installs with pre-stat symlink checks, and symlink-safe single-handle
    bounded local file reads.
  - `catalog_audit.dart` routes model-list requests through
    `sendMetadataRequest` (`followRedirects: false`, bounded response size, and
    abortable request timeouts) without exposing URI query secrets in errors.
  - `tools/windows-space-safe-dart.ps1` falls back to standard per-user
    Flutter SDK paths in `Resolve-QuotabotFlutterTool`, matching
    `Resolve-QuotabotDartSdkPath`.
- Dependency currency and documentation:
  - Updated compatible Dart and Flutter lockfiles for `crypto` to 3.0.8,
    `http` to 1.7.0, `mcp_dart` to 2.4.5 (bounded URI template matching and
    large base64 safety with unchanged protocol behavior), `timezone` to 0.11.2
    (IANA 2026e and tzdb header bounds validation), and desktop
    `native_toolchain_c` to 0.19.3 (matching `collector/pubspec.lock`).
  - Reconciled `docs/ARCHITECTURE.md`, `docs/BUILDING.md`, and `ROADMAP.md`
    with the completed hardening boundaries and updated lockfiles.

## 0.11.26 - 2026-12-08

- Security and trust-boundary hardening:
  - Windows ACL enforcement passes target paths as UTF-8 Base64 into PowerShell
    and strictly validates SID syntax, eliminating Unicode smart-quote
    (`U+2018`-`U+201B`) string-breakout injection in `util.dart` and `setup.ps1`,
    and `setup.sh` passes quoted AppleScript commands via `on run argv`.
  - Windows and POSIX executable resolution (`util.dart`, `antigravity.dart`,
    `oauth_util.dart`, `user_theme_store.dart`, `updater.dart`,
    `integrations/litellm/quotabot_router.py`, `integrations/omarchy/plugin/collect.py`)
    uses `%SystemRoot%\System32` absolute paths and absolute non-CWD `PATH`
    entries (checking execute bits on POSIX), preventing CWD binary hijacking
    and case-insensitive Windows updater env collisions.
  - `sendMetadataRequest` and `ProviderReadOperation.get` default to
    `followRedirects: false` and bounded response bytes; Antigravity, Google
    userinfo, NVIDIA NIM, and TypeScript MCP HTTP client enforce no-redirect
    and bounded reads/timeouts.
  - Local metadata and credential stores (`cache.dart`, `tokens.dart`,
    `profiles.dart`, `manual_quota.dart`, `claude_session_projection.dart`,
    `app/lib/prefs.dart`, `quotabot_router.py`, `omarchy/plugin/collect.py`)
    use symlink-refusing exclusive atomic writes and bounded file reads;
    `user_theme_store.dart` hardens `git clone` flags, timeout kill, and URL
    checks; `mcp_http.dart` enforces per-chunk body bounds and fixes concurrent
    session-removal TOCTOU; `local_server.dart` fixes `/providers/`
    double-decoding and sanitizes error logs; `single_instance.dart` bounds
    doorbell reads and concurrent connections.
- Core correctness fixes:
  - `file_guard.dart` moves `openSync` inside `try` so transient lock contention
    never leaks an unreclaimable same-process `.claim` file; `cache.dart`
    migrates `_tryWithAnalyticsDigestLock` to `InterprocessFileGuard`, keeps
    out-of-order clock-step buckets sorted, and skips corrupt history lines
    individually.
  - `insights.dart` ensures `HeadroomBucket.fromJson`/`toJson` always emit
    finite JSON and rounds `fmtH` via total minutes (no `1h60m`).
  - `claude.dart` avoids firing outbound `/api/oauth/profile` HTTP calls during
    deferred usage cooldowns.
  - CLI `calibration`, `suggest --tuned-burn`, and `doctor` calibration headline
    read account-scoped hourly buckets; `doctor` inspects `leases/route_leases.json`;
    `watch` stops cleanly on `SIGINT` without leaking timers; `route_render.dart`
    labels admission-blocked quota accurately and formats context compactly;
    `localRouteModelAdvice` applies KV-cache context-aware fit; Ollama scalar
    `head_count_kv` respects `sliding_window_pattern`; gRPC-web Trailers-Only
    error frames parse cleanly; Windsurf/Cursor projections accept all supported
    schemas; `analysis.dart` clamps non-finite/negative inputs and preserves
    availability order in `quotaStretch`; `install.ps1` avoids leading `;` on
    empty user `Path`.
- Desktop UI, TUI, and documentation polish:
  - Card right-click/long-press menus show the active account, plan, read
    status, and recovery hint with `Refresh now`, `Copy account`, and
    `Connect / add account` actions; `Set up` dialogs show structured
    account/status metadata; the `Providers` dialog adds per-row account/plan
    subtitles and one-click `Add Codex`, `Add Grok`, and `Add Antigravity`
    account flows (wiring `OpenAiAuth().loginLoopback` in-app).
  - Frameless desktop chrome and compact route badge use `Material` surfaces so
    hover, ripple, and keyboard focus rings render reliably; Settings > Display
    adds a Theme picker usable on the Default profile (safely handling legacy
    `green-screen` aliases and missing custom theme slugs); all-hidden empty
    state links directly to Settings; expanded route banner is clickable with
    28px accessibility target height; Analytics fixes Donut/Calendar clipping,
    adds Distribution `0%`/`50%`/`100%` axis labels with dynamic axis height,
    and repaints on dark-to-dark theme switches; FirstRunWizard improves
    Light-theme contrast, adds Back, and cleans up `_connecting` on error;
    `_quit()` disposes single-instance and analytics workers cleanly and failed
    collection workers recover.
  - `quotabot top` aligns cursor navigation (`j`/`k`, `x`, `m`) with rendered
    section order, fixes stale/shared evidence width budgeting, and shows
    `refreshing...` immediately on `r`.
  - Refreshed the four README gallery screenshots and updated `README.md`,
    `docs/SETUP.md` (correcting multi-machine loopback commands to
    `quotabot mcp --http` / `bin/local_server.dart` and removing `llama.cpp`),
    `docs/PROVIDER_CLIS.md`, `docs/DATA_SOURCES.md`, `docs/USAGE.md`,
    `docs/ARCHITECTURE.md`, `docs/SCHEMA.md`, `docs/BUILDING.md`,
    `docs/DESKTOP-DISTRIBUTION.md`, `docs/ROUTING-MATH.md`,
    `docs/AGENT-GUIDE.md`, and `CONTRIBUTING.md`.

## 0.11.24 - 2026-12-08

- Antigravity now supports the first-party zero-token `agy usage --json`
  subcommand (verifying `num_turns == 0` and `usage.total_tokens == 0`, with
  bounded timeout and output size) and falls back to `fetchAvailableModels`
  when `retrieveUserQuotaSummary` returns only untouched buckets without
  `resetTime`, while preserving untouched 100%-remaining named pools beside
  active metered pools.
- Claude skips network calls for host OAuth access tokens more than five
  minutes past their recorded expiry instead of sending stale tokens into edge
  HTTP 429 cooldown windows, reporting explicit refresh guidance (`open claude
  to refresh` when a valid refresh token is present) and letting independent
  grants run cleanly.
- `quotabot doctor` reports the remaining retry delay on deferred rate-limited
  provider reads (`rate limited (HTTP 429); retry in ...`) instead of an
  opaque error row without a cooldown window, and normalizes native Windows
  path separators in Diagnostics.
- `quotabot models` surfaces KV-cache memory estimates and context targets
  (such as `comfortable fit (~10.0 GB @ 32K)`) for unloaded local models when
  a context target is active.
- `docs/SETUP.md` adds a concise multi-machine workflow section covering
  credential isolation, loopback MCP HTTP (`quotabot mcp --http`) or local HTTP
  over SSH or Tailscale, and per-host local runtimes.

## 0.11.23 - 2026-12-07

- Routing math and calibration fixes (#263, #264, #265, #266, #267, #269):
  - `computePace` projects expiring waste continuously across the 0.2%/h display
    threshold while keeping steady burn formatting unchanged, and `_confidence`
    uses `samples / (samples + 4)` whenever a fitted burn rate exists so
    confidence stays monotonic with sample count.
  - `shrinkBurnStats` pools burn estimates only within the same binding window
    class (short, daily, weekly, monthly) and leaves classes with fewer than
    three members unshrunk.
  - `tierFitAnalysis` evaluates peak usage per refill-bounded reset window with
    one-sided 95% Clopper-Pearson upper bounds, flags insufficient window
    history, and censors larger-plan recommendations when observed windows hit
    the current cap.
  - `calibration.dart` replays against the binding window deadline capped at
    the horizon, counts real exhaustion events, computes Brier skill against
    the base rate, and gates headline readiness on sample count, event count,
    and positive skill.
  - `BurnStat` estimates residual draw-down process standard deviation (`s_d`)
    so `riskAdjustedHeadroom` and `strandProbability` combine slope uncertainty
    with horizon process noise (`sqrt((se * T)^2 + s_d^2 * T)`), verified to
    improve held-out Brier skill on the corrected calibration ledger.
  - `docs/ROUTING-MATH.md` separates shipped equations from unshipped ideas and
    aligns its narrative with the live estimators.
- Local KV-cache memory fit (#268): Ollama `POST /api/show` parses transformer
  architecture metadata (`block_count`, `attention.head_count_kv`, key/value
  head dimensions) into `kvBytesPerToken`. When a context target is supplied,
  `localModelHardwareFit` accounts for weights plus KV cache plus 64 MiB
  runtime overhead and emits `hardware_fit_estimate_basis` and
  `hardware_fit_context_tokens`.
- Antigravity model catalog refresh (#271): checked 2026-12-07 against the
  Antigravity models page, live `agy models`, and Gemini Developer API
  deprecation notes. Removed deprecated `gemini-4-argon` as a standalone
  catalog flagship (effective 2026-12-15 Gemini API requests route to
  `gemini-4-carbon`), added `gemini-4-neon`, bumped `kCatalogUpdated` to
  `2026-12-07`, and preserved quota attribution for any live `gemini-4-argon*`
  rows onto `gemini-4-carbon`.
- Documentation and security maintenance (#261, #262):
  - Documented the Ubuntu `libayatana-appindicator3-1` desktop runtime
    prerequisite in `docs/ACTIVITY-TRIAL.md` and `docs/DESKTOP-DISTRIBUTION.md`.
  - Streamlined `AGENTS.md` to the shared baseline and moved the full agent
    usage contract to `docs/AGENT-GUIDE.md`.
  - Tightened `README.md` to a concise overview with four screenshots and deep
    links into `docs/`, and added dated multi-machine quota research in
    `docs/research/2026-12-07-multi-machine-quota.md`.
  - Updated `integrations/litellm` hash-locked `filelock` to `4.3.3`.

## 0.11.22 - 2026-12-03

- The Linux desktop archive opens a fixture-only first-use study with
  `./quotabot --activity-study`. It needs no subscription or source checkout.
  [Outside tester instructions](https://github.com/blisspixel/quotabot/blob/v0.11.22/docs/ACTIVITY-TRIAL.md)
- Doctor JSON supplies structured help on first-run sign-in rows. Empty-fleet
  guidance honors exclusions and profile filters. Missing Grok and Antigravity
  quota rows name the available login command.
- Codex account activity reports bounded failure reasons and retry delays when
  known. A rate-limited GitHub update check gives retry and installer guidance.
  Activity and saved account summaries use singular labels for single items.

- The optional TypeScript MCP example resolves cross-spawn 7.1.2 for the
  Windows batch-file advisory and its follow-up compatibility fixes.

- The maintainer publication helper allows 20 minutes to download a complete
  release handoff on slower connections. It can also verify a separately
  downloaded handoff ZIP against the exact GitHub workflow artifact.

## 0.11.21 - 2026-12-02

- `quotabot omarchy-accounts` inspects saved Claude, Codex and Grok account
  windows on Linux. It shows selection at capture, used percentage and reset.
  Stale, expired and ambiguous windows have no displayed balance. Local aliases
  are opt-in. The command reads aggregate metadata and leaves routing alone.

- The MCP CLI advertises compact output schemas by default. Use
  `--full-schemas` for detailed discovery. Calls retain full validation,
  structured results and JSON text in both modes.

- CLI checks show failed-read errors and name the command for a durably hidden
  provider. Filtered simulations explain their empty result in text and versioned
  JSON. MCP tool discovery describes all three capability requirements.

- `quotabot activity --codex-account [--json]` shows account-wide token
  buckets on dates assigned by Codex. Its separate profile read keeps
  omitted dates unknown and exposes source time and partial data.

- `quotabot activity [--json]` shows today's reported tokens and seven local
  dates from existing Omarchy Agents summaries. Account and machine counts
  have separate subtotals. The report includes source coverage and record
  times and reads only bounded summary files on explicit invocation.

- The Windows release installer extracts zips with the two-argument
  `ZipFile.ExtractToDirectory` API instead of `Expand-Archive`. When
  `quotabot update` launches Windows PowerShell 5.1 from a PowerShell 7
  session, the child no longer inherits a PowerShell 7 `PSModulePath`.
  That inherited path made `Expand-Archive -Force` call a three-argument
  `ExtractToDirectory` overload that .NET Framework does not have, so a
  forced self-update exited 74. A machine already on 0.11.20 still runs
  the published updater until it is reinstalled once with the updated
  `install.ps1`.

## 0.11.20 - 2026-11-17

- The Antigravity catalog matches the model page and a live `agy models`
  list checked 2026-11-17. It adds `gemini-4-hydrogen`, `gemini-4-argon`,
  `claude-opus-5-5`, and `claude-sonnet-5-5`. It keeps `gemini-4-carbon`
  and `gemini-3.8-flash`. It drops `gemini-3.5-flash-lite`,
  `claude-sonnet-4.6-thinking`, `claude-opus-4.6-thinking`, and
  `gpt-oss-120b`. The page marks the 4.6 thinking rows and GPT-OSS-120b
  removed on 2026-11-18. That account list already omitted the 4.6 ids
  and `gemini-3.5-flash-lite`, and it still included
  `gpt-oss-120b-medium`. Catalog ids are the stable prefixes of the
  effort-suffixed account ids. Claude rows omit context length because
  Antigravity does not publish it. The catalog audit compares only
  Gemini ids with the Gemini API list and says that check does not prove
  the Antigravity model page.
- The Claude and Codex stalled-grant tests allow five seconds of process
  time. The injected deadline stays 20 milliseconds, and the bound stays
  under the eight-second default, so a missed override still fails.
  Windows CI measured 2.5 seconds for the Claude case in run 44120936546.
- The Claude status projection CLI test uses the same two-minute process
  budget as the other multi-process CLI tests. It launches four collector
  processes. On macOS 26 the 30-second default timed out in main CI run
  44111848474. The projection behavior is unchanged.
- Lemonade composite leaves admit `rocmfpx`, `halogen`, and `gufo`.
  Checked 2026-11-17 at tag v2026.46.2: `LEMON_BACKENDS` adds those
  recipes, and each descriptor is a guest container with local GPU
  devices and chat-only modes. They are not `recipe: "cloud"`. A
  complete tree keeps legacy eligibility and `execution_location:
  unknown`. Container format is not on-device proof. `cloud` stays
  outside the leaf list. The `systemone` label stays informational.
  `classification` still denies text generation. The `reasoning` label
  stays undeclared.
- Hosted Ubuntu jobs select `ubuntu-26.04`, and the Linux arm64 release
  cells select `ubuntu-26.04-arm`. Checked 2026-11-17: both images are
  generally available, and `ubuntu-latest` finishes moving to 26.04 on
  2026-11-19. The x64 image readme `20261111.196.1` and the arm64 image
  readme `20261111.184.1` are both 26.04.1 LTS. The next Linux x64 CLI
  and desktop archives link the x64 image's glibc. The next Linux arm64
  CLI archive links the arm64 image's glibc. Published 0.11.19 archives
  were not rebuilt. Install smoke uses `ubuntu-26.04`, so it does not
  prove those archives run on Ubuntu 24.04. Pinned actionlint 1.7.7 stops
  its Ubuntu label list at 24.04. The ignores match only
  `label "ubuntu-26.04" is unknown` and
  `label "ubuntu-26.04-arm" is unknown`.
- LM Studio decision models stay listed and are excluded from generation
  routes. The published `GET /api/v1/models` schema, checked 2026-11-17,
  adds `type: "decision"` and still has no producer-device field.
  `capabilities.reasoning` stays undeclared.
- Ollama list responses leave capability fields undeclared. The published
  `GET /api/tags` model summary, checked 2026-11-17, omits capabilities.
  A daemon array cannot replace `POST /api/show`, whose published schema
  still carries `capabilities`. A failed show leaves those fields undeclared.
- CI, release, and the macOS signing rehearsal use the macos-26 arm64 runner
  and Xcode 26.6 build 17F113. The macOS 26 arm64 runner image readme
  20261102.0473.1, checked 2026-11-16, lists that Xcode build as the default.
  Flutter is 3.50.0 (`ab2912035e160d9cad6306df307576da6128ebdb`) and Dart is
  3.14.0. Pinned actionlint 1.7.7 does not list that runner label. The
  ignore matches only `label "macos-26" is unknown` and does not add a
  self-hosted runner list. actionlint stays at 1.7.7 because 1.7.12 still
  does not parse `concurrency.queue`.
- The desktop app depends on material_ui 1.11.1. Flutter 3.50 deprecates
  `package:flutter/material.dart`, and `flutter analyze` reports that import.
  The app imports `package:material_ui/material_ui.dart` instead. Widget
  tests find those tooltips on the material_ui widget. Flutter's tooltip
  finder still recognizes only the deprecated material library, and chrome
  tooltips set `excludeFromSemantics`.
- Antigravity overlapped account reads are awaited inside their discovery
  catch. A failure after those reads start stays an error row. Dart 3.14
  warns when a try block returns that future without awaiting it.
- Linux CLI bundles rename `libdartaotcollect.so` to `libdartaotquotabot.so`
  when they rename the launcher to `bin/quotabot`. Dart 3.14 loads
  `lib/libdartaot<name>.so` from that executable name. The collected library
  name makes the installed command run as the bare Dart runtime. macOS and
  Windows still keep the program inside the executable.

## 0.11.19 - 2026-11-16

- Linux desktop builds on Ubuntu 26.04 still compile tray_manager 0.5.3.
  libayatana-appindicator 0.5.94 deprecates `app_indicator_new`, and the
  shared `-Werror` setting was failing the plugin on that warning. The
  plugin target alone keeps the deprecation as a warning. The application
  target still builds with `-Werror`.
- Workflow runs are not cancelled. Every concurrency group keeps
  `cancel-in-progress: false` and sets `queue: max`, so a newer run waits
  instead of replacing a pending one. `ci.yml` has no concurrency group.
  A policy test fails the build if either setting regresses. Pinned
  actionlint 1.7.7 ignores only the unknown `queue` key.
- The capability catalog was refreshed on 2026-11-15. Claude is
  claude-fable-5-2, claude-opus-5-5, claude-sonnet-5-5, and
  claude-haiku-5-5. Codex is gpt-6.1-sol, gpt-6.1-terra, gpt-6-luna, and
  gpt-6-astra. Grok is grok-4.7. Antigravity is gemini-4-carbon,
  gemini-3.8-flash, and gemini-3.5-flash-lite, plus the existing
  non-Gemini rows. The LiteLLM example points its paid deployments at
  openai/gpt-6.1-sol, anthropic/claude-sonnet-5-5, and xai/grok-4.7. The
  local deployment name stays grok-code, and the Ollama example stays
  qwen3-coder. Demo route labels use codex/gpt-6.1-sol and
  antigravity/gemini-4-carbon. Model ids checked 2026-11-15.
- Raise the hash-locked LiteLLM integration to litellm 1.109.1, which
  allows Python 3.15 and still rejects 3.16. dnspython is 2.9.2, oauthlib
  is 4.0.1, and mcp is 2.3.0. filelock stays 4.2.7. jiter is 0.19.0,
  markupsafe is 3.0.4, and regex is 2026.11.15 so those wheels cover
  Python 3.15. uvloop is 0.23.0 off Windows. numpy is 2.4.6 below 3.12
  and 2.5.5 from 3.12 up, which publishes 3.15 wheels. PyYAML stays
  6.0.3, the newest release in litellm's range, and builds from the
  hashed sdist on Python 3.15. The floor stays Python 3.11.
- CI and the local gate default to Python 3.15.2. LiteLLM is tested on
  3.11 through 3.15.2. The CI test job installs Node 26.13.1 before npm
  ci. Python 3.10 and Node 20 are not supported.
- Raise the MCP example lock's hono override to 4.13.18 and
  the Hono Node server adapter to 2.1.8. Hono 4.13.18 completes the validator
  content-type fix from 4.13.16 and corrects that release's mount path
  regression. The Node adapter 2.1.8 includes the 2.1.7 static-path fix.
  The MCP SDK pin stays 1.32.1.
- Raise the MCP example lock's body-parser pin to 2.4.0, fast-uri to 3.1.9,
  ip-address to 10.7.5, and zod to 4.6.7. body-parser 2.4.0 also moves qs to
  6.17.1. The MCP SDK pin stays 1.32.1.
- `quotabot hide` and `quotabot unhide` accept a known provider or a saved
  manual entry. Any other name exits 64, prints the known list, and does not
  change the hidden set. `unhide` of a provider that is not hidden says so.
  An empty fleet route line skips a hidden login, starting with Claude, and
  uses `quotabot login <provider>` only when every named login is hidden.
  `quotabot <command> --help extra` names that command in the usage error.
- `quotabot hide` and `quotabot unhide` require a provider. With no provider
  they exit 64 and do not list or change the hidden set. `quotabot hidden`
  still lists it. Reading that set does not create empty profile or desktop
  preference directories when the files are absent. `quotabot <command> --help`
  rejects an extra word, as `quotabot help <command>` already did.
- `quotabot version` rejects unknown flags and extra arguments. `version --help`
  prints that command's options. Global help names status as the default view,
  gives doctor its own line, and states the watch interval range beside top.
- The harness pack prints an OpenCode 2 advisory fragment for changelog
  2.2.5. It uses `mcp.servers.quotabot`, pins protocol `legacy`, turns Code
  Mode off so the advisory tools stay on the native tool list, and denies
  the two lease tools. OpenCode 1 fragments stay on the V1 shape. The
  client was not installed, and an installed harness has not loaded the
  fragment.
- A closed stdout pipe does not print a stack trace. A command that already
  chose an exit code keeps it, and a command that would have exited 0 still
  exits 0. Any other stdio write failure prints one stderr line and exits 1
  when the command had not already failed. File and network errors still
  surface as before.
- `quotabot <command> --help` prints that command's options. `top --help`
  lists the shipped palettes, sort orders, and keys. It does not list
  `--json`, which `top` rejects. `top --interval` rejects a non-integer.
  Values outside 2..3600 stay clamped, and the default cadence stays
  adaptive. An unknown `--sort` or a non-integer `--interval` exits 64
  before any snapshot text.
- The catalog audit reads OpenAI `shutdown_date` values. It exits nonzero
  when a catalog model is already shut down or shuts down within 30 days.
  Other providers stay presence-only. Summaries count shutdowns and omit
  model ids.
- Agent editing rules live in `AGENTS.md`. `CLAUDE.md` imports that file.

## 0.11.18 - 2026-10-24

- Claude account usage reads send `User-Agent: claude-code/2.1` with the
  existing bearer and `anthropic-beta` header. Without that agent, the usage
  endpoint answers HTTP 429 and the last account snapshot stays on the card.
  The read is still metadata only. Print mode stays forbidden.
- The desktop first-run prompt stays dismissed after "Skip for now" or after
  the window closes on it. A later launch does not ask again. An install that
  already saved a window position, a hidden provider, or a delivered reset
  reminder is treated as already past that prompt. Finishing the walkthrough
  still saves the chosen providers.
- A stale or drifted remaining percent says `N% free, last known` or `N% free,
  last trusted`, on the same scale as a live `N% free`. A rate-limited stale
  meter uses the warning color, so a full last-known bar is not painted as
  current availability. Doctor stays on the used scale.
- Successful Claude usage reads are shared for 20 minutes when
  `QUOTABOT_MIN_LIVE_INTERVAL` is unset. That env value, from 0 through 60
  seconds, still overrides it. Other providers keep the 30 second default.
  `--fresh` still bypasses sharing and still honors provider backoff. The
  account-wide usage endpoint remains the read; print mode stays forbidden.
- An Antigravity weekly bucket that stays empty while its reset tracks the
  clock no longer quarantines model rows that recorded real usage. The empty
  bucket is dropped from the account card. A model table longer than eight
  rows names that tighter cluster on the glance. When at least two of those
  rows share a used percent tighter than the grouped summary, a `models`
  window carries that percent and provider headroom follows it.
- The MCP server accepts `2026-07-28` beside legacy initialization through
  `2025-11-25`. Metadata-bearing requests do not need a session. Quota list
  and read results stay private with a zero TTL. Cancelling one
  `subscriptions/listen` stream leaves another listener for the same quota
  resource in place. Installed harness clients were not retested.
- Local-runtime models carry `execution_location`. `remote` repeats a cloud
  or upstream veto. `unknown` keeps the loopback safety net and is not an
  on-device claim. Loaded state, localhost, KV-cache GPU offload, and a host
  GPU counter do not change it. No `on_device` value is emitted. The LM Studio
  model list, rechecked on 2026-10-22, still has no producer-device field.
- Add opt-in `quotabot claude-status`. It stores documented Claude Code
  status-line plan windows in a quotabot-owned file and drops every other
  field. The projection is session-fed, is not account-wide, and is not a
  routing input.
- Raise the hash-locked LiteLLM integration's certifi pin to 2026.10.19 and
  its aiohttp pin to 3.14.5, which also moves yarl to 1.25.1. LiteLLM stays
  at the clean 1.102.2 pin. The removed 1.107.0 wheel is not used.
- Raise the MCP example lock's Hono package to 4.13.13 and its Node adapter
  to 2.1.5. The MCP SDK pin stays 1.32.1.
- Agent editing rules say to check leftover worktrees, branches, and open
  pull requests before starting a parallel attempt, and to remove a worktree
  or branch only when its work is merged, on main, or pushed.

## 0.11.17 - 2026-10-20

- Human doctor, suggest, and top share one route line. A stale or drifted
  read names that provider. The usual-model login line is only for a fleet
  with no quota read. JSON reason and explanation are unchanged.
- Doctor progress clears with an erase-line sequence and wraps to the terminal
  width. `--verbose` keeps per-provider lines. Provenance drops a bracket
  token only when the status column already shows that word.
- `top` follows the terminal palette unless `--theme` or `--truecolor` is set.
  Retired novelty themes are gone. Community palettes no longer use magenta,
  pink, or purple stops.
- Model suggestions name the first excluded model, provider, and gate when a
  filter matches nothing. The Antigravity catalog adds gemini-4-argon, dated
  2026-10-20.
- Suggest and models help list the task values the parser accepts.
- Desktop colours come from theme files. First run opens in Dark. Light and
  System still switch live. A recommended route uses the same compact line as
  the CLI. A missing or stale read keeps the existing desktop fallback text.
  `quotabot theme` installs a user theme from a shallow git clone with hooks
  disabled, copying only regular toml files.
- CI and the local gate default to Python 3.14. Python 3.11 through 3.14 are
  tested for LiteLLM. Python 3.15 stays blocked by litellm's own
  Requires-Python. Node engines accept 24 and newer.
- The Omarchy bar ages a stored display on load. A live row older than 15
  minutes, missing its capture time, or more than two minutes ahead of the
  clock is shown as stale with its last percent. A failed refresh does not
  make that evidence newer. A rendered Quickshell panel was not run.

## 0.11.16 - 2026-10-13

Portable desktop version guidance.

- `quotabot update`, `quotabot doctor`, and the release installers name a
  hand-extracted desktop bundle whose embedded version differs from the CLI.
  The notice includes the path, archive name, checksum step, and extract
  steps. That copy is not replaced. The desktop dialog uses the installed CLI
  version, and an archive name is included only when this release ships that
  desktop asset. An upgrade that still runs an older packaged installer prints
  the notice from the new CLI's doctor and the next up-to-date update check.
- Bound CLI version and update process completion across both exit and output
  draining, including fast processes and handles retained after process exit.

## 0.11.15 - 2026-10-12

Managed desktop updates with the CLI.

- `quotabot update` and the release installers update an already installed
  managed desktop app to the same tag. A fresh install stays CLI-only. A
  running managed tray closes for the swap and opens again afterward.
  Hand-extracted versioned copies stay where they are.

## 0.11.14 - 2026-10-12

Truthful first-run guidance and independent CLI validation.

- Distinguish unavailable subscription quota from measured low quota when
  routing to a local runtime. Keep existing decision codes and candidate rules.
- Show credential readiness as `sign-in needed` without claiming authoritative
  quota evidence. Keep transport, stale-cache, and validation failures distinct.
  Doctor JSON adds `read_state` and optional `next_step` while preserving the
  normalized failure fields. Explain omitted sources and registry inspection.
- Replace doctor's self-referencing no-data recommendation with recovery steps
  in the current output. Retain concrete sign-in guidance.
- Run independent invalid capability and risk flags as separate CLI tests,
  preserving the original per-test deadline and every rejection assertion.
  Add isolated first-run text and JSON regression tests with synthetic metadata
  and owned child-process cleanup.

## 0.11.13 - 2026-10-12

Windows MCP pipe ownership and release recovery.

- Include the unpublished 0.11.12 MCP maintenance: SDK 2.4.2, a 256 KiB UTF-8
  per-message ceiling, incomplete-frame overflow closure, and explicit legacy
  initialization through 2025-11-25. Preserve subscriptions and reject invalid
  tool arguments before collection, cache access, or lease writes. Keep protocol
  errors bounded and avoid echoing rejected frames or unsupported resource URIs.
- Replace only Windows pipe input with an owned reader while retaining the MCP
  SDK parser, 256 KiB frame limit, subscriptions, and serialized output queue.
  Bound read-ahead to one 64 KiB chunk; preserve byte order and pause/cancel
  behavior. Terminate pending reads before releasing worker storage or thread
  ownership, including cancellation before read registration and late startup.
- Bundle a small Windows native asset that captures the read result and error
  atomically across FFI. Keep files, terminals, other platforms, and production
  HTTP on their existing input paths. Validate complete bundles and missing
  native-library failure, with synchronous and overlapped pipe regressions.
- Validate a fallback Windows source shim before replacing existing launchers,
  including its native build hooks. Preserve launchers when both source execution
  and the verified release download are unavailable. Require the pipe bridge
  before activating 0.11.13 or newer payloads, including unpinned Latest downloads,
  while preserving older rollback compatibility. Document compiler needs.
- Correct the Claude shared-capture test clock at the first metadata response;
  preserve production capture-time validation under slow setup.
- Add bounded, test-only VM lifetime inspection alongside the original traced
  and untraced MCP exit controls. Keep authenticated service coordinates private,
  verify the fixture VM and main isolate, and emit only fixed metadata counts.
  The tagged 0.11.12 Windows gate reproduced the shutdown timeout; that candidate
  remains unpublished. These diagnostics do not claim a root-cause correction.

## 0.11.12 - 2026-10-11

Bounded MCP input with explicit legacy compatibility. This protected candidate
remains unpublished after its Windows lifecycle release gate failed.

- Upgrade the MCP Dart SDK to 2.4.2 in both collector and desktop lockfiles.
  Limit incoming stdio messages to 256 KiB of UTF-8 before each newline,
  closing on overflow even without a newline. Keep the existing bounded
  collection shutdown path and initialization-only protocol through 2025-11-25.
- Adapt resource subscription parsing to the SDK's validated parameter types.
  Preserve alert delivery, unsubscribe, and timer cleanup. Schema-invalid tool
  arguments return tool errors before collection, cache access, or lease writes.
- Keep rejected stdio frames out of SDK runtime diagnostics and avoid repeating
  unsupported subscription URIs in errors. Preserve category-only warnings and
  protocol-only stdout, with malformed-frame sentinel regressions.
- Add exact-ceiling, aggregate-traffic, multibyte-overflow, unterminated-input,
  and post-overflow dispatch regressions. Refresh the roadmap with concrete
  acceptance boundaries for credential discovery, idle-machine truth, execution
  scope, modern MCP, and native daily use.

## 0.11.11 - 2026-10-11

Truthful discovery, shared Claude captures, and actionable local-model advice.

- Validate the current release's actual changelog through metadata preparation
  early in CI. Use the MCP TypeScript SDK product name in release notes so its
  scoped package spelling cannot be mistaken for a GitHub account mention.
  The unpublished 0.11.10 candidate passed all three quality gates but failed
  this metadata check. Its protected tag remains unchanged.
- Preserve all 32 random Omarchy alias-key bytes on Windows by opening the
  owner-only key file in binary mode. Text mode could expand a newline byte,
  making the next refresh reject the key. A deterministic binary-byte regression
  covers creation, repeated refresh, and stable redacted account aliases.
  The unpublished 0.11.9 candidate exposed this failure during release checks;
  its protected tag remains unchanged and is superseded by 0.11.11.
- Share successful, provider-identified Claude captures across processes for
  30 seconds by default, using the existing canonical cache and credential
  read guard. Preserve original capture time and expose
  `shared_from_capture_at`; distinguish live sharing from failed-read cache.
  `--fresh` bypasses sharing while retaining cooldowns.
- Attach concrete local-model advice to provider candidates and fallback
  explanations. Apply a documented 32K context heuristic, then advisory
  hardware fit, declared tier, and load state. Explain insufficient loaded
  context without changing provider eligibility or concrete-model policies.

- Report absent Cursor, Windsurf, Kiro, Antigravity, and Grok as undetected
  when neither local configuration directories nor binaries exist on PATH.
  Reserve the "installed, no data" state for when host application evidence
  is present without a readable quota database. Verification marks truthful
  absence as informative and fails unbacked installed-state claims.
- Upgrade the MCP TypeScript SDK to 1.32.1, `proxy-addr` to 2.0.8, and
  `multidict` to 6.9.1 with universal sha256 hashes across MCP client snippets
  and LiteLLM integration requirements.
- Add an Omarchy 4.0.4 bar widget that shows a redacted quotabot
  recommendation, per-account remaining headroom, reset time, and freshness.
  Refresh runs `quotabot --json` and `quotabot suggest --json`. It does not
  write stock agent usage records, switch an account, or run a model. A
  failed CLI read keeps the previous snapshot. This is source in the
  repository. A built Linux archive, a published release, and a rendered
  Omarchy installation are separate evidence.
- A spent window says which window is spent and when it resets. A cached
  weekly spend no longer adds "was spent (last known)" beside "quota above
  is last known - refresh failed". A rate limit or outage is one short note,
  without "last known" or the raw deferral line. A sign-in repair, and a
  reset that has already passed, still get their own note.
- Name an Antigravity pool split when the account card is tighter than the
  route. Doctor, top, and the desktop card list two to eight disagreeing
  pools. The suggestion names the open pool and the spent pools instead of
  calling the provider free. A route candidate, the desktop route line, and a
  low-quota alert say "open pool" for that headroom. The `model_budget`
  binding value is unchanged. Alert JSON adds optional `route_open_pool`
  when that headroom is an open model pool.
- Read a fresh Grok included window when the credits response omits a zero
  `creditUsagePercent` after the period resets. An explicit product
  `usagePercent` of 0 agrees with that omitted aggregate; a positive or
  unusable product percent does not. Billing and account reads send the
  installed Grok CLI version and the current client mode.
- Route Antigravity catalog models through the grouped quota summary. A spent
  Gemini pool no longer hides a Claude or GPT-OSS pool that the summary still
  reports as available. The Claude thinking rows declare reasoning, so an open
  Claude/GPT pool can win the default route.
- Omit a disabled Antigravity summary bucket from the account card. A
  non-binding five-hour fraction no longer becomes the five-hour bar, and an
  older per-model summary keeps each model instead of failing the read. Live
  summary requests wait for an onboarded project so an empty body cannot look
  like a full balance.
- Deny Codex request admission when `spend_control.reached` is true. The
  credit amounts on that cap stay out of included quota.
- Keep a legacy Claude read that includes `seven_day_sonnet` or
  `seven_day_cowork`, and accept a weekly scoped row named by `scope.surface`
  when `scope.model` is absent.
- Deny Codex request admission when `rate_limit_reached_type.type` names a
  rate-limit, workspace credit, or workspace usage denial. The measured
  windows stay unchanged, and an unknown type fails the read.
- Keep Claude's routines aliases as one Routines model quota, including beside
  a canonical `limits` array. The tighter alias wins. That lane does not
  replace the shared weekly bar, and `seven_day_oauth_apps` does not reject
  the shared read.
- Reject an omitted Grok `creditUsagePercent` when `productUsage` is not a
  list of objects, or when a product row reports a positive percent under
  `usagePercent` or `creditUsagePercent`. An explicit shared percent stays
  the included window.
- Keep an Antigravity model id such as `gemini-2.5h`, or an allowance id
  such as `15h`, off the five-hour account bar. `gemini-5h` still names that
  bar when the bucket omits `window`.
- Split the quota parser into a library of provider parts under
  `collector/lib/src/parsing/` without changing the `parsing.dart` import.

## 0.11.8 - 2026-10-01

Conservative model eligibility, bounded metadata operations, and reliable
owner publication.

- Update selected PyJWT and urllib3 dependencies to 2.15.0 and 2.8.0, and the
  MCP examples' fast-uri and ip-address dependencies to 3.1.8 and 10.7.3, to
  address current advisories while preserving unrelated pins.
- Require TLS 1.2 or newer for the owned Python metadata HTTPS transport while
  preserving certificate and hostname verification.
- Give Settings direct Providers, Display, Alerts, and Updates navigation, with
  a compact section selector in narrow windows. Keep Close and navigation
  outside the scrolling controls, show an owned scrollbar, and wrap action and
  switch labels at larger text sizes. Preserve existing preference, account,
  notification, and user-invoked update behavior.
- Preserve unknown local-model load state across adapters, cache, routing,
  JSON, desktop detail, and terminal inspection. Failed or incomplete load
  metadata cannot become confirmed cold capacity, an advertised running
  context, or a host-fit estimate. Keep general inventory advice available.
- Filter the desktop Models view by case-insensitive name or ID, with match
  counts, a clear action, and a distinct no-results state. Preserve snapshot
  identity, registry order, exclusions, and unknown evidence. Keep search and
  Close reachable in short windows and at larger text sizes.
- Distinguish local-runtime inventory authentication, access denial, invalid
  metadata, HTTP failure, and unreachable transport. Retain informative failure
  evidence across compatibility probes, provide matching setup guidance, and
  show empty or excluded-only runtime statuses without marking them ready.
- Apply explicit provider-routing model requirements to local candidates and
  fallback. Compute readiness from matching models, and exclude declared
  non-text or embedding catalog entries from generation capability gates.
- When shared and scoped quota are both spent, report the later recovery reset;
  retain unknown recovery when either binding reset is unknown. Preserve the
  measured minimum headroom.
- Keep LM Studio model maximum context separate from loaded-instance context.
  Aggregate coherent loaded instances conservatively and keep missing or
  malformed running context unknown, regardless of instance order.
- Resolve supported Lemonade composites from bounded component metadata.
  Propagate cloud exclusion and omit unresolved component scope with a
  count-only diagnostic. Never inspect or execute routing policies.
- Disable local-runtime metadata redirects and cap response accumulation at
  4 MiB. Move Lemonade onto the shared abortable HTTP seam, preserving client
  ownership and preventing late reads from recreating a retired pool.
- Reject malformed Ollama capability arrays as a whole while retaining
  independent upstream exclusions, rather than partially accepting positive
  declarations from invalid metadata.
- Extract the LiteLLM loopback transport into one strict-checked module.
  Bound connection, same-peer proof, headers, body, and chunk framing with a
  cumulative deadline; close owned sockets and bound asynchronous callers.
  Keep credential preflight inside the bounded worker. Preserve local fallback,
  account identity, and lease controls.
- Own installed-proxy test descendants through checked Windows job cleanup.
  Verify log-handle release and use bundled SDK cost metadata, keeping the
  fixture deterministic without weakening authentication or lease assertions.
- Keep optional analytics storage failures from blocking fresh quota advice.
  Preserve unknown burn and uncertainty for the exact account, and isolate
  local-server test state. Prune generated audit directories before traversal
  while retaining checks for every maintained runtime source.
- Publish using the validated draft creation response and release ID for
  binary uploads. Remove post-creation listing and tag lookup dependencies
  while preserving owner, exact source, fresh download, provenance, unchanged
  asset inventory, immutable publication, and stable Latest checks.

## 0.11.7 - 2026-09-30

Current model evidence, defensive metadata collection, account-safe routing,
and integration security maintenance.

- Update the hash-locked LiteLLM integration from 1.92.2 to patched stable 1.102.2,
  addressing GHSA-7hp6-4w63-5g45's proxy privilege escalation. Preserve the
  declared Python and MCP v1 compatibility; defer the newer MCP v2 dependency
  line and require installed fake-proxy evidence.
- Pin the existing Python MCP dependency to patched 1.30.0 and raise the client
  snippets' minimum to 1.30, covering upstream schema-reference and OAuth issuer
  advisories while retaining v1 transports.
- Update selected existing AnyIO, PyJWT, OAuthLib, and RestrictedPython
  dependencies to patched releases. Regenerate hashes and preserve unrelated
  pins; provider-side OAuth features require their own integration evidence.
- Refresh the curated model catalog from September 30 primary sources: Claude
  Opus/Sonnet 5.5, GPT-6/6.1, Grok 4.7, and Gemini 3.8 Flash. Remove retired
  Codex Spark and the withdrawn Antigravity Gemini 3.5 listing. Catalog hints
  remain separate from live account/model access and subscription quota.
- Keep explicitly non-text Lemonade deployments visible but exclude them from
  generation suggestions and local fallbacks. Recognize singular embedding
  labels, validate conflicting deployments, and preserve current context without
  replacing malformed values with an advertised maximum. Add the optional
  `text_generation` metadata flag and explain exclusions in terminal and desktop.
- Bind LiteLLM reservations to exact accounts. Provider-only mappings are usable
  only with one observed account; ambiguous mappings fail closed. Reject and
  release mismatched reservations rather than dispatching a fixed deployment
  against another account's quota.
- Cancel stalled Ollama and LM Studio metadata requests at their deadline,
  including partial response bodies, while retaining shared and injected client
  ownership. Reuse the cloud read's abortable request implementation.
- Reject explicit blank LiteLLM account mappings and non-finite lease weights
  instead of interpreting malformed policy values as safe routing controls.
- Add hash-locked strict Python checking for five maintained boundary helpers to
  local and CI gates, and reject unsupported SDK/Python versions before the
  Windows contributor gate. Preserve the established Dart/TypeScript checks.
- Refresh provider, reset, local-runtime, routing, and engineering evidence.
  Correct the paused Claude SDK-credit proposal and refine the standing editing
  guidance around current notices, validated boundaries, and scoped evidence.

- Find newly created owner release drafts through authenticated, paginated
  release listings. GitHub's tag lookup returns published releases only. Reuse
  the same exact-tag lookup when creating or resuming publication, preserving
  duplicate, owner, asset, and provenance checks. Preserve attested note line
  endings on Windows and include the exact tag, source, and notes in the final
  publication update to guard against the observed untagged draft behavior.

## 0.11.6 - 2026-09-13

Catalog evidence correctness and current integration guidance.

### Fixed

- Update the MCP examples' transitive Hono dependency from 4.13.3 to 4.13.7,
  including current parsing, allocation, static-generation, and escaping fixes.
  Preserve the existing MCP SDK and direct dependency pins.

- NVIDIA model discovery now reports catalog reachability without claiming a
  valid credential, trial entitlement, or known balance. Public catalogs can
  return successfully even with an invalid key. Status-only evidence remains
  excluded from model-budget routes.
- The runtime read manifest now describes NVIDIA catalog discovery and the
  actual GPU metadata probes without claiming key validation or discarded
  Windows `AdapterRAM` capacity.

### Changed

- Enforce approved human commit and tag identities for active branches and new
  tags, while pinning preserved historical tags to their exact original objects.
  Disable automated dependency update PRs while retaining security alerts and
  first-party updates. Publish reviewed release assets under the owner's
  account. Preserve existing releases, download URLs, and their original
  provenance. See [repository history](docs/REPOSITORY-HISTORY.md) for the active
  history cleanup and historical tag baseline.
- Refresh provider, runtime, MCP, Agent Plugins, and signing research and the
  roadmap's acceptance criteria. Keep editing guidance in `CLAUDE.md`, remove
  conflicting quality-gate prose, and distinguish current research from tested
  and released compatibility.
- Test prepared native Agent Plugins launches against four legacy MCP protocol
  revisions. Modern `2026-07-28` support remains pending.

## 0.11.5 - 2026-09-09

Live Claude weekly truth, glance and doctor polish, MCP shutdown ownership,
and OAuth token settlement.

### Changed

- Glance views no longer print irreversible `account` digest labels. Collapsed
  quota cards keep the provider name; open a card to see the account, including
  those short digests. Duplicate emails can still disambiguate compact route,
  notifications, and group headers when "Show account names" is on. `doctor`,
  `top`, and `suggest` follow the same glance rule. JSON and `verify` still
  carry the exact identity.

- Collapsed local runtime cards keep the loaded or ready line plus free VRAM.
  Host RAM, GPU utilization, disk inventory, loaded-model context, and the
  Models control wait for the opened card. Unselected `top` rows follow the
  same glance; selecting a local row restores the rest. `doctor` still prints
  the full local facts.

- Claude Fable keeps its glance bar on `top` and on collapsed desktop cards,
  next to the shared 5h and weekly windows. Codex Spark is an extra named
  limit on the shared weekly, so it waits for the opened card, a selected
  `top` row, JSON, and MCP. The default `doctor` line no longer headlines
  unused Spark as "most used". Spend classification stays in opened detail.
  A spent Fable pool no longer hides behind "model-specific" text in
  doctor-only output.

- Last-known remaining still uses the green-to-red headroom scale. A cached
  weekly pool at 6% free is red, not grey. Grey is reserved for drifted last-
  trusted values that were rejected. The "last known" label still marks age.

- `quotabot hide kiro` keeps a cancelled subscription off the default `top`,
  `doctor`, `status`, and `suggest` views. `unhide` brings it back; `hidden`
  lists the set, including leftovers still stored in desktop prefs. Desktop
  hide writes the same list. `top` `x` persists there too; `u` restores what
  you hid this session.

- Desktop cards and the default `doctor` view order quota-bearing cloud rows,
  then local runtimes, then idle cloud with no windows. A ready Ollama is no
  longer buried under Cursor with no live data. Unselected `top` rows also
  keep Grok and Antigravity notes for the selected row.

- `doctor` no longer re-lists tools you already hid, or tools already in the
  table. Local doctor rows lead with free VRAM, then host inventory. Collapsed
  status-only cards keep unpublished trial notes for opened detail.

- Ancient last-known rows whose meter has already been withdrawn sit in `top`
  IDLE rather than NEEDS ATTENTION. Signed-out, drifted, and recent cached
  rows stay in the attention band.

- `top` `m` inspects models for the selected local runtime, using the same
  registry order as the desktop Models dialog: loaded first, then installed.
  Each line reports residency, context, capabilities, and why that model is
  eligible or excluded. Host RAM and GPU stay on the selected row. A large
  inventory shows eight models and points at `quotabot models` for the rest.

- The expanded header recommendation uses the same accent weight as compact
  Next, instead of a muted caption. A missing safe route stays amber. A
  measured subscription says percent included on that line, not percent free.
  Compact warnings share one keyboard-focusable control so they stay reachable
  and do not crowd the Next chip.

- Glance views omit local inventory labels such as `14 models`. The count
  remains in JSON and opened detail.

- Settings action buttons stay on one line instead of splitting words such as
  Connections across two lines. The Updates section now has Install latest
  update, which runs the checksum-verified CLI updater. The tray window is
  still not replaced by that command; restart it after a matching desktop
  install.

- Agent editing guidance in `CLAUDE.md` now names the canonical collector
  seams and the contributor gate. `AGENTS.md` stays the shipped MCP and CLI
  contract and no longer duplicates the roadmap queue.

### Fixed

- A live Claude `/usage` session row that omits `resets_at` is no longer
  rejected as an invalid response, and no longer quarantined as
  "5h reset disappeared". That used to freeze last-known 5h and weekly bars,
  including a green 5h leftover, while the Claude app already showed the
  weekly pool spent. Weekly rows still need a parseable reset. The 5h window
  disappearing entirely is still drift.

- `doctor` no longer lists a leftover 5h bar next to a spent weekly cap. The
  binding window is the one that matters; a green or partly-used short window
  under a spent longer one is unusable, matching desktop and `top`. A spent
  weekly glance is just that pool spent plus when it resets - not a leftover
  5h bar, and not a second Fable weekly spent on the opened card, selected
  `top` row, or doctor. Doctor names it `spent` instead of `100% used`.

- Desktop Install latest update stops the CLI updater if it exceeds the wait,
  instead of leaving that process running after the dialog times out.

- MCP shutdown stops new snapshot admissions, waits a bounded time for the
  current snapshot, adapters, grant refreshes, and metadata gates, then
  retires the shared HTTP client. A late continuation can no longer open a
  new keep-alive pool after the server entrypoint returns. Snapshot settle
  and owned-work drain share one deadline so shutdown cannot stack two full
  waits before the process can exit.

- Claude, Codex, Grok, and Antigravity token POSTs keep ownership until the
  original OAuth request settles. A successful late rotation is still saved
  after the publication deadline. Desktop close waits for those grant
  transactions before dropping the worker's HTTP client.

- Grok personal CLI logins with `principal_type` `User` are readable again.
  Current first-party `~/.grok/auth.json` records still carry `principal_id`
  and `team_id` on that personal row. The collector treated any extra identity
  field as an unproven principal, so a signed-in Grok CLI showed as identity
  unavailable and then sat behind a retry deadline with no windows.

- Antigravity reports the shared pool `agy` actually spends. The previous live
  read used `cloudcode-pa.googleapis.com`, which returns remainingFraction 1.0
  for Gemini buckets even while the account is consuming quota; 0.11.3 then
  correctly marked that sliding unused reset as drift, so the card stayed at a
  last-trusted 100% free. The adapter now calls `retrieveUserQuotaSummary` on
  `daily-cloudcode-pa.googleapis.com`, the host `agy` uses, and surfaces the
  grouped weekly and five-hour limits. A malformed summary does not fall back
  to the always-full Cloud Code Assist table. Validated on 2026-09-08 against a
  Google AI Pro account whose Gemini five-hour and weekly buckets were in use.

## 0.11.4 - 2026-09-07

This is the published form of the work tagged as 0.11.3. That tag built and
audited its complete asset set, but publication failed closed: the release
workflow requires the tagged commit to be the protected `main` tip, and a
documentation commit landed on `main` while the build was running. The tag
ruleset forbids moving or deleting a `v*` tag, so the same changes ship here.

### Fixed

- Cached quota with no reset boundary anywhere no longer keeps drawing a meter
  indefinitely. A credit or metered pool carries no reset for the existing
  boundary rule to act on, so a seven-week-old reading still rendered as a
  confident bar that read, at a glance, as fully free. Past one weekly window the
  last known percentage and its age are still reported, because that number
  remains the most useful evidence available, but the meter is withdrawn rather
  than asserting a currency the reading cannot support. Only a boundary still
  ahead of the observation counts as bounding the reading: one that already
  passed constrains nothing going forward, which is how a months-old credit
  balance kept drawing a full-width bar. `top` and the desktop share one rule,
  so neither surface draws a level the other withholds.
  Evidence inside a live window and every row with a reset boundary are
  unchanged.
- Terminal recovery instructions wrap instead of losing their second half to an
  ellipsis, so a row states both the diagnosis and the repair step at ordinary
  widths. The line budget stays bounded, and only the last line can still be
  trimmed.
- Antigravity fails closed on a malformed model fraction whether or not a reset
  accompanies it. The fraction parser returns null for an absent value and an
  out-of-range one alike, so an unparseable fraction was fatal when a reset was
  present but silently skipped when it was not, dropping a possibly-binding pool
  and reporting the survivors as the whole account. A genuinely absent fraction
  still identifies the non-metered helper rows.
- Kiro reports a spent pool from any usage breakdown, not only the first. Its
  breakdowns arrive in producer order rather than severity order, so a healthy
  leading row hid a fully spent sibling. It now uses the same scan Cursor and
  Windsurf already shared, promoted to one function instead of three copies.
- Local host memory, adapter, and utilization are separate detail lines rather
  than one joined sentence. Joined they formed the longest string in the
  product, which no provider card or terminal row could render whole, so the
  local runtime section was cut off mid-figure on both surfaces. Local card
  details also wrap now; cloud details already did.

- A quota window whose reset boundary advances with the clock while nothing has
  been consumed is rejected as evidence. A fixed reset holds its timestamp until
  it passes and a genuine rolling window only moves as recorded usage ages out,
  so a boundary that keeps pace with the clock over zero usage never arrives and
  cannot expire the reading. Antigravity reported exactly that shape, which
  pinned it at a permanent full balance that won every route. It is now shown as
  drifted and last-trusted, and routing falls to a provider with a real number.
  Two guards keep the rule tight: a boundary that had already passed may still
  move, because naming the next window is what a healthy idle provider does; and
  the check applies to a provider's own windows, never to a model-scoped pool,
  so one degenerate scoped boundary cannot quarantine a healthy shared window.
- Desktop provider ordering is stable and admission-aware. Dart's list sort is
  not stable and the display order recomputes every build, so providers at equal
  headroom could swap places between repaints; every mode now falls through to a
  name-then-account tie-break. "Most available" also ranks a pool that denies
  requests below every admitted one instead of leading on headroom the caller
  cannot spend, and alphabetical ordering ignores case. The ordering is a pure
  function so these rules are tested directly.
### Changed

- The middle `top` band is named for what its rows share. It holds stale
  evidence and hard failures alike, and a signed-out or errored provider has no
  cached value, so `CACHED` became `NEEDS ATTENTION`. Grouping is unchanged: a
  failure is still never idle.
- A healthy desktop window names its reset event instead of showing a bare time.
  "23% free   Fri 1:59 AM" read equally as "expires then" or "refills then",
  while a spent card already said "available Sat 7:03 AM" and `top` already said
  "resets". Healthy cards now say "resets Fri 1:59 AM", so both states and both
  surfaces name the event rather than only its time.
- The desktop update dialog states that quotabot cannot install its own update
  and that the next steps are manual, and its actions all say `release` rather
  than promising an `update` that opens a web page. On macOS an available update
  also names Gatekeeper's block on the current unsigned builds and points at
  System Settings, Privacy and Security, without suggesting anyone weaken a
  platform protection.

## 0.11.2 - 2026-09-05

### Fixed

- Smart refresh checks current quota within five minutes subject to provider
  retry delays, including weekly-only plans and off-cycle resets. A recently
  expired pool receives bounded renewal
  checks, and returning to a visible desktop coalesces recovery with any active
  read. Old percentages remain unavailable until a fresh response confirms the
  replacement window.
- Claude, Codex and Grok coordinate quota reads across processes by supported
  credential/account identity and metadata purpose. Retry delays survive normal
  restarts, and a timed-out caller cannot release an active request's guard.
  Healthy accounts can refresh independently. Fixed intervals retain explicit
  retry floors for transports without this coordination; very long waits no
  longer overflow desktop, terminal or MCP subscription timers.
- Codex collection and identity discovery honor `CODEX_HOME`. Explicit provider
  or model admission denial preserves measured quota while blocking advice,
  availability and new or reused leases. Unknown serialized admission remains
  unavailable. A blocked local model cannot qualify provider fallback, while
  healthy sibling models retain their own readiness.
- Claude classifies both responses in its single malformed-response retry,
  preserving a subsequent throttle, permission failure or service error.
  Bounded credential-to-pool associations preserve the correct last-known card
  across collection workers without proving fresh identity or entitlement.
- Grok reads the current first-party CLI included-credit billing surface. It
  verifies personal/team principal identity, discovers independently owned
  grants, and keeps an optional grant failure from hiding a usable host account.
  Paid, prepaid and on-demand values are not added to included quota.
- Desktop collection reuses one managed worker. Refresh publishes bounded
  results immediately; cooperative close waits for original adapters and usage
  reads before closing pooled connections. Only full-application Quit may end
  the process after its grace period.
- Desktop and terminal recovery labels distinguish a failed metadata check
  from spent quota. Measured balances stay visible beside access denial, and
  collapsed provider cards retain the reason they are unavailable.

### Compatibility

- Grok now identifies proved pools with opaque personal/team identities. Saved
  profiles using old email-based Grok selectors must select the current account
  again; quotabot does not silently widen an exact account filter.
- JSON adds optional `request_admission` evidence. Existing schema versions and
  routing policies remain compatible. OAuth token-exchange lifetime and bounded
  MCP shutdown are separate follow-up work described in the September review.

### Validation

- Isolated regressions cover reset confirmation, manual and foreground refresh,
  cooldowns across processes, delayed request settlement, credential replacement,
  admission across CLI/MCP/HTTP and desktop, modern Grok metadata, and long-lived
  subscription timers. They do not establish the cause of an individual user's
  earlier display disagreement or certify an installed third-party harness.

## 0.11.1 - 2026-09-05

### Changed

- The README presents four static views and a wide mini-view strip, with a
  repeatable capture command. Analytics chart labels share the application's
  font family instead of relying on a separate canvas default.

### Fixed

- Desktop refresh publishes collected quota before reading advisory analytics.
  One background worker retains only the newest queued snapshot, and late
  results cannot overwrite newer quota or profile state. Pending or unavailable
  adjustments are visible; low-quota alerts still arrive promptly without an
  unqualified alternative account.
- Ollama aliases with declared or unresolved upstream configuration no longer
  qualify local/quota budgets, readiness preference, or advisory host fit.
  Private upstreams remain distinct from paid or public-cloud claims, and the
  desktop and CLI explain the exclusion without exposing target addresses.
  Embedding-only inventory also cannot qualify a provider generation fallback.
- A CLI schedule-hint test now keeps its supported slot ahead of a possible
  startup hour boundary, with a fixed-clock regression preserving strict
  before-reset scheduling.
- Harness recipes use OpenClaw's supported advisory filter key and explicitly
  disable Hermes resource and prompt utility tools. The configured advisory
  surface remains distinct from the MCP server's complete tool catalog.

## 0.11.0 - 2026-09-05

### Added

- A local-model detail view opens from each runtime's desktop card using the
  displayed snapshot. It shows every model's readiness, reported capabilities,
  context, quantization, memory evidence, advisory fit, and routing exclusions.
  The view supports keyboard navigation and large text without refreshing a
  runtime or loading a model.
- Versioned advisory configuration for OpenClaw, Hermes, and OpenCode 1, plus
  CLI recipes for pi and NemoClaw. The renderer never changes host configuration
  or reads credentials. Native CI checks the existing metadata-only MCP
  initialization and tool-list exchange; installed-harness loading remains
  explicitly unverified.
- `quotabot mcp` exposes the existing stdio or authenticated loopback MCP server
  from the ordinary release CLI. Source entrypoints remain supported. A portable
  Agent Plugins 1.0.0 package supplies quota advice, canonical MCP configuration,
  and explicit profile-path preparation without loading a model or changing
  host configuration.

### Fixed

- A desktop refresh preserves a profile selected while advisory analytics are
  loading, so completion cannot restore the previous account filter.
- The optional TypeScript MCP client lock updates fast-uri to 3.1.7 and qs to
  6.16.0, resolving six dependency advisories without changing the direct SDK.
- Screenshot and desktop readiness automation skip platform notification
  registration, delivery, scheduling, and cancellation. Isolated checks no
  longer register the production Windows notification identity or change its
  pending reminders; normal desktop notifications remain enabled by preference.
- Ollama's explicit `thinking` capability now reaches reasoning model filters.
  Missing or malformed declarations remain unknown, and existing context,
  spend, embedding, and execution-location gates still apply.
- Windows fallback GPU discovery reports names and counts without treating
  the 32-bit `AdapterRAM` field or aggregate GPU Engine counters as trustworthy
  per-device memory and activity. Supported NVIDIA driver evidence remains
  available.
- MCP disconnect cleanup now disposes subscribed polling timers, releases HTTP
  session slots after authenticated termination, and closes multiple sessions
  without mutating an active iteration. HTTP shutdown cancels its signal
  subscription and stops the server once. Explicit HTTP-only bind options are
  rejected in stdio mode, including when they equal the default values.

### Validation

- Dashboard regressions cover a successful manual refresh from 95 percent to
  70 percent remaining on the same account and window, capture-age updates,
  coalesced repeated clicks, and a spent weekly cap overriding a healthy short
  window. These synthetic checks do not establish the cause of any particular
  user-reported stale display.

### Changed

- The September product plan prioritizes inspectable local-model choices,
  everyday Windows, macOS, and Linux quality, and versioned advisory support for
  OpenClaw, NemoClaw, pi, Hermes, and OpenCode. Dated primary-source research
  records the implementation gaps, compatibility limits, and acceptance tests.
  Useful product development continues while publisher identities are
  provisioned; native signing and exact-artifact validation remain 1.0 gates.
- MCP planning now records the published `2026-07-28` revision separately from
  quotabot's implemented `2025-11-25` contract. Integration guidance no longer
  implies that an API key inherits a coding subscription's included quota.

## 0.10.3 - 2026-09-02

### Added

- Reachable local runtimes now include bounded, passive host RAM and GPU memory
  pressure. Supported NVIDIA drivers also report device utilization, while
  Windows can use the busiest supported GPU Engine counter for NVIDIA, AMD, or
  Intel hardware. Every value is labeled as local-host evidence and never
  attributed to one model.

### Fixed

- Local runtime summaries now lead with the model actually loaded, its running
  context, and GPU-resident bytes. A loaded model is called `loaded`, not `in
  use`, because residency alone does not prove active computation.
- Healthy idle runtimes now distinguish `ready - no model loaded`, `reachable -
  no local models installed`, and `reachable - cloud routes only` from a truly
  unreachable daemon. Installed model count and disk size remain secondary
  inventory detail.
- Cloud-offloaded Ollama entries can no longer inherit a locally loaded state
  from the daemon inventory.

### Changed

- The curated model catalog and provider cross-check guidance are current as of
  2026-09-02. Claude now includes Fable 5.1, Opus 5, Sonnet 5, and Haiku 4.5;
  Codex includes GPT-5.6 Sol, Terra, and Luna plus the current Spark preview and
  GPT-5.5; Grok includes 4.6 and 4.5; and Antigravity reflects its current
  Gemini, Claude, and GPT-OSS lineup.
- Anthropic's current five-hour and Fable plan semantics, Codex banked resets,
  Antigravity's two shared model groups, and the current Cursor, Windsurf,
  Devin, and Kiro limit shapes are documented without treating repeated model
  gates as independent spendable pools.
- Linux desktop prerequisite installation now retries both bounded package-index
  and package-download operations, so a transient Ubuntu mirror slowdown does
  not abort an otherwise healthy CI or release run.

## 0.10.2 - 2026-09-01

### Fixed

- Stable CLI and desktop update discovery now use GitHub's dedicated
  latest-release endpoint instead of deriving the current stable from large
  release-list pages. Growth across historical release metadata can no longer
  exhaust discovery or hide the stable release.
- Preview CLI and desktop discovery now read smaller bounded release pages while
  retaining the whole-request byte and time limits.

### Changed

- Stable 0.10.2 promotes the exact `0.10.2-rc.1` runtime after its immutable
  14-asset release and complete Windows, macOS, and Linux install lifecycle
  passed. The installed stable-channel regression now resolves GitHub Latest
  directly and verifies the exact target and update state on every supported
  operating system.

## 0.10.2-rc.1 - 2026-09-01

### Fixed

- Stable CLI and desktop update discovery now use GitHub's dedicated
  latest-release endpoint instead of deriving the current stable from large
  release-list pages. Growth across historical release metadata can no longer
  exhaust discovery or hide the stable release.
- Preview CLI and desktop discovery now read smaller bounded release pages while
  retaining the whole-request byte and time limits.

### Changed

- The three-OS install smoke now calls the installed binary's stable channel and
  requires the `quotabot.update.v1` response to resolve the exact GitHub stable
  Latest tag with the correct update state. This covers channel discovery in
  addition to exact-tag self-update and canonical installer acquisition.

## 0.10.1 - 2026-09-01

### Added

- Provider renames now have a bounded startup cache coordinator that preserves
  validated snapshots, drift records, raw history, hourly buckets, analytics
  checkpoints, and legacy bucket ownership byte for byte under the canonical
  provider id. The shipped alias map remains empty until a real rename is
  needed.
- Durable per-alias receipts record only bounded roles, opaque account digests,
  branch digests, and migration state. Process crash regressions cover every
  prepared, target-install, and receipt-publication boundary.

### Fixed

- Mixed-version provider writers now share retired-then-canonical evidence lock
  order across processes and isolates. A one-sided retired advance is carried
  forward, independent branch advances quarantine only the affected identity
  and tier, and canonical deletion cannot resurrect retired evidence or a raw
  compatibility fallback. Proven legacy account files move into opaque
  canonical account storage while retaining their released raw lock domain.
- Cache-only reads, live admission, drift handling, analytics, CLI collection,
  and MCP cache decisions fail closed when a provider-id receipt is missing,
  malformed, partial, or contradicted by a later retired write.

### Security

- Provider-id migration rejects links, malformed roots, invalid source or
  canonical evidence, unsafe filename components, future timestamps, impossible
  bucket moments, and corrupt receipts before mutation. Alias count, root scan,
  record count, record bytes, total evidence bytes, lock acquisition, and
  receipt size are bounded, with cooperative wall-time checks between bounded
  filesystem operations.

### Changed

- Stable 0.10.1 promotes the exact `0.10.1-rc.1` runtime after its immutable
  14-asset release, three-OS clean-install and upgrade matrix, source setup, and
  real installed self-update all passed. Windows and macOS remain explicitly
  unsigned transition artifacts while publisher identity provisioning and
  protected signing rehearsals continue.

## 0.10.1-rc.1 - 2026-09-01

### Added

- Provider renames now have a bounded startup cache coordinator that preserves
  validated snapshots, drift records, raw history, hourly buckets, analytics
  checkpoints, and legacy bucket ownership byte for byte under the canonical
  provider id. The shipped alias map remains empty until a real rename is
  needed.
- Durable per-alias receipts record only bounded roles, opaque account digests,
  branch digests, and migration state. Process crash regressions cover every
  prepared, target-install, and receipt-publication boundary.

### Fixed

- Mixed-version provider writers now share retired-then-canonical evidence lock
  order across processes and isolates. A one-sided retired advance is carried
  forward, independent branch advances quarantine only the affected identity
  and tier, and canonical deletion cannot resurrect retired evidence or a raw
  compatibility fallback. Proven legacy account files move into opaque
  canonical account storage while retaining their released raw lock domain.
- Cache-only reads, live admission, drift handling, analytics, CLI collection,
  and MCP cache decisions fail closed when a provider-id receipt is missing,
  malformed, partial, or contradicted by a later retired write.

### Security

- Provider-id migration rejects links, malformed roots, invalid source or
  canonical evidence, unsafe filename components, future timestamps, impossible
  bucket moments, and corrupt receipts before mutation. Alias count, root scan,
  record count, record bytes, total evidence bytes, lock acquisition, and
  receipt size are bounded, with cooperative wall-time checks between bounded
  filesystem operations.

## 0.10.0 - 2026-08-31

### Added

- `quotabot update` provides checksum-verified, transactional self-update from
  the CLI with stable and preview channels, exact-tag installs, read-only
  checks, forced reinstalls, machine-readable results, rollback protection, and
  installed-version verification. Release candidates follow the preview
  channel and promote naturally to their final stable release.
- Per-request routing now includes cache-only decisions, deterministic receipts,
  active quota leases, provider and account filters, named profile preferences,
  local-first and quota-stretch policies, and bounded alert subscriptions across
  CLI, MCP, and loopback HTTP surfaces.
- Model routing includes capability and budget filters, spend classification,
  local readiness, hardware-fit guidance, cloud-offload detection, and optional
  use of included quota projected to expire unused.
- The optional desktop app includes the current build, explicit stable and
  preview update discovery, grouped provider and display settings, analytics,
  routing explanations, and portable bundles for Windows, macOS, and Linux.

### Fixed

- Windows self-update works from Windows PowerShell 5.1 by using the .NET
  cryptography API and preserving the downloaded archive's `.zip` suffix.
  Affected rc.16 installations can recover once with the exact v0.10.0
  installer, after which normal self-update resumes.
- Cache evidence transactions serialize across processes and isolates, recover
  abandoned claims only behind the native lock, preserve bounded acquisition
  time, and reject unsafe or malformed cache roots before mutation.
- Claude authorization, account cleanup, explicit disconnect, partial-cache
  recovery, drift quarantine, loopback request completion, MCP capacity
  recovery, and provider-specific parsing retain focused regression coverage.

### Security

- Release archives include the exact updater scripts they execute. Each archive
  and required SHA-256 sidecar is shape-checked, attested, freshly downloaded,
  and reverified before an immutable draft can publish.
- Authenticated loopback routing proves the exact server connection before
  disclosing its bearer. Unauthenticated account labels are pseudonymized, HTTP
  and MCP bodies are bounded by size and wall-clock deadlines, and secret-capable
  local files retain checked owner-only protection.
- Runtime policy continues to reject direct paid model, chat, image, and content
  generation endpoints. Quota and routing reads make no model calls and never
  read prompts or source code.

### Changed

- Stable publication now explicitly requests GitHub Latest and fails if the
  canonical Latest pointer does not match the audited stable tag. Hosted install
  smoke exercises both exact-tag acquisition and the unversioned
  `releases/latest/download` path on Windows, macOS, and Linux.
- GitHub metadata reads use an explicit existing `GH_TOKEN` or `GITHUB_TOKEN`
  when present without including that credential in output or errors.
- Stable 0.10.0 promotes the fully verified rc.17 stabilization inventory and
  becomes the default installer release. Windows and macOS artifacts remain
  explicitly disclosed unsigned transition artifacts until owner identities and
  protected signing rehearsals are complete. Checksums and GitHub provenance
  remain required, and platform protections must not be bypassed.

## 0.10.0-rc.17 - 2026-08-31

### Fixed

- Windows self-update now computes the release archive hash through the .NET
  cryptography API instead of depending on a PowerShell module command that can
  be absent from a child Windows PowerShell session.
- The Windows installer now keeps the downloaded archive's `.zip` suffix, so
  Windows PowerShell 5.1 can extract it before transactional activation.

### Changed

- Release metadata reads authenticate to GitHub when an explicit `GH_TOKEN` or
  `GITHUB_TOKEN` is already present. The token is accepted only for the fixed
  GitHub API request and is never included in output or errors.
- Hosted self-update smoke now preserves bounded JSON failure output and reruns
  the failed exact install without JSON solely to expose actionable installer
  diagnostics.
- The Windows installer hash implementation has an executable regression with
  the PowerShell module path removed, alongside the existing transactional and
  hosted cross-platform lifecycle checks.

Windows rc.16 installations that encounter its bundled updater defect must run
the exact rc.17 installer once. The immutable rc.16 archive cannot be changed;
normal `quotabot update` operation resumes from rc.17 onward.

Both repository signing modes remain `unsigned` until owner identities, exact
environment values and credentials, and successful native rehearsals exist.

## 0.10.0-rc.16 - 2026-08-31

### Added

- `quotabot update` now discovers published GitHub releases only when invoked,
  follows the preview channel automatically from a release candidate, and
  supports read-only `--check`, explicit `--stable` or `--preview`, exact
  `--target`, controlled `--force`, and `quotabot.update.v1` JSON output.

### Security

- CLI release archives now carry the exact Windows and POSIX installer scripts
  used by self-update. The archive checksum authenticates those scripts as part
  of the downloaded archive, while the release publishes independently
  verifiable GitHub build provenance. The command never executes a mutable
  branch copy.
- Self-update selects one validated immutable tag, downloads the matching native
  archive and required SHA-256 sidecar, uses the existing rollback-protected
  generation switch, and verifies the extracted binary before activation plus
  the installed binary afterward.

### Changed

- Native packaging, archive verification, and source setup now require the
  bundled updater scripts. Both convenience installers enforce that requirement
  for exact rc.16 and later tags while retaining bootstrap and rollback
  compatibility with older stable archives.
- CLI and desktop release discovery now use small, stream-bounded pages under
  one deadline; exact CLI targets use GitHub's direct tag endpoint.
- The POSIX PATH shim now resolves the active generation once and executes its
  retained immutable path, so a reader already dispatching during an update
  cannot race the stable symlink switch.

Both repository signing modes remain `unsigned` until owner identities, exact
environment values and credentials, and successful native rehearsals exist.

## 0.10.0-rc.15 - 2026-08-30

### Security

- Cache evidence transactions now use the shared claim-backed native guard, so
  provider/account snapshot, drift, history, bucket, and recovery critical
  sections serialize both processes and isolates. Long operations retain their
  exact process-generation claim instead of letting a stale-age heuristic admit
  a second isolate.
- Evidence guards reject non-directory cache roots, unsafe lock leaves, and
  malformed live claim objects before entering a cache transaction. Abandoned
  empty, malformed, and prior-process claims remain recoverable only after the
  native lock proves that no process owns them.

### Changed

- Multi-lock cache recovery preserves the released legacy-then-canonical order,
  applies one 30-second acquisition budget across the whole operation, and
  releases every acquired native lock and owned claim after partial failure.
- The Windows and macOS signing environment shells now require maintainer review
  and accept only protected `main` or `v*` deployments. This is policy
  scaffolding only; neither environment contains signer values or secrets.

Both repository signing modes remain `unsigned` until owner identities, exact
environment values and credentials, and successful native rehearsals exist.

## 0.10.0-rc.14 - 2026-08-30

### Changed

- Windows release signers now prove an exact full-tree unsigned-to-signed delta
  for the original PE catalog. The byte-level gate permits only a well-formed
  appended Authenticode certificate table and its required PE header fields.
  Credential-free packaging jobs independently download and revalidate the
  unsigned handoff, regenerate its catalog, and repeat the delta gate before
  accepting a signed candidate.
- A protected, nonpublishing Windows signing rehearsal now exercises both CLI
  and desktop candidates with short-lived Azure OIDC, exact catalog signing,
  native verification, cleanup on every exit, and bounded retained evidence. A
  separate credential-free job repeats the complete validation from clean
  unsigned and signed artifact downloads.
- Final release publication now binds the exact draft title and body digests in
  addition to the immutable asset manifest, tag, commit, and prerelease class.
- Apple notary identifiers are documented at repository-variable scope so the
  credential-free release preflight can validate and snapshot them before the
  protected signer starts. Signing activation and signed candidate lifecycle
  steps now have an executable, non-circular operator order.
- Windows and macOS rehearsal instructions now include exact dispatch, watch,
  download, receipt-validation, and evidence-retention steps. Release guidance
  also distinguishes stable tags from prerelease install-smoke targets.

Both repository signing modes remain `unsigned` until owner identities,
protected environments, credentials, and successful native rehearsals exist.

## 0.10.0-rc.13 - 2026-08-30

### Security

- The macOS release workflow now has an isolated, fail-closed Developer ID path
  for both CLI and desktop candidates. Complete unsigned inventories produce an
  exact inside-out plan, protected jobs sign with hardened runtime and a secure
  timestamp, and an allowed-delta gate rejects changes outside planned Mach-O
  files and bundle signature metadata.
- Apple notarization acceptance is bound to the exact submitted archive,
  its freshly extracted post-signing inventory, the original signing plan, and
  architecture-specific code-directory hashes. Final verification chains the
  desktop through its bounded stapling delta, checks every signature, authority,
  team id, timestamp, runtime flag, and embedded entitlement, requires
  Gatekeeper to report `Notarized Developer ID`, and validates the desktop
  staple.
- The protected macOS jobs use a temporary keychain and delete the certificate,
  notary key, raw Apple responses, submission archive, and candidate. A manual
  rehearsal workflow exercises both surfaces without creating a release or
  retaining a signed candidate.
- Release preflight now snapshots the validated signing modes, Windows
  subscriber EKU, and macOS identity, team, and notary identifiers for the
  entire run while clearing inactive policy fields. Final publication also requires each signed Windows and
  macOS archive digest to match the exact fresh-download asset that passed native
  verification.
- macOS build, signing, packaging, verification, and rehearsal jobs use the
  explicit `macos-15` arm64 image and Xcode 16.4 build 16F6. CI compiles real
  arm64 fixtures and exercises hardened ad hoc signing, inside-out order,
  entitlements, architecture selection, and code-directory parsing with Apple's
  installed tools before credentialed rehearsal.

### Fixed

- Direct Developer ID distribution uses a dedicated empty entitlement set
  instead of inheriting the App Sandbox entitlement, preserving the desktop
  app's read-only access to local provider quota metadata.
- Native candidate inventories now cover Windows PE and macOS Mach-O code,
  safe in-tree macOS symlinks, complete file and directory modes, and complete
  candidate contents across build, signing, packaging, and fresh-download
  verification.
- The 0.10.0-rc.12 install, upgrade, source-setup, and desktop-run matrix passed
  on Windows, macOS, and Ubuntu, closing the stabilization acquisition gate.

## 0.10.0-rc.12 - 2026-08-27

### Security

- The bundled LiteLLM router now authenticates the exact loopback server and
  TCP connection with a nonce-bound HMAC proof before sending the stable local
  bearer. A different process that binds the configured port first receives no
  credential, while valid exact-account reads and lease mutations continue on
  the proven connection.
- The Python MCP Streamable HTTP example disables ambient proxy inheritance, so
  its loopback bearer cannot be forwarded through an `HTTP_PROXY`, `HTTPS_PROXY`,
  or equivalent environment setting.
- MCP HTTP token inputs are capped at 4 KiB. Token files remain regular-file
  only, reject unsafe POSIX group or other mode bits, and enforce the existing
  checked owner-only ACL boundary on Windows and macOS before reading.

### Fixed

- MCP Streamable HTTP now caps active requests at 128 and promptly flushes and
  closes every early rejection with an unread or incomplete request body.
  Rejected authentication, path, method, session, preflight, and oversized-body
  cases cannot occupy all request capacity, and normal capacity recovers after
  a stalled sender disconnects.
- The dry-run runtime-access manifest now reports the production manual-quota
  and LiteLLM metrics filenames, uses `XDG_DATA_HOME` for Linux IDE state, and
  honors its explicit target operating system instead of leaking host-OS path
  choices into cross-platform reports.

## 0.10.0-rc.11 - 2026-08-27

### Fixed

- Loopback HTTP errors now flush promptly without waiting for an unread request
  body, so incomplete unauthorized, invalid, unsupported, oversized, or busy
  requests cannot occupy all local server request slots. The detached response
  path preserves JSON security headers and HTTP HEAD body suppression.
- Authenticated lease mutation bodies now use one wall-clock read deadline. A
  sender cannot keep a request alive indefinitely by sending another byte just
  before an idle timeout, and existing bounded complete requests retain their
  prior response and connection behavior.
- The documentation index now identifies the current candidate, and the release
  consistency gate checks candidate markers in both README entry points so a
  later version bump cannot leave either page behind.

## 0.10.0-rc.10 - 2026-08-26

### Fixed

- Plain loopback HTTP reads now replace email-shaped account labels with stable
  keyed pseudonyms. A caller with the existing owner-only bearer token still
  receives exact account identities, and the bundled LiteLLM router supplies
  that token on recommendation reads so exact account dispatch keeps working.
- Local HTTP and MCP request bodies now have a 15-second read deadline. MCP
  rejects missing bearer credentials before body processing and force-closes a
  stalled unauthorized sender after flushing the HTTP 401 response.
- MCP Streamable HTTP now limits active sessions to 64, including concurrent
  initialization attempts, and returns HTTP 503 when capacity is full. Its
  public constructor now rejects non-loopback hosts and invalid body-timeout or
  session-limit configuration instead of relying only on CLI validation.
- A bare Grok HTTP 403 keeps its provider diagnostic instead of incorrectly
  claiming that reconnect is available. Antigravity keeps its provider-specific
  reconnect path.
- Desktop startup height now reserves an inline Connect row only when the
  provider is actually connectable through the current native host. The first
  frame and rendered cards share one predicate, preventing an empty row on
  unsupported hosts.

## 0.10.0-rc.9 - 2026-08-25

### Fixed

- Retained quota for a provider login recorded without an email (a generic
  `default` identity) now survives failed refreshes. The account-scoped cache
  lookup reads the plain provider file where those snapshots are written, so
  an expired-token state shows stale bars and reset times instead of a blank
  card. Exact identity matching keeps a legacy specific-account snapshot from
  being relabeled as generic, and one generic label never answers for another.
- Provider failure copy no longer displaces an expired-login message with the
  generic reconnect line, and a gRPC resource-exhausted throttle is labeled
  rate limited instead of provider slow.
- OAuth grant files are flushed to disk before their atomic rename, so an
  operating-system crash during a token refresh cannot truncate a grant whose
  rotated refresh token the provider has already invalidated.
- A fixed-port OAuth login now fails closed when another local process already
  holds the IPv6 loopback port, instead of silently continuing IPv4-only and
  letting that process receive the authorization redirect. PKCE already kept
  the code unredeemable; the login no longer hangs, and hosts without IPv6
  loopback still sign in over IPv4.
- The source-setup portable desktop fallback now says when no published
  release matches the checkout version instead of a raw HTTP 404 exception on
  Windows or a silent skip on macOS and Linux, and states that the installed
  desktop app is unchanged with the two truthful next steps.
- A Grok read denied because the CLI's stored token is already past its
  recorded expiry now reports an expired login with the repair steps (use Grok
  once, or `quotabot login grok`) instead of a bare gRPC status, so an idle
  machine shows what to do rather than an unexplained code. The exact provider
  status is kept in the message, denials for a token that should still be
  valid keep their raw status, and throttling and provider errors are never
  reclassified. The desktop Connect action now appears for this proven expiry.
- The scheduled install smoke no longer fails when the target release predates
  `tools/verify-doctor.ps1`. The workflow fetches its own commit's verifier
  before the Windows doctor checks, so smoking the latest stable release keeps
  the fail-closed verification instead of erroring on a missing script.
- Desktop provider cards keep retained quota bars and reset times above a
  failed-refresh warning, so a temporary Grok or Claude metadata failure cannot
  visually replace known quota. Compact provenance now labels whole-account
  scope explicitly instead of reading like the error affects the whole account.

## 0.10.0-rc.8 - 2026-08-22

### Fixed

- Antigravity live model rollout changes no longer quarantine the whole account
  when one otherwise valid model row disappears. Surviving model quotas still
  receive drift validation, and empty or malformed live quota still fails
  closed.
- Desktop controls now use one responsive grouped Settings dialog instead of a
  long overflow menu. Its explicit update check shows the installed build,
  latest GitHub candidate, and latest stable release without checking or
  prompting at startup. Stable installs recommend stable updates while still
  exposing previews, preview installs follow the newest candidate, and the
  bounded GitHub read now uses one whole-request deadline. Closing Settings
  suppresses an in-flight result, and provider setup distinguishes rate limits
  and temporary provider failures from login problems. Provider cards, first
  run, and setup now offer Connect only for explicit authentication failures,
  not for spent quota, throttling, upstream errors, drift, or ordinary cached
  evidence.
- The explicit GitHub update action rejects malformed draft flags and
  redirects, reads enough release history to retain the stable channel, shows
  the exact desktop build number, and labels an older published candidate as a
  release rather than an update when the local build is newer.
- Source setup portable fallback selects the published release matching the
  checkout version, including release candidates, stops only the exact running
  installed app before transactional activation, and avoids duplicate launches.
  Windows setup also detects missing Flutter plugin symlink permission before
  starting a desktop compile.

## 0.10.0-rc.7 - 2026-08-22

### Fixed
- Grok billing reads no longer diagnose HTTP 429, HTTP 403, timeouts, malformed
  payloads, or non-auth gRPC statuses as an expired login. HTTP 401 and gRPC
  unauthenticated still keep the account visible with reconnect guidance, while
  throttling and provider errors retain their exact status, pipe health, and
  retry metadata. NVIDIA model discovery timeouts are classified as throttling
  rather than a rejected key.
- Ollama `:cloud` source tags are treated as cloud-offloaded, so they cannot
  satisfy a local or included-quota budget. `suggest_model` with `budget=any`
  no longer ranks those daemon-exposed cloud models as on-device capacity.
- `quota_stretch` spent/wait advice now uses measured included quota only, so a
  credit-backed pool cannot be named as the thing that resets soonest.
- Auto `reserve_provider` now applies the same profile `quota_stretch` and
  `local_first` policy as `suggest_provider`. Out-of-range lease TTL, weight,
  client, and lease id values are rejected on MCP the same way as local HTTP.
- Filtered suggest and decide-now responses only list leases for identities
  still in the filtered snapshot.
- Whitespace OAuth access tokens are rejected, and whitespace refresh tokens
  keep the prior grant instead of destroying it. Grok device login without an
  account identity no longer saves an unusable grant.
- Drift admission still compares a live weekly window after a shorter cached
  window has expired, so a spent weekly drop cannot be admitted as a new 5h
  baseline.
- Cursor 3.x membership metadata no longer promotes leftover usage rows into
  routable quota. Reset-only Cursor and Kiro breakdown siblings are ignored
  instead of becoming 0% used windows.
- Codex loopback login now also listens on IPv6 `::1` for the allowlisted
  `localhost` redirect. MCP HTTP bind options may be specified only once, and
  token files must be regular files.
- Default-slot logout unlinks credential files without following links.
- Desktop first-run expands out of compact mode while the wizard is open.
  Compact mode surfaces refresh failures without overflowing the 200px minimum
  strip. Immediate reset reminders carry the owned payload so privacy changes
  can rewrite them. Local-only profiles are labeled as such in the explanation
  dialog.
- Source first-run guidance keeps one outcome per provider, and no longer
  treats status-only NVIDIA discovery as live quota.
- Windows source `local-setup` stops only processes launched from that app
  tree. Fish PATH lines quote directories that contain spaces. Portable
  desktop docs no longer claim uninstall removes versioned extracts.
- Grok and Antigravity live account reads overlap instead of waiting for each
  account in series. Fleet collection still uses one worker isolate and the
  shared HTTP pool; the desktop collect remains off the UI isolate.
- Antigravity `isExhausted: true` with a reset is treated as 100% used instead
  of trusting a full remaining fraction.
- Loopback `GET /?exclude=` filters the snapshot; unknown snapshot query
  parameters are rejected. MCP alert subscriptions fire on amber and red, while
  `quotabot watch` still defaults to red.
- Release installers accept `vMAJOR.MINOR.PATCH-rc.N` tags. Windows space-safe
  Dart mirrors use a user-owned directory instead of `C:\\quotabot-build`.
  Windows desktop packaging uses the space-safe Flutter entry. macOS and Linux
  desktop packaging remap a Flutter SDK whose path contains spaces, using a
  user-owned cache parent instead of shared `/tmp` when the checkout path has
  spaces. Linux portable desktop fallback writes an application-menu entry.
  Compact empty desktop state offers Edit profile. Compact mode keeps the
  no-route control, warnings, and window chrome inside the 200px minimum width
  without breaking keyboard focus through overflow chips.
  `quotabot check` matches a built-in provider by id, so a custom display name
  cannot impersonate a shipped adapter. `login` and `logout` accept the same
  display-case ids.
  Loopback `/providers/` and `/health` reject unknown query parameters. MCP
  Streamable HTTP missing bearer is HTTP 401, and oversized or chunked POST
  bodies are HTTP 413, instead of mapping every admission failure to 403.
  Quality workflows run on stacked pull requests, not only PRs into main. The
  LiteLLM router fails closed on out-of-range lease TTL or weight instead of
  clamping. Install-smoke workflow dispatch accepts RC tags and upgrades those
  from the latest stable 0.x release.

## 0.10.0-rc.6 - 2026-08-21

### Fixed

- `quotabot logout` now stays disconnected for Claude, Codex, Grok, and
  Antigravity even when their host applications remain signed in. A safe
  provider-wide marker blocks host and quotabot credentials for every account
  without changing host state, and only a successful explicit quotabot login
  clears it. Any exact marker-path entry fails closed, and marker mutation
  never follows a link.
- First-run readiness now keeps the best account for each provider and never
  calls stale, drifted, suspect, or expired quota live. The source installers
  apply the same conservative readiness rule, and macOS/Linux setup once again
  receives and renders the CLI snapshot it was meant to summarize.
- MCP Streamable HTTP startup now rejects repeated or conflicting bearer-token
  sources instead of silently choosing one by argument precedence.
- Reset countdowns below one hour now use useful minute labels instead of `0h`.
- Explicit CLI-only source setup no longer downloads or installs the desktop
  app, or opens an interactive dashboard. Automatic desktop-toolchain failures
  can still use the verified portable desktop fallback during a normal full
  setup.
- MCP provider and account selectors now use one bounded exact-identity
  validator across quota, routing, model, availability, and reservation tools.
  Blank, control-bearing, and oversized identities fail before quota
  collection, cache reads, or lease access instead of silently widening or
  truncating a request.
- Lease idempotency keys now require an exact 8 to 120 character ASCII key at
  every MCP, local HTTP, in-memory, and file-backed boundary. Distinct long
  keys can no longer alias after truncation.
- Cache-only `decide_now` responses now derive snapshot timestamps and ages
  from the providers remaining after profile, account, and exclusion filters,
  so their provenance describes the actual routing evidence.
- Named desktop profiles now retain their exact current provider and account
  selections when every known option is selected, hidden accounts can be
  restored after a sibling account leaves, and ambiguous multi-account
  analytics no longer reuse legacy provider-only history.
- Portable desktop fallback installs now consume the selected release on every
  run and use the same rollback-protected activation as source-built payloads,
  so exact updates and rollbacks cannot silently reopen an older app.
- Windows, macOS, and Linux uninstall now stop only processes launched from
  quotabot install roots, remove guarded CLI and desktop generation stores,
  preserve config unless purge is requested, and fail visibly if payloads
  remain. The Windows install smoke also rejects any nonzero `doctor` exit
  before parsing its JSON.
- CLI value options and singleton local HTTP `/suggest` query parameters now
  reject repeated values before quota collection. HTTP snake-case and
  kebab-case aliases are treated as the same option, so conflicting aliases
  cannot silently select the last value. Repeatable `exclude` and
  `cost_penalty` collections retain all distinct values, while duplicate cost
  keys are rejected after provider normalization.
- A valid manual quota with the exact same provider and specific account as one
  built-in subscription is now retained as explicit supplemental provenance on
  the built-in row instead of creating a competing route, analytics identity,
  or desktop card. Measured windows, status, availability, routing, and
  analytics remain authoritative; ambiguous, local-runtime, placeholder, and
  non-exact identities stay separate for verification and account selection.
- Desktop reset reminders now arrive 15 minutes before reset, reconcile stale
  or privacy-obsolete owned requests without touching unrelated notifications,
  serialize disablement with in-flight scheduling, and use a bounded durable
  ledger to prevent the same reset from being delivered twice.
- "Skip for now" in first-run setup now defers the walkthrough only for the
  current process instead of permanently marking setup complete.

### Documentation

- Ordered the remaining 0.10.x work so field-discovered correctness,
  quality-of-life refinement, and native validation finish before platform
  signing activation, and added the complete Windows and macOS publisher
  enrollment and rehearsal checklist without changing the project's Apache 2.0
  license.
- Aligned the README, roadmap, documentation index, setup, usage, architecture,
  data-source, provider cross-check, schema, product-strategy, and desktop
  distribution guidance with the rc.6 behavior and release order.

## 0.10.0-rc.5 - 2026-08-21

### Fixed
- Claude usage throttling and other non-authentication HTTP failures no longer
  claim that a locally known-expired Claude Code login caused the response.
  HTTP 401 keeps the login recovery guidance, while HTTP 429 retains its exact
  status, throttled pipe health, and bounded retry metadata.

## 0.10.0-rc.4 - 2026-08-21

### Changed
- Updated the optional LiteLLM proxy integration to 1.92.2 with `aiohttp`
  3.14.3 and `cryptography` 50.0.0. Updated the TypeScript MCP client examples
  to SDK 1.30.0 with patched `fast-uri`, Hono, and `ip-address` versions,
  removing the known vulnerable transitives from both reproducible locks. The
  Python MCP example guide now pins the current maintained v1 release while
  identifying v2 as the stable breaking line.
- Replaced the exportable-PFX Windows release contract with a protected
  `release-signing` environment, short-lived GitHub OIDC authentication, and
  the pinned Azure Artifact Signing action. The signer receives an exact
  full-tree-validated file catalog, SHA-256 file and RFC 3161 timestamp digests,
  and no private-key material. Credential-free build and publication jobs
  exchange immutable candidates with the isolated signing jobs, so dependency
  resolution, compilation, packaging, attestation, and upload cannot obtain the
  Azure signing identity.
- Windows signature verification now binds platform trust to the Artifact
  Signing Public Trust marker and the owner's durable subscriber identity EKU,
  while recording but not pinning the service's daily rotating leaf subject and
  thumbprint. Exact downloaded draft assets are reverified before publication.
- Added explicit release signing modes and a mandatory release-note disclosure.
  The transition `unsigned` mode preserves checksums and provenance without
  claiming platform identity; signed mode fails closed without the protected
  Azure profile configuration. Published v0.9.9 artifacts remain unsigned.

### Fixed
- Made fresh-download verification, exact asset audit, and publication use
  explicit `always()` conditions with exact-success requirements for every
  direct prerequisite. GitHub's implicit status condition propagated the
  intentionally skipped unsigned signer through successful Windows packaging,
  so the `v0.10.0-rc.3` workflow skipped verification after uploading 12 draft
  assets. The incomplete draft and partial assets were removed; its immutable
  tag and workflow logs remain.
- Checked out the tagged source before extracting curated release notes from
  `CHANGELOG.md`. The `v0.10.0-rc.2` release quality gate passed, but draft
  creation correctly stopped before any asset build because the release job had
  no workspace checkout. Its immutable tag has no GitHub release.
- Added the two fully pinned Azure signing action repositories to the GitHub
  Actions allowlist. GitHub validates every referenced action before evaluating
  job conditions, so the missing allowlist entries prevented even an unsigned
  release workflow from starting. The rejected `v0.10.0-rc.1` tag remains
  immutable and has no GitHub release.
- Cursor 3.x now passively detects a recognized current local plan only when its
  bounded membership owner matches the subject of the existing Cursor access
  token. The plan remains unroutable diagnostic evidence because Cursor does
  not persist current Cursor Models and Other Models quota balances in the
  supported local state, and credentials and owner identifiers are never
  exposed.
- `quotabot login claude` now sends a 32-byte, 43-character OAuth state value
  accepted by Anthropic's authorize POST and encodes the scope separator as an
  unambiguous `%20`. The prior 22-character state could show a valid-looking
  consent page and then fail with "Invalid request format" after authorization.
- Logout now removes every exact account grant slot, including malformed and
  legacy records that cannot be discovered by their embedded account marker,
  without following symbolic links or touching similarly prefixed files.
- OAuth login now rejects successful HTTP responses that omit a nonempty access
  token. Background refresh remains fail-soft and preserves the stored grant
  when Google, xAI, Anthropic, or OpenAI returns an unusable token response.
- Healthy subscriptions with a known reset time now keep the fail-soft
  passthrough fallback instead of also telling callers to wait for the selected
  provider. Only an unavailable subscription can produce a wait-for-reset
  fallback in CLI, MCP, HTTP, receipt, and desktop output.
- Cache-only routing now skips an individual snapshot whose metadata or contents
  cannot be read and continues loading healthy sibling providers, rather than
  silently stopping at the first filesystem error.
- Windows source setup and the new one-command contributor gate now share the
  space-safe Dart invocation for collector and Flutter native-asset commands,
  including Flutter installs located under a user profile containing spaces.
- Windows release signing now passes the RFC 3161 timestamp URL before the
  SHA-256 timestamp digest option, as required by SignTool, and refuses to sign
  when any file in the candidate tree differs from its unsigned inventory.
- Tagged Windows release jobs now download the exact draft CLI and desktop
  archives, re-inventory and independently verify every embedded signature,
  and retain bounded verification receipts before publication can continue.
- `quotabot login claude` now uses Anthropic's current platform OAuth callback
  and token hosts (`platform.claude.com`). The retired
  `console.anthropic.com` generation rejected the public Claude Code client
  with "Invalid request format", so an idle machine could not mint a
  refreshable usage-metadata grant.
- `quotabot login claude` now POSTs the token exchange as JSON, matching
  Claude Code's current `platform.claude.com/v1/oauth/token` contract.
  Form-urlencoded bodies on that host can fail with no grant written. A
  rejected exchange now prints the HTTP status and Anthropic's bounded error
  text instead of a generic "token exchange failed".
- Linux desktop release verify now downloads, checksums, and attests the
  draft archive before installing GTK and xvfb. CI and release share a
  time-bounded apt helper, and the verify job budget is 45 minutes, so a
  stalled hosted Ubuntu mirror fails that step instead of cancelling the
  whole job.

### Documentation
- Recorded the immutable v0.9.9 14-asset lock and three-OS install smoke,
  including upgrade from v0.9.8.

## 0.9.9 - 2026-08-19

### Fixed
- Windows `dart build cli` now hardlinks or copies the Dart SDK into a
  space-free directory before native-asset hooks run, so source setup works when
  the Flutter install lives under a profile such as `C:\Users\First Last`.
  Junctions, subst drives, and 8.3 short names are not enough, because Dart
  reports the long path.
- Source setup no longer exits when Dart is missing or this checkout cannot
  compile. It installs the checksum-verified release CLI, then a dart-run shim
  if a download is also unavailable. Desktop OS build tools that are missing,
  or a desktop build that fails, still skip the tray app and leave the CLI
  installed. Flutter desktop targets are enabled before a desktop build.
- `bash tools/setup.sh` on Windows now launches `pwsh tools/setup.ps1` instead
  of exiting.
- Source setup now prints a first-run login checklist from the live snapshot,
  installs the portable desktop app when a source desktop build was skipped, and
  opens quotabot (the tray app, or `quotabot top` if no GUI is available).
- The desktop first-run walkthrough now shows what is already live on this
  machine, lets the user check the tools they actually use, and only offers
  setup for those. Unchecked providers stay hidden. A Claude account whose live
  `/usage` read fails as an invalid response still counts as signed in.
- Claude live `/usage` reads no longer fail the whole observation when a
  leftover `five_hour` / `seven_day` block next to a complete `limits` array is
  unusable. The account 5 hour and weekly windows from `limits` still parse.
- Codex live usage now admits a weekly window at 100% used when ChatGPT still
  reports `allowed: true`. Those flags are admission, not a second meter.
  Internally contradictory flags still reject the payload.
- A Claude 200 whose usage body does not parse now finishes the companion
  profile read, keys the error with that pool identity, and retries the usage
  GET once, so last-known cache can attach instead of a hard ERROR on a
  different digest.
- `quotabot top` keeps a spent live observation in the active band. CACHED is
  only stale, drifted, unverified, or a failed fetch.
- Antigravity now treats a signed-in `agy` CLI as installed on Windows, macOS,
  and Linux. It reads the OS keyring grant (`gemini` / `antigravity`) without
  writing host credentials, so machines without the IDE `state.vscdb` or
  `~/.gemini/oauth_creds.json` still get a live Cloud Code quota read. An
  installed but unsigned-in copy says so instead of "not installed".
- Expanded desktop cards now show extra usage-view details from the same
  metadata those tools' `/usage` panels already expose: Grok's category split
  inside the weekly pool, and Claude extra-usage / credit spend when present.
  Those lines are display-only and never become routing windows. Collection
  still uses the existing adaptive refresh; host CLI print or prompt commands
  such as `claude -p /usage` or `grok usage` are never spawned.
- Claude no longer shows two cards for one Max login when the host token and
  quotabot grant both fail, or when a second success has no pool identity.
- Antigravity Connect now discovers the grant it just saved, so a signed-in
  account is collected even without the IDE `state.vscdb` or `agy` keyring.
- Ollama local hardware details name the GPU. Windows reads
  `Win32_VideoController` when `nvidia-smi` is absent, so AMD and Intel
  adapters appear next to RAM.
- macOS and Linux source setup and the one-line CLI installer now add
  `~/.local/bin` to the user's shell profile when it is not already on PATH, so
  `quotabot` is found in a new terminal.
- Windows draft-release lifecycle verification now retries temporary extraction
  cleanup for up to ten attempts when a stopped desktop process briefly
  retains a filesystem handle. The last failure still blocks publication.
- README screenshot generation now clears build state containing an obsolete
  absolute Flutter SDK path and restores dependencies from the committed
  lockfile before capturing current UI and terminal views.
- The desktop quota header now keeps its timestamp visible at the documented
  narrow window width by stacking its action controls.
- Windows source setup now runs `quotabot doctor` while the desktop app remains
  stopped, then restarts it, preventing setup from creating a competing local
  history writer during its own verification pass. Provider findings remain
  non-blocking, while failure to launch the installed CLI now fails setup.

### Documentation
- SETUP, BUILDING, and AGENTS now name `tools/setup.ps1` / `tools/setup.sh` as
  the from-clone path, and document the all-OS desktop skip, PATH persistence,
  and spaced-profile compile mapping.
- Advanced the immutable release and three-OS install evidence to v0.9.8.
- Reduced the README to a concise install, usage, support, and trust overview;
  detailed provider, recovery, routing, packaging, and lifecycle guidance now
  stays in the linked documentation.
- Regenerated the README terminal dashboard and the closing GIF frame from
  current synthetic demo data, including Grok's usage-view split and Ollama
  GPU capacity. Widget and analytics stills keep the previous Flutter desktop
  capture.

## 0.9.8 - 2026-08-01

### Changed
- `quotabot suggest --help`, `quotabot help suggest`, `quotabot models --help`,
  and `quotabot help models` now show focused, side-effect-free references for
  routing modes, budget defaults, valid policy combinations, metadata-read
  boundaries, and examples instead of the full unrelated option list.
- CLI and Windows/macOS desktop packagers now expose mutually exclusive
  build-only and package-only phases. A signing workflow can build once, modify
  and verify the native candidate, then create the existing atomic archive and
  checksum pair without an intervening rebuild. Windows CI now exercises that
  phased seam; other native CI packaging remains unchanged.
- Windows CLI and desktop builds now capture a bounded PE inventory after the
  build-only phase, package without rebuilding, verify and extract the archive,
  and require an exact manifest match before attestation or publication. The
  deterministic manifest binds every regular file, rejects links, malformed PE
  files, and architecture mismatches, exposes no absolute build path, and is
  retained with workflow evidence.
- A credential-free Windows verifier can now prove that every PE in an exact
  post-signing inventory has one valid embedded Authenticode signature from the
  owner-supplied publisher identity, a SHA-256 file digest, and an RFC 3161
  timestamp whose TSTInfo message imprint uses SHA-256 and binds the publisher
  signature. Its deterministic receipt covers candidate, inventory, native tool,
  signer, timestamp, and per-file evidence without exposing absolute candidate
  paths or raw native diagnostics. A first-class receipt path atomically retains
  canonical success or bounded failure evidence, preserves prior complete
  evidence when publication fails, and identifies the surface, architecture,
  and allowlisted failure stage. Success and failure receipts expose an exact
  comparison-only body digest, clearly separated from artifact identity,
  authenticity, attestation, and independent workflow provenance. Output
  validation rejects candidate paths,
  manifest aliases, alternate streams, and non-regular targets. It remains
  outside release publication until the signing identity and credential-bearing
  workflow are owner-approved.

### Fixed
- Windows signature verification now permits up to 60 seconds for one native
  tool invocation while retaining the 300-second whole-candidate deadline. This
  prevents cold PowerShell security-module startup on hosted runners from
  causing a false timeout without making verification unbounded.
- Concrete-model suggestions now reject provider-only `--local-first`,
  `--risk`, `--tuned-burn`, and `--prefer` policies instead of silently ignoring
  them. Add `--provider-route` when those provider policies must accompany model
  requirements.
- Local-runtime fallback explanations now state the action directly while
  retaining the warning that adapter reachability does not independently prove
  execution location or cost.
- Unsigned Windows launch guidance no longer implies that checksum or GitHub
  provenance verification authorizes bypassing SmartScreen.

### Documentation
- Advanced every public release marker and the release-version consistency gate
  to v0.9.8, while retaining v0.9.7 as the completed prior release and install
  rehearsal evidence.
- Acquisition guidance now names checksum verification and GitHub build
  provenance at first mention instead of using language that could be mistaken
  for Authenticode or Developer ID signing.
- Release-signing scope now explicitly includes every shipped Windows PE module,
  the standalone macOS CLI, the app, nested Mach-O code, and native code bundles
  without claiming that current artifacts are signed or notarized.
- Added ElevenLabs as a post-1.0, admission-gated quota-source candidate. Any
  first integration is quota visibility only and remains outside coding routes,
  model selection, leases, and projected-waste policy until typed shared pools
  and an explicit audio-domain decision exist.

## 0.9.7 - 2026-07-27

### Fixed
- Ollama capability enrichment now rotates its bounded probe window across
  unresolved models. Failed or digest-less entries at the front of a library can
  no longer starve every model after the 48-model per-read cap forever.
- Lemonade cloud routes are no longer labeled as free on-device capacity. The
  extended `recipe: "cloud"` and `cloud_provider` evidence now produces
  `cloud_offloaded: true`, which keeps those models visible under `budget=any`
  while excluding them from local, quota, local-first, and quota-stretch routes.
- A reachable Lemonade server with an empty downloaded-model list now reports
  `0 installed, idle` instead of `not running`.
- Calibration output no longer presents `1 - ECE` as individual-forecast
  accuracy. Casual percentage headlines wait for 40 resolved forecasts and name
  the value as calibration agreement; provisional JSON remains available with
  its exact sample count.
- Burn-lookback self-tuning no longer selects and evaluates a candidate on the
  same history. It fits on earlier resolved forecasts, leaves a horizon gap, and
  requires improvement on a later 25 percent holdout using matched provider and
  timestamp pairs.
- Malformed Lemonade execution-location and download-state fields now fail
  closed instead of allowing an ambiguous entry to prove local capacity.

### Changed
- Lemonade model reads now carry the server's declared maximum context, tool,
  vision, and embedding labels, plus loaded state and running context from the
  optional health read. They omit entries explicitly marked as not downloaded
  unless those entries are declared cloud routes.
- `quotabot.calibration.v1` adds headline readiness and minimum-sample evidence,
  plus fit, temporal-validation, and holdout sample counts for tuning.

### Documentation
- Updated the README, agent guide, source inventory, schema, usage, setup,
  architecture, routing math, provider guide, and product strategy for Lemonade
  execution-location evidence, fair Ollama refresh behavior, statistically honest
  calibration language, and the completed v0.9.6 release and install evidence.
  Removed the stale product-strategy statement that quota stretch was still the
  next code item after it shipped in 0.9.6.

## 0.9.6 - 2026-07-27

### Added
- An opt-in `quota_stretch` provider-routing policy now keeps fresh measured
  included quota while effective headroom is at or above a 25 percent reserve,
  then prefers a reachable on-device runtime. The existing `balanced` and
  `local_first` policies remain unchanged.
- CLI `--quota-stretch`, MCP `quota_stretch`, loopback HTTP `quota_stretch=true`,
  and the desktop profile editor expose the same policy. CLI
  `--stretch-threshold=N` and the matching MCP and HTTP fields accept an explicit
  reserve from 20 through 50 percent.
- Provider suggestions and decision receipts now expose
  `quota_stretch_threshold_percent`; local route candidates expose
  `local_readiness` so a loaded runtime can win before an otherwise equivalent
  cold runtime.

### Safety
- Quota stretch can be satisfied only by fresh measured included quota. Stale,
  drifted, manual, and non-quota metered candidates remain inspectable but cannot
  hold the subscription side of the policy. Ollama cloud-offloaded models remain
  outside local and free budgets.
- User-facing transports reject ambiguous `local_first` plus `quota_stretch`
  inputs and out-of-range thresholds. When no on-device runtime exists, routing
  fails soft to the best usable included-quota candidate below the reserve.

### Documentation
- Updated the README, agent guide, usage, schema, architecture, setup, product
  strategy, documentation index, changelog, and roadmap for the shipped policy
  and 0.9.6 release contract.
- Made release signing the sole next action because the unsigned Windows and
  macOS artifacts are the largest acquisition gap and final native install,
  accessibility, and provider evidence should run against signed artifacts.

## 0.9.5 - 2026-07-26

### Changed
- Release-version consistency now covers the current-stable statements in the
  README, agent guidance, documentation index, and setup guide, including the
  setup guide's release link. A patch cannot pass CI while those public markers
  still name an older installer.

### Fixed
- LiteLLM success and failure callbacks now emit bounded warnings when local
  metrics or lease cleanup fails instead of suppressing all evidence. The
  callbacks remain fail-soft and never log exception text, account identifiers,
  prompts, code, or paths; lease cleanup still falls back to bounded TTL expiry.

### Documentation
- Synchronized the README, agent guidance, setup, building, desktop
  distribution, architecture, security, product strategy, documentation index,
  and roadmap with the published v0.9.4 release audit and three-OS install
  smoke. The docs now distinguish the current immutable release evidence from
  the signing, notarization, native accessibility, provider, and exact-candidate
  evidence still required for 1.0.
- Defined the single next code item as an opt-in quota-stretch routing policy,
  including why it comes next, what existing behavior it must preserve, its
  no-surprise-spend boundaries, and the deterministic acceptance matrix. The
  roadmap now owns the only immediate-priority claim so supporting docs cannot
  drift into competing queues.

## 0.9.4 - 2026-07-25

### Added
- Local models now carry the capabilities their runtime declares, so a
  capability filter can finally select one. Ollama declares tool use, vision,
  and the model's maximum context per model through `POST /api/show`, and LM
  Studio declares them in its native model list (v1 as capability flags, v0 as
  a tool-use array plus the `vlm` model type). Until now no local model
  declared anything, so `--require-tools`, `--require-vision`, and
  `--min-context` silently rejected every one of them, including under
  `--budget=local`. An OpenAI-compatible listing such as Lemonade's declares
  nothing and still cannot satisfy a capability requirement, because an
  undeclared capability is never assumed. The Ollama capability read is bounded
  and cached by the runtime's own content digest, so a refresh loop re-probes
  nothing and a re-pulled tag is probed again; it reads model metadata only and
  never loads or runs a model. `quotabot explain --network` lists the new
  endpoint.
- `quotabot top` now groups the fleet into active, cached, and idle bands so
  usable routes lead and providers with nothing to act on stop competing for
  attention. Headings appear only when more than one band is present, so a
  uniform fleet still reads as a plain list, and a failed, drifted, or
  rejected read is never treated as idle.
- An interactive fleet read now streams progress on standard error: a header,
  one committed line per provider as it settles, and a status line carrying the
  running count, elapsed time, and which providers are outstanding. It is
  written only when standard error is a terminal, so piping standard output
  stays clean, and it covers every command that performs a fleet read.
- `docs/PRINCIPLES.md` states what quotabot refuses to do - no account, no
  subscription or paid tier, no telemetry of any kind, no advertising, no
  inference call, and no hosted service to depend on - along with why each
  refusal exists and the command that verifies it rather than asking to be
  believed. The README carries a short version.
- Seven more `top` palettes so the live view can match the terminal it sits in:
  gruvbox, nord, dracula, catppuccin, tokyonight, a monochrome phosphor matrix,
  and a full-spectrum rainbow. Select with `--theme=NAME`.

### Fixed
- A reachable Ollama runtime no longer disappears from fleet snapshots when
  installed-model metadata takes just over two seconds to answer. The essential
  `/api/tags` inventory now has a five-second deadline, while optional loaded
  state and capability detail remain on their shorter bounded deadlines.
- One-shot CLI reads no longer wait about 15 seconds after their output is
  complete. The pooled HTTP client that keeps fleet requests reliable now
  closes when the CLI, stdio MCP server, or routing example exits, while the
  desktop and long-running servers retain connection reuse for their lifetime.
- An embedding model can no longer be recommended as a route. Ollama declares
  `completion` for every model that can generate text and LM Studio types a
  model `embedding`, so a model declared that way is now excluded from model
  suggestions, with a reason that says so when nothing else is reachable. It
  stays listed by `quotabot models`, labeled `embedding`, because listing is
  inspection. Previously a small embedding model could outrank a real coder
  model on hardware fit and win a local suggestion it could never serve. A
  runtime that states no kind keeps its models routable: requiring a capability
  fails closed, but excluding a model fails open.
- Windows consoles are now assumed to support 24-bit color. Neither conhost nor
  `cmd.exe` advertises truecolor through `COLORTERM` or `TERM`, so detection
  downgraded them to sixteen flat colors, which silently discarded the gradient
  meters and made every palette render identically.
- A provenance tag no longer shrinks the meter to a stub. The tag was budgeted
  against the bare minimum bar, so a mid-width terminal could render a worse
  frame than a narrow one where the tag simply did not fit. At 100 columns or
  more the tag that repeats identically on every healthy row is dropped so the
  meter can use the width; rows with something to disclose always keep theirs.
- `quotabot uninstall --purge` removed only the cache directory on Windows,
  targeted a macOS path quotabot does not use so it silently removed nothing,
  and ignored `XDG_CONFIG_HOME` on Linux. OAuth grants, profiles, manual
  entries, and leases could survive a purge that reported complete removal. It
  now resolves the same per-user data root the rest of the product uses and
  reports when something could not be deleted.
- Lease and pipe-health discounts printed a literal `(-% reserved)` and
  `(-% degraded)` on the route glance line instead of the discount amount.
- The desktop dashboard could sit permanently empty while reporting a failed
  refresh. Advisory analytics notices were computed in a second isolate with no
  fallback after quota had already been collected, so an isolate that could not
  spawn discarded a good fleet read; on a cold start there was no previous
  snapshot to retain. The same refresh also loaded history and buckets from disk
  inside its `setState` callback, where a throw mutated state without ever
  scheduling a rebuild. Analytics now fall back to the calling isolate and then
  to no notices, are bounded by their own deadline, and all analytics loading
  happens before state is touched, guarded per provider.
- The whole-collect deadline was shorter than a realistic slow fleet read, so
  every refresh timed out and a cold start never displayed anything.
- Refresh results were applied without `setState` whenever tracked window
  visibility said hidden, so a desynced flag froze the dashboard on its first
  frame with no recovery. Window visibility now follows the events the platform
  actually emits, including a window shown by the single-instance doorbell,
  which emits `show` rather than `restore`.
- A fresh install with nothing connected counted every poll as a failed read and
  backed off to a multi-hour interval, so a provider connected outside the app
  stayed invisible until a manual refresh. Nothing configured is now treated as
  a setup state.
- Window resizing after a refresh could be deferred to a frame that was never
  scheduled, leaving content clipped until unrelated activity forced a repaint.
- Listing profiles no longer throws out of desktop startup when the per-user
  config directory is missing or unwritable; it degrades to the default profile,
  matching how preference loading already handles that failure.
- Owner-only hardening no longer repeats work that cannot change its outcome.
  The account identity is resolved once per process rather than once per
  hardened file, and a metadata directory is enforced once rather than on every
  write into it. Enforcement shells out synchronously, so the repeats blocked
  the event loop and serialized provider reads that are otherwise concurrent; a
  full fleet read is now roughly twice as fast. Files are still hardened
  individually, because each write replaces them through a temporary path.

### Changed
- Scoped mixed-version Analytics recovery now previews whether raw history or
  aggregate buckets have one exact checkpoint-proven merge or require
  archive-and-reset. Confirmed exact merges archive both originals first. Raw
  history validates every row and ordered branch before installing the capped
  chronological union. Aggregate recovery validates ordering, retained suffixes,
  additive dominance, histograms, moments, exhausted counts, and extrema before
  installing canonical plus legacy minus the shared checkpoint. Evidence
  manifests record the installed row or bucket count and SHA-256. Ambiguous or
  malformed evidence retains the fail-closed reset behavior.
- Desktop widget tests now enforce labeled controls, 28 by 28 desktop targets,
  and text contrast across expanded, compact, and Analytics surfaces in light,
  dark, and Hacker themes. Native keyboard and screen-reader evidence remains a
  separate release gate.
- Packaged desktop readiness now writes a bounded v3 report for both passing and
  failing runs. Failure evidence names the completed stage without retaining raw
  errors, logs, or filesystem paths, and CI and release workflows preserve the
  report even when readiness fails.
- Compact desktop mode now pins the shared routing answer as a `Next` provider
  or explicit `No route` control, including the selected account when account
  labels are enabled. Pointer, keyboard, and assistive activation open the same
  explanation and selectable decision id as expanded mode, and explicit widget
  focus order keeps every horizontally clipped provider chip reachable.
- The expanded desktop recommendation now has a visible, keyboard-accessible
  details control for the shared reason, evidence freshness and scope, spend
  class, fallback, and selectable decision id. First-run provider review now
  records completion after the Providers dialog closes; explicit Dismiss still
  completes immediately.
- Packaged Windows readiness is now isolated from the user's installed tray
  instance, and every packaged readiness run uses isolated local quotabot
  configuration. The v3 harness report retains a UTC timestamp, launch PID, and
  narrow runner executable SHA-256 plus a bounded deterministic digest, entry
  count, and byte count for the complete Flutter bundle. The bundle is hashed
  before launch and after cleanup, so the gate fails if product code, plugins,
  or assets change during readiness. Native window and tray results and
  confirmed process cleanup remain part of the report, while archive checksum,
  provenance, signing, and accessibility evidence stay separate release claims.

### Fixed
- Light theme muted copy and Analytics status, routing, token, cost, and trend
  text now use contrast-safe display colors instead of low-contrast dark-theme
  accents on white cards. Chart fills retain their existing visual palette.
- Desktop startup now reapplies rendered-content sizing after native window
  setup finishes, preventing the initial fixed height from cutting off the quota
  list on cold starts, including at large text sizes.
- MCP Streamable HTTP now requires a bearer token of at least 32 characters and
  rejects POST bodies without a declared length or above 256 KiB before the
  pinned transport can buffer them. This closes a local unauthenticated memory
  exhaustion path while leaving stdio unchanged.
- `quotabot watch` no longer writes configured webhook URLs to diagnostics.
  External-host rejection and the startup banner now report delivery state
  without persisting secret-capable path or query values.
- Compact desktop sizing now reserves room for the visible route label and, when
  enabled, duplicate-provider account identity. Large-text compact controls stay
  visible, provider interactions honor reduced-motion settings, and window
  chrome targets retain at least a 28 by 28 logical-pixel hit area.
- Continuous `quotabot watch` now rejects malformed intervals and reports one
  actionable failure edge plus one recovery edge while retrying with bounded
  backoff. JSON standard output remains reserved for alert records.
- If native tray initialization fails, the desktop app now shows a bounded
  warning that Close will exit instead of silently changing window behavior.
- Default quota snapshots now include a bounded
  `quotabot.analytics-incident-inventory.v1` object. Mixed-version analytics
  incidents remain visible when an account is no longer in the current
  snapshot, while profile and exclusion views inspect only their visible rows.
  Complete, partial, truncated, invalid, and unverifiable scan outcomes are
  explicit. Incident records contain no unavailable account, account digest,
  path, or recovery authority; a current incident carries only its safe
  provider-row index for automation joins.
- Mixed-version analytics warnings now lead to a scoped local recovery path.
  `verify --recover-analytics=PROVIDER --account=EXACT_ACCOUNT
  --tier=history|buckets` performs a no-write inspection; adding `--yes`
  archives only that exact tier into an owner-only, digest-verified evidence
  bundle. It exactly merges raw history when the ordered checkpoint uniquely
  proves both valid branch deltas; ambiguous history and aggregate buckets
  restart empty. The command makes no provider call, preserves unrelated quota
  and local state, and keeps any unselected tier quarantined. Recovery holds both
  legacy and canonical evidence locks, refuses legacy files shared by colliding
  account identities, and returns the retained evidence receipt on retry. The
  desktop warning now states that recovery requires the separately installed
  CLI instead of implying that the desktop can perform it.
- `check <provider>` now invokes only that built-in adapter instead of refreshing
  the full fleet. Filtered `verify --require-live` runs only the adapters allowed
  by its profile, exclusions, and local-only policy, and its observed runtime
  access names that exact contact scope. Account filters remain post-collection
  because multi-account adapters must return their account set first.
- CLI `check` now accepts `--account=EXACT_ACCOUNT`, identifies automatic
  multi-account selection, and adds capture age, simulation origin, live-read
  result, bounded transport diagnostics, and runtime-access evidence to
  `quotabot.check.v1`.
- Deterministic simulation now ignores ambient route leases and passive
  installed-tool detection, marks every human quota surface as synthetic, and
  records `snapshot_source: "simulation"` on CLI snapshots. A mock run now
  produces the same route on machines with different local lease state.
- Weekly Markdown reports now anonymize account labels by default, distinguish
  multiple accounts with local report labels, and require
  `--include-accounts` before provider-visible labels are included. The report
  also names its decision id and evidence source.
- `doctor` is now described consistently as the truthful inspection and repair
  view. Setup guidance points strict automation to scoped
  `verify --require-live` instead of implying that a successful `doctor` exit
  proves every adapter read is fresh.
- The README now puts the verified install, `doctor`, and `suggest` path before
  provider internals, and its screenshots and animation are regenerated from the
  current card, analytics, compact-strip, and terminal surfaces.
- Fresh provenance now reads "captured just now" instead of "captured 0s ago"
  across CLI, desktop, and reports. The interactive terminal says "copy
  requested" after sending OSC 52 because terminals do not acknowledge whether
  they accepted the clipboard request, and global CLI help now describes the
  current machine-readable output surface accurately.
- Temporary provider pushback now reads as "provider slow - retrying" for a
  request timeout, "rate limited - retrying" for HTTP 429, or "provider error -
  retrying" for HTTP 5xx across desktop, `quotabot top`, and trust detail. The
  amber recovery state remains distinct from a broken login or bad response.
- The adaptive refresh cadence now leans gentle by default (fast only when a reset
  is imminent, about twenty minutes at the healthy baseline, up to twice a day as
  resets recede) because quota moves slowly and a cloud read can be rate-limited.
  When provider pushback continues, the back-off escalates each consecutive
  retry cycle - twenty minutes, then forty, then ninety - and honors an
  explicit retry-after, so quotabot stops checking a provider that keeps pushing
  back instead of re-hitting it. An imminent reset is still caught promptly.
- Desktop card interactions were polished: a hover accent edge and click cursor on
  expandable cards, a rotating expand chevron, an eased pill quota meter with a lit
  gradient fill, and the plan shown as a subtle chip badge.

### Fixed
- Provider quota rows no longer truncate common window names such as `monthly`
  or actionable far reset times at narrow widths and 200 percent text. Large
  text reflows the label and value above a full-width meter, while ordinary
  layouts give reset text safe wrap points instead of replacing the time with
  ellipsis. Unusual provider-supplied labels retain complete tooltip and
  assistive text.
- Compact resizing now clamps and repositions the strip inside its active
  display work area. README capture also reapplies the mode-specific native
  minimum and rendered-content geometry before each frame, so compact media is
  content-hugged and the first expanded image cannot omit a later provider.
- The expanded desktop no longer drops its routing answer when no provider is
  safe. It shows an explicit fail-soft fallback and keeps the full no-route
  reason inspectable, while stale evidence remains unroutable. Signed-out
  Claude, Codex, Grok, and Antigravity `doctor` rows now name their exact login
  command, and shared no-data copy delegates provider-specific recovery to
  `doctor` instead of listing only two providers. Throttled and degraded reads
  remain automatic retry states.
- The expanded desktop quota window now sizes from the rendered provider cards
  instead of trusting a hand estimate, so wrapped status and recovery rows no
  longer leave the final provider partially hidden. Growth is reconciled with
  the active display work area, and an explicit scrollbar appears only when the
  complete list cannot fit on screen. Returning from Analytics resumes the same
  content-hugged, display-bounded quota layout.
- Analytics incident inventory now rejects a directory, link, or other
  non-regular evidence-lock path before invoking permission helpers. Corrupt or
  hostile local lock state therefore fails soft without an avoidable Windows ACL
  delay.
- Analytics quarantine no longer disappears or falls back to ordinary warming
  copy solely because the affected account is unavailable. Existing valid
  markers are upgraded under the identity evidence lock with explicit conflict
  state, a stable random incident reference, and a first-recorded timestamp.
  Desktop Analytics and `doctor` use neutral account-availability wording,
  explain the reconnect requirement, preserve the CLI-install handoff, and warn
  when a bounded inventory scan cannot prove a clean result.
- Mixed-version writes can no longer silently split account-scoped analytics
  between canonical and legacy filenames. Versioned, permission-hardened
  checkpoints
  detect divergence, preserve both generations, and exclude only the affected
  history tiers from displayed analytics. Divergent legacy data cannot affect
  routing; a frozen last-trusted account baseline, or the already eligible
  compatibility series for one unambiguous account, remains available with an
  hourly-boundary conservative burn estimate enforced after cross-provider
  pooling. Healthy competitors retain the current-offset pooled result, so
  quarantine cannot improve relative route rank as evidence ages or when
  collection occurs between hour boundaries.
- Quota Analytics now distinguishes quarantined local history from a new
  installation that is still warming up. Historical ranges show one accessible
  warning, `doctor` prints every affected tier, and bucket-affected `stats
  --json` rows carry a bounded `storage_notice`; the current quota and **Now**
  views remain available.
- The TypeScript MCP client lockfile now resolves `fast-uri` 3.1.4, closing the
  host-confusion issue in GHSA-v2hh-gcrm-f6hx without changing the direct MCP
  SDK dependency.
- Antigravity Cloud Code failures now retain the bounded request stage, HTTP
  status, and parsed `Retry-After` delay instead of collapsing every non-200
  response into missing live quota. Authorization failures keep the documented
  local fallback and reconnect guidance, while rate limits and service errors
  feed the existing stale-evidence and adaptive-backoff paths without storing
  response bodies.
- Desktop and terminal retry notices now distinguish a slow timeout, an HTTP
  rate limit, and a provider service error instead of labeling all three as
  quota throttling. First-read failures lead with recovery timing, retain the
  bounded diagnostic in details, and do not offer reconnection for temporary
  provider pushback.
- Quota Analytics now grows a short content-hugged quota window into a useful
  display-bounded viewport on entry, keeps a visible scrollbar when its cards
  exceed the available height, stacks card headings at large text sizes, and
  returns to quota or compact-strip sizing on Back.
- Provider-card disclosure chevrons now align with the trailing card padding
  instead of drifting inward beside short plan badges such as `AI Pro` or `Pro`.
- Strict `verify --require-live` now fails closed when filters select no provider
  adapters. The JSON record includes `selected_adapter_count` and
  `live_read_scope_valid`, and human output names the empty scope instead of
  displaying a green vacuous result.
- A known provider hidden by a profile is now described as filtered rather than
  unknown, and check fallback guidance distinguishes unavailable exit 69 from
  usage errors.
- Antigravity reads now use an existing Cloud Code project returned by
  `loadCodeAssist` instead of repeating account onboarding in every new process.
  Already-onboarded accounts avoid an unnecessary mutation and its extra
  timeout or provider-throttle boundary. Cloud Code requests now use a
  15-second deadline under the existing 30-second whole-adapter ceiling, which
  avoids reporting ordinary 10-second response variance as throttling.
- The TypeScript MCP client sample now pins the transitive Hono Node adapter to
  a patched 2.0 release, closing the Windows static-file path traversal reported
  in GHSA-frvp-7c67-39w9 without changing the sample's MCP SDK version.
- `quotabot.report.v1` now retains the selected account, decision code, complete
  content-blind receipt, capture time and age, stale and machine scope, plus
  bounded error, drift, pipe-health, HTTP, and retry evidence. Stored reports
  can now be correlated with the same routing decision on other surfaces.
- README demo capture now uses an isolated single-instance guard, resolves the
  discovered Flutter executable before changing build directories, builds from
  the existing locked package resolution, and carries normalized loaded models
  in its synthetic local-runtime data. Maintainers can regenerate truthful demo
  media while the installed tray app remains open.
- Live reads no longer time out spuriously during a fleet poll. Each provider read
  used the top-level `http` helpers, which open and discard a fresh connection per
  call, so a concurrent poll opened many cold DNS/TLS connections at once and the
  heavier endpoints (Codex behind Cloudflare, Antigravity's load-then-fetch
  sequence) missed their deadline even though the same call is fast in isolation.
  Reads now share one pooled, keep-alive client so connections are reused, and the
  ChatGPT usage endpoint gets more timeout headroom for its slower cold connect.
  Antigravity and Codex read live again.
- Claude live `/usage` reads no longer fail as an invalid response when Anthropic
  ships additive non-account blocks alongside the authoritative `limits` array
  (usage-credit `spend`, `extra_usage`, per-model and rotating codenamed weekly
  windows). The account 5 hour and weekly windows and the scoped Fable row parse
  as before; the strict unknown-root-block guard now applies only to the older
  response shape that has no `limits` array.
- Antigravity live quota windows are no longer discarded when the Cloud Code
  model table includes non-metered helper models (tab-completion and chat models
  that carry no reset window). Those rows are skipped instead of rejecting the
  whole table, while a genuinely malformed metered row still fails closed.
- Adaptive refresh no longer polls a provider every few minutes when it is spent
  but its reset is days away. A near-empty window is watched closely only while
  its binding window's own reset is near; otherwise it relaxes to the slow
  cadence, so a long-spent provider cannot pull the whole fleet into fast polling
  or trip provider rate limits.

### Changed
- The desktop provider card defaults to a tight view (the binding windows and
  reset time). Clicking a card expands it to reveal the full provenance line,
  model-specific quota, and analytics. The failure, drift, and last-known signals
  stay visible in the tight view because they are always actionable.
- A provider whose live read failed and that supports quotabot's own login
  (Grok, Antigravity) shows an inline Connect action on its card, so the account
  can be reconnected from the app without a terminal.

## 0.9.3 - 2026-07-19

### Security
- Cursor and Windsurf now query exact provider-owned metadata rows and project
  only approved quota, reset, capture-time, and identity fields. Prompt,
  conversation, code-context, and unrelated SQLite rows cannot become quota or
  account evidence even when their text contains quota-like keys.
- Claude and Codex cache, drift, history, and profile identities are isolated by
  irreversible credential-generation fingerprints. Codex account identity and
  quotabot-owned grant identity survive access-token and refresh-token rotation.
  Claude also hashes current provider profile account and organization ids into
  a stable snapshot, cache, drift, and lease key, collapsing host and quotabot
  credentials for the same subscription. If profile identity is unavailable,
  only one successful Claude credential remains routable. This can under-route
  but cannot count one plan twice. Codex response email is ignored as an
  identity source.
- OAuth token refreshes now load credentials and their owner as one immutable
  record, serialize writers and refresh side effects with per-slot
  process-and-isolate guards, and replace only the exact generation that was
  loaded. The claim-backed native guard releases the native lock before its
  owned claim, so a stale refresh cannot overwrite a completed login or account
  replacement.
- Draft release publication is bound to the exact audited GitHub release id and
  a digest of its complete asset manifest, then rechecks the tag, release, and
  current `main` tip immediately before publishing.
- The loopback HTTP server now limits writes to authenticated lease reserve and
  release operations. It creates a stable owner-only bearer token before
  startup, never prints it, rejects unbounded or malformed bodies before quota
  collection, and accepts only bounded provider-routing metadata.
- The plain loopback HTTP server rejects external or null browser origins and
  originless cross-site or same-site subresource requests before collection.
  Normal non-browser clients without Fetch Metadata and explicit user-activated
  top-level navigations remain supported.
- Credential and loopback mutation-token readers now reject symlinks and other
  non-regular files before permission hardening or content reads, so a planted
  link cannot redirect quotabot into an unrelated file.

### Changed
- Concrete CLI and MCP model suggestions now default to the no-surprise `quota`
  budget. Model listing remains unrestricted for inspection, while selecting a
  credit-backed or paid catalog entry requires explicit `budget=any` and states
  that included quota is not proven.
- Saved profile provider preferences now apply consistently to recommendations
  in `doctor`, `top`, `watch`, and weekly reports, matching `suggest` and MCP.
- CLI, desktop, loopback HTTP, MCP, alerts, and reservations now build routing
  decisions from the same capability, preference, burn, pipe-health, and active
  lease context.
- The deprecated `subscriptionsFirst` profile value remains readable as a wire
  alias but is saved and shown as the single honest cloud-first policy.
- Release builds now verify exact CLI archive paths before attestation and
  upload. Four clean native runners redownload the draft archives, reverify
  restricted provenance, and require both the tagged version and demo-mode
  doctor schema to work before publication.
- CI now builds and validates native CLI archives alongside desktop packages.
  CI, currency checks, and release builds enforce committed Dart and Flutter
  lockfiles instead of allowing dependency resolution to repair them silently.
- CI and release workflows bootstrap the audited official Flutter 3.44.6 source
  commit through a repository-owned helper. The build no longer executes a
  nested mutable marketplace action for its toolchain.
- Source setup and packaging helpers now enforce the same committed lockfiles,
  and desktop builds disable implicit dependency resolution after that check.
- Prerelease version tags are published with GitHub's prerelease classification,
  and a resumed draft must already have the matching classification. The
  published install smoke resolves GitHub's canonical latest stable release
  instead of relying on release-list ordering.
- Release creation now verifies the existing remote tag, and both draft resume
  and publication recheck that its peeled commit still matches the workflow
  commit. Checkout credentials are not persisted in jobs that execute candidate
  binaries. The official repository also blocks `v*` tag updates and deletion
  and enables GitHub release immutability for publications after the setting
  was activated on July 18, 2026.

### Fixed
- Claude account-wide reads no longer become a false 100% free after a cached
  reset passes. Invalid percentages are rejected, model-scoped Fable limits
  remain scoped, and same-plan host or grant replacements cannot borrow another
  credential generation's cache or drift identity. Legacy Claude profile
  filters that used a plan as the account remain exact and surface for repair
  instead of being silently broadened.
- Claude admits each live usage body atomically. A valid session row cannot
  survive a missing or malformed binding weekly row, and valid Fable or other
  model rows cannot survive a malformed recognized scoped sibling. Present
  known legacy blocks are validated with the same fail-closed rule, while an
  explicit null optional legacy Opus block and unknown additive fields remain
  compatible.
- Claude Fable 5 no longer carries the obsolete temporary catalog cutoff. It is
  quota-backed only when the current provider response contains a live scoped
  Fable pool and current provider usage or profile metadata read with the same
  credential confirms a Max or Team Premium entitlement on or after the
  announced July 20, 2026 UTC policy boundary. A
  locally stored Claude `subscriptionType` is explicitly marked
  as host-credential evidence and cannot prove inclusion after an entitlement
  change or positively classify credit-backed spend. Pro, Team Standard,
  host-label-only, and plan-unknown rows stay visible
  under the unrestricted model budget but cannot enter the no-surprise quota
  budget. Doctor and desktop scoped rows state whether spend is included,
  credit-backed, or unproven. The dated July 20
  plan policy never substitutes for a measured balance.
- A whole desktop or interactive refresh failure now preserves the last trusted
  values with their original capture time and marks every retained row stale and
  unroutable. One failed fleet read can no longer present old evidence as live.
- Explicit provider reservations validate and write under one interprocess
  transaction. Parallel dispatch cannot reserve stale eligibility or overstate
  remaining headroom, including parallel isolates in one POSIX process. Lease
  generations use exclusive random temporary files flushed before rename. A
  process that loses an exclusive claim creation now retries when the winner
  releases the claim before its follow-up probe, instead of reporting the lease
  store unavailable under Windows load. Only known file-exists errors retry;
  permission and path failures remain fatal. Claim ownership is published before
  hardening, failed setup removes only its own generation, and claim reads stay
  bounded and revalidate the path generation. Codex provider health also treats
  99% used as available; the router's comfort buffer no longer masquerades as
  provider exhaustion.
- Strict verification now distinguishes a valid exhausted live reading from a
  failed adapter. Unknown Claude and Codex quota-shaped binding pools are
  rejected atomically while benign additive metadata remains compatible.
- Added explicit provider/account-scoped drift baseline recovery through
  `quotabot verify --recover-drift=PROVIDER --account=EXACT_ACCOUNT --yes`.
  Recovery requires a fresh targeted live verification plus atomic generation
  checks, refuses failed, stale, malformed, duplicate, or superseded evidence,
  and leaves history and other accounts untouched. Provider text is sanitized
  before diagnostics or persistence, confirmation guidance never renders a
  provider-controlled shell command, and injected test clocks are bounded
  against real time before collection.
- First-run loopback mutation-token creation is process- and isolate-safe. Two
  servers starting together publish one complete owner-only token and cannot
  overwrite one another.
- Desktop setup preserves every Claude and Codex account row. A live host login
  cannot hide a failed grant, and bounded opaque account labels make each repair
  action target clear without exposing credentials.
- Desktop connection recovery now succeeds only when the selected exact account
  becomes live. Provider cards, setup actions, plan labels, and long reset
  guidance remain bounded at a 320 pixel window and 2x text scale.
- Grok fallback grants now require an exact stamped account owner. A legacy
  unowned default grant is never used or refreshed for a requested account.
- POSIX installer transaction tests canonicalize their temporary root so the
  macOS `/var` alias cannot bypass injected activation-failure assertions. The
  harness also loads its marked production functions through a checked regular
  file, keeping them available under the system Bash 3.2 shipped by macOS.
- Windows hardware-fit discovery reads physical memory through the local
  `ComputerInfo` API and falls back to CIM inside the same bounded PowerShell
  process. Values are integer KiB with invariant formatting. A host metadata
  command can still fail soft to unknown, and the live smoke test now honors
  that documented advisory contract instead of intermittently failing CI.
- Concurrent credential-refresh tests now isolate operating-system permission
  subprocesses from serialization, while dedicated security tests retain real
  owner-only enforcement. They always release their test gate and perform a
  bounded drain before temporary-directory cleanup. The multi-process
  manual-quota doctor test has an explicit integration-test allowance, and
  Windows test-suite fanout is capped to keep process and file-lock integration
  checks deterministic on high-core hosts.
- Codex no longer reads mixed-content rollout files for a this-machine quota
  fallback. It uses account-wide metadata or fails closed with a login repair,
  preserving the promise that quota collection never reads prompts or responses.
- Codex accepts the current Pro response shape with a weekly primary window and
  an explicit null secondary window. Labels follow the provider's duration, and
  named `additional_rate_limits` such as GPT-5.3-Codex-Spark remain sparse
  model-scoped gates instead of replacing or blocking the shared account limit.
  Live windows now require a bounded minute-aligned duration and positive reset,
  sparse rows are admitted atomically, and each scoped gate preserves its
  provider window identity through cache, JSON, MCP, routing, drift checks, and
  the desktop. Window identities are bounded and validated before they can
  influence routing or presentation.
- Codex plan and email labels no longer key cache or drift evidence. Legacy
  provider-wide cache and old profile account labels fail closed until a fresh
  credential-scoped read or explicit profile repair.
- Quota adapters now reject impossible fractions, preserve exhausted binding
  windows, normalize timestamp units, merge duplicate pools conservatively,
  validate Grok trailers, and fail closed on malformed provider responses.
- Antigravity admits its live model quota table atomically, so one malformed or
  incomplete sibling rejects the whole response instead of hiding a binding
  pool. Kiro projects quota only from the exact
  `kiro.resourceNotifications.usageState` child and ignores unrelated agent
  state.
- Passive Cursor, Windsurf, and Kiro quota now requires a row-owned capture
  timestamp before routing. Unrelated SQLite or WAL writes cannot renew old
  quota evidence; missing-time values remain visible as unverified.
- Ollama, LM Studio, and Lemonade refuse non-loopback host overrides without
  contacting them. Cloud-offloaded or errored runtimes cannot become a local
  fallback, while their configuration problem remains visible for repair.
- Desktop refresh copy distinguishes when evidence was checked from when it was
  captured, preserves the last observed value on failure, explains account-wide
  versus this-machine scope, and never forecasts from suspect evidence.
- Interactive `top` serializes collections, coalesces repeated refresh keys,
  owns one refresh timer, rejects late results after exit, and never recommends
  a provider hidden from the current view.
- Routing no longer revives a cloud candidate whose burn, lease, or pipe-health
  adjustments depleted its effective headroom. Provider-only availability
  checks in CLI, MCP, and HTTP choose the best current account deterministically
  instead of trusting the first account returned.
- The LiteLLM hook now atomically reserves from its complete eligible remote
  target set before dispatch. Parallel requests see each other's local lease
  discounts, completion and failure callbacks release their leases, and TTL
  expiry covers abandoned callbacks. Missing mutation authentication falls back
  locally or fails a managed route closed.
- Desktop route details name only adjustments that actually applied. Alert
  delivery is single-flight under slow webhooks, legacy Codex filters get the
  same repair path as Claude, and an empty profile now renders its actionable
  state even when account labels are hidden.
- Compact provider chips are keyboard-focusable and scroll the focused item into
  view. Analytics sparklines and heatmaps expose assistive semantics, custom
  charts honor composed text scaling and repaint when it changes, and native
  low-quota, scheduled-reset, and reset-available notifications apply the
  account-name preference consistently to their body and Windows subtitle.
- The loopback HTTP, webhook, LiteLLM, and MCP client boundaries now cap work and
  response sizes, validate exact loopback origins, resist routing metadata
  spoofing, coalesce collection, and remain responsive during slow reads.
- Provider OAuth helpers no longer retain default HTTP connection pools across
  calls. Injected clients remain caller-owned and refresh-token persistence is
  unchanged.
- CLI installers and source setup now activate one complete versioned payload
  generation, so a concurrent launch cannot combine a new executable with an
  old native library. Activation is serialized, a failed replacement restores
  the prior target, and uninstall guidance removes the private generation store
  without deleting quota data. Full macOS and Linux source setup stages both CLI
  and desktop generations before activation and restores both stable payload
  targets if either activation fails. Windows source setup also restarts a
  desktop app that it stopped even when activation fails and restores the prior
  bundle. Full Windows source setup now stages and validates both candidates,
  activates them under paired locks, and restores both prior payloads if either
  activation fails.

## 0.9.2 - 2026-07-18

### Security
- Python and TypeScript MCP examples now validate an exact loopback HTTP URL
  before reading a bearer token or creating a transport. External hosts,
  lookalikes, numeric aliases, credentials, fragments, whitespace, and
  backslash-confused URLs are rejected.
- Managed LiteLLM routes now fail closed when policy, availability, target, or
  spend evidence is missing or malformed. Runtime access reports also identify
  credential-exchange metadata accurately and use the real history paths.

### Changed
- CLI, loopback HTTP, and MCP validation now rejects unknown or misplaced
  options, extra positionals, invalid task/model/risk values, inverted tiers,
  unknown query names, and malformed model quota evidence before live provider
  collection. `--` now ends CLI option parsing as documented.
- Account-scoped cache, drift, history, analytics, lock, and lease filenames now
  use collision-resistant opaque keys. Exact-account legacy data migrates on a
  one-way upgrade, while ambiguous legacy aggregate ownership fails closed.
- Tagged releases now run CI, CodeQL, and secret scanning against the exact tag
  commit and reject tags outside `main`. SQLite is updated to 3.5.0 and the
  hash-locked LiteLLM integration to 1.92.0.
- Claude source guidance now records Anthropic's July 17 plan announcement:
  beginning July 20, Fable 5 is included for Max and Team Premium at 50% of
  limits, while Pro and Team Standard use credits. Runtime quota values still
  come from the provider response and are never hardcoded.

### Fixed
- Claude collection now falls through malformed host credentials to an
  independent quotabot grant, and a failed grant loader no longer suppresses a
  stale host token's last-chance account-wide read. Invalid legacy percentages
  are rejected instead of being clamped into plausible quota.
- Desktop quota and analytics views exclude stale, drifted, missing-time, and
  future-dated evidence from live totals. Account privacy mode now hides account
  labels and grouping, while chart semantics, contrast, and keyboard behavior
  are clearer for assistive technology.
- Connecting a provider during another refresh now waits and then performs a
  post-login collection. Profile edits preserve routing preference order,
  failed deletes keep the profile visible, and new profiles support autofocus
  and keyboard submission.
- Desktop startup now restores windows across removed or rescaled monitors,
  centers first-run windows, preserves runtime taskbar preferences on a second
  launch, and acknowledges the single-instance handoff only after the existing
  window is actually shown.
- Cached provider envelopes and scoped model quota rows with impossible ages,
  resets, or percentages are quarantined instead of routed. Verification keeps
  cached reset language distinct from a trusted fresh reset.
- Provider reservation selection and creation now share one storage lock.
  Idempotent reuse is limited to the current profile, account, and exclusion
  scope, preventing parallel dispatches from silently reusing an ineligible
  provider.
- Loopback HTTP reads are coalesced while in flight and timestamped after slow
  collection, and OAuth callback listeners close when browser launch fails.
- Release and source installers now stage complete CLI payloads beside the live
  install, serialize activation, and restore the previous payload if activation
  fails. A validated exact-tag selector uses the same path for rollback. Windows
  downloads use a unique temporary workspace, and package helpers serialize the
  archive/checksum swap and restore the last good pair if either activation
  fails. Source setup installs desktop bundles at stable per-user locations on
  every platform, so launchers no longer depend on the source checkout.

## 0.9.1 - 2026-07-18

### Added
- Local model routing now includes a passive hardware-fit signal. Reachable
  on-device models are ranked by direct loaded state, then conservative
  `comfortable`, `tight`, `unknown`, or `constrained` RAM/GPU fit. JSON and MCP
  expose the model estimate, selected memory pool, available and total bytes,
  and observation time. Linux, Windows, macOS, and multi-GPU parsers are pinned
  by tests; probes are bounded, cached, fail soft, and never load or invoke a
  model. Cloud-offloaded daemon entries remain outside the hardware-fit path and
  sort behind on-device entries.
- Tagged releases now build native portable desktop archives for Windows x64,
  macOS Apple Silicon, and Linux x64. Every archive gets a matching SHA-256
  sidecar, bundle-shape validation, build-provenance attestation, and a
  draft-release barrier. Clean native runners download the exact uploaded
  archive, reverify it, exercise side-by-side update, rollback, and
  data-preserving uninstall mechanics, and repeat Windows/Linux window and tray
  readiness before publication. A final exact-set audit blocks missing or stale
  release assets and reverifies every checksum and provenance attestation.
- Provider routing now emits one content-blind `quotabot.receipt.v1` decision
  receipt through CLI JSON, MCP, loopback HTTP, desktop, and integration-facing
  responses. It carries a deterministic decision id, snapshot provenance,
  policy, binding pool, spend classification, raw and effective headroom, every
  adjustment, confidence reasons, winner qualification, rejection verdicts for
  alternatives, and the fail-soft fallback. The human surfaces share one full
  explanation covering the pick, evidence freshness and source, spend class,
  and fallback.

### Fixed
- Claude now reads Anthropic's current `limits` array, including live
  model-scoped weekly allowances such as Fable, while retaining compatibility
  with the older top-level usage fields. Scoped limits gate and display only the
  matching model, so exhausting Fable cannot incorrectly block every Claude
  model while the shared session or weekly plan still has headroom. Older cache
  snapshots that stored a scoped family as a provider window migrate without a
  false drift quarantine.
- Cached cloud quota no longer becomes a misleading 100% free when its reset
  boundary passes after a failed live read. Stale windows retain their original
  capture time and last observed percentage across CLI, desktop, `top`, alerts,
  verification, routing, and MCP output, and remain unavailable for routing.
- Claude now identifies a definitively expired saved login in failed-read
  diagnostics while preserving HTTP throttle metadata and pointing at both
  recovery paths. Claude and Codex also resolve their optional quotabot grants
  only after a fresh host token fails, so an unavailable grant cannot suppress a
  valid account-wide host-token read or cause needless token refreshes.
- Adaptive polling ignores stale, drifted, manual, and local-runtime evidence
  when choosing urgent fleet refreshes, so an old low-quota snapshot cannot
  force repeated fast provider reads.
- The Python and TypeScript MCP client examples now require both routing tools.
  Python summaries also reject booleans and non-finite headroom values and never
  serialize non-standard `NaN` JSON.
- MCP `suggest_provider`, `decide_now`, and auto `reserve_provider` now apply a
  named profile's `preference_order` the same way the CLI does. Profile
  filtering already limited which providers were visible, but the preference
  reorder among viable candidates was CLI-only, so an agent calling MCP with
  `profile` could get a different winner than `quotabot suggest --profile`.
  Cache-only `decide_now`, reserve auto-select, and the MCP alert subscription
  poll also route through the shared `decide` front door so they cannot drift
  from live suggestion inputs.
- `quotabot report --json` now includes each provider's `spend_class` when
  known, matching the Trust column already shown in the markdown report.
- The shared routing explanation says evidence was captured "just now" when
  the age is under one second, instead of the stilted "captured 0s ago".
- The `report` health surface now labels a provider that is showing a
  held-during-drift snapshot as "provider drift", matching `top` and the desktop
  app. Its read-state classifier omitted the drift check, so a drifted provider
  could read as an ordinary live or cached number in the report only.
- A passive-local metered read (Kiro, Cursor, Windsurf, from a VS Code-fork
  `state.vscdb`) whose window's reset has already passed is no longer shown as a
  confident 100% free. The local file predates the reset and quotabot never
  observed the refresh, so the post-reset usage is unknown; such a read is now
  marked stale with a caveat ("local usage predates its reset (Nd ago); open
  <provider> to confirm current headroom"), routing declines to rely on it, and
  the glance shows it as a last-known value rather than a live one.
  A fresh successful provider read can still establish a rolled window; a
  cached fallback from any source preserves only what was last observed.

## 0.9.0 - 2026-07-13

### Security
- Hardened parsing of a VS Code-fork `state.vscdb` (Cursor/Windsurf/Kiro local
  state, written by another app and not owned by quotabot): the value blob is now
  size-capped before decode and the JSON key-walk is depth-bounded, so a
  pathological or malicious same-user-written value cannot exhaust memory or
  overflow the stack. A defense-in-depth pass over the credential, network,
  loopback, webhook, OAuth, path, injection, and permission surfaces found no
  exploitable issues.
- Antigravity now fails closed when an account without its own stored grant
  borrows the provider-default grant (whose slot is not owner-stamped and may
  belong to another account) and the token's email cannot be verified: rather
  than risk showing another account's quota under this account's label, it
  reports the read as this-machine-only and unverified. An account-specific
  grant is trusted for its account without the cross-check.

### Added
- Provider preference for routing (ROADMAP 0.9). `quotabot suggest
  --prefer=codex,claude` orders the recommendation by your stated preference, but
  only among candidates already viable (available and above the comfort
  threshold), so it never revives an unavailable, spent, or spend-blocked route.
  It persists per profile as `preference_order`; an explicit `--prefer` overrides
  the saved order. The reason names it ("first by your preference") only when it
  actually decided the pick.
- The desktop app fires a "Reset available" notification the moment a provider
  offers a redeemable off-cycle reset (Codex reset credits). It fires once and
  re-arms only on a fresh account-wide read that genuinely reports none, so a
  live read flapping to its this-machine session fallback never re-notifies about
  the same reset.

### Changed
- The redeemable-reset escape hatch is now a first-class, prominent signal.
  Codex's reset credits became a structured `reset_credits_available` on each
  provider (in the JSON too), and `doctor`, `top`, and the desktop card render it
  prominently ("N resets available in Codex - redeem now") so a spent or tight
  provider's way out stands out. It is never asserted from stale or drifted
  evidence, nor served from the cache.
- `quotabot suggest`'s candidates list no longer prints the model's internal
  scores (`conf`, `strand`) on the plain glance - they read as jargon and, on the
  recommended provider, were alarming without explanation. The glance shows only
  headroom, usability, and trust; `suggest --json` still carries
  `strand_probability`, `confidence`, `routing_score`, and `runway_hours`.

### Fixed
- `quotabot suggest` no longer labels a viable-but-unroutable provider "spent": a
  provider with headroom but no catalog model meeting the capability floor reads
  "no capable model", and one whose model-budget gate is closed reads "model
  budget spent", matching the suggest reason.
- `quotabot doctor` no longer shows an unconfigured optional provider as a red
  `ERROR`. NVIDIA NIM without an API key reads as `no live data` with a hint to
  set the key; a present-but-rejected key still fails loudly. A no-window row now
  shows its status instead of a blank.
- `quotabot top` shows provider detail lines on quota cards, including the reset
  escape hatch on a spent card - both the spent-collapse and normal paths dropped
  them - so a spent card shows an available reset, not only a wait time.
- An Ollama `-cloud` model is no longer treated as on-device and free: snapshot
  sanitizing dropped the `cloud_offloaded` flag, so a billable cloud model could
  satisfy `--budget=local` and free budgets. The flag now survives.
- Kiro and Cursor no longer discard every parsed window when a breakdown's
  `resetDate` is a numeric epoch rather than a string, and a numeric reset given
  in milliseconds is rescaled to seconds instead of rendering thousands of years
  out.
- Low-quota alerts and the decision ALERT view no longer fire on stale or drifted
  evidence, and an alert's window label and free-percent now describe the same
  window.
- The loopback HTTP server no longer stops draining if a client disconnects
  before its response is flushed: the response close and error-path write are now
  guarded, so one ill-timed disconnect can no longer hang every later request.
- `quotabot login`/`logout` with a missing or unknown provider now exits with the
  documented usage code (64) instead of 0, and a failed `login grok` reports
  cleanly instead of an unhandled exception.
- The desktop app keeps its last data and shows a failure message when a refresh
  throws an `Error` (not just an `Exception`) instead of failing silently.
- Hardening: a failed token-store write no longer discards a just-refreshed
  access token; the Lemonade adapter no longer leaks an HTTP client per refresh;
  a malformed Codex session `primary` no longer drops the weekly window.
- A profile name that is a Windows reserved device name (`nul`, `con`, `com1`,
  ...) is now rejected, since as a filename it resolves to a device and would
  silently discard the profile's writes.
- The LiteLLM router caches an empty availability result for its TTL instead of
  making a fresh synchronous loopback fetch on every proxied request (a latency
  regression when only local runtimes were connected).
- One provider or account failing no longer takes down an entire fleet read.
  Each provider's collect/admission/fallback pipeline and each Grok account's
  fetch are isolated, so an unexpected throw degrades to a single fail-soft
  error for that provider or account instead of discarding every other result
  gathered in the same fan-out.
- A concurrent desktop app and CLI can no longer lose an analytics sample:
  the long-term headroom bucket update now takes the per-evidence lock around
  its read-modify-write instead of racing on a torn update.

## 0.8.1 - 2026-07-12

### Fixed
- Codex now reflects an off-cycle reset instead of pinning stale scarcity. When
  OpenAI restructured the Codex Pro plan from separate 5-hour and weekly buckets
  into a single weekly window, the vanished 5-hour window tripped the
  fail-closed drift guard, which held the last trusted pre-reset snapshot - so a
  freshly reset account at 5% used kept reading as 93% used, and routing avoided
  a provider that in fact had full headroom. A provider whose window set is
  defined by the provider and can restructure (Codex) is now exempt from the
  window-disappeared drift check; a surviving window's own value is still held to
  the monotonicity and re-rating checks, so an implausible number is still
  caught. The carve-out is scoped to Codex and does not relax any other provider.

### Added
- Codex surfaces redeemable rate-limit reset credits. The live usage response
  carries `rate_limit_reset_credits.available_count` - the off-cycle resets you
  can redeem to refresh your limit early - which quotabot previously dropped. It
  now shows as an actionable line ("N rate-limit reset credits available - redeem
  in Codex to refresh your limit early") wherever provider details render.

## 0.8.0 - 2026-07-12

The first three milestones of the reframed version ladder to 1.0, released
together: 0.6 (truthful substrate), 0.7 (one forecast, one engine), and 0.8
(the calibration moat). See ROADMAP.md.

### Added
- `quotabot calibration` now self-tunes: it fits the burn lookback that makes the
  strand predictor best-calibrated on your own recorded history (lowest Brier
  score), degrading to the shipped default unless enough predictions have resolved
  and a candidate genuinely beats it - it never overfits a thin history. Reported
  as an advisory `tuning` block (fitted lookback plus the Brier improvement over
  the default). `quotabot suggest --tuned-burn` opts in to applying the fitted
  lookback to the burn feeding the routing decision; default behaviour is
  unchanged.
- `quotabot doctor` shows the calibration headline ("N% calibrated over M
  predictions") under the routing suggestion, once enough predictions have
  resolved.
- LM Studio: prefer the current native `GET /api/v1/models` (0.4.0+), which
  exposes loaded-instance context, on-disk size, quantization, and a real
  parameter size, with the older `/api/v0/models` and OpenAI-compatible
  `/v1/models` as fallbacks.
- Provider identity aliases: a rename that changes a provider's id no longer
  silently orphans profiles, hidden-provider choices, filters, manual entries,
  leases, or routing resolution. A one-way alias map (empty until a real rename
  ships, so identity today) is funnelled through every identity seam and guarded
  by tests.
- A single pure decision core, `decide(observations, now, context) -> Decision`,
  that the MCP, HTTP, and CLI suggest surfaces now source from. SEE, ROUTE, and
  ALERT are views of one object, and `replay(frames)` folds the core over
  recorded history deterministically. Behaviour is unchanged; this makes the
  engine one named, replayable object (the substrate for calibration).

### Fixed
- Antigravity now shows its weekly allowance correctly. Its Cloud Code endpoint
  reports each model's single binding limit (its tightest cap across the weekly
  allowance and the short-term burst limit) with only a remaining fraction and a
  reset, and no window type. quotabot was labeling that by reset delta, so a
  weekly whose reset fell within a few hours (the common case near a refresh) was
  mislabeled a "5h" window. It now surfaces the account's most-constrained binding
  limit as a single weekly window with its true reset. The separate burst limit
  and per-model-group breakdown that Antigravity's own CLI shows are not exposed
  by this endpoint; per-model detail stays in the model quotas.
- `quotabot doctor` no longer shows a fully-available short window (a 5-hour rate
  limit at 0% used) next to the longer window that is the real constraint; a
  window is shown once it has been drawn on, and an all-fresh account still shows
  its picture.
- The recent-burn estimate is now reset-aware: it fits only the current draw-down
  run, segmenting at a window refill (a large single-step headroom jump, a
  scheduled or redeemed reset). Previously a reset inside the lookback could make
  the burn read as "recovering" and skew the runway. A rolling window's gradual
  give-back stays well under the threshold and is not segmented.
- An Ollama cloud model (a `-cloud` tag suffix, e.g. `qwen3-coder:480b-cloud`)
  runs on ollama.com, not on-device, but was tagged plain local, so it could
  satisfy `--budget=local` and free budgets. Such models are now flagged
  `cloud_offloaded` and excluded from local-only and free budgets, closing a
  no-surprise-bills / local-only-honesty gap. They stay listed under
  `--budget=any`.
- Antigravity's live response distinguishes no resettable weekly window from a
  persistent baseline balance, and the bucketer labeled any reset more than 36
  hours out as "weekly" with no upper bound, so a far-future or static balance
  was shown as a resetting weekly window. The window horizon is now capped at
  eight days; a further-out balance stays visible per-model without a fabricated
  cadence.
- The LM Studio parser no longer puts the model architecture (`arch`, e.g.
  "llama") into the parameter-size slot; that field is left null because LM
  Studio's v0 shape exposes no parameter count.

### Added
- Ollama now reads the running model's context window from `/api/ps`
  (`context_length`), which it already returns, so no extra call is made.
- The catalog audit reports two freshness signals: `catalog_age_days` and
  `elapsed_included_quota` (any curated `quotaIncludedUntil` window that has
  already passed), so a stale included-quota claim is surfaced for
  re-verification. Freshness prompts, separate from drift and errors.

## 0.5.18 - 2026-07-11

### Fixed
- A long absolute reset in a provider card's right column no longer wraps
  mid-value and drops a lone "PM" onto the next line. The day and clock time now
  render as one unit, so a spacious reset like "Fri 11:14 PM" either fits beside
  the headroom or wraps cleanly beneath it ("37% free" over "Fri 11:14 PM"),
  while a compact countdown such as "100% free  4h53m" stays on one line as
  before. The reset column also gained a little breathing room.

## 0.5.17 - 2026-07-11

### Changed
- The desktop "Next" routing line is now a concise glance ("Next: Claude - 80%
  free") that fits on one line, with the full pipe-joined detail (source class,
  scope, runway) moved to the hover tooltip. It previously overflowed the card
  with a long single line the user could not read on screen.
- A spent window's card now leads with when it is usable again. A near-term
  recovery reads as a precise countdown ("available in 59m") and a far-out cap
  (a weekly window days out) reads as its absolute day and clock time
  ("available Mon 5:00 PM", with the date added beyond a week), instead of a
  terse "resets 2d7h" that was harder to act on. The dense `quotabot top`
  terminal table keeps its compact countdown, where horizontal space is scarce.

## 0.5.16 - 2026-07-11

### Fixed
- Codex's weekly quota window no longer trips provider-drift detection when its
  used-percent legitimately falls without a hard reset (a rolling or re-rated
  window). The fresh lower value is shown as the latest quota and routing stays
  enabled, instead of holding a stale higher value and disabling the provider.
  The exemption is window-specific: Codex's 5 hour window is unchanged and still
  flags a genuine unexplained drop.

### Changed
- Quieted the desktop provider-drift indicator. It now shows a single compact
  line ("provider drift - showing last trusted") with the full explanation and
  reason on hover, instead of a multi-line banner that told the user to run a
  command. The drift diagnostic already clears itself on the next clean read, so
  no action is required.
- Shortened the desktop storage and webhook "settings not saved" warnings to
  compact one-liners, so a rare secure-storage failure no longer floods a clean
  UI with a paragraph of text.

## 0.5.15 - 2026-07-10

### Added
- Added `quotabot login claude` and `quotabot login codex` connected grants.
  Claude and Codex already read account-wide usage endpoints, but the host app's
  token only refreshes while its app runs on a given machine, so an idle machine
  could show a frozen number. Each adapter now resolves auth in order: the host
  token while unexpired, then quotabot's own refreshable grant, then the last
  trusted cache marked stale. The grants self-refresh (both providers rotate
  single-use refresh tokens) without reading or writing the host apps' credential
  files, and remain zero-cost metadata reads.
- Added a normalized six-value provider provenance contract across snapshots,
  routing and model candidates, alerts, reports, single-provider checks, MCP
  schemas, and verification records. Every built-in adapter declares its
  allowed `source_class`; contradictory evidence and unregistered cache
  identities fail closed before routing or measured history, machine-scoped
  telemetry receives an explicit `0.7` confidence factor, and concise human
  labels distinguish authoritative, fallback, passive, runtime, status-only,
  and manual evidence without duplicating scope tags.
- Added a dated product-strategy document and documentation index, and replaced
  the historical roadmap narrative with evidence-based 1.0 gates, dependency-
  ordered work, provider admission criteria, and explicit product measures.
- Added inspect-before-run installation guidance plus distinct update,
  data-preserving uninstall, rollback, and destructive reset documentation.
- Added a scheduled and manually dispatchable three-OS install smoke workflow
  that verifies release checksums and provenance, exercises a clean one-line
  install, upgrades the previous published 0.x release, runs CLI-only and full
  source setup, preserves a persistent-state sentinel, and verifies native
  desktop artifacts plus demo doctor output.
- Added Windows and Linux CI launch gates for packaged desktop window setup and
  supported tray-registration calls, including an independent Windows shell
  registration check, plus a bundle-aware macOS harness for interactive hosts.

### Fixed
- A spent short quota window no longer hides a healthy longer window. When a
  five-hour window is spent under a weekly cap that still has room, `quotabot
  top` and the desktop provider card now show the weekly window's remaining
  percent and reset alongside the collapsed "spent" line, so the difference
  between "wait a few hours" and "the weekly cap is gone" is visible. A spent
  long window still correctly hides a healthy shorter one.
- The desktop app now enforces a single running instance. A second launch
  surfaces the existing window instead of starting another process and adding a
  duplicate tray icon.
- The desktop first-load animation no longer stalls. The provider collect now
  runs on a background isolate so its synchronous work (SQLite reads, protobuf
  decode, JSON parsing) does not block the UI isolate and freeze the loading
  spinner; it falls back to the main isolate if the background isolate cannot
  run the collector, so collection always works.
- Corrected the committed Claude Haiku 4.5 model catalog output-token cap, and
  the model catalog audit now reports how many days old the committed catalog is
  as a maintenance signal.
- Provider drift now fails closed at the evidence-admission boundary: an
  implausible fresh read cannot overwrite last-known-good cache or enter routing,
  history, or measured analytics. Missing quota dimensions, unknown usage, and
  pre-reset forward timestamps cannot erase a binding cap. The stale trusted
  snapshot remains visible with additive `drift_reason` and
  `drift_observed_at`, `verify` emits a failed `provider_drift` check while
  preserving `state: "cached"`, and a bounded local diagnostic survives restarts
  and failed reads until clean recovery. Exact local observation generations
  prevent same-second and interleaved writers from hiding newer drift. Legacy
  `suspect` caches remain non-routable, no-window quarantines until every
  retained quota reset advances, while provider and model routing candidates
  expose the drift diagnostic explicitly. Wrong-identity, missing-time, and
  materially future live or cached evidence is rejected, direct routing applies
  the same timestamp guard, and an unavailable admission lock cannot expose
  unlinearized fresh evidence as routable capacity.
- Secret-bearing desktop webhook preferences now fail closed before read or
  write when owner-only storage protection cannot be established. Permission
  checks are asynchronous and bounded, and storage failures remain visible in
  expanded and compact desktop views instead of silently losing settings after
  restart. Saves debounce and coalesce movement bursts, flush on normal Quit,
  and reject malformed, non-regular, or oversized preference inputs with
  accurate guidance.
- The LiteLLM quotabot client now closes rejected HTTP redirect responses,
  preserving fail-soft behavior without leaking response resources.
- Concurrent cold MCP reads now share one in-progress quota collection, failed
  collections remain retryable, the plain HTTP server rejects non-loopback bind
  addresses, and sanitized operator logs expose internal failure types.
- quotabot-owned OAuth grants now fail closed before secret persistence when
  owner-only directory or file permission hardening cannot be applied; cache and
  history metadata retain their documented fail-soft behavior.
- Default loopback webhook delivery no longer follows redirects or exposes raw
  transport exceptions, preventing an allowed local endpoint from redirecting
  quota alerts externally or leaking secret-bearing error details.
- The shipped LiteLLM example now binds its proxy explicitly to loopback,
  requires an environment-backed bearer key, sends that key in the client
  example, and has a regression guard for both boundaries.
- Trust documentation now distinguishes zero-inference quota reads from bounded
  credential reads and local metadata writes, documents the explicit external-
  webhook exception, aligns provider authentication guidance, and avoids
  treating reachable, cloud-offloaded Ollama models as proven local capacity.
- Routing documentation now labels the shipped score as an auditable heuristic
  rather than an unproven Whittle index or near-optimal policy, and separates
  implemented behavior from research analogies.
- Local-runtime model recommendations no longer call every reachable model
  free; the result now tells callers to verify execution location and cost
  separately when no subscription window is tracked.
- MCP tools that perform live collection now advertise non-read-only,
  non-idempotent behavior because collection can refresh local metadata, rotate
  OAuth state, or perform Antigravity onboarding. Cache-only `decide_now` also
  reports local mutation accurately because reading leases can compact expired
  ledger records.
- The Windows installer no longer recommends deleting the entire quotabot data
  root during uninstall; it links to the data-preserving PATH and bundle cleanup
  procedure instead.
- Release installers now fail closed when a checksum sidecar is missing instead
  of silently continuing with transport security alone; a CI regression test
  pins the required-sidecar policy on Windows, macOS, and Linux scripts.
- Linux desktop tray initialization no longer calls the dependency's unsupported
  tooltip method before registering its context menu.
- Desktop alert settings now expose bounded webhook delivery status and flag
  notification delivery failures instead of silently discarding them; raw
  transport and exception details remain hidden.
- Operator docs now call out literal MCP token exposure and that the
  unauthenticated plain loopback HTTP endpoint can expose account identifiers.
- Setup now starts with an install-and-doctor fast path, explains that missing
  providers are diagnostic rather than fatal, and distinguishes CLI release
  installers from full source desktop setup.

## 0.5.14 - 2026-07-09

### Added
- CI now rejects disagreement among the collector package, CLI, MCP server,
  desktop package, desktop lockfile, changelog, and roadmap release versions;
  the release workflow also rejects a tag that does not exactly match them.
- Desktop widget coverage now exercises the production dashboard, profile
  editor, theme, analytics, terminal, demo, logo, and gauge surfaces; CI blocks
  regressions below 80% app line coverage.
- Added a daily and manually dispatchable Currency workflow that runs drift and
  catalog audit tests plus the provider catalog audit with optional Actions
  secrets and summary-only logs.
- Claude and NVIDIA native metadata reads now preserve sanitized HTTP status,
  parsed `Retry-After`, and pipe-health classification for reliable throttled or
  degraded responses in `quotabot.v1`.
- Fresh native provider pipe diagnostics now feed the same bounded
  `pipe_discount_percent` route discount as recent LiteLLM pipe health without
  changing raw quota availability.
- Model routing now uses matched model or model-family quota headroom when a
  provider exposes it, preventing a capable but exhausted model pool from
  inheriting the provider account's broader headroom.
- Default provider routing now applies an agentic-coding capability floor from
  the model catalog, so a provider with broad account headroom does not win when
  its capable model pool is exhausted.
- Provider-level suggestions can now accept caller-supplied task or capability
  context while keeping provider output, covering CLI `--provider-route`, MCP
  `suggest_provider`/`decide_now`, and loopback HTTP `/suggest`.
- `quotabot explain --reads --network` now emits a dry-run
  `quotabot.explain.v1` runtime access manifest naming local read paths,
  loopback runtime endpoints, provider metadata hosts, and the zero-token privacy
  boundary.
- `quotabot verify --json` now attaches a runtime access observation for the
  provider adapters invoked by the read, including local metadata writes and a
  fleet-level zero-token boundary check.

### Fixed
- LiteLLM tests now use unambiguous module imports and explicit suppression for
  expected process-exit races, clearing four test-only CodeQL quality alerts.
- Lemonade local-runtime discovery and its runtime access manifest now use the
  current server default at loopback port 13305, honor both `LEMONADE_HOST` and
  `LEMONADE_PORT`, and share endpoint resolution so the manifest always names
  the destination used by collection.
- The four-process manual-quota CLI integration test now has an explicit
  integration-test timeout budget, preventing false failures under full-suite
  coverage instrumentation on slower runners.
- Profile editing no longer permits a non-empty provider catalog to be saved
  with every provider deselected, which previously reloaded as unrestricted.
- An initial desktop refresh failure now leaves the loading state and exposes a
  sanitized retryable error, and the alert-webhook dialog owns its text
  controller for the full route lifetime instead of disposing it during exit.
- Schema docs now distinguish individual `quotabot.alert.v1` alert payloads from
  the MCP `quotas://alerts` resource envelope (`quotabot.alerts.v1`).

## 0.5.13 - 2026-07-08

### Changed
- Local route suggestions and LiteLLM managed routes now discount providers with
  recent LiteLLM provider/account pipe failures or throttles, exposing
  `pipe_discount_percent` on ranked candidates without changing raw quota
  availability.

## 0.5.12 - 2026-07-08

### Added
- LiteLLM routed-request metrics now include local-only pipe-health metadata for
  failures, throttles, Retry-After delays, and callback latency without storing
  prompts, responses, or exception messages.

## 0.5.11 - 2026-07-08

### Fixed
- Metered cloud quota at or below 1.5% remaining is now treated as spent, so
  rounded near-zero reads such as `1% free` do not route work into an exhausted
  provider.

## 0.5.10 - 2026-07-08

### Changed
- Updated desktop app Flutter notification/window dependencies and migrated
  local notification calls to the current named-parameter API.

## 0.5.9 - 2026-07-08

### Fixed
- Roadmap current-line copy now matches the shipped 0.5.8 release.
- Stale cached cloud quotas now remain visible as last-known evidence but no
  longer report as available capacity in routing, model, `check`, MCP, or `top`
  surfaces.

## 0.5.8 - 2026-07-07

### Fixed
- Compact desktop chrome controls now have tooltip and assistive-technology
  labels for the expand and close buttons.
- Desktop refresh failures now show a quiet sanitized "showing previous data"
  note instead of failing silently.
- Provider setup dialogs now label their icon-only close and help buttons for
  tooltip and assistive-technology users.
- No-quota routing guidance now says `quotabot login` only applies to Grok and
  Antigravity, avoiding misleading recovery advice for Claude, Codex, and other
  providers.
- Antigravity live reads no longer get labeled "(this machine)" or overridden by
  local `userStatus` cache data. The local cache remains an offline fallback and
  is the only Antigravity path marked `per_machine`.
- The desktop and terminal views now show status-only providers, such as
  NVIDIA NIM trial access, as available with unknown numeric quota instead of
  flattening them into generic no-live-data rows.
- NVIDIA NIM setup and no-key messages now name both supported environment
  variables: `NVIDIA_API_KEY` and `nvapi`.
- Status-only cloud providers with no measured quota windows are excluded from
  model-budget routing, so NVIDIA NIM availability cannot be mistaken for a
  spendable quota-backed route.
- Long no-live-data setup messages now ellipsize inside desktop provider cards
  instead of risking overflow on narrow windows.
- Schema docs now clarify that status-only cloud providers can have empty
  `windows` and do not contribute model registry entries without measured quota.
- Setup docs now include the optional NVIDIA NIM key path and explain why it is
  status-only rather than a model-budget route.
- Desktop setup/help now keeps dashboard-hidden setup states reachable, so
  NVIDIA NIM can explain the missing `NVIDIA_API_KEY` or `nvapi` key without
  cluttering the main quota view.
- Windows source setup now restarts an already-running source-built desktop app
  after rebuilding it, so the tray app does not keep showing old code.
- NVIDIA NIM key lookup now ignores blank key values before falling back to the
  alternate `nvapi` or `NVIDIA_API_KEY` alias.

### Changed
- Clarified agent, setup, and usage docs so no-token/no-content claims match the
  current mix of local files and provider metadata endpoint reads.
- Clarified source setup script help to match the same no-token/no-content
  metadata-read guarantee.
- Desktop setup help now describes Codex live usage reads, Codex this-machine
  fallback, and NVIDIA NIM key-based availability instead of generic local-data
  setup copy.
- Aligned Codex README and provider docs with the current ChatGPT usage endpoint
  plus this-machine session fallback.
- Clarified Antigravity docs around live Cloud Code quota versus local fallback.

### Added
- NVIDIA NIM trial availability as an opportunistic provider. With
  `NVIDIA_API_KEY` or `nvapi`, quotabot performs only safe `/v1/models`
  discovery and reports availability without inventing quota windows.

## 0.5.7 - 2026-07-03

### Fixed
- Antigravity now reads live, cross-device quota without an explicit
  `login antigravity`. The Cloud Code quota endpoint rejects the Gemini-CLI
  token (403, wrong OAuth client), so quotabot had been falling back to the
  stale local cache. It now refreshes the Antigravity IDE's own stored refresh
  token (Antigravity's OAuth client) into a fresh, endpoint-accepted access
  token, so a live authoritative read works whenever you are signed into the
  Antigravity IDE, with the short-lived IDE access token as a further fallback.
  This is a metadata read that spends no usage tokens.

## 0.5.6 - 2026-07-03

### Security
- Refreshing the Grok provider-default grant in place now keeps its owner
  stamp. A plain save dropped the stamp, so the cross-account lending guard
  (which reads the stamp) silently reopened after the first default-slot
  refresh. An empty `refresh_token` in a token response is also now treated as
  absent, so a blank value cannot overwrite a still-valid refresh token.
- OAuth token grants and the desktop prefs file are now written atomically (to
  a temp file, then renamed over the target), like every other local metadata
  file. Previously they were truncate-written in place, so a crash or a
  concurrent read during the write could leave a truncated file: for the token
  store that means losing the rotated refresh token the next refresh depends
  on, the one durability the code explicitly calls critical.
- The LiteLLM plugin now fails closed on a managed logical model that is
  declared with an empty candidate list, instead of passing the request through
  to the caller's original (possibly paid) model. Previously a declared-but-
  empty entry was indistinguishable from an unmanaged model, so a policy
  misconfiguration could reopen the passthrough that the no-surprise-billing
  default is meant to prevent. A model truly absent from the policy still
  passes through.
- The Grok provider-default grant is now stamped with the account it belongs to
  at login, and is only lent to a fallback account when it is unclaimed (a
  legacy grant, already limited to the sole account) or owned by that same
  account. Previously a single Grok CLI account that differed from the
  quotabot-logged-in account could be read using the other account's default
  grant and shown under the wrong account (the Grok billing response carries no
  identity to cross-check, unlike Antigravity), and that misattribution
  persisted into per-account burn history.
- The zero-config `default` profile is now always available even if its file
  exists but is corrupt or oversize. Previously only an absent file fell back to
  the built-in default; a torn or hand-edited `default.json` returned null,
  which surfaced as "no profile named default" and failed the run.
- A single malformed element in a bucket history file no longer discards the
  whole file. `loadBuckets` now drops only the bad element, keeping up to 90
  days of analytics history, matching how the lease and manual stores already
  behave. The bucket histogram is also normalized to its fixed bin count on
  load, so a truncated array (or a future change to the bin count) cannot make
  a sample fold throw and silently drop that hour's data.
- A corrupt or hostile local cache/history file can no longer crash the CLI or
  MCP server. Non-finite numbers (an `Infinity` or `NaN` that JSON allows but
  `jsonEncode` rejects) read back from a quota snapshot or an analytics bucket
  are now dropped or bounded at the load boundary, instead of surviving to
  throw when `stats`/`report`/`suggest --json`, `list_quotas`, or the MCP
  routing tools serialize their output. A bad analytics bucket degrades to a
  harmless empty bucket rather than losing the whole history file.
- Grok no longer lends the ownerless provider-default grant across multiple
  accounts. When `~/.grok/auth.json` lists more than one account, an account
  without its own grant is read only from its own CLI token, never from the
  default grant, which could otherwise fetch a different account's usage and
  display it under the wrong account's label (the Grok billing response carries
  no identity to cross-check, unlike Antigravity). The default grant still
  stands in for a lone single account.
- A background token refresh no longer overwrites the provider-default grant
  with the refreshed account's tokens. Previously every account refresh
  rewrote the default slot, so which account the default represented depended
  on refresh order, and a later default-slot fallback for a different account
  could return the wrong account's token. Refreshes now persist only to the
  slot they were loaded from; login still establishes the default slot
  deterministically.
- `quotabot logout` now clears the account-scoped grant as well as the
  provider-default grant. Login persists both (the account slot is keyed by the
  email in the id token), so clearing only the default left a live,
  self-renewing refresh token on disk that the next collect would refresh and
  keep using despite the disconnect.
- Profile files (which carry account emails and hidden provider/account
  targets) are now written owner-only, matching every other local metadata
  writer. They were previously created with the default umask, leaving them
  group- and world-readable on POSIX.
- The local quota JSON server (`quotabot serve`) now rejects requests whose
  Host header is not loopback, closing the DNS-rebinding hole that let a web
  page the user merely visited read provider account identities and quota
  state as same-origin. This mirrors the MCP HTTP server's existing guard.
- The schema-less protobuf walkers (Grok billing scan, embedded-string scan)
  now reject hostile length varints near 2^62 that wrapped an addition-form
  bounds check negative and threw inside sublist. The throw was contained by
  the adapter's blanket catch, but it degraded every Grok account to a generic
  read error; malformed frames now degrade to a truthful null parse instead.
- `protoStrings` gained the same recursion-depth cap the other schema-less
  protobuf walkers already carry, so a deeply nested untrusted local-state
  payload cannot exhaust the stack.
- `install.ps1` now fails closed on checksum verification: only a genuinely
  absent sidecar falls back to HTTPS-only, while any parse or hash error after
  the sidecar is fetched aborts the install. The prior structure could misread
  an IO or lock error as "no checksum" and proceed unverified.
- `tools/setup.ps1` no longer falls back to `C:\flutter` or `C:\src\flutter`
  when locating the Dart toolchain. Those roots are world-creatable on Windows,
  so a local user could plant a `dart.bat` the source build would then run;
  only PATH and per-user locations are trusted now.
- Provider-sourced strings (window labels, accounts, plans, statuses, error
  notes, model ids) are now stripped of terminal control bytes when snapshots
  are collected, and the `top` renderer strips them again at the draw
  boundary. Previously a malicious provider response or rogue local-runtime
  endpoint could embed ANSI/OSC escape sequences into `top`, `doctor`,
  `check`, or `verify` output and rewrite the terminal or write the clipboard
  via OSC 52.

### Fixed
- `quotabot models`/`suggest` no longer crash with an unhandled exception on an
  overflowing `--min-context` (for example `1e309`, which parses to infinity):
  the value now falls back to no filter, matching every other numeric flag.
- `quotabot top`'s hide key (`x`) now hides only the selected account's row, not
  every account of that provider. Selection was already per account, so hiding
  one account of a duplicated provider previously removed its other accounts
  too.
- The Antigravity in-process CLI-token cache is now keyed by the refresh token
  it was minted from, so switching the active `~/.gemini` account within a
  long-running desktop session cannot return the previous account's token.
- `login antigravity` no longer appears to hang for five minutes when consent
  is denied. The loopback callback handler now surfaces a provider `error=`
  response (with a matching state) at once instead of ignoring it and waiting
  out the capture timeout.
- `login grok` no longer crashes with an uncaught cast error if the device
  authorization endpoint returns a 200 without a device code; it reports a
  plain failure. The device poll interval is also clamped so a zero or hostile
  interval cannot drive a tight poll loop.
- The file-backed routing lease store now fails soft on a lock or IO error:
  `active` degrades to no leases and `reserve`/`release` report the store
  unavailable, instead of throwing the error into the read-only routing tools
  (`suggest_provider`, `decide_now`) that consult leases. Leases are advisory,
  so a lease-file problem must never break routing.
- MCP `reserve_provider` now honors an idempotency key when the target is
  auto-selected. Previously an idempotent retry re-ran the ranking, whose
  ordering had shifted because of the first lease's own discount, so the retry
  reserved a second provider under the same key (a double discount and an
  orphaned first lease). The retry now reuses the existing lease for that key
  before re-selecting. Explicit-provider retries were already matched by the
  store and are unchanged.
- The desktop alert webhook no longer depends on the local-notification plugin.
  It was posted only after the notification call inside a shared try, so on
  Windows (where the notification plugin has no implementation and throws) the
  webhook never fired, and toggling notifications off also silenced it. The
  webhook now posts independently of the notification result and of the
  notifications toggle, and a notification failure no longer skips the rest of
  the alert batch.
- Desktop low-quota notifications and reset reminders are now keyed by account,
  not just provider, so two accounts of the same provider crossing into red no
  longer overwrite each other's notification.
- The desktop window now restores its saved position on multi-monitor layouts.
  A tight on-screen bounds check discarded legitimate coordinates for a monitor
  to the left or above (large negatives) or a wide arrangement (large
  positives), re-centering on the primary display every launch. The bounds are
  now generous enough for real multi-monitor setups while still re-centering on
  a corrupt value.
- Saving or switching a desktop profile no longer re-fires a low-quota alert for
  a provider that was already alerting and is still red. The edge-trigger state
  is no longer cleared on a profile change, since the alert engine already drops
  providers that leave the visible set and fires for newly-visible red ones.
- A spent provider with more than one spent window now reports when it is
  actually usable again (the window that resets last), not the soonest window's
  reset. Previously, if a 5h cap and a weekly cap were both spent, the provider
  was reported as freeing when the 5h reset even though the weekly cap kept it
  spent, so `check`/`doctor`/`top`/MCP understated the wait and the all-spent
  routing advice could name the wrong provider to wait for (and doctor's own
  window detail contradicted its suggestion line). A spent window whose reset
  is unknown is treated as furthest out, so quotabot never promises a reset it
  cannot see.
- Grok: the weekly pool percent and reset are now read from their known fields
  in the billing protobuf (pool total from the config message, reset from the
  window end) instead of the first plausible float and the nearest future
  timestamp. A per-product breakdown percent (Chat, Build, Imagine) can no
  longer pose as the pool total, and the reset can no longer point at the
  window start. The schema-less scan remains as a drift fallback, and the
  live-captured response shape is pinned as the provider fixture. Also
  documented: xAI can revise the pool percent downward mid-window without a
  reset (observed live, 100 to 73 under the same reset time); quotabot mirrors
  Grok's own number and burn analytics already treat decreases as recovery.
- One hung provider can no longer wedge the whole fleet: every adapter collect
  now runs under a hard 20s deadline and degrades to a truthful per-provider
  "timed out" error while the rest of the snapshot proceeds. The desktop
  refresh loop adds its own 45s ceiling and always reschedules the next poll,
  so a thrown or hung refresh cannot silently stop auto-polling.
- `--budget=quota` now enforces an explicit quota-plan provider allowlist, so
  a future catalog entry for a credit-pool provider (Cursor, Kiro,
  Windsurf/Devin) can never silently widen the no-surprise spend envelope.
  Previously the exclusion relied on those providers having no catalog models.

### Changed
- The collector package now ships an `analysis_options.yaml` enabling
  `strict-casts` plus the recommended lint set (and a few load-bearing extras),
  so the documented "strict analyzer, zero warnings or infos" bar is
  machine-enforced by CI rather than left to convention.
- The desktop widget no longer groups the fleet under account-email headers just
  because different providers are signed in with different emails (the common
  case). It groups by account only when a provider is genuinely signed into more
  than one account (a real work/personal split on the same service); otherwise
  it stays one clean list. An account label now appears only to disambiguate a
  duplicated provider, consistently across the widget, `top`, and `doctor` - a
  single-account fleet shows no emails at all.
- Added a server-side secret-scan CI job (gitleaks, pinned and checksum
  verified) on every push and pull request, reusing the repository config,
  alongside the existing local scan, GitHub secret scanning, and CodeQL.
- The release workflow now creates the GitHub release as a draft, attaches a
  signed SLSA build provenance attestation to every platform archive, and only
  publishes (flipping `releases/latest`) after all build legs succeed. A tag
  whose matrix had a failing leg stays a draft instead of exposing a
  missing-asset release. All CI, CodeQL, and release workflow actions are now
  pinned to commit SHAs so a repointed tag cannot inject a compromised action
  into the artifact build path.
- `quotabot check --json` and MCP `check_provider_availability` now emit their
  own `quotabot.check.v1` schema id with an `as_of` timestamp. They previously
  claimed `quotabot.v1` while not conforming to it (no `providers` array).
  MCP `provider_with_most_headroom` gains `quotabot.headroom.v1` plus `as_of`
  the same way.
- MCP output schemas now declare the `profile`, `account_filter`, and `error`
  fields that profile-aware tools inject, plus model-entry `source` and
  `loaded`; SCHEMA.md documents `active_leases`, the single-provider answer
  shapes, `quotabot.calibration.v1`, `quotabot.catalog_audit.v1`, and other
  emitted-but-undocumented fields found by the 1.0 contract audit.

## 0.5.5 - 2026-07-01

### Added
- A silent-drift canary now validates each fresh read against the last cached
  one at the point it is persisted, and flags an implausible read as `suspect`
  instead of trusting it blindly: a window whose reset moved earlier, or usage
  that fell with no reset for a provider that only ever consumes. It is
  fail-soft (the number is still shown, only annotated), the concern rides
  through `quotabot json`, `doctor`, and MCP, and it is provider-aware, so
  xAI's legitimate Grok pool re-rating and Antigravity's max-over-models window
  are not false-flagged. The same monotonicity runs per model for providers
  that meter each model separately (Antigravity), where the single window is a
  synthetic artifact and the real drift signal lives in the per-model pools.
  This is the first use of stored history to check a
  fresh reading, closing the gap where a provider that starts reading wrong
  without failing was previously trusted, which the 1.0 promise of "reads
  correctly or fails plainly" did not otherwise enforce.
- Antigravity now reads the full per-model quota table it caches in local state
  (`antigravityUnifiedStateSync.userStatus`), so every model family it meters
  from its own pool (Gemini, Claude, GPT-OSS, and others) is captured with its
  own remaining headroom and reset. The authoritative source is the live Cloud
  Code endpoint, so the table reflects usage from every device the account runs
  on, not just this machine; the local `userStatus` cache (which adds a speed
  category and badge) is a last-known fallback, shown only when the live read is
  signed out. Pool-sharing effort and mode variants roll up to their base model. The compact window summary stays the headline: `doctor` prints a
  one-line "N models tracked, most used: ..." summary, and the full table ships
  in `quotabot json` and over MCP as `model_quotas`. Previously the adapter
  collapsed the models into a single derived window and kept only the
  most-constrained model per reset bucket, so a wide-open capable model (an
  available Claude Opus while Gemini was spent) was hidden from view and from
  routing.
- Codex quota now reads the authoritative live usage endpoint
  (`chatgpt.com/backend-api/wham/usage`, the same data the CLI's own status
  view polls), reusing the token Codex already stores, so it reflects usage
  from every device instead of only this machine's session logs. The local
  session read - which undercounts when the account is used elsewhere, by its
  own admission - is now a fallback used only when the live read is signed out
  or offline. It is a metadata read that spends no usage tokens, and the account
  is identified by the endpoint's email rather than only the plan name.
- Local-only quota reads are now labeled honestly. Cursor, Windsurf, Kiro, and
  the Codex session fallback see only this machine's usage, so they can
  undercount when the same account is used on another device; their snapshots
  now carry `per_machine: true` (shown as a dim "(this machine)" note in
  `doctor` and exposed over MCP), while the authoritative cross-device reads
  (Claude, Grok, Antigravity, Codex live) omit it.
- `quotabot verify`: mechanical honesty checks over one live read, for the 1.0
  release-candidate provider verification matrix. Classifies each provider's
  read state (live, cached, out of quota, no data, error, local, undetected),
  checks bounds, capture times, staleness labels, reset plausibility, and
  account uniqueness, validates the live snapshot against the frozen
  `quotabot.v1` contract, and names each provider's own usage surface for the
  human cross-check. `--json` emits a `quotabot.verify.v1` record; exit code is
  0 when every snapshot is reading correctly or failing with a plain reason and
  65 when any check fails. Truthful absences (a local runtime that is not
  running, a signed-out account that says so) pass; lying or silent numbers
  fail.

### Fixed
- The `quotabot.v1` schema and validator now cover the `quota_included_until`
  model field that model JSON was already emitting, closing a contract-drift
  gap.
- The desktop analytics history views (7d/90d) now find burn history stored
  under account-scoped keys. Previously any provider with a known account
  identity, which includes most signed-in providers, showed "history is still
  warming up" even when weeks of history existed.
- Local runtimes no longer form their own account groups in the desktop quota
  view: a runtime's account field is a model summary ("3 models"), not an
  identity, so headers like "3 models - 1 provider" no longer appear and
  locals group under "default and local".

### Changed
- Quota Analytics now renders inside the main dashboard under the exact same
  header, actions, and menu as the quota view: the analytics button becomes a
  back arrow, the title switches between Quota and Analytics, and the window
  is never resized or re-chromed by the switch. The separate analytics
  toolbar is gone.
- Demo mode now shows a readable fleet of five metered plans plus two local
  runtimes, and its synthetic history includes occasional spent afternoons so
  the analytics reliability, calendar, and trend cards show believable
  texture. The README screenshots and demo GIF are regenerated from it, and
  the CLI `top` frame in them is now drawn inside a real terminal window with
  a title bar and prompt.
- `quotabot top` polish pass: narrow terminals now drop whole columns in a
  stable order (forecast first, then the reset countdown) instead of clipping
  text mid-word, and the footer keymap yields whole key hints under width
  pressure; the reset column is padded so forecasts and tags align vertically;
  cached rows carry the age of the cache ("(cached 8h)"); multi-account fleets
  label duplicate-provider rows with their account and the cursor marks only
  the selected account's row; the selected provider name takes the palette
  accent; the route line drops its redundant "Use <provider>" prefix and trims
  a long reason at a word boundary with an ellipsis; a long local-runtime
  status keeps its text and yields the "[always on]" tag when the row is
  tight.
- Quota Analytics now uses the main quota view's compact gauge header, icon-only
  window controls, card radius, and tighter metric typography to reduce the
  visual jump between the two screens, and removes the decorative analytics
  glyph.

## 0.5.4 - 2026-07-01

### Changed
- The desktop startup loader now uses the branded green quota-gauge animation
  instead of the stock blue spinner.
- The Quota Analytics screen now shares the main dashboard chrome and typography
  scale more closely, reducing the visual jump between screens.

### Fixed
- Antigravity reporting now reads the newer `Antigravity IDE` local status
  store, prefers the current account over legacy app data, and preserves current
  plan/model labels when falling back to cached quota windows.

## 0.5.3 - 2026-07-01

### Added
- The cloud model catalog now includes Claude Fable 5 and Claude Sonnet 5 from
  Anthropic's July 2026 model docs. Fable 5 carries a temporary
  `quota_included_until` cutoff so `--budget=quota` stops treating it as
  quota-backed after its documented included weekly-usage window.

## 0.5.2 - 2026-07-01

### Added
- `quotabot stats` now accepts explicit tier-fit inputs such as
  `--tier-plan=Lite:50:10,Current:100:20 --current-price=20`. The JSON output
  includes `tier_fit` with observed breach probability, recommended explicit
  tier, and optional monthly delta, without inferring provider prices or caps.
- The desktop widget header now shows a compact "Next" route signal using the
  same burn-aware `suggestRoute` provenance as the CLI/MCP path: current free
  headroom, burn-discounted headroom when material, and confidence. Single
  account emails remain hidden in the main view.
- Reset-aware best-time hints now pick the nearest strong weekday/hour slot
  that starts before the active quota reset, using only existing local history.
  `quotabot stats`, `quotabot report`, report JSON, and the desktop analytics
  card expose the hint when enough timing evidence exists.
- Best-time analytics now use a conservative wrapped weekday/hour smoother when
  neighboring history supports it. Reports, stats JSON, and desktop analytics
  keep the raw sampled mean and sample count, then add the smoothed score and
  support counts so a single isolated quiet hour does not dominate best-time
  recommendations.
- Analytics now compute current sampled-day usable/spent streaks from the
  existing compact hourly history buckets. `quotabot stats`, `quotabot report`,
  and `quotabot.report.v1` surface the streaks without adding provider calls or
  storing raw long-term samples.
- `quotabot suggest --local-first`, MCP `local_first`, and loopback HTTP
  `GET /suggest?local_first=true` now prefer an available local runtime before
  subscription quota for cost-sensitive dispatch. Routing JSON includes
  `routing_policy` so callers can verify `balanced` versus `local_first`
  behavior.
- Provider suggestions now accept explicit caller-supplied cost penalties:
  `quotabot suggest --cost-penalty=codex:2`, MCP `cost_penalties`, and loopback
  HTTP `GET /suggest?cost_penalty=codex:2`. The default cost weight is zero
  unless a caller supplies penalties, and quotabot never infers prices or enables
  paid API routes from this signal.
- `quotabot models` and profiled `quotabot suggest` now accept `--budget=local`
  or `--budget=quota`, with matching MCP `budget` arguments on `list_models`
  and `suggest_model`. `local` is a hard local-runtime cap; `quota` allows local
  runtimes plus measured built-in quota plans and excludes self-reported manual
  quotas so no-surprise routing stays explicit.
- Profiled `quotabot suggest --use-expiring-quota` and MCP
  `suggest_model` with `use_expiring_quota: true` can now let a qualifying
  measured quota-backed model outrank local capacity when local analytics project
  at least 35 percent of included quota would expire unused within 24 hours.
- Burn history is now account-scoped when a provider exposes a specific account.
  Routing, reports, projected-waste alerts, MCP decisions, loopback HTTP
  suggestions, and the desktop widget use the matching account's local history;
  legacy provider-only history is used only when the current snapshot is not
  ambiguous. Low-quota and projected-waste alert payloads now also include the
  account and can route from one spent account to a healthier sibling account on
  the same provider.
- Model registry entries now expose local runtime readiness as `local_readiness`
  (`loaded` or `cold`), and concrete model suggestions prefer loaded local
  models over installed-but-cold local models when both meet the requested
  profile. MCP model schemas now advertise local model size, loaded VRAM, and
  quantization fields, and local model recommendation reasons include available
  VRAM/context/size evidence without making model calls.
- LiteLLM routed-request metrics now record the selected spend class, and the
  desktop analytics view summarizes local, quota-plan, paid-API, and legacy
  unknown records separately.
- Desktop profiles now include a high-contrast Hacker theme, preserving the
  existing System, Light, and Dark choices while giving the widget a green
  terminal-style palette that still runs through Flutter's theme system.
- Stats and weekly quota-health reports now include a compact contribution
  calendar derived from existing hourly history buckets, showing light,
  moderate, heavy, mixed, and spent sampled days without adding any new provider
  reads.
- Stats, reports, JSON, and the desktop heatmap now surface best sampled
  weekday/hour windows from the same local history buckets, including sample
  counts so sparse evidence stays visible.
- A no-surprise-cost contract test now scans runtime sources for direct paid
  model, chat, image, and content-generation endpoints. Catalog auditing remains
  limited to provider model-list endpoints, so xAI image APIs and other
  request-metered inference surfaces cannot be added quietly.
- The LiteLLM router now defaults to no-surprise-billing guardrails. Candidates
  marked `spend: paid_api` are skipped unless `allow_paid_api: true` is set,
  `spend: quota_plan` is reserved for included quota plans with explicit
  overages-disabled proof, pinned agent deployments obey the same spend policy,
  and managed logical models fail closed when no safe route exists.
- The desktop Quota Analytics Now view now surfaces optional LiteLLM
  routed-request metrics from the default `~/.quotabot/litellm-metrics.jsonl`
  file, including served requests, routed requests, tokens, tracked cost, top
  served models, and last request age.
- `quotabot watch --waste-threshold=N` now raises opt-in `projected_waste`
  alerts when current burn pace shows paid quota is likely to expire unused at
  reset. The additive `quotabot.alert.v1` fields include `kind`,
  `projected_waste_percent`, and `burn_percent_per_hour`.
- `quotabot report` now prints a weekly quota-health markdown export, with
  structured `quotabot.report.v1` output behind `--json`.
- Manual quota entries can now be added with `quotabot manual set`, listed with
  `quotabot manual list`, and removed with `quotabot manual remove`. They are
  stored locally, appear in normal quota views and JSON as `source: "manual"`,
  and are excluded from measured analytics history.
- Quota-reading CLI commands now accept `--exclude=A,B` after profile filtering
  to ignore specific providers for one run without editing profiles, including
  `status`, `doctor`, `json`, `check`, `top`, `watch`, `stats`, `report`,
  `calibration`, `models`, and `suggest`.
- MCP read/routing/reservation/model tools now accept an `exclude` provider-id
  list, giving agents the same one-request provider avoidance available from the
  CLI.
- The loopback HTTP `GET /suggest` endpoint now accepts `?exclude=codex,grok`
  and returns a JSON 400 error for malformed provider ids.

### Security
- GitHub security automation now includes Dependabot update schedules for
  GitHub Actions, Dart packages, and the TypeScript MCP client snippet package,
  plus CodeQL analysis for the repository's Python and TypeScript surfaces.
- LiteLLM quota-plan routes now require `overages_disabled: true` or
  `overages: disabled`; ambiguous quota-plan labels fail closed instead of
  being treated as safe.

### Fixed
- Quota windows whose reset timestamp is at or before the current time now use
  one effective fresh-window calculation across routing, `doctor`, `top`, and
  Kiro out-of-quota messaging. A stale local snapshot that still says 100% used
  after reset no longer makes the CLI display disagree with `suggest`.
- The desktop dashboard no longer shows a single account email in the main
  provider card view. Account labels remain available only when a provider has
  multiple account snapshots and the user has opted to show account names.
- CI now pins the macOS runner to `macos-15`, avoiding the current
  `macos-latest` migration warning while keeping the desktop package build on a
  verified image.
- CI now uses `actions/setup-python@v6`, removing the Node 20 runtime
  deprecation warning while keeping Python pinned to 3.13 for coverage and
  LiteLLM proxy integration tests.
- Grok usage now labels the shared paid-plan pool as a weekly window, matching
  the current Grok Usage tab semantics where Imagine, Chat, and Build are
  category breakdowns inside one shared allowance.
- The desktop widget can now hide one account for a multi-account provider
  without hiding every account for that provider.
- Antigravity setup guidance no longer says persistent login requires custom
  Google OAuth client environment variables.

## 0.5.1 - 2026-06-30

### Security
- Completed a repository-wide adversarial security pass and fixed every
  candidate it found. Cache-only routing now accepts only canonical snapshot
  filenames with non-future timestamps, local cache directories are
  owner-restricted, Windows SQLite loading no longer trusts `WINDIR`, Windows
  ACL grants use the authenticated current-user SID, the LiteLLM router refuses
  HTTP redirects from the loopback quotabot endpoint, LiteLLM agent rules only
  trust key alias or user_id identity, LiteLLM metrics writes are contained
  under `~/.quotabot`, and CI constrains `GITHUB_TOKEN` to read-only contents.

### Changed
- Provider routing now applies a modest use-it-or-lose-it boost when measured
  burn and a near reset show included quota would otherwise expire unused. The
  signal skips local runtimes, manual quota, stale reads, and ambiguous
  multi-account provider-level burn.
- Routing suggestions now expose additive `runway_hours` provenance for metered
  subscriptions, making `routing_score = runway_hours * confidence` auditable
  before later optimizer weights are added.
- Best-time-to-run windows now carry beta-binomial usable-rate shrinkage and a
  reliability-weighted `scheduling_score`. A sparse quiet hour with spent
  samples no longer outranks a slightly lower-free window that is consistently
  usable.
- Provider analytics now apply conservative beta-binomial shrinkage to
  reliability rates before rendering stats, reports, and desktop analytics.
  Thin provider/account histories are pulled toward the current fleet usable
  rate, while mature histories remain close to their direct observed rate.
- Recent burn estimates used by routing now apply conservative empirical-Bayes
  shrinkage at the cache boundary. Thin provider/account histories are pulled
  toward the current fleet burn mean, while mature histories stay close to their
  direct measured slope.
- Provider suggestions now rank metered subscriptions by a
  confidence-weighted `routing_score` based on risk-adjusted runway, while
  keeping local runtimes governed by the explicit fallback and local-first
  policies. The score is included additively in suggestion JSON and MCP output.
- Collector SQLite reads now use `sqlite3` 3.x's hook-managed bundled native
  library and the current `Database.close()` API. The obsolete manual
  `open.dart` override path was removed, and CLI subprocess tests now avoid
  rebundling a locked `sqlite3.dll` during Windows test runs.
- CLI release packaging now uses `dart build cli` bundle archives so the
  `sqlite3` native library ships with the installed executable on every
  platform.
- macOS/Linux desktop package verification now includes the required tracked
  Flutter desktop scaffold files and Linux tray indicator development package,
  so native CI package builds exercise the same release bundles users build.
- The 1.0 roadmap final cut is now checked: every roadmap item is marked
  complete, the Windows local gate is green, and GitHub Actions passed the full
  suite plus macOS/Linux desktop package builds on native runners.
- Windows setup now removes legacy `quotabot.ps1`, `quotabot.cmd`, and
  `quotabot.bat` shims from the install directory before copying
  `quotabot.exe`, so stale source-launcher shims cannot shadow the release CLI.
- CI now verifies macOS and Linux desktop release bundle packaging on native
  runners. `tools/package-macos.sh` and `tools/package-linux.sh` build and
  validate the platform bundles, with optional local archives for release work.
- Owner-only local file hardening is now shared across token storage and routing
  lease metadata. Lease directories, lock files, and atomic write files are
  restricted with the same best-effort permissions used for OAuth tokens.
- Parser boundaries now reject non-finite numeric values and clamp direct
  provider percentages to 0..100 before they can reach routing or UI code.
- CI now runs the full suite on Linux, macOS, and Windows (a matrix of
  ubuntu-latest, macos-latest, and windows-latest), so the cross-platform paths
  are exercised on a real host of every claimed OS instead of assumed. The job
  uses bash on every runner (Git Bash on Windows) for consistent multi-line
  steps, and Python is pinned to 3.13 for the coverage gate and current
  `litellm[proxy]` integration tests.

### Added
- The README now has a reproducible animated demo GIF generated from Flutter
  demo screenshot mode. `tools/generate_readme_demo.py` captures the expanded
  widget, compact strip, 90-day analytics view, and demo `top` frame, refreshes
  the static screenshot PNGs, and assembles `docs/quotabot-demo.gif`.
- `quotabot.v1` is now frozen as an additive JSON Schema 2020-12 contract with a
  focused validator and tests. Built-in providers are also listed in a
  compile-time adapter registry, and every adapter now owns a required sanitized
  provider-shape fixture.
- MCP routing tools now accept exact `account` filters in addition to named
  `profile` filters, so routers can query one provider account without creating
  a profile. MCP also exposes `quotas://alerts` and standard
  `resources/subscribe` support: the subscription loop runs the existing
  edge-triggered alert engine and sends `notifications/resources/updated` when a
  provider crosses amber or red.
- MCP routing now has local concurrency leases and a cache-only decision path.
  `reserve_provider` and `release_provider` let parallel routers reserve a
  cloud provider/account locally before dispatch, and active leases reduce later
  `effective_headroom_percent` through `lease_discount_percent`. `decide_now`
  reads only the in-memory or disk last-known snapshot and reports source, age,
  and staleness so per-request routers can make a cheap decision without forcing
  live collection.
- Python and TypeScript MCP client snippets now cover quotabot over both stdio
  and Streamable HTTP. The snippets pin Python consumers to the stable MCP SDK
  v1 line, use the current TypeScript SDK transport imports, keep bearer tokens
  in headers only, print a compact routing decision, and are smoke-tested in CI
  with Python compilation plus strict TypeScript typechecking against the MCP
  TypeScript SDK.
- The MCP server now supports opt-in Streamable HTTP alongside stdio:
  `dart run bin/mcp_server.dart --http` serves the same nine tools and
  `quotas://current`/`quotas://alerts` resources on a loopback-only `/mcp` endpoint with
  DNS-rebinding host/origin checks, batch JSON-RPC rejection, optional bearer
  token auth, and integration tests through the package's Streamable HTTP client.
- A model-catalog audit tool now diffs the committed cloud catalog against
  provider-owned model-list endpoints. `dart run bin/catalog_audit.dart --json`
  emits `quotabot.catalog_audit.v1` with per-provider endpoint ids,
  `missing_from_catalog`, and `catalog_only` sets for OpenAI/Codex,
  Anthropic/Claude, xAI/Grok, and Gemini/Antigravity. It follows provider
  pagination tokens, skips missing API keys without failing by default, redacts
  query-string secrets, filters obvious non-language modalities, and leaves
  context/tools/vision/reasoning/tier fields curated.
- The LiteLLM router is now covered by a real proxy integration test. CI
  installs `litellm[proxy]`, launches a LiteLLM proxy on loopback with the
  actual quotabot `async_pre_call_hook`, serves a fake quotabot `/suggest`
  endpoint and a fake OpenAI-compatible backend, and verifies that a logical
  model is rewritten to the provider with budget. The test is token-free,
  external-network-free, and catches current LiteLLM loader behavior.
- Deterministic property/fuzz tests now cover the untrusted JSON, protobuf,
  gRPC-web, embedded-token, and local-runtime parser boundaries. Sanitized
  provider-shape fixtures for Codex, Claude, Antigravity, Cursor, Windsurf/Devin
  Desktop, Kiro, Grok, LM Studio, and Ollama are loaded from disk as integration
  fixtures.
- CLI simulation mode for deterministic tests: `--mock-provider NAME --state
  STATE` now returns a single synthetic provider snapshot without adapter calls,
  history reads, or burn-history influence. Supported states are `healthy`,
  `low`, `exhausted`, `blocked`, `signed-out`, and `stale`, with process-level
  tests covering JSON snapshots, `check`, `suggest`, and usage errors.
- The desktop app now has full profile controls: create, edit, delete, select,
  provider/account filters, routing policy, theme, and profile-scoped hidden
  providers plus sort. The widget, analytics, notifications, and alert webhooks
  all follow the active profile.
- MCP quota, routing, availability, and model tools now accept optional
  `profile`, applying the same local named profile filters as the CLI while
  preserving the unfiltered `quotas://current` resource.
- CLI quota reads now accept `--profile=NAME`, applying local named profile
  filters before status, JSON snapshots, suggestions, models, checks, stats,
  watch alerts, or top render.
- Named profile foundations now exist in the collector: `quotabot.profile.v1`
  JSON storage, safe profile names, provider/account filters, routing policy
  metadata, and an implicit zero-config default profile.
- Windsurf/Devin Desktop now reads daily and weekly Cascade quota shapes from
  local SQLite state, carries reset timestamps, surfaces account and plan labels
  when present, and no longer invents a 0% quota from undecodable raw blobs.
- Cursor now treats the current included-usage pool as a monthly quota window,
  reads string or blob SQLite state rows, and surfaces account and plan labels
  when local state provides them.
- Multi-account cache fallback now uses a shared tested active-account rule: a
  cached account is shown only while that account is still present in the
  provider's current local account index.
- The desktop widget now groups distinct account identities in the expanded
  view, scopes expansion state by provider/account, automatically disambiguates
  duplicate-provider cards, and keeps provider visibility menu rows unique when
  several accounts exist for the same provider.
- Antigravity now attempts a live read for every discovered active account from
  its cross-platform profile scan, merging duplicate profile records and keeping
  per-account cache fallback limited to accounts still present locally.
- Grok now reads every account present in `~/.grok/auth.json`, tries an
  account-scoped quotabot grant for each one, and caches successful reads per
  account so switching accounts does not overwrite the previous account's
  last-known-good quota.
- Antigravity OAuth login now resolves the signed-in Google email from userinfo
  after token exchange and stores the grant in the matching account-scoped slot
  as well as the provider-default slot. Userinfo failures fail closed and keep
  the default grant path.
- Codex adapter edge-case tests now cover missing session directories, rollout
  files with no `rate_limits`, stale snapshots whose file mtime is fresh, and
  multi-bucket scans that must keep only the newest snapshot per limit bucket.
- OAuth grants can now be stored in independent account-scoped slots as well as
  the existing provider-default slot. The auth filenames contain only a provider
  id plus a hash of the account id, never the raw email, and Grok/Antigravity now
  prefer the account-scoped grant for the detected account before falling back to
  the default grant or host-app token. This is foundation work for the Phase 2
  multi-account edge cases; current zero-config behavior is unchanged.
- `quotabot top` is now fully interactive: navigate the fleet with `j`/`k` or the
  arrow keys, hide a provider for the session with `x` (`h`) and bring them all
  back with `u`, and copy the recommended route to your clipboard with `c` (via
  an OSC 52 terminal escape, so it needs no clipboard dependency). The selected
  row shows a cursor and the footer shows the hidden count and a copy
  confirmation. The keyboard-navigation, hide, clipboard, and selection logic are
  pure, tested functions.
- Stable, documented CLI exit codes a shell or agent can branch on: `0` success,
  `64` usage error (bad argument or unknown provider), and `69` unavailable
  (the named provider for `check`, or the whole fleet for a piped `top`, has no
  usable quota now). For example `quotabot check claude || quotabot suggest`.
- New `quotabot watch` command: polls quota on the adaptive cadence and raises a
  low-quota alert the first time a provider's binding window crosses into red
  (spent or nearly so), naming where to route next ("Claude 5h at 8% free -
  route next to Grok (74% free)"). `--webhook URL` POSTs each alert as
  `quotabot.alert.v1` JSON so the signal can reach a tray toast, a shell, or
  chat; the host must be loopback unless `--allow-external`, so a stray or stale
  URL cannot send even quota metadata off the machine. `--json` emits alerts as
  JSON lines, `--once` runs a single pass (cron-friendly), and `--interval=N`
  pins the poll rate. The decision is a pure, edge-triggered function
  (`computeAlerts`) that fires once per crossing and re-arms only after recovery,
  so a steady spent window never spams; payloads are quota metadata only, never
  prompts, code, or content. The desktop widget raises the same alerts on the
  same engine, and can POST to a webhook configured from its menu ("Alert
  webhook"), loopback-only unless an external host is explicitly allowed.
- The desktop widget now shows the same forward-looking forecast as `quotabot
  top`, on each provider's binding window, in plain language at a glance: a
  runway estimate ("about an hour of usage left") when a window is visibly
  draining, or a plain warning ("likely to run out before it resets") once the
  burn and its history make a strand material. It appears only when there is a
  real burn signal, so a steady fleet shows nothing invented. The decision is one
  shared pure function (`classifyForecast`) used by both the CLI and the widget,
  so the two never drift; each only words it for its own surface. The burn
  estimate now carries its standard error (`Insights.burnSePerHour`) so the
  widget can state a calibrated strand probability rather than a point estimate.
- `quotabot top` is now sortable. Press `s` to cycle the order live (default,
  headroom, burn, strand risk, soonest reset) or start in one with `--sort=NAME`
  (also `QUOTABOT_SORT`); the active mode shows in the footer. The reorder is a
  pure, tested function (`sortProvidersForTop`) that is stable - providers a sort
  cannot rank (no burn history yet, or a local under a cloud-only metric) keep
  their order and sink below the ranked ones, so a cold fleet never reshuffles
  into nonsense. A piped `top` honors `--sort` and still prints one plain frame.

### Changed
- The desktop widget and the analytics screen now draw text from one shared size
  scale (`app/lib/typography.dart`), so the same kind of text is the same size on
  both screens (the few half-point mismatches between the views are gone).

### Added
- `quotabot top` surfaces the forward-looking forecast on each provider's binding
  window: a strand probability (the chance the window is spent before it resets,
  from the same first-passage model `suggest` uses) when burn history makes it
  material, otherwise a plain time-to-empty. The note is colored by urgency and
  only appears when there is a real burn signal - no history, no invented forecast.
  The meter column yields width for it only when a forecast is present, so a steady
  fleet keeps full-width bars.
- `quotabot top` now refreshes on the same adaptive cadence as the desktop app:
  it polls fast when a window is near its cap or a reset is imminent (down to 30s),
  and relaxes to hours when the whole fleet is healthy and resets are far off. The
  cadence is the shared `nextRefreshSeconds` used by the app, so both views agree.
  `--interval=<secs>` still pins a fixed rate, and `r` refreshes on demand. The
  footer shows an "updated Ns ago" indicator so a slow poll is never mistaken for
  a stall.
- `quotabot top` shows each local runtime's detail lines (VRAM, context, models
  installed, disk) under its headline, matching the desktop app instead of a single
  terse status line.
- Truecolor detection for the live view without `COLORTERM`: Windows Terminal
  (`WT_SESSION`) and known truecolor terminals (`TERM_PROGRAM` of vscode, iTerm,
  WezTerm, Ghostty, Hyper, Tabby, Rio, Warp) now render the 24-bit gradient meters.
  `--truecolor` forces it on for any terminal that supports it but is not detected.
- suggest-a-model: `quotabot suggest --task=hard` (or any capability flag) and the
  MCP `suggest_model` tool recommend one concrete model - the cheapest that meets
  the profile and has budget, local-first, escalating to a heavier or paid tier
  only when the requirements force it. Same filters as `models`; quotabot still
  never reads the task. Shapes: `quotabot.suggest_model.v1`.
- Capability-aware model filtering. `quotabot models` and the MCP `list_models`
  tool take a coarse `--task` profile (`simple|standard|hard`) plus explicit
  filters (`--min-context`, `--require-tools`/`--require-vision`/
  `--require-reasoning`, `--tier-floor`/`--tier-ceiling`), returning only the
  models that meet the stated need, most routable first. Each model carries the
  provider's own tier (light/standard/flagship). quotabot never reads the task: the
  caller supplies the profile, and tiers are objective facts, not a quality ranking.
- Color palettes for `quotabot top`: `--theme=<name>` (or `QUOTABOT_THEME`) selects
  `default`, `green` (phosphor CRT), `dark`, `light`, or `synthwave`, and a custom
  palette is a one-liner: `--theme=custom:HEALTHY-TIGHT-LOW-SPENT[-ACCENT]` of hex
  colors. Palettes drive the truecolor gradient meters and accent; 256/16-color
  terminals keep the standard named headroom colors, so a custom palette never
  renders unreadably. A malformed spec falls back to the default.
- A README screenshot of `quotabot top`, the live terminal dashboard, rendered
  from demo data. The collector now has a demo mode (`QUOTABOT_DEMO=1`) so the CLI
  and MCP can show a synthetic fleet without touching any account or history.

### Changed
- The app uses tabular (fixed-width) figures everywhere via the theme, so digits
  line up and the main quota view and the analytics screen render numbers
  consistently.
- The Quota Analytics screen now uses the same rounded-corner card as the main
  quota view, so the window corners are consistent between the two. Screenshots
  regenerated.

## 0.4.0 - 2026-06-28

### Added
- `quotabot calibration`: grades quotabot's own strand predictions against your
  recorded history by replaying the predictor over the hourly buckets it already
  keeps, and reports how often its calls come true as a calibration percentage, a
  Brier score, and a reliability diagram (per provider and overall). No new
  storage and no provider calls. It is honest by construction: a prediction is
  only graded once its horizon has fully elapsed, and it says plainly when there
  is not enough resolved history yet. A `quotabot.calibration.v1` JSON shape too.
- `quotabot top` gains gradient meters: on a truecolor terminal each bar fills
  with a smooth green-to-red gradient that deepens toward exhaustion, with
  color-depth auto-detected (truecolor / 256 / 16 / none) and a clean fall back to
  the single-color bar, plain text, NO_COLOR, and narrow terminals.
- Model registry: `quotabot models` (and the MCP `list_models` tool) list every
  model you can route to right now across cloud providers and local runtimes, each
  tagged with the live budget that gates it (headroom percent, binding window,
  reset) and capability hints (context window, tools, vision, reasoning), most
  routable first. Local-runtime models are read live from the runtime; cloud
  models come from a committed, stamped capability catalog that a refresh tool
  regenerates from each provider's own model endpoint (so it never goes stale by
  hand). The normalized snapshot now carries a provider's `models`, and the
  registry has its own `quotabot.models.v1` shape shared by the CLI and MCP.
- Risk-aware, self-explaining routing. `suggest` (CLI, the MCP `suggest_provider`
  tool, and the local `/suggest`) now estimates each provider's burn-rate
  uncertainty (the standard error of the fitted slope) and exposes, per candidate,
  `burn_se_percent_per_hour`, a first-passage `strand_probability` (the chance the
  binding window is spent before it resets), and a `confidence` (freshness times
  burn-sample adequacy). The payload also carries `as_of` and `risk_z` provenance.
  A new `--risk=Z` flag opts into risk-adjusted ranking: at the default `Z=0` the
  result is identical to before (mean headroom), and higher `Z` discounts
  providers whose burn is uncertain, so a cap being drawn down erratically is
  preferred less than its average headroom suggests. The CLI `suggest` view shows
  the confidence and a strand warning per candidate.

## 0.3.0 - 2026-06-27

### Added
- Lemonade Server now has its own branded lemon logo in the app instead of the
  generic placeholder dot, so every supported provider shows a real mark. The
  provider-to-logo map is pinned by a test, so a newly supported provider that
  ships without a logo is caught. The README screenshots are regenerated from
  demo data so the lemon shows.
- Programmatic screenshot export (`QUOTABOT_SHOTS=1`): the app loads demo data,
  captures the widget and analytics views to transparent PNGs via the real widget
  tree (Flutter's own RepaintBoundary, no OS screen grab), and exits. This keeps
  the README images deterministic and faithful to regenerate.
- `quotabot top`: a live, htop-style dashboard for the terminal. One bar per
  rolling window for every provider, colored on the headroom scale with live
  reset countdowns, local runtimes as always-on fallbacks, a header pool gauge,
  and a route line naming where to send the next request. It redraws in place on
  the alternate screen (wrapped in synchronized-output to avoid tearing),
  repaints countdowns every second, re-collects every `--interval` seconds
  (default 10, minimum 2), and takes `q`/Ctrl-C to quit and `r` to refresh now.
  Honors the binding-window collapse, and degrades to a single plain frame when
  piped or on a dumb terminal. The frame renderer is a pure, fully tested
  function; the ANSI styling is shared with the one-shot CLI output.
- MCP 2025-11-25 depth: every tool now advertises a JSON output schema and returns
  structured content (`structuredContent` alongside the back-compat text block),
  plus read-only/idempotent tool annotations so clients can validate results and
  see that the tools never mutate state. Tool shapes, schemas, and wiring moved
  into a tested `lib/mcp.dart` (the server binary is now a thin shell), covered by
  an in-memory client/server round-trip that exercises the real schema validation.
- System tray for the desktop app: a tray icon with a context menu (show, refresh,
  quota analytics, quit). The window now closes to the tray instead of quitting,
  so quotabot can sit quietly in the background; Quit lives in the tray menu.
- One-command from-source setup: `tools/setup.ps1` (Windows) and `tools/setup.sh`
  (macOS/Linux) build and install the CLI and the desktop app, create a shortcut,
  and finish with `quotabot doctor`. AGENTS.md documents it so an AI agent pointed
  at the repo can set everything up unattended. `tools/create-shortcut.ps1`
  (re)creates the Windows Desktop shortcut on its own.
- Routing suggestions now carry a versioned `schema` (`quotabot.suggest.v1`) and a
  guaranteed non-null `fallback` (a running local runtime, the soonest-resetting
  subscription to wait for, or a passthrough to the requested model), so a caller
  that skips the pick or gets no recommendation always has an actionable next step.

### Changed
- Routing (`quotabot suggest`, the MCP `suggest_provider` tool, and the local
  `/suggest` endpoint) now ranks on burn-aware effective headroom: each
  provider's remaining quota is discounted by its recent burn rate over a
  one-hour planning horizon, so a cap being drawn down fast is preferred less
  than its instantaneous headroom suggests, and a raw-comfortable provider can
  correctly fall back to a local runtime once burn is accounted for.
  Availability still reflects present headroom. The suggestion JSON gains
  `effective_headroom_percent` per candidate, plus `burn_percent_per_hour` when
  local history is available.
- Prebuilt CLI binaries cover macOS (Apple Silicon), Linux x64/arm64, and Windows.
  GitHub retired the Intel macOS runner, so Intel Macs build from source
  (`tools/setup.sh`); the installer prints that instead of failing on a missing
  asset.

## 0.2.0 - 2026-06-27

### Added
- Cross-platform release pipeline: pushing a `v*` tag builds the CLI asset
  natively on Linux (x64/arm64), macOS (x64/arm64), and Windows, each with a
  `.sha256` sidecar, so the one-line installers pull a real checksummed binary on
  every OS.
- Quota Analytics: a range-switched view (Now / 7d / 90d) in the same window,
  opened from the header. Now shows ranked headroom with resets and a
  consumption-share donut; 7d/90d recompute from history for the free-%
  distribution, reliability and per-day trend, and a best-time-to-run
  weekday-by-hour heatmap. Carries one math-derived glyph (the only emoji in the
  app), chosen by the fleet's own numbers.
- Antigravity live quota via the Antigravity OAuth client plus the onboarding
  step, so paid accounts read real model quota instead of 403. `quotabot login
  antigravity` now works with no Google Cloud setup and pins a chosen account.
- Full-featured CLI: `status`, `check <provider>`, `json`, `help`, and `version`
  alongside `suggest`/`stats`/`login`/`logout`, with `--json` on every read
  command, color that honors NO_COLOR/CLICOLOR/TTY, and a progress spinner.
- Lemonade Server adapter (OpenAI-compatible local runtime, port 8000, honors
  `LEMONADE_HOST`).
- Demo mode (`QUOTABOT_DEMO=1`) that renders synthetic, account-free data for
  previews and screenshots, plus widget and analytics screenshots in the README.
- Agent and reference docs: `AGENTS.md` (the routing contract), `docs/USAGE.md`,
  `docs/BUILDING.md`, and `docs/PROVIDER_CLIS.md` (each provider's own usage
  command, with a last-updated stamp).
- CLI release asset packaging helpers: `tools/package-cli.ps1` and
  `tools/package-cli.sh`, each writing the installer asset plus a `.sha256`
  sidecar under `release/`.
- Forward-looking pace analytics: burn rate, runway, pace-vs-reset, and projected
  waste, surfaced in `quotabot stats` and the in-app insights panel.
- Cross-provider meta-analytics: most/least used, and a "barely used, a lower tier
  may be enough" flag once a provider has a week-plus of history.
- Hour-by-weekday headroom heatmap in the expanded insights panel (a "best time to
  run" map), plus day-of-week and hour-of-day profiles.
- In-app Setup and help panel listing each provider's status with inline Connect
  (Grok/Antigravity) or setup tips, and a right-click card menu (set up / hide).
- Routing-aware low-quota alerts: the notification names where to route next.
- Versioned `quotabot.v1` schema on JSON outputs for agent consumers.
- Richer local-runtime detail: loaded model size, quantization, VRAM, context, and
  disk usage.
- New gauge-style app icon matching the in-app mark.
- LM Studio support, and a rethink of how local runtimes are shown. Local
  runtimes (Ollama, LM Studio) have no quota, so they no longer render a usage
  bar. Their card reports installed model count, which model is loaded, and an
  in-use indicator, and they sort below the cloud quota services. Real provider
  icons replace the placeholder dot (a llama for Ollama, a branded hexagon for
  LM Studio). Other OpenAI-compatible runtimes can be added with the shared
  `localRuntimeQuota` helper.
- Historical analytics: headroom is folded into compact hourly buckets retained
  for 90 days. Derives mean and spread, p10/p50/p90 from a histogram,
  reliability, a least-squares trend (percent per day with an R-squared
  confidence), and a by-hour tightness profile. Surfaced as `quotabot stats`
  (human and `--json`) and an expandable in-app insights panel with a sparkline.
- Codex multi-bucket aggregation so usage on one model is not hidden by a fresh
  bucket on another (see Fixed for the user-visible effect).

### Changed
- The desktop binary now uses the public `quotabot` name.
- Default provider order leads with the most widely used (Claude, then Codex).
- Header controls reordered to refresh, analytics, collapse, menu, help, close,
  with a clearer bar-chart analytics icon and tooltips.
- README tightened from roughly 390 to 150 lines, with the widget walkthrough,
  analytics, CLI reference, MCP, and build detail moved into linked docs.
- Cache, history, and analytics writes are atomic (temp file then rename).
- Dev tooling refreshed: lints 6.x, CI enforces 85 percent line coverage, and
  `actions/checkout` is on v5.

### Security
- Token and cache provider names are constrained or sanitized before they become
  local filenames.
- The LiteLLM router only accepts loopback `quotabot_url` values and clamps
  policy TTL/threshold values to bounded ranges.
- Installers validate `QUOTABOT_REPO`, reject malformed checksum sidecars, and
  verify Windows downloads before replacing an existing installed executable.
- Token files are created owner-only before the secret is written, and the auth
  directory is locked down, closing a brief world-readable window on POSIX.
- The local HTTP server returns generic error bodies and throttles the outbound
  provider calls behind a short cache.

### Fixed
- Antigravity now refreshes the Gemini/Antigravity access token from the stored
  refresh token instead of reusing the expired one, so the signed-in account no
  longer drops to "no live data" after about an hour. When the per-model quota
  endpoint returns nothing it now says so honestly instead of mislabeling a paid
  account as free tier.
- The Antigravity adapter tolerates a network error in the quotabot-grant path
  (falling back to the CLI/IDE token instead of hard-failing), a non-string tier
  id during onboarding, and no longer assigns a stringified user object as the
  account.
- Google and xAI token responses are decoded inside a guard, so a malformed 200
  can never surface token bytes in an error string.
- The LiteLLM router no longer lets a local fallback preempt a metered provider
  that still has budget.

## Earlier in this cycle

### Added
- Routing recommendation engine (`suggestRoute`): prefers the freest live
  subscription above a comfort threshold and falls back to a local runtime when
  every subscription is low. Surfaced as `quotabot suggest` (human and `--json`),
  the `suggest_provider` MCP tool, and `GET /suggest` on the local HTTP server.
- Ollama adapter: detects a local daemon and reports it as an always-available
  local fallback (`kind: local`); hidden when the daemon is not running.
- LiteLLM proxy plugin (`integrations/litellm/`): a quota-aware pre-call hook
  that routes each request to a deployment with budget, with per-agent steering,
  a local fallback, a usage-metrics logger, and fail-soft behavior. Runs on
  Windows, macOS, and Linux.
- `docs/SETUP.md`: a step-by-step getting started guide.
- `doctor` now prints a next step for each provider (cached to login, no data to
  open the app) and a closing routing suggestion.
- README disclaimer covering trademarks, no-affiliation, and that the user is
  responsible for complying with each provider's Terms of Service.

### Changed
- Usage bars read "X% free" instead of an unlabeled "X%".
- The header timestamp shows an absolute clock time ("as of 8:38 AM"), adding a
  date only once the snapshot is no longer from today.
- `ProviderQuota` gained a `kind` field (`subscription` or `local`).
- Repo layout tidied: contributor docs moved under `docs/dev/`, the dev helper
  moved to `tools/local-setup.ps1`, and internal journals plus build artifacts
  are git-ignored.

### Fixed
- Codex now aggregates the latest snapshot of each model limit bucket across
  recent sessions and shows the binding (most-used) window. Previously it read
  only the newest session, so usage on a different model bucket was invisible
  (a fresh model's 0% masked real weekly usage, reading as a false "100% free").
  Buckets past their reset are treated as fresh when choosing the binding one.
- Codex snapshots carry their real on-disk capture time and are marked stale
  past the window age, so an idle Codex no longer reads as a fresh "100% free".
- The Antigravity last-known-good fallback loads the per-account cache file it
  actually writes (the previous path was never created, so the fallback was
  dead code).
- Headroom selection prefers live data over a fuller but stale cache, and
  excludes local runtimes from winning on their unlimited headroom.
- Windsurf no longer emits duplicate `daily`/`weekly` windows from snake_case
  and camelCase keys.
- History files are size-bounded instead of growing without limit.
- The Grok device-login flow honors the `slow_down` backoff.
- Token files are restricted to the current user on Windows (icacls), matching
  the POSIX `chmod 600`.
- Hardcoded Flutter paths removed from the Windows helper scripts; they now
  discover Flutter on PATH so they work on any machine.
