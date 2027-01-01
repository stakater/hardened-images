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

# Kyverno's controllers register their webhook configurations again as soon
# as they are deleted: on OpenShift two stayed after the run, and failed the
# next four Kyverno images (re-test 52603624170, SA-11086). So the
# namespace's Kyverno workloads are stopped, and their pods gone, first.
ns=${TEST_NAMESPACE:-}
if [ -n "$ns" ]; then
  kubectl -n "$ns" delete deployments -l app.kubernetes.io/part-of=kyverno --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1 || true
  kubectl -n "$ns" wait --for=delete pod -l app.kubernetes.io/part-of=kyverno --timeout=120s >/dev/null 2>&1 || true
fi
delete_run_objects validatingwebhookconfigurations,mutatingwebhookconfigurations '/kyverno-'
# The cleanup controller's two (kyverno-cleanup-, kyverno-ttl-validating-
# webhook-cfg) were not found by their run label (not checked why) and
# stayed: they failed kyverno's and kyverno-background-controller's next runs
# (re-test 53047215371). They call a service in this namespace, so they are
# this run's.
if [ -n "$ns" ]; then
  for w in $(kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o json 2>/dev/null |
    jq -r --arg ns "$ns" '.items[]? | select(any(.webhooks[]?; .clientConfig.service.namespace == $ns))
      | "\(.kind | ascii_downcase).admissionregistration.k8s.io/\(.metadata.name)"' 2>/dev/null); do
    kubectl delete "$w" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  done
fi
delete_run_objects clusterroles,clusterrolebindings '/kyverno:'
delete_run_objects customresourcedefinitions '\.kyverno\.io$|\.wgpolicyk8s\.io$'
