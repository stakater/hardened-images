#!/usr/bin/env bats
# Script unit tests of chart/files/prestop.sh (plan C.3 step 4, R13, Checks
# 3): before a Redis pod of architecture sentinel stops, a master asks
# Sentinel to fail over and waits, within its bound, until it is no longer
# master; a replica does nothing.

setup() {
  bats_require_minimum_version 1.5.0
  bats_load_library bats-support
  bats_load_library bats-assert
  S="$BATS_TEST_DIRNAME/../../chart/files/prestop.sh"
  D=$BATS_TEST_TMPDIR
  mkdir -p "$D/bin" "$D/users" "$D/stub/127.0.0.1:6379"
  cp "$BATS_TEST_DIRNAME/lib/redis-cli-stub" "$D/bin/redis-cli"
  printf 'sentinel-secret\n' >"$D/users/sentinel"
  printf 'probe-secret\n' >"$D/users/probe"
  SH=r-sentinel-headless.ns.svc.cluster.local
  export PATH="$D/bin:$PATH" STUB_DIR="$D/stub" USERS_DIR="$D/users" AUTH_ENABLED=true \
    MASTER_SET=mymaster REDIS_PORT=6379 SENTINEL_PORT=26379 PRESTOP_TIMEOUT=3 RETRY_SECONDS=0 \
    SENTINEL_HOSTS="r-sentinel-0.$SH r-sentinel-1.$SH"
  L="$D/stub/127.0.0.1:6379"
}
role() { printf '%s\n' "$1" >"$L/ROLE"; }
# sentinel_takes <n>: Sentinel n answers OK to FAILOVER, and the local pod
# becomes a replica.
sentinel_takes() {
  mkdir -p "$D/stub/r-sentinel-$1.$SH:26379"
  printf "echo OK; echo slave >'%s/ROLE'\n" "$L" >"$D/stub/r-sentinel-$1.$SH:26379/SENTINEL_FAILOVER_mymaster.sh"
}

@test "a replica does nothing and asks no Sentinel" {
  role slave
  run sh "$S"
  assert_success
  run grep -c SENTINEL "$STUB_DIR/log"
  assert_output 0
}

@test "a master asks Sentinel to fail over, and returns once it is a replica" {
  role master
  sentinel_takes 0
  run sh "$S"
  assert_success
  assert_output --partial 'no longer master'
  run cat "$STUB_DIR/log"
  assert_line --partial "r-sentinel-0.$SH:26379 user=sentinel auth=yes SENTINEL FAILOVER mymaster"
}

@test "a Sentinel that does not answer is skipped for the next" {
  role master
  sentinel_takes 1
  run sh "$S"
  assert_success
  assert_output --partial 'no longer master'
}

@test "with no Sentinel to fail over, it gives up within its bound and lets the pod stop" {
  role master
  start=$(date +%s)
  run sh "$S"
  assert_success
  assert_output --partial 'no Sentinel'
  [ $(($(date +%s) - start)) -le 5 ]
}

@test "a failover that never happens is waited for only until the bound" {
  role master
  mkdir -p "$D/stub/r-sentinel-0.$SH:26379"
  printf 'OK\n' >"$D/stub/r-sentinel-0.$SH:26379/SENTINEL_FAILOVER_mymaster"
  start=$(date +%s)
  run sh "$S"
  assert_success
  assert_output --partial 'still master'
  [ $(($(date +%s) - start)) -le 6 ]
}

@test "no password is printed" {
  role master
  sentinel_takes 0
  run sh "$S"
  refute_output --partial secret
}

@test "on the Valkey image (valkey-cli, no awk), a master still hands over" {
  load lib/valkey-image
  valkey_image "$D/bin"
  role master
  sentinel_takes 0
  run sh "$S"
  assert_success
  run grep -c 'SENTINEL FAILOVER mymaster' "$STUB_DIR/log"
  assert_output 1
}
