#!/usr/bin/env bats
# Functional test for Redis 8.12 (ADR-010, Jira SA-10461). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# after smoke/deploy.sh, in the same namespace.
#
# Proves the image does Redis's main jobs. Each run starts its own pods from
# TEST_IMAGE (functional/redis.bash, redis_pod), under restricted pod
# security with no route to the internet, so the smoke test's mutation
# (TEST_IMAGE replaced by one that does nothing) makes every case fail:
#   - with a password set, SET and GET store and read a value, INCR counts,
#     and a key with a time to live expires;
#   - controls: without the password every command is refused (NOAUTH), and
#     a wrong password is refused (WRONGPASS);
#   - persistence: with the append-only file on a volume that outlives the
#     pod, what was written is still there after a clean restart, and after
#     the pod is killed with no chance to write anything out;
#   - replication: a second pod started as a replica of the first follows
#     it (what the primary writes is read on the replica), and refuses a
#     write of its own (READONLY);
#   - vector sets, which 8.12 builds into the server: VADD stores vectors and
#     VSIM returns the nearest first.
# Every pod, claim and key carries a suffix unique to this run, so the test
# can run again in the same namespace (scripts/smoke-test.sh does, T.2).
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=$(date +%s)$RANDOM
  # Test-only password, for this run's pods; nothing outside them uses it.
  export RUN POD=redis-$RUN REPLICA=redis-replica-$RUN PASS="test-only-$RUN"
  # shellcheck source=images/redis-8-12/functional/redis.bash
  . "$BATS_TEST_DIRNAME/redis.bash"
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: $POD
  labels:
    stakater.com/functional: redis-$RUN
spec:
  accessModes: [ReadWriteOnce]
  resources:
    requests:
      storage: 1Gi
YAML
  # The append-only file, fsynced on every write, so a kill loses nothing.
  redis_pod "$NS" "$POD" "redis-$RUN" "$IMAGE" "$POD" \
    redis-server --requirepass "$PASS" --appendonly yes --appendfsync always
}

teardown_file() {
  # Wait until they are gone: the smoke test's mutation step replaces the
  # image in every pod still in the namespace.
  kubectl -n "$NS" delete pod -l "stakater.com/functional=redis-$RUN" --ignore-not-found --wait=true --timeout=90s >/dev/null 2>&1 || true
  kubectl -n "$NS" delete pvc -l "stakater.com/functional=redis-$RUN" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_require_minimum_version 1.5.0
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  # shellcheck source=images/redis-8-12/functional/redis.bash
  . "$BATS_TEST_DIRNAME/redis.bash"
}

# One command with the password, on the primary or another pod.
cli() { redis_cli "$NS" "$POD" -a "$PASS" --no-auth-warning "$@"; }
cli_on() {
  local pod=$1
  shift
  redis_cli "$NS" "$pod" -a "$PASS" --no-auth-warning "$@"
}
restart() { # restart [extra arguments for kubectl delete]
  restart_pod "$NS" "$POD" "$((TIMEOUT * 2))" "${1:-}" || {
    kubectl -n "$NS" logs "$POD" --tail=15 >&2 || true
    return 1
  }
}
replica_up() {
  cli_on "$REPLICA" INFO replication | tr -d '\r' | grep -qx 'master_link_status:up'
}
replica_has() { # <key> <value>
  [ "$(cli_on "$REPLICA" GET "$1" | tr -d '\r')" = "$2" ]
}

@test "SET and GET store and read a value, INCR counts, and a key with a time to live expires" {
  run cli SET "greeting:$RUN" "hello from $RUN"
  assert_success
  assert_output OK
  run cli GET "greeting:$RUN"
  assert_output "hello from $RUN"
  cli INCR "counter:$RUN" >/dev/null
  run cli INCR "counter:$RUN"
  assert_output 2
  run cli SET "short:$RUN" gone PX 1500
  assert_output OK
  run cli EXISTS "short:$RUN"
  assert_output 1
  sleep 3
  run cli EXISTS "short:$RUN"
  assert_output 0
}

@test "control: without the password every command is refused" {
  run redis_cli "$NS" "$POD" GET "greeting:$RUN"
  assert_output --partial NOAUTH
  refute_output --partial "hello from $RUN"
}

@test "control: a wrong password is refused" {
  run redis_cli "$NS" "$POD" -a "not-$PASS" --no-auth-warning GET "greeting:$RUN"
  assert_output --partial WRONGPASS
  refute_output --partial "hello from $RUN"
}

@test "what was written is still there after a clean restart" {
  restart || fail "Redis did not come back after being stopped"
  run cli GET "greeting:$RUN"
  assert_output "hello from $RUN"
  run cli GET "counter:$RUN"
  assert_output 2
}

@test "and after being killed" {
  run cli SET "late:$RUN" "written just before the kill"
  assert_output OK
  restart "--grace-period=0 --force" || fail "Redis did not come back after being killed"
  run cli GET "late:$RUN"
  assert_output "written just before the kill"
  run cli GET "greeting:$RUN"
  assert_output "hello from $RUN"
}

@test "a replica follows the primary, and refuses a write of its own" {
  ip=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.podIP}')
  [ -n "$ip" ] || fail "the primary has no pod IP"
  redis_pod "$NS" "$REPLICA" "redis-$RUN" "$IMAGE" "" \
    redis-server --requirepass "$PASS" --masterauth "$PASS" --replicaof "$ip" 6379 ||
    fail "the replica did not start"
  eventually "$TIMEOUT" replica_up || {
    cli_on "$REPLICA" INFO replication
    fail "the replica's link to the primary never came up"
  }
  # What the primary had before the replica started (the full sync) ...
  eventually 30 replica_has "greeting:$RUN" "hello from $RUN" || fail "the replica does not have what the primary held"
  # ... and what it writes after (the replication stream).
  run cli SET "after:$RUN" "streamed"
  assert_output OK
  eventually 30 replica_has "after:$RUN" streamed || fail "the replica did not receive a write made after it joined"
  run cli_on "$REPLICA" SET "own:$RUN" refused
  assert_output --partial READONLY
}

@test "vector sets: VADD stores vectors and VSIM returns the nearest first" {
  run cli VADD "vec:$RUN" VALUES 3 1 0 0 east
  assert_output 1
  cli VADD "vec:$RUN" VALUES 3 0 1 0 north >/dev/null
  cli VADD "vec:$RUN" VALUES 3 -1 0 0 west >/dev/null
  run cli VCARD "vec:$RUN"
  assert_output 3
  run cli VSIM "vec:$RUN" VALUES 3 0.9 0.1 0 COUNT 2
  assert_success
  assert_line --index 0 east
  assert_line --index 1 north
}
