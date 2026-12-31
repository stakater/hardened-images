#!/bin/sh
# The preStop hook of a Redis pod of architecture sentinel (charts/redis,
# plan C.3 R13): a master asks a Sentinel to fail over (SENTINEL FAILOVER)
# and waits until it is no longer master, at most PRESTOP_TIMEOUT seconds,
# so that a rolling update or a drain moves the master before it stops,
# rather than leaving Sentinel to notice it is gone. A replica does nothing.
# It always exits 0: the pod stops either way, and the kubelet only logs a
# failed hook.
#
# SENTINEL_HOSTS: every Sentinel's DNS name. AUTH_ENABLED: true, and the
# Sentinels are asked as the sentinel user, this pod as probe, each password
# by REDISCLI_AUTH only (USERS_DIR).
set -u
# The client: redis-cli, or valkey-cli on the Valkey image (REDIS_CLI, set by
# the chart from image.flavor).
CLI=${REDIS_CLI:-redis-cli}

users=${USERS_DIR:-/etc/redis/users}
set_name=${MASTER_SET:?MASTER_SET must be set}
rport=${REDIS_PORT:-6379}
sport=${SENTINEL_PORT:-26379}
retry=${RETRY_SECONDS:-1}
auth=${AUTH_ENABLED:-true}
deadline=$(($(date +%s) + ${PRESTOP_TIMEOUT:-25}))

ask() {
  u=$1 h=$2 p=$3
  shift 3
  if [ "$auth" = true ]; then
    REDISCLI_AUTH=$(cat "$users/$u" 2>/dev/null) "$CLI" --no-auth-warning -t 2 -h "$h" -p "$p" --user "$u" "$@" 2>/dev/null
  else
    "$CLI" -t 2 -h "$h" -p "$p" "$@" 2>/dev/null
  fi
}
role() { ask probe 127.0.0.1 "$rport" ROLE | head -n 1; }

[ "$(role)" = master ] || exit 0
asked=""
while [ -z "$asked" ] && [ "$(date +%s)" -lt "$deadline" ]; do
  for s in ${SENTINEL_HOSTS:-}; do
    if [ "$(ask sentinel "$s" "$sport" SENTINEL FAILOVER "$set_name" | head -n 1)" = OK ]; then
      asked=$s
      echo "prestop: Sentinel $s is failing over from this master"
      break
    fi
  done
  [ -n "$asked" ] || sleep "$retry"
done
if [ -z "$asked" ]; then
  echo "prestop: no Sentinel took the failover; stopping as master, Sentinel will fail over when it sees the pod gone" >&2
  exit 0
fi
while [ "$(date +%s)" -lt "$deadline" ]; do
  if [ "$(role)" != master ]; then
    echo "prestop: no longer master"
    exit 0
  fi
  sleep "$retry"
done
echo "prestop: still master after ${PRESTOP_TIMEOUT:-25}s; stopping anyway" >&2
exit 0
