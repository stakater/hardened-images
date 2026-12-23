#!/usr/bin/env bats
# Functional test for the NetBird client (ADR-010), in bats (story T.2).
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once smoke/deploy.sh has started a NetBird network in the namespace (our
# management and signal servers) and the client under test as the Deployment
# netbird, registered with the setup key in the Secret netbird-network.
#
# Proves the client does its job, which is to join a NetBird network and
# connect to its peers, in userspace mode under restricted pod security:
#   - it is connected to the management server and the signal server, and
#     the management server gave it an address in the network;
#   - a second peer from the same image joins with the same setup key, and the
#     two connect to each other: each lists the other as Connected, at the
#     address the management server gave it;
#   - control: a peer with a setup key the management server never issued
#     does not join: its 'netbird up' is refused and it stops.
# Each run starts its peers under names unique to the run, so a second run
# and the mutation check meet none of the first run's.
# Not covered: traffic through a relay (no relay here: the pods reach each
# other directly), and routes, DNS and access policies.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=$(date +%s)$RANDOM
  export PEER=netbird-peer-$RUN STRANGER=netbird-stranger-$RUN
  # The second peer, a copy of the client under test (same restrictions,
  # no-internet init container and setup key), under a name of this run.
  # The stranger: the same, with a setup key nobody issued, and no restart.
  local pod_spec p
  pod_spec=$(kubectl -n "$NS" get deployment netbird -o json | jq '.spec.template.spec')
  for p in "$PEER" "$STRANGER"; do
    jq -n --arg name "$p" --arg image "$IMAGE" --argjson spec "$pod_spec" --arg stranger "$STRANGER" '{
      apiVersion: "v1", kind: "Pod",
      metadata: { name: $name, labels: { "app.kubernetes.io/name": "netbird-test-peer", "stakater.com/no-internet": "true" } },
      spec: ($spec
        | .restartPolicy = (if $name == $stranger then "Never" else "Always" end)
        | .containers |= map(.image = $image
            | .env |= map(if .name == "NB_HOSTNAME" then .value = $name else . end)
            | if $name == $stranger then
                (.env |= map(if .name == "NB_SETUP_KEY" then { name: "NB_SETUP_KEY", value: "00000000-0000-0000-0000-000000000000" } else . end)
                 | del(.readinessProbe))
              else . end)) }' | kubectl -n "$NS" apply -f - >/dev/null || {
      echo "could not start pod $p for this run" >&2
      return 1
    }
  done
  kubectl -n "$NS" wait --for=condition=Ready "pod/$PEER" --timeout="$((TIMEOUT * 2))s" >/dev/null || {
    kubectl -n "$NS" logs "$PEER" --tail=20 >&2 || true
    echo "this run's second peer did not connect to the management and signal servers" >&2
    return 1
  }
}

teardown_file() {
  kubectl -n "$NS" delete pod "$PEER" "$STRANGER" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# status <pod or deployment/name>: the client's own status, as JSON.
status() {
  bounded 30 kubectl -n "$NS" exec "$1" -- /usr/local/bin/netbird status --json
}
# address <pod or deployment/name>: its address in the network, without the prefix length.
address() {
  local s
  s=$(status "$1") || return 1
  jq -r '.netbirdIp // "" | sub("/.*$"; "")' <<<"$s"
}
# sees_connected <pod or deployment/name> <address>: it lists a peer at that
# address, and that peer is Connected.
sees_connected() {
  local s
  s=$(status "$1") || return 1
  jq -e --arg ip "$2" '[.peers.details[]? | select((.netbirdIp | sub("/.*$"; "")) == $ip and .status == "Connected")] | length == 1' <<<"$s" >/dev/null
}
# stopped <pod>: the pod's container has exited.
stopped() {
  local phase
  phase=$(kubectl -n "$NS" get pod "$1" -o jsonpath='{.status.phase}') || return 1
  [ "$phase" = Failed ] || [ "$phase" = Succeeded ]
}

@test "the client is connected to the management and signal servers" {
  # Not with 'run': it mixes stderr into the JSON.
  s=$(status deployment/netbird) || fail "could not read the client's status"
  jq -e '.management.connected == true and .signal.connected == true' <<<"$s" >/dev/null ||
    fail "not connected to both servers: $(jq -c '{management, signal}' <<<"$s" 2>/dev/null || echo "$s")"
}

@test "the management server gave it an address in the network" {
  a=$(address deployment/netbird) || fail "could not read the client's address"
  [[ "$a" =~ ^100\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "no address in NetBird's 100.64.0.0/10 range: '$a'"
}

@test "a second peer joins, and the two connect to each other" {
  a=$(address deployment/netbird) || fail "could not read the client's address"
  b=$(address "$PEER") || fail "could not read the second peer's address"
  { [ -n "$a" ] && [ -n "$b" ] && [ "$a" != "$b" ]; } || fail "the two peers do not have two addresses: '$a' and '$b'"
  eventually "$TIMEOUT" sees_connected deployment/netbird "$b" ||
    fail "the client does not list the second peer ($b) as Connected: $(status deployment/netbird | jq -c '.peers' 2>/dev/null)"
  eventually "$TIMEOUT" sees_connected "$PEER" "$a" ||
    fail "the second peer does not list the client ($a) as Connected: $(status "$PEER" | jq -c '.peers' 2>/dev/null)"
}

# Control: the network admits only peers with a key it issued, so a peer
# joining above is not just "every client joins".
@test "control: a peer with a setup key nobody issued does not join, and stops" {
  eventually "$((TIMEOUT * 2))" stopped "$STRANGER" ||
    fail "the peer with an unknown setup key is still running after $((TIMEOUT * 2))s"
  run kubectl -n "$NS" get pod "$STRANGER" -o jsonpath='{.status.phase}'
  assert_output Failed
}
