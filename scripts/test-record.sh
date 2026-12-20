#!/usr/bin/env bash
# One test run, written down for the history (T.2 step 6,
# docs/planning/t2-step6-test-history.md):
#   scripts/test-record.sh images/<name> <evidence-dir> <out-dir>
#
# Reads what the run left in <evidence-dir>: the tests' logs (test-image.txt,
# and smoke.txt or, for a re-test, test.log) and platform.json
# (scripts/platform-info.sh). Writes <out-dir>/<name>/<UTC time>-<run>/ with:
#   started.json   when, which image and digest, why (publish or retest), the
#                  repository commit and the run's URL
#   finished.json  when, passed, result (SUCCESS or FAILURE), and metadata: the
#                  platform (Prow's layout, docs/references.md section 13)
#   cases.json     every check, by name, passed or failed, as the logs have it
#
# Environment: RECORD_TRIGGER (publish|retest, required), RECORD_REF (image by
# digest, required), RECORD_TAG, RECORD_URL, RECORD_COMMIT, RECORD_STARTED and
# RECORD_FINISHED (epoch seconds; default now), RECORD_EXIT (the tests' exit
# status; default 0), RECORD_RUN (run id; default "local"), RECORD_INFRA_CAUSE
# (an outside outage kept the run from testing: result ERROR, SA-10526).
#
# It invents nothing. A case is listed only if its "ok   - " or "FAIL - " line
# is in a log. The run passed only if the tests exited 0, a log holds at
# least one passed case, and none failed. A missing platform is "unknown".
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

DIR=${1:?usage: test-record.sh images/<name> <evidence-dir> <out-dir>}
EVIDENCE=${2:?usage: test-record.sh images/<name> <evidence-dir> <out-dir>}
OUT=${3:?usage: test-record.sh images/<name> <evidence-dir> <out-dir>}
NAME=$(basename "${DIR%/}")

die() {
  echo "test-record: $*" >&2
  exit 1
}

TRIGGER=${RECORD_TRIGGER:?RECORD_TRIGGER must be publish or retest}
case "$TRIGGER" in publish | retest) ;; *) die "RECORD_TRIGGER must be publish or retest, not '$TRIGGER'" ;; esac
REF=${RECORD_REF:?RECORD_REF must be the image by digest}
case "$REF" in *@sha256:*) ;; *) die "RECORD_REF must name a digest: $REF" ;; esac
now=$(date +%s)
STARTED=${RECORD_STARTED:-$now}
FINISHED=${RECORD_FINISHED:-$now}
EXIT=${RECORD_EXIT:-0}

cases=$(mktemp)
trap 'rm -f "$cases"' EXIT
# "<log>: <name>" as test-result.sh names them, so the two agree.
for pair in test-image:test-image smoke:smoke test:smoke; do
  file="$EVIDENCE/${pair%%:*}.txt"
  [ "${pair%%:*}" = test ] && file="$EVIDENCE/test.log"
  [ -f "$file" ] || continue
  label=${pair#*:}
  sed -n -e "s/^ok   - /passed\t$label: /p" -e "s/^FAIL - /failed\t$label: /p" "$file" >>"$cases"
done

platform='{"platform":"unknown"}'
if [ -s "$EVIDENCE/platform.json" ] && jq -e 'type == "object" and has("platform")' "$EVIDENCE/platform.json" >/dev/null 2>&1; then
  platform=$(jq -c . "$EVIDENCE/platform.json")
fi

record="$OUT/$NAME/$(date -u -r "$STARTED" +%Y%m%dT%H%M%SZ 2>/dev/null || date -u -d "@$STARTED" +%Y%m%dT%H%M%SZ)-${RECORD_RUN:-local}"
mkdir -p "$record"

jq -Rn '[inputs | split("\t") | { result: .[0], name: .[1] }]' <"$cases" >"$record/cases.json"
passed=false
if [ "$EXIT" = 0 ] && jq -e 'any(.result == "passed") and all(.result == "passed")' "$record/cases.json" >/dev/null; then
  passed=true
fi

jq -n --argjson ts "$STARTED" --arg image "$NAME" --arg trigger "$TRIGGER" --arg ref "$REF" \
  --arg tag "${RECORD_TAG:-}" --arg commit "${RECORD_COMMIT:-}" --arg url "${RECORD_URL:-}" '
  { timestamp: $ts, image: $image, trigger: $trigger, ref: $ref }
  + (if $tag != "" then { tag: $tag } else {} end)
  + (if $commit != "" then { commit: $commit } else {} end)
  + (if $url != "" then { url: $url } else {} end)' >"$record/started.json"

# RECORD_INFRA_CAUSE: an outside outage kept the run from testing the image
# (retest-image.sh's result=infrastructure, SA-10522). Such a run did not pass,
# but it did not fail the image either: Prow's ERROR, with the cause in the
# metadata, which the daily report counts apart (SA-10526).
jq -n --argjson ts "$FINISHED" --argjson passed "$passed" --argjson metadata "$platform" --arg cause "${RECORD_INFRA_CAUSE:-}" '
  { timestamp: $ts, passed: $passed,
    result: (if $passed then "SUCCESS" elif $cause != "" then "ERROR" else "FAILURE" end),
    metadata: ($metadata + (if $passed or $cause == "" then {} else { "infra-cause": $cause } end)) }' \
  >"$record/finished.json"

echo "test-record: $NAME $TRIGGER $(jq -r .result "$record/finished.json"), $(jq 'map(select(.result == "passed")) | length' "$record/cases.json") passed, $(jq 'map(select(.result == "failed")) | length' "$record/cases.json") failed, on $(jq -r '.platform + " " + (."kubernetes-version" // "")' <<<"$platform") -> $record"
