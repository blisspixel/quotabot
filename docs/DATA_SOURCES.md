# Data sources

Exactly where each provider's numbers come from. Paths are shown for Windows;
the adapters resolve the user home directory cross-platform.

## Source classes

Treat the class as part of every number. It defines what quotabot can claim,
how the observation is verified, and how it participates in routing. Every
current producer emits the normalized `source_class` field. Its six wire values
are a stable additive contract:

| Human label | `source_class` | Current assignment | Routing treatment | Verification method | Failure or drift treatment |
|---|---|---|---|---|---|
| Authoritative | `authoritative_live` | Claude live OAuth; live Codex; live Grok; live Antigravity | Eligible while fresh and its binding quota is usable | The provider registry permits the class; `quotabot verify` checks its account-wide shape, time, bounds, resets, drift, and provider-owned cross-check target | Preserve the last trusted snapshot as stale evidence; reject implausible changes and never call stale cloud quota available |
| This-machine fallback | `this_machine_fallback` | Claude desktop history; Antigravity local state | Eligible only under normal freshness and binding rules; routing confidence is multiplied by `0.7`, and machine scope stays visible | The registry permits the fallback path; a successful measured window must carry `per_machine: true`, then passes the normal time, bounds, reset, and drift checks | State that another device can make the value incomplete |
| Passive local | `passive_local_evidence` | Cursor; Windsurf/Devin; Kiro | A measured normalized window can participate with routing confidence multiplied by `0.7` only while its source row carries a current provider-owned timestamp; detection-only, unproven-time, or stale state cannot | The registry and sanitized parser fixture pin the source; a successful measured window must carry `per_machine: true`, preserve row-owned capture time, and pass normal age and shape checks | Show unverified or stale local evidence instead of inventing freshness; ask the user to refresh the provider usage view |
| Local runtime | `local_runtime` | Ollama; LM Studio; Lemonade; llama.cpp | Admits reachable runtime-classified entries; runtime-declared cloud routes are flagged `cloud_offloaded` and excluded from local-only and free budgets | The registry requires `kind: "local"`, no quota windows, live loopback reachability, and no cached availability | Never cache availability; keep a cloud-offloaded local model out of any local-only or free budget promise |
| Status only | `status_only` | NVIDIA NIM catalog reachability; Higgsfield CLI credit balance | Visible for discovery or balance diagnostics, never a coding model-budget route | The registry requires a subscription observation with no quota windows; `verify` rejects quota or provider-drift claims on this class | Show status summary (catalog reachability or credit balance) without coding-route eligibility |
| Manual | `manual` | User-defined entries | Visible with the existing `0.35` self-reported confidence factor; excluded by `budget=quota` | The entry must carry both `source_class: "manual"` and the legacy `source: "manual"` marker; it cannot claim local-runtime, machine-scoped, or drift evidence | Never refresh or reinterpret what the user entered |

`source_class` is the normalized provenance contract. The older optional
`source` field remains a narrow origin hint. It uses `"manual"` for a
self-reported entry and `claude_desktop_plan_usage` for Claude desktop
history. It is not a substitute for `source_class`. A desktop-history
source is always `this_machine_fallback` and `per_machine`, even when an
older file stamped `authoritative_live`. Current snapshots, routing
candidates, model candidates, reports, checks, and verification records carry
the normalized class. CLI and report surfaces use the concise labels in the
first column, without stacking redundant `this machine`, `local`, or `manual`
tags. The desktop uses the plain-language scope label `scope: whole account` for
`authoritative_live`; it is the same provenance class, not a seventh value.

The frozen `quotabot.v1` schema keeps `source_class` optional so snapshots from
earlier 0.5 releases remain valid. When reading one of those legacy documents,
quotabot deterministically infers the class from provider, `kind`, `source`, and
`per_machine`; that compatibility path does not admit a new provider. A
snapshot whose `source` is `claude_desktop_plan_usage` loads as
`this_machine_fallback` with `per_machine: true`, even when the file still
says `authoritative_live`. An explicit unknown value is invalid. Every built-in
adapter declares its allowed
class set in the compile-time registry, and `quotabot verify` fails its
`source_class` check when the class is missing from that registry, disallowed
for the provider, or inconsistent with the observation shape. Structurally
invalid class evidence is unavailable to routing and excluded from measured
history.

Source class is separate from freshness. For example, authoritative data can be
cached and stale, while a this-machine snapshot can be freshly captured but
still incomplete across devices.

Stale windows never roll forward speculatively. If a live read fails after a
cached window's reset boundary passes, quotabot preserves the last observed
percentage and original capture time. It does not infer 100% free capacity, and
the stale provider remains non-routable until a fresh read succeeds.
A fresh response that still names a quota reset at or before its own capture
time is rejected rather than treated as a refilled pool. A model-scoped row
whose reset passes after capture likewise keeps its last observed display value
but cannot make that model available until current provider evidence arrives.

The `0.7` machine-scoped factor is multiplicative, not a fabricated probability
that the number is correct. It discounts the routing confidence produced from
freshness and sample adequacy because this-machine fallback and passive local
evidence can miss usage on another device. It does not change raw headroom,
availability, or the provider's reported percentage.

Across measured source classes, the drift admission boundary compares only the
same provider/account evidence class. A reset that moves earlier, or usage that
falls without a completed reset, rejects the fresh observation. So does a
previously trusted window or model pool disappearing. A window with no
derivable percentage is no-data evidence, never free capacity. A missing,
non-positive, or materially future capture time is likewise rejected at live
admission and by direct routing guards. The last trusted windows stay visible as
stale evidence with additive `drift_reason` and
`drift_observed_at`; rejected values do not overwrite cache, enter measured
history or analytics, or participate in routing. A bounded local diagnostic
survives restarts and ordinary failed reads until a later clean observation for
the same identity establishes recovery. A migrated legacy `suspect` record has
no provable last-known-good windows, so quotabot exposes a non-routable error
quarantine until every retained quota reset advances or the evidence class
changes. `quotabot verify` reports both forms as a failed `provider_drift`
check: normal
last-trusted fallback keeps state `cached`, while the no-window legacy form uses
the existing `error` state.

A source-class transition starts a new drift baseline rather than comparing
unlike evidence. This prevents an account-wide live read and a machine-scoped
fallback from being treated as interchangeable history.

When a provider legitimately changes a quota shape and ordinary admission
cannot establish a new baseline, recovery is explicit and exact:

```text
quotabot verify --recover-drift=PROVIDER --account=EXACT_ACCOUNT --yes
```

The command first requires an active drift or legacy quarantine for that exact
provider/account. It then performs one targeted provider metadata read and
requires exactly one matching row to pass the registered source contract, the
full live verification checks, and the stricter cache trust boundary. Failed,
stale, malformed, expired, future-dated, duplicate, or wrong-account evidence
cannot recover a baseline. The final replacement is serialized with the same
provider/account evidence lock and is refused if a newer cache or drift
observation appeared after the live read began. Only that snapshot baseline and
its older matching drift diagnostic change. History, analytics buckets,
profiles, preferences, leases, credentials, and every other account remain
untouched. This is quota metadata traffic only and makes no model call.

### Provenance design basis

This contract follows the W3C PROV guidance to make provenance explicit and
machine-readable, then apply domain-specific validation constraints. quotabot
uses a deliberately smaller quota-specific vocabulary and does not claim full
PROV-DM conformance.

