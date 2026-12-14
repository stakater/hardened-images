#!/usr/bin/env bash
# ReadWriteMany volumes on SeaweedFS (story W.1, spike SA-10303), end to end
# (scripts/stack-test.sh, on two kind nodes: kind.yaml): our seaweedfs stores
# the data, our seaweedfs-csi-driver provisions volumes on it and mounts them
# into pods with FUSE (weed mount, built into the driver's image).
#
# The driver is installed from upstream's own chart at the pinned commit
# (deploy/helm in TEST_SOURCE_SEAWEEDFS_CSI_DRIVER), with our image and the
# CSI sidecars of tools.env. Its node plugin and mount service are privileged
# (FUSE, mount propagation), so they run in their own namespace, labelled
# privileged; nothing else is. The workload pods run under restricted pod
# security.
#
# Proven, each with "ok":
#   - control: a claim naming another StorageClass stays Pending;
#   - a ReadWriteMany claim binds;
#   - a pod on one node writes, a pod on the other node reads the same bytes;
#   - appends at once from both pods, each to its own file in the volume:
#     both pods see every line;
#   - a restarted workload pod, and a restarted SeaweedFS, keep the data;
# Recorded, not assumed ("note"): appends at once from both pods to ONE file,
# and flock and fcntl locks between the two pods, on both classes (the
# default, and dlm: "true", SeaweedFS's distributed lock manager),
# the per-volume quota, and a rough dd throughput against an emptyDir
# (indicative only: kind on one machine).
# The do-nothing stand-in: with STACK_MUTANT=1 the driver's image is replaced
# by UBI minimal, and this test must fail (run by hand; the stack runner has
# no mutation step).
#
# Every cluster-scoped object it makes (CSIDriver, StorageClass, ClusterRoles
# and bindings, PersistentVolumes) is deleted at the end, pass or fail.
set -euo pipefail

SW=${TEST_IMAGE_SEAWEEDFS:?} CSI=${TEST_IMAGE_SEAWEEDFS_CSI_DRIVER:?}
SRC=${TEST_SOURCE_SEAWEEDFS_CSI_DRIVER:?} TIMEOUT=${TEST_TIMEOUT:-90}
: "${CSI_PROVISIONER_IMAGE:?}" "${CSI_RESIZER_IMAGE:?}" "${CSI_NODE_DRIVER_REGISTRAR_IMAGE:?}" "${CSI_LIVENESSPROBE_IMAGE:?}"
: "${UBI_IMAGE:?}" "${UBI_MINIMAL_IMAGE:?}"
# A workload image with bash, dd, sha256sum, flock and python3 (for fcntl).
APP=$UBI_IMAGE
[ -z "${STACK_MUTANT:-}" ] || CSI=$UBI_MINIMAL_IMAGE
STORE_NS=stack-seaweedfs CSI_NS=stack-seaweedfs-csi NS=stack-rwx
DRIVER=seaweedfs-csi-driver CLASS=seaweedfs-rwx RELEASE=seaweedfs-csi
FILER="seaweedfs.$STORE_NS.svc.cluster.local"
WORK=$(mktemp -d)

fail() {
  echo "FAIL - $1" >&2
  {
    kubectl get pods -A -o wide | grep -E "stack-|NAMESPACE" || true
    kubectl get pvc -n "$NS" || true
    for ns in "$CSI_NS" "$STORE_NS" "$NS"; do
      echo "--- events in $ns"
      kubectl -n "$ns" get events --sort-by=.lastTimestamp | tail -n 10 || true
    done
    for p in $(kubectl -n "$CSI_NS" get pods -o name 2>/dev/null); do
      echo "--- $p"
      kubectl -n "$CSI_NS" logs "$p" --all-containers --tail=15 | cut -c1-300 || true
    done
  } >&2 2>&1
  exit 1
}
ok() { echo "ok   - $*"; }
note() { echo "note - $*"; }

