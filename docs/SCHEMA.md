# Schema contracts

quotabot's machine-readable quota snapshot is `quotabot.v1`. The frozen contract
lives in `collector/lib/schema_contracts.dart` as a JSON Schema 2020-12 document
plus a focused validator used by tests.

The Omarchy bar widget writes a separate redacted display file,
`quotabot.omarchy.v1`, documented in
[integrations/omarchy/README.md](../integrations/omarchy/README.md).
That file is not a snapshot, a suggestion, or an MCP response.

Version 0.13.0 extends `doctor --json` provider rows with `failure_category`
(`none`, `auth_required`, `provider_drift`, `rate_limited`, `stale_cache`,
`clock_invalid`, `network_unavailable`, `unverified`, `quota_exhausted`, or
`configuration_error`) and optional `pipe_penalty_percent` when harness or
LiteLLM pipe penalties are active, while local model entries may attach a
matching `measured_evidence` object from optional `fitr.quotabot.evidence.v1`
files.

Version 0.11.14 adds presentation fields `read_state` and optional `next_step`
to observed provider rows in the `doctor --json` snapshot. Undetected sources are
omitted, as with other snapshot commands; `verify` reports registry coverage.
`sign-in needed` is readiness without quota evidence. The normalized `ok`,
`error`, `windows`, and `source_class` fields remain unchanged. An adapter's
declared source class on a failed read does not establish measured quota.
`doctor --json` may add `claude_session_projection` when a local Claude
status-line projection file is present. The object is presentation only. It
is omitted from `quotabot.v1` snapshots, suggestions, and MCP resources.
`routing`, `account_bound`, and `idle_machine_proof` are false. An unreadable
file sets `readable` to false and includes no windows.

Version 0.11.13 preserves quota JSON schemas and the legacy MCP protocol while
upgrading its SDK. MCP schema-invalid tool arguments return `isError: true`
with text diagnostics rather than JSON-RPC `invalidParams`. Malformed request
parameters remain protocol errors. Rejection happens before tool side effects.
Incoming stdio frames are limited to 256 KiB of UTF-8 before the newline;
overflow closes the transport, including for unterminated input.

## `quotabot.v1`

Version 0.11.11 adds optional provider `shared_from_capture_at`, equal to
the original `as_of` for a recent successful Claude capture reused under its
credential-scoped read guard. A shared capture is distinct from stale fallback;
its timestamp never advances on reuse. It remains subject to quota trust,
reset boundaries, admission, drift quarantine, and current credential discovery.
The default Claude reuse window is 20 minutes. `QUOTABOT_MIN_LIVE_INTERVAL`
from 0 through 60 seconds overrides it. Other providers stay at 30 seconds.

Provider suggestion candidates add optional `local_model` advice. Fields are
`model_id` when a model qualifies, `context_tokens`, `local_readiness`,
`hardware_fit` when known, `min_context_tokens`, `meets_context_floor`, and
`reason`. Default advice applies a 32K context heuristic. A false
`meets_context_floor` and absent `model_id` explain a shortfall without changing
legacy provider eligibility. Explicit model requirements still gate eligibility.
These additive fields also flow through MCP and HTTP provider decisions.

The root object contains:

- `schema`: always `quotabot.v1`.
- `generated_at`: Unix epoch seconds.
- `snapshot_source`: collection mode for CLI snapshots, currently `live` or
  `simulation`.
- `profile`: optional local profile name when a filtered view produced the
  snapshot.
- `account_filter`: optional exact account label when a router narrowed a view.
- `error`: optional fail-soft error note.
- `providers`: an array of provider snapshots.
- `analytics_incident_inventory`: optional additive
  `quotabot.analytics-incident-inventory.v1` local inventory. Current CLI
  snapshots emit it; other transports may omit it. It is diagnostic metadata,
  never quota, availability, routing, or recovery authorization.

Provider snapshots keep these stable fields:

- `provider`, `display_name`, `account`, `kind`, `ok`, `as_of`, `stale`, and
  `windows`.
- `account` is the exact local evidence identity. It is normally a provider
  account label. Claude, Codex and Grok use `credential:` plus a full irreversible
  SHA-256 fingerprint. Codex hashes its stable ChatGPT account id when known;
  Claude hashes the current profile account and organization ids when available;
  Grok hashes its typed first-party personal or team principal.
  A credential-generation fingerprint is the fail-closed fallback. Consumers
  must treat the value as an opaque exact-match key, not as a user-facing name
  or a token. Raw credentials and provider account ids are never serialized in
  this field.
- Optional `plan`, `plan_evidence_source`, `plan_evidence_as_of`, `source`,
  `source_class`, `supplemental_manual_quota`, `status`, `active`, `details`,
  `error`, `models`, `local_hardware`, `model_quotas`, `suspect`, `drift_reason`,
  `drift_observed_at`, `per_machine`, `pipe_health`, `http_status`,
  `retry_after_seconds`, `request_admission`, `reset_credits_available`, and
  `credit_balance`.
- `kind` is `subscription` or `local`.
- `as_of` is the evidence capture time. Structurally the frozen schema retains
  its non-negative integer type, but live quota is trusted for routing only when
  the value is positive and no more than 60 seconds ahead of local admission
  time. Missing, zero, negative, or materially future live provenance fails
  closed before persistence or routing.
- `plan_evidence_source` is `host_credential` or `provider_metadata`, and appears
  with `plan_evidence_as_of`. A host-credential label is local diagnostic
  context, not current entitlement proof. Spend-sensitive included-plan routing
  requires current provider usage or profile metadata read with the same
  credential at or after any dated policy boundary.
  Positive included-quota and credit-backed Fable labels both require this
  current provider metadata; a host-credential plan label stays diagnostic.
- `source_class` is the normalized provenance class. Current producers always
  emit one of `authoritative_live`, `this_machine_fallback`,
  `passive_local_evidence`, `local_runtime`, `status_only`, or `manual`.
  The field remains optional in the frozen schema so legacy 0.5 snapshots stay
  valid. When loading such a snapshot, quotabot infers it deterministically from
  provider, `kind`, `source`, and `per_machine`; an explicit unknown value is
  invalid. Current verification also requires the class to match the provider
  registry and the observation shape.
- `source` is the older additive origin hint, not the normalized class. When set
  to `manual`, the provider window is a local self-reported quota entry, not
  measured adapter telemetry. Current manual entries carry both
  `source: "manual"` and `source_class: "manual"`.
  `claude_desktop_plan_usage` marks Claude desktop history. Loading that
  source forces `this_machine_fallback` and `per_machine`, including when an
  older snapshot stored `authoritative_live`.
- `supplemental_manual_quota` appears only when one valid manual entry has the
  exact same provider and specific, non-placeholder account string as one
  built-in subscription row. The built-in row remains the sole source for
  routing, availability, analytics, status, and primary windows. The nested
  object retains the manual
  `display_name`, optional `plan`, `as_of`, and non-empty `windows`, with fixed
  `source: "manual"` and `source_class: "manual"` provenance. Ambiguous
  duplicates, local-runtime collisions, and non-exact account labels remain
  separate rows so verification and account selectors keep their existing
  behavior.
- `suspect`, when present, retains its original compatibility meaning: a
  non-fatal plausibility note on the fresh reading produced by the earlier
  drift canary. The reading remains in that snapshot for a human or agent to
  cross-check. Current versions do not emit new drift this way and
  conservatively quarantine a legacy `suspect` disk snapshot rather than
  admitting it as last-known-good cache, routing, history, or analytics
  evidence.
- `drift_reason`, when present, says why a fresh provider observation was
  rejected, such as a reset moving earlier or usage falling without a reset.
  It must contain non-whitespace text; only an absent field means no active
  drift diagnostic.
  The provider is `stale: true` and unavailable for routing. Its windows, when
  present, are the last trusted snapshot, not the rejected values. A migrated
  legacy `suspect` cache has `ok: false` and no windows because no trusted
  baseline can be proven. `drift_observed_at` is the Unix epoch second at which
  the rejection or quarantine was observed. It is separate from `as_of`, which
  remains the capture time of the underlying evidence.
