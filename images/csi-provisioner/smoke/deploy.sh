#!/usr/bin/env bash
# Deploy csi-provisioner for the smoke test (scripts/smoke-test.sh).
#
# csi-provisioner serves nothing alone: it is the sidecar of a CSI driver's
# controller, and talks to the driver over a Unix socket. This runs it the
# way a CSI driver's controller deployment does, as the provisioner sidecar of
# the CSI hostpath driver (CSI_HOSTPATH_IMAGE in test-pins.env), in one pod, with
# the socket in a volume they share. The driver makes each volume a directory
# in its state directory (an emptyDir), so no privilege is needed: the driver
# is never asked to mount a volume, only to make and delete one. Its topology
# is turned off, as there is no node plugin to report it.
# The driver's name carries the namespace, so runs never answer each other's
# claims. Upstream's RBAC (deploy/kubernetes/rbac.yaml at the pinned tag):
# the ClusterRole, and the Role for its leader election lease, which is on as
# in upstream's example deployment.
# A Deployment (Recreate), so the mutation check can replace the provisioner.
# Restricted pod security, an arbitrary UID, read-only root filesystem, no
# capabilities, no route to the internet.
# Ready means the provisioner connected to the driver and probed it: it opens
# its HTTP endpoint only after that.
# smoke/cleanup.sh removes what this makes outside the namespace: the
# ClusterRole and its binding, and the two StorageClasses (the driver's, and
# one whose provisioner does not exist, for the functional test's control).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
DRIVER_IMAGE=${CSI_HOSTPATH_IMAGE:?CSI_HOSTPATH_IMAGE must be set (test-pins.env)}
TIMEOUT=${TEST_TIMEOUT:-90}
uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)
NAME=csi-provisioner-$NS
DRIVER=hostpath-$NS.csi.stakater.com
ABSENT=absent-$NS.csi.stakater.com

for tool in kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done
# A CSI driver's name is at most 63 characters.
[ "${#ABSENT}" -le 63 ] || {
  echo "deploy: the namespace name $NS is too long for a CSI driver name ($ABSENT)" >&2
  exit 1
}

