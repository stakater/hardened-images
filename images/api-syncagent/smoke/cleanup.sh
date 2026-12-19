#!/usr/bin/env bash
# Remove what smoke/deploy.sh and functional/test.bats created outside the
# test namespace (scripts/smoke-test.sh runs this last; the namespace, with
# kcp and the agent in it, it deletes itself).
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/../../../scripts/lib.sh"

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
kubectl delete clusterrolebinding "api-syncagent-$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
kubectl delete clusterrole "api-syncagent-$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
# The PublishedResource CRD (deleting it deletes the PublishedResources) and
# the CRDs the functional test published, but only those this run created
# (smoke-test.sh labels them stakater.com/smoke-run): never a CRD that was on
# the cluster before the run.
delete_run_objects customresourcedefinitions \
  '\.(syncagent\.kcp\.io|api-syncagent\.smoke\.stakater\.com)$'
