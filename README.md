# quotabot

[![CI](https://github.com/blisspixel/quotabot/actions/workflows/ci.yml/badge.svg)](https://github.com/blisspixel/quotabot/actions/workflows/ci.yml)
[![License: Apache 2.0](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)

**htop for your agentic-AI quota plans.**

quotabot shows how much included quota remains across AI coding subscriptions
and recommends where to send the next request. It also inspects supported local
runtimes (loaded models, active context, and memory/hardware fit) so you can
route on-device directly or fall back when subscription caps run low.

> **Current stable:** 0.11.28. quotabot remains under active 0.x development.
> **Pending publication:** 0.12.0.
> **Next:** installed harness proof, idle-machine account freshness, a positive
> on-device producer, and a supported Claude quota integration remain open.
> Native signing proceeds alongside product development and remains a 1.0
> release gate. See [roadmap Next](ROADMAP.md#next) and the
> [documentation index](docs/README.md).

quotabot is a local advisor, not a proxy. Quota and routing reads make no model
calls, spend zero usage tokens, and never read prompts or source code. The CLI
is the complete workflow; the desktop app is optional.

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

Restart the terminal, then run:

```bash
quotabot doctor
quotabot suggest
```

`doctor` explains missing, stale, or sign-in-needed sources with exact repair
commands. `suggest` ranks usable accounts and supplies a local fallback when one
is available. Run `quotabot update` to stay current. See the
[setup guide](docs/SETUP.md) for inspect-before-run installation, login,
multi-machine setup, updates, rollback, and uninstall.

## Core commands

| Goal | Command |
|---|---|
| Show the full quota snapshot | `quotabot` or `quotabot --json` |
| Recommend an account with usable quota | `quotabot suggest` |
| Prefer local capacity / preserve a reserve | `quotabot suggest --local-first` / `--quota-stretch` |
| Pick a concrete model for a task | `quotabot suggest --task=hard` |
| Inspect model availability and budget | `quotabot models` |
| Check one provider or watch live changes | `quotabot check claude` / `quotabot top` |
| Wait for recovery or report outcome | `quotabot wait claude` / `quotabot report-outcome` |
| Inspect reported token activity | `quotabot activity` / `quotabot activity --codex-account` |
| Inspect saved Omarchy account windows | `quotabot omarchy-accounts` |
| Hide a cancelled subscription | `quotabot hide kiro` |
| Connect an agent over MCP | `quotabot mcp` |

By default, provider routing balances included quota and falls back to local
capacity when subscriptions are low, while model suggestions stay within
included quota and local runtimes unless you opt in with `--budget=any`.
Full command reference, profiles, capability filters, alerts, and routing
receipts live in [docs/USAGE.md](docs/USAGE.md); the scoring, shrinkage, and
calibration math lives in [docs/ROUTING-MATH.md](docs/ROUTING-MATH.md).

## Supported sources

- **Cloud subscriptions and apps:** Claude, Codex, Antigravity / Gemini, Grok,
  Cursor (passive plan detection), Windsurf / Devin, Kiro, and optional NVIDIA
  NIM discovery.
- **Local runtimes:** Ollama, LM Studio, and Lemonade, reporting loaded models,
  active context, KV-aware memory fit when metadata is available, and host
  RAM/VRAM evidence. Cloud-offloaded and upstream routes are excluded from local
  budgets.
- **Manual entries:** explicitly labeled as self-reported.

Endpoints, auth behavior, scope limits, and multi-machine trade-offs are
documented in [Data sources](docs/DATA_SOURCES.md),
[Provider CLIs](docs/PROVIDER_CLIS.md), and the
[multi-machine quota review](docs/research/2026-12-07-multi-machine-quota.md).

## Desktop app

- Open **Settings** from the tray or dashboard. Under **Cards**, select
  **Show all** to restore hidden cards in the current profile, or **Manage
  provider accounts** to review connections. Turning off account names hides
  them on the dashboard. Setup and right-click menus still identify accounts.
- Right-click a card to change visible cards or open **Refresh and alert
  settings**. **Window** controls text size and theme. **Route** selects a
  profile.
- When Antigravity pools run out at different times, check the named rows
  for each reset. The CLI also lists the reset beside each spent pool.

Portable desktop bundles are published alongside the CLI for Windows, macOS,
and Linux, and include an opt-in **Check for updates** action on the
Settings Updates page, plus **Install latest update**
(never automatic on launch). Both install the packaged archive for this
operating system and do not open a release page. Outside testers on Linux
can run the fixture-only activity trial with `./quotabot --activity-study`
([participant instructions](docs/ACTIVITY-TRIAL.md)).

Current Windows and macOS artifacts are unsigned while
[signing readiness](docs/RELEASE-SIGNING.md) proceeds as a 1.0 gate.
Verification, Linux AppIndicator prerequisites, launch, update, rollback, and
uninstall are in [Desktop release bundles](docs/DESKTOP-DISTRIBUTION.md);
source setup and packaging are in [Building from source](docs/BUILDING.md).

## Agents and integrations

- **MCP server (`quotabot mcp`):** stdio and authenticated loopback HTTP for
  agents and routers. See [docs/AGENT-GUIDE.md](docs/AGENT-GUIDE.md) and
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

Current verified stable release: [v0.11.28](https://github.com/blisspixel/quotabot/releases/tag/v0.11.28)
([main CI](https://github.com/blisspixel/quotabot/actions/runs/50564822249),
[Release workflow](https://github.com/blisspixel/quotabot/actions/runs/50569165559),
[Install smoke](https://github.com/blisspixel/quotabot/actions/runs/50576296909)).
Full release history is in [CHANGELOG.md](CHANGELOG.md); full verification
details and open 1.0 gates live in [docs/README.md](docs/README.md) and
[ROADMAP.md](ROADMAP.md#next).

## Disclaimer

quotabot is independent and unofficial. Quota metadata is best-effort; verify
billing and compliance against each provider. Provided "AS IS", without
warranty, under the [Apache License 2.0](LICENSE).