jq -n --arg ns "$NS" --arg name "$NAME" --arg image "$IMAGE" --arg driverImage "$DRIVER_IMAGE" \
  --arg driver "$DRIVER" --arg absent "$ABSENT" --arg uid "$uid" --argjson init "$init_list" '
  { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } as $sc
  | { apiVersion: "v1", kind: "List", items: [
  { apiVersion: "v1", kind: "ServiceAccount", metadata: { name: "csi-provisioner", namespace: $ns } },
  { apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRole", metadata: { name: $name }, rules: [
    { apiGroups: [""], resources: ["persistentvolumes"], verbs: ["get", "list", "watch", "create", "patch", "delete"] },
    { apiGroups: [""], resources: ["persistentvolumeclaims"], verbs: ["get", "list", "watch", "update"] },
    { apiGroups: ["storage.k8s.io"], resources: ["storageclasses"], verbs: ["get", "list", "watch"] },
    { apiGroups: [""], resources: ["events"], verbs: ["list", "watch", "create", "update", "patch"] },
    { apiGroups: ["snapshot.storage.k8s.io"], resources: ["volumesnapshots"], verbs: ["get", "list", "watch", "update"] },
    { apiGroups: ["snapshot.storage.k8s.io"], resources: ["volumesnapshotcontents"], verbs: ["get", "list"] },
    { apiGroups: ["storage.k8s.io"], resources: ["csinodes"], verbs: ["get", "list", "watch"] },
    { apiGroups: [""], resources: ["nodes"], verbs: ["get", "list", "watch"] },
    { apiGroups: ["storage.k8s.io"], resources: ["volumeattachments"], verbs: ["get", "list", "watch"] } ] },
  { apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRoleBinding", metadata: { name: $name },
    roleRef: { apiGroup: "rbac.authorization.k8s.io", kind: "ClusterRole", name: $name },
    subjects: [ { kind: "ServiceAccount", name: "csi-provisioner", namespace: $ns } ] },
  { apiVersion: "rbac.authorization.k8s.io/v1", kind: "Role", metadata: { name: "csi-provisioner-leader-election", namespace: $ns }, rules: [
    { apiGroups: ["coordination.k8s.io"], resources: ["leases"], verbs: ["get", "watch", "list", "delete", "update", "create"] } ] },
  { apiVersion: "rbac.authorization.k8s.io/v1", kind: "RoleBinding", metadata: { name: "csi-provisioner-leader-election", namespace: $ns },
    roleRef: { apiGroup: "rbac.authorization.k8s.io", kind: "Role", name: "csi-provisioner-leader-election" },
    subjects: [ { kind: "ServiceAccount", name: "csi-provisioner", namespace: $ns } ] },
  { apiVersion: "storage.k8s.io/v1", kind: "StorageClass", metadata: { name: $name },
    provisioner: $driver, reclaimPolicy: "Delete", volumeBindingMode: "Immediate" },
  { apiVersion: "storage.k8s.io/v1", kind: "StorageClass", metadata: { name: ($name + "-absent") },
    provisioner: $absent, reclaimPolicy: "Delete", volumeBindingMode: "Immediate" },
  { apiVersion: "apps/v1", kind: "Deployment", metadata: { name: "csi-hostpath", namespace: $ns },
    spec: {
      replicas: 1, strategy: { type: "Recreate" },
      selector: { matchLabels: { "app.kubernetes.io/name": "csi-hostpath" } },
      template: {
        metadata: { labels: { "app.kubernetes.io/name": "csi-hostpath", "stakater.com/no-internet": "true" } },
        spec: {
          serviceAccountName: "csi-provisioner", terminationGracePeriodSeconds: 5,
          securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
            + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
          volumes: [ { name: "socket-dir", emptyDir: {} }, { name: "data", emptyDir: {} } ],
          initContainers: $init,
          containers: [
            { name: "hostpath", image: $driverImage, imagePullPolicy: "IfNotPresent",
              args: [ ("--drivername=" + $driver), "--endpoint=unix:///csi/csi.sock", "--nodeid=$(NODE_NAME)",
                      "--statedir=/csi-data-dir", "--enable-topology=false" ],
              env: [ { name: "NODE_NAME", valueFrom: { fieldRef: { fieldPath: "spec.nodeName" } } } ],
              volumeMounts: [ { name: "socket-dir", mountPath: "/csi" }, { name: "data", mountPath: "/csi-data-dir" } ],
              securityContext: $sc },
            { name: "csi-provisioner", image: $image, imagePullPolicy: "IfNotPresent",
              args: [ "--csi-address=/csi/csi.sock", "--leader-election", "--http-endpoint=:8080", "--v=2" ],
              ports: [ { name: "http", containerPort: 8080 } ],
              volumeMounts: [ { name: "socket-dir", mountPath: "/csi" } ],
              readinessProbe: { httpGet: { path: "/metrics", port: 8080 }, periodSeconds: 2, failureThreshold: 60 },
              securityContext: $sc }
          ]
        }
      }
    } }
] }' | kubectl apply -f - >/dev/null

if ! kubectl -n "$NS" rollout status deployment/csi-hostpath --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1; then
  echo "deploy: the CSI hostpath driver and csi-provisioner did not become ready within $((TIMEOUT * 2))s" >&2
  kubectl -n "$NS" describe pods -l app.kubernetes.io/name=csi-hostpath | tail -20 >&2 || true
  kubectl -n "$NS" logs deployment/csi-hostpath --all-containers --tail=20 >&2 || true
  exit 1
fi
restarts=$(kubectl -n "$NS" get pods -l app.kubernetes.io/name=csi-hostpath -o json |
  jq '[.items[] | select(.metadata.deletionTimestamp == null) | .status.containerStatuses[].restartCount] | add // 0')
[ "$restarts" = "0" ] || {
  echo "deploy: a container restarted ($restarts restarts)" >&2
  kubectl -n "$NS" logs deployment/csi-hostpath --all-containers --previous --tail=20 >&2 || true
  exit 1
}
echo "ok   - csi-provisioner is Ready beside the CSI hostpath driver $DRIVER, connected to it (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet)"
