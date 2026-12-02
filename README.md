# quotabot

[![CI](https://github.com/blisspixel/quotabot/actions/workflows/ci.yml/badge.svg)](https://github.com/blisspixel/quotabot/actions/workflows/ci.yml)
[![License: Apache 2.0](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)

**htop for your agentic-AI quota plans.**

quotabot shows how much included quota remains across AI coding subscriptions
and recommends where to send the next request. It also shows supported local
models, loaded state, context, and available hardware evidence, so you can use
on-device capacity directly or fall back when subscription caps are low.

> **Current stable:** 0.11.20. quotabot remains under active 0.x development.
> **Pending publication:** 0.11.21.
> **Next:** installed harness proof, idle-machine account freshness, a positive
> on-device producer, and a supported Claude quota integration remain open.
> Native signing proceeds alongside product development and remains a 1.0
> release gate. See [roadmap Next](ROADMAP.md#next)
> and the [documentation index](docs/README.md).

The [October 11 quality review](docs/research/2026-10-11-next-quality-review.md)
checks these priorities against current provider and runtime contracts. Version
0.11.14 distinguishes absent subscription quota from measured low quota and
reports doctor sign-in readiness without treating it as quota evidence. It
includes the 0.11.13 bounded MCP stdio and owned Windows pipe cancellation
while preserving legacy negotiation; modern protocol support retains a separate acceptance matrix.

Release notes state each artifact's Windows and macOS signing status. Current
artifacts are unsigned; [signing readiness](docs/RELEASE-SIGNING.md) proceeds
alongside product development.

quotabot is a local advisor, not a proxy. Quota and routing reads make no model
calls, spend no usage tokens, and never read prompts or source code. The CLI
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
      Inspect what is loaded and what the runtime reports.
    </td>
  </tr>
  <tr>
    <td width="50%" align="center">
      <a href="docs/gallery/analytics.png"><img src="docs/gallery/analytics.png" alt="Ninety-day quota distributions and reliability trends" width="420"></a><br>
      <strong>Usage over time</strong><br>
      Compare headroom, reliability and changing demand.
    </td>
    <td width="50%" align="center">
      <a href="docs/gallery/terminal.png"><img src="docs/gallery/terminal.png" alt="quotabot top terminal view with quota bars and a provider recommendation" width="420"></a><br>
      <strong>The terminal dashboard</strong><br>
      Keep quota advice beside your command-line work.
    </td>
  </tr>
</table>

<p align="center">
  <a href="docs/gallery/mini.png"><img src="docs/gallery/mini.png" alt="Wide mini view with the suggested account and provider status indicators" width="860"></a><br>
  <strong>Mini view</strong> - a quiet status strip alongside your work.
</p>

Synthetic demo data, rendered with the real app widgets and terminal renderer.
Click any image for the full size. [Reproduce the gallery](docs/gallery/README.md).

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

`doctor` explains stale or unavailable evidence and gives a repair command.
Recent successful Claude reads are shared across processes for up to 20 minutes
with their original capture time, reducing avoidable usage-endpoint throttling.
`live shared` distinguishes this from stale fallback. Add `--fresh` to a quota
read to bypass sharing while retaining provider backoff. Set
`QUOTABOT_MIN_LIVE_INTERVAL` to 0 through 60 seconds to override that window.
Other providers keep a 30 second share.
Sharing requires a current credential and a provider-proven account identity;
other providers retain their existing collection behavior.
`suggest` ranks usable subscriptions and supplies a local fallback when one is
available. Run `quotabot update` to keep the CLI current. If an older install
does not support that command or cannot discover the latest release, run the
installer once more. For inspect-before-run installation, login, updates,
rollback, and uninstall, use the [setup guide](docs/SETUP.md).

## Core commands

| Goal | Command |
|---|---|
| Show the full quota snapshot | `quotabot` or `quotabot --json` |
| Check one provider | `quotabot check claude` |
| Recommend an account with usable quota | `quotabot suggest` |
| Prefer a local runtime | `quotabot suggest --local-first` |
| Preserve an included-quota reserve | `quotabot suggest --quota-stretch` |
| Pick a model for a task | `quotabot suggest --task=hard` |
| Inspect model availability and budget | `quotabot models` |
| Watch quota and routing changes | `quotabot top` or `quotabot watch` |
| Hide a cancelled subscription | `quotabot hide kiro` |
| Require selected reads to be live | `quotabot verify --require-live` |
| Install the latest release for this channel | `quotabot update` |
| Connect an agent to quota advice | `quotabot mcp` |

When provider advice includes a local runtime, it also names a model that
meets a default 32K context heuristic, or explains the shortfall. Running context
and a cold model's advertised maximum remain distinct. This advice does not
change provider eligibility or existing concrete-model ordering. Use
`quotabot suggest --provider-route --min-context=65536` to explicitly gate
provider and fallback eligibility on a different context requirement.

Provider routing is balanced by default. `--local-first` prefers eligible local
runtime candidates immediately. `--quota-stretch` keeps fresh measured included
quota above a reserve before preferring local capacity. Model suggestions use
included quota and local runtimes by default; paid or credit-backed catalog
entries require an explicit `--budget=any` opt-in.
Reported cloud and upstream routes are excluded from local budgets. Positive
execution-scope validation remains [planned work](ROADMAP.md#next): localhost
alone cannot prove that a runtime executes on this machine.

Capability hints describe what a model declares, not measured quality. A model
catalog also cannot establish access through a particular account or harness.
The [September 30 review](docs/research/2026-09-30-review.md) checks current
models, quota/reset policies, local status sources, and routing integrations;
it records the research behind 0.11.7, follow-up source verification, and the
remaining gaps.

See the [usage guide](docs/USAGE.md) for profiles, accounts, model capability
filters, alerts, analytics, drift recovery, routing receipts, and every command.

## Supported sources

Supported cloud and application sources include Claude, Codex, Antigravity /
Gemini, Grok, Cursor, Windsurf / Devin, Kiro, and optional NVIDIA NIM discovery. Cursor
3.x support passively detects an owner-bound local plan, but Cursor does not
persist its current quota pools in the supported local state, so quotabot cannot
yet route on Cursor headroom. Local sources are Ollama, LM Studio, and Lemonade. Their summaries
lead with what is loaded now, the active context limit, and runtime-reported GPU
residency when available; installed count and disk size remain secondary
inventory detail. Bounded host evidence can add RAM, VRAM, and supported GPU
activity without attributing shared machine load to a model. Manual entries
remain explicitly self-reported. Exact endpoints, evidence classes, credential
behavior, and limitations are in [Data sources](docs/DATA_SOURCES.md);
provider-owned cross-checks are in [Provider CLIs](docs/PROVIDER_CLIS.md).

## Desktop app

Portable desktop bundles are published for Windows, macOS, and Linux alongside
the CLI. The app is optional. Each local runtime's **Models** control opens its
inventory with loaded state, reported capabilities, context, and advisory
memory fit. See the [local-model view](docs/USAGE.md#the-desktop-widget).
Windows signing and macOS signing, notarization, and stapling remain pre-1.0
trust gates; each release states its artifacts' signing status.
The grouped Settings dialog includes the installed build, **Check for
updates**, and **Install latest update**. GitHub is contacted only after those
actions. Check shows the latest candidate and latest stable separately.
Install runs the checksum-verified updater. It replaces the CLI, and the
managed tray app when one is already installed. A running tray closes during
that swap and opens again afterward. A hand-extracted portable copy stays
where it is. `quotabot update` and `quotabot doctor` name that copy when its
embedded version differs from the CLI, including the path and the
checksum-verified archive. For that copy, open the release, download the
desktop archive for your OS, verify the `.sha256` sidecar, extract it into a
new folder, quit the old copy, and launch the new one.
Stable builds recommend stable updates without
hiding newer previews; release candidates follow the preview channel. The app
never checks automatically or prompts on launch.
Verification, launch, update, rollback, and uninstall belong in [Desktop
release bundles](docs/DESKTOP-DISTRIBUTION.md). Source setup and packaging are
in [Building from source](docs/BUILDING.md).

## Agents and integrations

Run `quotabot mcp` with a release CLI from 0.11.0 onward. The MCP server supports
stdio and authenticated loopback HTTP. Its complete
tool and schema contract is in [AGENTS.md](AGENTS.md). See the
[LiteLLM integration](integrations/litellm/) and
[minimal MCP clients](integrations/mcp_clients/) for working examples. The
[harness setup pack](integrations/harnesses/) prints versioned advisory
configuration for OpenClaw, Hermes, and OpenCode 1 and 2, with CLI recipes for
pi and NemoClaw. OpenCode 2 follows the published V2 document. It checks
configuration and the quotabot entrypoint; installed-harness loading remains a
separate compatibility check. The
[September harness review](docs/research/2026-09-harnesses.md) records the
versioned OpenClaw, NemoClaw, pi, Hermes, and OpenCode integration plan and its
current limits. Exposing MCP advice does not automatically switch a harness's
model or grant API access through a coding subscription.

For clients that support [Agent Plugins](https://agent-plugins.org/), the
[portable package](integrations/agent_plugin/) supplies the same quota advice
and MCP connection. quotabot reports which configured accounts have usable
included quota; a harness chooses through its supported access under provider
terms. Local-model suggestions are optional, and no integration overrides a
provider limit or silently enables paid fallback.

Omarchy 4.5's built-in Agents panel shows daily and seven-day token use,
prompts, sessions, plan windows and account controls. The separate
[quotabot widget](integrations/omarchy/) adds remaining quota, evidence
freshness and the next recommended route, including local runtimes. It
ships in the Linux CLI archive. Native panel compatibility was originally
targeted at 4.0.4; the 4.5 archive check verifies the packaged files.
In source after 0.11.20, `quotabot omarchy-accounts` inspects recent general
quota windows for saved Omarchy accounts. `quotabot activity` also shows reported tokens today
and over seven local dates from existing Omarchy summaries. Use
`quotabot activity --json` for dated counts and coverage. Independently,
`quotabot activity --codex-account` shows the Codex account's provider-dated
buckets from its file-backed login on supported hosts.
See the [feature comparison](docs/research/2026-12-01-omarchy-activity.md)
and [activity roadmap](ROADMAP.md#activity-and-quota).

## Privacy and trust boundary

- No quotabot account, hosted service, advertising, or telemetry.
- No model calls or reads of prompts, code, model output, or other user content.
- Local metadata stays local. Live adapters contact only provider quota or
  model-list metadata endpoints; Antigravity may perform required onboarding.
- CLI and desktop update checks read public GitHub release metadata only after
  the user invokes them. They send no quota, account, history, prompt, or code
  data. `quotabot update` installs one exact tag with its required checksum.
- Plain loopback HTTP reads pseudonymize email-shaped account labels unless the
  caller supplies the server's owner-only bearer token. The bundled LiteLLM
  router proves the identity of the exact loopback server connection before it
  sends that token, so exact account routing remains available without trusting
  whichever process happened to bind the configured port first.
- Routing fails soft, so callers can continue if quotabot is unavailable.

Run `quotabot explain` to inspect files and network destinations used by each
adapter. The complete promises and verification methods are in
[Principles](docs/PRINCIPLES.md), [Security](SECURITY.md), and
[Architecture](docs/ARCHITECTURE.md).

## Release and project status

Version [0.11.20](https://github.com/blisspixel/quotabot/releases/tag/v0.11.20) refreshes
the Antigravity catalog for the November 18 removals, pins hosted Ubuntu
jobs to 26.04, and admits the Lemonade guest-container recipes rocmfpx,
halogen, and gufo. Catalog ids are the stable prefixes of the account's
agy models list. The Gemini API audit covers only Gemini ids. Claude rows
omit context length. Container format is not on-device proof. The 0.11.19
catalog refresh, patched dependency pins, Python 3.15.2 and Node 26.13.1
CI defaults, and uncancelled workflow runs remain. LiteLLM is tested on
Python 3.11 through 3.15.2. Installer tests compile a sleeper, and the
Linux desktop build keeps the tray_manager 0.5.3 deprecation as a warning.
The 0.11.18 Claude user-agent, shared capture, N% free display, Antigravity
models window, and first-run dismissal remain. The 0.11.17 route line,
theme files, and aged Omarchy display remain. The 0.11.16 hand-extracted
desktop notice remains: that copy stays in place, and the desktop dialog
uses the installed CLI version. Managed desktop updates from 0.11.15
remain. Earlier quota-readiness and bounded MCP contracts remain in
effect. See the
[changelog](CHANGELOG.md) and
[quality review](docs/research/2026-10-11-next-quality-review.md).

The release passed [three-OS main CI](https://github.com/blisspixel/quotabot/actions/runs/44184138903),
[Release workflow](https://github.com/blisspixel/quotabot/actions/runs/44192708464), and
[published Install smoke](https://github.com/blisspixel/quotabot/actions/runs/44202370286).
The immutable fourteen-asset set contains four CLI and three desktop
archive/checksum pairs. Publication verified exact workflow provenance and
fresh downloads. Unpinned Latest smoke covers clean install, upgrade from
0.11.19, persistent state, source setup, and stable-channel resolution on
Windows, macOS, and Linux. Desktop checks verify Windows/Linux startup and
the installed macOS bundle.

Current Windows and macOS artifacts remain unsigned transition artifacts.
Native publisher signing, supported Claude quota integration, real-account
idle-machine refresh, stronger local execution-scope evidence, and modern MCP
support retain their own acceptance criteria in [roadmap Next](ROADMAP.md#next).
Expanded Claude credential discovery is deferred pending a supported path or
provider confirmation. The protected 0.11.12 candidate remains unpublished.
Automated checks do not establish native assistive-technology interaction or
provider-account truth. See [Building](docs/BUILDING.md), [Security](SECURITY.md),
and the [documentation index](docs/README.md).

## Disclaimer

quotabot is independent and unofficial. Quota metadata is best-effort; verify
billing and compliance against each provider. Provided "AS IS", without
warranty, under the [Apache License 2.0](LICENSE).
