#!/usr/bin/env bash
# Deploy Thanos for the smoke test (scripts/smoke-test.sh).
#
# Thanos does its job between Prometheus and an object store, so a bare pod
# cannot show it. This runs, in the test namespace and under restricted pod
# security (an arbitrary UID in group 0, read-only root filesystem, no
# capabilities, no route to the internet):
#   - our own SeaweedFS (SEAWEEDFS_IMAGE in tools.env), weed mini, serving S3
#     behind the Service "seaweedfs", its data and /tmp on empty volumes (as
#     images/seaweedfs runs it), with the bucket "thanos" made by weed shell
#     (Thanos does not make buckets). The credentials are made up for this
#     test;
#   - the pod "prometheus": our own Prometheus (PROMETHEUS_IMAGE in
#     tools.env) scraping itself every 5s, with external labels and
#     compaction off (min = max block duration, 2h), as thanos sidecar
#     requires; and next to it thanos sidecar from the image under test, on
#     the same data directory, behind the Service "sidecar" (gRPC 10901).
#     Before both, an init container on PROMETHEUS_IMAGE writes a block of a
#     known series, thanos_functional_known{case="block"} = 42 every 30s from
#     5h to 3h before now, into the data directory with promtool tsdb
#     create-blocks-from openmetrics: Prometheus would cut a block of its own
#     only after 2h, too late for a test. The sidecar uploads it, as it
#     uploads every block Prometheus has;
#   - the pod "thanos", both containers from the image under test: thanos
#     store, reading the bucket every 10s (gRPC 10901, HTTP 10902), and
#     thanos query (HTTP 10904, gRPC 10903) with two endpoints: the sidecar
#     (sidecar:10901) and the store (127.0.0.1:10901).
# Passes when every pod is Ready and none has restarted. The functional test
# then checks the upload and queries through each endpoint. Everything it
# makes is in the namespace, so there is no cleanup.sh.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
SEAWEEDFS=${SEAWEEDFS_IMAGE:?SEAWEEDFS_IMAGE must be set (tools.env): the S3 store Thanos is tested against}
PROMETHEUS=${PROMETHEUS_IMAGE:?PROMETHEUS_IMAGE must be set (tools.env): the Prometheus the sidecar runs next to}
TIMEOUT=${TEST_TIMEOUT:-90}
uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)

# The S3 credentials SeaweedFS accepts and Thanos uses: the test's only.
# functional/test.bats builds the same object store configuration.
KEY=functional-test
SECRET=functional-test-only-secret
OBJSTORE="type: S3
config:
  bucket: thanos
  endpoint: seaweedfs:8333
  region: us-east-1
  insecure: true
  access_key: $KEY
  secret_key: $SECRET"

ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
# shellcheck source=scripts/functional-lib.sh
. "$ROOT/scripts/functional-lib.sh"

for tool in kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done

# pod <name> <containers json> <volumes json> [<init containers json>]: a bare
# pod under restricted pod security, with no route to the internet. Each
# container gets the restricted security context; each volume is an empty
# directory unless it says otherwise.
pod() {
  jq -n --arg name "$1" --argjson containers "$2" --argjson volumes "$3" --argjson extra_init "${4:-[]}" \
    --arg uid "$uid" --argjson init "$init_list" '
    def restricted: . + { imagePullPolicy: "IfNotPresent",
      securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } };
    {
    apiVersion: "v1", kind: "Pod",
    metadata: { name: $name, labels: { "app.kubernetes.io/name": $name, "stakater.com/no-internet": "true" } },
    spec: {
      restartPolicy: "Never", automountServiceAccountToken: false, terminationGracePeriodSeconds: 5,
      securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0, fsGroup: 0 } end)),
      initContainers: ($init + ($extra_init | map(restricted))),
      volumes: [ $volumes[] | if has("configMap") then . else . + { emptyDir: {} } end ],
      containers: ($containers | map(restricted))
    } }'
}

service() { # <name> <selector> <port>
  jq -n --arg name "$1" --arg sel "$2" --argjson port "$3" '{ apiVersion: "v1", kind: "Service", metadata: { name: $name },
    spec: { selector: { "app.kubernetes.io/name": $sel }, ports: [ { port: $port, targetPort: $port } ] } }'
}

ready() { # <pod> <what it waits for>
  kubectl -n "$NS" wait --for=condition=Ready "pod/$1" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 && return 0
  echo "deploy: $2 within $((TIMEOUT * 2))s" >&2
  kubectl -n "$NS" describe pod "$1" | tail -20 >&2 || true
  kubectl -n "$NS" logs "$1" --all-containers --tail=20 >&2 || true
  exit 1
}

apply() { jq -s '{ apiVersion: "v1", kind: "List", items: . }' | kubectl -n "$NS" apply -f - >/dev/null; }

probe() { jq -n --arg path "$1" --argjson port "$2" '{ httpGet: { path: $path, port: $port }, periodSeconds: 2, failureThreshold: 90 }'; }

# 1. SeaweedFS: weed mini, S3 on 8333. A fixture, not the image under test.
{
  pod seaweedfs "$(jq -n --arg image "$SEAWEEDFS" --arg key "$KEY" --arg secret "$SECRET" --argjson probe "$(probe /healthz 8333)" '[{
    name: "seaweedfs", image: $image, args: [ "mini", "-dir=/data" ],
    env: [ { name: "AWS_ACCESS_KEY_ID", value: $key }, { name: "AWS_SECRET_ACCESS_KEY", value: $secret } ],
    ports: [ { containerPort: 8333 } ], readinessProbe: $probe,
    volumeMounts: [ { name: "data", mountPath: "/data" }, { name: "tmp", mountPath: "/tmp" } ] }]')" \
    '[{ "name": "data" }, { "name": "tmp" }]'
  service seaweedfs seaweedfs 8333
} | apply
ready seaweedfs "SeaweedFS did not become ready"

