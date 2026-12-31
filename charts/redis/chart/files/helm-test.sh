#!/bin/sh
# helm test (charts/redis): through the client Service (with Sentinel, the
# master the Sentinel Service names), as REDIS_USER (the app
# user, its password REDISCLI_AUTH from the users Secret), a value is written,
# read back and removed. With authentication on, a client with no user must be
# refused. Checks what Redis does, not only that it answers.
set -eu
# The client: redis-cli, or valkey-cli on the Valkey image (REDIS_CLI, set by
# the chart from image.flavor).
CLI=${REDIS_CLI:-redis-cli}

port=${REDIS_PORT:-6379}
if [ -n "${SENTINEL_HOST:-}" ]; then
  # architecture sentinel: no master Service (R7). Ask the Sentinel Service,
  # as a Sentinel-aware client does, and use the master it names.
  set_name=${MASTER_SET:?MASTER_SET must be set with SENTINEL_HOST}
  if [ -n "${REDIS_USER:-}" ]; then
    host=$("$CLI" -h "$SENTINEL_HOST" -p "${SENTINEL_PORT:-26379}" --no-auth-warning --user "$REDIS_USER" SENTINEL get-master-addr-by-name "$set_name" | head -n 1)
  else
    host=$("$CLI" -h "$SENTINEL_HOST" -p "${SENTINEL_PORT:-26379}" SENTINEL get-master-addr-by-name "$set_name" | head -n 1)
  fi
  case $host in '' | *' '*)
    echo "FAIL - Sentinel $SENTINEL_HOST names no master for $set_name: $host" >&2
    exit 1
    ;;
  esac
  echo "ok   - Sentinel $SENTINEL_HOST names $host as master"
else
  host=${REDIS_HOST:?REDIS_HOST must be set}
fi
key="helm-test:$(date +%s):$$"
fail() {
  echo "FAIL - $*" >&2
  exit 1
}
cli() {
  if [ -n "${REDIS_USER:-}" ]; then
    "$CLI" -h "$host" -p "$port" --no-auth-warning --user "$REDIS_USER" "$@"
  else
    "$CLI" -h "$host" -p "$port" "$@"
  fi
}

[ "$(cli SET "$key" written-by-helm-test)" = OK ] || fail "SET was not accepted"
[ "$(cli GET "$key")" = written-by-helm-test ] || fail "GET did not return what SET wrote"
echo "ok   - ${REDIS_USER:-no user}: SET and GET through $host:$port"
if [ -n "${REDIS_USER:-}" ]; then
  out=$(env -u REDISCLI_AUTH "$CLI" -h "$host" -p "$port" GET "$key" 2>&1) || true
  case $out in
    *NOAUTH*) echo "ok   - a client with no user is refused" ;;
    *) fail "a client with no user was not refused: $out" ;;
  esac
fi
cli DEL "$key" >/dev/null
