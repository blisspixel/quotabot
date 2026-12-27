"""Run all Windows suites with one active suite per coverage VM."""

from __future__ import annotations

import argparse
import shutil
import subprocess
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

# Group the slow subprocess suites by observed Windows durations. Keep every
# other suite in the real checkout, including the repository-wide source audit.
# A new test is always included, even before its timing is known.
_GROUPS = (
    ("cli_help", "cli_exclude", "cli_manual", "cli_mcp", "claude_status_cli"),
    (
        "cli_simulation",
        "cli_verify",
        "cli_profile",
        "cli_report",
        "provider_id_migration",
        "windows_pipe_input",
        "logout_cli",
    ),
)


def partition(root: Path) -> list[list[str]]:
    available = {
        path.relative_to(root).as_posix()
        for path in (root / "test").rglob("*_test.dart")
        if path.is_file()
    }
    groups = [[f"test/{name}_test.dart" for name in group] for group in _GROUPS]
    for group in groups:
        for path in group:
            if path not in available:
                raise ValueError(f"missing or repeated Windows suite: {path}")
            available.remove(path)
    if not available:
        raise ValueError("no repository suites found")
    return [sorted(available), *groups]


def _run_group(
    dart: str, source: Path, scratch: Path, index: int, suites: list[str]
) -> None:
    start = time.monotonic()
    work = source
    if index:
        # dart test builds native assets. Processes must never share a writable
        # package directory or replace each other's loaded SQLite DLLs.
        work = scratch / str(index) / "collector"
        work.mkdir(parents=True)
        for name in ("bin", "hook", "lib", "src", "test"):
            shutil.copytree(source / name, work / name)
        for name in ("pubspec.yaml", "pubspec.lock", "dart_test.yaml"):
            shutil.copyfile(source / name, work / name)
        subprocess.run([dart, "pub", "get", "--enforce-lockfile"], cwd=work, check=True)
    output = scratch / "raw" / str(index)
    print(f"Windows group {index}: {len(suites)} suites", flush=True)
    subprocess.run(
        [
            dart,
            "test",
            "--fail-fast",
            "--concurrency=1",
            f"--coverage={output}",
            *suites,
        ],
        cwd=work,
        check=True,
    )
    expected = {f"{suite}.vm.json" for suite in suites}
    observed = {p.relative_to(output).as_posix() for p in output.rglob("*.json")}
    if expected != observed:
        raise RuntimeError(
            f"Windows group {index} coverage mismatch: {sorted(expected ^ observed)}"
        )
    print(
        f"Windows group {index} passed in {time.monotonic() - start:.1f}s", flush=True
    )


def run(dart: str, root: Path) -> None:
    groups = partition(root)
    # Only fresh, complete output goes to the real coverage formatter. Dart
    # identifies library sources by package URI in all three workspaces.
    with tempfile.TemporaryDirectory(prefix="qb_cov_") as temp:
        scratch = Path(temp).resolve()
        with ThreadPoolExecutor(max_workers=len(groups)) as pool:
            jobs = [
                pool.submit(_run_group, dart, root, scratch, index, suites)
                for index, suites in enumerate(groups)
            ]
            for job in jobs:
                job.result()
        (root / "coverage").mkdir(exist_ok=True)
        subprocess.run(
            [
                dart,
                "run",
                "coverage:format_coverage",
                "--lcov",
                "--check-ignore",
                f"--in={scratch / 'raw'}",
                "--out=coverage/lcov.info",
                "--packages=.dart_tool/package_config.json",
                "--report-on=lib",
            ],
            cwd=root,
            check=True,
        )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dart", default="dart")
    args = parser.parse_args()
    executable = shutil.which(args.dart)
    if executable is None:
        parser.error("Dart executable not found")
    if Path(executable).suffix.lower() == ".bat":
        # Flutter's shim uses cmd.exe, which truncates long argument lists.
        sdk = Path(executable).parent / "cache" / "dart-sdk" / "bin" / "dart.exe"
        if not sdk.is_file():
            parser.error("Pass --dart with the full path to dart.exe")
        executable = str(sdk)
    run(executable, Path(__file__).resolve().parents[1] / "collector")
