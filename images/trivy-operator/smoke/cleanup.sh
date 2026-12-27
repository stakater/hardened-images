#!/usr/bin/env bash
# Remove what smoke/deploy.sh created outside the test namespace
# (scripts/smoke-test.sh runs this last; the namespace it deletes itself):
# the chart's CRDs (aquasecurity.github.io), and the ClusterRole and
# ClusterRoleBinding deploy.sh named trivy-operator-smoke-<namespace>. Only
# what this run created, by name (delete_run_objects, ADR-007 rev 6 rule 1):
# a cluster may run another trivy-operator. The reports carry no finalizer,
# so nothing holds the CRDs once the namespace is gone.
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/../../../scripts/lib.sh"

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}

delete_run_objects clusterrolebindings,clusterroles "/trivy-operator-smoke-$NS$"
delete_run_objects customresourcedefinitions '\.aquasecurity\.github\.io$'
