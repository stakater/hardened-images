#!/usr/bin/env bash
# This repository is public. It may cite Jira keys (they open only with a
# Stakater login), but it must never name a private repository: describe one
# instead ("SCO's charts", "MTO's operator"). Owner's decision, 2026-12-06.
#
#   scripts/check-public.sh          the files git tracks in this repository
#   scripts/check-public.sh <dir>    every file under <dir> (for the tests)
#
# Exit status: 0 clean, 1 a private repository is named (each file listed).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# Split so that this file does not match itself.
PATTERN="stakater""-ab/"

if [ $# -gt 0 ]; then
  found=$(grep -rIl -- "$PATTERN" "$1" || true)
else
  cd "$(dirname "$0")/.."
  found=$(git ls-files -z | xargs -0 grep -Il -- "$PATTERN" || true)
fi

if [ -n "$found" ]; then
  echo "check-public: these files name a private repository; describe it instead:" >&2
  printf '%s\n' "$found" | sed 's/^/  /' >&2
  exit 1
fi
echo "check-public: no private repository is named"
