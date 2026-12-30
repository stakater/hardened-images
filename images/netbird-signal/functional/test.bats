#!/usr/bin/env bats
# Functional test for the NetBird signal server (ADR-010, SA-11079), in bats.
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once smoke/deploy.sh has started a NetBird network in the namespace: our
# management server and the signal server under test (scripts/netbird-network.sh).
#
# The signal server's job is to introduce peers to each other: it carries the
# offers and answers two NetBird clients exchange before they connect. So:
#   - two peers (our published client, NETBIRD_IMAGE) report the signal server
#     connected;
#   - they connect to each other, peer to peer: each lists the other as
#     Connected, at the address the management server gave it;
#   - control: a third peer that reaches the management server but not the
#     signal server (a NetworkPolicy) gets an address in the network, and
#     connects to nobody.
# With the signal server replaced by an image that does nothing (the smoke
# test's mutation check), the peers cannot reach it, and the first case fails.
# Each run starts its peers under names unique to the run, so a second run
# and the mutation check meet none of the first run's.
# Every pod runs under restricted pod security: the client runs in userspace
# mode, so no peer needs a TUN device or NET_ADMIN.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=$(date +%s)$RANDOM
  export A=nb-a-$RUN B=nb-b-$RUN CUT=nb-cut-$RUN
  local net="$BATS_TEST_DIRNAME/../../../scripts/netbird-network.sh" p
  if ! { "$net" peer "$A" && "$net" peer "$B" && "$net" peer "$CUT" cut-off-from signal; }; then
    echo "could not start this run's peers" >&2
    return 1
  fi
  for p in "$A" "$B" "$CUT"; do
    kubectl -n "$NS" wait --for=condition=Ready "pod/$p" --timeout="$((TIMEOUT * 2))s" >/dev/null || {
      kubectl -n "$NS" logs "$p" --all-containers --tail=20 >&2 || true
      echo "peer $p did not start" >&2
      return 1
    }
  done
}

teardown_file() {
  kubectl -n "$NS" delete pod "$A" "$B" "$CUT" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete networkpolicy "cut-off-$CUT" --ignore-not-found >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# status <pod>: the client's own status, as JSON.
status() { bounded 30 kubectl -n "$NS" exec "$1" -- /usr/local/bin/netbird status --json 2>/dev/null; }
# servers <pod>: management and signal connected.
servers() {
  local s
  s=$(status "$1") || return 1
  jq -e '.management.connected == true and .signal.connected == true' <<<"$s" >/dev/null
}
# address <pod>: its address in the network, without the prefix length.
address() {
  local s
  s=$(status "$1") || return 1
  jq -r '.netbirdIp // "" | sub("/.*$"; "")' <<<"$s"
}
has_address() { [[ "$(address "$1")" =~ ^100\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; }
# sees_connected <pod> <address> [type]: it lists a peer at that address as
# Connected (and of that connection type, P2P or Relayed, when given).
sees_connected() {
  local s
  s=$(status "$1") || return 1
  jq -e --arg ip "$2" --arg type "${3:-}" '[.peers.details[]?
    | select((.netbirdIp | sub("/.*$"; "")) == $ip and .status == "Connected" and ($type == "" or .connectionType == $type))] | length == 1' <<<"$s" >/dev/null
}
# connected_to_any <pod>: it lists any peer as Connected.
connected_to_any() {
  local s
  s=$(status "$1") || return 1
  jq -e '[.peers.details[]? | select(.status == "Connected")] | length > 0' <<<"$s" >/dev/null
}

@test "two peers report the signal server, and the management server, connected" {
  eventually "$((TIMEOUT * 2))" servers "$A" ||
    fail "peer $A is not connected to both servers: $(status "$A" | jq -c '{management, signal}' 2>/dev/null)"
  eventually "$TIMEOUT" servers "$B" ||
    fail "peer $B is not connected to both servers: $(status "$B" | jq -c '{management, signal}' 2>/dev/null)"
}

@test "the signal server introduces them: they connect to each other, peer to peer" {
  a=$(address "$A") || fail "could not read $A's address"
  b=$(address "$B") || fail "could not read $B's address"
  { [ -n "$a" ] && [ -n "$b" ] && [ "$a" != "$b" ]; } || fail "the two peers do not have two addresses: '$a' and '$b'"
  eventually "$((TIMEOUT * 2))" sees_connected "$A" "$b" P2P ||
    fail "$A does not list $B ($b) as Connected, P2P: $(status "$A" | jq -c '.peers' 2>/dev/null)"
  eventually "$TIMEOUT" sees_connected "$B" "$a" P2P ||
    fail "$B does not list $A ($a) as Connected, P2P: $(status "$B" | jq -c '.peers' 2>/dev/null)"
}

# Control: the connection above needs the signal server, not just the
# management server and a route between the pods.
@test "control: a peer that cannot reach the signal server joins the network, and connects to nobody" {
  eventually "$((TIMEOUT * 2))" has_address "$CUT" ||
    fail "the cut-off peer got no address from the management server: $(status "$CUT" | jq -c '{management, signal, netbirdIp}' 2>/dev/null)"
  c=$(address "$CUT")
  # As long as the others took to connect, and then some.
  for _ in $(seq 15); do
    s=$(status "$CUT") || fail "could not read the cut-off peer's status"
    jq -e '.signal.connected != true' <<<"$s" >/dev/null || fail "the cut-off peer reached the signal server: the NetworkPolicy did not hold"
    ! connected_to_any "$CUT" || fail "the cut-off peer connected to a peer without the signal server: $(jq -c '.peers' <<<"$s")"
    ! sees_connected "$A" "$c" || fail "$A connected to the cut-off peer ($c) without the signal server"
    sleep 2
  done
}