- [W3C PROV Overview](https://www.w3.org/TR/prov-overview/), W3C Working Group
  Note, published 2013-04-30, accessed 2026-07-10.
- [W3C PROV Primer](https://www.w3.org/TR/prov-primer/), W3C Working Group Note,
  published 2013-04-30, accessed 2026-07-10.

## Manual entries

- Source: the user's own local entries under quotabot's per-user config
  directory, managed with `quotabot manual set/list/remove`.
- Required fields: provider id, used count, limit, and reset time. Optional
  fields include display name, account, plan, and window label.
- These entries are self-reported. quotabot never invents or refreshes them, does
  not write them into measured analytics history, and marks their snapshots with
  `source_class: "manual"` plus the legacy `source: "manual"` hint so routers
  can treat their confidence differently from live adapter telemetry.

## Codex (OpenAI)

In 0.11.21, the `activity --codex-account` command is a separate account
metadata read. It uses the configured file-backed ChatGPT login and its
account selector for one bounded, redirect-disabled GET to
`https://chatgpt.com/backend-api/wham/profiles/me`. It honors quotabot's
disconnect marker and credential-scoped profile cooldown. A missing or expired
login returns a diagnostic. The command never launches the host app or
rotates its credentials. It extracts provider-dated daily token counts and
the source stats timestamp. Those counts have no bearing on available quota.
See the [source and validation record](research/2026-12-01-omarchy-activity.md#portable-producers-to-validate).

- Source (authoritative, cross-device): `GET
  https://chatgpt.com/backend-api/wham/usage`, the same endpoint the CLI's own
  status view polls. Auth is tried in priority order: the OAuth access token
  Codex stores in `CODEX_HOME/auth.json` (default `~/.codex/auth.json`), then
  quotabot's own refreshable grant
  from `quotabot login codex` when that token is expired (the idle-machine path).
  The `chatgpt-account-id` header is read from `auth.json` only with that host
  token. An independent grant may represent another account and never inherits
  the host selector. quotabot never writes the host auth file.
  Each non-null `rate_limit.primary_window` or `secondary_window` carries
  `used_percent`, `reset_at`, and `limit_window_seconds`; the duration, not the
  slot name, determines the normalized label. Current Pro responses can put one
  weekly pool in `primary_window` and explicitly set `secondary_window` to null.
  That null is an absent pool, not a malformed response. Admission flags
  (`allowed`, `limit_reached`) say whether ChatGPT will take a new request.
  `spend_control.reached: true` is the same veto for a workspace credit cap.
  The cap's limit, used, and remaining amounts are not included quota and do
  not change `used_percent`. `rate_limit_reached_type.type` is the same kind of
  veto when it names `rate_limit_reached`, a workspace credit depletion, or a
  workspace usage-limit denial. `unknown`, an absent field, and JSON null leave
  the window admission alone. An unreadable type rejects the observation.
  Credit balances still do not become included quota. A valid negative becomes `request_admission: denied` and vetoes advice and
  reservations while preserving the measured percent. They are not a second
  encoding of `used_percent`. A Plus weekly window at
  100% used with `allowed: true` is a live spent observation. Internally
  contradictory flags (`allowed` equal to `limit_reached`) still reject the
  payload. `plan_type` is display
  metadata only. Response email is ignored for evidence identity. Host reads
  use a full irreversible `credential:<sha256>` identity derived from the
  stable ChatGPT account id, with refresh-token and access-token fallbacks for
  older host files. A quotabot grant keeps one stamped opaque identity across
  token rotation. Replacing an account or grant therefore cannot inherit the
  prior credential's cache or drift evidence. Raw credentials and account ids
  are never serialized. This is a metadata read, so it costs no tokens.
- Model-scoped pools: `additional_rate_limits` is a sparse list of named limits,
  currently including GPT-5.3-Codex-Spark on observed Pro accounts. Each named
  row becomes a `model_quotas` overlay reduced to its tightest valid window and
  keeps that window's duration-derived label. A matching model must satisfy both
  shared and scoped gates; unrelated Codex models still inherit the shared
  account window. The list is admitted atomically: if a present container or any
  row, name, flag, duration, reset, or percentage is malformed, quotabot rejects
  the fresh observation and serves trusted cache evidence when available.
- Banked resets: the same response carries
  `rate_limit_reset_credits.available_count` - promotional off-cycle full
  resets that refresh the active windows and weekly reset date. They are not
  cash, purchased credit, or API credit. quotabot exposes the count under the
  stable structured
  `reset_credits_available` field and surfaces it prominently: a green
  "N banked resets available ... redeem now" line in `doctor` and `top`, a green banner
  on the desktop card, and a "Reset available" notification. It is a fresh-read
  signal (never asserted from stale or drifted evidence), and it is display only;
  quotabot never redeems one.
- Window restructure: OpenAI has been observed collapsing the separate 5 hour
  and weekly buckets into a single weekly window. Only that exact transition,
  where `5h` disappears while `weekly` survives, bypasses the missing-window
  drift check. Losing `weekly` remains drift regardless of reset timestamps, so
  a parser regression cannot make a short pool look like the only binding cap.
  The valid collapse is admitted instead of being held behind the
  pre-restructure snapshot (which would keep reporting a spent old window as
  current). A surviving window's own value still passes the reset-monotonicity
  and re-rating checks, so an implausible number is still caught.
- No session fallback: Codex rollout files mix rate-limit events with prompts
  and model responses. quotabot never opens them. If account-wide metadata
  cannot be read, Codex is unavailable with a login repair step instead of a
  this-machine estimate.
- Profiles saved by an older release with a Codex plan, email, or other
  response label in the account filter remain fail-closed and are flagged for
  editing. quotabot never silently widens an exact account filter.

## Claude (Anthropic)

- Credential-policy boundary, checked October 12 UTC: Anthropic's
  [authentication and credential-use policy](https://code.claude.com/docs/en/legal-and-compliance#authentication-and-credential-use)
  restricts third-party Claude.ai login and credential/token handling. Its
  storage documentation does not establish permission for an external quota
  reader, and no quota-only exception was found. Compatibility of the existing
  host-token reuse and locally stored grants remains unresolved. Metadata-only
  reads and local ownership are technical properties, not provider authorization.
  Expanded discovery and new OAuth/grant work are deferred pending a supported
  path or provider confirmation. This records policy evidence without making a
  legal determination or silently changing shipped authentication. See the
  [dated review](research/2026-10-11-next-quality-review.md#october-12-credential-policy-review).

- Billing boundary, checked October 11: [monthly API credits](https://support.claude.com/en/articles/17154008-monthly-api-credits-for-max-and-team-plans)
  belong to a linked Console organization and are separate from OAuth plan
  limits. This collector does not measure that credit balance. Credit eligibility
  or a green subscription bar cannot establish API-key access, remaining credits,
  or disabled paid continuation.

- Successful reads with provider-proven account identity can share the exact
  admitted capture across commands for 20 minutes by default. The scope is the
  current credential generation; different credentials do not share a read
  guard merely because they might represent one subscription. Configure
  `QUOTABOT_MIN_LIVE_INTERVAL` from 0 through 60 seconds to override that
  window, or pass `--fresh` to bypass successful sharing. Neither bypasses
  provider backoff. Other providers keep a 30 second share. Original
  capture time, reset validity, drift, canonical evidence, and current credential
  discovery are checked before reuse. `shared_from_capture_at` distinguishes
  this recent live evidence from stale fallback. A shared read makes no usage
  or companion-profile request and adds no analytics sample.

- Opt-in session projection, checked 2026-10-22 against the
  [Claude Code status-line contract](https://code.claude.com/docs/en/statusline):
  `quotabot claude-status` reads one JSON payload from stdin and writes
  `quotabot/projections/claude_status.json`. The allowlist is
  `rate_limits.five_hour` and `rate_limits.seven_day`, each with
  `used_percentage` and `resets_at`, plus the local time those values were
  first observed. Gateway `spend_limit` is not a plan window. Any other
  `rate_limits` key rejects the payload and leaves the previous file unchanged.
  Transcripts, paths, cost, context, model, and session identifiers are dropped
  before the write. Stdin is limited to 64 KiB. A payload with no `rate_limits`
  object does not erase a previous file. A present `rate_limits` object with no
  current plan window deletes the file. Repeated identical values do not refresh
  the observation time. A reset at or before the local clock, or farther ahead
  than the documented window plus ten minutes, is not stored as capacity.
  Quota collection, routing, and the OAuth account cache do not read this file.
  It is not `authoritative_live` and it does not prove idle-machine freshness.
  The command does not write `~/.claude` and does not launch claude.

- Source: `GET https://api.anthropic.com/api/oauth/usage`, with a companion
  `GET https://api.anthropic.com/api/oauth/profile` metadata read using the same
  credential when current account-pool or plan evidence is needed. Both are
  zero-usage-token metadata reads, not model calls.
- Auth, in priority order: the OAuth access token Claude Code stores in
  `~/.claude/.credentials.json` under `claudeAiOauth.accessToken` (used while its
  `claudeAiOauth.expiresAt` is still in the future), then quotabot's own
  refreshable grant from `quotabot login claude` when the host token is missing
  or expired. Both are sent as a bearer token with the
  `anthropic-beta: oauth-2025-04-20` header and
  `User-Agent: claude-code/2.1`. An unrecognized agent is placed in a separate
  429 bucket on this metadata route, so the same bearer never returns the
  account windows. That prefix is the one captured for this endpoint through
  September 2026. quotabot never writes the host
  credentials file.
- Current responses provide a `limits` array with shared weekly rows, an
  optional session row, and model-scoped weekly rows, each carrying a percent.
  Weekly rows also carry ISO `resets_at`. A current session row may omit
  `resets_at` (JSON null); that is a 5h window with unknown reset, not a reason
  to drop the live weekly bar or to quarantine the observation as "5h reset
  disappeared". An explicit JSON null `five_hour` means this plan has no
  session pool. The card keeps the weekly window and scoped rows such as Fable
  and does not invent a 5h bar. Drift treats that admitted weekly-only card as
  a known omission, the same way a disabled Antigravity five-hour bucket is
  omitted. Losing the weekly window is still drift. A body that leaves the
  `five_hour` key out entirely is rejected, so an omitted session cannot hide
  a tighter pool.
  Older responses expose equivalent `five_hour`, `seven_day`, and per-model
  blocks with `utilization`. Those remain a compatibility fallback when the
  combined observation proves the weekly pool. An explicit null `five_hour`
  on that older shape is the same absent session pool, not a malformed block.
  A missing `five_hour` key on that shape still fails closed. Legacy
  `seven_day_sonnet` is a model quota on that fallback, same as
  `seven_day_opus`. `seven_day_routines`, `seven_day_claude_routines`,
  `claude_routines`, `routines`, `routine`, `seven_day_cowork`, and `cowork`
  are one Routines model quota, using the tighter percent when more than one
  alias is present. A generic `routines`, `routine`, or `cowork` value counts
  only when it has `utilization`. That lane does not replace the shared weekly
  bar. `seven_day_oauth_apps` is recognized and ignored, so it cannot reject
  the read or stand in for the weekly pool. None of those blocks reject the
  5h and weekly rows. A `weekly_scoped` row may name its pool with `scope.surface` when
  `scope.model` is absent. A present but unusable `scope.model` still rejects
  the row. Admission is
  atomic for the canonical rows: every recognized `limits` row and every present
  known legacy block must be structurally complete, so a valid session or Fable
  row cannot survive a malformed sibling. A null optional legacy Opus block means
  that scoped pool is absent. When the authoritative `limits` array is present,
  additive non-account root blocks that ship alongside it - usage-credit `spend`,
  `extra_usage`, and per-model or rotating codenamed weekly windows - are
  tolerated rather than failing the whole `/usage` response; the strict
  unknown-root-block guard applies only to the older response shape that has no
  `limits` array. Model-scoped rows gate only the matching model and never become
  provider-wide binding windows.
- The companion profile response can provide current Max, Pro, Team Premium, or
  Team Standard entitlement when the usage response omits `subscription_type`.
  It can also identify whether independently successful credentials point at
  the same live subscription pool. Valid account and optional organization IDs
  are combined and irreversibly hashed for that live deduplication check. Raw
  provider account and organization IDs are not stored or emitted. If several
  credentials succeed but any live pool identity is unavailable, quotabot
  fails closed to one routable success and marks the other successes
  unavailable rather than double-counting one plan. When profile identity
  succeeds, that stable opaque pool hash becomes the snapshot account key used
  consistently by cache, drift, leases, and routing. A credential fingerprint
  is the fail-closed account-key fallback only when profile identity is
  unavailable.
- Fable 5 and 5.1 are admitted to the model registry as quota-backed only when the current
  usage response contains a live scoped Fable row and current provider metadata
  from that usage read or its same-credential companion profile read, captured
  on or after July 20, 2026 UTC, carries an explicit Max or Team Premium
  entitlement. Its effective
  gate is the tighter of that scoped pool and the shared Claude binding window.
  A missing or expired Fable row fails closed for Fable without making unrelated
  Claude models unavailable. The local Claude credential's `subscriptionType`
  is serialized
  as `plan_evidence_source: "host_credential"` for diagnostics, but it can
  outlive a downgrade and never satisfies `budget=quota`. Only current
  `provider_metadata` evidence from one of those provider reads at or after the
  policy boundary can prove included entitlement or a credit-backed plan
  classification. Pro, Team
  Standard, host-label-only, and plan-unknown rows remain visible under the
  unrestricted budget; the catalog never invents a balance or spend class from
  plan policy.
- Beginning July 20, 2026, Anthropic says Fable 5 and Fable 5.1 use up to 50%
  of the regular shared weekly limit for Max, Team Premium, and premium legacy
  seat-based Enterprise. Pro, Team Standard, Enterprise Standard, and
  usage-based Enterprise use pay-as-you-go credits. This dated entitlement
  policy is not a hardcoded quota value or expiry; runtime balance still comes
  only from the live scoped row. Generic Enterprise stays outside the quota
  budget until provider metadata can distinguish its seat type. See Anthropic's
  [current Fable plan guide](https://support.claude.com/en/articles/15424964-claude-fable-models-on-your-plan).
- This live response supplies the current-window bars and reset times shown by
  the in-CLI `/usage` command. Additive extras on that same response (`extra_usage`,
  usage-credit `spend`) can appear as display-only detail lines; they are not
  account windows. `/usage` can also show a separate approximate contribution
  breakdown based on local sessions; quotabot does not use that this-machine
  section as account-wide quota or burn evidence.
- The usage response alone does not expose a stable account id. When companion
  profile identity is unavailable, Claude snapshots use a full, irreversible
  `credential:<sha256>` identity derived locally from the credential generation,
  with the provider name as a domain separator. A valid profile account plus
  optional organization identity instead produces a stable opaque pool hash
  used for the successful snapshot's account key. Raw provider IDs,
  access tokens, and refresh tokens never enter quota output, cache, drift
  records, or history. quotabot's own grant preserves its opaque credential
  fallback across refresh-token rotation. A replacement credential cannot
  inherit another credential's fallback evidence unless current profile
  metadata independently proves that both belong to the same provider pool.
  Profiles saved by an older version with a Claude plan such as `max` in the
  account filter remain fail-closed and are flagged for editing; quotabot never
  silently widens an exact account filter.
- An owner-only local store retains at most 32 opaque credential-to-pool
  associations. It can recover that exact credential's last-known cache after
  a failed read in a new worker or process. It cannot prove a live account,
  plan, entitlement, or balance. A successful usage read without a current
  profile stays credential-keyed; it never duplicates its old pool as a second
  available account. Older completions cannot overwrite newer associations.
- The host token only refreshes while Claude Code runs on this machine, so on an
  idle machine it eventually expires. quotabot then refreshes its own grant if
  connected. If neither token works and the desktop history sample below is
  missing or too old, it reports the token as expired (pointing at `claude` or
  `quotabot login claude`) and the cache serves the last trusted value marked
  stale. Those repair strings describe the existing implementation; they do not
  establish provider permission or recommend a new grant. Follow the current
  Claude policy boundary above before further authentication work.
- When the host access token is more than five minutes past expiry and no
  quotabot grant is connected, collection reads the Claude desktop app's
  `plan-usage-history.json` (the desktop user-data file). `sd` is the seven-day
  utilization and `fh` is the session utilization from the desktop app's own
  usage read. The file has no reset time and does not store model-scoped rows
  such as Fable, so a Fable percent still requires a live `/usage` body.
  When this account's quota history still has a live weekly reset, quotabot
  steps that boundary forward by seven days so a spent week can say when it
  returns. A session reset is not invented, and an account with no live weekly
  reset stays without one.
  A sample newer than 36 hours that contains a seven-day percent is shown for
  that host account. A missing session percent is omitted. A live OAuth read
  still wins when a token can be used. The desktop row is
  `this_machine_fallback` and `per_machine`. It is not `authoritative_live`.
  Routing confidence is multiplied by 0.7. It does not prove idle-machine
  freshness or usage on another device. quotabot never writes this file.

## Grok (xAI)

- Host account: the exact first-party OIDC/external scope in
  `~/.grok/auth.json`, issued by `https://auth.x.ai` for the supported public
  Grok CLI client. Personal principals are `principal_type` `User` or omit the
  type; a personal row may still carry `principal_id` and `team_id`, which do
  not select the Team quota pool. Team principals require `principal_type`
  `Team` with matching `principal_id` and `team_id`. Personal and team
  principals produce separate opaque pool identities. Email is not a quota pool.
  API-key, customer-issuer, staging and
  legacy WebLogin records do not select this transport; legacy users receive an
  explicit re-login step. A `cursor::session` record issued by `cursor.com` is
  a Cursor product session, not this xAI account, and its bearer is not sent
  to the Grok billing host.
  Old email-based Grok profile filters remain exact and can require reselection;
  they are never widened to a newly proved account.
- A usable host read starts independently of optional quotabot grant resolution.
  Owned grants are discoverable without a host auth file. Each must prove its
  current principal with the same token through
  `GET https://cli-chat-proxy.grok.com/v1/user?include=subscription` before
  billing. A stored opaque association is for failed-read cache lookup only.
  Multiple credentials join a pool only with matching current typed identity.
  Only an explicit 401 permits an authorized same-pool credential fallback;
  403, 429, and service errors retain their own recovery state.
- Live usage: `GET
  https://cli-chat-proxy.grok.com/v1/billing?format=credits` with bearer auth,
  `X-XAI-Token-Auth: xai-grok-cli`, the same principal's user id,
  `x-grok-client-version`, and `x-grok-client-mode: interactive`. The version
  is the installed Grok CLI `version` from `GROK_HOME/version.json` or
  `~/.grok/version.json` when that file names a numeric version; otherwise it
  is the current stable CLI version `1.0.46`. Reads reject redirects and cap
  response bodies before accumulation. The modern JSON
  `config.creditUsagePercent` and typed `currentPeriod` yield the included
  weekly or monthly window. Proto3 omits a zero `creditUsagePercent`. A valid
  `currentPeriod` with that field absent is 0% included usage for the new
  window. A present invalid percent, an invalid period, or a product
  `usagePercent` that is positive or unusable is not that zero and never
  falls back to deprecated cents. Product rows report `usagePercent`. A row
  that instead reports `creditUsagePercent` is that same breakdown figure, so
  a mislabeled positive row cannot confirm an empty pool. A `productUsage`
  value that is present and is not a list of objects is unusable and is not
  that zero. JSON null means the breakdown is absent. An explicit product
  `usagePercent` of 0 agrees with the omitted aggregate. A present aggregate
  remains the included percent; a higher product breakdown is not a second
  copy of the shared pool. Deprecated included
  `monthlyLimit`/`used` fields are considered only when modern fields are
  absent. Prepaid, on-demand, product breakdowns and history never increase
  remaining included quota.
  This follows the [current first-party billing client](https://github.com/xai-org/grok-build/blob/2bdd1d6a6369de0e8c68132ea4539e9abd9e14a8/crates/codegen/xai-grok-shell/src/extensions/billing.rs).
- A plan name requires provider metadata. Missing plan evidence remains unknown.
  The old gRPC parser stays covered by historical fixtures, but runtime failures
  do not fall back to that transport. There is no inference or usage-token cost.
- Not monotonic: xAI can revise the pool percent downward mid-window without a
  reset (observed live: 100 to 73 under the same reset time, consistent with
  re-rated compute charges or a grown allowance). quotabot mirrors the number
  Grok's own usage page shows; burn analytics treat a decrease as recovery, so
  it cannot poison burn-rate or runway estimates.
- Billing and optional user discovery have separate persistent cooldown scopes.
  A quota-endpoint throttle is not evidence that included quota is spent.

## Antigravity (Google)

State lives in the Antigravity globalStorage SQLite database at
`~/AppData/Roaming/Antigravity/User/globalStorage/state.vscdb`, read with the
`sqlite3` package's hook-managed bundled native library.

- Account and plan: the `antigravityAuthStatus` key holds JSON with the email
  and a base64 `userStatus` protobuf; the adapter decodes the plan tier from it.
- Auth, in priority order: quotabot's own grant from `quotabot login
  antigravity` (preferred); otherwise the Antigravity IDE's own refresh token,
  recovered from the `antigravityUnifiedStateSync.oauthToken` key (a protobuf
  wrapping a base64-encoded inner protobuf; `findEmbeddedToken` peels the layers)
  and refreshed via Antigravity's public OAuth client, so a live read works
  whenever the IDE is signed in without any explicit `login antigravity`; then
  the IDE's short-lived access token; then the `agy` CLI OS-keyring grant
  (`gemini` / `antigravity` in Windows Credential Manager, macOS Keychain, or
  Linux secret-service), refreshed with Antigravity's public OAuth client; then
  the Gemini CLI token in `~/.gemini/oauth_creds.json` (and the same filename
  under `~/.gemini/antigravity-cli/` when present), then the agy CLI file
  `~/.gemini/antigravity-cli/antigravity-oauth-token` when the OS keyring tool
  is unavailable. The quota endpoint only
  accepts a token minted by Antigravity's own client, so the Gemini-CLI file
  token returns 403 and is a last resort; the IDE refresh token and the `agy`
  keyring grant use the right client, so a signed-in IDE or `agy` CLI is enough
  without `login antigravity`. quotabot never writes those host credential
  stores.
- Live usage: the quota endpoint only accepts tokens minted by Antigravity's own
  OAuth client and an onboarded project, so `login antigravity` uses that public
  client and the adapter runs `:onboardUser` (retried) to provision the project,
  then calls the daily Cloud Code API that `agy` uses
  (`https://daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist`, then
  `:retrieveUserQuotaSummary`, then `:fetchAvailableModels`). The grouped
  summary is the pool Antigravity spends: named Gemini and Claude/GPT groups,
  each with a weekly bucket and a five-hour bucket carrying
  `remainingFraction`, `resetTime`, and a `window` of `weekly` or `5h`. When
  the Cloud Code summary omits active resets (for example untouched 100%
  buckets) or a pure `agy` CLI host lacks a direct Cloud Code load response,
  the adapter may consult the first-party `agy usage --json` subcommand (with a
  zero-token and zero-turn check: `num_turns == 0` and
  `usage.total_tokens == 0`, bounded timeout and byte cap), normalizing minor
  refill fractions above `1.0` (up to `1.05`) to `100%` remaining and
  preserving untouched-only named pools, or fall back to `:fetchAvailableModels`.
  When a live Antigravity snapshot retains at least one open named pool,
  `check`, MCP availability/headroom tools, `report`, `verify`, and `alerts`
  treat that open pool as partial availability rather than full exhaustion. When
  `window` is absent, a bucket id or display name identifies the five-hour
  bar only by a bounded `5h` token, such as `gemini-5h` or "five hour". A
  model id such as `gemini-2.5h`, or an allowance id such as `15h`, is not
  that bar. A bucket with `disabled: true` is not the active limiter and is
  omitted, so a non-binding five-hour fraction cannot become the account's
  five-hour bar. When that omission leaves the weekly window and drops the
  five-hour window, the fresh weekly reading is admitted. A missing weekly
  window is still drift, and the surviving weekly window still has to move
  like a normal consume-then-reset pool.
  An older summary with no `window` field keeps one row per model display
  name, the tighter of that model's caps, and the account card shows the
  tightest in-horizon row as one weekly window. A summary request is not sent
  until `loadCodeAssist` or onboarding has produced a project, because an
  empty summary body can report a stale full balance. The
  non-prefixed `cloudcode-pa.googleapis.com` host reports `remainingFraction`
  1.0 for those Gemini buckets, which is the Cloud Code Assist allowance, not
  the shared `agy` pool, so it is not used. These are quota metadata calls, not
  generation, so they cost no tokens. Until typed shared pools, the account card
  shows one `5h` and one `weekly` window: the most-constrained active bucket
  of each kind. That card is the tightest pool, not a single allowance. Model routing
  still follows the named group: `Gemini Models` covers Gemini catalog ids,
  and `Claude and GPT models` covers catalog ids whose keys start with
  `claude` or `gptoss`. A spent
  Gemini weekly window does not spend the Claude/GPT pool. When two to eight
  current named pools disagree, doctor, top, and the desktop card name that
  split. The suggestion names the open pool and any spent pools, and does not
  call the whole provider free. A longer table stays off the glance as
  individual bars. When more than eight current rows share a used percent at
  least one point tighter than every grouped summary window, and at least two
  rows share that percent, quotabot adds a `models` window at the cluster's
  used percent. Provider headroom follows that window, so a zeroed five-hour
  summary cannot read as 100% free while those models are in use. The grouped
  summary windows remain. The suggestion then says an open model pool remains
  while the account card is tighter. Per-model
  `fetchAvailableModels` rows remain model-facing gates and are never added
  together. A present `isExhausted` that is not a boolean rejects that live
  table. `isExhausted: true` on a row with a reset is 100% used, even when
  `remainingFraction` still reads full.
  Non-metered helper models the model catalog lists alongside real ones - tab-completion
  and chat models that carry no reset window - are skipped rather than rejecting
  the whole table. A metered row (one that carries a reset window) whose fraction
  is unparseable still rejects the live table so a hidden sibling cannot overstate
  account headroom, and the adapter then fails soft to its documented fallback
  instead of mixing partial live rows. The provider can also add or remove
  otherwise valid model rows between reads as rollout and account availability
  change. A removed row no longer quarantines every surviving Antigravity quota;
  surviving rows still receive reset and monotonicity validation, while an empty
  or malformed live table still fails closed. A malformed grouped summary does
  not fall back to the model catalog for account windows.
- The local `userStatus` cache is this-machine state. It is used for account and
  plan discovery, and as an offline last-known fallback when live quota is
  unavailable. A successful live read is preferred and is not overridden by local
  settings data; local fallback snapshots are classified
  `this_machine_fallback` and marked `per_machine`.
- Cloud Code request failures retain only a fixed method name, sanitized HTTP
  status, and parsed `Retry-After` delay. Response bodies and raw exception text
  are never stored. A 401 or 403 keeps the local fallback with reconnect
  guidance; a timeout, 429, or 5xx remains failed live evidence so last-trusted
  server quota can stay visibly stale and the adaptive refresh can back off.
- The Code Assist `currentTier` field reports `free-tier` even for paid
  accounts, so it is not used as a plan signal. When `loadCodeAssist` includes
  `paidTier`, that name is the plan (for example Google AI Pro). When the quota
  endpoint returns nothing the adapter says so honestly rather than mislabeling
  the account as free.
- A reset beyond eight days out (a week plus a day of buffer) on the
  `fetchAvailableModels` fallback parser is treated as an indeterminate
  balance and not asserted as a window. The grouped summary already names
  weekly versus five-hour, so that path does not guess cadence from the reset
  delta.
- The adapter constructs the SQLite path cross-platform (Windows APPDATA, macOS
  Library, Linux XDG) and scans Antigravity profile directories. Each active
  account gets its own live read when a matching account grant, active CLI token,
  or IDE token is available; per-account cache files are used only while the
  account remains present in the active local profile set.

## Authentication

Codex reuses the OAuth access token Codex stores locally for the ChatGPT usage
endpoint and fails closed with a login repair when no account-wide read
succeeds. It never opens mixed-content session files. Claude reuses the token
Claude Code stores. All four of Claude, Codex, Grok, and
Antigravity can run two ways:

- Opportunistic: reuse the token the CLI or IDE currently holds for the bounded
  provider operations documented above. This is live only while the credential
  remains usable.
- Connected implementation: after `login claude`, `login codex`, `login grok`,
  or `login antigravity`, quotabot holds its own OAuth grant and refreshes silently.
  Claude compatibility with the current provider credential policy remains
  unresolved, as documented in the [Claude boundary](#claude-anthropic); this description
  is not a recommendation to create new Claude grants.
  All work without manual cloud project setup. Antigravity performs its
  provider-required account onboarding request automatically. Grok uses the
  device-code flow; Antigravity and Codex use a loopback plus PKCE
  authorization-code flow against the provider's public client (Codex on a
  fixed loopback port); Claude uses a PKCE authorization-code flow whose
  platform callback shows a `code#state` value to paste back. The token
  exchange POSTs JSON to `https://platform.claude.com/v1/oauth/token`.
  Override the public client id with `QUOTABOT_ANTHROPIC_CLIENT_ID`,
  `QUOTABOT_OPENAI_CLIENT_ID`, or
  `QUOTABOT_GOOGLE_CLIENT_ID`/`QUOTABOT_GOOGLE_CLIENT_SECRET`. Claude and Codex
  both rotate single-use refresh tokens, and these grants are independent of the
  host apps: quotabot refreshes only its own grant and never writes the host
  credential files, so a refresh here never consumes or invalidates the host
  app's token. quotabot's tokens live under the per-user config
  directory. A new or rotated grant is not written unless owner-only directory
  and file permission hardening succeeds on POSIX or Windows. A grant can be
  stored as the provider default or in an account-scoped slot; the account slot
  filename uses a hash rather than the raw email. Grok derives the account slot
  from the device-login id token when present; Antigravity resolves it from
  Google's userinfo endpoint after OAuth exchange. Rotated refresh tokens are
  persisted on every refresh.

Grok can discover stamped quotabot grants independently, then verifies their
principal through provider metadata. Antigravity discovers accounts through its
supported IDE, CLI/keyring and grant paths. A grant's saved account label never
proves that it may reuse another credential's quota pool.

`quotabot logout` is a provider-wide local disconnect, not a host-app logout. It
removes quotabot-owned grants and records an owner-only marker that makes all
four adapters ignore host and quotabot credentials for every account. Host
credential files remain unchanged. Only a successful explicit quotabot login
clears the marker; refresh, failed login, and cancelled login do not. An
unreadable or non-regular marker entry fails closed without trying credentials.

## Kiro (agentic CLI + IDE)

- Source class: `passive_local_evidence`.
- Credit-based (interactions/credits). Individual client displays can combine
  monthly plan credits with prepaid add-on credits, so a local aggregate is not
  assumed to be included quota or decomposed without provider field evidence.
  Add-on credits roll over and have their own expiry semantics. See Kiro's
  [add-on credit documentation](https://kiro.dev/docs/billing/add-on-credits/).
  Local state is under ~/.kiro or platform globalStorage (state.vscdb /
  data.sqlite3 like other VS Code forks).
- Opportunistic read of local credits/usage. It remains outside the verified
  included-quota provider set and cannot satisfy `budget=quota` or quota stretch.
  Passive "installed" report even after subscription cancel (e.g. Kiro CLI left
  behind).
- Adapter falls back gracefully; no live API required for basic robustness.
- Only the exact `kiro.resourceNotifications.usageState` child inside the
  `kiro.kiroAgent` row is projected into quota evidence. Unrelated agent state,
  including quota-like or content-shaped root fields, is never traversed for
  usage or freshness.
- Quota `as_of` is a safely parseable update time owned by the row that carries
  quota. Without one, the value remains visible but unverified and cannot route;
  unrelated writes to the shared database or WAL never establish freshness.
  Timestamped evidence older than one hour is retained stale and cannot route.
- Enterprise overage exports are delayed administration data, not a live
  individual balance. The adapter does not collect them or automate Kiro's
  interactive `/usage` command.

## Cursor (agentic IDE)

- Source class: `passive_local_evidence`.
- Cursor's current usage model has separate monthly Cursor Models and Other
  Models pools. They are not one interchangeable monthly balance. See Cursor's
  [Models and Pricing documentation](https://cursor.com/docs/models-and-pricing).
- Local data is read from Cursor's `globalStorage/state.vscdb`. Cursor 3.x
  persists bounded membership metadata there, but not the current used and
  remaining values for either quota pool.
- The adapter passively recognizes exact `cursorAuth` membership, subscription
  status, and membership-owner rows. It accepts a recognized current plan only
  when the stored owner exactly matches the subject of the existing local
  Cursor access-token JWT. Only that subject claim is consulted. The token and
  owner identifier are never logged or serialized.
- A detected Cursor 3.x plan is diagnostic host-credential evidence, not live
  entitlement or quota evidence. It carries no quota windows, remains
  unroutable, and directs the user to Cursor Settings > Usage for the current
  Cursor Models and Other Models balances. The adapter does not call Cursor's
  private DashboardService RPC.
- Older exact usage, credit, plan, and account rows remain an opportunistic
  compatibility source when a local Cursor build persists them. JSON strings
  and blobs are accepted, but these legacy rows are not interpreted as the
  current two-pool Cursor 3.x quota model.
- Quota `as_of` follows the rows that supply the selected windows. Identical
  copies use their newest safe timestamp, while the oldest selected window sets
  provider age. A row without an embedded quota timestamp remains visible but
  unverified; whole-database and WAL modification times are unrelated shared
  state and never make it current. Timestamped evidence older than one hour
  remains stale until Cursor refreshes its usage view.
- Duplicate emails can still label compact route, notifications, and group
  headers when "Show account names" is on, so two accounts are never ambiguous
  there. Collapsed quota cards keep the provider name; opened detail shows the
  account, including short credential digests. Single-account labels remain
  hidden at a glance.
- Cursor's supported team Admin API can report current-cycle on-demand spend and
  effective limits, but it does not document the current on-demand-enabled
  toggle, its enforcement can lag, and pooled Enterprise limits have different
  semantics. quotabot does not request an admin key or call this endpoint today.

## Windsurf / Devin (Codeium / Cognition)

- Source class: `passive_local_evidence`.
- Now branded Devin Desktop (IDE) and Devin CLI. Agentic Cascade uses daily +
  weekly quota.
- Local passive (IDE/Desktop): ItemTable key
  `windsurf.settings.cachedPlanInfo` plus related Windsurf/Codeium/Devin
  usage, quota, account, and plan rows in `globalStorage/state.vscdb`.
- Paths covered: Windsurf, .codeium/windsurf, Devin (Roaming/Devin, Local/devin
  etc).
- The adapter accepts JSON state stored as strings or blobs, normalizes
  daily/weekly quota evidence from direct percent fields or nested quota maps,
  carries reset timestamps when present, and surfaces account/plan labels when
  local state includes them.
- Quota `as_of` uses the same row-owned embedded timestamp rule as Cursor.
  Missing-time evidence is visible but unverified, and timestamped evidence
  older than one hour remains stale until Windsurf or Devin refreshes its usage
  view.
- CLI-only installs (devin CLI): passive detection via `config.json` /
  `credentials.toml` (no rich daily/weekly cache). Shows as "cli" or org
  snippet.
- The adapter does not invent usage from undecodable raw blobs; free tier, no
  subscription, missing cache, and CLI-only cases stay graceful detection-only
  results. For live numbers when only CLI: check app.devin.ai.
- Self-serve prepaid on-demand balance, sharing, and auto-reload are documented
  only in provider Settings. Public Devin billing APIs cover different
  Enterprise ACU surfaces. quotabot does not scrape the UI, reuse browser
  cookies, or treat a legacy generic `credits` row as proof of current prepaid
  balance, auto-reload state, or a hard spend ceiling.

## Local runtimes (Ollama, LM Studio, ...)

Locally executed runtimes have no remaining budget to spend, so they carry no
quota windows and are never shown as a usage bar. Instead the adapter reports
what the runtime has: installed inventory, which models are loaded in memory,
and loaded-residency evidence. Loaded state proves that a model is ready in
memory, not that it is currently computing.
They are marked `kind: local`, sort below the cloud services, and are used as a
reachable routing fallback while the daemon is up. A local runtime is
shown only when reachable; when it is off the provider is dropped, and it is
never served from cache (a cached "available" would mislead when the daemon is
actually down). All three built-in runtime adapters emit
`source_class: "local_runtime"`.

When at least one reachable runtime exposes an on-device model, the collector
also reads passive machine memory metadata. Human output leads with the loaded
model, its actual running context, and model GPU-resident bytes. Installed count
and disk size remain inventory detail. Host RAM, GPU memory, and optional GPU
activity are labeled `Local host` and are never attributed to a model or
runtime. Where total and free capacity are both known, quotabot derives the used
bytes and percentage; this is memory pressure, not GPU compute utilization.
Linux uses `/proc/meminfo`; Windows
uses the local `Microsoft.VisualBasic.Devices.ComputerInfo` memory API with
`Win32_OperatingSystem` as a compatibility fallback, both inside one bounded
system Windows PowerShell process; macOS uses `/usr/sbin/sysctl hw.memsize` and
`/usr/bin/vm_stat`. On Windows and Linux, an installed NVIDIA driver can add its
largest single GPU and current device utilization through a bounded `nvidia-smi`
query. Without `nvidia-smi`, Windows adds GPU name and count from
`Win32_VideoController`, with memory and utilization left unknown. Its
`AdapterRAM` property is a 32-bit compatibility value, and an aggregate GPU
Engine counter cannot describe the selected device. Neither is used for model
fit or per-device activity. Separate GPU memory pools are never summed. The read is cached for
30 seconds, has bounded output and deadlines, and fails soft. It does not load a
model, reserve memory, execute inference, or measure throughput.

For a cold model with an installed byte size and Ollama architecture KV
metadata (`kv_bytes_per_token`) when a target context is supplied, quotabot
estimates required memory as installed weights plus F16 KV cache at the
requested context plus 64 MiB runtime overhead (`weights_and_kv_cache`,
accounting for hybrid per-layer `head_count_kv` arrays and
`sliding_window_pattern`). Without KV metadata or a context target, it falls
back to the file size plus the larger of 25 percent or 512 MiB (`size_only`).
Each observed memory
pool retains a reserve of the larger of 10 percent, 2 GiB for system RAM, or 1
GiB for GPU memory. `comfortable` means the estimate fits current availability
after that reserve; `tight` means it fits total capacity after the reserve but
not comfortably now; `constrained` means it exceeds the conservative capacity
of every single observed pool; `unknown` means size or capacity evidence is
missing. A loaded model reports `loaded`, which is direct runtime evidence.
These states rank cold on-device candidates but never change runtime
availability. A runtime may split work across RAM and VRAM, and context or model
format overhead can differ from the estimate.

- Ollama: `GET /api/tags` (installed) and `GET /api/ps` (loaded). `/api/ps` also
  reports each running model's `context_length` and GPU-resident bytes, which
  quotabot labels as `running context` and `GPU resident`. Neither value proves
  that the model is busy. Neither list declares what a model can do.
  Rechecked 2026-11-17: the published `GET /api/tags` model summary at
  <https://docs.ollama.com/api/tags> omits capabilities. A daemon may still
  send an array, and that array has been shorter than `POST /api/show`, so
  quotabot leaves the list fields undeclared. The same day's
  `POST /api/show` schema at
  <https://docs.ollama.com/api-reference/show-model-details> still publishes
  `capabilities`. quotabot reads that array per model
  (tool use, vision, and explicitly declared `thinking`) and its architecture-prefixed
  `<arch>.context_length`. Honors `OLLAMA_HOST`, default
  `http://127.0.0.1:11434`.
  Existing tags/show metadata also supplies upstream configuration. A valid
  `remote_host` / `remote_model` pair becomes `upstream_routing: "declared"`;
  incomplete or invalid declarations remain `"unresolved"`.
  Only the bounded evidence state is retained. quotabot never contacts the
  declared upstream or publishes its address and target model name.
- LM Studio: `GET /api/v1/models` (the current native REST API, 0.4.0+), which
  reports loaded instances with the running context length, on-disk size,
  object-shaped quantization, a real parameter size (`params_string`), and
  capabilities (`vision` and `trained_for_tool_use` flags). Falls back to the
  older native `GET /api/v0/models` (a per-model loaded/not-loaded `state`, a
  `capabilities` array carrying `tool_use`, and a `type` where `vlm` is a
  vision-language model), then the OpenAI-compatible `GET /v1/models` (names
  only, no load state, no capabilities).
  Loaded context comes only from the instance configuration, never from
  `max_context_length`. For multiple instances of one model, the smallest
  coherent running context is used; a missing or malformed instance context
  makes it unknown. Instance order cannot change context eligibility.
  Honors `LMSTUDIO_HOST`, default `http://127.0.0.1:1234`.
  The LM Studio local server must be started (Developer tab, or `lms server
  start`); loading a model in the chat window does not start it. Metadata only;
  never loads or invokes a model. The v0 shape carries `arch` (architecture), not
  a parameter count, so quotabot does not fill the parameter-size slot from it.
  LM Link can serve a localhost request on another device, and the current model
  list has no documented per-model execution-location field. Rechecked on
  2026-11-17, `GET /api/v1/models` at
  <https://lmstudio.ai/docs/developer/rest/list> still has no producer-device
  field. The same schema adds `type: "decision"` and an optional
  `capabilities.reasoning` object. A decision model stays listed and is not a
  generation route. The reasoning object stays undeclared.
  `offload_kv_cache_to_gpu` and a loaded instance do not establish where the
  model runs. The current runtime classification does not certify LM Link as
  on-device; do not use its host-fit estimate as proof of remote-device
  capacity.
- Lemonade: the AMD/lemonade-sdk OpenAI-compatible server. `GET /api/v1/models`
  (falling back to `/v1/models`) lists downloaded local models by default and
  can also list configured cloud-provider routes. quotabot reads
  `context_length` when declared, otherwise legacy `max_context_window`, and
  validates the deployment and `tool-calling`/`vision` capability labels,
  omits an explicitly non-downloaded local catalog row, and marks
  `recipe: "cloud"` or `cloud_provider` entries `cloud_offloaded`. The optional
  matching `GET /api/v1/health` or `/v1/health` read supplies loaded model names
  and each running `ctx_size`; failure keeps the inventory intact with load
  state and context unknown. A
  valid empty list proves that the server is reachable but supplies no local
  capacity. Honors `LEMONADE_HOST` and `LEMONADE_PORT`; the default is
  `http://127.0.0.1:13305`.

  Supported composites resolve only declared component names and embedded
  model metadata, with depth and node limits. A cloud component marks the
  composite cloud-offloaded. Missing, conflicting, cyclic, unsupported, or
  truncated component scope omits the composite from admitted inventory and
  adds a count-only diagnostic. Routing policies are never read or executed.
  Complete non-cloud components preserve the existing runtime classification;
  they do not prove physical on-device execution.

- llama.cpp (`llamacpp`, `llama-server`): `GET /v1/models` and optional
  `GET /props`. Uses `LLAMACPP_HOST` and `LLAMACPP_PORT` (defaulting to
  `http://127.0.0.1:8080`, strictly loopback-enforced), strips any directory
  prefix from `model_path` to retain only its filename, treats router-mode
  `status.value` (`loaded` / `unloaded`) accurately, and leaves omitted
  residency unknown rather than inventing loaded state.
- Optional `fitr` benchmark evidence: reads existing
  `~/.fitr/results/*.quotabot.json` (`fitr.quotabot.evidence.v1`) read-only on
  live CLI, MCP, HTTP, and desktop local-model surfaces (skipping demo and
  simulation modes), refuses symlinks, caps file size at 64 KiB and scan count
  at 64 files, and fails closed on stale, future, or runtime/digest/device/task
  mismatches without invoking `fitr` or mutating `~/.fitr`. More than 64
  candidate files or a tie at the newest measurement for a model withhold
  evidence. The [consumer contract](SCHEMA.md#local-measurement-evidence)
  is exercised with fixtures. Upstream export and a real-artifact comparison
  are still pending in [#238](https://github.com/blisspixel/quotabot/issues/238).

All four runtime adapters disable redirects and cap each metadata response at
4 MiB during streaming. The shared HTTP client aborts headers and response-body
reads at each request's two-second deadline. Lemonade uses this same client and
cannot create a new pool after process shutdown retires it. Caller-injected
clients remain caller-owned; a custom client can ignore cancellation.

Inventory failures preserve sanitized HTTP evidence: 401 means authentication
required, 403 means access denied, a malformed successful response means invalid
model metadata, and other HTTP failures mean metadata unavailable. Transport
failure retains `not running` without an invented HTTP status. Failed fallback
probes cannot replace authentication or invalid-metadata evidence with a later
unsupported endpoint response. A valid fallback still supplies the inventory.
These failures remain unavailable and expose neither response bodies nor
exception text. Optional loaded-detail failures do not fail a valid inventory,
but cannot establish cold readiness or a context requirement.

As checked on 2026-10-01, [Ollama's running list](https://docs.ollama.com/api/ps)
and [LM Studio's loaded instances](https://lmstudio.ai/docs/developer/rest/list)
are distinct from installed inventory and advertised maximum context.
[Lemonade v2026.39.1 health](https://github.com/lemonade-sdk/lemonade/blob/v2026.39.1/docs/api/lemonade.md)
distinguishes `all_models_loaded` from the legacy most-recent `model_loaded`.
A complete empty running list proves cold state; missing, failed, malformed,
or incomplete load evidence does not. An unversioned legacy Lemonade
`model_loaded` value alone has unverified older residency semantics and cannot
prove siblings cold, so load state remains unknown. Current tagged health
reports the complete field. Partial loaded
instances retain usable positive observations while withholding context that
an unseen smaller instance could invalidate. Digest conflicts remain unknown.
The normalized `loaded_state_known` flag preserves this distinction through
cache and model outputs. Unknown load state keeps general inventory advice,
omits `local_readiness`, yields unknown host fit, and rejects explicit context
floors rather than substituting an advertised maximum.

As checked on 2026-10-01, [LM Studio authentication](https://lmstudio.ai/docs/developer/core/authentication)
can require an API token on every REST request. quotabot's local-runtime probes
do not send an authentication token or change the server's access settings.
Token-required configurations therefore report the access failure; they are
not evidence that the server is stopped.

A runtime also states each model's kind, and quotabot uses it in the opposite
direction from a capability. Ollama declares `completion` for every model that
can generate text, LM Studio types a model `embedding`, and Lemonade labels
embedding-only entries `embedding` or `embeddings`. quotabot normalizes Lemonade's
explicit chat deployment to `text_generation: true`; transcription, reranking,
image, speech, classification, and 3d deployments become `text_generation: false`.
Malformed or conflicting deployment declarations cannot become capacity.
A model declared non-text stays listed for inspection but is never recommended
as a generation route, including a provider fallback whose only models are
non-text. Here an absent
statement is never read as a denial: a runtime that says nothing about kind keeps
its models routable, so a listing that publishes only names loses nothing. That
asymmetry is deliberate. Requiring a capability must fail closed, because acting
on unproven capability breaks the request; excluding a model must fail open,
because acting on unproven absence removes a route that works.

Declared capabilities are what let a local model satisfy `--require-tools`,
`--require-vision`, or `--min-context`. quotabot never infers one from a model
name: a capability the runtime did not declare fails a requirement for it, so a
generic compatibility endpoint that lists only names cannot satisfy a capability
filter. Lemonade's extended OpenAI-compatible fields are an explicit exception:
its labels, `context_length`, and `max_context_window` are declared metadata. Where a
runtime states an exhaustive list, an entry missing from it is real evidence of
absence and is recorded as such. An unloaded model can report a configured
context or an advertised maximum; neither proves an active instance's context.
Valid running context wins when the runtime declares it. An explicitly malformed
current context remains unknown rather than falling back to the maximum.
Provider advice with explicit model requirements applies these same gates to
local fallback. A loaded sibling that does not match the requirements cannot
make a matching cold model appear loaded. Advice without explicit model
requirements retains the existing provider fallback behavior.

Ollama's per-model capability read is bounded on purpose. Results are cached for
the process by the runtime's own content digest, so a refresh loop re-probes
nothing and a model re-pulled under the same tag is probed again under its new
digest. At most 48 models are probed per read with at most 4 requests in flight,
and no further batch starts once the pass budget is spent; anything unresolved
keeps undeclared capabilities rather than a guess. A library larger than the
cap is worked through across reads. The bounded probe window rotates across
unresolved entries, so repeated failures or missing digests at the front do
not starve later models. `/api/show` returns the model's manifest and
never loads or runs it, so the read remains metadata-only and zero-token like
every other quotabot read.

All four host overrides must resolve syntactically to `localhost`, an IPv4
loopback address, or `::1`. Credential-bearing, LAN, and public destinations
are not contacted and are retained only as non-routable configuration errors.
- Other runtimes: anything exposing an OpenAI-style `/v1/models` endpoint (Jan,
  llama.cpp / llamafile, GPT4All, text-generation-webui, KoboldCpp) can be added
  with the same shared `localRuntimeQuota` helper; only the discovery URL and
  load-state field differ.

Current compatibility limits:

- Ollama can route aliases to private or public upstreams independently of the
  model's name. Declared or unresolved upstreams do not qualify local/quota
  budgets, readiness preference, provider fallback, or host hardware fit.
  Declared configuration remains inspectable under `any`; unresolved
  configuration is unavailable there too. This additional exclusion does not
  prove on-device execution when upstream fields are absent. Normalized local
  models carry `execution_location`: `remote` when a cloud route or upstream
  declaration is already vetoed, otherwise `unknown`. `unknown` preserves
  loopback routing eligibility and is not on-device proof. WSL port forwards
  and tunnels that present as loopback stay `unknown`. Non-loopback host
  overrides remain ineligible. Tunnels, WSL, LM Link, and composite backends
  still need a producer field before a positive on-device claim.
- Ollama can expose cloud-offloaded models through its local daemon (a `-cloud`
  tag suffix, e.g. `qwen3-coder:480b-cloud`); these execute on ollama.com, not
  on-device. quotabot detects the suffix, flags the model `cloud_offloaded`, and
  excludes it from `--budget=local` and free budgets, so a cloud model reached
  through the local daemon is never treated as local-only or free. It stays
  listed (reachable via the local runtime) but only under `--budget=any`.
- Lemonade can expose configured cloud-provider models through its loopback
  daemon. `recipe: "cloud"` or a non-empty `cloud_provider` is preserved as
  `cloud_offloaded`, with the same local and free budget exclusions as Ollama.
  Explicitly non-downloaded local catalog rows are omitted. Deployment
  labels were rechecked on 2026-11-17 against the
  [v2026.46.2 model-label contract](https://github.com/lemonade-sdk/lemonade/blob/v2026.46.2/docs/api/openai.md#model-labels).
  Non-text models remain inspectable but cannot satisfy
  model suggestions or provider fallback. Missing old declarations remain
  unknown. The [v2026.46.2 recipe registry](https://github.com/lemonade-sdk/lemonade/blob/v2026.46.2/CMakeLists.txt)
  adds `rocmfpx`, `halogen`, and `gufo` as guest containers with local GPU
  devices and chat-only modes. A complete non-cloud composite that uses them
  keeps legacy eligibility. Guest container format, local GPU device nodes,
  and the informational `systemone` and `reasoning` labels do not prove
  on-device execution. `systemone` is not a deployment mode.
  `classification` remains non-text. The health contract citation stays at
  v2026.39.1. Neither text eligibility nor a missing cloud field proves
  composite or on-device execution scope.
- LM Studio's native `GET /api/v1/models` (0.4.0+) is now the preferred read,
  with `/api/v0/models` and the OpenAI-compatible `/v1/models` as fallbacks. The
  v1 shape is pinned by a fixture captured from a real 0.4.0+ server. Both
  native shapes declare vision and tool use and reach the capability gates; the
  compatibility fallback declares neither, so a capability filter cannot admit
  a model discovered only through it.
- A local runtime states what a model can do, not whether it does it well.
  quotabot ranks a declared-capable local model by load state and passive
  hardware fit, and never by measured quality or throughput.

## Cloud model catalog audit

The runtime model registry does not call cloud model-list endpoints. It combines
live provider quota with the committed capability catalog in
`collector/lib/model_catalog.dart`, keeping normal quota reads local-first and
zero-extra-network.

For maintenance, `collector/bin/catalog_audit.dart` can diff that committed
catalog against provider-owned model-list endpoints:

- Codex/OpenAI: `GET https://api.openai.com/v1/models` with `OPENAI_API_KEY`.
- Claude/Anthropic: `GET https://api.anthropic.com/v1/models` with
  `ANTHROPIC_API_KEY` and the `anthropic-version` header.
- Grok/xAI: `GET https://api.x.ai/v1/models` with `XAI_API_KEY`.
- Antigravity/Gemini: `GET
  https://generativelanguage.googleapis.com/v1beta/models` with
  `GEMINI_API_KEY` or `GOOGLE_API_KEY`. This check covers only Gemini
  ids that also exist on the Gemini API. It does not prove the
  Antigravity model page. Antigravity catalog rows come from
  <https://antigravity.google/docs/models/> and the account's `agy models`
  identifiers. Checked 2026-11-17. Claude and GPT-OSS ids are omitted
  from this diff, so a clean Antigravity row is not an Antigravity
  model-page check.

The audit follows provider pagination tokens and reports model-id drift:
`missing_from_catalog` and `catalog_only`. The OpenAI list also publishes an
optional `shutdown_date` (`YYYY-MM-DD` or null), checked 2026-11-02 at
<https://developers.openai.com/api/reference/resources/models/methods/list/>.
The Codex source is the only default source that reads it. A missing, null,
malformed, or conflicting date is not a finding, and findings stay limited to
catalog ids. A catalog model that is already shut down, or shuts down within
30 days, makes the audit exit nonzero. Farther dates stay in the report.
Summaries count announced and actionable shutdowns and omit model ids. Other
providers stay presence-only. It also reports two freshness signals,
kept separate from drift and errors: `catalog_age_days` (how long since the
curated `kCatalogUpdated` date) and `elapsed_included_quota` (any per-model
`quotaIncludedUntil` window that has already passed, so a stale included-quota
claim is surfaced for re-verification even when every provider audit is skipped
for lack of a key). Context window, tool support, vision, reasoning, and tier
remain curated because provider list endpoints are inconsistent and often
account-scoped. Missing API keys are reported as skipped, not failures, unless
the caller opts into `--fail-on-error`.

The Currency workflow runs this audit daily and on manual dispatch with
`--summary --fail-on-drift --fail-on-error`, after exercising the drift canary,
catalog audit, and no-surprise endpoint contract tests. It grants only read
access to repository contents. Hosted live catalog checks are enabled only for
the provider secrets present in GitHub Actions; absent secrets remain skipped
and do not trigger provider network calls. Summary mode logs drift counts
without publishing provider model ids, which can be account-scoped.

The runtime cost boundary is intentionally narrow: authenticated catalog audits
may call only model-list endpoints such as `https://api.x.ai/v1/models`. Runtime
sources are covered by a no-surprise-cost contract test that rejects direct
model, chat, image, and content-generation endpoints, including xAI image APIs.

## Google (Antigravity)

Gemini CLI (consumer) and related Code Assist for individuals transitioned to Antigravity CLI around June 18, 2026. Antigravity (the VS Code fork + CLI) is the current Google agentic platform. See the Antigravity section above for local state.vscdb + live Cloud Code quota (already covers the unified offering, including multi-account). Legacy ~/.gemini paths may linger but are no longer primary for consumer quota.

Google's current [Antigravity plans](https://antigravity.google/docs/plans)
give free accounts weekly quota and a weekly rate limit. Pro accounts have
five-hour quota until their weekly limit binds; Ultra accounts also have weekly
limits. Plan names and public allowances never establish remaining headroom:
quotabot uses the observed grouped quota summary and keeps unknown balances
unknown. Paid plans can enable AI-credit overages separately from baseline quota.

## NVIDIA NIM (build.nvidia.com / integrate.api.nvidia.com)

NVIDIA offers free hosted NIM API access for development and testing through
build.nvidia.com. The API is OpenAI-compatible at
`https://integrate.api.nvidia.com/v1`.

- Source: when `NVIDIA_API_KEY` or `nvapi` is present, quotabot performs
  `GET https://integrate.api.nvidia.com/v1/models` to check catalog reachability.
  The public catalog can return a valid listing without a credential or with an
  invalid bearer token, so success does not verify the configured key, account
  access, plan, or trial eligibility. This is model discovery only, not
  inference, and is classified `source_class: "status_only"`.
- Numeric quota: no local state file or zero-cost API endpoint for remaining
  trial balance/rate-limit headroom is known. Current NVIDIA FAQ and staff
  guidance disagree about legacy trial credits versus model-specific limits;
  neither establishes a usable numeric balance read. See the
  [September 30 source review](research/2026-09-30-provider-policy-updates.md#nvidia-nim).
  quotabot reports catalog reachability with account access and balance
  unverified, no asserted plan, and no quota windows.
- Routing: because no measured quota windows are known, NVIDIA NIM availability
  is not treated as a routable model-budget candidate.
- Users who want to track a manually observed balance or reset can use
  `quotabot manual set nvidia ...` with self-reported values.

## Higgsfield (higgsfield CLI)

Higgsfield website plans (Starter, Plus, Ultra) grant monthly media generation
credits managed independently of pay-as-you-go developer API balances.

- Source: when `@higgsfield/cli` (`higgsfield` / Windows `higgsfield.cmd` ->
  `vendor/hf.exe`) is installed on `PATH`, quotabot runs read-only
  `higgsfield account status --json` and `higgsfield account transactions
  --size 20 --json` with bounded capture and timeouts. Zero generation or
  estimate endpoints are called, and zero credits are spent.
- Reporting: emits remaining media credits and plan type (such as
  `3,008.25 credits remaining (ultra)`) plus the latest positive subscription
  credit grant under `source_class: "status_only"` (`windows: []`). If the CLI
  is absent it remains `undetected` and hidden from ordinary status; if not
  signed in, quotabot surfaces `higgsfield auth login`.
- Routing: media credits are excluded from coding route recommendations.

## A note on secrets

quotabot reads existing tokens only to make the same authenticated requests the
provider's own tools already make on your behalf. Tokens are never logged; only
the resulting usage numbers are written to the snapshot cache. quotabot's own
OAuth tokens are stored separately from the host applications' credentials.
Disconnect markers contain no credentials or account identifiers.

Agnostic tools (Aider, Cline, etc.) typically use your existing API keys
(Codex, Claude, etc.) so their usage is covered by the underlying provider
adapters already present. Detection reports them as using tracked providers.


The explicit `omarchy-accounts` command uses the same bounded saved summary
reader as `activity`. It reads only Claude, Codex and Grok aggregate files.
The nested account row provides the limits time. Neither the top-level
active account duplicate nor the file modification time supplies a separate
observation. [Account provenance and upstream sources](research/2026-12-01-omarchy-activity.md#how-account-tracking-works).
