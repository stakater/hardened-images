#!/usr/bin/env bash
# Deploy Velero with this plugin for the smoke test (scripts/smoke-test.sh).
#
# The plugin works only inside Velero: velero server starts it, and the image
# under test is the init container that copies it into Velero's plugin
# directory, as "velero install --plugins" deploys it. So this installs, all
# in the test namespace but the CRDs and one cluster role:
#   - Velero's CRDs, as the Velero server image of the test prints them
#     ("velero install --crds-only --dry-run", in a pod: the same set, at the
#     same version, as velero install applies);
#   - Azurite (AZURITE_IMAGE, test-pins.env), Microsoft's Azure Storage emulator,
#     as the blob store, with a storage account and key of this test's own
#     (AZURITE_ACCOUNTS), and a blob container made with the Azure CLI
#     (AZURE_CLI_IMAGE) from a client pod, velero-azure-client, which the
#     functional test also uses;
#   - velero server (VELERO_IMAGE: upstream's, until images/velero is
#     published), as velero install deploys it (command /velero, args server;
#     /plugins, /scratch and the credentials mounted; VELERO_NAMESPACE from
#     the pod), with the image under test (TEST_IMAGE) as the init container
#     that copies the plugin to /plugins: Velero's plugin volume at /target,
#     and neither command nor arguments, so the image's own run;
#   - a service account with a Role on this namespace, and a cluster role
#     that may only get, list and watch Namespaces (velero server checks its
#     own; a backup lists them to find the ones it includes) and
#     ClusterRoleBindings (every backup starts the ServiceAccount actions,
#     which list them). Upstream's install binds cluster-admin: here Velero
#     can back up and restore this namespace only, so velero server runs
#     with --disable-informer-cache (below), as in images/velero (SA-10608);
#   - the backup location, "default", in Azurite's container, through this
#     plugin (provider velero.io/azure), validated every 10 seconds. It
#     names Azurite's blob endpoint (storageAccountURI), which the plugin
#     uses as it is, without asking Azure's management API, and the
#     account's key (storageAccountKeyEnvVar), as the plugin's
#     backupstoragelocation.md describes.
# Every pod runs under restricted pod security, as the arbitrary UID in group
# 0 (TEST_RUN_AS_USER; the cluster assigns one where it is empty), with no
# route to the internet: the init container handed over as
# TEST_NO_INTERNET_INIT and the label stakater.com/no-internet. smoke/cleanup.sh
# removes what this creates outside the namespace.
#
# Passes when the init container from the image under test copied the plugin
# and exited 0, velero server runs without restarts, and it reports the backup
# location Available: it reached the blob container through the plugin.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
SERVER_IMAGE=${VELERO_IMAGE:?VELERO_IMAGE must be set (tools.env)}
STORE_IMAGE=${AZURITE_IMAGE:?AZURITE_IMAGE must be set (test-pins.env)}
CLI_IMAGE=${AZURE_CLI_IMAGE:?AZURE_CLI_IMAGE must be set (test-pins.env)}
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
# shellcheck source=scripts/functional-lib.sh
. "$ROOT/scripts/functional-lib.sh"

# The plugin under test: its name in Velero's plugin directory (the image
# copies it to /target/<this>), and the provider a backup location names.
PLUGIN=velero-plugin-for-microsoft-azure
PROVIDER=velero.io/azure
# The storage account Azurite serves, and its key: this test's only, never a
# real account's. A storage account key is base64 (Azurite and the Azure SDK
# decode it).
ACCOUNT=velerotest
KEY=$(printf '%s' functional-test-only-azurite-key | base64)
CONTAINER=velero
# Path style (http://<host>:<port>/<account>), as Azurite serves it.
ENDPOINT="http://azurite.$NS.svc:10000/$ACCOUNT"
CONNECTION="DefaultEndpointsProtocol=http;AccountName=$ACCOUNT;AccountKey=$KEY;BlobEndpoint=$ENDPOINT;"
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

uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
# Pod and container security contexts, as JSON (YAML takes it as it is).
POD_SC=$(jq -cn --arg uid "$uid" '{ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)')
C_SC='{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}'
# The init containers: the no-internet wait (if handed one) first, then, for
# velero server, the image under test, which copies the plugin to /target.
PLAIN_INITS=$(jq -cn --arg init "$init" '[if $init == "" then empty else ($init | fromjson) end]')
VELERO_INITS=$(jq -cn --arg init "$init" --arg image "$IMAGE" --arg name "$PLUGIN" --argjson sc "$C_SC" '[
  (if $init == "" then empty else ($init | fromjson) end),
  { name: $name, image: $image, securityContext: $sc,
    volumeMounts: [{ name: "plugins", mountPath: "/target" }] } ]')