- `per_machine`, when true, means the read reflects only this machine's local
  usage (Claude desktop history, Antigravity local fallback, Cursor, Windsurf,
  or Kiro) rather than the account across every device, so it can undercount
  when the account is used elsewhere. Authoritative server-side reads (Claude
  live OAuth, Grok, Antigravity live, and Codex live) omit it. Successful
  measured `this_machine_fallback` and
  `passive_local_evidence` observations require it; it remains a scope detail,
  not a replacement for `source_class`.
- `pipe_health` is an optional native adapter diagnostic for metadata endpoint
  failures. It is one of `healthy`, `throttled`, `degraded`, or `no_data`;
  current native adapters set it only when a reliable HTTP response distinguishes
  throttling or provider-side degradation from generic no-data.
- `http_status` is an optional sanitized metadata-endpoint status code
  (`100..599`). `retry_after_seconds` is an optional non-negative delay parsed
  from `Retry-After` or the remaining bounded transport cooldown. It is an
  earliest-next-read constraint, not a promise about a UI's timer. These fields
  are metadata only and must not include response
  bodies, prompts, generated text, source code, or secrets.
- Optional `request_admission` is `allowed`, `denied`, `unresolved`, or
  `not_reported`. Writers omit `not_reported`; it and absence both mean the
  provider did not report an admission flag. A valid negative
  Codex flag preserves measured quota but makes the provider unavailable;
  positive admission never overrides a spent, stale, expired or drifted window.
  Unknown or malformed serialized admission values decode as `unresolved` and
  cannot reopen access. Metadata-read failures are separate from this state.
- `reset_credits_available` is an optional non-negative count of redeemable
  off-cycle resets the provider reports as available now (Codex's rate-limit
  reset credits today), omitted when zero. It is a fresh-read signal: it is not
  carried onto stale, drifted, or quarantined snapshots, and it is stripped from
  the cache and history on write so it is never served back from disk. It
  surfaces as the prominent "reset available" escape hatch and a desktop
  notification.
- `credit_balance` is an optional fail-closed non-window credit or currency
  balance object (`amount`, `unit`, optional `currency`, `scope`, `meter_type`,
  `paid_continuation`, `source`, `as_of`, optional `expires_at`, `spend_class`),
  present on providers such as Higgsfield (`status_only` media credits). It
  never feeds `windows`, `headroom_percent`, `quota_stretch`, or default
  included-quota coding routes. See [ADR 0001](adr/0001-typed-shared-pools.md).
- `windows` is always present. Local runtimes use an empty list because they
  have no spendable quota. Status-only cloud providers can also have an empty
  list when quotabot can verify availability but has no measured quota window;
  those providers may carry `status` and `details` instead of budget fields.
  Subscriptions may also carry `details` for display-only extras from the same
  usage metadata (a category split inside a shared pool, extra-usage credits).
  Those lines are not windows and are not used for routing.

Window objects keep:

- `label`.
- Optional `used_percent` in the range `0..100`.
- Optional `used` and `limit` counts.
- Optional `resets_at` Unix epoch seconds.

`model_quotas` is present when a provider exposes a model-specific pool or cap.
For Antigravity the list is exhaustive across its model-facing gates. Those
gates can refer to the shared Gemini or shared Claude/GPT pool, so rows must not
be added together or described as independent balances. Claude and Codex lists
are sparse overlays on the shared `windows`, so an
unmatched ordinary model still uses the provider binding window and a spent
scoped cap blocks only its matching model. Fable is a fail-closed scoped family:
its catalog entry becomes quota-backed only with a current matching row and an
explicit Max or Team Premium entitlement from current provider metadata captured
on or after July 20, 2026 UTC, then
uses the tighter of that row and the shared provider window. A Max or Team
Premium host-credential label does not qualify. Pro, Team Standard,
host-label-only, and plan-unknown rows can remain visible with
`quota_backed: false`. Claude admits shared and scoped rows as one
atomic provider observation, so malformed recognized siblings produce no fresh
windows or model rows. A represented
GPT-5.3-Codex-Spark entry follows the same fail-closed rule. Each entry keeps:

- `model`, the provider's model name (pool-sharing effort/mode variants are
  rolled up to this base name).
- Optional `used_percent` in the range `0..100`.
- Optional `resets_at` Unix epoch seconds.
- Optional `window_label`, the provider's normalized identity for that scoped
  pool, such as `weekly`. Consumers should prefer it over inferring a window
  from time remaining. When present it is trimmed, control-free, non-empty, and
  at most 96 characters.
- Optional `category` (a provider speed label) and `note` (a provider badge).
- Optional `request_admission` uses the same values and veto, scoped to the
  matching model. A scoped denial cannot block unrelated models.

The contract is additive. Unknown fields are allowed at the root, provider,
window, and model levels. Existing field meanings and types must not change
inside `quotabot.v1`; incompatible changes require a new schema id.

## `quotabot.update.v1`

`quotabot update --json` and `quotabot update --check --json` emit a bounded
release-selection result that never contains local quota, account, prompt, or
source-code data:

- `schema`: always `quotabot.update.v1`.
- `current_version`, `target_version`, and the exact `target_tag`.
- `selection`: `channel` for stable or preview discovery, or `exact` when the
  caller supplied `--target`. Channel selection also includes `channel` as
  `stable` or `preview`; exact selection omits it.
- `update_available`: whether the target is newer than the running version.
- `forced`: whether the caller explicitly allowed reinstall or rollback.
- `installed`: true only after the packaged installer succeeds and the stable
  installed executable reports the exact selected version. A check-only result
  and a no-op result keep it false.
- Optional `portable_desktop` when a scanned desktop bundle's embedded version
  differs from the reference CLI version. It carries `reference_version`,
  `omitted_count`, and up to eight `bundles`. Each bundle has `location`
  (`hand_extracted` or `managed`), `version`, `path`, `releases_url`, and,
  when the OS and architecture are known, `asset`. The scan reads one
  directory level and does not replace the bundle. Absent means no difference
  was found. Paths are local install locations, not quota or account data.

A failed update emits only `schema`, `ok: false`, and a bounded plain `error`.
Malformed arguments fail earlier with usage exit 64; GitHub discovery,
installer, timeout, and installed-version failures use exit 74.

## Local measurement evidence

