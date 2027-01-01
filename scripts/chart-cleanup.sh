#!/usr/bin/env bash
# Undo scripts/chart-deploy.sh (scripts/smoke-test.sh runs this last, as
# SMOKE_CLEANUP): uninstall the chart's release, so the objects it made outside
# the test namespace go with it. The smoke test then deletes the namespace and
# fails on anything cluster-scoped left behind.
# errexit off: best-effort cleanup; the smoke test then fails on anything left behind
set -uo pipefail
NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
"${HELM:-helm}" uninstall "ct-${CHART_NAME:?CHART_NAME must be set}" --namespace "$NS" --wait --timeout "$((${TEST_TIMEOUT:-90} * 2))s" >/dev/null 2>&1 || true
# cleanup, if the entry names one (rule 36): a script in the image's
# directory that removes what its preInstall made outside the namespace (an
# operator's CRDs and cluster roles, C.4 step 4), run after the uninstall.
DIR=${CHART_IMAGE_DIR:-}
if [ -n "$DIR" ] && [ -f "$DIR/image.yaml" ]; then
  ROOT=$(cd "$(dirname "$0")/.." && pwd)
  script=$("$ROOT/scripts/yaml-to-json.sh" "$DIR/image.yaml" 2>/dev/null |
    jq -r --arg n "$CHART_NAME" '(.charts // [])[] | select(.name == $n) | .cleanup // empty' 2>/dev/null) || script=""
  if [ -n "$script" ]; then
    if [ -x "$DIR/$script" ]; then
      TEST_NAMESPACE="$NS" CHART_RELEASE="ct-$CHART_NAME" "$DIR/$script" || echo "chart-cleanup: $script failed: the smoke test's leftovers check says what it left" >&2
    else
      echo "chart-cleanup: the cleanup script $DIR/$script is not executable" >&2
    fi
  fi
fi
