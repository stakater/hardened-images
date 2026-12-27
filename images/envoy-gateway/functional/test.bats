#!/usr/bin/env bats
# Functional test for Envoy Gateway, the Gateway API controller (ADR-010, Jira
# SA-10925). Run by scripts/smoke-test.sh, through functional/test.sh and
# scripts/bats.sh, once smoke/deploy.sh has Envoy Gateway (watching only this
# namespace, with the controller name gateway.envoyproxy.io/<namespace>), the
# echo backend and the client pod up.
#
# setup_file applies a GatewayClass of that controller (cluster-scoped,
# labelled with the namespace; smoke/cleanup.sh deletes it), a Gateway with
# one HTTP listener, and an HTTPRoute for app.example.test whose path prefix
# is new on every run (/run-<time>-<random>). So every run needs the
# controller to program Envoy again: what an earlier run left, or an Envoy
# still holding old configuration, cannot pass it. The cases prove Envoy
# Gateway:
#   - accepts its GatewayClass, starts Envoy for the Gateway and programs it;
#   - routes a request through that Envoy to the backend by host and path;
#   - routes a route added later, and stops routing it once it is deleted;
# with controls: a path and a host no route names get Envoy's 404, not the
# backend. Requests go from the client pod with curl, to the Gateway's
# address (a ClusterIP Service).

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export CLASS="eg-$NS"
  TOKEN="run-$(date +%s)-$RANDOM"
  export TOKEN
  kubectl apply -f - >/dev/null <<YAML
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata:
  name: $CLASS
  labels:
    stakater.com/test-namespace: $NS
spec:
  controllerName: gateway.envoyproxy.io/$NS
YAML
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: gw
spec:
  gatewayClassName: $CLASS
  listeners:
    - name: http
      protocol: HTTP
      port: 80
      allowedRoutes:
        namespaces:
          from: Same
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: app
spec:
  parentRefs:
    - name: gw
  hostnames: [app.example.test]
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /$TOKEN
      backendRefs:
        - name: echo
          port: 8080
YAML
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

condition() { # <type>, of the JSON object on stdin: the status of that condition
  jq -r --arg t "$1" '[.status.conditions[]? | select(.type == $t) | .status] | first // ""'
}
class_accepted() { [ "$(kubectl get gatewayclass "$CLASS" -o json 2>/dev/null | condition Accepted)" = True ]; }
gateway_programmed() { [ "$(kubectl -n "$NS" get gateway gw -o json 2>/dev/null | condition Programmed)" = True ]; }
address() { kubectl -n "$NS" get gateway gw -o jsonpath='{.status.addresses[0].value}' 2>/dev/null; }

# get <host> <path>: the body, then the HTTP status on the last line (000 when
# there was no answer), through the Gateway's address, as <host>.
get() {
  local addr
  addr=$(address)
  [ -n "$addr" ] || {
    echo 000
    return 0
  }
  kubectl -n "$NS" exec client -- curl -sS --max-time 5 -H "Host: $1" -w '\n%{http_code}' "http://$addr$2" 2>/dev/null || true
}
status_of() { printf '%s\n' "$1" | tail -n1; }
body_of() { printf '%s\n' "$1" | sed '$d'; }
# echoed <host> <path>: 200 from the echo backend, which saw that path and host.
echoed() {
  local out
  out=$(get "$1" "$2")
  [ "$(status_of "$out")" = 200 ] &&
    body_of "$out" | jq -e --arg p "$2" --arg h "$1" --arg ns "$NS" \
      '.path == $p and .host == $h and .namespace == $ns and (.pod | startswith("echo-"))' >/dev/null 2>&1
}
not_routed() { # <host> <path>: Envoy's own 404, not the backend
  local out
  out=$(get "$1" "$2")
  [ "$(status_of "$out")" = 404 ] && ! body_of "$out" | jq -e '.pod' >/dev/null 2>&1
}
app_routed() { echoed app.example.test "/$TOKEN/hello"; }

@test "the controller accepts its GatewayClass and programs the Gateway, with an Envoy of its own" {
  eventually "$TIMEOUT" class_accepted || fail "GatewayClass $CLASS was not Accepted within ${TIMEOUT}s: $(kubectl get gatewayclass "$CLASS" -o jsonpath='{.status.conditions}')"
  eventually "$((TIMEOUT * 2))" gateway_programmed || fail "Gateway gw was not Programmed within $((TIMEOUT * 2))s: $(kubectl -n "$NS" get gateway gw -o jsonpath='{.status.conditions}')"
  run kubectl -n "$NS" get pods -l "gateway.envoyproxy.io/owning-gateway-name=gw" -o name
  assert_success
  [ -n "$output" ] || fail "no Envoy pod for Gateway gw"
}

@test "an HTTPRoute is routed through Envoy to the backend, by host and path" {
  eventually "$((TIMEOUT * 2))" app_routed || fail "http://app.example.test/$TOKEN/hello did not reach the echo backend within $((TIMEOUT * 2))s: $(get app.example.test "/$TOKEN/hello" | tail -n3)"
}

@test "control: a path that no route names gets 404 from Envoy, not the backend" {
  eventually "$((TIMEOUT * 2))" app_routed || fail "the HTTPRoute is not routed at all, so the control means nothing"
  run not_routed app.example.test /no-route-here
  assert_success
}

@test "control: a host that no route names gets 404 from Envoy, not the backend" {
  eventually "$((TIMEOUT * 2))" app_routed || fail "the HTTPRoute is not routed at all, so the control means nothing"
  run not_routed other.example.test "/$TOKEN/hello"
  assert_success
}

@test "a route added later is routed, and no longer once it is deleted" {
  eventually "$((TIMEOUT * 2))" app_routed || fail "the first HTTPRoute is not routed at all"
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: later
spec:
  parentRefs:
    - name: gw
  hostnames: [later.example.test]
  rules:
    - backendRefs:
        - name: echo
          port: 8080
YAML
  eventually "$TIMEOUT" echoed later.example.test "/$TOKEN" || fail "the HTTPRoute added later was not routed within ${TIMEOUT}s"
  kubectl -n "$NS" delete httproute later --wait=true >/dev/null
  eventually "$TIMEOUT" not_routed later.example.test "/$TOKEN" || fail "the deleted HTTPRoute was still routed ${TIMEOUT}s later"
}
