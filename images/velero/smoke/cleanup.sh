#!/usr/bin/env bash
# Remove what smoke/deploy.sh created outside the test namespace
# (scripts/smoke-test.sh runs this last; the namespace it deletes itself):
# Velero's CRDs, and its cluster role and binding. Only what this run
# created, by name (delete_run_objects, ADR-007 rev 6 rule 1).
#
# By now the smoke test has replaced velero server with an image that does
# nothing, so nothing removes the finalizers Velero puts on its own objects
# (a Restore's, for one). They go first, so that neither the namespace nor
# the CRDs hang on them.
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/../../../scripts/lib.sh"

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}

for kind in $(kubectl api-resources --api-group=velero.io --namespaced=true -o name 2>/dev/null); do
  for obj in $(kubectl -n "$NS" get "$kind" -o name 2>/dev/null); do
    kubectl -n "$NS" patch "$obj" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
  done
done
# Wait for what this run created to go, and delete again what is still
# there (as external-secrets' cleanup does): up to CLEANUP_TIMEOUT seconds
# (default 120). What is still there then is named, and
# scripts/smoke-test.sh fails the run on it.
WHAT="\.velero\.io$|/velero-smoke-$NS$"
KINDS=clusterroles,clusterrolebindings,customresourcedefinitions
deadline=$(($(date +%s) + ${CLEANUP_TIMEOUT:-120}))
while :; do
  delete_run_objects "$KINDS" "$WHAT"
  left=$(kubectl get "$KINDS" -l "stakater.com/smoke-run=$TEST_RUN_ID" -o name 2>/dev/null | { grep -E -- "$WHAT" || true; })
  [ -n "$left" ] || break
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "cleanup: still there after ${CLEANUP_TIMEOUT:-120}s: $(paste -sd' ' - <<<"$left")" >&2
    break
  fi
  sleep "${CLEANUP_INTERVAL:-3}"
done
