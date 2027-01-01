#!/usr/bin/env bash
# What the publishing run tested of a chart, as an in-toto test-result predicate:
#   scripts/chart-test-result.sh charts/<name> <check-chart log> [<url of the run>]
# stdout: the predicate (https://in-toto.io/attestation/test-result/v0.1)
#
# Story DS.6 (docs/planning/ds6-chart-publishing.md). The publishing job runs
# scripts/check-chart.sh on the chart it publishes, and this writes down that
# run and nothing else (invariant 8): the chart test on kind and OpenShift ran
# on the pull request, and is not claimed here. It refuses a log that is
# missing, holds a FAIL line, or does not end with check-chart's success line.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

DIR=${1:?usage: chart-test-result.sh charts/<name> <check-chart log> [<url>]}
LOG=${2:?usage: chart-test-result.sh charts/<name> <check-chart log> [<url>]}
URL=${3:-}
DIR=${DIR%/}
NAME=$(basename "$DIR")

[ -s "$LOG" ] || {
  echo "chart-test-result: no check-chart log at $LOG" >&2
  exit 1
}
if grep -q '^FAIL' "$LOG"; then
  echo "chart-test-result: $LOG holds a failure; no test result is written" >&2
  exit 1
fi
grep -qxF "ok   - $NAME: every chart rule holds" "$LOG" || {
  echo "chart-test-result: $LOG does not end with check-chart's success for $NAME" >&2
  exit 1
}
sha() { shasum -a 256 "$1" | awk '{ print $1 }'; }
for f in "$DIR/chart.yaml" "$DIR/chart/Chart.yaml"; do
  [ -f "$f" ] || {
    echo "chart-test-result: no $f" >&2
    exit 1
  }
done
jq -n --arg url "$URL" --arg name "$NAME" \
  --arg ledger "$DIR/chart.yaml" --arg ls "$(sha "$DIR/chart.yaml")" \
  --arg chart "$DIR/chart/Chart.yaml" --arg cs "$(sha "$DIR/chart/Chart.yaml")" '
  { result: "PASSED",
    configuration: [ { name: $ledger, digest: { sha256: $ls } }, { name: $chart, digest: { sha256: $cs } } ],
    passedTests: [ "scripts/check-chart.sh charts/\($name)" ],
    warnedTests: [], failedTests: [] }
  + (if $url == "" then {} else { url: $url } end)'
