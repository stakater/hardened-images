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
delete_run_objects clusterroles,clusterrolebindings,customresourcedefinitions \
  '/external-secrets-|\.external-secrets\.io$'
