#!/usr/bin/env bats
# Functional test for csi-provisioner (ADR-010). Run by scripts/smoke-test.sh,
# through functional/test.sh and scripts/bats.sh, after smoke/deploy.sh, in the
# same namespace: csi-provisioner as the provisioner sidecar of the CSI
# hostpath driver, whose StorageClass is csi-provisioner-<namespace>.
#
#   - a claim of the driver's StorageClass becomes Bound to a volume this
#     provisioner made through the driver: the PersistentVolume names the
#     driver, has the size and access mode the claim asked for, and its
#     volume is a directory in the driver's state directory; control: a claim
#     of a StorageClass whose provisioner does not exist stays Pending, with
#     no volume;
#   - deleting the claim deletes the PersistentVolume and the driver's
#     volume (reclaim policy Delete).
# Every object carries a suffix of its own, so the test can run again in the
# namespace.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=$(date +%s)$RANDOM
  export RUN CLASS=csi-provisioner-$NS DRIVER=hostpath-$NS.csi.stakater.com PVC=data-$RUN OTHER=other-$RUN
}

teardown_file() {
  kubectl -n "$NS" delete pvc "$PVC" "$OTHER" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

claim() { # <name> <storage class>
  jq -n --arg name "$1" --arg class "$2" '{ apiVersion: "v1", kind: "PersistentVolumeClaim", metadata: { name: $name },
    spec: { accessModes: [ "ReadWriteOnce" ], storageClassName: $class, resources: { requests: { storage: "64Mi" } } } }' |
    kubectl -n "$NS" apply -f -
}
phase() { kubectl -n "$NS" get pvc "$1" -o jsonpath='{.status.phase}'; }
bound() { [ "$(phase "$1")" = Bound ]; }
volume() { kubectl -n "$NS" get pvc "$1" -o jsonpath='{.spec.volumeName}'; }
no_volume() { [ -z "$(kubectl get persistentvolume "$1" --ignore-not-found -o name)" ]; }
# The driver's container, by the running pod of its deployment.
driver_pod() {
  kubectl -n "$NS" get pods -l app.kubernetes.io/name=csi-hostpath -o json |
    jq -r '[.items[] | select(.metadata.deletionTimestamp == null and .status.phase == "Running")][0].metadata.name // empty'
}
in_driver() { bounded 30 kubectl -n "$NS" exec "$(driver_pod)" -c hostpath -- "$@"; }

@test "a claim of the driver's class is Bound to a volume this provisioner made through the driver; control: a claim of a class whose provisioner does not exist stays Pending" {
  claim "$PVC" "$CLASS"
  claim "$OTHER" "$CLASS-absent"
  eventually "$TIMEOUT" bound "$PVC"
  pv=$(volume "$PVC")
  run kubectl get persistentvolume "$pv" -o json
  assert_success
  pvjson=$output
  run jq -r '[.metadata.annotations["pv.kubernetes.io/provisioned-by"], .spec.csi.driver, .spec.storageClassName,
    .spec.capacity.storage, (.spec.accessModes | join(",")), .spec.persistentVolumeReclaimPolicy] | join(" ")' <<<"$pvjson"
  assert_output "$DRIVER $DRIVER $CLASS 64Mi ReadWriteOnce Delete"
  handle=$(jq -r '.spec.csi.volumeHandle' <<<"$pvjson")
  [ -n "$handle" ]
  run in_driver ls -d "/csi-data-dir/$handle"
  assert_success
  run phase "$OTHER"
  assert_output Pending
  run volume "$OTHER"
  assert_output ""
}

@test "deleting the claim deletes its PersistentVolume, and the driver's volume" {
  pv=$(volume "$PVC")
  [ -n "$pv" ]
  handle=$(kubectl get persistentvolume "$pv" -o jsonpath='{.spec.csi.volumeHandle}')
  kubectl -n "$NS" delete pvc "$PVC" --timeout=60s
  eventually "$TIMEOUT" no_volume "$pv"
  run in_driver ls -d "/csi-data-dir/$handle"
  assert_failure
  assert_output --partial "No such file or directory"
}
