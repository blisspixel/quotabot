"""Tests for pure-core curated mutation runner and catalog integrity."""

from __future__ import annotations

import tempfile
import unittest
from pathlib import Path

from tools import mutation_check as mc


class MutationCheckTest(unittest.TestCase):
    def test_catalog_mutants_match_live_collector_sources_uniquely(self) -> None:
        self.assertGreaterEqual(len(mc.MUTANTS), 12)
        seen_ids: set[str] = set()
        for mutant in mc.MUTANTS:
            self.assertNotIn(mutant.id, seen_ids)
            seen_ids.add(mutant.id)
            source_path = mc.COLLECTOR_DIR / mutant.rel_path
            self.assertTrue(source_path.is_file(), f"Missing source: {source_path}")
            for test_file in mutant.test_files:
                self.assertTrue(
                    (mc.COLLECTOR_DIR / test_file).is_file(),
                    f"Missing test file {test_file} for {mutant.id}",
                )
            mutated = mc.apply_unique_mutation(
                source_path.read_text(encoding="utf-8"), mutant
            )
            self.assertNotEqual(mutated, source_path.read_text(encoding="utf-8"))

    def test_apply_unique_mutation_preserves_line_endings_and_rejects_ambiguity(
        self,
    ) -> None:
        mutant = mc.Mutant(
            id="synthetic.test",
            rel_path="lib/x.dart",
            invariant="Synthetic invariant",
            target="final ok = true;",
            replacement="final ok = false;",
            test_files=("test/x_test.dart",),
        )
        crlf_mutated = mc.apply_unique_mutation("a;\r\nfinal ok = true;\r\n", mutant)
        self.assertEqual(crlf_mutated, "a;\r\nfinal ok = false;\r\n")

        with self.assertRaisesRegex(ValueError, "appeared 0 times"):
            mc.apply_unique_mutation("final other = 1;\n", mutant)
        with self.assertRaisesRegex(ValueError, "appeared 2 times"):
            mc.apply_unique_mutation("final ok = true;\nfinal ok = true;\n", mutant)

    def test_run_mutations_restores_files_and_reports_kill_rate(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            collector = Path(tmp) / "collector"
            (collector / "lib").mkdir(parents=True)
            target = collector / "lib" / "sample.dart"
            target.write_text("const flag = true;\n", encoding="utf-8")

            m_kill = mc.Mutant(
                id="m1",
                rel_path="lib/sample.dart",
                invariant="first",
                target="const flag = true;",
                replacement="const flag = false;",
                test_files=("test/a_test.dart",),
            )
            seen_contents: list[str] = []

            def fake_runner(command: list[str], cwd: Path, _timeout: int) -> int:
                self.assertIn("--fail-fast", command)
                seen_contents.append((cwd / "lib" / "sample.dart").read_text())
                return 1

            summary = mc.run_mutations(
                (m_kill,),
                collector_dir=collector,
                dart_executable="dart",
                runner=fake_runner,
            )
            self.assertEqual(summary["total"], 1)
            self.assertEqual(summary["killed"], 1)
            self.assertEqual(summary["kill_rate"], 100.0)
            self.assertEqual(seen_contents, ["const flag = false;\n"])
            # Original fixture source untouched.
            self.assertEqual(target.read_text(encoding="utf-8"), "const flag = true;\n")

            survive_summary = mc.run_mutations(
                (m_kill,),
                collector_dir=collector,
                dart_executable="dart",
                runner=lambda _cmd, _cwd, _timeout: 0,
            )
            self.assertEqual(survive_summary["survived"], 1)
            self.assertEqual(survive_summary["kill_rate"], 0.0)


if __name__ == "__main__":
    unittest.main()
