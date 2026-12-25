#!/usr/bin/env bash
# Deploy Velero for the smoke test (scripts/smoke-test.sh).
#
# velero server needs its CRDs, a backup location in an object store, and an
# object-store plugin to reach it. So this installs, all in the test
# namespace but the CRDs and one cluster role:
#   - Velero's CRDs, from the pinned source (TEST_SOURCE, config/crd: the
#     velero.io v1 and v2alpha1 kinds, as velero install applies them);
#   - our SeaweedFS (SEAWEEDFS_IMAGE, tools.env) as the S3 store, weed mini
#     with the test's own credentials, and a bucket made with the AWS CLI
#     (AWS_CLI_IMAGE) from a client pod, velero-s3-client, which the
#     functional test also uses;
#   - velero server from the image under test (TEST_IMAGE), as velero install
#     deploys it (command /velero, args server; /plugins, /scratch and the
#     credentials mounted; VELERO_NAMESPACE from the pod), with upstream's
#     velero-plugin-for-aws (VELERO_PLUGIN_AWS_IMAGE, a fixture until SA-10609
#     builds ours) as the init container that copies the plugin to /plugins;
#   - a service account with a Role on this namespace, and a cluster role
#     that may only get, list and watch Namespaces (velero server checks its
#     own; a backup lists them to find the ones it includes) and
#     ClusterRoleBindings (every backup starts the ServiceAccount actions,
#     which list them to add the bindings of a backed-up service account:
#     pkg/backup/actions/service_account_action.go; without it the backup
#     fails, run 51312340809). Upstream's install binds cluster-admin: here
#     Velero can back up and restore this namespace only, so velero server
#     runs with --disable-informer-cache (below);
#   - the backup location, "default", in SeaweedFS's bucket.
# Every pod runs under restricted pod security, as the arbitrary UID in group
# 0 (TEST_RUN_AS_USER; the cluster assigns one where it is empty), with no
# route to the internet: the init container handed over as
# TEST_NO_INTERNET_INIT and the label stakater.com/no-internet. smoke/cleanup.sh
# removes what this creates outside the namespace.
#
# Passes when velero server runs the image under test without restarts and
# reports the backup location Available: it reached the bucket through the
# plugin.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
SRC=${TEST_SOURCE:?TEST_SOURCE must point at the pinned upstream source}
STORE_IMAGE=${SEAWEEDFS_IMAGE:?SEAWEEDFS_IMAGE must be set (tools.env)}
PLUGIN_IMAGE=${VELERO_PLUGIN_AWS_IMAGE:?VELERO_PLUGIN_AWS_IMAGE must be set (test-pins.env)}
CLI_IMAGE=${AWS_CLI_IMAGE:?AWS_CLI_IMAGE must be set (tools.env)}
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
# shellcheck source=scripts/functional-lib.sh
. "$ROOT/scripts/functional-lib.sh"

# The S3 store's credentials: this test's only, never a real account's.
KEY=functional-test
SECRET=functional-test-only-secret
BUCKET=velero
ENDPOINT="http://seaweedfs.$NS.svc:8333"
# Cluster-scoped names carry the namespace: the OpenShift test cluster is
# shared by every run.
CR_NAME="velero-smoke-$NS"

die() {
  echo "deploy: $*" >&2
  exit 1
}
for tool in kubectl jq; do
  command -v "$tool" >/dev/null || die "$tool is required"
