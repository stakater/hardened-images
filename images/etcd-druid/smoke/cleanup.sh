#!/usr/bin/env bash
# Remove what smoke/deploy.sh created outside the namespace (scripts/smoke-test.sh
# runs this last): the operator's ClusterRole and ClusterRoleBinding, its
# webhook configurations if any, and its CRDs. The namespace is deleted by the
# smoke test itself. Only what this run created, by name (delete_run_objects,
# ADR-007 rev 6 rule 1).
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/../../../scripts/lib.sh"

delete_run_objects clusterroles,clusterrolebindings,validatingwebhookconfigurations,mutatingwebhookconfigurations,customresourcedefinitions \
  'druid'
