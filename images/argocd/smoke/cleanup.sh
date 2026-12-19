#!/usr/bin/env bash
# Remove what smoke/deploy.sh created outside the test namespace
# (scripts/smoke-test.sh runs this last; the namespace it deletes itself):
# Argo CD's three CRDs, only if this run installed them (delete_run_objects,
# ADR-007 rev 6 rule 1). Nothing else of Argo CD's is cluster-scoped: the
# namespaced install has Roles only.
#
# By now the smoke test has replaced the image with one that does nothing, so
# no controller releases the finalizers Argo CD put on this namespace's
# Applications (seen on kind, 2026-12-13: the applications CRD stayed
# Terminating). They are removed first, in this namespace only, so that
# neither the namespace nor the CRDs hang.
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/../../../scripts/lib.sh"

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
for kind in applicationsets.argoproj.io applications.argoproj.io; do
  for obj in $(kubectl -n "$NS" get "$kind" -o name 2>/dev/null); do
    kubectl -n "$NS" patch "$obj" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
  done
done
delete_run_objects customresourcedefinitions '\.argoproj\.io$'
