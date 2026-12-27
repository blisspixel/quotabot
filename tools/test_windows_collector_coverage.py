"""Completeness and failure propagation for Windows coverage workers."""

from __future__ import annotations

import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from tools import windows_collector_coverage as coverage


class WindowsCoverageTest(unittest.TestCase):
    def setUp(self) -> None:
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name) / "collector"
        for name in ("bin", "hook", "lib", "src", "test/nested"):
            (self.root / name).mkdir(parents=True)
        for name in ("pubspec.yaml", "pubspec.lock", "dart_test.yaml"):
            (self.root / name).write_text(name, encoding="utf-8")
        self.suites = {
            f"test/{name}_test.dart" for group in coverage._GROUPS for name in group
        }
        self.new = "test/nested/new_test.dart"
        self.suites.add(self.new)
        for path in self.suites:
            (self.root / path).touch()
        self.calls: list[tuple[Path, list[str]]] = []
        self.problem = ""

    def fake_dart(self, command: list[str], *, cwd: Path, check: bool) -> None:
        self.assertTrue(check)
        self.assertEqual(command[0], "dart")
        self.calls.append((cwd, command))
        if command[1] == "pub":
            self.assertEqual(command[1:], ["pub", "get", "--enforce-lockfile"])
            self.assertEqual((cwd / "pubspec.lock").read_text(), "pubspec.lock")
            if self.problem == "setup":
                raise subprocess.CalledProcessError(1, command)
        elif command[1] == "test":
            self.assertEqual(command[2:4], ["--fail-fast", "--concurrency=1"])
            output = Path(command[4].removeprefix("--coverage="))
            for suite in command[5:]:
                self.assertTrue((cwd / suite).is_file())
                if suite == self.new and self.problem == "failed":
                    raise subprocess.CalledProcessError(1, command)
                if suite == self.new and self.problem == "missing":
                    continue
                path = output / (suite + ".vm.json")
                path.parent.mkdir(parents=True, exist_ok=True)
                path.touch()
            if self.problem == "extra":
                (output / "rogue.json").touch()
        else:
            self.assertEqual(command[1:3], ["run", "coverage:format_coverage"])
            self.assertEqual(cwd, self.root)
            self.assertIn("--check-ignore", command)
            self.assertIn("--report-on=lib", command)
            raw = Path(next(s[5:] for s in command if s.startswith("--in=")))
            self.assertEqual(len(list(raw.rglob("*.vm.json"))), len(self.suites))

    def test_every_suite_once_with_separate_packages_and_one_formatter(self) -> None:
        with patch.object(coverage.subprocess, "run", self.fake_dart):
            coverage.run("dart", self.root)
        runs = [(cwd, cmd) for cwd, cmd in self.calls if cmd[1] == "test"]
        self.assertEqual(len({cwd for cwd, _ in runs}), 3)
        self.assertCountEqual([s for _, cmd in runs for s in cmd[5:]], self.suites)
        self.assertIn((self.root, [self.new]), [(p, c[5:]) for p, c in runs])
        self.assertTrue(all(not p.exists() for p, _ in runs if p != self.root))
        self.assertEqual([cmd[1] for _, cmd in self.calls].count("pub"), 2)
        self.assertEqual([cmd[1] for _, cmd in self.calls].count("run"), 1)
        self.assertEqual(self.calls[-1][1][1], "run")

    def test_stale_reports_cannot_rescue_partial_or_failed_groups(self) -> None:
        stale = self.root / "coverage" / (self.new + ".vm.json")
        stale.parent.mkdir(parents=True)
        stale.touch()
        for problem in ("missing", "extra", "setup", "failed"):
            self.problem = problem
            self.calls.clear()
            error = (
                RuntimeError
                if problem in ("missing", "extra")
                else subprocess.CalledProcessError
            )
            with (
                self.subTest(problem=problem),
                patch.object(coverage.subprocess, "run", self.fake_dart),
            ):
                with self.assertRaises(error):
                    coverage.run("dart", self.root)
                self.assertFalse(any(cmd[1] == "run" for _, cmd in self.calls))

    def test_renaming_or_repeating_a_slow_suite_requires_rebalancing(self) -> None:
        with (
            patch.object(coverage, "_GROUPS", (("cli_help",), ("cli_help",))),
            self.assertRaises(ValueError),
        ):
            coverage.partition(self.root)
        (self.root / "test/cli_help_test.dart").unlink()
        with self.assertRaises(ValueError):
            coverage.partition(self.root)
