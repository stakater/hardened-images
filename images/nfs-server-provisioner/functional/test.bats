#!/usr/bin/env bats
# Functional test for the NFS server provisioner (ADR-010, story G.1). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh, after
# smoke/deploy.sh, in the same namespace.
#
#   - a claim of its StorageClass gets a volume of its own on this NFS server;
#     control: a claim of another provisioner's class does not;
#   - ReadWriteMany: two pods mount it at once, each reads what the other wrote;
#   - two pods that change one file in turn lose no change (the SeaweedFS spike
#     did: story W.1);
#   - a root client gives a file away and still changes its permissions and
#     times (what databases and installers do); control: another user may not;
#   - the data outlives the pods that wrote it;
#   - deleting the claim deletes the volume and its directory on the server.
# The kubelet mounts the volume, so the node needs an NFS client. Every object
# carries a suffix of its own, so the test can run again in the namespace.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90} CLIENT_IMAGE=${UBI_MINIMAL_IMAGE:?UBI_MINIMAL_IMAGE must be set (tools.env)}
  RUN=$(date +%s)$RANDOM
  export RUN CLASS=nfs-provisioner-$NS PVC=data-$RUN
}

teardown_file() {
  kubectl -n "$NS" delete pod "one-$RUN" "two-$RUN" "three-$RUN" "root-$RUN" --ignore-not-found --grace-period=1 --timeout=60s >/dev/null 2>&1 || true
  kubectl -n "$NS" delete pvc "$PVC" "other-$RUN" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

claim() { # <name> <storage class>
  jq -n --arg name "$1" --arg class "$2" '{ apiVersion: "v1", kind: "PersistentVolumeClaim", metadata: { name: $name },
    spec: { accessModes: [ "ReadWriteMany" ], storageClassName: $class, resources: { requests: { storage: "10Mi" } } } }' |
    kubectl -n "$NS" apply -f -
}
client() { # <pod name> [root]: a pod with the volume at /data, restricted or, with no capability either, root
  local uid=${TEST_RUN_AS_USER:-}
  [ "${2:-}" != root ] || uid=0
  jq -n --arg name "$1" --arg image "$CLIENT_IMAGE" --arg pvc "$PVC" --arg uid "$uid" '{
    apiVersion: "v1", kind: "Pod", metadata: { name: $name },
    spec: {
      restartPolicy: "Never", automountServiceAccountToken: false, terminationGracePeriodSeconds: 1,
      securityContext: ({ runAsNonRoot: ($uid != "0"), seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)),
      volumes: [ { name: "data", persistentVolumeClaim: { claimName: $pvc } } ],
      containers: [ { name: "client", image: $image, command: [ "sleep", "3600" ], volumeMounts: [ { name: "data", mountPath: "/data" } ],
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } } ]
    } }' | kubectl -n "$NS" apply -f -
}
ready() { kubectl -n "$NS" wait --for=condition=Ready "pod/$1" --timeout="$((TIMEOUT * 2))s" || { kubectl -n "$NS" describe pod "$1" | tail -12; return 1; }; }
in_pod() { kubectl -n "$NS" exec "$1" -- sh -c "$2"; }
phase() { kubectl -n "$NS" get pvc "$1" -o jsonpath='{.status.phase}'; }
bound() { [ "$(phase "$1")" = Bound ]; }
volume() { kubectl -n "$NS" get pvc "$PVC" -o jsonpath='{.spec.volumeName}'; }
no_volume() { [ -z "$(kubectl get persistentvolume "$1" --ignore-not-found -o name)" ]; }
# Change the counter in the shared file $2 times, one pod at a time: mkdir is
# the lock, because a directory can be made only once, whoever asks.
COUNT='i=0; while [ $i -lt 50 ]; do until mkdir /data/lock 2>/dev/null; do :; done
  n=$(cat /data/count); echo $((n + 1)) >/data/count; rmdir /data/lock; i=$((i + 1)); done'

@test "a claim gets a volume on this NFS server; control: a claim of another provisioner's class does not" {
  claim "$PVC" "$CLASS"
  claim "other-$RUN" "no-such-class-$RUN"
  eventually "$TIMEOUT" bound "$PVC"
  run kubectl get persistentvolume "$(volume)" -o jsonpath='{.spec.nfs.server}'
  assert_output "$(kubectl -n "$NS" get service nfs-provisioner -o jsonpath='{.spec.clusterIP}')"
  run phase "other-$RUN"
  assert_output Pending
}

@test "ReadWriteMany: two pods mount the volume at once, and each reads what the other wrote" {
  client "one-$RUN"
  client "two-$RUN"
  ready "one-$RUN"
  ready "two-$RUN"
  in_pod "one-$RUN" "echo from-one-$RUN >/data/one"
  run in_pod "two-$RUN" "cat /data/one"
  assert_output "from-one-$RUN"
  in_pod "two-$RUN" "echo from-two-$RUN >/data/two"
  run in_pod "one-$RUN" "cat /data/two"
  assert_output "from-two-$RUN"
}

@test "two pods that change one file a hundred times in turn lose no change" {
  in_pod "one-$RUN" "echo 0 >/data/count"
  in_pod "one-$RUN" "$COUNT" &
  first=$!
  in_pod "two-$RUN" "$COUNT"
  wait "$first"
  run in_pod "one-$RUN" "cat /data/count"
  assert_output 100
}

@test "a root client gives a file away and still sets its permissions and times; control: another user may not" {
  client "root-$RUN" root
  ready "root-$RUN"
  run in_pod "root-$RUN" "touch /data/given && chown 1234:1234 /data/given && chmod 640 /data/given && touch -d 2020-01-01 /data/given && stat -c '%u:%g %a %Y' /data/given"
  assert_output "1234:1234 640 1577836800"
  run in_pod "one-$RUN" "chmod 666 /data/given"
  assert_failure
  assert_output --partial "Operation not permitted"
  kubectl -n "$NS" delete pod "root-$RUN" --grace-period=1 --timeout=90s
}

@test "the data outlives the pods that wrote it: a third pod reads it after both are gone" {
  kubectl -n "$NS" delete pod "one-$RUN" "two-$RUN" --grace-period=1 --timeout=90s
  client "three-$RUN"
  ready "three-$RUN"
  run in_pod "three-$RUN" "cat /data/one /data/two"
  assert_output "from-one-$RUN
from-two-$RUN"
}

@test "deleting the claim deletes the volume, and its directory on the server" {
  pv=$(volume)
  run kubectl -n "$NS" exec nfs-provisioner -c nfs-provisioner -- ls "/export/$pv"
  assert_success
  kubectl -n "$NS" delete pod "three-$RUN" --grace-period=1 --timeout=90s
  kubectl -n "$NS" delete pvc "$PVC" --timeout=60s
  eventually "$TIMEOUT" no_volume "$pv"
  run kubectl -n "$NS" exec nfs-provisioner -c nfs-provisioner -- ls "/export/$pv"
  assert_failure
  assert_output --partial "No such file or directory"
}
