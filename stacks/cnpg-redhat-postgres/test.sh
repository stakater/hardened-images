#!/usr/bin/env bash
# CloudNativePG on Red Hat's PostgreSQL, end to end (scripts/stack-test.sh).
# Spike SA-10296: can our CloudNativePG run Red Hat's hardened PostgreSQL
# image (registry.access.redhat.com/hi/postgresql, which pulls with no Red Hat
# login) for every feature a product uses, on each major version Red Hat
# ships there? docs/planning/d1-cnpg-redhat-postgres.md has the findings.
#
# One namespace under restricted pod security in which every pod we start or
# CloudNativePG starts is cut off from the internet (the smoke test's
# no-internet policy). In it: cert-manager (a fixture, for the plugin's
# certificates), our CloudNativePG, our plugin-barman-cloud, deployed by the
# plugin's own smoke/deploy.sh (which also starts its RustFS fixture; unused
# here), and our SeaweedFS as the S3 store backups go to. Then test.bats runs
# once per major version (POSTGRESQL_<major>_IMAGE in tools.env).
#
# stacks/cnpg-factory-postgres runs this same script and test.bats with our
# own PostgreSQL images (story D.2): it sets those variables to them, and
# PG_OPERAND=factory, which turns on the cases only our images can pass.
set -euo pipefail

CNPG=${TEST_IMAGE_CLOUDNATIVE_PG:?} PBC=${TEST_IMAGE_PLUGIN_BARMAN_CLOUD:?} SWFS=${TEST_IMAGE_SEAWEEDFS:?}
ROOT=${TEST_ROOT:?} TIMEOUT=${TEST_TIMEOUT:-90}
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=scripts/lib.sh
. "$ROOT/scripts/lib.sh"
export NS=${STACK_NAMESPACE:-stack-cnpg} CNPG TIMEOUT
UID_=1000680000

kubectl create namespace "$NS" >/dev/null
kubectl label namespace "$NS" pod-security.kubernetes.io/enforce=restricted >/dev/null
api_ips=$(kubectl get endpointslices.discovery.k8s.io -n default -l kubernetes.io/service-name=kubernetes \
  -o jsonpath='{range .items[*].endpoints[*]}{.addresses[0]}{"\n"}{end}' | sort -u)
# shellcheck disable=SC2086 # one argument per address
"$ROOT/scripts/smoke-test.sh" --render-policy $api_ips | kubectl -n "$NS" apply -f - >/dev/null
echo "ok   - namespace $NS: restricted pod security, no route to the internet for pods labelled stakater.com/no-internet"

TEST_NAMESPACE=$NS TEST_IMAGE=$PBC TEST_SOURCE=${TEST_SOURCE_PLUGIN_BARMAN_CLOUD:?} TEST_RUN_AS_USER=$UID_ \
  CNPG_IMAGE=$CNPG CNPG_SOURCE=${TEST_SOURCE_CLOUDNATIVE_PG:?} "$ROOT/images/plugin-barman-cloud/smoke/deploy.sh"

