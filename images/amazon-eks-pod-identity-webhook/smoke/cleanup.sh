#!/usr/bin/env bash
# Remove what this run created outside the test namespace
# (scripts/smoke-test.sh runs this last; the namespace it deletes itself): the
# ClusterRole and binding smoke/deploy.sh made, and any
# MutatingWebhookConfiguration functional/test.bats registered and did not
# delete (its teardown_file deletes its own). Only what this run created, by
# its run label and by name (delete_run_objects, ADR-007 rev 6 rule 1).
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/../../../scripts/lib.sh"

delete_run_objects mutatingwebhookconfigurations '/pod-identity-webhook-'
delete_run_objects clusterroles,clusterrolebindings '/pod-identity-webhook-'
