#!/bin/sh
# Decides, before redis-server starts, whether this Redis pod is the master
# or a replica, and of whom (charts/redis, architecture sentinel, plan C.3
# R5), in the init container "bootstrap". It writes OUT_CONF: BASE_CONF (the
# chart's redis.conf) and this pod's lines. The file is writable, because
# Sentinel rewrites the configuration (CONFIG REWRITE) when it reconfigures a
# pod; it is in memory and written again at every start.
#
# The rule, in this order, so that two masters are never chosen:
#   1. Ask every Sentinel which master it monitors, for up to SENTINEL_WAIT
#      seconds until one answers. A strict majority of the answers naming the
#      same master M decides: this pod is master if M is this pod, else a
#      replica of M.
#   2. Otherwise, a peer that answers ROLE with master is followed.
#   3. Otherwise ordinal 0 is master (owner, 2026-12-25: "accept ordinal 0
#      for the Redis chart"; with no Sentinel state, writes ordinal 0 never
#      received are lost). No other pod can start first: a
#      replica never starts before it knows a master, and in a full stop with
#      no Sentinel state every pod waits here, so ordinal 0 is the one that
#      may. Every other ordinal retries 2 until PEER_WAIT seconds have passed,
#      then fails; the kubelet runs it again. It never promotes itself.
#
# POD_NAME, POD_HOST: this pod's name and stable DNS name.
# REDIS_HOSTS, SENTINEL_HOSTS: every Redis pod's and Sentinel's DNS name.
# AUTH_ENABLED: true, and Sentinels are asked as the app user, peers as the
#   probe user, each password from USERS_DIR by REDISCLI_AUTH only; every pod
#   gets masteruser/masterauth (the replication user), so that a master
#   Sentinel demotes can sync with the new one.
set -eu
# The client: redis-cli, or valkey-cli on the Valkey image (REDIS_CLI, set by
# the chart from image.flavor).
CLI=${REDIS_CLI:-redis-cli}

pod=${POD_NAME:?POD_NAME must be set (the downward API, metadata.name)}
self=${POD_HOST:?POD_HOST must be the stable DNS name of this pod}
out=${OUT_CONF:?OUT_CONF must name the configuration to write}
base=${BASE_CONF:?BASE_CONF must name the redis.conf of the chart}
set_name=${MASTER_SET:?MASTER_SET must be set}
users=${USERS_DIR:-/etc/redis/users}
rport=${REDIS_PORT:-6379}
sport=${SENTINEL_PORT:-26379}
retry=${RETRY_SECONDS:-2}
auth=${AUTH_ENABLED:-true}
ordinal=${pod##*-}
case $ordinal in '' | *[!0-9]*)
  echo "bootstrap: pod name $pod does not end in an ordinal (-<n>)" >&2
  exit 1
  ;;
esac

# secret <user>: that user's password, or fail naming the key.
secret() {
  [ -f "$users/$1" ] || {
    echo "bootstrap: the users Secret has no key $1" >&2
    exit 1
  }
  cat "$users/$1"
}
# ask <user> <host> <port> <command...>: one command, with a short timeout.
ask() {
  u=$1 h=$2 p=$3
  shift 3
  if [ "$auth" = true ]; then
    REDISCLI_AUTH=$(secret "$u") "$CLI" --no-auth-warning -t 2 -h "$h" -p "$p" --user "$u" "$@" 2>/dev/null
  else
    "$CLI" -t 2 -h "$h" -p "$p" "$@" 2>/dev/null
  fi
}
now() { date +%s; }

# 1. The Sentinels.
master=""
deadline=$(($(now) + ${SENTINEL_WAIT:-30}))
while :; do
  answers=""
  for s in ${SENTINEL_HOSTS:-}; do
    a=$(ask app "$s" "$sport" SENTINEL get-master-addr-by-name "$set_name" | head -n 1) || a=""
    case $a in '' | ERR* | NOAUTH* | WRONGPASS* | NOPERM* | *' '*) ;; *) answers="$answers$a
" ;; esac
  done
  [ -z "$answers" ] && [ "$(now)" -lt "$deadline" ] || break
  sleep "$retry"
done
if [ -n "$answers" ]; then
  n=$(printf '%s' "$answers" | grep -c .)
  top=$(printf '%s' "$answers" | sort | uniq -c | sort -rn | head -n 1)
  # "<count> <host>" into its two words: no awk, the Valkey image has none.
  # shellcheck disable=SC2086
  set -- $top
  count=$1
  if [ $((count * 2)) -gt "$n" ]; then
    master=$2
    echo "bootstrap: $count of $n Sentinels that answered name $master as master"
  else
    echo "bootstrap: the $n Sentinels that answered do not agree on a master; asking the peers"
  fi
else
  echo "bootstrap: no Sentinel knows a master; asking the peers"
fi

# 2 and 3. The peers, then ordinal 0.
if [ -z "$master" ]; then
  deadline=$(($(now) + ${PEER_WAIT:-120}))
  while :; do
    for h in ${REDIS_HOSTS:-}; do
      [ "$h" != "$self" ] || continue
      r=$(ask probe "$h" "$rport" ROLE | head -n 1) || r=""
      if [ "$r" = master ]; then
        master=$h
        echo "bootstrap: peer $h reports role master"
        break
      fi
    done
    [ -z "$master" ] || break
    if [ "$ordinal" = 0 ]; then
      master=$self
      echo "bootstrap: no master known anywhere, and this is ordinal 0"
      break
    fi
    if [ "$(now)" -ge "$deadline" ]; then
      echo "bootstrap: no master known by any Sentinel or peer; ordinal $ordinal never promotes itself, so it stops here and the kubelet starts it again" >&2
      exit 1
    fi
    sleep "$retry"
  done
fi

umask 077
tmp="$out.tmp.$$"
{
  cat "$base"
  printf '\n# This pod (files/bootstrap.sh)\n'
  printf 'replica-announce-ip %s\n' "$self"
  printf 'replica-announce-port %s\n' "$rport"
  if [ "$master" != "$self" ]; then
    printf 'replicaof %s %s\n' "$master" "$rport"
  fi
} >"$tmp"
if [ "$auth" = true ]; then
  pw=$(secret replication) || { rm -f "$tmp"; exit 1; }
  case $pw in '' | *[[:space:]]*)
    rm -f "$tmp"
    echo "bootstrap: the password of user replication is empty or holds white space" >&2
    exit 1
    ;;
  esac
  printf 'masteruser replication\nmasterauth %s\n' "$pw" >>"$tmp"
fi
mv "$tmp" "$out"
if [ "$master" = "$self" ]; then
  echo "bootstrap: $pod starts as master"
else
  echo "bootstrap: $pod starts as a replica of $master"
fi
