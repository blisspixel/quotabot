#!/usr/bin/env python3
"""Fail when LCOV overall or module line coverage is below required thresholds."""

from __future__ import annotations

import argparse
import sys
from pathlib import Path


def parse_lcov_files(report: str) -> dict[str, tuple[int, int]]:
    stats: dict[str, tuple[int, int]] = {}
    current: str | None = None
    found = 0
    hit = 0

    def flush() -> None:
        if current is None:
            return
        prev_found, prev_hit = stats.get(current, (0, 0))
        stats[current] = (prev_found + found, prev_hit + hit)

    for line in report.splitlines():
        if line.startswith("SF:"):
            flush()
            current = line[3:].strip().replace("\\", "/")
            found = 0
            hit = 0
        elif line.startswith("DA:") and current is not None:
            _, data = line.split(":", 1)
            _, hits_raw = data.split(",", 1)
            found += 1
            if int(hits_raw) > 0:
                hit += 1
        elif line == "end_of_record":
            flush()
            current = None
            found = 0
            hit = 0

    flush()
    return stats


def _matches_module_prefix(sf_path: str, prefix: str) -> bool:
    clean_prefix = prefix.lstrip("./").replace("\\", "/")
    if not clean_prefix:
        return False
    if clean_prefix.endswith("/"):
        return sf_path.startswith(clean_prefix) or f"/{clean_prefix}" in sf_path
    return sf_path == clean_prefix or sf_path.endswith(f"/{clean_prefix}")


def parse_module_floor(spec: str) -> tuple[str, float]:
    if "=" not in spec:
        raise ValueError(f"invalid --module-floor {spec!r}; expected PREFIX=PERCENT")
    prefix, raw_min = spec.rsplit("=", 1)
    prefix = prefix.strip()
    if not prefix:
        raise ValueError(f"invalid --module-floor {spec!r}; empty prefix")
    minimum = float(raw_min)
    if minimum < 0.0 or minimum > 100.0:
        raise ValueError(f"invalid --module-floor {spec!r}; percent must be in 0..100")
    return prefix, minimum


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Enforce aggregate and per-module LCOV line coverage floors."
    )
    parser.add_argument("lcov_path", type=Path)
    parser.add_argument("minimum_percent", type=float)
    parser.add_argument(
        "--module-floor",
        action="append",
        default=[],
        metavar="PREFIX=PERCENT",
        help="Require aggregate line coverage >= PERCENT across matched SF paths.",
    )
    parser.add_argument(
        "--summary",
        action="store_true",
        help="Print per-module coverage percentages even when passing.",
    )
    args = parser.parse_args(argv)

    module_floors: list[tuple[str, float]] = []
    for raw_spec in args.module_floor:
        try:
            module_floors.append(parse_module_floor(raw_spec))
        except ValueError as error:
            print(str(error), file=sys.stderr)
            return 2

    file_stats = parse_lcov_files(args.lcov_path.read_text(encoding="utf-8"))
    found = sum(entry[0] for entry in file_stats.values())
    hit = sum(entry[1] for entry in file_stats.values())

    if found == 0:
        print("coverage report contains no executable lines", file=sys.stderr)
        return 1

    percent = hit * 100.0 / found
    print(f"line coverage: {percent:.2f}% ({hit}/{found})")
    failed = False
    if percent < args.minimum_percent:
        print(f"coverage below required {args.minimum_percent:.2f}%", file=sys.stderr)
        failed = True

    for prefix, mod_min in module_floors:
        matched = [
            counts
            for sf_path, counts in file_stats.items()
            if _matches_module_prefix(sf_path, prefix)
        ]
        mod_found = sum(entry[0] for entry in matched)
        mod_hit = sum(entry[1] for entry in matched)
        if mod_found == 0:
            print(
                f"module floor matched no executable lines for {prefix}",
                file=sys.stderr,
            )
            failed = True
            continue
        mod_pct = mod_hit * 100.0 / mod_found
        if args.summary or mod_pct < mod_min:
            print(
                f"module coverage [{prefix}]: {mod_pct:.2f}% "
                f"({mod_hit}/{mod_found}) floor {mod_min:.2f}%"
            )
        if mod_pct < mod_min:
            print(
                f"module coverage below required {mod_min:.2f}% for {prefix}",
                file=sys.stderr,
            )
            failed = True

    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
