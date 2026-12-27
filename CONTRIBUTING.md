# Contributing to quotabot

Thanks for your interest. quotabot is a small, local-first tool, and
contributions that keep it simple and correct are very welcome. Agents editing
this repository follow the repository rules in [AGENTS.md](AGENTS.md). The MCP
and CLI contract for agents using quotabot is in
[docs/AGENT-GUIDE.md](docs/AGENT-GUIDE.md).
[CLAUDE.md](CLAUDE.md) imports `AGENTS.md`.

## Ways to help

- **Report a bug or request a feature** via [issues](https://github.com/blisspixel/quotabot/issues).
  For a provider that reads wrong, run `quotabot verify --json` and
  `quotabot explain --reads --network`. Review the files before attaching them;
  redact account identifiers and local paths. Credential values and user content
  should never appear, but reports can still contain private machine metadata.
- **Add or fix a provider adapter.** Adapters are thin I/O shells over pure
  parsing; see [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) and
  [docs/DATA_SOURCES.md](docs/DATA_SOURCES.md).
- **Improve the widget, analytics, or routing.**

For security issues, do not open a public issue; see [SECURITY.md](SECURITY.md).

## Development setup

Use Flutter 3.50.0 with Dart 3.14.0, matching CI and release builds. Python
3.15.3 is the default. Python 3.11 through 3.15.3 are tested for LiteLLM.
Confirm that
`flutter`, `dart`, and a supported `python` resolve in the current shell before
running gates. See [Building from source](docs/BUILDING.md).

On Windows, use the supported space-safe entry points. They automatically map
the bundled Dart SDK to a temporary path without spaces before any collector or
Flutter native-asset command runs:

```powershell
# Build and install from source.
pwsh tools/setup.ps1

# Run the portable contributor gate.
pwsh tools/check.ps1
```

On macOS and Linux, `tools/setup.sh` and the desktop packagers remap a Flutter
or Dart SDK whose path contains spaces before native-asset commands run.

The Windows gate checks Flutter 3.50.0, Dart 3.14.0, and Python 3.15 before
running checks, and installs the hash-locked development tools into the selected
Python environment. A virtual environment is recommended.

The complete desktop gate requires Windows symlink support for Flutter plugins,
normally enabled through Windows Developer Mode. Source setup remains fail-soft:
if that desktop prerequisite is unavailable, it skips the app and still builds
and installs the CLI. The contributor gate stops so a desktop test is never
silently omitted.

On macOS or Linux, focused package checks can be run directly:

```bash
# Collector (CLI, MCP, HTTP, adapters)
cd collector
dart pub get
dart test

# App (desktop widget)
cd app
flutter pub get
flutter test
```

## Before you open a pull request

CI runs static policy, both Dart packages, the harness setup pack, the MCP clients, the LiteLLM router,
coverage floors, and native packaging. Stacked pull requests get the same
quality workflows as PRs into main. Run the portable gates locally first.
Workflow changes also require actionlint and ShellCheck. An actionlint run that
cannot find ShellCheck silently omits embedded shell analysis and does not
reproduce the complete static CI gate.
The exact platform package and readiness commands are in
[Building from source](docs/BUILDING.md#build-a-release-binary).
On Windows, `pwsh tools/check.ps1` runs the complete portable contributor gate
(including per-module collector LCOV floors) and is the supported invocation
when the Flutter SDK path may contain spaces; on macOS and Linux, `bash tools/check.sh`
is the matching POSIX portable gate.
Workflow lint, native packaging/readiness, signing, installed-client checks,
and hosted CI require their separate evidence. The command block below uses
Bash syntax for macOS and Linux.

```bash
# repository policy and release consistency
python -m pip install --require-hashes -r tools/requirements-dev.txt
python -m mypy
python tools/check_authorship.py
python -m ruff check .
python -m ruff format --check .
python -m unittest discover -s tools -p "test_*.py"
python tools/check_release_version.py

# collector, including the 90 percent line-coverage floor
cd collector
dart pub get --enforce-lockfile
dart format --set-exit-if-changed .
dart analyze
dart test --fail-fast --coverage=coverage
dart run coverage:format_coverage --lcov --check-ignore --in=coverage \
  --out=coverage/lcov.info --packages=.dart_tool/package_config.json \
  --report-on=lib
python ../tools/check_lcov.py coverage/lcov.info 90 \
  --module-floor lib/decision.dart=95 --module-floor lib/models.dart=92 \
  --module-floor lib/analysis.dart=92 --module-floor lib/calibration.dart=92 \
  --module-floor lib/leases.dart=90 --module-floor lib/drift.dart=85 \
  --module-floor lib/src/parsing/=90 --module-floor lib/adapters/=80 --summary

# app, including the 80 percent line-coverage floor
cd ../app
flutter pub get --enforce-lockfile
dart format --set-exit-if-changed lib test
flutter analyze --no-pub
flutter test --no-pub --coverage
python ../tools/check_lcov.py coverage/lcov.info 80

# Harness configuration and metadata-only MCP entrypoint, after collector tests
cd ..
QUOTABOT_HARNESS_SMOKE=1 python -m unittest discover \
  -s integrations/harnesses -p 'test_*.py'

# MCP client snippets
cd integrations/mcp_clients
npm ci
npm run typecheck
python -m unittest test_mcp_client_snippets.py

# LiteLLM router, with Python 3.11 through 3.15.3
cd ../litellm
python -m pip install --require-hashes -r requirements.txt
QUOTABOT_RUN_LITELLM_PROXY_TEST=1 python -m unittest \
  test_quotabot_router.py test_quotabot_proxy_integration.py

# Portable Agent Plugins package, using the same pinned Python dependencies
cd ../..
python -m unittest discover -s integrations/agent_plugin -p 'test_*.py'

# Omarchy display snapshot and lifecycle fixtures
python -m unittest discover -s integrations/omarchy -p 'test_*.py'
```

After native CLI packaging, set `QUOTABOT_PLUGIN_TEST_EXECUTABLE` to the
packaged executable to include the prepared plugin's initialization and
tool-list smoke. CI runs that check on Windows, macOS, and Linux. It uses
isolated empty profile paths and makes no quota or inference request.

Guidelines:

The strict Python gate covers the six maintained metadata/config modules in
`mypy.ini`, including the LiteLLM loopback transport. The SDK-facing router,
other tooling, and tests are not yet in that scope. Expand it with precise
boundary types and regression evidence. Ruff success does not prove type safety.
To regenerate development tools, use
`uv pip compile --universal --generate-hashes --python-version 3.11 --no-header -o tools/requirements-dev.txt tools/requirements-dev.in`.

- Keep changes focused and the diff small. One concern per pull request.
- Put logic in pure functions (parsing, analysis) with unit tests; keep adapters
  thin. The core carries high test coverage and CI enforces a floor.
- Match the surrounding style. No emoji in code, comments, or docs.
- Update [CHANGELOG.md](CHANGELOG.md) under "Unreleased" when behavior changes.
- New providers must read only local metadata, never make model/inference calls,
  and degrade gracefully (return account/plan with an explanatory note rather
  than throwing) when live data is unavailable.

## Dependency updates

Dependency alerts are advisory signals. Automated version-update and security
update pull requests are disabled; security alerts remain enabled. For every
selected update:

1. Read the upstream release notes, security advisory when applicable, and
   breaking-change or runtime requirements.
2. Create a first-party branch from current `main`. Never merge, amend, or reuse
   the Dependabot branch or commit.
3. Apply the update with the ecosystem's native package manager so manifests and
   lockfiles are regenerated from trusted inputs. Keep GitHub Actions pinned to
   full commit SHAs with the version in a trailing comment.
4. Review the complete transitive diff, licensing or maintainer changes, and any
   new install scripts or platform packages.
5. Run the relevant format, analysis, unit, coverage, packaging, integration,
   dependency-review, and security gates before merging.
6. Verify commit authorship and release notes before publishing. Do not import
   bot commits or generated contributor credits.

Each configured ecosystem has `open-pull-requests-limit: 0`; repository settings
also disable automated security fixes because that limit does not cover them.
Keep vulnerability alerts and the dependency-review gate enabled. The existing
advisory intake remains a fallback if a bot PR is opened: it reads only GitHub
metadata, closes the PR, and removes its branch without executing bot code.

## Add a provider in 10 minutes

Use this checklist for every provider adapter:

1. Confirm the provider exposes quota or local-runtime metadata only. Do not add
   model inference, prompt reads, code reads, or token-spending calls.
2. Add the adapter under `collector/lib/adapters/` as a thin I/O shell over pure
   parsing helpers. Keep provider ids lowercase and stable.
3. Add one sanitized provider-shape fixture under
   `collector/test/fixtures/provider_shapes/`. Remove tokens, emails, prompts,
   paths, and account identifiers.
4. Add one compile-time row to `collector/lib/provider_adapters.dart` with the
   provider id, display name, adapter class, cache behavior, multi-account flag,
   fixture parser kind, and fixture filename.
5. Extend the registry-driven parser fixture test when the provider needs a new
   fixture parser kind.
6. Wire collection through `collectAll()` only after the pure parser and registry
   tests are green.
7. Update `docs/DATA_SOURCES.md`, `docs/ARCHITECTURE.md`, `docs/SCHEMA.md` if
   the public contract changes, README when user setup changes, and CHANGELOG
   under `Unreleased` for notable behavior, release, or documentation
   corrections.
8. Treat [the roadmap Next section](ROADMAP.md#next) as the sole immediate-priority
   claim. Update it when that item closes or the evidence changes. Other docs may
   explain the same reasoning or link to it, but must not create a competing
   "now" or "next" queue.
9. Run the collector, app, integration, coverage, and build gates described in
   this file before opening a pull request.

## License

By contributing, you agree that your contributions are licensed under the
[Apache License 2.0](LICENSE).
