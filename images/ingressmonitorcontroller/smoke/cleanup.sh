#!/usr/bin/env bash
# Remove what smoke/deploy.sh created outside the test namespace
# (scripts/smoke-test.sh runs this last; the namespace it deletes itself).
# deploy.sh makes only namespaced RBAC, so the one cluster-scoped object is
# the CRD, and it goes only if this run created it.
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/../../../scripts/lib.sh"

delete_run_objects customresourcedefinitions '/endpointmonitors\.endpointmonitor\.stakater\.com$'
