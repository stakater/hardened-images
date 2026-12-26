#!/usr/bin/env bats
# Script unit tests of chart/files/helm-test.sh against a stubbed redis-cli
# that behaves like a Redis with ACL users: the app user may SET and GET; a
# client with no user is refused.

setup() {
  bats_require_minimum_version 1.5.0
  bats_load_library bats-support
  bats_load_library bats-assert
  T="$BATS_TEST_DIRNAME/../../chart/files/helm-test.sh"
  B="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$B"
  cat >"$B/redis-cli" <<'STUB'
#!/bin/sh
user=""
while [ $# -gt 0 ]; do
  case $1 in -h | -p) shift 2 ;; --user) user=$2; shift 2 ;; --no-auth-warning) shift ;; *) break ;; esac
done
if [ -z "$user" ] && [ "${STUB_OPEN:-}" != 1 ]; then echo "NOAUTH Authentication required."; exit 0; fi
case $1 in
  SET) echo "$3" >"$STUB_STORE"; echo OK ;;
  GET) cat "$STUB_STORE" 2>/dev/null || echo ;;
  DEL) rm -f "$STUB_STORE"; echo 1 ;;
  PING) echo PONG ;;
esac
STUB
  chmod +x "$B/redis-cli"
  export PATH="$B:$PATH" REDIS_HOST=r REDIS_PORT=6379 STUB_STORE="$BATS_TEST_TMPDIR/store"
}

@test "as the app user, a value is written, read back and removed; no user is refused" {
  REDIS_USER=app REDISCLI_AUTH=x run sh "$T"
  assert_success
  [ ! -e "$STUB_STORE" ]
}

@test "a server that lets a client with no user in fails the test" {
  STUB_OPEN=1 REDIS_USER=app REDISCLI_AUTH=x run sh "$T"
  assert_failure
  assert_output --partial "no user"
}

@test "a server that does not store the value fails the test" {
  STUB_STORE=/nonexistent/dir/store REDIS_USER=app REDISCLI_AUTH=x run sh "$T"
  assert_failure
}

@test "with authentication off it writes and reads as no user" {
  STUB_OPEN=1 run sh "$T"
  assert_success
}
