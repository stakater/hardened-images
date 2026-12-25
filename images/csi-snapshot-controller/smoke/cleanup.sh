#!/usr/bin/env bash
# Remove what smoke/deploy.sh and functional/test.sh made outside the test
# namespace (scripts/smoke-test.sh runs this last; the namespace it deletes
# itself). Shared by the two external-snapshotter images.
#
# Snapshots and volumes first, while the driver pod still runs: a
# VolumeSnapshotContent and a PersistentVolume are cluster-scoped, and the
# finalizers on them, and on the snapshots and claims in the namespace, are
# released only by the parts that run beside the driver. After the mutation
# check one of those parts is the do-nothing stand-in, which releases
# nothing: what is still held after a wait gets its finalizers removed. It
# all belongs to this run: the driver is this run's own (a name of its own,
# volumes and snapshots on an emptyDir), so nothing outside it is lost.
# Then, by name, only what this run created (delete_run_objects, ADR-007 rev
# 6 rule 1): the ClusterRoles, their bindings, the StorageClass, the
# VolumeSnapshotClass, and the snapshot CRDs where this run installed them.
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/../../../scripts/lib.sh"

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
WAIT=${CSI_CLEANUP_WAIT:-60}

gone() { # <seconds> <command printing what is left>: until it prints nothing
  local deadline=$(($(date +%s) + $1))
  shift
  while [ -n "$("$@" 2>/dev/null)" ] && [ "$(date +%s)" -lt "$deadline" ]; do sleep 3; done
}
unhold() { # [-n <namespace>] <kubectl names...>: remove the finalizers of what is still there
  local ns=() obj
  if [ "${1:-}" = -n ]; then
    ns=(-n "$2")
    shift 2
  fi
  for obj in "$@"; do
    kubectl ${ns[@]+"${ns[@]}"} patch "$obj" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
  done
}
served() { kubectl get --raw /apis/snapshot.storage.k8s.io/v1 >/dev/null 2>&1; }
snapshots() { kubectl -n "$NS" get volumesnapshots.snapshot.storage.k8s.io -o name; }
contents() { # the contents of this namespace's snapshots
  kubectl get volumesnapshotcontents.snapshot.storage.k8s.io -o json |
    jq -r --arg ns "$NS" '.items[] | select(.spec.volumeSnapshotRef.namespace == $ns) | "volumesnapshotcontent.snapshot.storage.k8s.io/" + .metadata.name'
}
claims() { kubectl -n "$NS" get persistentvolumeclaims -o name; }
volumes() { # the volumes of this namespace's claims
  kubectl get persistentvolumes -o json |
    jq -r --arg ns "$NS" '.items[] | select(.spec.claimRef.namespace == $ns) | "persistentvolume/" + .metadata.name'
}

if served; then
  kubectl -n "$NS" delete volumesnapshots.snapshot.storage.k8s.io --all --wait=false >/dev/null 2>&1 || true
  gone "$WAIT" snapshots
  for c in $(contents); do kubectl delete "$c" --wait=false >/dev/null 2>&1 || true; done
  gone 20 contents
  # shellcheck disable=SC2046 # kubectl names: no spaces
  unhold $(contents)
  # shellcheck disable=SC2046
  unhold -n "$NS" $(snapshots)
fi
kubectl -n "$NS" delete persistentvolumeclaims --all --wait=false >/dev/null 2>&1 || true
gone "$WAIT" claims
# shellcheck disable=SC2046
unhold -n "$NS" $(claims)
# Reclaim policy Delete: the provisioner deletes each volume once its claim is gone.
gone "$WAIT" volumes
for v in $(volumes); do kubectl delete "$v" --wait=false >/dev/null 2>&1 || true; done
# shellcheck disable=SC2046
unhold $(volumes)

delete_run_objects volumesnapshotclasses.snapshot.storage.k8s.io,storageclasses.storage.k8s.io,clusterrolebindings,clusterroles "/$NS-"
delete_run_objects customresourcedefinitions '\.snapshot\.storage\.k8s\.io$|\.groupsnapshot\.storage\.k8s\.io$'
