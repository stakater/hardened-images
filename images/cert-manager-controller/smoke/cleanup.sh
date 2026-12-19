#!/usr/bin/env bash
# Remove what smoke/deploy.sh created outside the test namespace
# (scripts/smoke-test.sh runs this last; the namespace it deletes itself):
# the chart's cluster roles, their bindings, the webhook configurations and
# cert-manager's CRDs. Shared by the three cert-manager images. Only what this
# run created, by name (delete_run_objects, ADR-007 rev 6 rule 1): a cluster
# may run another cert-manager, whose objects carry the same chart labels.
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/../../../scripts/lib.sh"

delete_run_objects validatingwebhookconfigurations,mutatingwebhookconfigurations,clusterroles,clusterrolebindings,customresourcedefinitions \
  '/cert-manager-|\.cert-manager\.io$'
