#!/usr/bin/env bash
# One image's daily re-test on OpenShift (story P.2f):
#   scripts/retest-openshift.sh images/<name> <out-dir> <records-dir>
#
# Runs scripts/retest-image.sh with RETEST_PLATFORM=openshift on the newest
# published release, writes its key=value lines to <out-dir>/<name>.env and
# its log to <out-dir>/<name>/test.log (what report-test.sh reads), and adds
# the run to <records-dir> for the test history (scripts/test-record.sh).
# retest.yaml's matrix job `openshift` runs it once per image.
#
# Exits 0 when the image passed, has no published release, or carries
# test.openshiftWaiver (ADR-007 rev 6: not run, no record, no issue; the
# reason goes to the log and, in CI, the job summary). Exits 1 when the
# image failed or could not be looked up or pulled.
#
# Environment: RUN_URL and RUN_ID for the record, GITHUB_SHA (the repository
# commit), GITHUB_STEP_SUMMARY if set. Everything retest-image.sh reads.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

ROOT=$(cd "$(dirname "$0")/.." && pwd)
DIR=${1:?usage: retest-openshift.sh images/<name> <out-dir> <records-dir>}
OUT=${2:?usage: retest-openshift.sh images/<name> <out-dir> <records-dir>}
RECORDS=${3:?usage: retest-openshift.sh images/<name> <out-dir> <records-dir>}
name=$(basename "${DIR%/}")
env_file="$OUT/$name.env"
mkdir -p "$OUT"

started=$(date +%s)
if ! ENGINE=docker RETEST_PLATFORM=openshift "$ROOT/scripts/retest-image.sh" "$DIR" "$OUT/$name" >"$env_file"; then
  echo "::error title=Not re-tested on OpenShift::$DIR could not be looked up or pulled"
  exit 1
fi
value() { sed -n "s/^$1=//p" "$env_file"; }

if grep -q '^waived=' "$env_file"; then
  echo "$name: not run on OpenShift: $(value waived)"
  [ -z "${GITHUB_STEP_SUMMARY:-}" ] ||
    echo "### $name: not run on OpenShift (test.openshiftWaiver): $(value waived)" >>"$GITHUB_STEP_SUMMARY"
  exit 0
fi
if ! grep -qx 'published=true' "$env_file"; then
  echo "$name: no published release to re-test"
  exit 0
fi

result=$(value result)
exit_status=1
[ "$result" != passed ] || exit_status=0
ref=$(value ref)
RECORD_TRIGGER=retest RECORD_REF="${ref%:*}@$(value digest)" RECORD_TAG="$(value tag)" \
  RECORD_URL="${RUN_URL:-}" RECORD_COMMIT="${GITHUB_SHA:-}" RECORD_STARTED="$started" \
  RECORD_EXIT="$exit_status" RECORD_RUN="${RUN_ID:-local}" RECORD_INFRA_CAUSE="$(value cause)" \
  "$ROOT/scripts/test-record.sh" "$DIR" "$OUT/$name" "$RECORDS"
echo "$name: $result on OpenShift"
if [ "$result" = infrastructure ]; then
  echo "::error title=Not re-tested on OpenShift (outside outage)::$name $(value tag): $(value cause). Not the image (SA-10522): no issue is opened."
  exit 1
fi
if [ "$result" != passed ]; then
  echo "::error title=Published image fails on OpenShift::$name $(value tag). Its log is above; report-openshift keeps its issue."
  exit 1
fi
