#!/usr/bin/env bash
# Remove what smoke/deploy.sh created outside the test namespace
# (scripts/smoke-test.sh runs this last; the namespace it deletes itself).
# Cluster-scoped objects go only if this run created them (see the end).
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/../../../scripts/lib.sh"

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
kubectl -n "$NS" delete clusters.postgresql.cnpg.io --all --ignore-not-found --wait=false >/dev/null 2>&1 || true
for name in $(kubectl get clusterrolebindings -o json 2>/dev/null |
  jq -r --arg ns "$NS" '.items[] | select(any(.subjects[]?; .namespace == $ns)) | .metadata.name'); do
  kubectl delete clusterrolebinding "$name" --ignore-not-found >/dev/null 2>&1 || true
done
# Its webhook configurations, CRDs and ClusterRoles: only what this run
# created, by name (ADR-007 rev 6, rule 1).
delete_run_objects mutatingwebhookconfigurations,validatingwebhookconfigurations,customresourcedefinitions,clusterroles \
  '/cnpg-|\.cnpg\.io$'
