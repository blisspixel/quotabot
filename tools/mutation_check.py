#!/usr/bin/env python3
"""Run curated pure-core semantic mutants in an isolated copy of collector/."""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
COLLECTOR_DIR = ROOT / "collector"


@dataclass(frozen=True)
class Mutant:
    id: str
    rel_path: str
    invariant: str
    target: str
    replacement: str
    test_files: tuple[str, ...]


MUTANTS: tuple[Mutant, ...] = (
    Mutant(
        id="decision.alerts_drop_stale_guard",
        rel_path="lib/decision.dart",
        invariant="Stale cached candidates must not trigger fresh low-quota alerts.",
        target="          !c.isLocal &&\n          !c.stale &&\n",
        replacement="          !c.isLocal &&\n",
        test_files=("test/decision_test.dart", "test/replay_corpus_test.dart"),
    ),
    Mutant(
        id="decision.alerts_drop_drift_guard",
        rel_path="lib/decision.dart",
        invariant="Drifted candidates must be excluded from ALERT projections.",
        target="          c.driftReason == null &&\n          c.headroom != null &&\n",
        replacement="          c.headroom != null &&\n",
        test_files=("test/decision_test.dart", "test/replay_corpus_test.dart"),
    ),
    Mutant(
        id="models.spent_floor_zeroed",
        rel_path="lib/models.dart",
        invariant="Spending buffer kSpentHeadroomFloor preserves 1.5% exhaustion floor.",
        target="const double kSpentHeadroomFloor = 1.5;",
        replacement="const double kSpentHeadroomFloor = 0.0;",
        test_files=("test/analysis_test.dart", "test/models_test.dart"),
    ),
    Mutant(
        id="models.request_admission_allows_denied",
        rel_path="lib/models.dart",
        invariant="Negative or unresolved request_admission must block availability.",
        target=(
            "  bool get blocksRequests =>\n"
            "      this == RequestAdmission.denied || this == RequestAdmission.unresolved;"
        ),
        replacement="  bool get blocksRequests => false;",
        test_files=(
            "test/codex_admission_test.dart",
            "test/typed_pool_and_credit_test.dart",
        ),
    ),
    Mutant(
        id="models.credit_balance_allows_negative",
        rel_path="lib/models.dart",
        invariant="CreditBalance.tryFromJson fails closed on negative amounts.",
        target=(
            "    final rawAmount = raw['amount'];\n"
            "    if (rawAmount is! num || !rawAmount.isFinite || rawAmount < 0) return null;"
        ),
        replacement=(
            "    final rawAmount = raw['amount'];\n"
            "    if (rawAmount is! num || !rawAmount.isFinite) return null;"
        ),
        test_files=(
            "test/typed_pool_and_credit_test.dart",
            "test/schema_contracts_test.dart",
        ),
    ),
    Mutant(
        id="models.credit_balance_allows_zero_epoch",
        rel_path="lib/models.dart",
        invariant="CreditBalance.tryFromJson requires positive as_of provenance.",
        target=(
            "    final asOf = boundedIntFromWire(raw['as_of'], min: 1);\n"
            "    if (asOf == null) return null;"
        ),
        replacement=(
            "    final asOf = boundedIntFromWire(raw['as_of'], min: 0);\n"
            "    if (asOf == null) return null;"
        ),
        test_files=(
            "test/typed_pool_and_credit_test.dart",
            "test/schema_contracts_test.dart",
        ),
    ),
    Mutant(
        id="models.reset_credits_asserted_on_stale",
        rel_path="lib/models.dart",
        invariant="Banked reset credits are never asserted from stale or drifted evidence.",
        target=(
            "  if (n <= 0 || q.stale || q.driftReason != null || q.suspect != null) {\n"
            "    return null;\n"
            "  }"
        ),
        replacement="  if (n <= 0) {\n    return null;\n  }",
        test_files=("test/codex_read_gate_test.dart", "test/models_test.dart"),
    ),
    Mutant(
        id="calibration.headline_ignores_minimum_samples",
        rel_path="lib/calibration.dart",
        invariant="Calibration headlines stay withheld below minimum forecast and event floors.",
        target=(
            "  bool get headlineReady =>\n"
            "      samples >= kMinCalibrationHeadlineSamples &&\n"
            "      events >= kMinCalibrationHeadlineEvents &&"
        ),
        replacement=(
            "  bool get headlineReady =>\n      samples >= 0 &&\n      events >= 0 &&"
        ),
        test_files=("test/calibration_test.dart",),
    ),
    Mutant(
        id="calibration.horizon_gate_ignores_exhausted_episodes",
        rel_path="lib/calibration.dart",
        invariant="Horizon bucket gate requires distinct exhausted episodes.",
        target=(
            "  bool get meetsGate =>\n"
            "      samples >= kMinCalibrationHeadlineSamples &&\n"
            "      events >= kMinCalibrationHeadlineEvents &&\n"
            "      distinctExhaustedEpisodes >= kMinCalibrationHeadlineEvents;"
        ),
        replacement=(
            "  bool get meetsGate =>\n"
            "      samples >= kMinCalibrationHeadlineSamples &&\n"
            "      events >= kMinCalibrationHeadlineEvents;"
        ),
        test_files=("test/calibration_test.dart",),
    ),
    Mutant(
        id="parsing.bounded_percent_accepts_out_of_range",
        rel_path="lib/src/parsing/wire.dart",
        invariant="Wire percent parser fails closed outside 0..100.",
        target=(
            "  if (parsed == null || !parsed.isFinite || parsed < 0 || parsed > 100) {\n"
            "    return null;\n"
            "  }"
        ),
        replacement="  if (parsed == null || !parsed.isFinite) {\n    return null;\n  }",
        test_files=("test/parsing_test.dart",),
    ),
    Mutant(
        id="parsing.parse_reset_allows_fractional_epoch",
        rel_path="lib/src/parsing/wire.dart",
        invariant="Wire reset parser rejects fractional numeric timestamps.",
        target=(
            "  if (v is num) {\n"
            "    if (!v.toDouble().isFinite) return null;\n"
            "    if (v.truncateToDouble() != v.toDouble()) return null;"
        ),
        replacement=("  if (v is num) {\n    if (!v.toDouble().isFinite) return null;"),
        test_files=("test/parsing_test.dart",),
    ),
    Mutant(
        id="drift.clock_skew_bound_widened",
        rel_path="lib/drift.dart",
        invariant="Future provider snapshot clock skew remains bounded to 60 seconds.",
        target="const int kQuotaEvidenceClockSkewSeconds = 60;",
        replacement="const int kQuotaEvidenceClockSkewSeconds = 86400;",
        test_files=("test/drift_test.dart", "test/cache_test.dart"),
    ),
    Mutant(
        id="higgsfield.ignores_stdout_overflow_fail_closed",
        rel_path="lib/adapters/higgsfield.dart",
        invariant="Higgsfield status parser fails closed on bounded-command overflow.",
        target=(
            "    if (statusResult.overflowed) {\n"
            "      return ProviderQuota.error(\n"
            "        id,\n"
            "        name,\n"
            "        'unable to read Higgsfield account status',\n"
            "        asOf,\n"
            "      );\n"
            "    }"
        ),
        replacement=(
            "    if (false) {\n"
            "      return ProviderQuota.error(\n"
            "        id,\n"
            "        name,\n"
            "        'unable to read Higgsfield account status',\n"
            "        asOf,\n"
            "      );\n"
            "    }"
        ),
        test_files=("test/higgsfield_adapter_test.dart",),
    ),
)


