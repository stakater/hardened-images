#!/usr/bin/env bash
# The chart test (story T.3, rule 36): the image under test in each Helm chart
# its image.yaml declares, one at a time, through scripts/smoke-test.sh:
#   scripts/chart-test.sh <image-ref> images/<name> [<chart name>]
#
# For each chart, smoke-test.sh runs with scripts/chart-deploy.sh as its
# deploy step (SMOKE_DEPLOY): a fresh namespace under restricted pod security
# with no route to the internet; the chart pinned and installed with the image
# under test (or its earlier version with the previous release, then upgraded);
# every pod of the chart checked; the chart's helm test; the image's own
# functional test against the chart's install, twice; the same with the image
# replaced by the do-nothing stand-in, which must fail; nothing left behind.
#
# An image without charts passes only with a chartsWaiver (check-image rule 36
# keeps it dated); it says so. Runs where kubectl points (smoke-kind.sh runs
# it after the smoke test on the same cluster; smoke-openshift.sh on OpenShift).
# CHART_PREVIOUS_IMAGE (or SMOKE_PREVIOUS_IMAGE): the previous release, for
# upgradeFrom. SMOKE_TEST: the smoke test to run (tests use a stand-in).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd)

REF=${1:?usage: chart-test.sh <image-ref> images/<name> [<chart name>]}
DIR=${2:?usage: chart-test.sh <image-ref> images/<name> [<chart name>]}
DIR=${DIR%/}
# Its own test-fixture pins (images/<name>/test-pins.env, story DX.6).
load_image_pins "$DIR"
ONLY=${3:-}
SMOKE_TEST=${SMOKE_TEST:-$ROOT/scripts/smoke-test.sh}

JSON=$("$ROOT/scripts/yaml-to-json.sh" "$DIR/image.yaml") || {
  echo "chart-test: could not read $DIR/image.yaml" >&2
  exit 1
}
names=$(jq -r '(.charts // [])[] | .name' <<<"$JSON")
if [ -z "$names" ]; then
  waiver=$(jq -r '.chartsWaiver // empty | "until \(.until): \(.reason)"' <<<"$JSON")
  if [ -n "$waiver" ]; then
    echo "skip - chart test: $(basename "$DIR") declares no chart yet (chartsWaiver $waiver)"
    exit 0
  fi
  echo "FAIL - chart test: $(basename "$DIR") declares no chart and has no chartsWaiver (check-image rule 36)"
  exit 1
fi
if [ -n "$ONLY" ] && ! grep -qx "$ONLY" <<<"$names"; then
  echo "chart-test: $DIR/image.yaml declares no chart named $ONLY" >&2
  exit 2
fi

# helm: the pinned one on Linux (the runners); a Mac uses its own.
HELM=${HELM:-}
if [ -z "$HELM" ]; then
  if [ "$(uname -s)" = Linux ]; then
    bin=$(mktemp -d)
    pinned_helm "$bin" || {
      echo "chart-test: could not get helm from HELM_IMAGE" >&2
      exit 1
    }
    HELM="$bin/helm"
  else
    HELM=$(command -v helm) || {
      echo "chart-test: helm is required" >&2
      exit 1
    }
  fi
fi

# The previous release, for upgradeFrom; the smoke test's own upgrade test
# does not run inside the chart test (SMOKE_PREVIOUS_IMAGE is emptied).
previous=${CHART_PREVIOUS_IMAGE:-${SMOKE_PREVIOUS_IMAGE:-}}
rc=0
for name in $names; do
  [ -z "$ONLY" ] || [ "$name" = "$ONLY" ] || continue
  c=$(jq -c --arg n "$name" '.charts[] | select(.name == $n)' <<<"$JSON")
  # coveredBy (rule 36, a Crossplane package): another image's chart entry
  # runs the scenario that installs this package; said, not run here.
  cov=$(jq -r '.coveredBy // ""' <<<"$c")
  if [ -n "$cov" ]; then
    echo "skip - chart test: $name is covered by $cov (coveredBy, rule 36): that entry's scenario installs this package"
    continue
  fi
  where=$(jq -r 'if .chart then .chart elif .source then "the upstream source, " + .source else "this repository, " + .local end' <<<"$c")
  echo "--- chart test: $name, chart $(jq -r '.version' <<<"$c") from $where"
  pod=$(jq -r --arg r "ct-$name" '.testPod // "" | gsub("\\{release\\}"; $r)' <<<"$c")
  # A chart that takes a tag renders <name>:<tag>@<digest>: the smoke test
  # looks for that string in the pods, and swaps it for the stand-in, so it
  # gets that string (issue #542: by digest alone, no pod matched).
  ref=$REF
  if jq -e '(.image.reference // "") == "" and (.image.tag // "") != ""' <<<"$c" >/dev/null; then
    ref=$(chart_tagged_ref "$REF")
  fi
  if HELM="$HELM" CHART_NAME="$name" CHART_IMAGE_DIR="$DIR" \
    CHART_PREVIOUS_IMAGE="$previous" \
    SMOKE_DEPLOY="$ROOT/scripts/chart-deploy.sh" SMOKE_CLEANUP="$ROOT/scripts/chart-cleanup.sh" \
    SMOKE_TEST_POD="$pod" SMOKE_PREVIOUS_IMAGE='' \
    "$SMOKE_TEST" "$ref" "$DIR"; then
    echo "ok   - chart test: $(basename "$DIR") works and does its job in chart $name"
  else
    echo "FAIL - chart test: $(basename "$DIR") in chart $name"
    rc=1
  fi
done
exit "$rc"
