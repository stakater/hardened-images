#!/usr/bin/env bash
# Remove what smoke/deploy.sh created outside the test namespace
# (scripts/smoke-test.sh runs this last; the namespace it deletes itself).
# CRDs and ClusterRoles go only if this run created them (see the end).
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/../../../scripts/lib.sh"

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
kubectl -n "$NS-kcp" delete rootshards.operator.kcp.io --all --ignore-not-found --wait=false >/dev/null 2>&1 || true
kubectl delete namespace "$NS-kcp" --ignore-not-found --wait=false >/dev/null 2>&1 || true
helm uninstall kcpop-cert-manager --namespace "$NS" >/dev/null 2>&1 || true
kubectl delete clusterrolebinding "kcp-operator-$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
kubectl delete clusterrole "kcp-operator-$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
# On a long-lived cluster (OpenShift) the run fails on any cluster-scoped
# object it leaves. smoke-test.sh labels what appeared during the run
# (stakater.com/smoke-run) before this runs: remove those CRDs and
# ClusterRoles, never ones that were there before the run, and only those of
# the kcp operator and its cert-manager fixture (by name): the label alone
# also marks anything else that appeared meanwhile, such as RBAC the cluster's
# owners applied.
delete_run_objects customresourcedefinitions,clusterroles \
  '\.(operator\.kcp\.io|cert-manager\.io)$|/kcpop-cert-manager'