# The bucket Thanos writes to and reads from. weed shell talks to the master
# weed mini runs in the same pod. Made, then listed: only the list decides (a
# second create fails). kubectl exec has no deadline of its own (SA-10582):
# bounded gives it one.
weed_shell() { # <command>
  bounded 30 kubectl -n "$NS" exec seaweedfs -c seaweedfs -- sh -c "echo '$1' | weed shell" </dev/null 2>&1
}
bucket() {
  weed_shell "s3.bucket.create -name thanos" >/dev/null || true
  grep -qw thanos <<<"$(weed_shell "s3.bucket.list")"
}
eventually "$TIMEOUT" bucket || {
  echo "deploy: could not make the bucket thanos in SeaweedFS: $(weed_shell s3.bucket.list | tail -3)" >&2
  exit 1
}

# 2. Prometheus, with thanos sidecar next to it.
prometheus_yml='global:
  scrape_interval: 5s
  evaluation_interval: 5s
  external_labels:
    cluster: functional
    replica: "0"
scrape_configs:
  - job_name: prometheus
    static_configs:
      - targets: ["localhost:9090"]'
# shellcheck disable=SC2016 # expanded inside the pod, not here
backfill='set -eu
now=$(date +%s)
t=$((now - 5 * 3600))
end=$((now - 3 * 3600))
{
  echo "# HELP thanos_functional_known A series the Thanos functional test wrote into a block."
  echo "# TYPE thanos_functional_known gauge"
  while [ "$t" -le "$end" ]; do
    echo "thanos_functional_known{case=\"block\"} 42 $t"
    t=$((t + 30))
  done
  echo "# EOF"
} >/tmp/known.om
promtool tsdb create-blocks-from openmetrics /tmp/known.om /prometheus
ls /prometheus'
{
  jq -n --arg yml "$prometheus_yml" '{ apiVersion: "v1", kind: "ConfigMap", metadata: { name: "prometheus" },
    data: { "prometheus.yml": $yml } }'
  pod prometheus "$(jq -n --arg prom "$PROMETHEUS" --arg image "$IMAGE" --arg objstore "$OBJSTORE" \
    --argjson pprobe "$(probe /-/ready 9090)" --argjson sprobe "$(probe /-/ready 10902)" '[
    { name: "prometheus", image: $prom,
      args: [ "--config.file=/etc/prometheus-test/prometheus.yml", "--storage.tsdb.path=/prometheus",
              "--storage.tsdb.min-block-duration=2h", "--storage.tsdb.max-block-duration=2h",
              "--web.listen-address=:9090" ],
      ports: [ { containerPort: 9090 } ], readinessProbe: $pprobe,
      volumeMounts: [ { name: "data", mountPath: "/prometheus" }, { name: "config", mountPath: "/etc/prometheus-test" } ] },
    { name: "sidecar", image: $image,
      env: [ { name: "OBJSTORE", value: $objstore } ],
      args: [ "sidecar", "--tsdb.path=/prometheus", "--prometheus.url=http://localhost:9090",
              "--objstore.config=$(OBJSTORE)", "--grpc-address=0.0.0.0:10901", "--http-address=0.0.0.0:10902" ],
      ports: [ { containerPort: 10901 }, { containerPort: 10902 } ], readinessProbe: $sprobe,
      volumeMounts: [ { name: "data", mountPath: "/prometheus" } ] } ]')" \
    '[{ "name": "data" }, { "name": "tmp" }, { "name": "config", "configMap": { "name": "prometheus" } }]' \
    "$(jq -n --arg prom "$PROMETHEUS" --arg script "$backfill" '[{ name: "backfill", image: $prom,
      command: [ "/bin/bash", "-c", $script ],
      volumeMounts: [ { name: "data", mountPath: "/prometheus" }, { name: "tmp", mountPath: "/tmp" } ] }]')"
  service sidecar prometheus 10901
} | apply
ready prometheus "Prometheus and thanos sidecar did not become ready"

# 3. thanos store and thanos query.
pod thanos "$(jq -n --arg image "$IMAGE" --arg objstore "$OBJSTORE" \
  --argjson sprobe "$(probe /-/ready 10902)" --argjson qprobe "$(probe /-/ready 10904)" '[
  { name: "store", image: $image,
    env: [ { name: "OBJSTORE", value: $objstore } ],
    args: [ "store", "--data-dir=/data", "--objstore.config=$(OBJSTORE)", "--sync-block-duration=10s",
            "--grpc-address=0.0.0.0:10901", "--http-address=0.0.0.0:10902" ],
    ports: [ { containerPort: 10901 }, { containerPort: 10902 } ], readinessProbe: $sprobe,
    volumeMounts: [ { name: "data", mountPath: "/data" } ] },
  { name: "query", image: $image,
    args: [ "query", "--endpoint=sidecar:10901", "--endpoint=127.0.0.1:10901",
            "--grpc-address=0.0.0.0:10903", "--http-address=0.0.0.0:10904" ],
    ports: [ { containerPort: 10904 } ], readinessProbe: $qprobe } ]')" \
  '[{ "name": "data" }]' | apply
ready thanos "thanos store and thanos query did not become ready"

for p in seaweedfs prometheus thanos; do
  restarts=$(kubectl -n "$NS" get pod "$p" -o json | jq '[.status.containerStatuses[].restartCount] | add')
  [ "$restarts" = "0" ] || {
    echo "deploy: $p restarted ($restarts)" >&2
    exit 1
  }
done
echo "ok   - Prometheus with thanos sidecar, thanos store and thanos query run next to a local SeaweedFS over S3 (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet)"
