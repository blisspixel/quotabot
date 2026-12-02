# What Omarchy Agents measures

Reviewed December 1, 2026 (Pacific). This machine has Omarchy 4.5.0-3 and
Quickshell 0.3.2.r7.g2b4501a-1. Its Agents README matches the tagged source.
The comparison uses the v4.5.0 panel and collectors, the v4.6.0-rc2 preview,
and quotabot v0.11.20. The checksum-verified Linux x64 CLI installed here
includes the optional widget in `lib/omarchy/`. That establishes packaging.
The widget was originally developed against 4.0.4. Rendering on 4.5 requires
its own check. [Stable release](https://github.com/omacom/omarchy/releases/tag/v4.5.0)
and [preview](https://github.com/omacom/omarchy/releases/tag/v4.6.0-rc2).

## Stable features and quotabot gaps

| User question | Omarchy 4.5 | quotabot 0.11.20 | Decision |
|---|---|---|---|
| How much did I use today? | The rotating header shows reported tokens, prompts and sessions across contributing collectors. | `stats` measures quota history. LiteLLM tracks requests routed through its integration. Neither supplies general daily token counts. | Add an explicit activity command with the source, local dates, coverage and record age. |
| What changed this week? | Seven local calendar dates, busiest date, today's total and most-used model. The model winner uses retained model history, which can exceed seven days. | Headroom distribution, burn, projected unused quota and routing history answer capacity questions. | Show dated token buckets and a seven-day sum. Compare models only when the source supplies a matching period and a safe public identifier. |
| Where did usage come from? | Collectors attribute work to a serving provider across native clients and pi, omp and OpenCode where supported. Records can contain today's tokens by model, input/output/cache buckets, lifetime prompts/sessions and active dates. The stable panel does not chart every field. | Runtime inventory, context, load state, hardware evidence and model budget gates describe what can run next. | Show provider activity beside its scope. Keep execution and subscription admission tied to their existing evidence. |
| When can I work again? | Per-account plan, used-percent meters, reset countdowns, model-scoped ticks, paid balances, active account, last-good age and sign-in repair. The bar warns at 90% used or 10% of prepaid balance left. | Binding-window headroom, stale/drift handling, doctor repair, recommended next route, reserve policies, local fallback, leases and alerts. | Lead with the route; keep activity available as an explanation of recent work. Counters cannot prove remaining capacity. |
| Can I act from the bar? | Add/reauthenticate Claude, Codex and Grok accounts, rename, switch or autoswitch future sessions; launch an agent or starter prompt. Keyboard navigation, reorder, manual refresh, IPC, provider visibility and configurable refresh. Default 15 minutes, faster near a switch threshold. | Independent read-only bar, desktop/mini, keyboard terminal, CLI and MCP; profiles filter advice. | Preserve host ownership. Use affordances such as visible scope, age and repair commands where they improve inspection. |
| Can I combine machines? | Optional shared-folder snapshots, per-device machine counts, active-date union and max for account-scoped stats. Rate limits stay per account. | Live account quota and cached evidence have their own provenance. No activity sync. | Show machine and account scope separately. Revisit aggregation only with stable identities, overlap and offline evidence. |

Sources: [stable panel implementation](https://github.com/omacom/omarchy/blob/ac2690cd7be4f47e4a255f5e2e78d904d436b068/shell/plugins/agents/Panel.qml#L717-L764),
[collector math](https://github.com/omacom/omarchy/blob/ac2690cd7be4f47e4a255f5e2e78d904d436b068/shell/plugins/agents/collectors.py#L398-L513),
[controls and sync](https://github.com/omacom/omarchy/blob/ac2690cd7be4f47e4a255f5e2e78d904d436b068/shell/plugins/agents/README.md#L289-L359),
[quotabot commands](../USAGE.md) and [data sources](../DATA_SOURCES.md).

## How account tracking works

Reviewed December 2 against the Omarchy 4.5 and 4.6 RC2 tags. The 23
collectors are provider integrations. Only Claude, Codex and Grok have the
built-in managed multi-login workflow in 4.5. The first login uses the
normal client home. Omarchy starts additional logins in isolated homes,
extracts a provider identity and checks for duplicates before registering
the account. It compares Claude's account UUID, Codex's account ID or the
ChatGPT account claim in its ID token, and Grok's user ID. The editable
label, email and local command alias serve different purposes. Renaming
an account can change its alias. [Account setup](https://github.com/omacom/omarchy/blob/ac2690cd7be4f47e4a255f5e2e78d904d436b068/manual/17-ai.md#L61-L75),
[identity lookup](https://github.com/omacom/omarchy/blob/ac2690cd7be4f47e4a255f5e2e78d904d436b068/bin/omarchy-agent-account-state#L149-L194)
and [registration](https://github.com/omacom/omarchy/blob/ac2690cd7be4f47e4a255f5e2e78d904d436b068/bin/omarchy-agent-account-state#L369-L409).

Three different records explain what the panel can tell a user:

| Record | How Omarchy obtains it | What it establishes |
|---|---|---|
| Account quota | Run each supported account's limits probe with that account's home. When at least two are registered, publish the rows in the summary's top-level `accounts[]`. The selected row's limits also appear at the top level. | A percentage used in a particular meter, on a particular account, at that row's `fetchedAt`. Counting the selected row twice would overstate coverage. |
| Machine activity | Scan supported harness histories or session databases, distinguish a human turn from tool activity where possible, and attribute counters to the serving provider. Use per-source rules for repeated measurements, forks and cache tokens. | Usage observed on this machine. An account switch cannot assign the shared local history to either subscription retroactively. |
| Cross-device activity | Exchange optional device summaries, then combine by provider. Device-scoped counters add, account-scoped counters take componentwise maxima, and active dates form a union. | A provider-level estimate. Two machines can use different accounts; copied histories can overlap. The merge has no proof of a shared principal or distinct events. |

[Per-account probe](https://github.com/omacom/omarchy/blob/ac2690cd7be4f47e4a255f5e2e78d904d436b068/bin/omarchy-agent-usage-codex#L786-L859),
[collector contracts](https://github.com/omacom/omarchy/blob/ac2690cd7be4f47e4a255f5e2e78d904d436b068/shell/plugins/agents/README.md#L98-L153)
and [device merge](https://github.com/omacom/omarchy/blob/ac2690cd7be4f47e4a255f5e2e78d904d436b068/shell/plugins/agents/Main.qml#L644-L724).

In 4.5 an account switch applies to future sessions. Automatic switching is
optional. RC2 retains notifications and manual selection, and can change the
credential used for the next message of a running Claude session. Codex and
Grok sessions retain their original homes. quotabot profiles and exact-account
filters select evidence for advice. quotabot leaves client credentials and
running sessions under the host's control. [Preview manual](https://github.com/omacom/omarchy/blob/c3bc97e5a35245fc57e81048227e214a1ca64ee5/manual/17-ai.md#L60-L74)
and [quotabot profile matching](../../collector/lib/profiles.dart).

The source CLI can inspect the saved account rows with `quotabot omarchy-accounts`.
The report keeps the original row time and the selection at capture. It omits
a stale or expired percentage and limits that lack an explicit future UTC reset.
This matters because Omarchy can convert an expired cached window to zero used
and clear its reset. The report never uses that number as renewed capacity.
Slots belong to a single snapshot. Opting into the local alias does not grant
a durable account identity for history, cross-device comparison or routing.
[Saved row contract](https://github.com/omacom/omarchy/blob/ac2690cd7be4f47e4a255f5e2e78d904d436b068/shell/plugins/agents/collectors.py#L3795-L3817)
and [expired windows](https://github.com/omacom/omarchy/blob/ac2690cd7be4f47e4a255f5e2e78d904d436b068/shell/plugins/agents/collectors.py#L3420-L3447).

## Which providers contribute

The release contains 23 collector IDs. A collector can report usage without
a quota, or a limit without activity. The following groups describe the data
the upstream collector can supply; individual credentials, plans and history
determine which values are present.

| Collector | Stable Omarchy evidence | Corresponding quotabot 0.11.20 capability or gap |
|---|---|---|
| Claude | Five-hour, weekly and scoped limits; attributed transcript counters with a cache fallback. | Account quota, scoped gates, stale evidence and local fallback. No daily token view in the release. |
| Codex | App-server rate windows and spend cap where supplied; local usage across supported harnesses. | Account-wide quota and model gates. Account token buckets are a distinct provider surface. |
| Grok | Included credits and applicable monthly quota; finished-turn ledger with fork deduplication. | Live billing windows. No daily turn-ledger view. |
| Kimi | Five-hour, weekly and monthly plan limits; native and compatible harness usage. | No built-in Kimi quota adapter. |
| Cursor | Dashboard monthly pool, auto/named-model and on-demand meters; account-wide daily aggregates. | Passive plan detection in current Cursor. No equivalent current dashboard pool. |
| Grok Bot | Weekly limit obtained through Cursor; no local activity count. | No separate Grok Bot adapter. |
| Copilot | GitHub credit allowance or an estimate; CLI usage events and fallback history. | No built-in credit route. Plan, organization scope and continuation need separate evidence. |
| Muse | Key-backed session/weekly meters when available; activity across Muse and compatible harnesses. | No built-in Muse adapter. |
| Antigravity | Plan, quota windows and touched model allowances; local activity attribution. | Live model quotas and admission checks; zero-inference collection. |
| Kimchi | Gateway credits, plan and configured spend budgets; routed pi activity. | No built-in Kimchi budget adapter. |
| Hermes | Activity from local session databases for the supported route. | Harness setup is available. Hermes has no subscription quota adapter of its own. |
| Devin | CLI-cached user status and session database metrics. | Windsurf/Devin desktop caches can supply measured windows. The CLI-only path primarily detects installation. |
| Mistral Vibe | Retained Mistral-routed session activity. | No built-in Vibe activity source. |
| Qwen | Billed responses attributable to supported Alibaba routes; no plan quota read. | No built-in Qwen quota adapter. |
| OpenCode | OpenCode Go plan windows; Zen/Go usage from supported sessions. | OpenCode harness setup is available. Zen and Go have no first-party quotabot quota adapter. |
| Z.ai | Coding-plan session/weekly monitor and usage across compatible harnesses. | GLM remains a candidate for typed-pool admission. |
| Ollama Cloud | Cloud allowance or credits and cloud-tagged activity. | Local Ollama inventory already identifies cloud offload. Cloud allowance is a separate gap. |
| MiniMax | Token Plan session/weekly windows and native/routed session activity. | No built-in MiniMax plan adapter. |
| OpenRouter | Key limit, credit balance plus local history or account activity with appropriate credentials. | The roadmap distinguishes key spending controls from funded credit. No paid-default route. |
| DeepSeek | Prepaid balance and routed activity. Funded/spent detail can be estimated. | No built-in prepaid-balance adapter. |
| Fireworks | Account billing usage by day and model. An estimated balance can substitute when the ledger is unavailable. | No built-in Fireworks account adapter. |
| Synthetic | Rolling request and weekly credit pools, hourly search and free-tool limits; routed activity. | No built-in Synthetic quota adapter. |
| Local | Prior usage attributed to known runtime names, configuration or candidate network locations. | Ollama, LM Studio and Lemonade inventory, readiness, context and hardware fit support the next decision. A LAN endpoint alone cannot prove on-device execution. |

There is direct provider overlap with quotabot for Claude, Codex, Grok and
Antigravity. Cursor's account RPC meters exceed quotabot's passive detection;
Devin's cached quota and Ollama Cloud are distinct from a generic provider
name or the local Ollama daemon. quotabot separately supports LM Studio,
Lemonade, Kiro, manual observations and other discovery-only rows. A paid
balance, Copilot estimate or LAN endpoint earns no included-quota or on-device
routing classification merely by appearing in either list.
[Upstream per-collector evidence](https://github.com/omacom/omarchy/blob/ac2690cd7be4f47e4a255f5e2e78d904d436b068/shell/plugins/agents/README.md#L72-L100).

## Why two totals can disagree

- A daily token count includes cache contributions where reported. Codex includes cached input within input and reasoning within output. Adding those nested values again inflates the total. Omarchy's legacy daily field `recentDays[].messageCount` holds tokens. [Common accounting code](https://github.com/omacom/omarchy/blob/ac2690cd7be4f47e4a255f5e2e78d904d436b068/shell/plugins/agents/collectors.py#L2471-L2625).
- A prompt usually means a human turn. Tool loops, subagents, compaction, forks, resumed sessions and repeated cumulative counters affect how a harness can count it. A user's work in several accounts can share one primary local history. Some endpoint configuration changes can reattribute earlier records. [Claude and Codex collector notes](https://github.com/omacom/omarchy/blob/ac2690cd7be4f47e4a255f5e2e78d904d436b068/shell/plugins/agents/README.md#L101-L153).
- Cursor's dashboard covers the last week account-wide. Fireworks queries a 30-day billing window. Stable Codex scans native files touched over 30 days; retained Claude history has a different horizon. A record write can reuse older measurements. An empty template or a new local date cannot prove zero work. [Source limitations](https://github.com/omacom/omarchy/blob/ac2690cd7be4f47e4a255f5e2e78d904d436b068/shell/plugins/agents/README.md#L345-L359).

## Preview watchlist

4.6.0-rc2 adds account, paid-service, local-runtime and paired-machine rows,
local memory/speed/context, run/stop/update/share actions, preferred models
and harnesses, and 30-day spend views with estimate labels. Its Antigravity
collector uses a print-mode command on a signed-in machine. quotabot can
study the presentation while retaining read-only metadata collection.
The preview also retires automatic account switching. Runtime telemetry, host management and general spend accounting would need
their own product justification. [Preview controls](https://github.com/omacom/omarchy/blob/c3bc97e5a35245fc57e81048227e214a1ca64ee5/shell/plugins/agents/README.md#L36-L102)
and [Antigravity collector](https://github.com/omacom/omarchy/blob/c3bc97e5a35245fc57e81048227e214a1ca64ee5/shell/plugins/agents/README.md#L167-L189).

## Linux comparison

The source CLI matched the producer's same-capture today and dated token
counts across seven reporting summaries on this host. The comparison read
only existing aggregate files. No per-user counts were published. Cursor's
daily activity request can fail independently of its quota read and leave
a zero in today's date. Claude's fallback can fill a local date from a UTC
cache that stops earlier. Sparse weeks retain corroborated current activity
but cannot establish a seven-day total. [Cursor carry-forward](https://github.com/omacom/omarchy/blob/ac2690cd7be4f47e4a255f5e2e78d904d436b068/bin/omarchy-agent-usage-cursor#L224-L272)
and [Claude fallback](https://github.com/omacom/omarchy/blob/ac2690cd7be4f47e4a255f5e2e78d904d436b068/bin/omarchy-agent-usage-claude#L174-L211).

## Portable producers to validate

The first portable candidate is the account-level Codex `account/usage/read`
contract. Its client calls `GET /backend-api/wham/profiles/me`. The account
profile can contain optional dated token buckets, lifetime and peak counts,
and unrelated identity or invocation metadata. An explicit activity read can
project the dated buckets and original stats timestamp while keeping all other
fields private. On this Linux host one bounded TLS request with the configured
account login returned HTTP 200, dated buckets including a label matching the
local date, a source timestamp and no partial-data flag. In a second check,
the source CLI matched all seven daily counts and their sum against a
separate read at the same provider stats timestamp. This checks the
projection against its source. Provider day boundary,
independent agreement with a displayed figure and native macOS/Windows
account responses remain unverified. A matching date label alone cannot place
those tokens inside the local midnight-to-midnight interval.
[Official account contract](https://learn.chatgpt.com/docs/app-server#7-token-usage-chatgpt),
[release client](https://github.com/openai/codex/blob/3d86e43b075adeba2193ec5c22ac92f55afd82e6/codex-rs/backend-client/src/client.rs#L573-L586)
and [upstream partial response fixture](https://github.com/openai/codex/blob/3d86e43b075adeba2193ec5c22ac92f55afd82e6/codex-rs/backend-client/src/client/profile_tests.rs#L90-L114).

Claude Code can export the OpenTelemetry counter `claude_code.token.usage`
by disjoint input, output, cache-read and cache-creation categories. Its
session counter includes starts and resumes. Codex 0.172.0 emits a histogram,
`codex.turn.token_usage`, per turn and actual model. Use the sum of observations
for the total category; token breakdowns overlap and an unmeasured turn can
emit a fallback zero. Opt-in metrics cover instrumented sessions going
forward. Neither instrument establishes an account-wide daily total or
supports historical backfill. A local exporter can strip labels and reduce
to daily buckets before exposing data to quotabot. A real producer check must
establish delta/cumulative handling, retry identity, restarts and midnight
allocation. No exporter or provider instrumentation was enabled in this
review. [Claude metric definitions](https://code.claude.com/docs/en/monitoring-usage#token-counter),
[Codex implementation](https://github.com/openai/codex/blob/3d86e43b075adeba2193ec5c22ac92f55afd82e6/codex-rs/core/src/state/turn_token_usage.rs#L15-L45)
and [Codex exporter semantics](https://github.com/openai/codex/blob/3d86e43b075adeba2193ec5c22ac92f55afd82e6/codex-rs/otel/README.md#L180-L191).

[Roadmap Next](../../ROADMAP.md#next) owns the order and acceptance criteria.
