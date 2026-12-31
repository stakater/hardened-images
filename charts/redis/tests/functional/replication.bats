#!/usr/bin/env bats
# Functional test of charts/redis, scenario replication (a master, ordinal 0,
# and two read-only replicas), story C.3 step 3. Run by the chart test
# (scripts/chart-test.sh through images/redis-8-12/functional/test.sh) against
# the release's master pod, TEST_POD (<fullname>-0); the replicas are the
# StatefulSet's other ordinals.
#   - the master has every replica connected; each replica follows it as the
#     replication user and has its link up;
#   - a write on the master, acknowledged by every replica (WAIT), is read on
#     each replica;
#   - controls: a replica refuses writes (READONLY); the replication user may
#     not read a key; the master refuses a write with no replica in reach
#     (min-replicas-to-write), and takes it again once one is back;
#   - durability: a replica made again catches up on what it missed; the
#     master killed comes back with its data, and has not emptied its
#     replicas (Redis's warning about a master with no persistence).
# Passwords are read inside the pods from the users Secret the chart mounts.
# Keys carry a suffix unique to the run, so a second run in the same
# namespace passes; with the image replaced by one that does nothing, there
# is no redis-cli and every case fails (ADR-010).

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export POD=${TEST_POD:?TEST_POD must name the release master pod}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export RUN=$(date +%s)$RANDOM
  export STS=${POD%-0}
  local n
  n=$(kubectl -n "$NS" get statefulset "$STS" -o jsonpath='{.spec.replicas}')
  [ "${n:-0}" -ge 2 ] || {
    echo "statefulset $STS has ${n:-no} pods: not a master with replicas" >&2
    return 1
  }
  export NREP=$((n - 1)) REPLICAS
  REPLICAS=$(seq 1 "$NREP" | sed "s/^/$STS-/" | tr '\n' ' ')
}

setup() {
  bats_require_minimum_version 1.5.0
  bats_load_library bats-support
  bats_load_library bats-assert
}

# on <pod> <user> <command...>: redis-cli in that pod as that user, its
# password read there from the mounted Secret.
on() {
  local pod=$1 user=$2
  shift 2
  # shellcheck disable=SC2016 # expanded by the pod's shell
  kubectl -n "$NS" exec "$pod" -c redis -- sh -c \
    'u=$1; shift; REDISCLI_AUTH=$(cat "/etc/redis/users/$u") exec "${REDIS_CLI:-redis-cli}" --no-auth-warning --user "$u" "$@"' on "$user" "$@"
}
# field <pod> <name>: one field of INFO replication, as admin.
field() { on "$1" admin INFO replication | tr -d '\r' | sed -n "s/^$2://p"; }
# eventually <seconds> <command...>: retry until it succeeds.
eventually() {
  local deadline=$(($(date +%s) + $1))
  shift
  until "$@"; do
    [ "$(date +%s)" -lt "$deadline" ] || return 1
    sleep 2
  done
}
all_connected() { [ "$(field "$POD" connected_slaves)" = "$NREP" ]; }
link_up() { [ "$(field "$1" master_link_status)" = up ]; }
# remake <pod> [--grace-period=0 --force]: delete it, wait for the new one Ready.
remake() {
  local pod=$1 uid
  uid=$(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.metadata.uid}')
  # shellcheck disable=SC2086 # the extra flags, split on purpose
  kubectl -n "$NS" delete pod "$pod" --wait=false ${2:-} >/dev/null
  local deadline=$(($(date +%s) + TIMEOUT * 2))
  until [ "$(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.metadata.uid}' 2>/dev/null)" != "$uid" ] &&
    kubectl -n "$NS" wait --for=condition=Ready "pod/$pod" --timeout=5s >/dev/null 2>&1; do
    [ "$(date +%s)" -lt "$deadline" ] || {
      kubectl -n "$NS" get pod "$pod" -o wide >&2 || true
      return 1
    }
    sleep 2
  done
}

