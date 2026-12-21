#!/usr/bin/env bash
# Remove what smoke/deploy.sh created outside the test namespace
# (scripts/smoke-test.sh runs this last; the namespace it deletes itself):
# the chart's two webhook configurations, its cluster roles and bindings, and
# the CRDs. Only what this run created, by name (delete_run_objects, ADR-007
# rev 6 rule 1).
#
# By now the smoke test has replaced the image with one that does nothing, so
# no webhook answers and no controller removes its finalizers. In that order,
# then: the webhook configurations go first (they also guard DELETE, with
# failurePolicy Fail), then the finalizers the controller put on this
# namespace's resources, so that neither the namespace nor the CRDs hang.
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/../../../scripts/lib.sh"

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}

delete_run_objects validatingwebhookconfigurations '/(secretstore|externalsecret)-validate$'
for kind in externalsecrets.external-secrets.io secretstores.external-secrets.io pushsecrets.external-secrets.io; do
  for obj in $(kubectl -n "$NS" get "$kind" -o name 2>/dev/null); do
    # The API server may still call the deleted webhook for a moment.
    for _ in 1 2 3 4 5; do
      kubectl -n "$NS" patch "$obj" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 && break
      sleep 2
    done
  done
done
# One delete each is not enough: on 2026-12-21 (issue #591), on OpenShift,
# one CRD of the chart's 25, stssessiontokens.generators.external-secrets.io,
# was still there after the cleanup, with the APIService the cluster keeps
# for its group, and failed the run; the others went. So wait for what this
# run created to go, and delete again what is still there: a second delete
# of an object that is already going changes nothing. Up to
# CLEANUP_TIMEOUT seconds (default 120); what is still there then is named,
# and scripts/smoke-test.sh fails the run on it.
WHAT='/external-secrets-|\.external-secrets\.io$'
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