The optional `fitr.quotabot.evidence.v1` reader supports a narrow first case.
The upstream exporter and real-artifact test are pending in
[#238](https://github.com/blisspixel/quotabot/issues/238). These checks bind a
local file to an observation. They do not authenticate its author.

- `runtime` and `model` must match a usable live inventory entry. Ollama
  supplies a full 64-hex `digest` with an optional `sha256:` prefix. Duplicate
  installed names, incomplete inventory or conflicting loaded identities
  withhold the match. Snapshot JSON cannot restore a live artifact identity.
- `device_class` matches one GPU observed in the last 60 seconds. Lowercase
  the trimmed GPU name, replace whitespace runs with hyphens and append
  the whole MiB of reported memory, as in `test-gpu-8192mib`. The result uses
  ASCII letters, digits, periods, underscores and hyphens, up to 80 characters.
  Unknown and multiple devices stay unmeasured.
- Epoch seconds must satisfy `0 < measured_at <= now < valid_until`.
  Only a `pass` with no `unresolved_gaps` and a nonempty `tasks` list can be
  displayed. Tasks are `simple`, `standard`, `hard` (alias `complex`) or
  `reasoning`. A requested task must be covered. Optional `context_tokens`
  and `measured_tokens_per_second` describe the benchmark.

The annotation never changes eligibility, ordering, or execution scope.
Omit hostnames, paths, device fingerprints and benchmark content from exports.

## Routing outputs

`quotabot suggest --json`, MCP `suggest_provider`, and local HTTP `/suggest`
emit `quotabot.suggest.v1` with:

- `schema`, `as_of`, `risk_z`, `waste_weight`,
  `waste_threshold_percent`, `waste_max_hours`, `cost_weight`, and
  `quota_stretch_threshold_percent`. The stretch threshold is 25 by default and
  is bounded from 20 through 50 when a caller overrides it.
- `routing_policy`: `balanced` by default, `local_first` when the caller
  explicitly requested local capacity before subscription quota, or
  `quota_stretch` when the caller requested fresh measured included quota down
  to the stretch threshold before local capacity.
- `decision_code`: the low-cardinality policy outcome, such as `best_runway`,
  `preferred_provider`, `quota_stretch`, `local_fallback`, `request_blocked`, or
  `spent_wait`. Admission rejections use receipt verdicts `request_denied` or
  `request_admission_unresolved`.
- `recommended`: the picked provider candidate, or an explicit `null` when
  nothing is usable.
- `reason`, the complete plain-language `explanation`,
  `using_local_fallback`, `fallback`, and `ranked`.
- `receipt`: a nested `quotabot.receipt.v1` decision receipt. Its deterministic
  `decision_id` is stable for identical decision inputs and policy. `snapshot`
  records source, age, staleness, and `stale_scope: "snapshot"`; `policy`
  records routing order, comfort threshold, quota-stretch threshold, planning
  horizon, and risk setting; `winner` records binding pool,
  source and spend classes, raw and effective headroom, confidence reasons, and
  every applied adjustment; `alternatives` assigns each rejected candidate a
  low-cardinality `verdict` plus a plain reason; `fallback` is the same
  guaranteed fail-soft action as the parent response. Receipt inputs are quota
  metadata and bounded identifiers only. They never include task text, prompts,
  source code, model responses, credentials, or exception messages.
- Over MCP only, `active_leases`: the reservation discounts currently applied
  to ranked candidates. The CLI and loopback HTTP forms of the same schema id
  omit it (the lease ledger is local to the MCP server).
- Each candidate carries identity (`provider`, `account`, optional `plan`,
  `source_class`, `local`) and budget fields such as `headroom_percent`,
  `effective_headroom_percent`, optional `lease_discount_percent`,
  optional `pipe_discount_percent`, `burn_percent_per_hour`,
  `burn_se_percent_per_hour`, `strand_probability`, `confidence`,
  `runway_hours`, optional `projected_waste_percent`, optional `waste_boost`,
  optional `cost_penalty`, optional `cost_discount`,
  optional `local_readiness` (`loaded` or `cold`) for local-runtime candidates,
  optional `capability_limited`, optional `capability_budget_limited`,
  optional `binding_pool`, optional `request_admission`,
  optional `drift_reason`, optional `drift_observed_at`, `routing_score`,
  `resets_at`, `stale`, and `available`. Drift candidates are unavailable;
  `headroom_percent` is last-trusted when present and null for a legacy
  no-window quarantine.
  `runway_hours` is the risk-adjusted runway before confidence is applied;
  `projected_waste_percent` is included only when measured burn and a near reset
  show included quota would otherwise expire unused; `routing_score` is the
  additive runway score after confidence, any waste boost, and any explicit
  caller-supplied cost discount. `cost_penalty` is never inferred by quotabot;
  it appears only when a caller provided a cost policy. Local runtimes may omit
  these score fields because their placement is governed by the explicit
  fallback, local-first, or quota-stretch policy. For measured machine-scoped
  classes, the displayed
  confidence is the normal freshness and sample-adequacy confidence multiplied
  by `0.7`; raw and effective headroom keep their documented meanings.
  `pipe_discount_percent` is a recent local LiteLLM or native metadata
  pipe-health discount applied to `effective_headroom_percent` for ranking. It
  does not change `headroom_percent` or `available`; those remain quota
  availability evidence. A quota-stretch decision can be held by only fresh
  measured included quota. Manual, non-quota metered, stale, and drifted
  candidates remain inspectable but cannot satisfy the policy, and local
  candidates must represent on-device execution rather than a cloud-offloaded
  runtime model.
  Provider-route surfaces apply a default agentic-coding capability floor using
  the model catalog, or a caller-supplied provider-route task/capability filter
  when one is present. `capability_limited` means no catalog model meets that
  floor for the provider/account; `capability_budget_limited` means a capable
  model exists but its model gate has no budget now. When
  `capability_budget_limited` is present, `resets_at` is the earliest known
  reset of a matching model gate, not the broader provider window.

MCP `decide_now` emits `quotabot.decision.v1`, a cache-only decision with the
same routing fields (including `active_leases`) plus `source`,
`snapshot_as_of`, `snapshot_age_seconds`, `snapshot_stale`,
`snapshot_stale_scope`, and `max_age_seconds`. The scope is always `snapshot`:
the flag can be set by missing, future, or old envelope evidence, or by any
unsafe provider row in the filtered snapshot. The selected candidate and every
alternative carry their own provider-level `stale` flag. Its nested receipt carries those cache
snapshot coordinates plus the matching `stale_scope`, so the receipt and the
envelope cannot disagree about provenance. It never forces a live provider
collect.

Advisory live MCP tools (`list_quotas`, `provider_with_most_headroom`,
`suggest_provider`, `list_models`, `suggest_model`, `check_provider_availability`)
and loopback HTTP read endpoints (`/`, `/suggest`, `/providers/<id>`) also accept
optional `deadline_ms` (`100..30000`, default off). When supplied and collection
exceeds the deadline while finishing in the background, responses return
settled and last-trusted cached evidence (normalized under the same 300s
max-age rule as `decide_now`) with additive fields `answered_from` (`"live"`,
`"partial"`, or `"cache"`), `refreshing_providers`, `snapshot_as_of`,
`snapshot_age_seconds`, `snapshot_stale`, and `snapshot_stale_scope`.
`reserve_provider` and `POST /leases/reserve` always stay full live.

MCP `reserve_provider` and the authenticated loopback HTTP
`POST /leases/reserve` emit `quotabot.reserve.v1`. Both include `as_of`,
`reserved`, `reused`, `reason`, a nullable `lease`, and `active_leases`. A lease
contains its bounded id, provider/account target, creation and expiry epochs,
weight, and optional client/idempotency labels. The HTTP form also returns the
exact `selected` routing candidate and its content-blind `decision_id`, allowing
an execution hook to verify the target it is about to dispatch. HTTP selection
evaluates the caller's complete provider/account target set and writes the lease
under one ledger lock.

MCP `renew_lease`, authenticated loopback HTTP `POST /leases/renew`, and CLI
`quotabot lease renew` emit `quotabot.renew.v1`: `as_of`, `renewed`, `reason`,
`lease_id`, the nullable updated `lease` (with original `id`, `provider`,
`account`, `created_at`, `weight_percent`, `client`, and `idempotency_key`
preserved and `expires_at` updated), and `active_leases`. Invalid lease ids or
TTLs fail before lock acquisition or ledger writes. `quotabot lease list --json`
emits `quotabot.leases.v1`, and `quotabot connect --json` emits
`quotabot.connect.v1`.

MCP `release_provider` and authenticated loopback HTTP
`POST /leases/release` emit `quotabot.release.v1`: `as_of`, `released`, `reason`,
`lease_id`, the nullable released `lease`, and the remaining `active_leases`.
Release is idempotent, so an unknown or already released id returns
`released: false` without changing another reservation. Both operations carry
quota metadata and bounded identifiers only, never task text, prompts, source
code, responses, credentials, or exception messages.

## Single-provider answers

`quotabot omarchy-accounts --json` emits `quotabot.omarchy_accounts.v1`.
The `providers` map has one entry each for Claude, Codex and Grok. Each
entry carries a state, an optional `record_updated_at` and an `accounts` array.
Rows include a snapshot-local `slot`, `selected_at_capture`, `state`,
optional `limits_as_of`, and general `windows` with `label`, `used_percent`
and UTC `resets_at`. `omitted_windows` counts source windows that cannot be
shown. Numerical windows require a non-stale observation at most 15 minutes old,
a finite fraction in range, and an unexpired UTC reset. Per-model, spend and
unrecognized windows stay out of this view. `--show-aliases` adds an optional
bounded `omarchy_alias` that may change on rename. Missing or singleton
registries do not imply an account count. The report never enters routing.

CLI simulations whose single provider is filtered include an optional
`simulation_notice` in versioned JSON output. The notice names the filter
or the command to restore a durably hidden provider.

MCP discovery advertises compact top-level output schemas by default.
Use `quotabot mcp --full-schemas` on stdio or HTTP for all nested fields.
Both modes validate calls against the complete schemas and return identical data.
On December 2 the nine-tool `tools/list` result used 20,528 UTF-8 bytes
on legacy stdio and 20,312 on modern stdio. Full discovery used 70,308
and 70,092 bytes respectively. These sizes measure compact JSON before
JSON-RPC framing. Tokenization depends on the client and model.

`quotabot check <provider> --json` and MCP `check_provider_availability` emit
`quotabot.check.v1`: `schema`, `as_of`, `provider`, then either `found: false`
(CLI, with `reason` set to `filtered`, `account_not_found`,
`provider_not_returned`, or `unknown_provider`), an `error` note (MCP, unknown
provider/account), or `account`, `source_class`, `available`,
`headroom_percent`, `resets_at`, and `stale`, with an optional plain `error` when
a failed live read is showing last-known evidence, plus optional `drift_reason`
and `drift_observed_at`, and optional `request_admission`. CLI `check` accepts a
shipped adapter id or display name and then matches rows by provider id. A
custom provider matches by its id
or display name and cannot satisfy a shipped adapter name. MCP and loopback
HTTP `/providers/` keep the exact provider selector.

The CLI's successful form additionally carries `captured_at`,
`staleness_seconds`, `snapshot_source`, `matched_account_count`,
`selection_mode` (`only`, `best_available`, or `exact`), `ok`,
`live_read_succeeded`, `per_machine`, optional `pipe_health`, `http_status`, and
`retry_after_seconds`, plus the scoped `quotabot.explain.v1` `runtime_access`
observation. Its `found: false` form still carries `snapshot_source` and
`runtime_access`. These additive CLI fields are not promised on the MCP response.
This is deliberately not a `quotabot.v1` snapshot: it answers for one provider
and has no `providers` array. `available` means usable from current evidence and above
the practical spent floor; stale cached cloud quota has `available: false` even
when `headroom_percent` still carries a last-known value. A drift result follows
the same rule: its percentage, when present, is last-trusted evidence, not
current capacity. A migrated legacy quarantine returns null headroom because no
trusted baseline exists.
For metered providers,
1.5% or less remaining headroom is treated as unavailable so rounded near-zero
reads do not route work into an already exhausted cap.

MCP `provider_with_most_headroom` emits `quotabot.headroom.v1`: `schema`,
`as_of`, then `provider` (null with a `reason` when nothing is usable) plus
`account`, `source_class`, `headroom_percent`, `resets_at`, and `stale` for a
pick.

Profile-aware MCP tools also echo `profile` and `account_filter` when the
caller supplied them, and set `error` for profile, filter, or argument
problems.

`quotabot models --json` and MCP `list_models` emit `quotabot.models.v1` with
`schema`, `generated_at`, `catalog_updated`, `budget_policy`, and `models`.
Each model entry includes provider/account, `source_class`, `local`,
`available`, `stale`, `quota_backed`, optional `request_admission`, capability
hints where known, and the gating quota budget when the model is remote:
`headroom_percent`, `resets_at`,
and the `gating_window` label. Capability hints such as `tools`, `vision`, and
`context_tokens` are present only where the source declared them: a committed
catalog entry for a cloud model, and the runtime's own metadata for a local one.
An absent hint means undeclared, not false, and never satisfies a filter that
requires it. `embedding` works the other way: `true` marks a model the source
declared as an embedding model, which stays listed but is never a routing
candidate, while an absent value leaves the model routable. The optional boolean
`text_generation` declares text-deployment eligibility: `false` keeps a non-text
deployment inspectable but excludes generation suggestions and local provider
fallback. An LM Studio model whose published type is `decision` is that
explicit false. Its list `capabilities.reasoning` object stays undeclared:
rechecked 2026-11-17, that list has no producer-device field. `true` and
absence do not establish execution location, account access, or quality;
absence preserves older snapshot compatibility. Ollama capability fields come
from `POST /api/show`. The published `GET /api/tags` summary does not
establish them. A model gated by drifted last-trusted quota also
carries `drift_reason`
and `drift_observed_at` and is unavailable. When a provider exposes per-model
or provider-family quotas, those
matched values gate the entry instead of account-wide provider headroom; an
unmatched exhaustive provider-family quota is not treated as available by
inference. Claude is intentionally sparse: non-Fable models without a scoped row
inherit the shared provider window, while Fable requires a current matching row
plus explicit Max or Team Premium plan evidence captured on or after July 20,
2026 UTC for `quota_backed: true`, and
otherwise fails closed for the quota budget. Codex follows the same sparse rule: ordinary
unmatched models inherit the shared window, while any represented
GPT-5.3-Codex-Spark entry requires its current named `additional_rate_limits`
row.
For sparse overlays, when shared and scoped gates are both spent, recovery
requires both: the later reset governs, and an unknown reset remains unknown.
The remaining percentage still comes from the tighter quota gate.
Stale remote entries keep last-known quota fields, and remote entries at or
below the spent floor keep their measured quota fields, but both set
`available: false`. A remote provider or model quota whose named reset has
already passed also keeps its last observed fields but sets `available: false`;
the timestamp does not prove the replacement pool is unused. Entries gated by
a self-reported manual quota carry
`source_class: "manual"` and the legacy `source: "manual"` hint. Status-only
cloud providers with no measured quota windows stay visible in `quotabot.v1`
snapshots but do not contribute `models` entries.
Some provider models with temporary included-quota terms can include
`quota_included_until`; after that epoch, quotabot no longer marks the model
`quota_backed` for `--budget=quota` routing unless the provider exposes a normal
quota-backed path for it.

Version 0.11.8 adds `loaded_state_known` to local-runtime entries. Version
0.11.7 does not emit this flag. The following load-certainty rules describe
the 0.11.8 reader and outputs.
When true, `loaded: true` is a positive observation and an omitted `loaded`
means confirmed cold. When false, load state is unknown and `local_readiness`
is omitted. Legacy snapshots without the certainty flag retain only a positive
`loaded: true` observation; missing, malformed, or conflicting fields cannot
establish cold or loaded readiness. A local provider's inventory can remain
eligible for general advice with unknown readiness, but unknown load state
cannot satisfy an explicit `min_context`. Known cold models retain declared
maximum context; loaded models require coherent running-instance context.
Execution-vetoed cloud and upstream entries have unknown load state, since
discarded residency is not proof that a remote deployment is cold. Declared
context remains inspectable under `any` but cannot satisfy a context floor
from that discarded observation.
Eligible local-runtime entries can also include
`local_readiness` (`loaded` or `cold`), `size_bytes`, loaded-model
`vram_bytes`, and `quant` when the runtime exposes them, so routers can
distinguish ready-now models from installed models that may need a cold start.
An on-device local entry also carries advisory `hardware_fit` (`loaded`,
`comfortable`, `tight`, `constrained`, or `unknown`), `hardware_fit_basis`,
optional `hardware_fit_estimate_basis` (`weights_and_kv_cache` when estimated
with architecture KV metadata at a required context, or `size_only` when
context-blind), optional `hardware_fit_context_tokens`, optional
`kv_bytes_per_token`, and,
when known, `estimated_memory_bytes`, `fit_available_bytes`, `fit_total_bytes`,
and `hardware_observed_at`. Fit is a metadata-only ranking signal, not an
availability gate or performance claim. Unknown load state yields unknown fit
with `hardware_fit_basis: "load_state_unreported"`. A local provider snapshot
can carry the underlying `local_hardware` object with `as_of`,
`system_memory_total_bytes`, `system_memory_available_bytes`,
`gpu_memory_total_bytes`, `gpu_memory_available_bytes` (largest single GPU),
optional host-scoped `gpu_utilization_percent`, `gpu_count`, and optional
`gpu_name`. Separate GPU
pools are not summed. Without usable `nvidia-smi` evidence, Windows can retain
GPU names and count from `Win32_VideoController`, but it omits memory and
utilization fields. A 32-bit compatibility value or an aggregate GPU Engine
counter cannot substantiate the selected device's numeric evidence.
Capacity evidence is absent on subscription providers.
`budget_policy` is `any`, `quota`, or `local`. A local-runtime model that the
runtime executes in a cloud rather than on-device carries
`cloud_offloaded: true`. Current evidence is an Ollama `-cloud` tag or a
Lemonade `recipe: "cloud"` or `cloud_provider` field, including a cloud component
inside a supported composite. Rechecked 2026-11-17, `rocmfpx`, `halogen`, and
`gufo` are supported local leaves. A guest container is not `cloud_offloaded`
and is not an on-device claim. Composites with unresolved component scope are
omitted from normalized inventory with a count-only provider detail. A
cloud-offloaded model is excluded
from `--budget=local` and free budgets, though it stays listed under
`--budget=any`; it remains `local: true` because it is reached through the local
daemon.
Ollama models with declared upstream configuration also carry
`upstream_routing: "declared"`; partial or malformed declarations
carry `"unresolved"`. This field records configuration evidence independently
of `cloud_offloaded`, never a price or physical-device claim. Both states exclude
the model from local and quota budgets, provider fallback, local readiness
preference, and host hardware fit. A declared upstream remains inspectable
under `any`, with execution location and cost unverified. An unresolved upstream
stays visible but unavailable even under `any`. Runtime-reported `loaded` can
remain in inventory; it does not supply `local_readiness` or `hardware_fit` for
these entries. Raw upstream addresses and target model identifiers are omitted.
The state does not compare upstream target identities or prove a dispatch.
Two different well-formed target declarations still establish upstream
configuration and keep the local/quota exclusion.
Missing `upstream_routing` retains legacy `not_reported` behavior and is not
positive on-device evidence. A local-runtime model also carries
`execution_location`. `remote` repeats a cloud or upstream veto. `unknown`
keeps loopback eligibility and is not an on-device claim. Loaded state,
localhost, KV-cache GPU offload, residency bytes, and a host GPU counter do
not change it. No `on_device` value is emitted. A cached `on_device` value, or
`remote` without a veto flag, decodes back to the veto-derived location.
Unknown or malformed present `upstream_routing` cache values decode
as unresolved, so decoding cannot silently remove the exclusion. An
embedding-only inventory also cannot qualify a provider as a generation fallback.
Model registry listing defaults to `any` for inspection. Concrete CLI and MCP
model suggestions default to `quota`; `any` must be explicit before a suggestion
can select credit-backed or paid catalog entries.

`quotabot suggest --json` with a model profile and MCP `suggest_model` emit
`quotabot.suggest_model.v1` with `schema`, `generated_at`, `budget_policy`,
optional `recommended`, `reason`, and ranked model candidates. When every
generation model misses a requirement filter, optional `excluded` lists up to
20 `{model, provider, gate}` items and `reason` names the first model and gate.
The field is omitted when it would be empty. When the caller
uses the unrestricted `any` policy and included quota is not proven, the reason
states that fact. When the caller
opts into expiring-quota routing, the response adds `use_expiring_quota`,
`expiring_quota_threshold_percent`, `expiring_quota_max_hours`, and, when the
pick used that signal, `expiring_quota` with provider, account, projected waste
percent, reset epoch, and burn percent per hour. For providers with specific
account identity, the burn evidence behind the signal is account-scoped.

`quotabot stats --json` emits a provider-keyed object of local history insight
fields. Each provider insight includes distribution fields, sampled-day streaks,
`contribution_calendar`, `best_time_windows`, optional `schedule_hint`, and
optional pace. When the caller supplies explicit tier-plan candidates to
`quotabot stats`, each provider can also include optional `tier_fit` with
`max_breach_probability`, `windows`, `sample_count`, optional
`insufficient_windows`, nullable `recommended`, and `options`.
Each tier option contains `name`, `cap_percent_of_current`,
`breach_probability`, optional one-sided 95% Clopper-Pearson
`breach_upper_bound`, `windows`, `sample_count`, `meets_risk_tolerance`,
optional `censored` (when windows hit the current cap for a plan larger than
100%), and optional
caller-supplied `monthly_price` plus `monthly_delta`. quotabot never infers plan
prices or caps for this object. Calendar entries use the same sampled-day shape
described below.

`quotabot report --json` emits `quotabot.report.v1` with `schema`,
`generated_at`, `recommended_provider`, exact `recommended_account`,
`recommendation_reason`, `fallback_kind`, `decision_code`, `decision_id`, the
complete content-blind `receipt`, and `providers`. Provider rows include
`source_class`, state, `ok`, `as_of`, `staleness_seconds`, `stale`, explicit
`per_machine`, and optional `error`, `drift_reason`, `drift_observed_at`,
`pipe_health`, `http_status`, and `retry_after_seconds` diagnostics,
optional `spend_class` (the same spend label the markdown Trust column shows:
`quota plan`, `metered plan`, `loaded`, `cold`, or a manual budget label),
headroom/reset metadata, weekly p50 free percent, weekly reliability, weekly
sampled-day counts, current
usable/spent day streaks, `weekly_contribution_calendar`,
`weekly_best_time_windows`, optional `weekly_schedule_hint`, and pace when
history is available. Calendar entries are sampled local days with `day_start`,
`samples`, `mean_free_percent`, `spent_samples`, `state` (`usable`, `mixed`, or
`spent`), and `intensity` (0..4). Best-time entries are sampled local
weekday/hour cells with `day_of_week` (0 = Monday), `day_label`, `hour_local`,
`samples`, `mean_free_percent`, and a display `label`. When enough neighboring
weekday/hour cells exist, best-time entries also include additive smoothing
evidence: `smoothed_free_percent`, `support_samples`, and `support_cells`.
Schedule hints include `scheduled_at`, `wait_seconds`, `resets_at`, `label`,
`summary`, and the selected `window` object.

## `quotabot.calibration.v1`

`quotabot calibration --json` emits `schema`, `generated_at`, `overall`,
`tuning`, `rolling_origin`, `rolling_origin_policies`, `horizon_grading`, and
`by_provider`. Each calibration report carries `samples`,
`events`, optional `base_rate`, `brier_score`, optional `brier_skill` (against
the base rate), `expected_calibration_error`, optional `equal_mass_ece` (adaptive
quantile-binned ECE), optional `debiased_ece` (bias-corrected L2 ECE), optional
`brier_block_se` (non-overlapping block-clustered Brier standard error),
`distinct_blocks`, `calibration`, `span_days`,
`horizon_hours`, `headline_ready`, `minimum_headline_samples`,
`minimum_headline_events`, and `bins` (each
bin: `mean_predicted`, `observed_frequency`, `count`). `calibration` is the
agreement score `1 - expected_calibration_error`, not individual-forecast
accuracy. `headline_ready` requires the minimum forecast sample count, minimum
resolved exhaustion event count, and positive `brier_skill`. `tuning` reports fitting the strand predictor's burn lookback on the
user's earlier history and validating it on a later temporal holdout:
`burn_lookback_hours` (the accepted value, or shipped default), `tuned`,
`samples`, `fit_samples`, `validation_samples`, `temporal_validation`, and, when
gradable, `brier_at_default`, `brier_tuned`, and `brier_improvement`. Advisory
only - the fitted value is not applied to routing by default.

`rolling_origin` compares the shipped six-hour burn lookback with a choice
frozen at the start of each completed UTC day. Each `folds` entry reports
`origin` (epoch seconds), `fit_samples`, evaluated `samples`, `lookback_hours`,
`default_fallbacks`, `brier_at_default` and `brier_selected`. The summary
includes `horizon_hours`, total `samples` and the two pooled scores with
`brier_improvement` (default minus selected, possibly negative) when at least
one day qualifies. With two or more days, `improvement_block_se` estimates
the paired improvement's standard error clustered by day. Empty input has
no scores. See [rolling evaluation](ROUTING-MATH.md#rolling-evaluation).

`rolling_origin_policies` extends that shadow evaluation to paired routing
policies (`balanced` baseline against `balanced_risk_z128`, `quota_stretch`,
and `local_first` by default) over identical embargoed UTC-day decision frames
without altering live default routing scores. It reports `horizon_hours`,
`baseline_policy`, `include_local_fallback`, total `samples`, per-day `folds`
(`origin`, `samples`, optional `rolling_lookback_hours`, and per-policy
`stalls`, `stall_rate`, `fallbacks`, `fallback_rate`, and
`mean_stranded_quota_percent`), and pooled `policies` summaries when at least
one day qualifies. Non-baseline policies include paired deltas against the
baseline (`stall_rate_reduction`, `fallback_rate_delta`, and
`stranded_quota_delta`) plus day-clustered `*_block_se` fields when two or more
days qualify. Empty or thin history omits `policies`.

`horizon_grading` reports uncapped reset-horizon grading and shadow comparisons:
`total_samples`, `total_events`, `open_tail_censored` (unresolved samples with
no observed subsequent refill yet), `accounts_with_three_weeks`,
`total_accounts`, `horizon_buckets` (`under_1h`, `1h_to_6h`, `6h_to_48h`,
`over_48h` - each reporting `samples`, `events`, `distinct_episodes`,
`distinct_exhausted_episodes`, `meets_gate`, `positive_skill`, and calibration
scores including optional episode-clustered `equal_mass_ece`, `debiased_ece`,
and `brier_block_se` where `meets_gate` requires >= 40 samples, >= 5 events, and >= 5 distinct
exhausted episodes), `shadow_profile_comparison` (strictly causal paired Brier
comparison between the shipped model and `WeekHourConsumptionProfile`), and
`next_24h_benchmark` (`samples`, `slope_mae`, `seasonal_naive_mae`,
`seasonal_naive_beats_slope`). Both `tuning` and `horizon_grading` stay shadow /
advisory and do not alter live routing scores. Computed entirely from local
history; empty history yields zero samples, never an invented score.

## `quotabot.catalog_audit.v1`

The maintenance tool `dart run bin/catalog_audit.dart` (not the `quotabot`
binary) emits `schema`, `generated_at`, `catalog_updated`, and `providers`, plus
optional freshness fields `catalog_age_days` and `elapsed_included_quota` (an
array of `{provider, model, included_until}` for any curated `quotaIncludedUntil`
window that has already passed). Each provider row carries `provider`,
`endpoint`, `auth_env`, `ok`, `skipped`, optional `error`, `catalog_models`,
`endpoint_models`, `missing_from_catalog`, `catalog_only`, and
`shutdown_dates_checked`. When the source names a coverage limit, the row
also carries `coverage_note`. The Antigravity source says its check covers
only Gemini ids that also exist on the Gemini API and does not prove the
Antigravity model page. When that source published dates and at least one
catalog model has a validated `YYYY-MM-DD` shutdown date, the row also carries
`shutdowns`: `{model, shutdown_date, days_remaining, actionable}`. An empty
list omits the key. Only the Codex/OpenAI source publishes shutdown dates.
A missing, null, malformed, or conflicting date is not a finding, and an
endpoint-only id is not a finding. The freshness fields are prompts to
re-verify the catalog, separate from drift and errors. The process exits 1
when any catalog model is already shut down or shuts down within 30 days.
`--fail-on-drift` and `--fail-on-error` still exit 1 for id drift and transport
errors. A farther shutdown date is reported and does not change the exit.
These codes are the tool's own, outside the `quotabot` CLI's documented
exit-code contract. Summary text counts announced and actionable shutdowns
and omits model ids.

## `quotabot.verify.v1`

`quotabot verify --json` emits the record of one honesty-check run:

- `schema`: always `quotabot.verify.v1`.
- `generated_at`, `os`, `require_live`, the honesty-only `honesty_passed`,
  `selected_adapter_count`, `live_read_scope_valid`,
  `all_live_reads_succeeded`, and the run-level `passed` verdict. By default,
  `passed` has the same value as `honesty_passed`. With CLI `--require-live`, it
  is false unless at least one provider adapter was selected and every selected
  adapter produced a fresh accepted read.
- `providers`: one record per provider account, with `provider`,
  `display_name`, `account`, `state` (`live`, `cached`, `out_of_quota`,
  `no_data`, `error`, `local`, or `undetected`), optional `plan`, `source`, and
  `source_class`, plus `as_of`, `staleness_seconds`, `stale`, `drift_reason`, and
  `drift_observed_at`, a window summary (label, used percent, effective used
  percent, reset time, and seconds to reset), `live_read_succeeded`, an
  honesty-only `passed` verdict, `checks`, and an optional `cross_check` naming
  the provider's own usage surface to confirm
  the numbers against. Provider drift with last-trusted windows keeps `state:
  "cached"` for compatibility; a migrated legacy quarantine with no trusted
  windows uses the existing `error` state. The additive drift fields and failed
  check distinguish both conditions without expanding the state enum.
- `runtime_access`: optional `quotabot.explain.v1` object attached by the CLI
  for the read. Real reads use `mode: "runtime_access_observation"` and
  `collection_executed: true`; simulations use the dry-run manifest form.
- `checks` entries carry `id`, `status` (`pass`, `fail`, or `info`), and a
  plain-language `detail`. Provider check ids are `identity`,
  `source_class`, `provider_drift`, `read_or_reason`, `percent_bounds`,
  `as_of_sane`, `stale_honesty`, and `reset_sanity`; fleet check ids are
  `schema_contract`, `unique_accounts`, `manual_entries`, `claimed_coverage`, and
  `runtime_access_boundary`. The `source_class` check requires every built-in
  provider to use a class allowed by its adapter registry and rejects class or
  shape contradictions. An active drift diagnostic makes
  `provider_drift` fail and names the rejected evidence plus either the
  last-trusted fallback or the absence of any trusted baseline. An undetected
  claimed provider carries `claimed_coverage` as its
  single provider-level check as well. Check ids are additive: consumers should
  match the ids they understand and ignore unknown future ids rather than
  treating this list as a closed enum.
- `fleet_checks`: run-level checks, including validation of the emitted snapshot
  against the frozen `quotabot.v1` contract above.

The record is quota metadata only and follows the same additive rule as every
other contract here. A truthful absence (a signed-out account or a local
runtime that is not running) passes the honesty contract but has
`live_read_succeeded: false`; the failing states are lying numbers, silent
failures, provider drift, and contract drift. The CLI exits 65 when any check
fails, and also exits 65 when `--require-live` is set and no adapter was selected
or a selected adapter did not return a fresh accepted read.

## `quotabot.analytics-incident-inventory.v1`

Current CLI `quotabot.v1` snapshots include one bounded local analytics incident
inventory:

- `schema`: always `quotabot.analytics-incident-inventory.v1`.
- `state`: `complete`, `partial`, or `suppressed`. Only `complete` proves that
  the configured bounded scan finished without invalid, unverifiable, or
  truncated evidence. `partial` means the incident list may be incomplete.
  Deterministic simulation uses `suppressed` and reads no host markers.
- `scope`: `all_local` for a default unfiltered snapshot,
  `visible_snapshot` when a profile or exclusion is active, or `simulation`.
  Visible-only scope directly inspects exact rows already present and does not
  enumerate out-of-scope local markers.
- `scanned_markers`: number of candidate migration markers inspected by the
  bounded full scan.
- `unverifiable_markers`: valid markers whose current conflict state could not
  be proven because exact local identity evidence was unavailable.
- `invalid_markers`: candidate marker files rejected for type, size, name,
  schema, provider, digest, timestamp, or parse failure.
- `truncated`: true when a directory-entry, marker-count, output-count, or total
  byte bound stopped the scan.
- `incidents`: zero or more `quotabot.analytics-incident.v1` objects.

Each incident contains:

- `schema`: always `quotabot.analytics-incident.v1`.
- `state`: always `diverged`.
- `provider`: canonical registered provider id.
- `tiers`: one or both fixed values `history` and `buckets`.
- `recorded_at`: Unix epoch second when current quotabot first recorded the
  incident. A migrated older explicit marker may retain its marker observation
  time when no separate first-recorded field existed.
- `exact_account_in_snapshot`: true only when the enclosing `providers` array
  already contains the exact identity.
- `provider_row_index`: present only when `exact_account_in_snapshot` is true;
  zero-based index into the enclosing `providers` array. This is the safe join
  for multi-account automation.
- `incident_id`: optional random 128-bit lowercase hexadecimal local correlation
  reference. New and successfully upgraded valid markers retain it across
  snapshots and scoped recovery while any tier remains unresolved. It is not an
  account identifier, recovery target, credential, or authorization token.

Incident JSON never contains an unavailable account, account digest, local
path, prompt, code, credential, or exception. If the exact account is absent,
reconnect it and obtain the exact current row before invoking recovery. Do not
infer a clean cache from `incidents: []` unless `state` is `complete`.

## `quotabot.analytics-recovery.v1`

`quotabot verify --recover-analytics=PROVIDER --account=EXACT_ACCOUNT
--tier=history|buckets --json` emits a local analytics recovery receipt. Without
`--yes`, the command is a read-only inspection and creates no recovery lock or
bundle. With `--yes`, it archives only the selected exact tier before either
exactly merging checkpoint-proven raw history or aggregate buckets, or restarting
that tier empty. It makes no provider or model call in either mode.

- `schema`: always `quotabot.analytics-recovery.v1`.
- `mode`: `inspect` or `recover`.
- `provider`, `account`, and `tier`: the exact requested target. The account is
  present because the caller supplied it and needs to match the receipt to the
  request.
- `active_tiers`: quarantined tiers still active when the result was produced.
- `ready`: true only when an inspection proves the target can enter the
  confirmed transaction.
- `recovered`: true only when the selected tier reached an admitted exact merge
  or empty checkpoint. A rare `recovered_receipt_incomplete` status keeps this
  true but exits 65 because the on-disk manifest could not be finalized.
- `status` and `detail`: a bounded machine verdict and plain-language result.
  Stable operational statuses include `ready`, `recovered`,
  `already_recovered`, `recovered_receipt_incomplete`,
  `no_active_conflict`, `tier_not_conflicted`, `unsupported_target`,
  `invalid_target`, `unsafe_evidence`, `shared_legacy_evidence`,
  `evidence_too_large`,
  `evidence_changed`, `archive_failed`, `merge_install_failed`,
  `marker_write_failed`, `rediverged`, and `recovery_unavailable`.
- `impact`: the selected-tier action, additive `exact_merge_available` and
  `exact_merge_performed` booleans, and the local surfaces preserved by the
  transaction. Inspection sets availability only when a strict raw-history plan
  or strict aggregate-bucket plan exists; confirmation recomputes it under lock.
  The action changes files only for a `ready` inspection followed by
  confirmation; a failed inspection reports the selected tier as unchanged.
- `evidence_bundle` and `archived_roles`: present after an archive starts. The
  bundle path is returned only to the local caller; role names are fixed and do
  not contain account or source-path text.

Exit code is 0 for a ready inspection or a fully recovered tier, 64 for invalid
or unsupported targeting, and 65 when a valid target is not ready or not safely
recovered. `already_recovered` is a successful idempotent replay of the retained
receipt. `recovered_receipt_incomplete` reports that checkpoint admission
succeeded but manifest finalization did not, so it exits 65 with the evidence
bundle still identified. Filters, simulation, strict live verification, and
provider-drift recovery cannot be combined with this command.

Each created bundle contains `manifest.json` with schema
`quotabot.analytics-recovery-evidence.v1`. The manifest records `state`,
provider, opaque `account_digest`, tier, observation time, selected action,
`exact_merge_performed`, and fixed-role file entries with byte counts, SHA-256
digests, archive state, and whether the original was moved. A completed exact
merge also records `exact_merge_installed`, `merged_rows` for raw history or
`merged_buckets` for aggregate buckets, `merged_bytes`, and `merged_sha256`. It
never contains the raw account, original source path, quota samples, prompts,
code, or credentials. Evidence without one strict merge proof restarts empty;
every bundle is retained for audit.

## `quotabot.explain.v1`

`quotabot explain --reads --network --json` emits a dry-run runtime access
manifest. `quotabot verify --json` embeds the same schema as a runtime access
observation for the provider adapters invoked by that read:

- `schema`: always `quotabot.explain.v1`.
- `generated_at`, `os`, `mode` (`runtime_access_manifest` or
  `runtime_access_observation`), `collection_executed`, `include_reads`,
  `include_network`, and `evidence` (`static_manifest` or
  `provider_adapter_invoked_static_access_map`).
- Optional `profile` and `excluded_providers` when local filters narrow the
  manifest.
- `privacy_boundary`: booleans for `metadata_only`, `spends_tokens`,
  `sends_prompt_or_code`, `records_secrets`, and `url_query_values_recorded`.
- `providers`: provider rows with `provider`, `display_name`, `kind`, optional
  `reads`, optional `network`, optional `notes`, and, for observations,
  `observed: true` plus per-row `evidence`.
- `shared`: local metadata paths shared across providers, such as manual quota,
  cache, history, and LiteLLM metrics files. Cache and history writes are
  included as metadata writes.
- `notes`: optional limitations. The current observation records which adapters
  were invoked and uses their audited static access map; provider-specific
  branches may skip some listed records at runtime.

Each access record carries `kind` (`fileRead`, `fileWrite`,
`environmentRead`, `process`, or `network`), `target`, `purpose`, `data_class`, `access`,
and booleans for `metadata_only`, `sends_prompt_or_code`, `spends_tokens`, and
`credential_material`. Network records additionally carry `method`, `scheme`,
`host`, and `path`; query values are intentionally not recorded. Credential
records may set `metadata_only: false`; the no-surprise boundary enforced by
`verify` is no prompts, no source code, no token spend, and no generation
endpoints.

## `quotabot.alert.v1`

`quotabot watch --json` and alert webhooks emit individual alert objects with:

- `schema`: always `quotabot.alert.v1`.
- `kind`: `low_quota`, `projected_waste`, or `capacity_restored`.
- `provider`, `account`, `source_class`, `window`, `severity`, `free_percent`,
  `as_of`, and `route_is_local`. `source_class` identifies the trusted
  observation that crossed the alert threshold.
- For `low_quota`, optional `route_to`, `route_display_name`,
  `route_account`, `route_source_class`, and `route_free_percent`.
  `route_source_class` identifies the evidence behind the recommended route and
  is present whenever `route_to` is present. Optional `route_open_pool` is
  true when `route_free_percent` is an open model pool rather than the
  provider's account card. Absent means the route percent is the account card.
- For `projected_waste`, optional `projected_waste_percent` and
  `burn_percent_per_hour`.
- For `capacity_restored`, `severity` is `none` and `free_percent` records the
  confirmed headroom when capacity recovered at or above threshold; emitted at
  most once per reset boundary.

Alerts are edge-triggered by provider/account identity when a provider exposes a
specific account label, so two accounts on the same provider can warn and
recover independently. Stale, failed, drifted, or source-class-invalid evidence
cannot fire an alert and holds any existing edge-trigger state until trusted
current evidence returns.

The MCP `quotas://alerts` resource wraps the last fired alert objects in a
`quotabot.alerts.v1` envelope with `schema`, `generated_at`, `last_alert_at`,
and `alerts`. Each item in `alerts` is the `quotabot.alert.v1` object described
above.

Alert payloads are metadata only. They never contain prompts, generated text, or
source code. The contract is additive; consumers should ignore unknown fields.

## `quotabot.wait.v1`

`quotabot wait <provider> [--account=EXACT] [--min-free=N] [--deadline=DURATION] [--interval=N] [--json]`
outputs a bounded wait status object:

- `schema`: always `quotabot.wait.v1`.
- `status`: `restored` (exit `0`), `deadline_exceeded` (exit `69`), or
  `unconfirmed` (exit `69`, returned immediately for passive, manual, or
  per-machine sources that cannot confirm live recovery).
- `provider`, optional `account`, optional `source_class`, `as_of`, optional
  `captured_at`, optional `window`, optional `free_percent`,
  `min_free_percent`, `waited_seconds`, and optional `reason`.
- Optional `alternative_route` when `status` is not `restored` (`provider`,
  `account`, `source_class`, optional `free_percent`, optional `open_pool`,
  `is_local`, and `reason`).

## `quotabot.activity.v1` (0.11.21)

`activity --json` projects counts reported by Omarchy Agents v1 summaries.
`source` is `omarchy_agents`. `generated_at` is the report time in UTC;
`local_date` identifies today's local calendar bucket. `coverage` is
`reported_sources_only`. Each provider row has a fixed `provider` id,
`scope` of `machine` or `account`, UTC `record_updated_at`, `today_tokens`,
`seven_day_tokens`, and up to seven ordered `tokens_by_date` entries. Optional
`today_prompts` and `today_sessions` retain provider-specific counting
semantics. Record time measures the summary write, potentially after reuse
of earlier observations. Per-scope token sums in `totals_by_scope` cover
only the listed providers. An empty scope has no total. `zero_means` states
that a zero date has no reported tokens and unknown coverage. A row's
`today_evidence` is `positive_reported` or `zero_reported_coverage_unknown`.
For example, Cursor can fill today's date with zero when its daily stats
RPC fails independently of the limit probe. `account_probe_stale: true`
flags an account row whose limit probe has stale or missing freshness.

For Omarchy 4.5 summaries, Cursor and Fireworks declare `scope: "account"`.
OpenRouter can supply either account or device activity. Other supported
producers report device activity, which quotabot labels `machine`. A scope
that conflicts with the producer is an `invalid_record`. The separate
`activity --codex-account` command reads Codex's account profile directly.

`excluded` maps recognized IDs to `missing`, `no_activity_evidence`,
`previous_day`, `incomplete_week`, `invalid_record`, `oversize` or
`unreadable`. A zero-only week needs positive evidence of retained token
reporting. Dates must be unique within the requested week and today's bucket
must agree with the reported today total. Missing interior days leave the
weekly row and scope totals null while retaining today's count. Older records, unknown schemas and
invalid counts cannot contribute. Model names, account labels and source
diagnostics are omitted. The report has no quota, spend or admission fields.

## `quotabot.account_activity.v1` (0.11.21)

From 0.11.22 failed and deferred reads may add a bounded `reason` and
`retry_after_seconds` when the provider or local read gate supplies a delay.
The update error envelope also accepts an optional `retry_after_seconds`
on a rate-limited GitHub release lookup.

`activity --codex-account --json` returns `source: codex_account_profile`,
`scope: account`, `date_basis: provider_date`, `timezone: null`,
`generated_at` in UTC, and optional provider `stats_as_of`. On a successful
read, `tokens_by_date` covers up to seven provider date labels ending on the
latest reported date. An absent date within the series has a null value.
An empty series has no usable buckets. A provider-reported zero stays zero.
`seven_day_tokens` is null when a date is absent or the provider flagged
partial data. Date labels later than a known observation are withheld and
the result is marked partial.

`state` can be `reported`, `partial`, `no_buckets`, `invalid_profile`,
`disconnected`, `no_account_login`, `auth_required`, `unavailable` or
`deferred`. The profile's identity, invocation statistics and raw diagnostics
stay out of output. This series is independent of local-machine subtotals,
subscription percentages, leases and routing history.

## `quotabot.routed_requests.v1`

The desktop analytics screen uses this local summary shape for LiteLLM proxy
request-attempt metrics read from `~/.quotabot/litellm-metrics.jsonl`:

- `schema`: always `quotabot.routed_requests.v1`.
- `total_requests`: request attempts summarized from the bounded JSONL tail.
- `routed_requests`: requests whose requested model differed from the served
  model.
- `successful_requests`, `failed_requests`, `throttled_requests`, and
  `degraded_requests`: counts grouped by LiteLLM callback result. HTTP 429
  failures are throttled; other failures are degraded.
- `pipe_health`: `no_data`, `healthy`, `throttled`, or `degraded`.
- `prompt_tokens`, `completion_tokens`, and `total_tokens`.
- `cost`: tracked LiteLLM response cost when present, otherwise zero.
- `local_requests`, `quota_plan_requests`, `paid_api_requests`, and
  `unknown_spend_requests`: counts grouped by the LiteLLM route's spend class.
- `paid_api_cost`: tracked cost for records marked `paid_api`.
- `average_latency_ms`: optional rounded mean over records that include callback
  timing.
- `max_retry_after_seconds`: optional largest Retry-After delay observed on
  failed records.
- `first_at` and `last_at`: optional Unix epoch seconds from the summarized
  records.
- `top_served_models`: an array of `{model, count}` entries counted from
  successful records only.
- `provider_pipe_health`: an array of recent provider/account pipe-health rows
  with `provider`, optional `account`, optional `source` (`litellm`, `harness`,
  or `mixed`), request counts, `pipe_health`,
  `routing_penalty_percent`, optional `max_retry_after_seconds`, and optional
  `last_problem_at` and `last_at`. The local router can apply this bounded
  metadata as `pipe_discount_percent` in routing outputs.
- `harness_outcomes`: optional summary object present when
  `quotabotDir()/harness-outcomes.jsonl` holds content-free harness reports
  (`source: harness`, `total`, `completed`, `cancelled`, `throttled`,
  `degraded`, optional `first_at`, optional `last_at`).

The source JSONL records are local metadata only: timestamp, requested model,
served model, gated provider/account when known, selected spend class,
success/failure event, HTTP status, Retry-After seconds, callback latency,
sanitized exception class, token counts, and response cost. They never contain
prompts, responses, exception messages, or source code.

## `quotabot.harness_outcome.v1` and `quotabot.harness_outcome_report.v1`

Content-free outcome reports accepted by `report_outcome` (MCP),
`POST /outcomes/report` (authenticated loopback HTTP), and
`quotabot report-outcome` (CLI) persist JSONL records in
`quotabotDir()/harness-outcomes.jsonl` with:

- `schema`: always `quotabot.harness_outcome.v1`.
- `source`: always `harness`.
- `at`, `provider`, optional `account`, `outcome` (`rate_limit`,
  `server_error`, `billing_error`, `account_on_hold`, `authentication_failed`,
  `failed`, `error`, `completed`, `cancelled`), optional `harness`
  (`claude_code`, `codex`, `opencode`, `antigravity`, `other`), optional
  `http_status`, and optional `retry_after_seconds`.

Write calls return a `quotabot.harness_outcome_report.v1` acknowledgment with
`schema`, `as_of`, `recorded`, optional `reason`, echoed fields when recorded,
`pipe_health`, and `routing_penalty_percent`. Unknown fields, local runtimes,
and free-text error/transcript payloads are rejected.

## Provider fixture registry

Every built-in adapter has one compile-time row in
`collector/lib/provider_adapters.dart`. Each row names the provider id, display
name, adapter class, allowed source classes, cache behavior, multi-account
behavior, fixture parser kind, and required sanitized fixture file under
`collector/test/fixtures/provider_shapes/`.

The registry tests enforce:

- Every built-in adapter appears exactly once.
- Every built-in adapter declares at least one allowed source class, and the
  exact current provider/path assignment is pinned.
- Every adapter owns exactly one committed provider-shape fixture.
- Every fixture file is claimed by the registry.
- The provider-shape parser test iterates the registry, so adding a provider
  without a parser fixture fails locally and in CI.
