#!/usr/bin/env bash
# Deploy the NFS server provisioner for the smoke test (scripts/smoke-test.sh).
#
# One pod, with the arguments, environment, ports and rights of upstream's
# chart (charts/nfs-server-provisioner), under the security profile image.yaml
# declares (TEST_SECURITY_PROFILE): root and the capabilities it names, every
# other one dropped, no privilege escalation, a read-only root filesystem. So
# what the daemons write goes to volumes: /export (here an emptyDir; in a
# product, the persistent volume), /run, /var/lib/nfs and /tmp. An init
# container of the same image makes the directories they expect there.
# Passes when NFS, mountd and statd are registered with rpcbind and the pod has
# not restarted. What it does is the functional test's job.
# smoke/cleanup.sh removes what this makes outside the namespace.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
PROFILE=${TEST_SECURITY_PROFILE:?TEST_SECURITY_PROFILE must be set (test.securityProfile in image.yaml)}
NAME=nfs-provisioner-$NS

for tool in kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done

# The init container that waits for the no-internet policy runs as the test's
# UID, not as the profile's root.
jq -n --arg ns "$NS" --arg name "$NAME" --arg image "$IMAGE" --argjson profile "$PROFILE" \
  --argjson wait "${TEST_NO_INTERNET_INIT:-null}" --arg uid "${TEST_RUN_AS_USER:-1000680000}" '
  { runAsUser: $profile.runAsUser, runAsGroup: 0, allowPrivilegeEscalation: false, readOnlyRootFilesystem: true,
    capabilities: { drop: ["ALL"], add: $profile.capabilities } } as $security
  | [ { name: "export", mountPath: "/export" }, { name: "run", mountPath: "/run" },
      { name: "nfs-state", mountPath: "/var/lib/nfs" }, { name: "tmp", mountPath: "/tmp" } ] as $mounts
  # The provisioner refuses a Service that does not have every one of these.
  | [ [ "nfs", 2049 ], [ "mountd", 20048 ], [ "rpcbind", 111 ], [ "statd", 662 ], [ "nlockmgr", 32803 ], [ "rquotad", 875 ] ] as $ports
  | { apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "ServiceAccount", metadata: { name: "nfs-provisioner", namespace: $ns } },
    { apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRole", metadata: { name: $name }, rules: [
      { apiGroups: [""], resources: ["persistentvolumes"], verbs: ["get", "list", "watch", "create", "delete"] },
      { apiGroups: [""], resources: ["persistentvolumeclaims"], verbs: ["get", "list", "watch", "update"] },
      { apiGroups: ["storage.k8s.io"], resources: ["storageclasses"], verbs: ["get", "list", "watch"] },
      { apiGroups: [""], resources: ["events"], verbs: ["list", "watch", "create", "update", "patch"] },
      { apiGroups: [""], resources: ["services"], verbs: ["get"] },
      { apiGroups: [""], resources: ["endpoints"], verbs: ["get", "list", "watch", "create", "delete", "update", "patch"] } ] },
    { apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRoleBinding", metadata: { name: $name },
      roleRef: { apiGroup: "rbac.authorization.k8s.io", kind: "ClusterRole", name: $name },
      subjects: [ { kind: "ServiceAccount", name: "nfs-provisioner", namespace: $ns } ] },
    { apiVersion: "storage.k8s.io/v1", kind: "StorageClass", metadata: { name: $name },
      provisioner: ("stakater.com/" + $name), reclaimPolicy: "Delete", mountOptions: [ "vers=4.1" ] },
    { apiVersion: "v1", kind: "Service", metadata: { name: "nfs-provisioner", namespace: $ns },
      spec: { selector: { app: "nfs-provisioner" },
        ports: [ $ports[] | { name: .[0], port: .[1], protocol: "TCP" }, { name: (.[0] + "-udp"), port: .[1], protocol: "UDP" } ] } },
    { apiVersion: "v1", kind: "Pod",
      metadata: { name: "nfs-provisioner", namespace: $ns, labels: { app: "nfs-provisioner", "stakater.com/no-internet": "true" } },
      spec: {
        restartPolicy: "Never", serviceAccountName: "nfs-provisioner", terminationGracePeriodSeconds: 10,
        securityContext: { seccompProfile: { type: "RuntimeDefault" } },
        volumes: [ $mounts[] | { name, emptyDir: {} } ],
        initContainers: ((if $wait == null then [] else [ $wait
            | .securityContext += { runAsNonRoot: true } + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end) ] end)
          + [ { name: "directories", image: $image, imagePullPolicy: "IfNotPresent", securityContext: $security, volumeMounts: $mounts,
                command: [ "/bin/sh", "-c", "mkdir -p /run/dbus /run/rpcbind /var/lib/nfs/sm /var/lib/nfs/sm.bak" ] } ]),
        containers: [ {
          name: "nfs-provisioner", image: $image, imagePullPolicy: "IfNotPresent",
          args: [ ("-provisioner=stakater.com/" + $name), "-grace-period=0" ],
          env: [ { name: "POD_IP", valueFrom: { fieldRef: { fieldPath: "status.podIP" } } },
                 { name: "SERVICE_NAME", value: "nfs-provisioner" },
                 { name: "POD_NAMESPACE", valueFrom: { fieldRef: { fieldPath: "metadata.namespace" } } } ],
          ports: [ $ports[] | { containerPort: .[1] } ],
          readinessProbe: { tcpSocket: { port: 2049 }, periodSeconds: 2, failureThreshold: 60 },
          securityContext: $security, volumeMounts: $mounts
        } ]
      } }
  ] }' | kubectl apply -f - >/dev/null

if ! kubectl -n "$NS" wait --for=condition=Ready pod/nfs-provisioner --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1; then
  echo "deploy: the NFS server did not become ready" >&2
  kubectl -n "$NS" logs nfs-provisioner --all-containers --tail=30 >&2 || true
  kubectl -n "$NS" exec nfs-provisioner -c nfs-provisioner -- tail -n 30 /export/ganesha.log >&2 || true
  exit 1
fi
registered=$(kubectl -n "$NS" exec nfs-provisioner -c nfs-provisioner -- /usr/sbin/rpcinfo -p 127.0.0.1)
for service in portmapper nfs mountd status nlockmgr; do
  grep -qw "$service" <<<"$registered" || {
    echo "deploy: $service is not registered with rpcbind:" >&2
    printf '%s\n' "$registered" >&2
    exit 1
  }
done
restarts=$(kubectl -n "$NS" get pod nfs-provisioner -o jsonpath='{.status.containerStatuses[0].restartCount}')
[ "$restarts" = "0" ] || {
  echo "deploy: the pod restarted ($restarts)" >&2
  exit 1
}
echo "ok   - the NFS server is up: rpcbind, nfs, mountd, statd and the lock manager are registered, no restarts"
