"""Regression tests for the repository LCOV coverage gate."""

from __future__ import annotations

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


class CheckLcovTest(unittest.TestCase):
    def run_checker(
        self,
        report: str,
        minimum: int,
        *extra_args: str,
    ) -> subprocess.CompletedProcess[str]:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "lcov.info"
            path.write_text(report, encoding="utf-8")
            return subprocess.run(
                [
                    sys.executable,
                    str(Path(__file__).with_name("check_lcov.py")),
                    str(path),
                    str(minimum),
                    *extra_args,
                ],
                check=False,
                capture_output=True,
                text=True,
            )

    def test_rejects_report_without_executable_lines(self) -> None:
        result = self.run_checker("TN:\nend_of_record\n", 80)

        self.assertEqual(result.returncode, 1)
        self.assertIn("no executable lines", result.stderr)

    def test_enforces_minimum_against_executable_lines(self) -> None:
        passing = self.run_checker("SF:lib/a.dart\nDA:1,1\nDA:2,1\nDA:3,0\n", 60)
        failing = self.run_checker("SF:lib/a.dart\nDA:1,1\nDA:2,0\nDA:3,0\n", 60)

        self.assertEqual(passing.returncode, 0)
        self.assertIn("66.67%", passing.stdout)
        self.assertEqual(failing.returncode, 1)
        self.assertIn("coverage below required", failing.stderr)

    def test_enforces_per_file_and_directory_module_floors(self) -> None:
        lcov = (
            "SF:C:\\repo\\collector\\lib\\decision.dart\n"
            "DA:1,1\nDA:2,1\nend_of_record\n"
            "SF:/workspace/collector/lib/src/parsing/wire.dart\n"
            "DA:1,1\nDA:2,1\nDA:3,1\nend_of_record\n"
            "SF:/workspace/collector/lib/src/parsing/codex.dart\n"
            "DA:1,1\nDA:2,0\nDA:3,1\nend_of_record\n"
            "SF:/workspace/collector/lib/drift.dart\n"
            "DA:1,1\nDA:2,0\nDA:3,0\nDA:4,0\nend_of_record\n"
        )
        ok = self.run_checker(
            lcov,
            60,
            "--module-floor",
            "lib/decision.dart=100",
            "--module-floor",
            "lib/src/parsing/=80",
            "--summary",
        )
        self.assertEqual(ok.returncode, 0, ok.stderr)
        self.assertIn("module coverage [lib/decision.dart]: 100.00%", ok.stdout)
        self.assertIn("module coverage [lib/src/parsing/]: 83.33%", ok.stdout)

        mod_fail = self.run_checker(
            lcov,
            60,
            "--module-floor",
            "lib/drift.dart=80",
        )
        self.assertEqual(mod_fail.returncode, 1)
        self.assertIn("module coverage below required 80.00%", mod_fail.stderr)

    def test_rejects_unmatched_or_malformed_module_floor(self) -> None:
        lcov = "SF:lib/decision.dart\nDA:1,1\nend_of_record\n"
        missing = self.run_checker(
            lcov,
            50,
            "--module-floor",
            "lib/nonexistent.dart=80",
        )
        self.assertEqual(missing.returncode, 1)
        self.assertIn("matched no executable lines", missing.stderr)

        malformed = self.run_checker(lcov, 50, "--module-floor", "lib/decision.dart")
        self.assertEqual(malformed.returncode, 2)
        self.assertIn("invalid --module-floor", malformed.stderr)


if __name__ == "__main__":
    unittest.main()
