"""Exercise the offline activity comparison with synthetic account dates."""

import json
import subprocess
import sys
import unittest
from datetime import date, timedelta

from tools import check_activity_evidence as evidence


def report(last: str) -> dict:
    counts = {
        (date.fromisoformat(last) - timedelta(days=i)).isoformat(): 0
        for i in range(6, -1, -1)
    }
    counts[last] = 12345
    return {
        "schema": "quotabot.account_activity.v1",
        "source": "codex_account_profile",
        "scope": "account",
        "date_basis": "provider_date",
        "timezone": None,
        "state": "reported",
        "stats_as_of": last + "T15:00:00Z",
        "generated_at": last + "T15:00:01.123Z",
        "tokens_by_date": counts,
        "seven_day_tokens": 12345,
    }


def encode(*docs: object) -> bytes:
    return "\n".join(json.dumps(doc, indent=2) for doc in docs).encode()


class CheckActivityEvidenceTest(unittest.TestCase):
    def setUp(self) -> None:
        self.before = report("2026-12-31")
        self.after = report("2027-01-01")
        self.after["tokens_by_date"]["2026-12-31"] = 12345
        self.after["seven_day_tokens"] = 24690
        self.reference = {
            "scope": "account",
            "date_basis": "provider_date",
            "stats_as_of": "2027-01-01T10:00:00-05:00",
            "date": "2026-12-31",
            "tokens": 12345,
        }

    def test_rollover_and_optional_exact_reference(self) -> None:
        result = evidence.compare(encode(self.before, self.after))
        self.assertIsNone(result["reference_matches"])
        self.assertEqual(result["source_interval_seconds"], 86400)
        self.assertTrue(result["earlier_closed_dates_unchanged"])
        result = evidence.compare(encode(self.before, self.after, self.reference))
        self.assertIs(result["reference_matches"], True)

    def test_incomparable_inputs_are_rejected(self) -> None:
        for change in (
            {"scope": "machine"},
            {"timezone": "UTC"},
            {"state": "partial"},
            {"stats_as_of": "2027-01-01"},
            {"stats_as_of": "2027-01-01T16:00:00Z"},
            {"seven_day_tokens": 0},
            {"tokens_by_date": {}},
            {"tokens_by_date": {**self.after["tokens_by_date"], "2026-12-31": None}},
            {"tokens_by_date": {**self.after["tokens_by_date"], "2026-12-31": True}},
        ):
            with self.subTest(change=change), self.assertRaises(ValueError):
                evidence.compare(encode(self.before, self.after | change))
        for change in (
            {"tokens": 0},
            {"tokens": "12K"},
            {"scope": "machine"},
            {"date": "2026-12-01"},
            {"stats_as_of": "2027-01-01T10:01:00-05:00"},
        ):
            with self.subTest(change=change), self.assertRaises(ValueError):
                evidence.compare(
                    encode(self.before, self.after, self.reference | change)
                )
        for data in (
            b'{"token":1,"token":2}',
            b"x" * (evidence.MAX_BYTES + 1),
            encode(self.before),
            encode(self.after, self.before),
            encode(self.before, report("2027-01-02")),
            encode(self.before, self.after, self.reference, {}),
        ):
            with self.assertRaises(ValueError):
                evidence.compare(data)

    def test_cli_flags_disagreement_and_never_echoes_input(self) -> None:
        self.after["tokens_by_date"]["2026-12-30"] = 5
        self.after["seven_day_tokens"] += 5
        self.reference["tokens"] = 999
        for data, code in [
            (encode(self.before, self.after, self.reference), 1),
            (b"private text 12345", 2),
        ]:
            result = subprocess.run(
                [sys.executable, evidence.__file__],
                input=data,
                capture_output=True,
                check=False,
            )
            self.assertEqual(result.returncode, code)
            for value in [b"12345", b"999", b"2026-12-31", b"private text"]:
                self.assertNotIn(value, result.stdout + result.stderr)
            if code == 1:
                flags = json.loads(result.stdout)
                self.assertFalse(flags["reference_matches"])
                self.assertFalse(flags["earlier_closed_dates_unchanged"])
