#!/usr/bin/env bash
# The VictoriaMetrics stack, end to end (scripts/stack-test.sh): our vmstorage,
# vminsert and vmselect as one cluster, with our vmagent writing to it and our
# vmalert reading from it, deployed the way each image's own smoke test
# deploys them (images/vmstorage/smoke/deploy.sh), in a namespace that
# enforces restricted pod security. Each image's smoke test runs it next to
# upstream's builds of the cluster; this runs ours with each other.
#
# Then the five functional tests, against our five images:
#   vmstorage: samples written through vminsert are stored by it and read back
#     through vmselect (control: a series never written is not found);
#   vminsert: samples written through it by three protocols are read back
#     with the values written (controls: a series never written, another
#     tenant);
#   vmselect: samples are read back through it by instant and range queries,
#     the series and label values APIs (controls: a series never written, a
#     query that does not parse);
#   vmagent: samples pushed to it and the samples it scrapes reach the cluster
#     (control: a series never written);
#   vmalert: a rule over samples written to the cluster fires (controls: no
#     alert before the samples, a rule whose condition is false never fires).
set -euo pipefail

VMSTORAGE=${TEST_IMAGE_VMSTORAGE:?} VMINSERT=${TEST_IMAGE_VMINSERT:?} VMSELECT=${TEST_IMAGE_VMSELECT:?}
VMAGENT=${TEST_IMAGE_VMAGENT:?} VMALERT=${TEST_IMAGE_VMALERT:?}
ROOT=${TEST_ROOT:?}
NS=stack-victoriametrics

kubectl create namespace "$NS" >/dev/null
kubectl label namespace "$NS" pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/enforce-version=latest >/dev/null
until kubectl -n "$NS" get serviceaccount default >/dev/null 2>&1; do sleep 1; done

TEST_NAMESPACE=$NS TEST_IMAGE=$VMSTORAGE TEST_RUN_AS_USER=1000680000 VM_COMPONENT=vmstorage \
  VM_COMPONENTS="vmstorage vminsert vmselect vmagent vmalert" \
  VMINSERT_IMAGE=$VMINSERT VMSELECT_IMAGE=$VMSELECT VMAGENT_IMAGE=$VMAGENT VMALERT_IMAGE=$VMALERT \
  "$ROOT/images/vmstorage/smoke/deploy.sh"

images=$(kubectl -n "$NS" get deployments -l app.kubernetes.io/part-of=victoriametrics-smoke -o json |
  jq -r '[.items[] | .spec.template.spec.containers[].image] | sort | join(" ")')
want=$(printf '%s\n' "$VMSTORAGE" "$VMINSERT" "$VMSELECT" "$VMAGENT" "$VMALERT" | sort | paste -sd' ' -)
[ "$images" = "$want" ] || {
  echo "FAIL - the stack runs '$images', expected our five images" >&2
  exit 1
}
echo "ok   - the stack runs our vmstorage, vminsert, vmselect, vmagent and vmalert, and nothing else"

for c in vmstorage vminsert vmselect vmagent vmalert; do
  echo "--- functional test: $c"
  TEST_NAMESPACE=$NS TEST_RUN_AS_USER=1000680000 "$ROOT/images/$c/functional/test.sh"
done
