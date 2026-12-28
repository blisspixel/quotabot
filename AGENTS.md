# quotabot

quotabot is a local AI quota advisor, not a proxy: a Dart collector plus an
optional Flutter desktop app sharing one pure decision core. It reads local
files and provider metadata endpoints (zero inference, zero usage tokens, no
prompts or code) to report remaining quota and recommend a route. See
[README.md](README.md) for product overview, [ROADMAP.md](ROADMAP.md#next) for
the active execution queue, and [docs/AGENT-GUIDE.md](docs/AGENT-GUIDE.md) for
the MCP, CLI, HTTP, and schema usage contract for agents calling quotabot.

The current verified stable release is 0.18.0.

## Layout and seams

- **Pure core, thin adapters.** Parsing, windowing, routing, drift, and
  forecasts live in `collector/lib/parsing.dart` (parts under
  `collector/lib/src/parsing/`), `analysis.dart`, `decision.dart`,
  `insights.dart`, `calibration.dart`, and `drift.dart` with no I/O. Adapters
  under `collector/lib/adapters/` fetch bytes and delegate; do not re-derive
  routing in adapters or UI.
- **One normalized model and registry.** `collector/lib/models.dart`
  (`ProviderQuota`) is the data contract, `decide()` in `decision.dart` is the
  routing front door, and built-in providers live as compile-time rows in
  `collector/lib/provider_adapters.dart` with sanitized fixtures under
  `collector/test/fixtures/provider_shapes/`.
- **One HTTP client and coordination seam.** Dart metadata uses
  `sharedHttpClient` (`collector/lib/http_client.dart`),
  `provider_read_gate.dart` for backoff, `expiring_single_flight.dart` for
  coalescing, and `sendMetadataRequest` (no redirects, bounded body) for local
  runtimes. LiteLLM loopback uses `integrations/litellm/local_metadata.py` with
  same-peer proof and cumulative deadlines.
- **Sources of truth.** Source, tests, lockfiles, and git outrank prose. Active
  priorities live only in [ROADMAP.md](ROADMAP.md#next); shipped work lives in
  [CHANGELOG.md](CHANGELOG.md) and git tags; dated files under `docs/research/`
  are evidence, not a queue.
- **Agent scratch directory.** `.agent/` (gitignored). Never store credentials
  there; anything durable belongs in tracked source, tests, fixtures, or docs.

<!-- agent-baseline v1. Shared across repositories. Edit the canonical copy, not this block. -->
## Working agreements

### Start tidy, stop tidy
Work here may come from several agent tools, and sessions can end partway through a task.
- **Check first.** Before new work, run `git fetch --prune`, then check `git worktree list`, local and remote branches, and open PRs. Finish, merge or park leftover work instead of starting a parallel attempt. Squash merges hide merged work from ancestry, so check PR state, not only `git branch --merged`.
- **Checkpoint and hand off.** Commit and push at meaningful checkpoints. Before stopping, leave a short handoff note in the PR or commit message saying what is done and what is next.
- **Keep the tree clean.** Fixtures, scratch scripts, logs and generated output go only in the designated test or temp locations or this repository's gitignored agent scratch directory. Remove scratch artifacts before finishing.
- **Leave no orphans.** Merge promptly, delete merged branches, and close finished PRs and issues. Remove a worktree or branch only once its work is merged or pushed, never with `--force`. Run `git worktree prune` for entries whose directories are gone.
- **Goal state.** One `main` with CI passing. Never leave `main` red or work stranded on a side branch.
- **Ask when unclear.** If it is unclear whether leftover work should be finished, kept or removed, stop and ask instead of guessing.

### Evidence over assertion
- Done means the repository's own checks pass on the exact revision and the evidence matches the claim: a test, a smoke run, a measurement. Say which commands ran and what they showed.
- The author of a change never certifies its own work. Tests you wrote or changed are judged by CI or an independent reviewer, not by your summary.
- Never weaken, skip or delete a check, test or lint rule to get green. Fix the root cause, or stop and report.

### Stay current
- Use the latest stable release of dependencies, toolchains, actions and base images. Pins and lockfiles exist for reproducibility and are bumped by automation; they are never a reason to stay on an old version.
- Never downgrade or pin back to make CI pass. A hold needs a reason, a linked upstream issue and an expiry date, and is tracked as debt.
- Fix security advisories by updating.

### Privacy, spend and CI
- Privacy first: no telemetry, analytics or phone-home code. Network calls only for the product's stated purpose.
- No paid service calls, cloud resources or new spend without the owner's explicit approval. Add a dependency only with a stated need.
- Private repositories run CI only on the self-hosted runners, with no hosted fallback. Public repositories never use self-hosted runners.
- Never cancel CI runs, and never set `cancel-in-progress: true`.

### Writing and attribution
- No AI or tool attribution anywhere: no `Co-authored-by` trailer naming a tool, model or bot, no "Generated with" lines, and no tool names as credit in commits, PRs, issues, release notes, comments or docs.
- No em dashes, en dashes or emoji in anything written to the repository or forge.
- Instruction files name no individuals. Say "the owner" or "the maintainer".
<!-- end agent-baseline v1 -->

## Verify

Toolchain: pinned in `.github/workflows/ci.yml`,
`tools/windows-space-safe-dart.ps1`, and [docs/BUILDING.md](docs/BUILDING.md).
Do not restate versions here. Confirm resolved tool versions before running
gates, and keep pub and pip resolution locked (`--enforce-lockfile`,
`--require-hashes`).

- **Portable contributor gates:** `pwsh tools/check.ps1` (Windows) and
  `bash tools/check.sh` (macOS / Linux) wrap space-safe Dart and Flutter paths,
  run native-asset commands serially within a package, and enforce overall plus
  per-module LCOV floors. On Windows, `tools/windows_collector_coverage.py`
  runs isolated groups and combines fresh coverage for every suite.
  `python tools/mutation_check.py` runs curated
  pure-core semantic mutants in an isolated copy of `collector/`.
- **Source setup:** `pwsh tools/setup.ps1` (Windows) or `bash tools/setup.sh`
  (macOS / Linux). Missing desktop OS build tools on Windows, macOS, or Linux
  skip the tray app automatically and still install the CLI.
- **Static and policy checks (from repo root):**
  ```bash
  python -m pip install --require-hashes -r tools/requirements-dev.txt
  python -m mypy
  python tools/check_authorship.py
  python -m ruff check .
  python -m ruff format --check .
  python -m unittest discover -s tools -p "test_*.py"
  python tools/check_release_version.py
  ```
- **Collector (`collector/`, >= 90% line coverage):**
  `dart pub get --enforce-lockfile`, `dart format --set-exit-if-changed .`,
  `dart analyze`, `dart test --fail-fast --coverage=coverage`, format LCOV,
  `python ../tools/check_lcov.py coverage/lcov.info 90`.
- **Desktop (`app/`, >= 80% line coverage):**
  `flutter pub get --enforce-lockfile`,
  `dart format --set-exit-if-changed lib test`, `flutter analyze --no-pub`,
  `flutter test --no-pub --coverage`,
  `python ../tools/check_lcov.py coverage/lcov.info 80`.
- **Integrations:** `unittest` in `integrations/harnesses`,
  `integrations/agent_plugin`, `integrations/omarchy`, `integrations/litellm`,
  and `npm ci && npm run typecheck` plus `test_mcp_client_snippets.py` in
  `integrations/mcp_clients`.

## Repository gates

- **Zero inference, read-only host state.** Quota reads never spend usage tokens
  or call generation endpoints. Never invoke provider print mode (`claude -p`) or
  scrape a TUI. Never write host application credential or state files.
- **Fail closed on untrusted quota, fail soft on missing quota.** Malformed or
  drifted reads never become 100% free; a spent longer window overrides a
  healthy shorter one. Keep access, execution scope, spend class, and measured
  balance distinct; validate all untrusted wire data at the boundary.
- **Dependency updates.** Keep Dependabot alerts enabled and bot PRs disabled.
  Never merge, amend, or reuse a Dependabot branch; recreate selected updates on
  a first-party branch with the native package manager and full gates.
- **History and authorship.** Fetch full branch/tag history and run
  `python tools/check_authorship.py` before pushing. Human authors only; no
  trailers on commits or PR bodies; new tags point directly to commits. See
  [docs/REPOSITORY-HISTORY.md](docs/REPOSITORY-HISTORY.md).
- **Workflow concurrency.** `ci.yml` has no concurrency group. Serialized
  workflows keep literal `cancel-in-progress: false` and `queue: max`.
- **Isolated tests and release discipline.** Tests use
  `setQuotabotDirOverrideForTesting` and temp directories, never real user
  state. Do not commit, push, publish, or tag unless asked.

## Deeper docs

- [docs/AGENT-GUIDE.md](docs/AGENT-GUIDE.md): MCP, CLI, HTTP, routing, and
  schema usage contract for AI agents calling quotabot.
- [docs/SCHEMA.md](docs/SCHEMA.md): public JSON and MCP schemas.
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): code boundaries and data flow.
- [docs/DATA_SOURCES.md](docs/DATA_SOURCES.md): per-provider evidence and auth.
- [docs/PRINCIPLES.md](docs/PRINCIPLES.md): product refusals and trust boundary.
- [CONTRIBUTING.md](CONTRIBUTING.md): contributor checklist and provider guide.
- [docs/BUILDING.md](docs/BUILDING.md): pinned toolchain and packaging commands.
- [docs/REPOSITORY-HISTORY.md](docs/REPOSITORY-HISTORY.md): authorship and tag
  provenance rules.
