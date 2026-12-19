#!/usr/bin/env bash
# Undo scripts/chart-deploy.sh (scripts/smoke-test.sh runs this last, as
# SMOKE_CLEANUP): uninstall the chart's release, so the objects it made outside
# the test namespace go with it. The smoke test then deletes the namespace and
# fails on anything cluster-scoped left behind.
# errexit off: best-effort cleanup; the smoke test then fails on anything left behind
set -uo pipefail
NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
"${HELM:-helm}" uninstall "ct-${CHART_NAME:?CHART_NAME must be set}" --namespace "$NS" --wait --timeout "$((${TEST_TIMEOUT:-90} * 2))s" >/dev/null 2>&1 || true
