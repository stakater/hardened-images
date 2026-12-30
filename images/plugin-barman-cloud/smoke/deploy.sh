#!/usr/bin/env bash
# Deploy the Barman Cloud plugin for the smoke test (scripts/smoke-test.sh).
#
# The plugin must run in the namespace of a CloudNativePG operator, and its
# manifest asks cert-manager for its TLS certificates. So this brings up, in
# the test namespace:
#   1. cert-manager, from upstream's chart, with its images pinned by digest
#      (CERT_MANAGER_*_IMAGE in tools.env), as kcp-operator's test does. A
#      test fixture.
#   2. CloudNativePG: our own build, the digest on the approved list
#      (approved/images.yaml), deployed by images/cloudnative-pg/smoke/deploy.sh
#      from upstream's release manifest at the commit images/cloudnative-pg
#      pins. A test fixture here.
#   3. an S3 store: RustFS (RUSTFS_IMAGE), what upstream's own end-to-end
#      tests use. A test fixture.
#   4. the plugin under test, from upstream's manifest in the pinned source
#      (TEST_SOURCE/manifest.yaml), with three changes: everything that names
#      cnpg-system names the test namespace; the plugin runs the image under
#      test and puts upstream's sidecar (BARMAN_CLOUD_SIDECAR_IMAGE, a fixture:
#      not built here yet) into PostgreSQL pods; its pod runs under restricted
#      pod security as an arbitrary UID in group 0, with no route to the
#      internet.
# Passes when each is up and the plugin's pod is Ready without restarts.
# smoke/cleanup.sh removes what this creates outside the namespace.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
SRC=${TEST_SOURCE:?TEST_SOURCE must point at the pinned upstream source}
SIDECAR=${BARMAN_CLOUD_SIDECAR_IMAGE:?BARMAN_CLOUD_SIDECAR_IMAGE must be set (test-pins.env)}
uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../.." && pwd)

for tool in curl helm kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done
[ -f "$SRC/manifest.yaml" ] || {
  echo "deploy: no manifest.yaml under $SRC (was the image built here, so that its source is in .ctx/?)" >&2
  exit 1
}

pod_security=$(jq -cn --arg uid "$uid" '{ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0, fsGroup: 0 } end)')
container_security=$(jq -cn --arg uid "$uid" '
  { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] },
    seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)')

# 1. cert-manager (a fixture). Its chart already meets restricted pod security.
cm() { # <variable name>: repository and digest of a pinned image, as helm --set flags
  local ref=${!1:?$1 must be set (tools.env)}
  printf -- '--set=%s.repository=%s --set=%s.digest=%s' "$2" "${ref%%:*}" "$2" "${ref##*@}"
}
# shellcheck disable=SC2046 # each cm call is several flags on purpose
helm upgrade --install pbc-cert-manager cert-manager --repo https://charts.jetstack.io --version v1.21.3 \
  --namespace "$NS" --set crds.enabled=true --set global.leaderElection.namespace="$NS" \
  $(cm CERT_MANAGER_CONTROLLER_IMAGE image) $(cm CERT_MANAGER_CAINJECTOR_IMAGE cainjector.image) \
  $(cm CERT_MANAGER_WEBHOOK_IMAGE webhook.image) $(cm CERT_MANAGER_STARTUPAPICHECK_IMAGE startupapicheck.image) \
  --wait --timeout "$((TIMEOUT * 4))s" >/dev/null
echo "ok   - cert-manager is up (fixture)"

# 2. CloudNativePG (a fixture): our build, at the newest digest the approved
# list names (scripts/approved.sh newest), from upstream's release manifest at
# the commit our image pins. A raw.githubusercontent.com address with a commit
# in it cannot change. A stack (stacks/cnpg-redhat-postgres) passes its own
# build instead: CNPG_IMAGE, and CNPG_SOURCE, the pinned source the build left.
if [ -n "${CNPG_IMAGE:-}" ]; then
  cnpg_image=$CNPG_IMAGE cnpg_src=${CNPG_SOURCE:?CNPG_SOURCE must be set with CNPG_IMAGE}
else
  cnpg_image=$("$ROOT/scripts/approved.sh" newest cloudnative-pg)
  cnpg=$("$ROOT/scripts/yaml-to-json.sh" "$ROOT/images/cloudnative-pg/image.yaml" | jq -r '.upstream.commit + " " + (.upstream.version | ltrimstr("v"))')
  cnpg_src=$(mktemp -d)
  trap 'rm -rf "$cnpg_src"' EXIT
  mkdir -p "$cnpg_src/pkg/versions" "$cnpg_src/releases"
  raw="https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/${cnpg% *}"
  if ! { curl -fsSL "$raw/pkg/versions/versions.go" -o "$cnpg_src/pkg/versions/versions.go" &&
    curl -fsSL "$raw/releases/cnpg-${cnpg#* }.yaml" -o "$cnpg_src/releases/cnpg-${cnpg#* }.yaml"; }; then
    echo "deploy: could not fetch CloudNativePG ${cnpg#* }'s release manifest at ${cnpg% *}" >&2
    exit 1
  fi
fi
CNPG_AS_FIXTURE=1 TEST_IMAGE="$cnpg_image" TEST_SOURCE="$cnpg_src" "$ROOT/images/cloudnative-pg/smoke/deploy.sh" | sed 's/$/ (CloudNativePG, fixture)/'
echo "ok   - CloudNativePG is up (fixture: $cnpg_image)"

