#!/bin/sh
# The startup, liveness and readiness probes of a Redis pod (charts/redis):
# one PING, as REDIS_PROBE_USER when authentication is on. Its password is
# REDISCLI_AUTH, from the users Secret by reference, so it is never an
# argument (R9).
#   probe.sh ready   only PONG
#   probe.sh alive   PONG, or LOADING (the server is reading its data in)
set -eu

mode=${1:-}
case $mode in ready | alive) ;; *)
  echo "usage: probe.sh ready|alive" >&2
  exit 2
  ;;
esac
if [ -n "${REDIS_PROBE_USER:-}" ]; then
  out=$(redis-cli --no-auth-warning --user "$REDIS_PROBE_USER" -p "${REDIS_PORT:-6379}" PING 2>&1) || true
else
  out=$(redis-cli -p "${REDIS_PORT:-6379}" PING 2>&1) || true
fi
case $mode:$out in
  *:PONG) exit 0 ;;
  alive:*LOADING*) exit 0 ;;
esac
echo "probe ($mode): $out" >&2
exit 1
