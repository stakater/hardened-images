#!/usr/bin/env bats
# Functional test for the STUNner gateway operator (ADR-010, issue #120): from
# Gateway API resources it runs a TURN dataplane and configures it, and a
# UDPRoute is what lets media through to a backend.
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once smoke/deploy.sh has the operator up in the namespace, which enforces
# restricted pod security. stacks/stunner runs it too, with our stunnerd.
#
# The test makes a GatewayClass that names the operator, a GatewayConfig with
# static TURN credentials, a Dataplane that says which stunnerd image to run
# and how (restricted pod security), and a Gateway with one TURN-UDP listener.
# The operator must accept the class and run stunnerd for the Gateway. A TURN
# client (mediactl, MEDIACTL_IMAGE in tools.env) then sends UDP packets
# through the Gateway to an echo server in the namespace, and succeeds only if
# the echoes come back.
# Control: before the UDPRoute to the echo server exists, nothing is relayed.
# Then the UDPRoute, and the same client gets its echoes: the operator
# rendered the route into the dataplane's configuration and served it.
#
# The dataplane image is upstream's stunnerd (STUNNERD_UPSTREAM_IMAGE in
# tools.env), or TEST_STUNNERD_IMAGE when given (stacks/stunner gives ours).
# Every name carries this run's id, the cluster-scoped GatewayClass and
# Dataplane are removed at the end, so the test passes again in the same
# namespace (scripts/smoke-test.sh runs it twice, then once more with the
# operator replaced by a do-nothing image, where it must fail).
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export UID_=${TEST_RUN_AS_USER:-}
  DATAPLANE_IMAGE=${TEST_STUNNERD_IMAGE:-${STUNNERD_UPSTREAM_IMAGE:?STUNNERD_UPSTREAM_IMAGE must be set (test-pins.env)}}
  ECHO_IMAGE=${MEDIACTL_IMAGE:?MEDIACTL_IMAGE must be set (tools.env)}
  RUN=$(date +%s)
  # Cluster-scoped names carry the namespace too: other tests may share the cluster.
  CLASS="$NS-$RUN" GW="gw-$RUN" ECHO="echo-$RUN"
  export DATAPLANE_IMAGE ECHO_IMAGE RUN CLASS GW ECHO
}

teardown_file() {
  kubectl -n "$NS" delete udproutes.stunner.l7mp.io "$GW" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete gateways.gateway.networking.k8s.io "$GW" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete gatewayconfigs.stunner.l7mp.io "$GW" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete pod,service "$ECHO" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl delete gatewayclasses.gateway.networking.k8s.io "$CLASS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl delete dataplanes.stunner.l7mp.io "$CLASS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# The fixtures' images (mediactl, upstream's stunnerd) are FROM scratch with
# no user, so they need one: ours, or, where the cluster assigns UIDs, the
# namespace's (OpenShift's restricted-v2 refuses any other).
pod_security() {
  jq -cn --arg uid "$UID_" '{ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
    + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)'
}
container_security='{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}'

class_accepted() {
  [ "$(kubectl get gatewayclasses.gateway.networking.k8s.io "$CLASS" -o jsonpath='{.status.conditions[?(@.type=="Accepted")].status}' 2>/dev/null)" = True ]
}
dataplane_available() {
  [ "$(kubectl -n "$NS" get deployment "$GW" -o jsonpath='{.status.availableReplicas}' 2>/dev/null)" = 1 ]
}
server() { echo "$(kubectl -n "$NS" get service "$GW" -o jsonpath='{.spec.clusterIP}'):3478"; }
peer() { echo "$(kubectl -n "$NS" get pod "$ECHO" -o jsonpath='{.status.podIP}'):9001"; }
attempt=0
relays() { # one TURN client run through the Gateway to the echo server
  attempt=$((attempt + 1))
  turn_relay "$NS" "turn-$RUN-$BATS_TEST_NUMBER-$attempt" "$(server)" user-1 pass-1 "$(peer)" "$UID_"
}

