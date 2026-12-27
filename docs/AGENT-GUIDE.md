# Using quotabot from an AI agent

quotabot reports how much quota is left across a user's AI coding subscriptions
(Claude, Codex, Antigravity/Gemini, Grok) and local runtimes (Ollama, LM Studio,
Lemonade, llama.cpp), reports status-only non-coding balances separately (for
example Higgsfield media credits with `source_class: "status_only"` and additive
`credit_balance`, excluded from coding routes), and recommends which one to send the next request to. Quota and
routing reads make no model calls, spend no usage tokens, and never read prompts
or code. Most evidence comes from local files; live providers may call their own
quota or model-list metadata endpoint with an existing local token or key.
Antigravity collection may also perform its provider-required account onboarding
request before reading quota. Named login, manual-entry, preference,
cache/history, and lease operations write bounded local metadata.

If you are an agent or tool choosing an account, use quotabot for advice about
which configured subscription has usable quota. The harness chooses through
its supported access under provider terms. Advice does not grant API access,
bypass a limit, or authorize paid fallback.

Match advice to the harness's supported access, authentication, account, and
billing surface. Anthropic's
[October 7 notice](https://support.claude.com/en/articles/15036540-use-the-claude-agent-sdk-with-your-claude-plan)
adds monthly API credits for eligible Max and Team plans in a linked Console
organization. Subscription-authenticated SDK and print-mode use still draws plan
limits; API-key use follows the linked organization's balance and billing
controls. A healthy provider bar does not establish credentials, model access,
or disabled paid continuation. See the dated
[provider review](research/2026-09-30-subscription-quotas.md) for current source
evidence. Print mode remains forbidden for quota collection.

For repository editing rules, see [AGENTS.md](../AGENTS.md). For release history
and status, see [CHANGELOG.md](../CHANGELOG.md) and [ROADMAP.md](../ROADMAP.md#next).

## How to call it

Successful provider-identified Claude captures are shared through the existing
credential-scoped read gate for 20 minutes by default. `shared_from_capture_at`
preserves original capture provenance, while `stale` remains false only for a
still-trusted recent live capture. Sharing never advances `as_of`, bypasses a
cooldown, or admits drifted evidence. CLI quota reads accept `--fresh`;
`QUOTABOT_MIN_LIVE_INTERVAL` accepts 0 through 60 seconds and overrides the
Claude default. Other providers keep their 30 second live-read interval.

Provider-route local candidates add `local_model` advice with the selected ID,
context, readiness, advisory fit, context floor, and reason. Default advice uses
a 32K context heuristic and explains shortfalls without changing provider
eligibility. Explicit capability requirements still gate eligibility.

Pick whichever transport you already speak. They share normalized quota data
and routing logic, while each transport exposes the schema and subset documented
for that surface.

### MCP (preferred for agents)

Point an MCP client at `quotabot mcp` using the 0.11.0 or newer release CLI for
stdio. Source users can run `dart run bin/mcp_server.dart` from `collector/`, or
use a compiled `quotabot-mcp`. For clients that need MCP Streamable HTTP, run
`quotabot mcp --http` with `--token-file` or `--token-env` (loopback only,
bearer auth required). HTTP POST bodies must declare a length and are capped at
256 KiB. Missing bearer is HTTP 401; oversized or chunked bodies are HTTP 413.

The shipped server accepts MCP `2026-07-28` beside legacy `initialize` through
`2025-11-25`. A connection that initializes stays on the legacy path. A request
that carries `2026-07-28` metadata can call tools, read resources, and open
`subscriptions/listen` without a session. Quota list and read results use
private cache scope and a zero TTL. Incoming stdio messages are capped at
256 KiB of UTF-8 before each newline, closing on overflow even when the newline
never arrives. Schema-invalid tool arguments return `isError: true` before
handler work. MCP discovery advertises compact top-level output schemas by
default; use `quotabot mcp --full-schemas` on stdio or HTTP for all nested
fields. Both modes validate calls against the complete schemas and return
identical data.

Tools:

- `list_quotas` - full normalized snapshot for every provider.
- `suggest_provider` - the provider to use next, with ranked alternatives and a
  local fallback when subscriptions are low. Pass `local_first: true` to prefer
  a local runtime before spending subscription quota when one is available. Pass
  `quota_stretch: true` to keep fresh measured included quota while effective
  headroom is at or above 25 percent, then prefer an on-device runtime;
  `quota_stretch_threshold_percent` can override that reserve from 20 through
  50. Pass `profile` to apply that profile's provider filters and saved
  `preference_order` among viable candidates. Explicit model requirements also
  constrain local candidates and fallback; loaded readiness comes from matching
  models.
- `decide_now` - the same routing decision from the latest cached snapshot, with
  explicit `as_of`, age, and staleness so per-request routers do not force live
  collection. Accepts the same `local_first` and `quota_stretch` policies. Callers
  that only use `decide_now` but still want background refreshes can instead pass
  `deadline_ms` (100 through 30000, e.g. `1500` or `2000` below 30 second client
  timeouts) to `suggest_provider` and the other advisory live tools
  (`list_quotas`, `provider_with_most_headroom`, `list_models`, `suggest_model`,
  `check_provider_availability`). Bounded reads return `answered_from`
  (`"live"`, `"partial"`, or `"cache"`), `refreshing_providers`, and the same
  `snapshot_as_of` / `snapshot_stale` fields as `decide_now` while the refresh
  finishes into the single-flight cache. `reserve_provider` remains strictly
  full live.
- `reserve_provider` - create a short local quota lease for a cloud provider
  before dispatching parallel work, reducing later effective headroom. Auto
  target selection honors profile `preference_order` when `profile` is set.
- `renew_lease` - extend an active local routing lease's TTL (`lease_seconds`
  from 15 through 3600) while preserving target identity and weight.
- `release_provider` - idempotently release a local routing lease when the
  caller finishes or abandons the dispatch.
- `report_outcome` - record a content-free outcome enum (`rate_limit`,
  `server_error`, `billing_error`, `account_on_hold`, `authentication_failed`,
  `failed`, `error`, `completed`, `cancelled`), optional `account` or
  `lease_id`, optional `http_status`, optional `retry_after_seconds`, and
  optional `harness` into `quotabotDir()/harness-outcomes.jsonl`. Unknown fields
  and free-text error/transcript fields are rejected.
- `provider_with_most_headroom` - the account with the most remaining budget.
- `check_provider_availability` - whether a named provider is usable now and
  when it resets. A failed live read returns its plain `error`; any accompanying
  stale headroom is last-known evidence and remains unavailable.
- `list_models` - matching models for providers represented in the current
  registry, ordered by routability with explicit availability, gating budget,
  capability hints, and tier. Accepts an optional capability filter (`task`,
  `min_context`, `require_tools`/`require_vision`/`require_reasoning`,
  `tier_floor`/`tier_ceiling`) plus `budget` (`local`, `quota`, or `any`).
  Listing defaults to `budget: "any"` for inspection. `budget: "quota"` means
  measured built-in quota plans plus local runtimes; it excludes self-reported
  manual quota and entries catalogued as paid API. Explicit
  `text_generation: false` identifies a non-text deployment (including LM Studio
  `decision` models); it stays inspectable but never qualifies generation advice
  or local provider fallback. Ollama capability fields come from
  `POST /api/show`; `GET /api/tags` does not establish them. Local-runtime
  entries carry `loaded_state_known`, optional `local_readiness` (`loaded` or
  `cold`) only when load state is known, and advisory metadata-only
  `hardware_fit` (`loaded`, `comfortable`, `tight`, `constrained`, or
  `unknown`). Cloud routes exposed through Ollama (`-cloud`) or Lemonade
  (`recipe: "cloud"`) carry `cloud_offloaded: true` and are excluded from local
  and free budgets. Lemonade `rocmfpx`, `halogen`, and `gufo` are local
  container leaves with `execution_location: unknown`. Ollama upstream aliases
  carry `upstream_routing: "declared"` or `"unresolved"`, excluding local/quota
  budgets, local readiness, host fit, and provider fallback. Local models also
  carry `execution_location`: `remote` repeats a cloud or upstream veto, and
  `unknown` keeps the loopback safety net; no `on_device` value is emitted.
- `suggest_model` - one concrete model for a task profile (same filter as
  `list_models`): available first, then local-runtime readiness, provider tier,
  and headroom. Defaults to `budget: "quota"`; pass `budget: "any"` explicitly
  to admit credit-backed or paid catalog entries. Pass
  `use_expiring_quota: true` to let a measured quota-backed model beat local
  only when local analytics project meaningful included quota would otherwise
  expire unused soon. When no generation model meets the filter, `excluded`
  lists up to 20 `{model, provider, gate}` items and is omitted when empty.

Resources and filters:

- Resource `quotas://current` - unfiltered live snapshot.
- Resource `quotas://alerts` - last MCP quota alerts fired by the subscription
  loop. Clients can subscribe via `resources/subscribe`; alert crossings emit
  `notifications/resources/updated`.
- Snapshot-backed read, routing, reservation, and model tools accept optional
  `profile`, exact `account`, and one-request `exclude` filters; resources stay
  unfiltered. `check_provider_availability` accepts `profile` plus `account`.

### CLI

- `quotabot suggest --json` for the routing decision, `quotabot --json` for the
  full snapshot, `quotabot models --json` for per-model budget, and
  `quotabot stats --json` for analytics.
- `--local-first` prefers local capacity before spending subscription quota.
  `--quota-stretch` preserves a 25 percent included-quota reserve (overridable
  via `--stretch-threshold=N` from 20 through 50).
- Model suggestions default to `--budget=quota`, while listings default to
  `--budget=any`. Add `--exclude=A,B` to avoid specific providers on one
  request, or `--use-expiring-quota` on a profiled suggestion.
- Human `doctor`, `suggest`, and `top` share one route line
  (`next  Provider  79% free`). JSON `reason` and `explanation` stay unchanged.
- `quotabot theme` lists, installs, updates, or removes desktop color themes
  (copies only regular `.toml` files from a shallow git clone).
- `quotabot activity [--json]` reports today's tokens and seven local dates from
  existing Omarchy aggregate records (`quotabot.activity.v1`), outside quota
  collection, routing, MCP, and analytics history.
  `quotabot activity --codex-account [--json]` returns
  `quotabot.account_activity.v1` on provider dates from the file-backed Codex
  login, separate from machine activity.
- `quotabot omarchy-accounts [--json] [--show-aliases]` inspects saved Claude,
  Codex, and Grok multi-account windows on Linux without selecting credentials
  or routing.

### Push alerts and loopback HTTP

- `quotabot watch --json --on-restore` adds `capacity_restored` events once per
  reset boundary when fresh authoritative live capacity is confirmed.
- `quotabot connect [<harness>] [--transport=stdio|http] [--verify] [--json]`
  prints copy-only MCP configuration and content-free outcome hook recipes
  without editing host files or reading secrets, and checks MCP tool discovery.
- `quotabot lease [list|reserve|renew|release] [--json]` inspects and mutates
  the local file-backed routing lease ledger from the CLI.
- `quotabot wait <provider> [--account=EXACT] [--min-free=N] [--deadline=DURATION] [--json]`
  blocks on the same adaptive cadence and exits `0` when restored, `64` on usage
  errors, or `69` when the deadline elapses or the source cannot confirm live
  recovery (`quotabot.wait.v1`).
- `quotabot report-outcome --provider=<id> --outcome=<enum> [--account=EXACT] [--lease-id=ID] [--http-status=N] [--retry-after=N] [--harness=NAME] [--json]`
  appends a content-free outcome record for local pipe-health routing.
- Loopback HTTP also exposes `POST /outcomes/report` gated by the mutation
  bearer token (same auth header and CSRF rules as `/leases/reserve`).
- `quotabot watch --json` streams `quotabot.alert.v1` lines when a provider's
  binding window goes red (add `--waste-threshold=N` for projected waste and
  `--webhook URL` for loopback POSTs, or `--allow-external`).
- `GET http://127.0.0.1:8721/suggest` and `GET /` (run
  `dart run bin/local_server.dart` from `collector/`). Supports `?exclude=codex,grok`
  and optional `?deadline_ms=1500` (100..30000) across `/`, `/suggest`, and
  `/providers/<id>`, and on `/suggest` supports `?local_first=true`,
  `?quota_stretch=true`, and `&quota_stretch_threshold_percent=N`. Authenticated
  Authenticated `POST /leases/reserve`, `POST /leases/renew`, and
  `POST /leases/release` use an owner-only mutation token, 32 KiB body cap, and
  15-second read deadline (`POST /leases/reserve` always stays full live).

## The routing contract

Optional `request_admission` is distinct from measured quota. `denied` and
`unresolved` make the provider or matching model unavailable. An `allowed` flag
never overrides exhausted, expired, stale, or drifted quota. Missing admission
metadata makes no new access claim. Keep the measured percentage visible when
explaining a denial.

1. Prefer the metered subscription with the most remaining headroom, as long as
   it is above a comfort threshold.
2. If every subscription is low, fall back to a reachable runtime known to
   execute locally (local capacity is a safety net, not the default winner).
3. With explicit `quota_stretch`, keep only fresh measured included quota at or
   above its 25 percent reserve ahead of local capacity. `local_first` still
   prefers local immediately. Manual, paid, stale, drifted, and cloud-offloaded
   evidence cannot satisfy the stretch policy.
4. **Binding-window rule:** a spent longer window overrides a healthy shorter
   one. If the weekly cap is gone, ignore a green 5-hour bar; that provider is
   not usable.
5. **Fail soft.** If quotabot is unreachable or returns nothing, proceed with
   the model the user originally asked for. Routing is an optimization, never a
   hard dependency.

Claude's interactive `/usage` view is a human cross-check, not an agent
collector. Do not invoke `claude -p /usage` or `/quota`, because print mode is a
prompt-execution surface. `quotabot claude-status` is an opt-in local projection
of a Claude Code status-line payload; it is not `authoritative_live` and does
not enter routing.

## Decision recipe

```text
snapshot = call list_quotas        # or GET /, or quotabot --json
best     = call suggest_provider   # or quotabot suggest --json
if best.provider and best.headroom_percent > comfort_threshold:
    route to best.provider
elif a local runtime is available:
    route to the local runtime
else:
    wait for confirmed recovery (`quotabot wait <provider>`) or use the default
```

If a provider snapshot carries `drift_reason`, treat it as non-routable
evidence: `available` is false, measured analytics records no new sample, and
`quotabot verify` exits 65 until recovery.

## Output schemas and integrations

Full versioned JSON and MCP contracts live in [SCHEMA.md](SCHEMA.md):
`quotabot.v1`, `quotabot.suggest.v1`, `quotabot.receipt.v1`,
`quotabot.decision.v1`, `quotabot.reserve.v1`, `quotabot.renew.v1`,
`quotabot.release.v1`, `quotabot.leases.v1`, `quotabot.connect.v1`,
`quotabot.models.v1`, `quotabot.alert.v1`, `quotabot.alerts.v1`,
`quotabot.wait.v1`, `quotabot.routed_requests.v1`,
`quotabot.harness_outcome.v1`, `quotabot.harness_outcome_report.v1`,
`quotabot.activity.v1`, and `quotabot.account_activity.v1`.

### Content-free hook recipes (Claude Code and Codex)

Harnesses that support native `${field}` substitution can forward only the
closed outcome enum to `report_outcome` without ever exposing prompts, error
details, or transcript paths:

- **Claude Code (`StopFailure` `mcp_tool` hook):** template `provider: "claude"`,
  `outcome: "${error}"`, `harness: "claude_code"`. Do not forward
  `error_details`, `last_assistant_message`, `transcript_path`, or `cwd`.
- **Codex (`PostModelRequest` hook):** template `provider: "codex"`,
  `outcome: "${status}"`, `harness: "codex"`. Do not forward `error` text.

OpenCode and Antigravity are not given stdin-parsing hook scripts here so
quotabot never ingests raw conversation or error payloads.

Examples and integrations:

- LiteLLM proxy router: [integrations/litellm/](../integrations/litellm/)
  (no-surprise-billing by default: `spend: paid_api` requires explicit
  `allow_paid_api: true`, `spend: quota_plan` requires
  `overages_disabled: true` or `overages: disabled`, and managed logical models
  fail closed when no safe route exists).
- Minimal clients: `collector/bin/example_routing_agent.dart` for Dart and
  [integrations/mcp_clients/](../integrations/mcp_clients/) for Python and
  TypeScript MCP transports.
- Harness configuration recipes: [integrations/harnesses/](../integrations/harnesses/).
- Portable Agent Plugin package: [integrations/agent_plugin/](../integrations/agent_plugin/).

## What quotabot does not do

- It makes no model or inference calls and spends no usage tokens.
- It reads only quota and usage metadata, never prompts, code, or user content.
- It has no quotabot account, cloud service, or telemetry.
- Runtime code is guarded against direct paid model, chat, image, and
  content-generation endpoints; model-list catalog audits are maintenance-only.