# Our SeaweedFS: weed mini, the S3 gateway on 8333, as its own smoke test runs
# it. With no service links: weed reads every environment variable named like
# one of its flags, the plugin fixture's Service s3 makes Kubernetes set
# S3_PORT=tcp://<address>:9000, and weed mini exits on it (invalid value for
# environment variable s3.port; seen 2026-12-13).
jq -n --arg image "$SWFS" --arg uid "$UID_" '{ apiVersion: "v1", kind: "List", items: [
  { apiVersion: "v1", kind: "Secret", metadata: { name: "seaweedfs" },
    stringData: { ACCESS_KEY_ID: "stack-test", ACCESS_SECRET_KEY: "stack-test-only-secret" } },
  { apiVersion: "v1", kind: "Pod",
    metadata: { name: "seaweedfs", labels: { "stakater.com/fixture": "seaweedfs", "stakater.com/no-internet": "true" } },
    spec: {
      automountServiceAccountToken: false, enableServiceLinks: false,
      securityContext: { runAsNonRoot: true, runAsUser: ($uid | tonumber), runAsGroup: 0, fsGroup: 0,
                         seccompProfile: { type: "RuntimeDefault" } },
      containers: [ {
        name: "seaweedfs", image: $image, imagePullPolicy: "IfNotPresent", args: [ "mini", "-dir=/data" ],
        env: [ { name: "AWS_ACCESS_KEY_ID", key: "ACCESS_KEY_ID" }, { name: "AWS_SECRET_ACCESS_KEY", key: "ACCESS_SECRET_KEY" }
               | { name, valueFrom: { secretKeyRef: { name: "seaweedfs", key } } } ],
        ports: [ { containerPort: 8333 } ],
        readinessProbe: { httpGet: { path: "/healthz", port: 8333 }, periodSeconds: 2 },
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
        volumeMounts: [ { name: "data", mountPath: "/data" }, { name: "tmp", mountPath: "/tmp" } ]
      } ],
      volumes: [ { name: "data", emptyDir: {} }, { name: "tmp", emptyDir: {} } ]
    } },
  { apiVersion: "v1", kind: "Service", metadata: { name: "seaweedfs" },
    spec: { selector: { "stakater.com/fixture": "seaweedfs" }, ports: [ { port: 8333 } ] } }
] }' | kubectl -n "$NS" apply -f - >/dev/null
kubectl -n "$NS" wait --for=condition=Ready pod/seaweedfs --timeout="$((TIMEOUT * 2))s" >/dev/null || {
  echo "FAIL - our SeaweedFS did not become ready" >&2
  kubectl -n "$NS" logs seaweedfs --tail=15 >&2 || true
  exit 1
}
echo "ok   - our SeaweedFS serves S3 ($SWFS)"

# One run of test.bats per major version, side by side (every name in a run
# carries its major), each printed whole when it ends. PG_NEXT is the major the
# cluster is upgraded to in place at the end; the newest major has none. PG_VIA,
# if set, is a major between the two, which a cluster of one is upgraded to.
logs=$(mktemp -d)
trap 'rm -rf "$logs"' EXIT
run_major() { # <major> <image> <previous minor's image> [next major's image] [image of a major between]
  { echo "--- PostgreSQL $1: $2"
    PG_MAJOR=$1 PG_IMAGE=$2 PG_PREVIOUS=$3 PG_NEXT=${4:-} PG_VIA=${5:-} TEST_REPORT_DIR="$ROOT/.ctx/test-reports/${STACK_REPORT_NAME:-stack-cnpg-redhat-postgres}-$1" \
      "$ROOT/scripts/bats.sh" "$HERE/test.bats"; } >"$logs/$1" 2>&1
}
run_major 17 "${POSTGRESQL_OLDER_MAJOR_IMAGE:?}" "${POSTGRESQL_OLDER_MAJOR_PREVIOUS_IMAGE:?}" "${POSTGRESQL_IMAGE:?}" &
p17=$!
# The first bats.sh puts bats into its cache; the second waits for it, so
# they do not both write it.
cached="$ROOT/.ctx/bats/${BATS_IMAGE##*@sha256:}/opt/bats/bin/bats"
for _ in $(seq 1 60); do [ -x "$cached" ] && break; sleep 2; done
run_major 18 "$POSTGRESQL_IMAGE" "${POSTGRESQL_PREVIOUS_IMAGE:?}" &
p18=$!
rc=0
wait "$p17" || rc=1
cat "$logs/17"
wait "$p18" || rc=1
cat "$logs/18"
# The factory's 16, after the others: three sets of clusters at once are too
# much for a CI runner. Its cluster goes straight to 18, a cluster of one to 17.
if [ -n "${POSTGRESQL_OLDEST_MAJOR_IMAGE:-}" ]; then
  run_major 16 "$POSTGRESQL_OLDEST_MAJOR_IMAGE" "$POSTGRESQL_OLDEST_MAJOR_IMAGE" \
    "$POSTGRESQL_IMAGE" "$POSTGRESQL_OLDER_MAJOR_IMAGE" || rc=1
  cat "$logs/16"
fi
exit "$rc"
