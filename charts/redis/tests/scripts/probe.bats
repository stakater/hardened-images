#!/usr/bin/env bats
# Script unit tests of chart/files/probe.sh against a stubbed redis-cli: what
# each reply means for readiness and liveness, and that it authenticates.

setup() {
  bats_require_minimum_version 1.5.0
  bats_load_library bats-support
  bats_load_library bats-assert
  PROBE="$BATS_TEST_DIRNAME/../../chart/files/probe.sh"
  B="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$B"
  # The stub prints REPLY (INFO_REPLY for INFO), and records its arguments
  # and REDISCLI_AUTH.
  printf '#!/bin/sh\necho "$*" >"%s/args"\necho "${REDISCLI_AUTH:-}" >"%s/auth"\ncase " $* " in *" INFO "*) printf "%%b\\n" "${INFO_REPLY:-}" ;; *) echo "$REPLY" ;; esac\n' "$BATS_TEST_TMPDIR" "$BATS_TEST_TMPDIR" >"$B/redis-cli"
  chmod +x "$B/redis-cli"
  export PATH="$B:$PATH"
  unset REDIS_PROBE_USER
}

@test "PONG is ready and alive" {
  REPLY=PONG run sh "$PROBE" ready
  assert_success
  REPLY=PONG run sh "$PROBE" alive
  assert_success
}

@test "loading the data is alive but not ready" {
  REPLY='LOADING Redis is loading the dataset in memory' run sh "$PROBE" alive
  assert_success
  REPLY='LOADING Redis is loading the dataset in memory' run sh "$PROBE" ready
  assert_failure
}

@test "an authentication error is neither ready nor alive, and says so" {
  REPLY='WRONGPASS invalid username-password pair' run sh "$PROBE" ready
  assert_failure
  assert_output --partial WRONGPASS
  REPLY='NOAUTH Authentication required.' run sh "$PROBE" alive
  assert_failure
}

@test "no answer at all is neither" {
  REPLY='Could not connect to Redis at 127.0.0.1:6379: Connection refused' run sh "$PROBE" alive
  assert_failure
}

@test "it authenticates as REDIS_PROBE_USER, the password left in the environment" {
  REDIS_PROBE_USER=probe REDISCLI_AUTH=s3cret REPLY=PONG run sh "$PROBE" ready
  assert_success
  run cat "$BATS_TEST_TMPDIR/args"
  assert_output --partial '--user probe'
  refute_output --partial s3cret
  run cat "$BATS_TEST_TMPDIR/auth"
  assert_output s3cret
}

@test "with no probe user it sends no user" {
  REPLY=PONG run sh "$PROBE" ready
  run cat "$BATS_TEST_TMPDIR/args"
  refute_output --partial '--user'
}

@test "a master is ready" {
  INFO_REPLY='# Replication\r\nrole:master\r\nconnected_slaves:2\r' REPLY=PONG run sh "$PROBE" ready
  assert_success
}

@test "a replica whose link to the master is up is ready" {
  INFO_REPLY='# Replication\r\nrole:slave\r\nmaster_link_status:up\r' REPLY=PONG run sh "$PROBE" ready
  assert_success
}

@test "a replica with its link to the master down (not synced) is alive but not ready, and says so" {
  INFO_REPLY='# Replication\r\nrole:slave\r\nmaster_link_status:down\r\nmaster_sync_in_progress:1\r' REPLY=PONG run sh "$PROBE" ready
  assert_failure
  assert_output --partial 'link to the master is down'
  INFO_REPLY='# Replication\r\nrole:slave\r\nmaster_link_status:down\r' REPLY=PONG run sh "$PROBE" alive
  assert_success
}

@test "an unknown mode is a usage error" {
  REPLY=PONG run sh "$PROBE" sometimes
  assert_failure 2
}

@test "on the Valkey image (valkey-cli, no redis-cli) the probe still answers" {
  load lib/valkey-image
  valkey_image "$B"
  REPLY=PONG run sh "$PROBE" ready
  assert_success
  REPLY=PONG run sh "$PROBE" alive
  assert_success
}
