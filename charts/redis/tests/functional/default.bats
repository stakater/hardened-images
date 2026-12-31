#!/usr/bin/env bats
# Functional test of charts/redis, scenario default (standalone, the chart's
# defaults with architecture: standalone), story C.3 step 2. Run by the chart
# test (scripts/chart-test.sh through images/redis-8-12/functional/test.sh)
# against the release's pod, TEST_POD, after the install:
#   - as the app user, SET and GET store and read a value, INCR counts;
#   - controls: with no user every command is refused (the default user is
#     off), a wrong password is refused, app may not run CONFIG (no dangerous
#     commands), and probe may not read a key;
#   - persistence: what was written is still there after the pod is deleted
#     and the StatefulSet makes it again on the same volume, and after a kill.
# Passwords are read inside the pod from the users Secret the chart mounts,
# so none is an argument here, in this process or in a log. Every key
# carries a suffix unique to this run, so the test passes a second time in
# the same namespace; with the image replaced by one that does nothing, the
# pod has no redis-cli and every case fails (ADR-010).

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export POD=${TEST_POD:?TEST_POD must name the release pod}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export RUN=$(date +%s)$RANDOM
}

setup() {
  bats_require_minimum_version 1.5.0
  bats_load_library bats-support
  bats_load_library bats-assert
}

# as <user> <command...>: redis-cli in the pod as that user, its password read
# there from the mounted Secret.
as() {
  local user=$1
  shift
  # shellcheck disable=SC2016 # expanded by the pod's shell
  kubectl -n "$NS" exec "$POD" -c redis -- sh -c \
    'u=$1; shift; REDISCLI_AUTH=$(cat "/etc/redis/users/$u") exec "${REDIS_CLI:-redis-cli}" --no-auth-warning --user "$u" "$@"' as "$user" "$@"
}
# nobody <command...>: redis-cli in the pod with no user at all.
nobody() { kubectl -n "$NS" exec "$POD" -c redis -- sh -c 'unset REDISCLI_AUTH; exec "${REDIS_CLI:-redis-cli}" "$@"' cli "$@"; }

# restart [--grace-period=0 --force]: delete the pod; the StatefulSet makes it
# again on the same claim. Waits until the new pod is Ready.
restart() {
  local uid
  uid=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.metadata.uid}')
  # shellcheck disable=SC2086 # the extra flags, split on purpose
  kubectl -n "$NS" delete pod "$POD" --wait=false ${1:-} >/dev/null
  local deadline=$(($(date +%s) + TIMEOUT * 2))
  until [ "$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.metadata.uid}' 2>/dev/null)" != "$uid" ] &&
    kubectl -n "$NS" wait --for=condition=Ready "pod/$POD" --timeout=5s >/dev/null 2>&1; do
    [ "$(date +%s)" -lt "$deadline" ] || {
      kubectl -n "$NS" get pod "$POD" -o wide >&2 || true
      return 1
    }
    sleep 2
  done
}

@test "as app, SET and GET store and read a value, and INCR counts" {
  run as app SET "greeting:$RUN" "hello from $RUN"
  assert_success
  assert_output OK
  run as app GET "greeting:$RUN"
  assert_output "hello from $RUN"
  as app INCR "counter:$RUN" >/dev/null
  run as app INCR "counter:$RUN"
  assert_output 2
}

@test "control: with no user, every command is refused (the default user is off)" {
  run nobody GET "greeting:$RUN"
  assert_output --partial NOAUTH
  refute_output --partial "hello from $RUN"
}

@test "control: a wrong password is refused" {
  # shellcheck disable=SC2016 # expanded by the pod's shell
  run kubectl -n "$NS" exec "$POD" -c redis -- sh -c 'REDISCLI_AUTH=not-the-password exec "${REDIS_CLI:-redis-cli}" --no-auth-warning --user app GET "$1"' x "greeting:$RUN"
  assert_output --partial WRONGPASS
  refute_output --partial "hello from $RUN"
}

@test "control: app may not run a dangerous command (CONFIG)" {
  run as app CONFIG GET appendonly
  assert_output --partial NOPERM
}

@test "control: probe may PING but not read a key" {
  run as probe PING
  assert_output PONG
  run as probe GET "greeting:$RUN"
  assert_output --partial NOPERM
}

@test "admin sees the durability the chart sets: AOF every second" {
  run as admin CONFIG GET appendfsync
  assert_line --index 1 everysec
  run as admin CONFIG GET appendonly
  assert_line --index 1 yes
}

@test "what was written is still there after the pod is made again" {
  restart || fail "the pod did not come back"
  run as app GET "greeting:$RUN"
  assert_output "hello from $RUN"
  run as app GET "counter:$RUN"
  assert_output 2
}

@test "and after the pod is killed" {
  run as app SET "late:$RUN" "written before the kill"
  assert_output OK
  # appendfsync everysec: allow the second it may take to reach the disk.
  sleep 2
  restart "--grace-period=0 --force" || fail "the pod did not come back after being killed"
  run as app GET "late:$RUN"
  assert_output "written before the kill"
}