# 1. Velero's CRDs, as its server image prints them. No API call: the pod has
# no token and no kubeconfig.
kubectl -n "$NS" delete pod velero-crds --ignore-not-found --wait=true --timeout=60s >/dev/null 2>&1 || true
kubectl -n "$NS" apply -f - >/dev/null <<YAML || die "could not start the pod that prints Velero's CRDs"
apiVersion: v1
kind: Pod
metadata:
  name: velero-crds
  labels: { stakater.com/no-internet: "true" }
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext: $POD_SC
  initContainers: $PLAIN_INITS
  containers:
    - name: crds
      image: $SERVER_IMAGE
      command: ["/velero"]
      args: ["install", "--crds-only", "--dry-run", "-o", "json"]
      env:
        - { name: HOME, value: /tmp }
        - { name: KUBECONFIG, value: /dev/null }
      securityContext: $C_SC
      volumeMounts: [{ name: tmp, mountPath: /tmp }]
  volumes: [{ name: tmp, emptyDir: {} }]
YAML
kubectl -n "$NS" wait --for=jsonpath='{.status.phase}'=Succeeded pod/velero-crds --timeout="$((TIMEOUT * 2))s" >/dev/null || {
  kubectl -n "$NS" logs pod/velero-crds --tail=20 >&2 || true
  die "velero install --crds-only --dry-run did not succeed within $((TIMEOUT * 2))s"
}
crds=$(kubectl -n "$NS" logs pod/velero-crds) || die "could not read the CRDs the Velero image printed"
names=$(jq -r 'select(.kind == "List") | .items[] | select(.kind == "CustomResourceDefinition") | "customresourcedefinition/" + .metadata.name' <<<"$crds") ||
  die "the Velero image printed no list of CRDs"
[ -n "$names" ] || die "the Velero image printed no CRD"
# Server-side: some are too large for the annotation client-side apply keeps.
kubectl apply --server-side --force-conflicts -f - <<<"$crds" >/dev/null || die "could not apply Velero's CRDs"
# shellcheck disable=SC2086 # one name per word
kubectl wait --for=condition=Established --timeout="${TIMEOUT}s" $names >/dev/null ||
  die "Velero's CRDs were not established within ${TIMEOUT}s"
kubectl -n "$NS" delete pod velero-crds --ignore-not-found --wait=false >/dev/null 2>&1 || true
echo "ok   - Velero's CRDs ($(wc -l <<<"$names" | tr -d ' '), from $SERVER_IMAGE) are established"

# 2. Azurite, its blob container, and the Azure CLI's client pod.
kubectl -n "$NS" apply -f - >/dev/null <<YAML || die "could not start Azurite"
apiVersion: v1
kind: Pod
metadata:
  name: azurite
  labels: { app: azurite, stakater.com/no-internet: "true" }
spec:
  automountServiceAccountToken: false
  securityContext: $POD_SC
  initContainers: $PLAIN_INITS
  containers:
    - name: azurite
      image: $STORE_IMAGE
      # Blob storage only. Path-style URLs only (the account is the first
      # part of the path, never the host's first label: here the host is
      # the Service's name). Any API version the client sends, and no
      # telemetry: the pod has no route to the internet.
      command: ["azurite-blob"]
      args: ["--blobHost", "0.0.0.0", "--blobPort", "10000", "--location", "/data",
             "--skipApiVersionCheck", "--disableProductStyleUrl", "--disableTelemetry"]
      env:
        - { name: AZURITE_ACCOUNTS, value: "$ACCOUNT:$KEY" }
        - { name: HOME, value: /tmp }
      ports: [{ containerPort: 10000, name: blob }]
      readinessProbe: { tcpSocket: { port: 10000 }, periodSeconds: 2 }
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
  name: azurite
spec:
  selector: { app: azurite }
  ports: [{ name: blob, port: 10000, targetPort: 10000 }]
YAML
kubectl -n "$NS" wait --for=condition=Ready pod/azurite --timeout="$((TIMEOUT * 2))s" >/dev/null || {
  kubectl -n "$NS" logs pod/azurite --tail=20 >&2 || true
  die "Azurite did not become Ready"
}
# The Azure CLI writes its configuration and logs to AZURE_CONFIG_DIR: a
# volume, as the root filesystem is read-only.
kubectl -n "$NS" delete pod velero-azure-client --ignore-not-found --wait=true --timeout=90s >/dev/null 2>&1 || true
kubectl -n "$NS" apply -f - >/dev/null <<YAML || die "could not start the Azure CLI's client pod"
apiVersion: v1
kind: Pod
metadata:
  name: velero-azure-client
  labels: { stakater.com/no-internet: "true" }
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext: $POD_SC
  initContainers: $PLAIN_INITS
  containers:
    - name: client
      image: $CLI_IMAGE
      command: ["sleep", "3600"]
      env:
        - { name: HOME, value: /tmp }
        - { name: AZURE_CONFIG_DIR, value: /tmp/.azure }
        - { name: AZURE_CORE_COLLECT_TELEMETRY, value: "false" }
        - { name: AZURE_CORE_NO_COLOR, value: "true" }
        - { name: AZURE_STORAGE_CONNECTION_STRING, value: "$CONNECTION" }
      securityContext: $C_SC
      volumeMounts: [{ name: tmp, mountPath: /tmp }]
  volumes: [{ name: tmp, emptyDir: {} }]
