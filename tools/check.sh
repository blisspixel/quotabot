#!/usr/bin/env bash
# Runs the full quotabot contributor gate on macOS and Linux using the shared
# space-safe Dart and Flutter mirror helper.

set -euo pipefail

quotabot_assert_posix_gate_versions() {
  local flutter_version="${1:-}"
  local dart_version="${2:-}"
  local python_version="${3:-}"
  if [[ "$flutter_version" != "3.50.0" || "$dart_version" != "3.14.0" ]]; then
    echo "Contributor gate requires Flutter 3.50.0 and Dart 3.14.0; resolved Flutter $flutter_version and Dart $dart_version. Correct PATH before retrying." >&2
    return 1
  fi
  if [[ ! "$python_version" =~ ^3\.15\.[0-9]+$ ]]; then
    echo "Contributor gate requires Python 3.15, matching CI. Resolved Python $python_version. Correct PATH before retrying." >&2
    return 1
  fi
}

quotabot_usage() {
  cat <<'EOF'
Usage: bash tools/check.sh [--check-versions-only | --help]

Runs pinned toolchain preflight, repository policy checks, collector/app gates
with per-module LCOV floors, and integration suites using POSIX space-safe
Dart/Flutter SDK mapping.
EOF
}

quotabot_run_posix_check() {
  local check_versions_only=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --check-versions-only)
        check_versions_only=1
        shift
        ;;
      --help|-h)
        quotabot_usage
        return 0
        ;;
      *)
        echo "Unknown argument: $1" >&2
        quotabot_usage >&2
        return 2
        ;;
    esac
  done

  local script_dir root gate_start python_bin dart_bin
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  root="$(cd "$script_dir/.." && pwd)"
  gate_start="$(date +%s)"
  # shellcheck source=posix-space-safe-dart.sh
  . "$script_dir/posix-space-safe-dart.sh"

  if command -v python >/dev/null 2>&1; then
    python_bin="python"
  elif command -v python3 >/dev/null 2>&1; then
    python_bin="python3"
  else
    echo "Python 3.15 is required on PATH." >&2
    return 1
  fi

  local -a passed_gates=()
  write_gate() {
    printf '==> %s\n' "$1"
    passed_gates+=("$1")
  }

  trap 'quotabot_restore_space_safe_dart' EXIT
  dart_bin="$(quotabot_enable_space_safe_dart "$root" --flutter)"

  write_gate "Pinned toolchain preflight"
  local flutter_version dart_version python_version
  flutter_version="$(
    flutter --version --machine | "$python_bin" -c 'import json, sys; print(json.load(sys.stdin)["frameworkVersion"])'
  )"
  dart_version="$(
    "$dart_bin" --version | "$python_bin" -c 'import re, sys; m = re.match(r"^Dart SDK version: (\S+)", sys.stdin.read().strip()); print(m.group(1) if m else "")'
  )"
  python_version="$(
    "$python_bin" --version 2>&1 | "$python_bin" -c 'import re, sys; m = re.match(r"^Python (\S+)$", sys.stdin.read().strip()); print(m.group(1) if m else "")'
  )"
  quotabot_assert_posix_gate_versions "$flutter_version" "$dart_version" "$python_version"

  if [[ "$check_versions_only" -eq 1 ]]; then
    echo "Pinned POSIX contributor toolchain verified (Flutter $flutter_version, Dart $dart_version, Python $python_version)."
    return 0
  fi

  write_gate "Repository policy and release consistency"
  (
    cd "$root"
    "$python_bin" -m pip install --require-hashes -r tools/requirements-dev.txt
    "$python_bin" -m mypy
    "$python_bin" tools/check_authorship.py
    "$python_bin" -m ruff check .
    "$python_bin" -m ruff format --check .
    "$python_bin" -m unittest discover -s tools -p 'test_*.py'
    "$python_bin" tools/check_release_version.py
    bash tools/test-posix-space-safe-dart.sh
    bash tools/test-check-sh.sh
    if [[ "$(uname -s)" == "Linux" ]]; then
      bash tools/test-write-desktop-entry.sh
    fi
  )

  write_gate "Collector format, analysis, tests, and coverage"
  (
    cd "$root/collector"
    "$dart_bin" pub get --enforce-lockfile
    "$dart_bin" format --set-exit-if-changed .
    "$dart_bin" analyze
    "$dart_bin" test --fail-fast --coverage=coverage
    "$dart_bin" run coverage:format_coverage \
      --lcov \
      --check-ignore \
      --in=coverage \
      --out=coverage/lcov.info \
      --packages=.dart_tool/package_config.json \
      --report-on=lib
    "$python_bin" ../tools/check_lcov.py coverage/lcov.info 90 \
      --module-floor lib/decision.dart=95 \
      --module-floor lib/models.dart=92 \
      --module-floor lib/analysis.dart=92 \
      --module-floor lib/calibration.dart=92 \
      --module-floor lib/src/calibration/=92 \
      --module-floor lib/fitr_evidence.dart=80 \
      --module-floor lib/leases.dart=90 \
      --module-floor lib/drift.dart=85 \
      --module-floor lib/src/parsing/=90 \
      --module-floor lib/adapters/=80 \
      --summary
  )

  write_gate "Desktop format, analysis, tests, and coverage"
  (
    cd "$root/app"
    flutter pub get --enforce-lockfile
    "$dart_bin" format --set-exit-if-changed lib test
    flutter analyze --no-pub
    flutter test --no-pub --coverage
    "$python_bin" ../tools/check_lcov.py coverage/lcov.info 80
  )

  write_gate "Agent harness configuration and MCP entrypoint"
  (
    cd "$root"
    QUOTABOT_HARNESS_SMOKE=1 QUOTABOT_HARNESS_TEST_DART="$dart_bin" \
      "$python_bin" -m unittest discover -s integrations/harnesses -p 'test_*.py'
  )

  write_gate "MCP client snippets"
  (
    cd "$root/integrations/mcp_clients"
    npm ci
    npm run typecheck
    "$python_bin" -m unittest test_mcp_client_snippets.py
  )

  write_gate "LiteLLM router and proxy integration"
  (
    cd "$root/integrations/litellm"
    "$python_bin" -m pip install --require-hashes -r requirements.txt
    QUOTABOT_RUN_LITELLM_PROXY_TEST=1 "$python_bin" -m unittest \
      test_quotabot_router.py test_quotabot_proxy_integration.py
  )

  write_gate "Agent Plugins package"
  (
    cd "$root"
    "$python_bin" -m unittest discover -s integrations/agent_plugin -p 'test_*.py'
  )

  write_gate "Omarchy display snapshot"
  (
    cd "$root"
    "$python_bin" -m unittest discover -s integrations/omarchy -p 'test_*.py'
  )

  local elapsed summary
  elapsed=$(( $(date +%s) - gate_start ))
  summary="$(IFS='; '; echo "${passed_gates[*]}")"
  printf 'Gate summary (%d gates passed in %ds): %s\n' \
    "${#passed_gates[@]}" "$elapsed" "$summary"
  printf 'All quotabot POSIX gates passed.\n'
}

if [[ "${QUOTABOT_CHECK_SH_SOURCE_ONLY:-0}" != "1" ]]; then
  quotabot_run_posix_check "$@"
fi
