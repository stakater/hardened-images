#!/usr/bin/env bash
# Remove what smoke/deploy.sh created outside the namespace (scripts/smoke-test.sh
# runs this last): Traefik's GatewayClass, ClusterRole and ClusterRoleBinding,
# all named traefik-<namespace>. The Gateway API CRDs are left in place, as for
# every CRD a smoke test installs: on the throwaway cluster used for pull
# requests they go with the cluster.
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
kubectl delete --ignore-not-found --wait=false "gatewayclass.gateway.networking.k8s.io/traefik-$NS" \
  "clusterrolebinding/traefik-$NS" "clusterrole/traefik-$NS" >/dev/null 2>&1 || true
