#!/usr/bin/env bash
# Deploy lego for the smoke test (scripts/smoke-test.sh).
#
# lego is a command line client: it serves nothing of its own, so it cannot be
# probed over HTTP. This runs, in the test namespace and under restricted pod
# security (an arbitrary UID in group 0, read-only root filesystem, no
# capabilities, no route to the internet):
#   - Pebble, Let's Encrypt's ACME test server (PEBBLE_IMAGE in test-pins.env),
#     with the configuration and test certificate its image ships, behind the
#     Service "pebble" (its certificate names "pebble");
#   - lego, as a pod that waits, with a writable /tmp, behind the Service
#     "lego-http", which the functional test's HTTP-01 challenges reach it by.
# The lego pod's container first registers an ACME account at Pebble, with
# lego, then waits; it is Ready only once that registration succeeded.
# Passes when both pods are Ready and neither has restarted. Everything it
# makes is in the namespace, so there is no cleanup.sh.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
PEBBLE=${PEBBLE_IMAGE:?PEBBLE_IMAGE must be set (test-pins.env): the ACME server lego is tested against}
TIMEOUT=${TEST_TIMEOUT:-90}
uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)

for tool in kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done

# pod <name> <image> <container json fragment>: a bare pod under restricted
# pod security, with no route to the internet and a writable /tmp.
pod() {
  jq -n --arg name "$1" --arg image "$2" --argjson extra "$3" --arg uid "$uid" --argjson init "$init_list" '{
    apiVersion: "v1", kind: "Pod",
    metadata: { name: $name, labels: { "app.kubernetes.io/name": $name, "stakater.com/no-internet": "true" } },
    spec: {
      restartPolicy: "Never", automountServiceAccountToken: false, terminationGracePeriodSeconds: 5,
      securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0, fsGroup: 0 } end)),
      initContainers: $init,
      volumes: [ { name: "tmp", emptyDir: {} } ],
      containers: [ ({
        name: $name, image: $image, imagePullPolicy: "IfNotPresent",
        volumeMounts: [ { name: "tmp", mountPath: "/tmp" } ],
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } }
      } + $extra) ]
    } }'
}

service() { # <name> <port>...
  local name=$1
  shift
  jq -n --arg name "$name" '{
    apiVersion: "v1", kind: "Service", metadata: { name: $name },
    spec: { selector: { "app.kubernetes.io/name": $name },
            ports: [ $ARGS.positional[] | { name: ("p" + .), port: tonumber, targetPort: tonumber } ] } }' --args "$@"
}

ready() { # <pod> <what it waits for>
  kubectl -n "$NS" wait --for=condition=Ready "pod/$1" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 && return 0
  echo "deploy: $2 within $((TIMEOUT * 2))s" >&2
  kubectl -n "$NS" describe pod "$1" | tail -15 >&2 || true
  kubectl -n "$NS" logs "$1" --all-containers --tail=15 >&2 || true
  exit 1
}

# Pebble: its image's own configuration (ACME on 14000, management on 15000,
# HTTP-01 validation on port 5002) and test certificate. No sleep before
# validating, as lego's own end-to-end tests run it.
{
  pod pebble "$PEBBLE" "$(jq -n '{
    args: [ "-config", "/test/config/pebble-config.json", "-strict" ],
    env: [ { name: "PEBBLE_VA_NOSLEEP", value: "1" } ],
    readinessProbe: { tcpSocket: { port: 14000 }, periodSeconds: 2, failureThreshold: 60 } }')"
  service pebble 14000 15000
} | jq -s '{ apiVersion: "v1", kind: "List", items: . }' | kubectl -n "$NS" apply -f - >/dev/null
ready pebble "Pebble did not become ready"

# lego (/lego, as in upstream's image; not on PATH): registers an account at
# Pebble, then waits. --tls-skip-verify: the
# certificate of Pebble's ACME endpoint is signed by Pebble's own test CA,
# which this image does not carry; the certificates lego obtains are checked
# against Pebble's issuer by the functional test.
register='until /lego accounts register --server https://pebble:14000/dir --tls-skip-verify \
  --path /tmp/lego --email smoke@example.com --accept-tos; do sleep 2; done
touch /tmp/registered
trap "exit 0" TERM
while :; do sleep 1; done'
{
  pod lego-http "$IMAGE" "$(jq -n --arg script "$register" '{
    command: [ "/bin/bash", "-c", $script ],
    readinessProbe: { exec: { command: [ "test", "-f", "/tmp/registered" ] }, periodSeconds: 2, failureThreshold: 60 } }')"
  service lego-http 5002
} | jq -s '{ apiVersion: "v1", kind: "List", items: . }' | kubectl -n "$NS" apply -f - >/dev/null
ready lego-http "lego did not register an ACME account at Pebble"

for p in pebble lego-http; do
  restarts=$(kubectl -n "$NS" get pod "$p" -o jsonpath='{.status.containerStatuses[0].restartCount}')
  [ "$restarts" = "0" ] || {
    echo "deploy: $p restarted ($restarts)" >&2
    exit 1
  }
done
echo "ok   - lego registered an ACME account at a local Pebble (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet)"