# 3. The S3 store (a fixture): one RustFS pod, data on an emptyDir. Its own
# entrypoint script is skipped, as upstream's tests do. The credentials are
# test-only; the functional test reads them from the Secret.
jq -n --arg image "${RUSTFS_IMAGE:?RUSTFS_IMAGE must be set (test-pins.env)}" --arg uid "$uid" \
  --argjson sc "$container_security" '{ apiVersion: "v1", kind: "List", items: [
  { apiVersion: "v1", kind: "Secret", metadata: { name: "s3" },
    stringData: { ACCESS_KEY_ID: "functional-test", ACCESS_SECRET_KEY: "functional-test-secret" } },
  { apiVersion: "v1", kind: "Pod", metadata: { name: "s3", labels: { "stakater.com/fixture": "s3" } },
    spec: {
      automountServiceAccountToken: false,
      # No UID given (OpenShift): the cluster assigns UID and fsGroup; the
      # restricted-v2 SCC refuses a UID or fsGroup outside the project range.
      securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), fsGroup: 0 } end)),
      containers: [ {
        name: "s3", image: $image, command: [ "/usr/bin/rustfs" ],
        env: ([ { name: "RUSTFS_ADDRESS", value: ":9000" }, { name: "RUSTFS_VOLUMES", value: "/data" },
                { name: "RUSTFS_REGION", value: "us-east-1" }, { name: "RUSTFS_CONSOLE_ENABLE", value: "false" },
                { name: "RUSTFS_OBS_LOG_DIRECTORY", value: "/logs" } ]
          + [ { name: "RUSTFS_ACCESS_KEY", key: "ACCESS_KEY_ID" }, { name: "RUSTFS_SECRET_KEY", key: "ACCESS_SECRET_KEY" }
              | { name, valueFrom: { secretKeyRef: { name: "s3", key } } } ]),
        ports: [ { containerPort: 9000 } ],
        securityContext: ($sc | del(.runAsUser, .runAsGroup)),
        readinessProbe: { httpGet: { path: "/health", port: 9000 }, periodSeconds: 2 },
        volumeMounts: [ { name: "data", mountPath: "/data" }, { name: "logs", mountPath: "/logs" }, { name: "tmp", mountPath: "/tmp" } ]
      } ],
      volumes: [ { name: "data", emptyDir: {} }, { name: "logs", emptyDir: {} }, { name: "tmp", emptyDir: {} } ]
    } },
  { apiVersion: "v1", kind: "Service", metadata: { name: "s3" },
    spec: { selector: { "stakater.com/fixture": "s3" }, ports: [ { port: 9000 } ] } }
] }' | kubectl -n "$NS" apply -f - >/dev/null
kubectl -n "$NS" wait --for=condition=Ready pod/s3 --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
  echo "deploy: the S3 fixture did not become ready" >&2
  kubectl -n "$NS" logs s3 --tail=15 >&2 || true
  exit 1
}
echo "ok   - the S3 store answers /health (fixture: $RUSTFS_IMAGE)"

# 4. The plugin under test.
kubectl create --dry-run=client -o json -f "$SRC/manifest.yaml" |
  jq -s --arg ns "$NS" --arg image "$IMAGE" --arg sidecar "$SIDECAR" --argjson pod "$pod_security" \
    --argjson sc "$container_security" --argjson init "$init_list" '
    [ .[] | (.items // [.])[] ]
    | map(select(.kind != "Namespace"))
    | walk(if . == "cnpg-system" then $ns else . end)
    | map(if .kind == "Deployment" then
        .spec.template.metadata.labels["stakater.com/no-internet"] = "true"
        | .spec.template.spec.initContainers = $init
        | .spec.template.spec.securityContext = $pod
        | .spec.template.spec.containers |= map(
            .image = $image | .imagePullPolicy = "IfNotPresent" | .securityContext = $sc
            | .env |= map(if .name == "SIDECAR_IMAGE" then { name, value: $sidecar } else . end))
      else . end)
    | { apiVersion: "v1", kind: "List", items: . }' |
  kubectl apply --server-side --force-conflicts -f - >/dev/null

deployment=barman-cloud
operand=$(kubectl -n "$NS" get deployment "$deployment" -o json | jq -r '.spec.template.spec.containers[0].image')
[ "$operand" = "$IMAGE" ] || {
  echo "deploy: the plugin would run '$operand', not the image under test ($IMAGE)" >&2
  exit 1
}
kubectl -n "$NS" rollout status deployment "$deployment" --timeout="$((TIMEOUT * 2))s" >/dev/null || {
  echo "deploy: the plugin did not become available within $((TIMEOUT * 2))s" >&2
  kubectl -n "$NS" get pods -o wide >&2 || true
  kubectl -n "$NS" get certificates >&2 || true
  kubectl -n "$NS" logs "deployment/$deployment" --all-containers --tail=20 >&2 || true
  exit 1
}
restarts=$(kubectl -n "$NS" get pods -l app=barman-cloud -o json |
  jq '[.items[].status.containerStatuses[]?.restartCount] | add // 0')
[ "$restarts" = "0" ] || {
  echo "deploy: the plugin restarted ($restarts)" >&2
  exit 1
}
echo "ok   - the plugin is available (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet), no restarts"
