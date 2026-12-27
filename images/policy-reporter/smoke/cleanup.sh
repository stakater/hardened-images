#!/usr/bin/env bash
# Remove what smoke/deploy.sh and functional/test.sh made outside the test
# namespace (scripts/smoke-test.sh runs this last; the namespace it deletes
# itself): by name, only what this run created (delete_run_objects, ADR-007
# rev 6 rule 1). The ClusterPolicyReports the functional test makes go with
# their CRD; it deletes them itself first.
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/../../../scripts/lib.sh"

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}

delete_run_objects clusterrolebindings,clusterroles "/$NS-policy-reporter$"
delete_run_objects customresourcedefinitions '\.wgpolicyk8s\.io$'
