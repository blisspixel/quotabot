# Documentation

Start with the shortest path for what you need.

## Project status

The current verified stable release is 0.11.26.

Version 0.11.26 ships security and trust-boundary hardening (Base64 UTF-8
PowerShell ACL paths, strict SID validation, POSIX absolute-path `chmod`,
System32/non-CWD executable resolution, default no-redirect bounded metadata
reads across Dart and TypeScript MCP HTTP, symlink-refusing exclusive atomic
writes, hardened git theme clone, and install/uninstall process lifecycle
guards), core correctness fixes (file_guard lock leak, account-scoped CLI
calibration buckets, KV-cache context-aware local route advice, zero outbound
Claude `/profile` calls during deferred cooldowns, and finite Insights JSON),
upgraded desktop card right-click menus with account/plan/status metadata and
in-app Codex/Grok/Antigravity account connect, Settings Display theme selector,
Analytics chart fixes, and refreshed gallery screenshots and docs.
[Release notes](https://github.com/blisspixel/quotabot/releases/tag/v0.11.26)

The release passed [three-OS main CI](https://github.com/blisspixel/quotabot/actions/runs/48123392456),
[Release workflow](https://github.com/blisspixel/quotabot/actions/runs/48123523976), and
[published Install smoke](https://github.com/blisspixel/quotabot/actions/runs/48155767115).
The immutable fourteen-asset set contains four CLI and three desktop
archive/checksum pairs. Publication verified exact workflow provenance and
fresh downloads. Unpinned Latest smoke covers clean install, upgrade from
0.11.24, persistent state, source setup, and stable-channel resolution on
Windows, macOS, and Linux. Desktop checks verify Windows/Linux startup and
the installed macOS bundle.

Current Windows and macOS artifacts remain unsigned transition artifacts.
Native publisher signing, supported Claude quota integration, real-account
idle-machine refresh, stronger local execution-scope evidence, and modern MCP
support retain their own acceptance criteria in [roadmap Next](../ROADMAP.md#next).
Expanded Claude credential discovery is deferred pending a supported path or
provider confirmation. The protected 0.11.12 candidate remains unpublished.
Automated checks do not establish native assistive-technology interaction or
provider-account truth. See [Building](BUILDING.md), [Security](../SECURITY.md),
and [Setup](SETUP.md).

## Install and first success

- [SETUP.md](SETUP.md): install, run `doctor`, connect providers, and recover
  from common first-run states.
- [BUILDING.md](BUILDING.md): build the CLI and desktop application from source.
- [RELEASE-SIGNING.md](RELEASE-SIGNING.md): provision, activate, rehearse, and
  verify the protected native signing environments.
- [DESKTOP-DISTRIBUTION.md](DESKTOP-DISTRIBUTION.md): verify, run, update,
  roll back, and uninstall native desktop release bundles.

## Use the product

- [USAGE.md](USAGE.md): desktop, terminal, routing, alerts, reports, MCP, and
  HTTP reference.
- [PROVIDER_CLIS.md](PROVIDER_CLIS.md): cross-check quotabot against each
  provider's own usage surface.

## Understand and trust the result

- [PRINCIPLES.md](PRINCIPLES.md): what quotabot refuses to do - no account,
  subscription, telemetry, or inference - why each refusal exists, and the
  command that verifies it.
- [DATA_SOURCES.md](DATA_SOURCES.md): source, auth, scope, and limitations for
  every provider class.
- [SCHEMA.md](SCHEMA.md): stable JSON and MCP output contracts.
- [ROUTING-MATH.md](ROUTING-MATH.md): implemented routing factors, assumptions,
  and research directions.

## Build and extend

- [Agent harness setup](../integrations/harnesses/README.md) prints reviewed
  OpenClaw, Hermes, and OpenCode 1 and 2 configuration without opening a host
  config or reading a credential. OpenCode 2 follows the published V2 document.
  It includes pi and NemoClaw CLI recipes and explicit version and transport
  limits. Installed harness clients were not loaded.
- [Omarchy bar widget](../integrations/omarchy/README.md) maps quotabot JSON
  into a redacted Omarchy 4.0.4 panel. It does not write stock agent usage
  records. Unit fixtures are not an installed-shell proof.

- [ARCHITECTURE.md](ARCHITECTURE.md): code boundaries and data flow.
- [PRODUCT-STRATEGY.md](PRODUCT-STRATEGY.md): product choices and current
  external evidence, including the reason behind the roadmap order.
- [../ROADMAP.md](../ROADMAP.md): the sole immediate priority, ordered work, and
  release gates.
- [December 7 multi-machine quota review](research/2026-12-07-multi-machine-quota.md):
  provider-by-provider account-wide vs machine-local quota surfaces, refresh
  rotation pitfalls, and single-poller hub patterns across machines.
- [December 1 Omarchy comparison](research/2026-12-01-omarchy-activity.md) and
  [December 2 activity study](research/2026-12-02-activity-study.md):
  account windows, activity totals, and desktop study evidence.
- [October 11 issue review](research/2026-10-11-issue-review.md): shared Claude
  captures, concrete local-model advice, primary sources, and validation scope
  for the verified 0.11.11 release. ROADMAP Next owns remaining work.
- [October 11 next quality review](research/2026-10-11-next-quality-review.md):
  README-driven priorities, current credential and runtime contracts, and the
  bounded MCP maintenance increment. Preparation and native proof stay distinct.
- September 30 evidence: [review and validation](research/2026-09-30-review.md),
  [subscription quota](research/2026-09-30-subscription-quotas.md),
  [provider policies](research/2026-09-30-provider-policy-updates.md),
  [local status](research/2026-09-30-local-runtime-status.md),
  [routing](research/2026-09-30-model-routing.md), and
  [code quality](research/2026-09-30-code-quality.md). These reports are evidence;
  ROADMAP Next owns the selected work and its acceptance criteria.
  Earlier September research: [local models](research/2026-09-local-models.md),
  [native platform quality](research/2026-09-platform-quality.md),
  [provider reliability](research/2026-09-provider-reliability.md), and
  [agent harness compatibility](research/2026-09-harnesses.md). Each records
  current evidence separately from proposed work and untested support.
- [../CONTRIBUTING.md](../CONTRIBUTING.md): contribution and validation rules.
- [../SECURITY.md](../SECURITY.md): trust boundaries and private vulnerability
  reporting.

For agent integration, see [AGENT-GUIDE.md](AGENT-GUIDE.md),
[../AGENTS.md](../AGENTS.md),
[../integrations/mcp_clients/](../integrations/mcp_clients/), and
[../integrations/litellm/](../integrations/litellm/).
