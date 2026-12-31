#!/bin/sh
# The startup, liveness and readiness probes of a Redis pod (charts/redis):
# one PING, as REDIS_PROBE_USER when authentication is on. Its password is
# REDISCLI_AUTH, from the users Secret by reference, so it is never an
# argument (R9).
#   probe.sh ready   only PONG, and a replica only with its link to the
#                    master up (synced): the read Service sends it no client
#                    before it has the data, and helm test does not write
#                    before the master's min-replicas-to-write can be met
#   probe.sh alive   PONG, or LOADING (the server is reading its data in)
set -eu
# The client: redis-cli, or valkey-cli on the Valkey image (REDIS_CLI, set by
# the chart from image.flavor).
CLI=${REDIS_CLI:-redis-cli}

mode=${1:-}
case $mode in ready | alive) ;; *)
  echo "usage: probe.sh ready|alive" >&2
  exit 2
  ;;
esac
cli() {
  if [ -n "${REDIS_PROBE_USER:-}" ]; then
    "$CLI" --no-auth-warning --user "$REDIS_PROBE_USER" -p "${REDIS_PORT:-6379}" "$@" 2>&1
  else
    "$CLI" -p "${REDIS_PORT:-6379}" "$@" 2>&1
  fi
}
out=$(cli PING) || true
case $mode:$out in
  alive:PONG) exit 0 ;;
  alive:*LOADING*) exit 0 ;;
  ready:PONG)
    info=$(cli INFO replication | tr -d '\r') || true
    case $info in
      *role:slave*)
        case $info in *master_link_status:up*) exit 0 ;; esac
        echo "probe (ready): a replica whose link to the master is down (not synced yet, or the master is away)" >&2
        exit 1
        ;;
    esac
    exit 0
    ;;
esac
echo "probe ($mode): $out" >&2
exit 1