@test "the master is master, with every replica connected" {
  run on "$POD" admin ROLE
  assert_line --index 0 master
  eventually "$TIMEOUT" all_connected || fail "connected_slaves is $(field "$POD" connected_slaves), want $NREP"
}

@test "each replica follows the master as the replication user, its link up" {
  for r in $REPLICAS; do
    run on "$r" admin ROLE
    assert_line --index 0 slave
    assert_line --index 1 --regexp "^$STS-0\\."
    run on "$r" admin CONFIG GET masteruser
    assert_line --index 1 replication
    eventually "$TIMEOUT" link_up "$r" || fail "$r: master_link_status is $(field "$r" master_link_status)"
  done
}

@test "a write on the master, acknowledged by every replica, is read on each" {
  run on "$POD" app SET "repl:$RUN" "from the master $RUN"
  assert_output OK
  run on "$POD" app WAIT "$NREP" 5000
  assert_output "$NREP"
  for r in $REPLICAS; do
    run on "$r" app GET "repl:$RUN"
    assert_output "from the master $RUN"
  done
}

@test "control: a replica refuses writes" {
  for r in $REPLICAS; do
    run on "$r" app SET "on-replica:$RUN" x
    assert_output --partial READONLY
  done
}

@test "control: the replication user may not read a key" {
  run on "$POD" replication GET "repl:$RUN"
  assert_output --partial NOPERM
  refute_output --partial "from the master"
}

@test "a replica made again catches up on what it missed" {
  local first=${REPLICAS%% *}
  kubectl -n "$NS" delete pod "$first" --wait=true >/dev/null
  # The pod may already be back: write while it is down or syncing; the
  # other replica keeps min-replicas-to-write met.
  run on "$POD" app SET "missed:$RUN" "written while $first was away"
  assert_output OK
  kubectl -n "$NS" wait --for=condition=Ready "pod/$first" --timeout="$((TIMEOUT * 2))s" >/dev/null ||
    fail "$first did not come back"
  run on "$first" app GET "missed:$RUN"
  assert_output "written while $first was away"
}

@test "control: with no replica in reach the master refuses writes, then takes them again" {
  # min-replicas-max-lag is 10 s: a replica not heard of for longer no longer
  # counts. Pausing every replica's clients is not enough (replication is
  # not a client command); scaling the replicas away is what a lost replica
  # looks like to the master.
  kubectl -n "$NS" scale statefulset "$STS" --replicas=1 >/dev/null
  # shellcheck disable=SC2317 # called by eventually
  refused() { on "$POD" app SET "lonely:$RUN" x | grep -q NOREPLICAS; }
  local ok=0
  eventually 60 refused || ok=1
  kubectl -n "$NS" scale statefulset "$STS" --replicas=$((NREP + 1)) >/dev/null
  [ "$ok" = 0 ] || fail "the master still took writes with no replica: $(on "$POD" app SET "lonely:$RUN" x)"
  for r in $REPLICAS; do
    kubectl -n "$NS" wait --for=condition=Ready "pod/$r" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 ||
      eventually "$((TIMEOUT * 2))" kubectl -n "$NS" wait --for=condition=Ready "pod/$r" --timeout=5s ||
      fail "$r did not come back"
  done
  eventually "$TIMEOUT" all_connected || fail "the replicas did not reconnect"
  run on "$POD" app SET "lonely:$RUN" "back"
  assert_output OK
}

@test "the master killed comes back with its data and has not emptied its replicas" {
  run on "$POD" app SET "durable:$RUN" "before the kill"
  assert_output OK
  run on "$POD" app WAIT "$NREP" 5000
  # appendfsync everysec: allow the second it may take to reach the disk.
  sleep 2
  remake "$POD" "--grace-period=0 --force" || fail "the master did not come back"
  run on "$POD" app GET "durable:$RUN"
  assert_output "before the kill"
  for r in $REPLICAS; do
    eventually "$TIMEOUT" link_up "$r" || fail "$r did not reconnect"
    run on "$r" app GET "durable:$RUN"
    assert_output "before the kill"
    run on "$r" app GET "repl:$RUN"
    assert_output "from the master $RUN"
  done
}
