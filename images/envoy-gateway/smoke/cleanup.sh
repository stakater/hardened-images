#!/usr/bin/env bash
# Remove what smoke/deploy.sh and the functional test created outside the test
# namespace (scripts/smoke-test.sh runs this last; the namespace it deletes
# itself): the GatewayClass, the chart's ClusterRole and ClusterRoleBinding,
# and the CRDs this run installed (delete_run_objects, ADR-007 rev 6 rule 1).
# The controller may be gone or replaced by the do-nothing stand-in by now
# (the mutation check), so nothing is left to remove the finalizers Envoy
# Gateway puts on its GatewayClass and Gateways: they are removed here first,
# or the GatewayClass and the namespace would never go.
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/../../../scripts/lib.sh"

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
REL=$(printf 'eg-%s' "$NS" | cut -c1-53 | sed 's/-*$//')
for kind in gateways.gateway.networking.k8s.io httproutes.gateway.networking.k8s.io; do
  for obj in $(kubectl -n "$NS" get "$kind" -o name 2>/dev/null); do
    kubectl -n "$NS" patch "$obj" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
    kubectl -n "$NS" delete "$obj" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  done
done
# The functional test's GatewayClass carries the namespace in a label.
for obj in $(kubectl get gatewayclasses.gateway.networking.k8s.io -l "stakater.com/test-namespace=$NS" -o name 2>/dev/null); do
  kubectl patch "$obj" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
done
kubectl delete gatewayclasses.gateway.networking.k8s.io -l "stakater.com/test-namespace=$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
kubectl delete clusterrolebinding,clusterrole -l "app.kubernetes.io/instance=$REL" --ignore-not-found --wait=false >/dev/null 2>&1 || true
delete_run_objects customresourcedefinitions '\.(gateway\.envoyproxy\.io|gateway\.networking\.k8s\.io)$'
