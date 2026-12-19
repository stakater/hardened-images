#!/usr/bin/env bash
# Deploy stunnerd for the smoke test (scripts/smoke-test.sh).
#
# stunnerd is a TURN server. In a product the operator
# (images/stunner-gateway-operator) runs it and serves it its configuration;
# here it runs alone, from a configuration file, so that this test is about
# this image only (stacks/stunner runs it under our operator). In the test
# namespace:
#   - two UDP echo servers, "echo" and "other" (mediactl, MEDIACTL_IMAGE in
#     tools.env, from the same upstream release);
#   - stunnerd, the image under test, under restricted pod security as an
#     arbitrary UID, with no route to the internet. Its configuration has one
#     TURN listener on UDP 3478, static credentials, one cluster (the address
#     of "echo") and a filter on the TURN server that allows that address. So
#     it may relay to "echo" and to nothing else, which is what the operator
#     renders for a UDPRoute to one backend;
#   - a Service in front of it, as the operator makes for a Gateway.
# Passes when the echo servers run and stunnerd is Ready without restarts.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
ECHO_IMAGE=${MEDIACTL_IMAGE:?MEDIACTL_IMAGE must be set (tools.env)}
uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)

for tool in kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done

pod_security=$(jq -cn --arg uid "$uid" '{ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)')
# The fixture's image has no user (it is FROM scratch), so it needs one: ours,
# or, where the cluster assigns UIDs, the namespace's (restricted-v2 refuses others).
fixture_security=$(jq -cn --arg uid "$uid" '{ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)')
container_security='{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}'

# 1. The UDP echo servers (fixtures).
for name in echo other; do
  jq -n --arg name "$name" --arg image "$ECHO_IMAGE" --argjson pod "$fixture_security" --argjson sc "$container_security" '{
    apiVersion: "v1", kind: "Pod", metadata: { name: $name, labels: { "app.kubernetes.io/name": $name } },
    spec: { automountServiceAccountToken: false, securityContext: $pod,
      containers: [ { name: "echo", image: $image, imagePullPolicy: "IfNotPresent",
        command: [ "mediactl", "udp", "echo", ":9001" ], ports: [ { containerPort: 9001, protocol: "UDP" } ],
        securityContext: $sc } ] } }' | kubectl -n "$NS" apply -f - >/dev/null
done
for name in echo other; do
  kubectl -n "$NS" wait --for=jsonpath='{.status.phase}'=Running "pod/$name" --timeout="${TIMEOUT}s" >/dev/null || {
    echo "deploy: the UDP echo server $name did not start" >&2
    exit 1
  }
done
echo_ip=$(kubectl -n "$NS" get pod echo -o jsonpath='{.status.podIP}')
[ -n "$echo_ip" ] || {
  echo "deploy: the echo server has no address" >&2
  exit 1
}
echo "ok   - UDP echo servers echo ($echo_ip) and other are running (fixtures)"

# 2. stunnerd's configuration: the structure of upstream's default
# (cmd/stunnerd/stunnerd.conf), with one cluster that holds the echo server.
# A cluster's endpoints never grant anything: in 2.x a TURN server refuses
# every peer its filters do not allow (the first CI run, 2026-12-04, was
# refused "permission denied" to the echo server without one). So the server
# also gets a filter that allows the echo server's address, as the operator
# renders for a route.
# $STUNNER_ADDR is stunnerd's own: it substitutes its environment into the
# file, and relays from that address.
jq -n --arg echo "$echo_ip" '{
  apiVersion: "v1", kind: "ConfigMap", metadata: { name: "stunnerd-config" },
  data: { "stunnerd.conf": ({
    version: "v2",
    admin: { name: "stunnerd", loglevel: "all:INFO" },
    auths: [ { type: "static", realm: "stunner.l7mp.io", credentials: { username: "user-1", password: "pass-1" } } ],
    listeners: [ { name: "turn-udp", public_address: "$STUNNER_ADDR", protocol: "UDP", port: 3478, servers: [ "turn" ] } ],
    servers: [ { name: "turn", type: "TURN", clusters: [ "echo" ], filters: [ "peers" ] } ],
    clusters: [ { name: "echo", type: "STATIC", protocol: "UDP", endpoints: [ $echo ], addresses: [ "$STUNNER_ADDR" ] } ],
    filters: [ { name: "peers", rules: [ { action: "ALLOW", ip_block: { cidr: ($echo + "/32") } } ] } ]
  } | tostring) } }' | kubectl -n "$NS" apply -f - >/dev/null

# 3. stunnerd, the image under test, and its Service.
jq -n --arg image "$IMAGE" --argjson pod "$pod_security" --argjson sc "$container_security" --argjson init "$init_list" '{
  apiVersion: "v1", kind: "List", items: [
  { apiVersion: "v1", kind: "Pod",
    metadata: { name: "stunnerd", labels: { "app.kubernetes.io/name": "stunnerd", "stakater.com/no-internet": "true" } },
    spec: {
      automountServiceAccountToken: false, securityContext: $pod,
      initContainers: $init,
      containers: [ {
        name: "stunnerd", image: $image, imagePullPolicy: "IfNotPresent",
        args: [ "-c", "file:///etc/stunnerd/stunnerd.conf" ],
        env: [ { name: "STUNNER_ADDR", valueFrom: { fieldRef: { fieldPath: "status.podIP" } } } ],
        ports: [ { containerPort: 3478, protocol: "UDP" }, { containerPort: 8086 } ],
        securityContext: $sc,
        readinessProbe: { httpGet: { path: "/ready", port: 8086 }, periodSeconds: 3, failureThreshold: 60 },
        livenessProbe: { httpGet: { path: "/live", port: 8086 }, periodSeconds: 10, failureThreshold: 6 },
        volumeMounts: [ { name: "config", mountPath: "/etc/stunnerd", readOnly: true } ]
      } ],
      volumes: [ { name: "config", configMap: { name: "stunnerd-config" } } ]
    } },
  { apiVersion: "v1", kind: "Service", metadata: { name: "stunnerd" },
    spec: { selector: { "app.kubernetes.io/name": "stunnerd" },
      ports: [ { name: "turn-udp", port: 3478, protocol: "UDP", targetPort: 3478 } ] } }
] }' | kubectl -n "$NS" apply -f - >/dev/null

deadline=$(($(date +%s) + TIMEOUT * 2))
while :; do
  ready=$(kubectl -n "$NS" get pod stunnerd -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  phase=$(kubectl -n "$NS" get pod stunnerd -o jsonpath='{.status.phase}' 2>/dev/null || true)
  [ "$ready" = "True" ] && break
  case "$phase" in Failed | Succeeded)
    echo "deploy: stunnerd exited before becoming ready (phase $phase)" >&2
    kubectl -n "$NS" logs stunnerd --tail=20 >&2 || true
    exit 1
    ;;
  esac
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "deploy: stunnerd did not become ready within $((TIMEOUT * 2))s" >&2
    kubectl -n "$NS" logs stunnerd --tail=20 >&2 || true
    exit 1
  fi
  sleep 3
done
restarts=$(kubectl -n "$NS" get pod stunnerd -o jsonpath='{.status.containerStatuses[0].restartCount}')
[ "$restarts" = "0" ] || {
  echo "deploy: stunnerd restarted ($restarts)" >&2
  exit 1
}
echo "ok   - stunnerd is ready (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet), no restarts"
