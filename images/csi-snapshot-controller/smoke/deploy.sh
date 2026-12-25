#!/usr/bin/env bash
# Deploy the CSI snapshot machinery for the smoke test (scripts/smoke-test.sh),
# with the image under test as one of its two parts. Shared by the two
# external-snapshotter images (Jira SA-10615, SA-10616): csi-snapshotter's own
# smoke/deploy.sh runs this one.
#
# The snapshot controller and the csi-snapshotter sidecar only work together,
# beside a CSI driver. This makes, in TEST_NAMESPACE:
#   - a CSI driver pod: the CSI hostpath driver (CSI_HOSTPATH_IMAGE), which
#     keeps volumes as directories and snapshots as tarballs on an emptyDir,
#     under a driver name of this run's own; upstream's external-provisioner
#     (CSI_PROVISIONER_IMAGE), which provisions the volume to snapshot; and
#     the csi-snapshotter sidecar;
#   - the snapshot controller, where the cluster runs none (below);
#   - a StorageClass and a VolumeSnapshotClass for that driver, named
#     <namespace>-hostpath, and the ConfigMap snapshot-fixture that names
#     them for functional/test.sh;
#   - upstream's ClusterRoles and bindings, from the pinned upstream source
#     (deploy/kubernetes/), named <namespace>-<upstream's name>.
# The image under test (TEST_IMAGE) is the part named by CSI_SNAPSHOT_COMPONENT
# (default: TEST_NAME): csi-snapshot-controller or csi-snapshotter. The other
# is CSI_SNAPSHOT_CONTROLLER_IMAGE or CSI_SNAPSHOTTER_IMAGE: upstream's image,
# pinned by digest in the test-pins.env of the image under test, unless the
# caller sets ours (a stack, SA-10678).
#
# The snapshot CRDs come from the pinned upstream source (client/config/crd/),
# installed only where the cluster serves no snapshot.storage.k8s.io/v1: a
# served CRD is never touched (ADR-007 rev 6, rule 2). Where it is served
# (OpenShift), the cluster runs its own snapshot controller, so the
# csi-snapshotter test uses it, and the snapshot controller's test cannot run
# (its test.openshiftWaiver, SA-10679).
#
# Every pod runs under restricted pod security: non-root (TEST_RUN_AS_USER in
# group 0, or the cluster's UID), no capabilities, no privilege escalation, a
# read-only root filesystem, the default seccomp profile, no host path; and
# with no route to the internet (TEST_NO_INTERNET_INIT and the label
# stakater.com/no-internet). Upstream's example runs the driver and its
# sidecars privileged, for mounting on the node; this test never mounts a
# volume, so none of that is needed. smoke/cleanup.sh removes what this makes
# outside the namespace.
#
# Passes when every deployment is available, runs what it should, and has not
# restarted.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
SRC=${TEST_SOURCE:?TEST_SOURCE must point at the pinned upstream source}
COMPONENT=${CSI_SNAPSHOT_COMPONENT:-${TEST_NAME:-}}
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
# shellcheck source=scripts/functional-lib.sh
. "$ROOT/scripts/functional-lib.sh"

die() {
  echo "deploy: $*" >&2
  exit 1
}
for tool in kubectl jq cksum; do
  command -v "$tool" >/dev/null || die "$tool is required"
done
[ -d "$SRC/client/config/crd" ] && [ -d "$SRC/deploy/kubernetes" ] ||
  die "$SRC is not external-snapshotter's source: no client/config/crd or deploy/kubernetes"

# The two parts: the image under test, and its peer.
case "$COMPONENT" in
  csi-snapshot-controller)
    controller_image=$IMAGE
    snapshotter_image=${CSI_SNAPSHOTTER_IMAGE:?CSI_SNAPSHOTTER_IMAGE must be set (images/csi-snapshot-controller/test-pins.env)}
    peer=$snapshotter_image
    ;;
  csi-snapshotter)
    controller_image=${CSI_SNAPSHOT_CONTROLLER_IMAGE:?CSI_SNAPSHOT_CONTROLLER_IMAGE must be set (images/csi-snapshotter/test-pins.env)}
    snapshotter_image=$IMAGE
    peer=$controller_image
    ;;
  *) die "CSI_SNAPSHOT_COMPONENT must be csi-snapshot-controller or csi-snapshotter, got '$COMPONENT'" ;;
esac
hostpath_image=${CSI_HOSTPATH_IMAGE:?CSI_HOSTPATH_IMAGE must be set (tools.env)}
provisioner_image=${CSI_PROVISIONER_IMAGE:?CSI_PROVISIONER_IMAGE must be set (tools.env)}
# A pinned upstream peer must be the version our image is built from.
if [ -n "${TEST_PACKAGE_VERSION:-}" ]; then
  case "$peer" in *@*) case "$peer" in *":$TEST_PACKAGE_VERSION@"*) ;; *) die "the peer is $peer, not $TEST_PACKAGE_VERSION, the version of the image under test: bump it in its test-pins.env" ;; esac ;; esac
