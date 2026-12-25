#!/usr/bin/env bash
# Functional test of the two external-snapshotter images (ADR-010; Jira
# SA-10615, SA-10616), shared by both: csi-snapshotter's functional/test.sh
# runs this one. Run by scripts/smoke-test.sh once smoke/deploy.sh has the
# CSI hostpath driver, upstream's provisioner, the csi-snapshotter sidecar
# and the snapshot controller up, one of the two being the image under test.
#
# Proves the two do their job together, the way a CSI driver's snapshots work:
#   - a claim on the driver's StorageClass is provisioned (the fixture works);
#   - a VolumeSnapshot of it becomes ReadyToUse: the snapshot controller
#     created its VolumeSnapshotContent and bound the two, and csi-snapshotter
#     took the snapshot through the driver's CSI socket, for that volume, and
#     wrote the driver's snapshot handle into the content;
#   - deleted, the snapshot takes its content with it: csi-snapshotter deleted
#     the snapshot on the driver and released the content (deletionPolicy
#     Delete).
# Control: a VolumeSnapshot that names a VolumeSnapshotClass that does not
# exist is refused by the snapshot controller (an error in its status) and
# never becomes ReadyToUse, nor gets a content. And with the image under test
# replaced by one that does nothing, this test fails (the smoke test's
# mutation check).
#
# Uses only kubectl and jq, in TEST_NAMESPACE, with a deadline on every wait;
# no kubectl exec. Re-runnable in the same namespace (the smoke test runs it
# twice, then on the stand-in): every name carries the run's number, and what
# it made is deleted on exit. The classes it uses are the deploy's, named in
# the ConfigMap snapshot-fixture.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
# shellcheck source=scripts/functional-lib.sh
. "$(dirname "$0")/../../../scripts/functional-lib.sh"

fail() {
  echo "FAIL - $*" >&2
  exit 1
}
ok() { echo "ok   - $*"; }

fixture=$(kubectl -n "$NS" get configmap snapshot-fixture -o json) ||
  fail "no ConfigMap snapshot-fixture in $NS: smoke/deploy.sh did not run"
DRIVER=$(jq -r '.data.driver' <<<"$fixture")
SC=$(jq -r '.data.storageClass' <<<"$fixture")
CLASS=$(jq -r '.data.snapshotClass' <<<"$fixture")

