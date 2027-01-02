#!/usr/bin/env bash
# The nightly suite's Harbor (story C.4 step 6), before `go test` runs:
#   E2E_FIXTURE=tests/e2e/harbor/fixture.sh scripts/e2e.sh -run '^TestHarbor'
# In the namespace harbor-e2e, under restricted pod security: what the chart
# test's harbor-ha scenario makes (charts/harbor-config/tests/chart-test/ha.sh:
# the operators, S3, the Valkey cache through Sentinel, harbor-config), then
# charts/harbor on it, release ct-harbor-ha, on its approved images. The same
# pair the chart test installs, so the suite tests what customers install.
# E2E_HARBOR_STAND_IN=1 replaces the core's image with the do-nothing UBI
# minimal image: the red run, where every Harbor test must fail.
# Gets KUBECONFIG (the cluster from outside) and HELM from scripts/e2e.sh.
set -Eeuo pipefail
# On a failure: what the namespace's pods and events say, so the run explains itself.
dump() {
  echo "${0##*/}: failed at line $1 (exit $2); the namespace $TEST_NAMESPACE:" >&2
  kubectl -n "$TEST_NAMESPACE" get pods -o wide >&2 || true
  kubectl -n "$TEST_NAMESPACE" get events --sort-by=.lastTimestamp 2>&1 | tail -n 40 >&2 || true
}
trap 'dump $LINENO $?' ERR

export TEST_NAMESPACE=harbor-e2e
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
# shellcheck source=scripts/lib.sh
. "$ROOT/scripts/lib.sh"
load_image_pins "$ROOT/images/harbor-core"
export CHART_RELEASE=ct-harbor-ha TEST_TIMEOUT=${TEST_TIMEOUT:-120}
# As the chart test on kind (scripts/smoke-test.sh): an arbitrary UID in group
# 0 with that fsGroup, what OpenShift's restricted-v2 assigns; every chart
# install goes through scripts/chart-postrender.sh, which sets it. Without it
# a fixture pod in group 0 with no user is refused by containerd ("user
# group 0 is specified without user", run 53211636045).
export TEST_RUN_AS_USER=${TEST_RUN_AS_USER:-1000680000}
HELM=${HELM:?HELM must be set (scripts/e2e.sh)}
export HELM

kubectl create namespace "$TEST_NAMESPACE" >/dev/null
kubectl label namespace "$TEST_NAMESPACE" pod-security.kubernetes.io/enforce=restricted >/dev/null
"$ROOT/charts/harbor-config/tests/chart-test/ha.sh"

stand_in=()
if [ -n "${E2E_HARBOR_STAND_IN:-}" ]; then
  ubi=${UBI_MINIMAL_IMAGE:?UBI_MINIMAL_IMAGE must be set (tools.env)}
  stand_in=(--set-string core.image.registry="${ubi%%/*}" --set-string core.image.repository="$(sed 's#^[^/]*/##; s#[:@].*##' <<<"$ubi")"
    --set-string core.image.digest="${ubi#*@}" --set-string core.image.tag=stand-in)
  echo "harbor fixture: red run, the core replaced by $ubi" >&2
fi
# A stand-in never becomes Ready: do not wait for it, the tests must fail.
wait_=(--wait --timeout 15m)
[ -z "${E2E_HARBOR_STAND_IN:-}" ] || wait_=()
"$HELM" install "$CHART_RELEASE" "$ROOT/charts/harbor/chart" --namespace "$TEST_NAMESPACE" \
  --values "$ROOT/tests/e2e/harbor/values.yaml" ${stand_in[@]+"${stand_in[@]}"} \
  --post-renderer "$ROOT/scripts/chart-postrender.sh" ${wait_[@]+"${wait_[@]}"} >/dev/null
echo "ok   - harbor fixture: charts/harbor on harbor-config in $TEST_NAMESPACE" >&2