def apply_unique_mutation(source: str, mutant: Mutant) -> str:
    uses_crlf = "\r\n" in source
    normalized = source.replace("\r\n", "\n")
    count = normalized.count(mutant.target)
    if count != 1:
        raise ValueError(
            f"Mutant {mutant.id} target appeared {count} times in {mutant.rel_path}; expected 1"
        )
    mutated = normalized.replace(mutant.target, mutant.replacement, 1)
    if mutated == normalized:
        raise ValueError(f"Mutant {mutant.id} made no change")
    return mutated.replace("\n", "\r\n") if uses_crlf else mutated


def copy_collector_workspace(source_dir: Path, destination_dir: Path) -> None:
    def ignore(_dir: str, names: list[str]) -> set[str]:
        ignored: set[str] = set()
        for name in names:
            if name in {"coverage", "build"}:
                ignored.add(name)
        return ignored

    shutil.copytree(source_dir, destination_dir, ignore=ignore)


def _default_dart_executable() -> str:
    if os.name == "nt":
        resolved = shutil.which("dart.bat") or shutil.which("dart.exe")
        if resolved:
            return resolved
    return shutil.which("dart") or "dart"


CommandRunner = Callable[[list[str], Path, int], int]


def _default_runner(command: list[str], cwd: Path, timeout_seconds: int) -> int:
    result = subprocess.run(
        command,
        cwd=cwd,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=timeout_seconds,
        check=False,
    )
    return result.returncode