# The chart, rendered with our images, as JSON. The mount service is the same
# image as the driver, with command /seaweedfs-mount (one image in place of
# upstream's two, image.yaml); it and the node plugin run as root. Node plugin and mount service tolerate the
# control-plane taint, so both nodes can mount.
render() {
  command -v helm >/dev/null || fail "helm is required"
  local repo=${CSI%:*} tag=${CSI##*:}
  case "$CSI" in *@sha256:*) repo=${CSI%@*} tag=x ;; esac
  helm template "$RELEASE" "$SRC/deploy/helm/seaweedfs-csi-driver" --namespace "$CSI_NS" \
    --set seaweedfsFiler="$FILER:8888" --set driverName="$DRIVER" --set storageClassName="$CLASS" \
    --set seaweedfsCsiPlugin.image="$repo" --set seaweedfsCsiPlugin.tag="$tag" \
    --set mountService.image="$repo" --set mountService.tag="$tag" \
    --set csiProvisioner.image="$CSI_PROVISIONER_IMAGE" --set csiResizer.image="$CSI_RESIZER_IMAGE" \
    --set csiNodeDriverRegistrar.image="$CSI_NODE_DRIVER_REGISTRAR_IMAGE" \
    --set csiLivenessProbe.image="$CSI_LIVENESSPROBE_IMAGE" \
    --set csiAttacher.enabled=false --set imagePullPolicy=IfNotPresent \
    --set 'node.tolerations[0].operator=Exists' --set 'mountService.tolerations[0].operator=Exists' >"$WORK/chart.yaml" ||
    fail "helm template of upstream's chart failed"
  kubectl create --dry-run=client -o json -f "$WORK/chart.yaml" | jq --arg csi "$CSI" '
    if .kind == "List" then .items else [.] end | map(
      # Our image runs as 1001 (image.yaml); the node plugin and the mount
      # service need root (hostPath sockets, mounts). The Alpine images of
      # upstream are root by default, so the chart does not set it.
      if .kind == "DaemonSet" then
        .spec.template.spec.containers |= map(
          if .name == "seaweedfs-mount" then .command = ["/seaweedfs-mount"] else . end
          | if .name == "seaweedfs-mount" or .name == "csi-seaweedfs-plugin" then .securityContext.runAsUser = 0 else . end)
      else . end
      # With a digest (the stand-in) the chart cannot split repository and tag.
      | if (.spec.template.spec.containers? // null) != null then
          .spec.template.spec.containers |= map(if (.image | startswith("\($csi | split("@")[0] | split(":")[0])")) then .image = $csi else . end)
        else . end)
    | { apiVersion: "v1", kind: "List", items: . }' >"$WORK/chart.json" || fail "could not post-process the chart"
}

cleanup() {
  set +e
  kubectl delete namespace "$NS" --wait=true --timeout=120s >/dev/null 2>&1
  # Volumes of the claims, with the driver still running to delete them.
  for pv in $(kubectl get pv -o json 2>/dev/null | jq -r --arg ns "$NS" '.items[] | select(.spec.claimRef.namespace == $ns) | .metadata.name'); do
    kubectl delete pv "$pv" --wait=true --timeout=60s >/dev/null 2>&1 ||
      kubectl patch pv "$pv" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1
  done
  kubectl delete storageclass "$CLASS-dlm" --ignore-not-found >/dev/null 2>&1
  [ -f "$WORK/chart.json" ] && kubectl delete -f "$WORK/chart.json" --ignore-not-found --wait=false >/dev/null 2>&1
  # SeaweedFS's own volume (the default class) goes with its namespace.
  kubectl delete namespace "$CSI_NS" "$STORE_NS" --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1
  rm -rf "$WORK"
}
trap cleanup EXIT

# ---- SeaweedFS: our image, one process (weed mini), its data on a volume of
# the cluster's default class, so a restart keeps it. Its address is a
# headless service's name, so it survives the pod's restart.
kubectl create namespace "$STORE_NS" >/dev/null
kubectl label namespace "$STORE_NS" pod-security.kubernetes.io/enforce=restricted >/dev/null
kubectl -n "$STORE_NS" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Service
metadata:
  name: seaweedfs
spec:
  clusterIP: None
  publishNotReadyAddresses: true
  selector: {app: seaweedfs}
  ports:
    - {name: master, port: 9333}
    - {name: master-grpc, port: 19333}
    - {name: volume, port: 8080}
    - {name: volume-grpc, port: 18080}
    - {name: filer, port: 8888}
    - {name: filer-grpc, port: 18888}
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: data
spec:
  accessModes: [ReadWriteOnce]
  resources: {requests: {storage: 2Gi}}
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: seaweedfs
spec:
  replicas: 1
  strategy: {type: Recreate}
  selector: {matchLabels: {app: seaweedfs}}
  template:
    metadata: {labels: {app: seaweedfs}}
    spec:
      securityContext: {runAsNonRoot: true, runAsUser: 1000680000, runAsGroup: 0, fsGroup: 0, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: weed
          image: $SW
          imagePullPolicy: IfNotPresent
          args: [mini, -dir=/data, -ip=$FILER, -s3=false]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          readinessProbe: {tcpSocket: {port: 18888}, periodSeconds: 3, failureThreshold: 60}
          volumeMounts: [{name: data, mountPath: /data}, {name: tmp, mountPath: /tmp}]
      volumes:
        - {name: data, persistentVolumeClaim: {claimName: data}}
        - {name: tmp, emptyDir: {}}
YAML
kubectl -n "$STORE_NS" rollout status deployment/seaweedfs --timeout="$((TIMEOUT * 3))s" >/dev/null ||
  fail "our SeaweedFS did not become Ready"
ok "our seaweedfs runs (weed mini, restricted pod security, data on a volume)"

# ---- The CSI driver, from upstream's chart.
kubectl create namespace "$CSI_NS" >/dev/null
kubectl label namespace "$CSI_NS" pod-security.kubernetes.io/enforce=privileged >/dev/null
render
kubectl apply -f "$WORK/chart.json" >/dev/null || fail "could not apply upstream's chart"
for w in "deployment/$RELEASE-controller" "daemonset/$RELEASE-node"; do
  kubectl -n "$CSI_NS" rollout status "$w" --timeout="$((TIMEOUT * 3))s" >/dev/null || fail "$w of our CSI driver did not become Ready"
done
# The mount service's DaemonSet updates OnDelete, which rollout status refuses.
kubectl -n "$CSI_NS" wait --for=jsonpath='{.status.numberReady}'="$(kubectl get nodes --no-headers | wc -l | tr -d ' ')" \
  "daemonset/$RELEASE-mount" --timeout="$((TIMEOUT * 3))s" >/dev/null || fail "the mount service of our CSI driver did not become Ready"
nodes=$(kubectl get nodes -o jsonpath='{.items[*].metadata.name}')
read -r NODE_A NODE_B _ <<<"$nodes $nodes"
[ "$NODE_A" != "$NODE_B" ] || fail "the stack needs two nodes (kind.yaml), the cluster has: $nodes"
deadline=$(($(date +%s) + TIMEOUT * 2))
until [ "$(kubectl get csinode -o json | jq --arg d "$DRIVER" '[.items[] | select(any(.spec.drivers[]?; .name == $d))] | length')" -ge 2 ]; do
  [ "$(date +%s)" -lt "$deadline" ] || fail "the node plugin did not register with the kubelet on both nodes"
  sleep 3
done
ok "our CSI driver runs from upstream's chart: controller, node plugin and mount service on both nodes ($NODE_A, $NODE_B)"

# ---- Workloads, restricted.
kubectl create namespace "$NS" >/dev/null
kubectl label namespace "$NS" pod-security.kubernetes.io/enforce=restricted >/dev/null
claim() { # <name> <class> <size>
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: $1}
spec:
  accessModes: [ReadWriteMany]
  storageClassName: $2
  resources: {requests: {storage: $3}}
YAML
}
app_pod() { # <name> <node> <claim> [<claim at /dlm>]: a pod on that node, the claim at /shared, an emptyDir at /scratch
  local dlm_mount='' dlm_vol=''
  if [ -n "${4:-}" ]; then
    dlm_mount=", {name: dlm, mountPath: /dlm}"
    dlm_vol="    - {name: dlm, persistentVolumeClaim: {claimName: $4}}"
  fi
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $1}
spec:
  nodeName: $2
  tolerations: [{operator: Exists}]
  securityContext: {runAsNonRoot: true, runAsUser: 1000680000, runAsGroup: 1000680000, fsGroup: 1000680000, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: app
      image: $APP
      command: [sleep, "3600"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
      volumeMounts: [{name: shared, mountPath: /shared}, {name: scratch, mountPath: /scratch}$dlm_mount]
  volumes:
    - {name: shared, persistentVolumeClaim: {claimName: $3}}
    - {name: scratch, emptyDir: {}}
$dlm_vol
YAML
  kubectl -n "$NS" wait --for=condition=Ready "pod/$1" --timeout="$((TIMEOUT * 2))s" >/dev/null ||
    fail "pod $1 on $2 did not start with claim $3 mounted"
}
in_() { local p=$1; shift; kubectl -n "$NS" exec "$p" -- bash -c "$*"; }

# A second class of the same driver with SeaweedFS's distributed lock manager
# on (weed mount -dlm; a StorageClass parameter of the driver). Off by
# default: without it, concurrent writers on different mounts are not
# coordinated (SeaweedFS wiki, FUSE-Mount and Distributed-POSIX-Locks).
kubectl apply -f - >/dev/null <<YAML
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata: {name: $CLASS-dlm}
provisioner: $DRIVER
reclaimPolicy: Delete
volumeBindingMode: Immediate
parameters: {dlm: "true"}
YAML

claim other other-class 64Mi
claim shared "$CLASS" 1Gi
claim shared-dlm "$CLASS-dlm" 1Gi
for c in shared shared-dlm; do
  kubectl -n "$NS" wait --for=jsonpath='{.status.phase}'=Bound "pvc/$c" --timeout="$((TIMEOUT * 2))s" >/dev/null ||
    fail "the ReadWriteMany claim $c did not bind"
done
ok "ReadWriteMany claims on our StorageClasses bind ($CLASS, $CLASS-dlm)"
[ "$(kubectl -n "$NS" get pvc other -o jsonpath='{.status.phase}')" = Pending ] ||
  fail "control: the claim on another StorageClass is not Pending"
ok "control: a claim naming another StorageClass stays Pending"

app_pod writer "$NODE_A" shared shared-dlm
app_pod reader "$NODE_B" shared shared-dlm
ok "two pods on different nodes ($NODE_A, $NODE_B) mount the same volumes"

in_ writer 'dd if=/dev/urandom of=/shared/blob bs=1M count=16 status=none && sync'
want=$(in_ writer 'sha256sum </shared/blob' | cut -d' ' -f1)
got=$(in_ reader 'sha256sum </shared/blob' | cut -d' ' -f1)
[ -n "$want" ] && [ "$want" = "$got" ] || fail "the reader on $NODE_B reads $got, the writer wrote $want"
ok "16 MiB written on $NODE_A read back on $NODE_B, byte for byte (sha256 ${want:0:12}...)"

# appends <dir>: lines appended at once from both nodes, each one write(2)
# with O_APPEND; prints "<kept from A> <kept from B> <lines>".
N=300
appends() {
  in_ writer ": >$1/log"
  in_ writer "for i in \$(seq $N); do echo A-\$i >>$1/log; done" &
  local a=$!
  in_ reader "for i in \$(seq $N); do echo B-\$i >>$1/log; done" &
  local b=$!
  wait "$a" "$b" || fail "an append loop on $1 failed"
  sleep 2
  # shellcheck disable=SC2016 # expanded in the pod
  in_ reader 'echo $(grep -c "^A-[0-9]*$" '"$1"'/log) $(grep -c "^B-[0-9]*$" '"$1"'/log) $(wc -l <'"$1"'/log)'
}
# Concurrent appends to ONE file from two nodes are recorded, not asserted:
# the spike found lines lost on both classes (planning doc w1, "Results").
read -r ca cb total <<<"$(appends /shared)"
note "appends to one file at once from both nodes, default class: kept $ca of $N from $NODE_A, $cb of $N from $NODE_B, $total lines"
read -r ca cb total <<<"$(appends /dlm)"
note "appends to one file at once from both nodes, with -dlm: kept $ca of $N from $NODE_A, $cb of $N from $NODE_B, $total lines"
# The weed mount processes, to show whether -dlm is in effect: how many run,
# and how many of them have -dlm on their command line.
for p in $(kubectl -n "$CSI_NS" get pods -l "app=$RELEASE-mount" -o name); do
  # shellcheck disable=SC2016 # expanded in the pod
  procs=$(kubectl -n "$CSI_NS" exec "${p#pod/}" -- sh -c 'for c in /proc/[0-9]*/cmdline; do tr "\0" " " <"$c"; echo; done' 2>/dev/null |
    grep -E '(^|/)weed .*mount' || true)
  note "weed mount processes on ${p#pod/}: $(printf '%s' "$procs" | grep -c . || true), with -dlm: $(printf '%s' "$procs" | grep -c -- '-dlm' || true)"
done
# What a shared volume is mostly used for: each pod appends to its own file
# in the same directory, at once, and both see all of it.
in_ writer "for i in \$(seq $N); do echo A-\$i >>/shared/own-a; done" &
a=$!
in_ reader "for i in \$(seq $N); do echo B-\$i >>/shared/own-b; done" &
b=$!
wait "$a" "$b" || fail "an append loop to its own file failed"
sleep 2
for p in writer reader; do
  # shellcheck disable=SC2016 # expanded in the pod
  got=$(in_ "$p" 'echo $(grep -c "^A-[0-9]*$" /shared/own-a) $(grep -c "^B-[0-9]*$" /shared/own-b)')
  [ "$got" = "$N $N" ] || fail "pod $p sees $got lines in own-a and own-b, expected $N $N"
done
ok "appends at once from both nodes, each pod to its own file in the volume: both pods see all $N + $N lines"

# Locks: record what happens, do not assume.
fcntl='import fcntl,sys,time
f=open(sys.argv[2],"a")
if sys.argv[1]=="hold":
  fcntl.lockf(f,fcntl.LOCK_EX); time.sleep(20)
else:
  try: fcntl.lockf(f,fcntl.LOCK_EX|fcntl.LOCK_NB); print("taken")
  except OSError as e: print("refused, errno", e.errno)'
locks() { # <dir> <label>
  local holder
  in_ writer "flock -x $1/lockfile -c 'sleep 20'" &
  holder=$!
  sleep 4
  if in_ reader "flock -n -x $1/lockfile -c true"; then
    note "flock, $2: held on $NODE_A, tried on $NODE_B: taken (the lock is not seen across nodes)"
  else
    note "flock, $2: held on $NODE_A, tried on $NODE_B: refused (the lock is seen across nodes)"
  fi
  if in_ writer "flock -n -x $1/lockfile -c true"; then
    note "flock, $2: held, tried again on the same node: taken"
  else
    note "flock, $2: held, tried again on the same node: refused"
  fi
  wait "$holder" || true
  in_ writer "python3 -c '$fcntl' hold $1/fcntlfile" &
  holder=$!
  sleep 4
  note "fcntl (POSIX) lock, $2: held on $NODE_A, tried on $NODE_B: $(in_ reader "python3 -c '$fcntl' try $1/fcntlfile" 2>&1 | tail -n 1)"
  wait "$holder" || true
}
locks /shared "default class"
locks /dlm "with -dlm"

# Throughput, indicative only: both on the same kind node, one machine.
tp() { # <pod> <dir>: MB/s of a 64 MiB write with fsync, then a read
  in_ "$1" "dd if=/dev/zero of=$2/tp bs=1M count=64 conv=fsync 2>&1 | tail -n 1 | sed 's/.*, //'; \
    echo 3 >/proc/sys/vm/drop_caches 2>/dev/null; dd if=$2/tp of=/dev/null bs=1M 2>&1 | tail -n 1 | sed 's/.*, //'; rm -f $2/tp" | paste -sd ' ' -
}
note "dd 64 MiB on $NODE_A, indicative only (kind, one machine): SeaweedFS volume write/read $(tp writer /shared); emptyDir write/read $(tp writer /scratch)"

# Quota: the claim's size is passed to weed mount as -collectionQuotaMB.
claim small "$CLASS" 64Mi
kubectl -n "$NS" wait --for=jsonpath='{.status.phase}'=Bound pvc/small --timeout="$((TIMEOUT * 2))s" >/dev/null ||
  fail "the 64Mi claim did not bind"
app_pod quota "$NODE_A" small
q=$(in_ quota 'dd if=/dev/zero of=/shared/fill bs=1M count=200 2>&1 | tail -n 1; echo "exit=$?"; df -m /shared | tail -n 1; du -m /shared/fill' 2>&1 | paste -sd ' ' -)
note "quota: 200 MiB written into a 64Mi claim: $q"
kubectl -n "$NS" delete pod quota --wait=false >/dev/null

# A restarted workload pod keeps the data.
kubectl -n "$NS" delete pod writer --wait=true --timeout=120s >/dev/null
app_pod writer "$NODE_A" shared
got=$(in_ writer 'sha256sum </shared/blob' | cut -d' ' -f1)
[ "$got" = "$want" ] || fail "after the writer pod restarted, it reads $got, not $want"
ok "a restarted pod reads the same data"

# A restarted SeaweedFS keeps the data, and the mounts in use recover.
kubectl -n "$STORE_NS" delete pod -l app=seaweedfs --wait=true --timeout=120s >/dev/null
kubectl -n "$STORE_NS" rollout status deployment/seaweedfs --timeout="$((TIMEOUT * 3))s" >/dev/null ||
  fail "our SeaweedFS did not come back after a restart"
deadline=$(($(date +%s) + TIMEOUT * 2))
until got=$(in_ reader 'sha256sum </shared/blob' 2>/dev/null | cut -d' ' -f1) && [ "$got" = "$want" ]; do
  [ "$(date +%s)" -lt "$deadline" ] || fail "after SeaweedFS restarted, the reader's existing mount reads '$got', not $want"
  sleep 5
done
ok "after SeaweedFS restarted, a mount already in use on $NODE_B reads the same data"
in_ writer 'echo after-restart >/shared/after' || fail "after SeaweedFS restarted, the writer cannot write"
[ "$(in_ reader 'cat /shared/after')" = after-restart ] || fail "a file written after SeaweedFS restarted is not read on the other node"
ok "after SeaweedFS restarted, a new file written on $NODE_A is read on $NODE_B"
echo "stack seaweedfs-rwx: done"