done
crds=()
for f in "$SRC"/config/crd/v1/bases/*.yaml "$SRC"/config/crd/v2alpha1/bases/*.yaml; do
  [ -f "$f" ] && crds+=(-f "$f")
done
[ "${#crds[@]}" -gt 0 ] || die "no CRDs under $SRC/config/crd (is TEST_SOURCE the pinned source?)"

uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
# Pod and container security contexts, as JSON (YAML takes it as it is).
POD_SC=$(jq -cn --arg uid "$uid" '{ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)')
C_SC='{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}'
# The init containers: the no-internet wait (if handed one) first, then, for
# velero server, the plugin, which copies itself to /target.
STORE_INITS=$(jq -cn --arg init "$init" '[if $init == "" then empty else ($init | fromjson) end]')
VELERO_INITS=$(jq -cn --arg init "$init" --arg image "$PLUGIN_IMAGE" --argjson sc "$C_SC" '[
  (if $init == "" then empty else ($init | fromjson) end),
  { name: "velero-plugin-for-aws", image: $image, securityContext: $sc,
    volumeMounts: [{ name: "plugins", mountPath: "/target" }] } ]')

# 1. The CRDs. Server-side: some are too large for the annotation client-side
# apply keeps.
kubectl apply --server-side --force-conflicts "${crds[@]}" >/dev/null || die "could not apply Velero's CRDs"
kubectl wait --for=condition=Established --timeout="${TIMEOUT}s" "${crds[@]}" >/dev/null ||
  die "Velero's CRDs were not established within ${TIMEOUT}s"
echo "ok   - Velero's CRDs ($((${#crds[@]} / 2)), from the pinned source) are established"

# 2. SeaweedFS, and its bucket.
kubectl -n "$NS" apply -f - >/dev/null <<YAML || die "could not start SeaweedFS"
apiVersion: v1
kind: Pod
metadata:
  name: seaweedfs
  labels: { app: seaweedfs, stakater.com/no-internet: "true" }
spec:
  automountServiceAccountToken: false
  securityContext: $POD_SC
  initContainers: $STORE_INITS
  containers:
    - name: weed
      image: $STORE_IMAGE
      args: ["mini", "-dir=/data"]
      env:
        - { name: AWS_ACCESS_KEY_ID, value: $KEY }
        - { name: AWS_SECRET_ACCESS_KEY, value: $SECRET }
      ports: [{ containerPort: 8333, name: s3 }]
      readinessProbe: { httpGet: { path: /healthz, port: 8333 }, periodSeconds: 2 }
      securityContext: $C_SC
      volumeMounts:
        - { name: data, mountPath: /data }
        - { name: tmp, mountPath: /tmp }
  volumes:
    - { name: data, emptyDir: {} }
    - { name: tmp, emptyDir: {} }
---
apiVersion: v1
kind: Service
metadata:
  name: seaweedfs
spec:
  selector: { app: seaweedfs }
  ports: [{ name: s3, port: 8333, targetPort: 8333 }]
YAML
kubectl -n "$NS" wait --for=condition=Ready pod/seaweedfs --timeout="$((TIMEOUT * 2))s" >/dev/null || {
  kubectl -n "$NS" logs pod/seaweedfs --tail=20 >&2 || true
  die "SeaweedFS did not become Ready"
}
client_pod "$NS" velero-s3-client "$uid" "$CLI_IMAGE" || die "the S3 client pod did not start"
make_bucket() {
  bounded 60 kubectl -n "$NS" exec velero-s3-client -- env AWS_ACCESS_KEY_ID="$KEY" AWS_SECRET_ACCESS_KEY="$SECRET" \
    AWS_DEFAULT_REGION=us-east-1 AWS_MAX_ATTEMPTS=1 AWS_PAGER= \
    aws --endpoint-url "$ENDPOINT" --cli-connect-timeout 5 --cli-read-timeout 30 s3api create-bucket --bucket "$BUCKET" >/dev/null
}
eventually "$TIMEOUT" make_bucket || die "could not make the bucket $BUCKET in SeaweedFS"
echo "ok   - SeaweedFS ($STORE_IMAGE) serves S3 in the namespace, with the bucket $BUCKET"

# 3. Velero's identity: a Role on this namespace; Namespaces and
# ClusterRoleBindings read-only.
kubectl -n "$NS" apply -f - >/dev/null <<YAML || die "could not create Velero's service account and Role"
apiVersion: v1
kind: ServiceAccount
metadata:
  name: velero
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: velero
rules:
  - { apiGroups: ["*"], resources: ["*"], verbs: ["*"] }
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: velero
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: Role, name: velero }
subjects: [{ kind: ServiceAccount, name: velero, namespace: $NS }]
---
apiVersion: v1
kind: Secret
metadata:
  name: cloud-credentials
type: Opaque
stringData:
  cloud: |
    [default]
    aws_access_key_id=$KEY
    aws_secret_access_key=$SECRET
YAML
kubectl apply -f - >/dev/null <<YAML || die "could not create Velero's cluster role"
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: $CR_NAME
rules:
  - { apiGroups: [""], resources: ["namespaces"], verbs: ["get", "list", "watch"] }
  - { apiGroups: ["rbac.authorization.k8s.io"], resources: ["clusterrolebindings"], verbs: ["get", "list", "watch"] }
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: $CR_NAME
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: $CR_NAME }
subjects: [{ kind: ServiceAccount, name: velero, namespace: $NS }]
YAML

# 4. The backup location, then velero server.
kubectl -n "$NS" apply -f - >/dev/null <<YAML || die "could not create the backup location"
apiVersion: velero.io/v1
kind: BackupStorageLocation
metadata:
  name: default
spec:
  provider: aws
  default: true
  objectStorage: { bucket: $BUCKET }
  config:
    region: us-east-1
    s3ForcePathStyle: "true"
    s3Url: $ENDPOINT
    # SeaweedFS over plain HTTP: no checksum header (the plugin's README
    # says so for S3 stores other than AWS's).
    checksumAlgorithm: ""
YAML
kubectl -n "$NS" apply -f - >/dev/null <<YAML || die "could not deploy velero server"
apiVersion: apps/v1
kind: Deployment
metadata:
  name: velero
  labels: { component: velero }
spec:
  replicas: 1
  selector: { matchLabels: { deploy: velero } }
  template:
    metadata:
      labels: { deploy: velero, component: velero, stakater.com/no-internet: "true" }
    spec:
      serviceAccountName: velero
      securityContext: $POD_SC
      initContainers: $VELERO_INITS
      containers:
        - name: velero
          image: $IMAGE
          command: ["/velero"]
          # --disable-informer-cache (a velero install option): a restore
          # then reads each object it restores with a GET in its namespace,
          # instead of an informer that lists and watches the kind across
          # the cluster, which the Role does not allow (the restore stayed
          # InProgress, run 51314662241).
          args: ["server", "--uploader-type=kopia", "--disable-informer-cache=true"]
          ports: [{ name: metrics, containerPort: 8085 }]
          env:
            - { name: VELERO_SCRATCH_DIR, value: /scratch }
            - { name: VELERO_NAMESPACE, valueFrom: { fieldRef: { fieldPath: metadata.namespace } } }
            - { name: LD_LIBRARY_PATH, value: /plugins }
            - { name: AWS_SHARED_CREDENTIALS_FILE, value: /credentials/cloud }
          securityContext: $C_SC
          volumeMounts:
            - { name: plugins, mountPath: /plugins }
            - { name: scratch, mountPath: /scratch }
            - { name: tmp, mountPath: /tmp }
            - { name: cloud-credentials, mountPath: /credentials }
      volumes:
        - { name: plugins, emptyDir: {} }
        - { name: scratch, emptyDir: {} }
        - { name: tmp, emptyDir: {} }
        - { name: cloud-credentials, secret: { secretName: cloud-credentials } }
YAML
kubectl -n "$NS" rollout status deployment/velero --timeout="$((TIMEOUT * 2))s" >/dev/null || {
  kubectl -n "$NS" logs deployment/velero --all-containers --tail=30 >&2 || true
  die "velero server did not become available"
}
echo "ok   - velero server runs the image under test, with upstream's velero-plugin-for-aws (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities${init:+, no route to the internet})"

available() {
  [ "$(kubectl -n "$NS" get backupstoragelocations.velero.io default -o jsonpath='{.status.phase}' 2>/dev/null)" = Available ]
}
eventually "$((TIMEOUT * 2))" available || {
  kubectl -n "$NS" get backupstoragelocations.velero.io default -o jsonpath='{.status}' >&2 || true
  echo >&2
  kubectl -n "$NS" logs deployment/velero --tail=30 >&2 || true
  die "the backup location did not become Available within $((TIMEOUT * 2))s: velero server cannot reach the bucket through the plugin"
}
echo "ok   - the backup location is Available: velero server reaches SeaweedFS's bucket through the plugin"

restarts=$(kubectl -n "$NS" get pods -l deploy=velero -o jsonpath='{range .items[*]}{.status.containerStatuses[0].restartCount}{" "}{end}')
case " $restarts" in *" "[1-9]*) die "velero server restarted (restart counts: $restarts)" ;; esac
echo "ok   - no restarts"
