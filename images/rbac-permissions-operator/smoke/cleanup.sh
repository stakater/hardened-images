#!/usr/bin/env bash
# Remove what smoke/deploy.sh and the functional test created outside the test
# namespace (scripts/smoke-test.sh runs this last; the namespace it deletes
# itself). The CRD and the functional test's namespaces go only if this run
# created them.
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/../../../scripts/lib.sh"

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
kubectl delete clusterrolebinding "rbac-permissions-operator-$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
kubectl delete clusterrole "rbac-permissions-operator-$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
# The functional test's namespaces are named <this namespace>-r<run>-<case>.
delete_run_objects namespaces "^namespace/$NS-r[0-9]+-"
delete_run_objects customresourcedefinitions '/subjectpermissions\.managed\.openshift\.io$'