RUN=$(date +%s)$RANDOM
PVC=fn-src-$RUN SNAP=fn-snap-$RUN NOCLASS=fn-noclass-$RUN MISSING=fn-missing-$RUN
VS=volumesnapshots.snapshot.storage.k8s.io
VSC=volumesnapshotcontents.snapshot.storage.k8s.io
teardown() {
  kubectl -n "$NS" delete "$VS" "$SNAP" "$NOCLASS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete persistentvolumeclaim "$PVC" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}
trap teardown EXIT

jq_is() { # <kind/name> <jq filter>: the object, read now, passes the filter
  kubectl -n "$NS" get "$1" -o json 2>/dev/null | jq -e "$2" >/dev/null 2>&1
}
explain() { # <kind/name>: what it says of itself, and its events, for a failure
  kubectl -n "$NS" get "$1" -o json 2>/dev/null | jq -c '{status}' >&2 || true
  kubectl -n "$NS" get events --field-selector "involvedObject.name=${1#*/}" \
    -o jsonpath='{range .items[*]}{.reason}: {.message}{"\n"}{end}' >&2 2>/dev/null || true
}

# The volume to snapshot.
kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: $PVC
spec:
  storageClassName: $SC
  accessModes: [ReadWriteOnce]
  resources:
    requests:
      storage: 1Mi
YAML
eventually "$TIMEOUT" jq_is "persistentvolumeclaim/$PVC" '.status.phase == "Bound"' || {
  explain "persistentvolumeclaim/$PVC"
  fail "the claim $PVC on $SC was not provisioned within ${TIMEOUT}s: the driver fixture does not work"
}
pv=$(kubectl -n "$NS" get persistentvolumeclaim "$PVC" -o jsonpath='{.spec.volumeName}')
handle=$(kubectl get persistentvolume "$pv" -o json | jq -r --arg d "$DRIVER" 'select(.spec.csi.driver == $d) | .spec.csi.volumeHandle')
[ -n "$handle" ] || fail "the volume $pv of $PVC is not one of $DRIVER"
ok "the claim $PVC is provisioned by the CSI driver $DRIVER (volume $handle)"

# The snapshot, and the control: a snapshot naming a class that does not exist.
kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshot
metadata:
  name: $SNAP
spec:
  volumeSnapshotClassName: $CLASS
  source:
    persistentVolumeClaimName: $PVC
---
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshot
metadata:
  name: $NOCLASS
spec:
  volumeSnapshotClassName: $MISSING
  source:
    persistentVolumeClaimName: $PVC
YAML

eventually "$TIMEOUT" jq_is "$VS/$SNAP" '.status.readyToUse == true' || {
  explain "$VS/$SNAP"
  fail "the VolumeSnapshot $SNAP of $PVC did not become ReadyToUse within ${TIMEOUT}s"
}
content=$(kubectl -n "$NS" get "$VS" "$SNAP" -o jsonpath='{.status.boundVolumeSnapshotContentName}')
uid=$(kubectl -n "$NS" get "$VS" "$SNAP" -o jsonpath='{.metadata.uid}')
[ -n "$content" ] || fail "$SNAP is ReadyToUse but bound to no VolumeSnapshotContent"
c=$(kubectl get "$VSC" "$content" -o json) || fail "$SNAP is bound to $content, which does not exist"
jq -e --arg ns "$NS" --arg snap "$SNAP" --arg uid "$uid" \
  '.spec.volumeSnapshotRef.namespace == $ns and .spec.volumeSnapshotRef.name == $snap and .spec.volumeSnapshotRef.uid == $uid' \
  <<<"$c" >/dev/null || fail "the content $content does not point back at $SNAP: $(jq -c '.spec.volumeSnapshotRef' <<<"$c")"
jq -e --arg d "$DRIVER" --arg h "$handle" '.spec.driver == $d and .spec.source.volumeHandle == $h and .spec.deletionPolicy == "Delete"' \
  <<<"$c" >/dev/null || fail "the content $content is not a dynamic snapshot of volume $handle on $DRIVER: $(jq -c '.spec' <<<"$c")"
snapshot_handle=$(jq -r '.status.snapshotHandle // ""' <<<"$c")
if [ -z "$snapshot_handle" ] || ! jq -e '.status.readyToUse == true' <<<"$c" >/dev/null; then
  fail "the content $content has no snapshot handle from the driver, or is not ReadyToUse: $(jq -c '.status' <<<"$c")"
fi
ok "the VolumeSnapshot $SNAP of $PVC is ReadyToUse: the snapshot controller created its content $content and bound them, and csi-snapshotter took the snapshot of volume $handle on the driver (snapshot handle $snapshot_handle)"

# Control: refused, with the reason in its status, and never ready.
eventually "$TIMEOUT" jq_is "$VS/$NOCLASS" '(.status.error.message // "") != ""' || {
  explain "$VS/$NOCLASS"
  fail "the snapshot controller did not report an error on $NOCLASS, which names the VolumeSnapshotClass $MISSING that does not exist, within ${TIMEOUT}s"
}
jq_is "$VS/$NOCLASS" '(.status.readyToUse // false) == false and (.status.boundVolumeSnapshotContentName // "") == ""' ||
  fail "$NOCLASS, which names a VolumeSnapshotClass that does not exist, is ready or has a content: $(kubectl -n "$NS" get "$VS" "$NOCLASS" -o json | jq -c '.status')"
stray=$(kubectl get "$VSC" -o json | jq -r --arg ns "$NS" --arg n "$NOCLASS" \
  '.items[] | select(.spec.volumeSnapshotRef.namespace == $ns and .spec.volumeSnapshotRef.name == $n) | .metadata.name')
[ -z "$stray" ] || fail "a VolumeSnapshotContent was made for $NOCLASS, which names a VolumeSnapshotClass that does not exist: $stray"
ok "control: $NOCLASS, which names a VolumeSnapshotClass that does not exist, is refused ($(kubectl -n "$NS" get "$VS" "$NOCLASS" -o jsonpath='{.status.error.message}' | cut -c1-120)), has no content and is not ReadyToUse"

# Deleted, the snapshot takes its content, and the driver's snapshot, with it.
kubectl -n "$NS" delete "$VS" "$SNAP" --wait=false >/dev/null
content_gone() { ! kubectl get "$VSC" "$content" >/dev/null 2>&1; }
eventually "$TIMEOUT" content_gone || {
  kubectl get "$VSC" "$content" -o json 2>/dev/null | jq -c '{finalizers: .metadata.finalizers, status}' >&2 || true
  fail "the content $content was not deleted within ${TIMEOUT}s of its snapshot $SNAP: the snapshot was not deleted on the driver"
}
ok "deleted, the snapshot $SNAP took its content $content with it (the snapshot on the driver deleted by csi-snapshotter)"
