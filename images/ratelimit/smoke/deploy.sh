#!/usr/bin/env bash
# Deploy the Envoy rate limit service for the smoke test (scripts/smoke-test.sh).
#
# The service keeps its counters in Redis and, with none, retries for ever and
# serves nothing useful, so the generic smoke pod cannot run it. This starts
# two pods under restricted pod security (the test's UID, read-only root
# filesystem, no capabilities, no route to the internet): our published Valkey
# (VALKEY_IMAGE in tools.env, a fixture; scripts/functional-lib.sh,
# valkey_pod) behind the Service "valkey", and the image under test behind the
# Service "ratelimit", with the functional test's configuration from the
# ConfigMap "ratelimit-config", as upstream's README runs it on Kubernetes
# (RUNTIME_WATCH_ROOT=false for a mounted ConfigMap; RUNTIME_IGNOREDOTFILES,
# or it also reads the ConfigMap's hidden ..<timestamp> copy and refuses the
# domain as a duplicate, seen in CI 2026-12-20). Also a client pod with
# curl (UBI minimal), which the functional test uses. Passes when both are
# Ready, the service has not restarted, and one request is answered OK.
# Everything is in the namespace, so there is no cleanup.sh.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
VALKEY=${VALKEY_IMAGE:?VALKEY_IMAGE must be set (tools.env)}
HERE=$(cd "$(dirname "$0")" && pwd)
# Valkey's password: a test value, it protects nothing. The functional test
# uses it too.
PASSWORD=functional-test-only

for tool in kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done
# shellcheck source=scripts/functional-lib.sh
. "$HERE/../../../scripts/functional-lib.sh"
init_list=$(if [ -n "${TEST_NO_INTERNET_INIT:-}" ]; then printf '[%s]' "$TEST_NO_INTERNET_INIT"; else echo '[]'; fi)

# The functional test's limits (images/ratelimit/functional/test.bats). Per
# day, so that a window seldom ends during a test; each run counts against
# values of its own.
config='domain: functional
descriptors:
  - key: tenant
    rate_limit:
      unit: day
      requests_per_unit: 3
  - key: unlimited
    rate_limit:
      unlimited: true
  - key: shadow
    shadow_mode: true
    rate_limit:
      unit: day
      requests_per_unit: 1
'

# With no password Valkey's protected mode refuses every client from another
# pod (in CI on 2026-12-20, without one, the service never connected), so it gets one,
# and the service sends it (REDIS_AUTH). Only Valkey itself: no modules.
valkey_pod "$NS" valkey valkey "$VALKEY" --requirepass "$PASSWORD" --save "" || {
  echo "deploy: Valkey did not start" >&2
  exit 1
}

jq -n --arg image "$IMAGE" --arg config "$config" --arg password "$PASSWORD" --arg uid "${TEST_RUN_AS_USER:-}" --argjson init "$init_list" '
  def service($name; $ports): { apiVersion: "v1", kind: "Service", metadata: { name: $name },
    spec: { selector: { "stakater.com/functional": $name },
      ports: [ $ports[] | { name: .[0], port: .[1], targetPort: .[1] } ] } };
  { apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "ConfigMap", metadata: { name: "ratelimit-config" }, data: { "functional.yaml": $config } },
    service("valkey"; [ [ "redis", 6379 ] ]),
    service("ratelimit"; [ [ "http", 8080 ], [ "grpc", 8081 ], [ "debug", 6070 ] ]),
    { apiVersion: "v1", kind: "Pod",
      metadata: { name: "ratelimit", labels: { "stakater.com/functional": "ratelimit", "stakater.com/no-internet": "true" } },
      spec: {
        restartPolicy: "Never", automountServiceAccountToken: false, enableServiceLinks: false, terminationGracePeriodSeconds: 5,
        securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
          + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)),
        initContainers: $init,
        volumes: [ { name: "config", configMap: { name: "ratelimit-config" } } ],
        containers: [ {
          name: "ratelimit", image: $image, imagePullPolicy: "IfNotPresent",
          command: [ "/bin/ratelimit" ],
          env: [
            { name: "REDIS_SOCKET_TYPE", value: "tcp" },
            { name: "REDIS_URL", value: "valkey:6379" },
            { name: "REDIS_AUTH", value: $password },
            { name: "USE_STATSD", value: "false" },
            { name: "LOG_LEVEL", value: "info" },
            { name: "RUNTIME_ROOT", value: "/data" },
            { name: "RUNTIME_SUBDIRECTORY", value: "ratelimit" },
            { name: "RUNTIME_WATCH_ROOT", value: "false" },
            { name: "RUNTIME_IGNOREDOTFILES", value: "true" } ],
          ports: [ { containerPort: 8080 }, { containerPort: 8081 }, { containerPort: 6070 } ],
          volumeMounts: [ { name: "config", mountPath: "/data/ratelimit/config", readOnly: true } ],
          readinessProbe: { httpGet: { path: "/healthcheck", port: 8080 }, periodSeconds: 2, failureThreshold: 60 },
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } } ]
      } }
  ] }' | kubectl -n "$NS" apply -f - >/dev/null

if ! kubectl -n "$NS" wait --for=condition=Ready pod/ratelimit --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1; then
  echo "deploy: the rate limit service did not become ready" >&2
  kubectl -n "$NS" describe pod ratelimit | tail -15 >&2 || true
  # Without the statistics it logs every few seconds.
  kubectl -n "$NS" logs ratelimit --all-containers 2>&1 | grep -v '"logger":"gostats' | tail -30 >&2 || true
  exit 1
fi
restarts=$(kubectl -n "$NS" get pod ratelimit -o jsonpath='{.status.containerStatuses[0].restartCount}')
[ "$restarts" = "0" ] || {
  echo "deploy: the rate limit service restarted ($restarts)" >&2
  exit 1
}

client_pod "$NS" client "${TEST_RUN_AS_USER:-}" || {
  echo "deploy: the client pod did not start" >&2
  exit 1
}
got=$(kubectl -n "$NS" exec client -- curl -s -m 10 -X POST http://ratelimit:8080/json \
  -d '{"domain":"functional","descriptors":[{"entries":[{"key":"unlimited","value":"smoke"}]}]}' || true)
[ "$(jq -r '.overallCode // empty' <<<"$got" 2>/dev/null)" = OK ] || {
  echo "deploy: a request to the rate limit service answered '$got', not overallCode OK" >&2
  kubectl -n "$NS" logs ratelimit --tail=30 >&2 || true
  exit 1
}
echo "ok   - the rate limit service is up next to our Valkey and answers a request (UID ${TEST_RUN_AS_USER:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet)"
