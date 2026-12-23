#!/usr/bin/env bash
# Keep one GitHub issue per image whose published release fails its own tests:
#   scripts/report-test.sh <image-name> <tag> <passed|failed|infrastructure> <log-file>
#
# The daily re-test (ADR-010 layer 7) runs the smoke test and the functional
# test again on what is already published. A published image can stop
# passing without changing: a test got stricter, a helper image moved, the
# cluster version moved.
#
# failed and no open issue  -> open one, with the end of the test's output.
# failed and an open issue  -> update its text.
# passed and an open issue  -> close it.
# infrastructure            -> leave issues alone: an outside outage kept the
#                              test from running (SA-10522); not the image.
# Uses the gh CLI with the token in GH_TOKEN. Needs issues: write.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

IMAGE=${1:?usage: report-test.sh <image-name> <tag> <passed|failed> <log-file>}
TAG=${2:?usage: report-test.sh <image-name> <tag> <passed|failed> <log-file>}
RESULT=${3:?usage: report-test.sh <image-name> <tag> <passed|failed> <log-file>}
LOG=${4:?usage: report-test.sh <image-name> <tag> <passed|failed> <log-file>}
PLATFORM=${5:-}
case "$PLATFORM" in
  "") TITLE="Published $IMAGE fails its tests" ;;
  openshift) TITLE="Published $IMAGE fails on OpenShift" ;;
  *)
    echo "report-test: the platform must be empty or openshift, got '$PLATFORM'" >&2
    exit 1
    ;;
esac
LABEL=functional-test

case "$RESULT" in
  passed | failed) ;;
  infrastructure)
    echo "report-test: $IMAGE $TAG was not tested: an outside outage (SA-10522). Its issues are left as they are."
    exit 0
    ;;
  *)
    echo "report-test: the result must be passed or failed (or infrastructure), got '$RESULT'" >&2
    exit 1
    ;;
esac

# The search matches words, so the exact title is checked too: the kind issue
# and the OpenShift issue of one image are two issues.
open=$(gh issue list --state open --label "$LABEL" --search "\"$TITLE\" in:title" --json number,title \
  --jq "map(select(.title == \"$TITLE\"))[0].number // empty" 2>/dev/null || true)

if [ "$RESULT" = passed ]; then
  if [ -n "$open" ]; then
    gh issue close "$open" --comment "The re-test of \`$IMAGE:$TAG\` passes again."
    echo "report-test: closed issue #$open"
  else
    echo "report-test: $IMAGE:$TAG passes, nothing to report"
  fi
  exit 0
fi

body=$(mktemp)
trap 'rm -f "$body"' EXIT
{
  echo "The daily re-test ran the smoke test and the functional test on the **published** image \`$IMAGE:$TAG\`, and it failed."
  echo
  echo "Nothing was rebuilt: this is the image customers can pull. Either the image has a defect its tests did not catch at build time, or something it is tested with changed (a helper image, the cluster version, the test itself)."
  echo
  echo "The end of the test's output:"
  echo
  echo '```'
  if [ -s "$LOG" ]; then tail -n 40 "$LOG"; else echo "(no output was captured)"; fi
  echo '```'
  echo
  echo "To reproduce: \`make smoke IMAGE=$IMAGE\` after pulling the tag, or re-run the \`retest\` workflow for this image."
  echo
  echo "_Last updated by the re-test on $(date -u +%Y-%m-%d)._"
} >"$body"

if [ -n "$open" ]; then
  gh issue edit "$open" --body-file "$body" >/dev/null
  echo "report-test: updated issue #$open"
else
  gh label create "$LABEL" --color D93F0B --description "A published image fails its own tests" --force >/dev/null 2>&1 || true
  url=$(gh issue create --title "$TITLE" --label "$LABEL" --body-file "$body")
  echo "report-test: opened $url"
fi
