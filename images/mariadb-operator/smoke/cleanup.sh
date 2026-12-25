#!/usr/bin/env bash
# Remove what smoke/deploy.sh created outside the test namespace
# (scripts/smoke-test.sh runs this last; the namespace it deletes itself): the
# chart's CRDs. The operator was namespace-scoped (currentNamespaceOnly: a
# Role, no webhook, no cert-controller), so nothing else is cluster-scoped.
# Only what this run created, by name (delete_run_objects, ADR-007 rev 6
# rule 1): a cluster may run another mariadb-operator.
# The test namespace goes first, so the operator is gone and a finalizer on a
# MariaDB resource does not hold the CRD: the smoke test deletes it before
# this runs.
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/../../../scripts/lib.sh"

delete_run_objects customresourcedefinitions '\.k8s\.mariadb\.com$'
