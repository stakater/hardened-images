#!/usr/bin/env bash
# Deploy the SeaweedFS CSI driver's controller for the smoke test
# (scripts/smoke-test.sh), under restricted pod security, with no route to
# the internet.
#
# What can run restricted is the controller: it turns a CreateVolume call
# into a directory on a SeaweedFS filer. The node plugin and the mount
# service cannot (privileged, root, hostPath, /dev/fuse, Bidirectional mount
# propagation); the stack stacks/seaweedfs-rwx runs them.
#
# Two pods, both of the image under test:
#   filer       weed mini (the image's own weed): a one-process SeaweedFS
#               whose filer the controller talks to. A stand-in for
#               images/seaweedfs, which the stack uses.
#   controller  seaweedfs-csi-driver --components=controller, with upstream's
#               external provisioner and liveness probe (tools.env)
# Outside the namespace, all named after it and removed by smoke/cleanup.sh:
# a ClusterRole and binding for the provisioner, and a StorageClass whose
# provisioner is this run's driver name. No CSIDriver object: provisioning
# does not need one, and nothing is mounted.
# Passes when both pods are Ready (the controller's readiness is the liveness
# probe sidecar, which calls the driver's Probe over its socket).
set -euo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
PROVISIONER=${CSI_PROVISIONER_IMAGE:?CSI_PROVISIONER_IMAGE must be set (tools.env)}
PROBE=${CSI_LIVENESSPROBE_IMAGE:?CSI_LIVENESSPROBE_IMAGE must be set (tools.env)}
uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)
# The driver name and StorageClass: this run's own (the functional test
# derives the same names).
DRIVER="$NS.seaweedfs.csi"
CLASS="$NS"

for tool in kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done

pod_security=$(jq -cn --arg uid "$uid" '{ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)')
sc='{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}'

# What external-provisioner needs (its deploy/kubernetes/rbac.yaml, less
# snapshots, leader election and CSINode topology, which are off here).
jq -n --arg ns "$NS" --arg name "$NS-provisioner" --arg class "$CLASS" --arg driver "$DRIVER" '{ apiVersion: "v1", kind: "List", items: [
  { apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRole", metadata: { name: $name },
    rules: [
      { apiGroups: [""], resources: ["persistentvolumes"], verbs: ["get", "list", "watch", "create", "patch", "delete"] },
      { apiGroups: [""], resources: ["persistentvolumeclaims"], verbs: ["get", "list", "watch", "update"] },
      { apiGroups: ["storage.k8s.io"], resources: ["storageclasses"], verbs: ["get", "list", "watch"] },
      { apiGroups: [""], resources: ["events"], verbs: ["list", "watch", "create", "update", "patch"] },
      { apiGroups: ["storage.k8s.io"], resources: ["csinodes"], verbs: ["get", "list", "watch"] },
      { apiGroups: [""], resources: ["nodes"], verbs: ["get", "list", "watch"] },
      { apiGroups: ["storage.k8s.io"], resources: ["volumeattachments"], verbs: ["get", "list", "watch"] } ] },
  { apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRoleBinding", metadata: { name: $name },
    roleRef: { apiGroup: "rbac.authorization.k8s.io", kind: "ClusterRole", name: $name },
    subjects: [ { kind: "ServiceAccount", name: "seaweedfs-controller", namespace: $ns } ] },
  { apiVersion: "storage.k8s.io/v1", kind: "StorageClass", metadata: { name: $class },
    provisioner: $driver, reclaimPolicy: "Delete", volumeBindingMode: "Immediate" }
] }' | kubectl apply -f - >/dev/null