def run_mutations(
    mutants: tuple[Mutant, ...],
    *,
    collector_dir: Path = COLLECTOR_DIR,
    dart_executable: str | None = None,
    timeout_seconds: int = 120,
    runner: CommandRunner | None = None,
) -> dict[str, object]:
    dart_exe = dart_executable or _default_dart_executable()
    exec_fn = runner or _default_runner
    results: list[dict[str, object]] = []
    killed = 0

    with tempfile.TemporaryDirectory(prefix="quotabot_mutation_") as tmp:
        workspace = Path(tmp) / "collector"
        copy_collector_workspace(collector_dir, workspace)

        for mutant in mutants:
            target_file = workspace / mutant.rel_path
            original = target_file.read_text(encoding="utf-8")
            mutated = apply_unique_mutation(original, mutant)
            try:
                target_file.write_text(mutated, encoding="utf-8")
                cmd = [dart_exe, "test", "--fail-fast", *mutant.test_files]
                exit_code = exec_fn(cmd, workspace, timeout_seconds)
            finally:
                target_file.write_text(original, encoding="utf-8")

            is_killed = exit_code != 0
            if is_killed:
                killed += 1
            results.append(
                {
                    "id": mutant.id,
                    "rel_path": mutant.rel_path,
                    "invariant": mutant.invariant,
                    "status": "killed" if is_killed else "survived",
                    "exit_code": exit_code,
                }
            )

    total = len(mutants)
    kill_rate = 100.0 if total == 0 else (killed * 100.0 / total)
    return {
        "total": total,
        "killed": killed,
        "survived": total - killed,
        "kill_rate": kill_rate,
        "results": results,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--list", action="store_true", help="List curated mutants.")
    parser.add_argument("--json", action="store_true", help="Emit JSON report.")
    parser.add_argument("--filter", default="", help="Substring filter on mutant id.")
    parser.add_argument("--dart", default=None, help="Explicit dart executable path.")
    parser.add_argument("--min-kill-rate", type=float, default=100.0)
    parser.add_argument("--timeout", type=int, default=120)
    args = parser.parse_args(argv)

    selected = tuple(m for m in MUTANTS if not args.filter or args.filter in m.id)
    if args.list:
        for mutant in selected:
            print(f"{mutant.id} ({mutant.rel_path}): {mutant.invariant}")
        return 0

    if not selected:
        print("no mutants matched filter", file=sys.stderr)
        return 2

    summary = run_mutations(
        selected,
        dart_executable=args.dart,
        timeout_seconds=args.timeout,
    )
    if args.json:
        print(json.dumps(summary, indent=2))
    else:
        total = summary["total"]
        killed = summary["killed"]
        rate = summary["kill_rate"]
        print(f"mutation kill rate: {rate:.2f}% ({killed}/{total})")
        raw_results = summary["results"]
        if isinstance(raw_results, list):
            for row in raw_results:
                if isinstance(row, dict) and row.get("status") != "killed":
                    print(f"  SURVIVED: {row.get('id')} ({row.get('rel_path')})")

    raw_rate = summary["kill_rate"]
    actual_rate = float(raw_rate) if isinstance(raw_rate, (int, float)) else 0.0
    if actual_rate < args.min_kill_rate:
        print(
            f"mutation kill rate {actual_rate:.2f}% below required {args.min_kill_rate:.2f}%",
            file=sys.stderr,
        )
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
