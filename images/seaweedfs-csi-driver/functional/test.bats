#!/usr/bin/env bats
# Functional test for the SeaweedFS CSI driver (ADR-010). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh, once
# smoke/deploy.sh has the controller (with upstream's external provisioner)
# and a SeaweedFS filer (weed mini, from this image) Ready.
#
# Proves the controller's jobs, which run under restricted pod security: a
# ReadWriteMany claim on the driver's StorageClass is provisioned as a
# directory on the filer, with the capacity asked for, and deleting the claim
# deletes the volume and its directory.
# Control: a claim naming a StorageClass nobody serves stays Pending, and the
# driver makes nothing for it.
# Mounting (the node plugin and the mount service, privileged) is tested by
# the stack stacks/seaweedfs-rwx.
# Each run uses its own claim names, so a second run on the same pods passes.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export CLASS=$NS RUN="fn-$(date +%s)-$RANDOM"
  export TIMEOUT=${TEST_TIMEOUT:-90}
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
}

# claim <name> <storage class> <size>: a ReadWriteMany claim
claim() {
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: $1
spec:
  accessModes: [ReadWriteMany]
  storageClassName: $2
  resources:
    requests:
      storage: $3
YAML
}

# filer_has <path>: 0 if the filer has a directory at <path>. Asked from the
# filer's own pod, with UBI's curl.
filer_has() {
  kubectl -n "$NS" exec filer -- curl -sf -o /dev/null -H 'Accept: application/json' "http://localhost:8888$1/"
}

@test "control: a claim naming a StorageClass nobody serves stays Pending" {
  claim "$RUN-other" "$NS-no-such-class" 64Mi
  sleep 15
  run kubectl -n "$NS" get pvc "$RUN-other" -o jsonpath='{.status.phase}'
  assert_output Pending
  run kubectl -n "$NS" get pvc "$RUN-other" -o jsonpath='{.spec.volumeName}'
  assert_output ''
  kubectl -n "$NS" delete pvc "$RUN-other" --wait=false >/dev/null
}

@test "a ReadWriteMany claim is provisioned as a directory on the filer, with its capacity" {
  claim "$RUN-rwx" "$CLASS" 64Mi
  run kubectl -n "$NS" wait --for=jsonpath='{.status.phase}'=Bound "pvc/$RUN-rwx" --timeout="${TIMEOUT}s"
  assert_success
  pv=$(kubectl -n "$NS" get pvc "$RUN-rwx" -o jsonpath='{.spec.volumeName}')
  run kubectl get pv "$pv" -o jsonpath='{.spec.csi.driver} {.spec.accessModes[0]} {.spec.capacity.storage} {.spec.csi.volumeHandle}'
  assert_output "$NS.seaweedfs.csi ReadWriteMany 64Mi /buckets/$pv"
  run filer_has "/buckets/$pv"
  assert_success
}

@test "deleting the claim deletes its volume and its directory" {
  pv=$(kubectl -n "$NS" get pvc "$RUN-rwx" -o jsonpath='{.spec.volumeName}')
  [ -n "$pv" ] || fail "no volume for claim $RUN-rwx"
  kubectl -n "$NS" delete pvc "$RUN-rwx" --wait=true --timeout="${TIMEOUT}s" >/dev/null
  run kubectl wait --for=delete "pv/$pv" --timeout="${TIMEOUT}s"
  assert_success
  run filer_has "/buckets/$pv"
  assert_failure
}