@test "the operator accepts a GatewayClass that names it" {
  jq -n --arg class "$CLASS" --arg gw "$GW" --arg ns "$NS" --arg image "$DATAPLANE_IMAGE" \
    --argjson pod "$(pod_security)" --argjson sc "$container_security" '{ apiVersion: "v1", kind: "List", items: [
    { apiVersion: "stunner.l7mp.io/v1", kind: "Dataplane",
      metadata: { name: $class, labels: { "stakater.com/test-namespace": $ns } },
      spec: { image: $image, replicas: 1, terminationGracePeriodSeconds: 5,
        labels: { "stakater.com/no-internet": "true" },
        securityContext: $pod, containerSecurityContext: $sc,
        resources: { requests: { cpu: "50m", memory: "32Mi" }, limits: { cpu: "500m", memory: "256Mi" } } } },
    { apiVersion: "stunner.l7mp.io/v1", kind: "GatewayConfig", metadata: { name: $gw, namespace: $ns },
      spec: { dataplane: $class, authType: "static", userName: "user-1", password: "pass-1" } },
    { apiVersion: "gateway.networking.k8s.io/v1", kind: "GatewayClass",
      metadata: { name: $class, labels: { "stakater.com/test-namespace": $ns } },
      spec: { controllerName: "stunner.l7mp.io/gateway-operator",
        parametersRef: { group: "stunner.l7mp.io", kind: "GatewayConfig", name: $gw, namespace: $ns } } }
  ] }' | kubectl apply -f - >/dev/null
  eventually "$TIMEOUT" class_accepted || fail "the operator did not accept GatewayClass $CLASS within ${TIMEOUT}s"
}

@test "for a Gateway of the class, it runs stunnerd with the Dataplane's image" {
  # A ClusterIP Service: the client is in the cluster, and kind has no load balancer.
  jq -n --arg class "$CLASS" --arg gw "$GW" --arg echo "$ECHO" --arg image "$ECHO_IMAGE" \
    --argjson pod "$(pod_security)" --argjson sc "$container_security" '{ apiVersion: "v1", kind: "List", items: [
    { apiVersion: "gateway.networking.k8s.io/v1", kind: "Gateway",
      metadata: { name: $gw, annotations: { "stunner.l7mp.io/service-type": "ClusterIP" } },
      spec: { gatewayClassName: $class, listeners: [ { name: "turn-udp", port: 3478, protocol: "TURN-UDP" } ] } },
    { apiVersion: "v1", kind: "Pod", metadata: { name: $echo, labels: { "app.kubernetes.io/name": $echo } },
      spec: { automountServiceAccountToken: false, securityContext: $pod,
        containers: [ { name: "echo", image: $image, imagePullPolicy: "IfNotPresent",
          command: [ "mediactl", "udp", "echo", ":9001" ], ports: [ { containerPort: 9001, protocol: "UDP" } ],
          securityContext: $sc } ] } },
    { apiVersion: "v1", kind: "Service", metadata: { name: $echo },
      spec: { selector: { "app.kubernetes.io/name": $echo }, ports: [ { name: "echo", port: 9001, protocol: "UDP" } ] } }
  ] }' | kubectl -n "$NS" apply -f - >/dev/null
  eventually $((TIMEOUT * 2)) dataplane_available || {
    kubectl -n "$NS" get gateways.gateway.networking.k8s.io "$GW" -o jsonpath='{.status.conditions}' >&2 || true
    kubectl -n "$NS" get pods -o wide >&2 || true
    fail "the operator did not run an available stunnerd Deployment $GW within $((TIMEOUT * 2))s"
  }
  run kubectl -n "$NS" get deployment "$GW" -o jsonpath='{.spec.template.spec.containers[0].image}'
  assert_output "$DATAPLANE_IMAGE"
  kubectl -n "$NS" wait --for=jsonpath='{.status.phase}'=Running "pod/$ECHO" --timeout="${TIMEOUT}s" >/dev/null
}

@test "control: before a UDPRoute names the echo server, nothing is relayed to it through the Gateway" {
  run relays
  assert_failure
}

@test "with a UDPRoute to the echo server, a TURN client relays UDP through the Gateway and gets the echoes back" {
  jq -n --arg gw "$GW" --arg echo "$ECHO" '{
    apiVersion: "stunner.l7mp.io/v1", kind: "UDPRoute", metadata: { name: $gw },
    spec: { parentRefs: [ { name: $gw } ], rules: [ { backendRefs: [ { name: $echo } ] } ] } }' |
    kubectl -n "$NS" apply -f - >/dev/null
  # The operator renders the route and pushes it to stunnerd; give it time.
  eventually $((TIMEOUT * 2)) relays >/dev/null || {
    run relays
    fail "no echo came back through the Gateway within $((TIMEOUT * 2))s of the UDPRoute: $output"
  }
}
