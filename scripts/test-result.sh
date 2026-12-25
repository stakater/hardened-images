#!/usr/bin/env bash
# Write down what was tested, in a form that can be signed and attached to the
# image (ADR-010 layer 8):
#   scripts/test-result.sh images/<name> <evidence-dir> [<url of the run>]
#
# Reads the logs the tests left in <evidence-dir> (test-image.txt from
# scripts/test-image.sh, smoke.txt from the smoke and functional tests) and
# writes <evidence-dir>/test-result.json: the body of an in-toto test-result
# attestation, predicate type https://in-toto.io/attestation/test-result/v0.1
# (docs/references.md section 10):
#   result          PASSED, or WARNED when the image has no functional test
#                   yet and carries a waiver
#   configuration   the files that define the tests, with their checksums
#   url             where the run can be read
#   passedTests     every check that passed, by name, as the logs have them
#   warnedTests     the waiver, with its reason and date
#   failedTests     always empty: a failure stops the pipeline before this
#   x-stakater-platform  where it ran (platform.json from scripts/platform-info.sh),
#                   or {"platform": "unknown"}: the standard has no field for it
#   x-stakater-scanner-db  the vulnerability database snapshot the CVE gate
#                   used (scanner-db.txt from scripts/scan-image.sh, story
#                   DX.7), its key=value lines as an object; absent when the
#                   gate ran without one
#
# It invents nothing: a check is listed only if its "ok   - " line is in a
# log. It refuses to write a predicate if a log is missing, holds a failure,
# or holds no passed check.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd)

DIR=${1:?usage: test-result.sh images/<name> <evidence-dir> [<url>]}
EVIDENCE=${2:?usage: test-result.sh images/<name> <evidence-dir> [<url>]}
URL=${3:-}
DIR=${DIR%/}

die() {
  echo "test-result: $*" >&2
  exit 1
}

sha256() {
  if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

passed=$(mktemp)
config=$(mktemp)
trap 'rm -f "$passed" "$config"' EXIT

# Each log: no failure in it, at least one passed check.
for log in test-image smoke; do
  file="$EVIDENCE/$log.txt"
  [ -f "$file" ] || die "$file is missing: the $log tests left no log, so there is nothing to attest"
  if grep -q '^FAIL - ' "$file"; then
    die "$file holds a failed check; a failed image gets no test result"
  fi
  grep -q '^ok   - ' "$file" || die "$file holds no passed check"
  # "ok   - <name>" -> "<log>: <name>"; the functional test's own summary line
  # is the smoke test's, not a check of the image.
  sed -n 's/^ok   - //p' "$file" | sed "s/^/$log: /" >>"$passed"
done

# What defined the tests: the image's manifest and its own test scripts, and
# the factory's scripts that ran them. Paths are relative to the repository.
rel() { # <path>: as the repository names it
  case "$1" in "$DIR"/*) printf 'images/%s/%s' "$(basename "$DIR")" "${1#"$DIR"/}" ;; *) printf '%s' "${1#"$ROOT"/}" ;; esac
}
add() { # <file>
  [ -f "$1" ] || return 0
  jq -cn --arg name "$(rel "$1")" --arg sum "$(sha256 "$1")" '{ name: $name, digest: { sha256: $sum } }' >>"$config"
}
add "$DIR/image.yaml"
# Every file of the functional test (test.sh and, for bats, test.bats), the smoke fixtures, and the chart test's values files (T.3).
for f in "$DIR"/functional/* "$DIR"/smoke/* "$DIR"/charts/*; do add "$f"; done
for f in test-image.sh check-labels.sh check-hygiene.sh check-parity.sh check-package.sh smoke-test.sh smoke-kind.sh xpkg-smoke.sh xpkg-deps.sh chart-test.sh chart-deploy.sh chart-postrender.sh chart-cleanup.sh; do
  add "$ROOT/scripts/$f"
done

# An image without a functional test yet says so; the result is then WARNED.
JSON=$("$ROOT/scripts/yaml-to-json.sh" "$DIR/image.yaml") || die "could not read $DIR/image.yaml"
waiver=$(printf '%s' "$JSON" | jq -r '
  .test.functionalWaiver // empty
  | "no functional test yet, waived until \(.until): \(.reason)"')

platform='{"platform":"unknown"}'
if [ -s "$EVIDENCE/platform.json" ] && jq -e 'type == "object" and has("platform")' "$EVIDENCE/platform.json" >/dev/null 2>&1; then
  platform=$(jq -c . "$EVIDENCE/platform.json")
fi

scanner_db=null
if [ -s "$EVIDENCE/scanner-db.txt" ]; then
  scanner_db=$(jq -Rn '[inputs | capture("^(?<key>[a-z_]+)=(?<value>.*)$")] | from_entries' "$EVIDENCE/scanner-db.txt") ||
    die "$EVIDENCE/scanner-db.txt is not key=value lines"
fi
jq -n --arg url "$URL" --arg waiver "$waiver" --argjson platform "$platform" --argjson scannerdb "$scanner_db" \
  --slurpfile configuration "$config" --rawfile passed "$passed" '
  { result: (if $waiver == "" then "PASSED" else "WARNED" end),
    configuration: $configuration,
    passedTests: ($passed | split("\n") | map(select(. != ""))),
    warnedTests: (if $waiver == "" then [] else [$waiver] end),
    failedTests: [],
    "x-stakater-platform": $platform }
  + (if $url == "" then {} else { url: $url } end)
  + (if $scannerdb == null then {} else { "x-stakater-scanner-db": $scannerdb } end)' >"$EVIDENCE/test-result.json"

echo "test-result: $(jq -r '"\(.result), \(.passedTests | length) check(s) passed, \(.warnedTests | length) warning(s)"' "$EVIDENCE/test-result.json") -> $EVIDENCE/test-result.json"
