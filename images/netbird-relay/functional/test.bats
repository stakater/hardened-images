#!/usr/bin/env bats
# Functional test for the NetBird relay server (ADR-010, SA-11079), in bats.
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once smoke/deploy.sh has started a NetBird network in the namespace: our
# management and signal servers and the relay server under test
# (scripts/netbird-network.sh). The management server hands peers the relay's
# address, rel://relay:8080.
#
# The relay's job is to carry traffic between peers that cannot connect
# directly. Two peers (our published client, NETBIRD_IMAGE) are forced to use
# the relay for every connection (NB_FORCE_RELAY), so:
#   - they connect to each other through the relay: each lists the other as
#     Connected, of type Relayed, through rel://relay:8080;
#   - the relay counts them, and has carried bytes between them (its own
#     metrics);
#   - control: a third peer, forced through the relay but cut off from it by
#     a NetworkPolicy (it still reaches the management and signal servers),
#     joins the network and connects to nobody.
# With the relay replaced by an image that does nothing (the smoke test's
# mutation check), the forced peers have no way to connect, and the first case
# fails. Each run starts its peers under names unique to the run, so a second
# run and the mutation check meet none of the first run's.
# Every pod runs under restricted pod security: the client runs in userspace
# mode, so no peer needs a TUN device or NET_ADMIN.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=$(date +%s)$RANDOM
  export A=nb-a-$RUN B=nb-b-$RUN CUT=nb-cut-$RUN
  local net="$BATS_TEST_DIRNAME/../../../scripts/netbird-network.sh" p
  if ! { "$net" peer "$A" relay && "$net" peer "$B" relay && "$net" peer "$CUT" relay cut-off-from relay; }; then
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
# address <pod>: its address in the network, without the prefix length.
address() {
  local s
  s=$(status "$1") || return 1
  jq -r '.netbirdIp // "" | sub("/.*$"; "")' <<<"$s"
}
has_address() { [[ "$(address "$1")" =~ ^100\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; }
# relayed_to <pod> <address>: it lists the peer at that address as Connected,
# Relayed, through our relay.
relayed_to() {
  local s
  s=$(status "$1") || return 1
  jq -e --arg ip "$2" '[.peers.details[]?
    | select((.netbirdIp | sub("/.*$"; "")) == $ip and .status == "Connected"
      and .connectionType == "Relayed" and (.relayAddress | startswith("rel://relay:8080")))] | length == 1' <<<"$s" >/dev/null
}
connected_to_any() {
  local s
  s=$(status "$1") || return 1
  jq -e '[.peers.details[]? | select(.status == "Connected")] | length > 0' <<<"$s" >/dev/null
}
# metric <name>: the relay's own value of a metric, summed over its labels.
relay_pod() { kubectl -n "$NS" get pods -l app.kubernetes.io/name=netbird-relay -o jsonpath='{.items[0].metadata.name}'; }
metric() {
  local pod
  pod=$(relay_pod) || return 1
  bounded 30 kubectl get --raw "/api/v1/namespaces/$NS/pods/$pod:9090/proxy/metrics" |
    awk -v m="$1" '$0 !~ /^#/ { n = $1; sub(/\{.*/, "", n); if (n == m || n == m "_total") { s += $NF; f = 1 } } END { if (!f) exit 1; printf "%d\n", s }'
}
peers_at_least_two() { [ "$(metric relay_peers)" -ge 2 ]; }
bytes_carried() { [ "$(metric relay_transfer_sent_bytes_total)" -gt 0 ]; }

@test "two peers forced through the relay connect to each other, Relayed through rel://relay:8080" {
  eventually "$((TIMEOUT * 2))" has_address "$A" || fail "$A got no address: $(status "$A" | jq -c '{management, signal, relays}' 2>/dev/null)"
  eventually "$TIMEOUT" has_address "$B" || fail "$B got no address"
  a=$(address "$A")
  b=$(address "$B")
  [ "$a" != "$b" ] || fail "the two peers have one address: '$a'"
  eventually "$((TIMEOUT * 2))" relayed_to "$A" "$b" ||
    fail "$A does not list $B ($b) as Connected through the relay: $(status "$A" | jq -c '{relays, peers}' 2>/dev/null)"
  eventually "$TIMEOUT" relayed_to "$B" "$a" ||
    fail "$B does not list $A ($a) as Connected through the relay: $(status "$B" | jq -c '{relays, peers}' 2>/dev/null)"
}

@test "the relay counts both peers, and has carried traffic between them" {
  eventually "$TIMEOUT" peers_at_least_two || fail "the relay counts fewer than two peers: relay_peers $(metric relay_peers 2>&1)"
  eventually "$TIMEOUT" bytes_carried || fail "the relay has sent no bytes: relay_transfer_sent_bytes_total $(metric relay_transfer_sent_bytes_total 2>&1)"
}

# Control: the connection above needs the relay, not just a route between
# the pods (which exists: the peers are pods of one cluster).
@test "control: a peer forced through the relay but cut off from it joins the network, and connects to nobody" {
  eventually "$((TIMEOUT * 2))" has_address "$CUT" ||
    fail "the cut-off peer got no address from the management server: $(status "$CUT" | jq -c '{management, signal, netbirdIp}' 2>/dev/null)"
  c=$(address "$CUT")
  for _ in $(seq 15); do
    ! connected_to_any "$CUT" || fail "the cut-off peer connected to a peer without the relay: $(status "$CUT" | jq -c '.peers' 2>/dev/null)"
    ! relayed_to "$A" "$c" || fail "$A connected to the cut-off peer ($c) without the relay"
    sleep 2
  done
}
