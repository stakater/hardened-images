#!/usr/bin/env bash
# Remove what smoke/deploy.sh created outside the test namespace
# (scripts/smoke-test.sh runs this last; the namespace it deletes itself):
# the chart's cluster roles and their bindings, Kyverno's CRDs, and the
# webhook configurations Kyverno registers itself once it runs (they point
# at a service in the test namespace; left behind, they would fail calls for
# whatever they match). Shared by the five Kyverno images. Only what this run
# created, by name (delete_run_objects, ADR-007 rev 6 rule 1).
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/../../../scripts/lib.sh"

delete_run_objects validatingwebhookconfigurations,mutatingwebhookconfigurations '/kyverno-'
delete_run_objects clusterroles,clusterrolebindings '/kyverno:'
delete_run_objects customresourcedefinitions '\.kyverno\.io$|\.wgpolicyk8s\.io$'
