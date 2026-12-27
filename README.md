# quotabot

[![CI](https://github.com/blisspixel/quotabot/actions/workflows/ci.yml/badge.svg)](https://github.com/blisspixel/quotabot/actions/workflows/ci.yml)
[![License: Apache 2.0](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)

**The local AI quota control plane.**

Check remaining quota across your AI coding subscriptions, inspect ready models
on local runtimes (`Ollama`, `LM Studio`, `Lemonade`, `llama.cpp`), and route the
next agent turn or CLI command cleanly. Zero proxy hops, zero prompts or source
code read, zero usage tokens spent.

```text
$ quotabot suggest
next  Claude   81% free   weekly resets Thu 3:00 PM   [authoritative, quota plan]
alt   Codex    64% free   weekly resets Sat 11:00 AM  [authoritative, quota plan]
safe  llama.cpp  qwen2.5-coder-14b-q4_k_m loaded (16K running context)

$ quotabot connect claude --verify
MCP self-check passed: 11 tools listed in 18ms
```

*Illustrative example; run `quotabot connect` to print copy-only snippets for
your installed harnesses.*

## Why quotabot

| Tool category | Knows subscription reset & spend windows | Coordinates multi-agent leases & MCP | Zero inference proxy / zero prompt access |
|---|---|---|---|
| **Menu-bar quota widgets** | Usually read-only | No routing, leases, or MCP server | Local UI only |
| **API / router proxies** | Focused on API keys & tokens | Requests pass through the proxy | Sits inline with prompts & responses |
| **quotabot** | **Yes**, fail-closed across windows | **Yes**, MCP, HTTP leases, outcome feedback, `wait` | **Yes**, metadata-only advisor, never a proxy |

## How agent routing works

```mermaid
flowchart LR
  Agent["Coding Agent or Harness"] -->|"decide_now / suggest_provider"| Core["quotabot MCP or HTTP Advisor"]
  Core -->|"reserve_provider / renew_lease"| Leases["Local File Lease Store"]
  Agent -->|"runs work directly with provider"| Provider["Claude / Codex / Antigravity / Local Runtime"]
  Provider -->|"if throttled or saturated"| Wait["quotabot wait / report-outcome"]
  Wait -->|"capacity_restored / pipe penalty"| Core
  Agent -->|"release_provider"| Leases
```

Quota reads make no generation calls and never modify host credentials or
application configs. Failed or drifted reads fail closed on availability and hold
the last trusted reading visibly stale until verified recovery.

> **Current stable:** 0.17.0.
> **Pending publication:** 0.18.0.

## What it looks like

<table>
  <tr>
    <td width="50%" align="center">
      <a href="docs/gallery/quota.png"><img src="docs/gallery/quota.png" alt="Quota overview with remaining five-hour and weekly allowances" width="420"></a><br>
      <strong>Quota at a glance</strong><br>
      Remaining allowance and the next available account.
    </td>
    <td width="50%" align="center">
      <a href="docs/gallery/local-models.png"><img src="docs/gallery/local-models.png" alt="Local model details with loaded state, context, capabilities and memory evidence" width="420"></a><br>
      <strong>Local model detail</strong><br>
      Loaded state, active context, capabilities, and memory fit.
    </td>
  </tr>
  <tr>
    <td width="50%" align="center">
      <a href="docs/gallery/analytics.png"><img src="docs/gallery/analytics.png" alt="Ninety-day quota distributions and reliability trends" width="420"></a><br>
      <strong>Usage over time</strong><br>
      Compare headroom, reliability, and changing demand.
    </td>
    <td width="50%" align="center">
      <a href="docs/gallery/terminal.png"><img src="docs/gallery/terminal.png" alt="quotabot top terminal view with quota bars and a provider recommendation" width="420"></a><br>
      <strong>Terminal dashboard</strong><br>
      Keep quota advice beside your command-line work.
    </td>
  </tr>
</table>

Synthetic demo data rendered with the real app widgets and terminal renderer.
Click any image for full size, or see the [gallery](docs/gallery/README.md) for
the compact mini strip and reproduction steps.

## Quick start

Install the latest checksum-verified CLI release.

**macOS / Linux**

```bash
curl -fsSL https://raw.githubusercontent.com/blisspixel/quotabot/main/install.sh | bash
```

**Windows PowerShell**

```powershell
irm https://raw.githubusercontent.com/blisspixel/quotabot/main/install.ps1 | iex
```

Restart the terminal, then inspect your setup and connect your agent harness:

```bash
quotabot doctor
quotabot suggest
quotabot connect
```

`doctor` explains missing, stale, drifted, or sign-in-needed sources with
typed `failure_category` classifications and exact repair commands. `suggest`
ranks usable accounts and supplies an on-device fallback when available.
`quotabot connect` detects installed harnesses (`claude`, `codex`, `opencode-1`,
`opencode-2`, `openclaw`, `hermes`, `antigravity`, `litellm`) and prints
copy-only MCP and content-free outcome hook configs without touching host files.
Run `quotabot update` to stay current. See the [setup guide](docs/SETUP.md) for
inspect-before-run installation, login, multi-machine setup, rollback, and
uninstall.

## Core commands

### Everyday use

| Goal | Command |
|---|---|
| Show the full quota snapshot | `quotabot` or `quotabot --json` |
| Diagnose failures and failure categories | `quotabot doctor` (`--json`) |
| Recommend an account with usable quota | `quotabot suggest` |
| Prefer local capacity / preserve a reserve | `quotabot suggest --local-first` / `--quota-stretch` |
| Pick a concrete model for a task | `quotabot suggest --task=hard` |
| Inspect model availability and budget | `quotabot models` |
| Watch live changes in the terminal | `quotabot top` |
| Check one provider or hide cancelled plans | `quotabot check claude` / `quotabot hide kiro` |
| Inspect reported token activity | `quotabot activity` / `quotabot activity --codex-account` |
| Inspect saved Omarchy account windows | `quotabot omarchy-accounts` |

Activity describes past use. The optional Codex account view keeps provider
dates separate from machine activity, with missing days shown as unknown.
See the [account verification guide](docs/ACTIVITY-VERIFICATION.md) for
the offline date and count comparison.

### Agent control & automation

| Goal | Command |
|---|---|
| Print harness MCP & hook configs + self-check | `quotabot connect [harness] [--transport=stdio\|http] [--verify]` |
| Manage cross-agent local routing leases | `quotabot lease [list\|reserve\|renew\|release]` |
| Block until confirmed capacity returns | `quotabot wait <provider> [--min-free=N] [--deadline=15m]` |
| Stream alerts or capacity-restored webhooks | `quotabot watch --on-restore --webhook=http://127.0.0.1:9000` |
| Record content-free harness outcome enums | `quotabot report-outcome --provider=claude --outcome=rate_limit` |
| Run the MCP server (stdio or loopback HTTP) | `quotabot mcp` / `quotabot mcp --http` |
| Verify integrity and audit reads/hosts | `quotabot verify` / `quotabot explain` |

By default, provider routing balances included quota and falls back to local
capacity when subscriptions are low, while model suggestions stay within
included quota and local runtimes unless you opt in with `--budget=any`.
Full command reference, profiles, capability filters, alerts, and routing
receipts live in [docs/USAGE.md](docs/USAGE.md); the scoring, shrinkage, and
calibration math lives in [docs/ROUTING-MATH.md](docs/ROUTING-MATH.md).

## Supported sources

- **Cloud subscriptions and apps:** Claude, Codex, Antigravity / Gemini, Grok,
  Cursor (passive plan detection), Windsurf / Devin, and Kiro.
- **Status only:** NVIDIA NIM catalog reachability and Higgsfield media
  credits via its signed-in CLI. Neither qualifies a coding route.
- **Local runtimes:** Ollama, LM Studio, Lemonade, and llama.cpp
  (`llama-server` via loopback `/v1/models` and `/props`), reporting loaded
  models, active context, KV-aware memory fit when metadata is available, and
  host RAM/VRAM evidence. Cloud-offloaded and upstream routes are excluded
  from local budgets. An optional [fitr measurement](docs/SCHEMA.md#local-measurement-evidence)
  can annotate a matching model, device and task. The reader has fixture
  coverage while the upstream export is pending.
- **Manual entries:** explicitly labeled as self-reported.

Endpoints, auth behavior, scope limits, and multi-machine trade-offs are
documented in [Data sources](docs/DATA_SOURCES.md),
[Provider CLIs](docs/PROVIDER_CLIS.md), and the
[multi-machine quota review](docs/research/2026-12-07-multi-machine-quota.md).

## Desktop app

- Open **Settings** from the tray or dashboard. Under **Cards**, select
  **Show all** to restore hidden cards in the current profile, or **Manage
  provider accounts** to review connections. Turning off account names hides
  them on the dashboard; setup and context menus still identify accounts.
- Right-click a card to change visible cards or open **Refresh and alert
  settings**. **Window** controls text size and theme. **Route** selects a
  profile.
- When Antigravity pools run out at different times, check the named rows for
  each reset; the CLI also lists the reset beside each spent pool.
- On the **Quota Analytics** screen, compare local models side-by-side and
  inspect local LiteLLM proxy plus harness pipe penalties.

Portable desktop bundles are published alongside the CLI for Windows, macOS,
and Linux, and include an opt-in **Check for updates** action on the Settings
**Updates** page plus **Install latest update** (never automatic on launch).
Outside testers on Linux can run the fixture-only activity trial with
`./quotabot --activity-study` ([participant instructions](docs/ACTIVITY-TRIAL.md)).
Verification, Linux AppIndicator prerequisites, launch, update, rollback, and
uninstall live in [Desktop release bundles](docs/DESKTOP-DISTRIBUTION.md);
source setup and packaging live in [Building from source](docs/BUILDING.md).

## Agents and integrations

- **MCP server (`quotabot mcp`):** stdio and authenticated loopback Streamable
  HTTP exposing `list_quotas`, `suggest_provider`, `decide_now`,
  `reserve_provider`, `renew_lease`, `release_provider`, `report_outcome`,
  `provider_with_most_headroom`, `check_provider_availability`, `list_models`,
  and `suggest_model`, plus `quotas://current` and `quotas://alerts`
  subscriptions. See [docs/AGENT-GUIDE.md](docs/AGENT-GUIDE.md) and
  [docs/SCHEMA.md](docs/SCHEMA.md).
- **Integrations:** [LiteLLM router](integrations/litellm/),
  [minimal MCP clients](integrations/mcp_clients/),
  [harness setup pack](integrations/harnesses/) (OpenClaw, Hermes, OpenCode 1
  and 2, pi, NemoClaw),
  [portable Agent Plugin](integrations/agent_plugin/), and the
  [Omarchy bar widget](integrations/omarchy/).

Integrations supply quota advice only; they never proxy prompts, bypass provider
limits, or silently enable paid fallback.

## Privacy and trust boundary

- No quotabot account, hosted service, advertising, or telemetry.
- No model calls or reads of prompts, code, model output, or user content.
- Local metadata stays local; live adapters contact only each provider's own
  quota or model-list metadata endpoint (plus Antigravity onboarding when
  required).
- Update checks run only on explicit user action and install one exact
  checksum-verified tag.
- Routing fails soft so callers continue cleanly if quotabot is unreachable.

Run `quotabot explain` to inspect every local file and network destination per
adapter. Full promises and architecture: [Principles](docs/PRINCIPLES.md),
[Security](SECURITY.md), and [Architecture](docs/ARCHITECTURE.md).

## Release status

quotabot remains under active 0.x development. Installed harness proof,
idle-machine account freshness, a positive on-device producer, supported Claude
quota integration, and native publisher signing remain 1.0 release gates (see
[roadmap Next](ROADMAP.md#next), [documentation index](docs/README.md), and
[signing readiness](docs/RELEASE-SIGNING.md)).

Current verified stable release: [v0.17.0](https://github.com/blisspixel/quotabot/releases/tag/v0.17.0)
([main CI](https://github.com/blisspixel/quotabot/actions/runs/52100613811),
[Release workflow](https://github.com/blisspixel/quotabot/actions/runs/52114091139),
[Install smoke](https://github.com/blisspixel/quotabot/actions/runs/52127883596)).
Full release history is in [CHANGELOG.md](CHANGELOG.md).

## Disclaimer

quotabot is independent and unofficial. Quota metadata is best-effort; verify
billing and compliance against each provider. Provided "AS IS", without
warranty, under the [Apache License 2.0](LICENSE).