fi

# Names of this run's own: the driver name is what the VolumeSnapshotClass,
# the StorageClass and the sidecars match on, so another CSI driver on the
# cluster never sees this run's objects, nor this run theirs.
sum=$(printf '%s' "$NS" | cksum | cut -d' ' -f1)
DRIVER="hostpath-$sum.smoke.stakater.com"
CLASS="$NS-hostpath"

# The snapshot CRDs, where the cluster serves none.
missing=$(unserved snapshot.storage.k8s.io/v1 volumesnapshots volumesnapshotcontents volumesnapshotclasses) ||
  die "could not read which snapshot.storage.k8s.io/v1 resources the cluster serves"
if [ -z "$missing" ]; then
  [ "$COMPONENT" = csi-snapshotter ] ||
    die "the cluster already serves snapshot.storage.k8s.io/v1, so it has its own snapshot controller: a second one cannot be limited to the test namespace (test.openshiftWaiver, SA-10679)"
  run_controller=false
  echo "ok   - the cluster serves the snapshot CRDs and runs its own snapshot controller: used as they are, nothing installed or changed"
else
  [ "$(printf '%s\n' "$missing" | grep -c .)" = 3 ] ||
    die "the cluster serves only part of snapshot.storage.k8s.io/v1 (missing: $(printf '%s' "$missing" | paste -sd' ' -)): this test installs all of it or none"
  # The CRD files only: the directory also holds a kustomization.yaml, which
  # is not a Kubernetes object. Server-side: the CRDs are too large for the
  # last-applied annotation; without --force-conflicts, so a CRD someone else
  # manages is not taken over.
  crd_files=()
  for f in "$SRC"/client/config/crd/*snapshot.storage.k8s.io_*.yaml; do
    [ -f "$f" ] && crd_files+=(-f "$f")
  done
  [ "${#crd_files[@]}" = 12 ] ||
    die "expected the six snapshot and group snapshot CRD files in $SRC/client/config/crd, found $((${#crd_files[@]} / 2))"
  kubectl apply --server-side "${crd_files[@]}" >/dev/null ||
    die "could not install the snapshot CRDs from $SRC/client/config/crd"
  kubectl wait --for=condition=Established --timeout=60s \
    crd/volumesnapshots.snapshot.storage.k8s.io crd/volumesnapshotcontents.snapshot.storage.k8s.io \
    crd/volumesnapshotclasses.snapshot.storage.k8s.io >/dev/null || die "the snapshot CRDs did not become established"
  run_controller=true
  echo "ok   - snapshot CRDs installed from the pinned upstream source (client/config/crd), where the cluster served none"
fi

# Upstream's ClusterRoles for the snapshot controller, the sidecar and the
# provisioner, from the pinned source, renamed for this run and bound to this
# namespace's service accounts. Their leader-election Roles are left out:
# nothing here elects a leader.
rbac=$(for f in snapshot-controller/rbac-snapshot-controller.yaml csi-snapshotter/rbac-csi-snapshotter.yaml \
  csi-snapshotter/rbac-external-provisioner.yaml; do
  kubectl create --dry-run=client -o json -f "$SRC/deploy/kubernetes/$f" || exit 1
done) || die "could not read upstream's RBAC in $SRC/deploy/kubernetes"
rbac=$(jq -s --arg ns "$NS" --argjson ctl "$run_controller" '
  [ .[] | if .kind == "List" then .items[] else . end
    | select(.kind == "ClusterRole" or .kind == "ClusterRoleBinding")
    | (if .kind == "ClusterRole" then .metadata.name else .roleRef.name end) as $role
    | select($ctl or ($role | startswith("snapshot-controller") | not))
    | .metadata = { name: ($ns + "-" + .metadata.name) }
    | if .kind == "ClusterRoleBinding" then
        .subjects = [ { kind: "ServiceAccount", namespace: $ns,
          name: (if ($role | startswith("snapshot-controller")) then "snapshot-controller" else "csi-hostpath" end) } ]
        | .roleRef.name = ($ns + "-" + $role)
      else . end ]
  | { apiVersion: "v1", kind: "List", items: . }' <<<"$rbac")
want=4
[ "$run_controller" = false ] || want=6
[ "$(jq '.items | length' <<<"$rbac")" = "$want" ] ||
  die "upstream's RBAC in $SRC/deploy/kubernetes did not give the $want ClusterRoles and bindings expected: $(jq -r '[.items[].metadata.name] | join(" ")' <<<"$rbac")"
kubectl apply -f - <<<"$rbac" >/dev/null || die "could not apply upstream's RBAC"

# Pods: restricted, and no route to the internet from before their first start.
uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
deployment() { # <name> <service account> <containers JSON> [volumes JSON]
  jq -n --arg name "$1" --arg sa "$2" --argjson containers "$3" --argjson volumes "${4:-[]}" \
    --arg uid "$uid" --arg init "$init" '{
    apiVersion: "apps/v1", kind: "Deployment", metadata: { name: $name },
    spec: {
      replicas: 1, strategy: { type: "Recreate" },
      selector: { matchLabels: { "app.kubernetes.io/name": $name } },
      template: {
        metadata: { labels: { "app.kubernetes.io/name": $name, "stakater.com/no-internet": "true" } },
        spec: {
          serviceAccountName: $sa,
          securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
            + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
          initContainers: (if $init == "" then [] else [ $init | fromjson ] end),
          containers: [ $containers[] | . + { securityContext: {
            allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: [ "ALL" ] } } } ],
          volumes: $volumes
        } } } }'
}
csi_mount='{ "name": "socket-dir", "mountPath": "/csi" }'
driver_containers=$(jq -n --arg hp "$hostpath_image" --arg prov "$provisioner_image" --arg snap "$snapshotter_image" \
  --arg driver "$DRIVER" --argjson csi "$csi_mount" '[
  { name: "hostpath", image: $hp,
    args: [ "--drivername=" + $driver, "--endpoint=unix:///csi/csi.sock", "--nodeid=$(KUBE_NODE_NAME)",
      "--statedir=/csi-data-dir", "--enable-topology=false", "--v=4" ],
    env: [ { name: "KUBE_NODE_NAME", valueFrom: { fieldRef: { fieldPath: "spec.nodeName" } } } ],
    volumeMounts: [ $csi, { name: "csi-data-dir", mountPath: "/csi-data-dir" } ] },
  { name: "csi-provisioner", image: $prov, args: [ "--csi-address=/csi/csi.sock", "--v=4" ], volumeMounts: [ $csi ] },
  { name: "csi-snapshotter", image: $snap, args: [ "--csi-address=/csi/csi.sock", "--v=4" ], volumeMounts: [ $csi ] } ]')
{
  kubectl -n "$NS" create serviceaccount csi-hostpath --dry-run=client -o json
  [ "$run_controller" = false ] || kubectl -n "$NS" create serviceaccount snapshot-controller --dry-run=client -o json
  deployment csi-hostpath csi-hostpath "$driver_containers" '[ { "name": "socket-dir", "emptyDir": {} }, { "name": "csi-data-dir", "emptyDir": {} } ]'
  if [ "$run_controller" = true ]; then
    deployment snapshot-controller snapshot-controller "$(jq -n --arg img "$controller_image" '[ { name: "snapshot-controller", image: $img, args: [ "--v=4" ] } ]')"
  fi
  jq -n --arg class "$CLASS" --arg driver "$DRIVER" '{ apiVersion: "storage.k8s.io/v1", kind: "StorageClass",
    metadata: { name: $class }, provisioner: $driver, reclaimPolicy: "Delete", volumeBindingMode: "Immediate" }'
  jq -n --arg class "$CLASS" --arg driver "$DRIVER" '{ apiVersion: "snapshot.storage.k8s.io/v1", kind: "VolumeSnapshotClass",
    metadata: { name: $class }, driver: $driver, deletionPolicy: "Delete" }'
  jq -n --arg class "$CLASS" --arg driver "$DRIVER" '{ apiVersion: "v1", kind: "ConfigMap",
    metadata: { name: "snapshot-fixture" }, data: { driver: $driver, storageClass: $class, snapshotClass: $class } }'
} | jq -s '{ apiVersion: "v1", kind: "List", items: . }' | kubectl -n "$NS" apply -f - >/dev/null ||
  die "could not create the CSI driver, the snapshot controller or their classes"

deployments=csi-hostpath
[ "$run_controller" = false ] || deployments="$deployments snapshot-controller"
for d in $deployments; do
  kubectl -n "$NS" rollout status "deployment/$d" --timeout="$((TIMEOUT * 2))s" >/dev/null || {
    kubectl -n "$NS" get pods -l "app.kubernetes.io/name=$d" -o wide >&2 || true
    die "deployment $d did not become available"
  }
done
under_test=$(kubectl -n "$NS" get deployments -o json | jq -r --arg ref "$IMAGE" \
  '[.items[] | select([.spec.template.spec.containers[].image] | index($ref)) | .metadata.name] | join(" ")')
[ -n "$under_test" ] || die "no deployment runs the image under test ($IMAGE)"
echo "ok   - the CSI hostpath driver (driver $DRIVER), upstream's provisioner$([ "$run_controller" = true ] && echo ", the snapshot controller") and the csi-snapshotter sidecar are up; $under_test runs the image under test (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities${init:+, no route to the internet})"

# A part that cannot reach the driver or the API server exits and restarts:
# give it a moment to, then require none did.
sleep 10
restarts=$(kubectl -n "$NS" get pods -o json | jq -r '[.items[] | select(.metadata.deletionTimestamp == null)
  | .status.containerStatuses[]? | select(.restartCount > 0) | "\(.name) (\(.restartCount))"] | join(", ")')
[ -z "$restarts" ] || die "containers restarted: $restarts"
echo "ok   - no restarts"