jq -n --arg image "$IMAGE" --arg prov "$PROVISIONER" --arg probe "$PROBE" --arg driver "$DRIVER" --arg ns "$NS" \
  --argjson pod "$pod_security" --argjson sc "$sc" --argjson init "$init_list" '{ apiVersion: "v1", kind: "List", items: [
  { apiVersion: "v1", kind: "ServiceAccount", metadata: { name: "seaweedfs-controller" } },
  { apiVersion: "v1", kind: "Service", metadata: { name: "filer" },
    spec: { selector: { "app.kubernetes.io/name": "seaweedfs-filer" },
      ports: [ { name: "http", port: 8888 }, { name: "grpc", port: 18888 } ] } },
  { apiVersion: "v1", kind: "Pod",
    metadata: { name: "filer", labels: { "app.kubernetes.io/name": "seaweedfs-filer", "stakater.com/no-internet": "true" } },
    spec: {
      restartPolicy: "Never", automountServiceAccountToken: false, securityContext: $pod, initContainers: $init,
      # weed reads its flags from the environment too: the service "filer"
      # would otherwise give it FILER_PORT=tcp://..., which it refuses as
      # -filer.port (seen 2026-12-14).
      enableServiceLinks: false,
      containers: [ {
        name: "weed", image: $image, imagePullPolicy: "IfNotPresent",
        command: [ "/usr/bin/weed" ], args: [ "mini", "-dir=/data" ],
        ports: [ { containerPort: 8888 }, { containerPort: 18888 } ],
        securityContext: $sc,
        readinessProbe: { tcpSocket: { port: 18888 }, periodSeconds: 3, failureThreshold: 60 },
        volumeMounts: [ { name: "data", mountPath: "/data" }, { name: "tmp", mountPath: "/tmp" } ] } ],
      volumes: [ { name: "data", emptyDir: {} }, { name: "tmp", emptyDir: {} } ] } },
  { apiVersion: "v1", kind: "Pod",
    metadata: { name: "controller", labels: { "app.kubernetes.io/name": "seaweedfs-csi-controller", "stakater.com/no-internet": "true" } },
    spec: {
      restartPolicy: "Never", serviceAccountName: "seaweedfs-controller", securityContext: $pod, initContainers: $init,
      containers: [
        { name: "csi-plugin", image: $image, imagePullPolicy: "IfNotPresent",
          args: [ "--components=controller", "--attacher=false", "--endpoint=unix:///csi/csi.sock",
                  "--filer=filer.\($ns).svc:8888", "--driverName=\($driver)" ],
          securityContext: $sc,
          readinessProbe: { httpGet: { path: "/healthz", port: 9808 }, periodSeconds: 3, failureThreshold: 60 },
          volumeMounts: [ { name: "socket", mountPath: "/csi" }, { name: "tmp", mountPath: "/tmp" } ] },
        { name: "csi-provisioner", image: $prov, imagePullPolicy: "IfNotPresent",
          args: [ "--csi-address=/csi/csi.sock", "--leader-election=false" ],
          securityContext: $sc, volumeMounts: [ { name: "socket", mountPath: "/csi" } ] },
        { name: "liveness-probe", image: $probe, imagePullPolicy: "IfNotPresent",
          args: [ "--csi-address=/csi/csi.sock", "--http-endpoint=:9808" ],
          ports: [ { containerPort: 9808 } ],
          securityContext: $sc, volumeMounts: [ { name: "socket", mountPath: "/csi" } ] } ],
      volumes: [ { name: "socket", emptyDir: {} }, { name: "tmp", emptyDir: {} } ] } }
] }' | kubectl -n "$NS" apply -f - >/dev/null

for pod in filer controller; do
  if ! kubectl -n "$NS" wait --for=condition=Ready "pod/$pod" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1; then
    echo "deploy: pod $pod is not Ready within $((TIMEOUT * 2))s" >&2
    kubectl -n "$NS" get pods -o wide >&2 || true
    kubectl -n "$NS" logs "$pod" --all-containers --tail=20 >&2 || true
    exit 1
  fi
done
echo "deploy: filer and controller are Ready (driver $DRIVER, StorageClass $CLASS)"
