#!/usr/bin/env bash
# Undo ha.sh outside the namespace (chart-cleanup.sh runs this, as the
# harbor-ha entry's cleanup, after the harbor release is uninstalled): the
# releases it made, then the operators and their CRDs, cluster roles and
# webhooks, by the Barman Cloud plugin's own cleanup (only what this run made).
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../../.." && pwd)
NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
RELEASE=${CHART_RELEASE:?CHART_RELEASE must be set}
HELM=${HELM:-helm}
case "$HELM" in */*) PATH="$(dirname "$HELM"):$PATH" ;; esac
export PATH
"$HELM" uninstall "$RELEASE-config" --namespace "$NS" --wait --timeout 180s >/dev/null 2>&1 || true
# The provider and Crossplane after harbor-config's resources are gone (their
# finalizers need the provider), before the operators.
TEST_NAMESPACE="$NS" TEST_NAME=provider-upjet-harbor "$ROOT/scripts/xpkg-smoke-cleanup.sh"
"$HELM" uninstall "$RELEASE-cache" --namespace "$NS" --wait --timeout 180s >/dev/null 2>&1 || true
TEST_NAMESPACE="$NS" "$ROOT/images/plugin-barman-cloud/smoke/cleanup.sh"
