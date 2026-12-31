#!/usr/bin/env bash
# Remove what smoke/deploy.sh created outside the test namespace
# (scripts/smoke-test.sh runs this before it deletes the namespace): the CRDs.
# The operator was namespace-scoped (a Role, no webhook), so nothing else is
# cluster-scoped. Only what this run created, by name (delete_run_objects,
# ADR-007 rev 6 rule 1): a cluster may run another VictoriaMetrics operator.
#
# The operator puts its finalizer (apps.victoriametrics.com/finalizer) on the
# resources it reconciles, and on the Roles and RoleBindings it makes for a
# scraping VMSingle. If a run stopped before the test deleted them, or the
# operator was replaced by the do-nothing stand-in, nothing would release
# them, and they would hold the namespace and the CRDs. So the operator is
# stopped first, then its finalizer is taken off whatever still carries it.
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/../../../scripts/lib.sh"

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
FIN=apps.victoriametrics.com/finalizer

kubectl -n "$NS" delete deployment vm-operator --ignore-not-found --wait=true --timeout=60s >/dev/null 2>&1 || true
kinds=$(kubectl api-resources --api-group=operator.victoriametrics.com --namespaced=true -o name 2>/dev/null | paste -sd, -)
kinds="${kinds:+$kinds,}deployments,statefulsets,services,serviceaccounts,secrets,configmaps,roles,rolebindings,persistentvolumeclaims,poddisruptionbudgets"
kubectl -n "$NS" get "$kinds" -o json 2>/dev/null |
  jq -r --arg fin "$FIN" '.items[] | select((.metadata.finalizers // []) | index($fin)) | "\(.kind)/\(.metadata.name)"' |
  while read -r obj; do
    [ -n "$obj" ] || continue
    current=$(kubectl -n "$NS" get "$obj" -o json 2>/dev/null) || continue
    patch=$(jq -c --arg fin "$FIN" '{ metadata: { finalizers: ((.metadata.finalizers // []) | map(select(. != $fin))) } }' <<<"$current")
    kubectl -n "$NS" patch "$obj" --type=merge -p "$patch" >/dev/null 2>&1 || true
  done

delete_run_objects customresourcedefinitions '\.operator\.victoriametrics\.com$'
