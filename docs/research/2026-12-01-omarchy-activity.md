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

## Which providers contribute

The release contains 23 collector IDs. A collector can report usage without
a quota, or a limit without activity. The following groups describe the data
the upstream collector can supply; individual credentials, plans and history
determine which values are present.

| Coverage | Omarchy collectors |
|---|---|
| Plan windows, caps or credits plus activity | Claude, Codex, Grok, Kimi, Cursor, Copilot, Muse, Antigravity, Kimchi, Devin, OpenCode, Z.ai, Ollama Cloud, MiniMax, Synthetic |
| Paid balances and usage | OpenRouter, DeepSeek, Fireworks. Kimchi and Ollama Cloud can also have purchased credit. |
| Activity only | Hermes, Mistral Vibe, Qwen, Local |
| Limit only | Grok Bot via Cursor |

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

## Portable producers to validate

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
