#!/usr/bin/env bash
# Run a bats test file (story T.2 step 0, the harness spike, SA-9844):
#   scripts/bats.sh <file.bats>
#
# bats and its libraries (bats-support, bats-assert, bats-file, bats-detik)
# come from BATS_IMAGE, pinned by digest in tools.env, and are copied out of
# it once into .ctx/bats/<digest>. The tests run on the host, like every other
# functional test, with the host's kubectl, jq and curl.
#
# Output: each case as "ok   - <name>" or "FAIL - <name>", the lines the
# smoke test, scripts/test-result.sh and the mutation check already read; and a
# JUnit report per file in TEST_REPORT_DIR (default .ctx/test-reports).
# The exit status is bats's: non-zero if any case failed.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

FILE=${1:?usage: bats.sh <file.bats>}
# TAP -> the lines the pipeline reads. A skipped case is neither passed nor
# failed: it becomes "skip - <name> (<reason>)", so it is shown and never
# counted as a pass.
tap_lines() {
  sed -e 's/ # in [0-9]* ms$//' \
    -e 's/^ok [0-9]* \(.*\) # skip \(.*\)$/skip - \1 (\2)/' -e 's/^ok [0-9]* \(.*\) # skip$/skip - \1/' \
    -e 's/^ok [0-9]* /ok   - /' -e 's/^not ok [0-9]* /FAIL - /'
}
if [ "$FILE" = --tap-lines ]; then
  tap_lines
  exit 0
fi
[ -f "$FILE" ] || {
  echo "bats.sh: no such test file: $FILE" >&2
  exit 1
}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
digest=${BATS_IMAGE##*@sha256:}
cache="$ROOT/.ctx/bats/$digest"
if [ ! -x "$cache/opt/bats/bin/bats" ]; then
  rm -rf "$cache" && mkdir -p "$cache/opt" "$cache/lib"
  cid=$("$ENGINE" create "$(tool_ref "$BATS_IMAGE")") || {
    echo "bats.sh: could not get $BATS_IMAGE" >&2
    exit 1
  }
  if ! { "$ENGINE" cp "$cid:/opt/bats" "$cache/opt/" >/dev/null &&
    "$ENGINE" cp "$cid:/usr/lib/bats/." "$cache/lib/" >/dev/null; }; then
    "$ENGINE" rm "$cid" >/dev/null 2>&1 || true
    echo "bats.sh: could not copy bats out of $BATS_IMAGE" >&2
    exit 1
  fi
  "$ENGINE" rm "$cid" >/dev/null
fi

# One directory per run: the smoke test's mutation run must not overwrite the
# real run's report.
report=${TEST_REPORT_DIR:-$ROOT/.ctx/test-reports/$(basename "$(dirname "$(dirname "$FILE")")")-$(date +%s)}
mkdir -p "$report"
# --abort: the cases of a file build on each other, so the first failure is the
# cause and the rest would only repeat it.
BATS_LIB_PATH="$cache/lib" "$cache/opt/bats/bin/bats" --abort --formatter tap \
  --report-formatter junit --output "$report" "$FILE" | tap_lines
