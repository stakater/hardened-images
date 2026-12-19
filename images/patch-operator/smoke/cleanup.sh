#!/usr/bin/env bash
# Remove what smoke/deploy.sh and the functional test created outside the test
# namespace (scripts/smoke-test.sh runs this last; the namespace it deletes
# itself). The CRD goes only if this run created it.
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/../../../scripts/lib.sh"

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
# The functional test's ServiceAccount watches its ConfigMaps through this
# cluster role (the operator's internal controller watches cluster-wide).
for name in "patch-operator-$NS" "patch-operator-watcher-$NS"; do
  kubectl delete clusterrolebinding "$name" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl delete clusterrole "$name" --ignore-not-found --wait=false >/dev/null 2>&1 || true
done
delete_run_objects customresourcedefinitions '/patches\.redhatcop\.redhat\.io$'
