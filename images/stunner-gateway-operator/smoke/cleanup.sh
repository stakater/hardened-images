#!/usr/bin/env bash
# Remove what smoke/deploy.sh and the functional test created outside the test
# namespace (scripts/smoke-test.sh runs this last; the namespace it deletes
# itself). STUNner's CRDs, and the Gateway API ones where the run installed
# them, go only if this run created them (delete_run_objects, ADR-007 rev 6
# rule 1).
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/../../../scripts/lib.sh"

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
# GatewayClasses and Dataplanes are cluster-scoped. The test removes its own;
# this catches any a failed run left, by the namespace label it gives them.
for kind in gatewayclasses.gateway.networking.k8s.io dataplanes.stunner.l7mp.io; do
  kubectl delete "$kind" -l "stakater.com/test-namespace=$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
done
kubectl delete clusterrolebinding "stunner-gateway-operator-$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
kubectl delete clusterrole "stunner-gateway-operator-$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
delete_run_objects customresourcedefinitions '\.(stunner\.l7mp\.io|gateway\.networking\.k8s\.io)$'
