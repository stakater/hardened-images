#!/bin/sh
# helm test (charts/redis): through the client Service, as REDIS_USER (the app
# user, its password REDISCLI_AUTH from the users Secret), a value is written,
# read back and removed. With authentication on, a client with no user must be
# refused. Checks what Redis does, not only that it answers.
set -eu

host=${REDIS_HOST:?REDIS_HOST must be set}
port=${REDIS_PORT:-6379}
key="helm-test:$(date +%s):$$"
fail() {
  echo "FAIL - $*" >&2
  exit 1
}
cli() {
  if [ -n "${REDIS_USER:-}" ]; then
    redis-cli -h "$host" -p "$port" --no-auth-warning --user "$REDIS_USER" "$@"
  else
    redis-cli -h "$host" -p "$port" "$@"
  fi
}

[ "$(cli SET "$key" written-by-helm-test)" = OK ] || fail "SET was not accepted"
[ "$(cli GET "$key")" = written-by-helm-test ] || fail "GET did not return what SET wrote"
echo "ok   - ${REDIS_USER:-no user}: SET and GET through $host:$port"
if [ -n "${REDIS_USER:-}" ]; then
  out=$(env -u REDISCLI_AUTH redis-cli -h "$host" -p "$port" GET "$key" 2>&1) || true
  case $out in
    *NOAUTH*) echo "ok   - a client with no user is refused" ;;
    *) fail "a client with no user was not refused: $out" ;;
  esac
fi
cli DEL "$key" >/dev/null
