#!/usr/bin/env bash
# Remove what smoke/deploy.sh and the functional test created outside the test
# namespace (scripts/smoke-test.sh runs this last; the namespace it deletes
# itself). The CRDs go only if this run created them.
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/../../../scripts/lib.sh"

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
name="azure-workload-identity-operator-$NS"
kubectl --request-timeout=30s delete clusterrolebinding "$name" --ignore-not-found --wait=false >/dev/null 2>&1 || true
kubectl --request-timeout=30s delete clusterrole "$name" --ignore-not-found --wait=false >/dev/null 2>&1 || true
delete_run_objects customresourcedefinitions '\.workloadidentity\.stakater\.com$'
