#!/usr/bin/env bash
# Remove what smoke/deploy.sh created outside the test namespace
# (scripts/smoke-test.sh runs this last; the namespace it deletes itself):
# Flux's CRDs, and its cluster role and binding, named after the namespace.
# Shared by the four Flux images. Only what this run created, by name
# (delete_run_objects, ADR-007 rev 6 rule 1).
#
# First Flux's own objects in the namespace: each carries a finalizer its
# controller releases. The functional tests delete theirs while the
# controllers run, but a test cut short, or the mutation check (which
# replaces the controller under test with one that does nothing), can leave
# some. Those still there after a minute are in this run's own namespace and
# nothing is left to release them, so their finalizers are removed; else they
# would hold the namespace and the CRDs (docs/testing.md, "When a leftover is
# stuck deleting").
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/../../../scripts/lib.sh"

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
kinds=$(kubectl get crd -l "stakater.com/smoke-run=$TEST_RUN_ID" -o name 2>/dev/null |
  sed -n 's#^customresourcedefinition.apiextensions.k8s.io/\(.*\.toolkit\.fluxcd\.io\)$#\1#p' | paste -sd, -)
if [ -n "$kinds" ]; then
  kubectl -n "$NS" delete "$kinds" --all --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  for obj in $(kubectl -n "$NS" get "$kinds" -o name 2>/dev/null); do
    kubectl -n "$NS" patch "$obj" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
  done
fi

delete_run_objects clusterroles,clusterrolebindings,customresourcedefinitions \
  '/flux-crd-controller-|\.toolkit\.fluxcd\.io$'
