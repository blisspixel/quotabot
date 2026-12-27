#!/usr/bin/env bash
# Regression checks for the POSIX contributor gate script tools/check.sh.

set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

bash -n "$script_dir/check.sh"
bash "$script_dir/check.sh" --help >/dev/null

# shellcheck source=check.sh
QUOTABOT_CHECK_SH_SOURCE_ONLY=1 . "$script_dir/check.sh"

quotabot_assert_posix_gate_versions "3.50.0" "3.14.0" "3.15.3"
quotabot_assert_posix_gate_versions "3.50.0" "3.14.0" "3.15.10"

for bad in \
  "3.49.0|3.14.0|3.15.3" \
  "3.50.0|3.14.1|3.15.3" \
  "3.50.0|3.14.0|3.14.2"; do
  IFS='|' read -r f d p <<< "$bad"
  if quotabot_assert_posix_gate_versions "$f" "$d" "$p" 2>/dev/null; then
    echo "Expected version mismatch rejection for $bad" >&2
    exit 1
  fi
done

echo "POSIX check.sh gate helper tests passed."
