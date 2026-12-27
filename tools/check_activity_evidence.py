"""Compare two private Codex account activity reports offline for issue #243."""

from __future__ import annotations

import json
import re
import sys
from dataclasses import dataclass
from datetime import UTC, date, datetime, timedelta

MAX_BYTES = 32 * 1024


@dataclass(frozen=True)
class Observation:
    captured: datetime
    source_time: datetime
    counts: dict[date, int]


def _unique(pairs: list[tuple[str, object]]) -> dict[str, object]:
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("duplicate field")
    return result


def _stamp(raw: object) -> datetime:
    if not isinstance(raw, str) or not re.fullmatch(
        r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}"
        r"(?:\.[0-9]{1,6})?(?:Z|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])",
        raw,
    ):
        raise ValueError("missing zoned time")
    return datetime.fromisoformat(raw)


def _observation(raw: object) -> Observation:
    required = {
        "schema": "quotabot.account_activity.v1",
        "source": "codex_account_profile",
        "scope": "account",
        "date_basis": "provider_date",
        "timezone": None,
        "state": "reported",
    }
    if not isinstance(raw, dict) or any(
        key not in raw or raw[key] != value for key, value in required.items()
    ):
        raise ValueError("not a complete account observation")
    captured = _stamp(raw.get("generated_at"))
    source_time = _stamp(raw.get("stats_as_of"))
    days = raw.get("tokens_by_date")
    if source_time > captured or not isinstance(days, dict) or len(days) != 7:
        raise ValueError("missing coverage")
    counts: dict[date, int] = {}
    for label, count in days.items():
        day = date.fromisoformat(label)
        if (
            day.isoformat() != label
            or type(count) is not int
            or not 0 <= count <= 2**50
        ):
            raise ValueError("invalid bucket")
        counts[day] = count
    last = max(counts)
    if (
        last - min(counts) != timedelta(days=6)
        or last > (source_time.astimezone(UTC) + timedelta(hours=14)).date()
    ):
        raise ValueError("inconsistent dates")
    total = raw.get("seven_day_tokens")
    if type(total) is not int or sum(counts.values()) != total:
        raise ValueError("inconsistent week")
    return Observation(captured, source_time, counts)


def compare(data: bytes) -> dict[str, bool | int | None]:
    """Return shareable checks only. Never construct an account identifier."""
    if len(data) > MAX_BYTES:
        raise ValueError("oversized input")
    decoder = json.JSONDecoder(object_pairs_hook=_unique)
    remaining = data.decode("utf-8").strip()
    documents: list[object] = []
    while remaining and len(documents) < 3:
        document, end = decoder.raw_decode(remaining)
        documents.append(document)
        remaining = remaining[end:].lstrip()
    if remaining or len(documents) < 2:
        raise ValueError("expected two reports and an optional reference")
    before, after = map(_observation, documents[:2])
    if after.captured <= before.captured or after.source_time <= before.source_time:
        raise ValueError("observations must advance")
    old, new = max(before.counts), max(after.counts)
    if new - old != timedelta(days=1):
        raise ValueError("no single provider-date transition")
    # A newly populated day does not establish an exact reset instant.
    matched = None
    if len(documents) == 3:
        reference = documents[2]
        if (
            not isinstance(reference, dict)
            or reference.get("scope") != "account"
            or reference.get("date_basis") != "provider_date"
            or _stamp(reference.get("stats_as_of")) != after.source_time
        ):
            raise ValueError("reference scope or time mismatch")
        label = reference.get("date")
        count = reference.get("tokens")
        if not isinstance(label, str) or type(count) is not int or count <= 0:
            raise ValueError("need an exact positive dated value")
        day = date.fromisoformat(label)
        if label != day.isoformat() or day not in after.counts:
            raise ValueError("reference date outside observation")
        matched = after.counts[day] == count
    return {
        "single_date_advance": True,
        "source_interval_seconds": int(
            (after.source_time - before.source_time).total_seconds()
        ),
        "earlier_closed_dates_unchanged": all(
            after.counts[day] == before.counts[day]
            for day in before.counts.keys() & after.counts.keys()
            if day < old
        ),
        "reference_matches": matched,
    }


def main() -> int:
    try:
        result = compare(sys.stdin.buffer.read(MAX_BYTES + 1))
    except (ValueError, OverflowError, RecursionError, OSError):
        print(
            "Incomparable observations. Check scope, dates, coverage and timestamps.",
            file=sys.stderr,
        )
        return 2
    print(json.dumps(result))
    return int(
        result["reference_matches"] is False
        or not result["earlier_closed_dates_unchanged"]
    )


if __name__ == "__main__":
    raise SystemExit(main())