YAML
kubectl -n "$NS" wait --for=condition=Ready pod/velero-azure-client --timeout="$((TIMEOUT * 2))s" >/dev/null ||
  die "the Azure CLI's client pod did not start"
make_container() {
  bounded 90 kubectl -n "$NS" exec velero-azure-client -- \
    az storage container create --name "$CONTAINER" --only-show-errors -o none
}
eventually "$TIMEOUT" make_container || die "could not make the blob container $CONTAINER in Azurite"
echo "ok   - Azurite ($STORE_IMAGE) serves Azure Blob storage in the namespace, with the container $CONTAINER"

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
  # The plugin's credentials file (KEY=VALUE, as velero install writes it):
  # the account key under the name storageAccountKeyEnvVar gives (below).
  cloud: |
    AZURE_STORAGE_ACCOUNT_ACCESS_KEY=$KEY
    AZURE_CLOUD_NAME=AzurePublicCloud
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

# 4. The backup location, through the plugin, then velero server.
kubectl -n "$NS" apply -f - >/dev/null <<YAML || die "could not create the backup location"
apiVersion: velero.io/v1
kind: BackupStorageLocation
metadata:
  name: default
spec:
  provider: $PROVIDER
  default: true
  # Every 10 seconds, not upstream's minute: the functional test waits for a
  # validation made after it started.
  validationFrequency: 10s
  objectStorage: { bucket: $CONTAINER }
  config:
    storageAccount: $ACCOUNT
    # The key's name in the credentials file: shared-key authentication,
    # with no call to Azure's management API for a key.
    storageAccountKeyEnvVar: AZURE_STORAGE_ACCOUNT_ACCESS_KEY
    # Azurite's blob endpoint for the account, used as it is: with it, the
    # plugin asks Azure's management API for nothing.
    storageAccountURI: $ENDPOINT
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
          image: $SERVER_IMAGE
          command: ["/velero"]
          # --disable-informer-cache (a velero install option): a restore
          # then reads each object it restores with a GET in its namespace,
          # instead of an informer that lists and watches the kind across
          # the cluster, which the Role does not allow.
          args: ["server", "--uploader-type=kopia", "--disable-informer-cache=true"]
          ports: [{ name: metrics, containerPort: 8085 }]
          env:
            - { name: VELERO_SCRATCH_DIR, value: /scratch }
            - { name: VELERO_NAMESPACE, valueFrom: { fieldRef: { fieldPath: metadata.namespace } } }
            - { name: LD_LIBRARY_PATH, value: /plugins }
            - { name: AZURE_CREDENTIALS_FILE, value: /credentials/cloud }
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
pod=$(kubectl -n "$NS" get pods -l deploy=velero -o jsonpath='{.items[0].metadata.name}')
copied=$(kubectl -n "$NS" get pod "$pod" -o json | jq -r --arg name "$PLUGIN" \
  '.status.initContainerStatuses[] | select(.name == $name) | .state.terminated.exitCode // "not finished"')
[ "$copied" = 0 ] || die "the init container from the image under test did not exit 0 (exit code: ${copied:-none})"
kubectl -n "$NS" logs "$pod" -c "$PLUGIN" | grep -q "done" ||
  die "the init container did not say it copied the plugin: $(kubectl -n "$NS" logs "$pod" -c "$PLUGIN" 2>&1 | tail -n 3)"
echo "ok   - the image under test, as velero server's init container, copied the plugin to /target (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities${init:+, no route to the internet})"

available() {
  [ "$(kubectl -n "$NS" get backupstoragelocations.velero.io default -o jsonpath='{.status.phase}' 2>/dev/null)" = Available ]
}
eventually "$((TIMEOUT * 2))" available || {
  kubectl -n "$NS" get backupstoragelocations.velero.io default -o jsonpath='{.status}' >&2 || true
  echo >&2
  kubectl -n "$NS" logs deployment/velero --tail=30 >&2 || true
  die "the backup location did not become Available within $((TIMEOUT * 2))s: velero server cannot reach the container through the plugin"
}
echo "ok   - the backup location is Available: velero server reaches Azurite's container through the plugin"

restarts=$(kubectl -n "$NS" get pods -l deploy=velero -o jsonpath='{range .items[*]}{.status.containerStatuses[0].restartCount}{" "}{end}')
case " $restarts" in *" "[1-9]*) die "velero server restarted (restart counts: $restarts)" ;; esac
echo "ok   - no restarts"
