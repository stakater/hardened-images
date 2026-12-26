#!/usr/bin/env bash
# Run one step and record how long it took (story DX.5, the runner pilot):
#   scripts/timed.sh <label> -- <cmd...>
# Appends "| <label> | <seconds> s | ok or failed (exit n) |" to the file
# TIMED_OUT names (the run summary, $GITHUB_STEP_SUMMARY, in CI), and exits
# with the command's own status, so a failed step still fails.
set -uo pipefail
# errexit off: the step's exit status is read and recorded, then returned

LABEL=${1:?usage: timed.sh <label> -- <cmd...>}
shift
[ "${1:-}" = -- ] || {
  echo "usage: timed.sh <label> -- <cmd...>" >&2
  exit 2
}
shift
[ "$#" -gt 0 ] || {
  echo "usage: timed.sh <label> -- <cmd...>" >&2
  exit 2
}
OUT=${TIMED_OUT:-${GITHUB_STEP_SUMMARY:-/dev/stderr}}

start=$(date +%s)
rc=0
"$@" || rc=$?
took=$(($(date +%s) - start))
result=ok
[ "$rc" -eq 0 ] || result="failed (exit $rc)"
printf '| %s | %s s | %s |\n' "$LABEL" "$took" "$result" >>"$OUT"
exit "$rc"
