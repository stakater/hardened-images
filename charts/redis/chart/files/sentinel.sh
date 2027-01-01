#!/bin/sh
# Writes sentinel.conf on the Sentinel's own volume (charts/redis,
# architecture sentinel, plan C.3 R4 and R9), in the init container
# "sentinel-config", before redis-sentinel starts.
#
# The first time (no sentinel monitor line in CONF) it chooses the master to
# monitor: the one another Sentinel names, else a Redis pod that reports role
# master, else ordinal 0 (the first of REDIS_HOSTS), the same choice
# files/bootstrap.sh makes. After that it keeps what Sentinel itself wrote
# (the master after a failover, the epochs, the known replicas and
# Sentinels) and writes again only the chart's settings and the credentials,
# so a changed setting or password takes effect at the next start.
#
# Hostnames throughout (resolve-hostnames, announce-hostnames, announce-ip
# this pod's DNS name): an identity that survives a new pod IP.
# Credentials: Sentinel's own users from ACL_RULES, each password as its
# SHA-256 (ACL_SCRIPT, files/acl.sh). The sentinel user's password is in the
# file twice, as auth-pass (Sentinel to Redis) and sentinel-pass (Sentinel to
# Sentinel), because Sentinel must send it; the file is readable by its
# owner only.
set -eu
# The client: redis-cli, or valkey-cli on the Valkey image (REDIS_CLI, set by
# the chart from image.flavor).
CLI=${REDIS_CLI:-redis-cli}

conf=${CONF:?CONF must name sentinel.conf}
self=${POD_HOST:?POD_HOST must be the stable DNS name of this pod}
set_name=${MASTER_SET:?MASTER_SET must be set}
users=${USERS_DIR:-/etc/redis/users}
rport=${REDIS_PORT:-6379}
sport=${SENTINEL_PORT:-26379}
auth=${AUTH_ENABLED:-true}
quorum=${QUORUM:?QUORUM must be set}

secret() {
  [ -f "$users/$1" ] || {
    echo "sentinel-config: the users Secret has no key $1" >&2
    exit 1
  }
  cat "$users/$1"
}
ask() {
  u=$1 h=$2 p=$3
  shift 3
  if [ "$auth" = true ]; then
    REDISCLI_AUTH=$(secret "$u") "$CLI" --no-auth-warning -t 2 -h "$h" -p "$p" --user "$u" "$@" 2>/dev/null
  else
    "$CLI" -t 2 -h "$h" -p "$p" "$@" 2>/dev/null
  fi
}

if [ "$auth" = true ]; then
  spw=$(secret sentinel)
  case $spw in '' | *[[:space:]]*)
    echo "sentinel-config: the password of user sentinel is empty or holds white space" >&2
    exit 1
    ;;
  esac
fi

umask 077
dir=$(dirname "$conf")
tmp="$conf.tmp.$$"
monitor=""
if [ -f "$conf" ] && grep -q '^sentinel monitor ' "$conf"; then
  # Sentinel's own line, with the quorum the chart sets now.
  # Its words, with no awk: the Valkey image has none (C.4 step 3a).
  # shellcheck disable=SC2046
  set -- $(grep '^sentinel monitor ' "$conf" | head -n 1)
  monitor="$1 $2 $3 $4 $5 $quorum"
  echo "sentinel-config: keeping the state Sentinel wrote ($4 is master)"
else
  master=""
  for s in ${SENTINEL_HOSTS:-}; do
    [ "$s" != "$self" ] || continue
    a=$(ask app "$s" "$sport" SENTINEL get-master-addr-by-name "$set_name" | head -n 1) || a=""
    case $a in '' | ERR* | NOAUTH* | WRONGPASS* | NOPERM* | *' '*) ;; *)
      master=$a
      echo "sentinel-config: Sentinel $s names $master as master"
      break
      ;;
    esac
  done
  if [ -z "$master" ]; then
    for h in ${REDIS_HOSTS:-}; do
      if [ "$(ask probe "$h" "$rport" ROLE | head -n 1)" = master ]; then
        master=$h
        echo "sentinel-config: $h reports role master"
        break
      fi
    done
  fi
  if [ -z "$master" ]; then
    # shellcheck disable=SC2086 # the first of the list, on purpose
    set -- ${REDIS_HOSTS:?REDIS_HOSTS must list the Redis pods}
    master=$1
    echo "sentinel-config: nobody knows a master yet; monitoring ordinal 0, $master"
  fi
  monitor="sentinel monitor $set_name $master $rport $quorum"
fi

{
  echo "# Written by files/sentinel.sh at each start; below it, what Sentinel wrote."
  echo "port $sport"
  # Protected mode refuses every other pod when the default user needs no
  # password: with authentication off, and with anonymous discovery, whose
  # default user may only ask where the master is (its ACL) and only from the
  # pods the NetworkPolicy admits. Harbor sends Sentinel no password (C.4
  # step 4: protected mode closed its connections, run 53029513100).
  if [ "$auth" = true ] && [ "${ANONYMOUS_DISCOVERY:-false}" != true ]; then echo "protected-mode yes"; else echo "protected-mode no"; fi
  echo "dir $dir"
  echo "sentinel resolve-hostnames yes"
  echo "sentinel announce-hostnames yes"
  echo "sentinel announce-ip $self"
  echo "sentinel announce-port $sport"
  if [ "$auth" = true ]; then
    ACL_RULES=${ACL_RULES:?ACL_RULES must name the user rules of Sentinel} ACL_FILE="$tmp.users" USERS_DIR="$users" \
      sh "${ACL_SCRIPT:-/etc/redis/scripts/acl.sh}" >/dev/null
    cat "$tmp.users"
    rm -f "$tmp.users"
    echo "sentinel sentinel-user sentinel"
    echo "sentinel sentinel-pass $spw"
  fi
  echo "$monitor"
  echo "sentinel down-after-milliseconds $set_name ${DOWN_AFTER:?DOWN_AFTER must be set}"
  echo "sentinel failover-timeout $set_name ${FAILOVER_TIMEOUT:?FAILOVER_TIMEOUT must be set}"
  echo "sentinel parallel-syncs $set_name ${PARALLEL_SYNCS:-1}"
  if [ "$auth" = true ]; then
    echo "sentinel auth-user $set_name sentinel"
    echo "sentinel auth-pass $set_name $spw"
  fi
  if [ -f "$conf" ]; then
    # What Sentinel wrote, without what is written above.
    grep -vE '^(# Written by files/sentinel.sh|port |dir |bind |protected-mode |user |sentinel (resolve-hostnames|announce-hostnames|announce-ip|announce-port|sentinel-user|sentinel-pass|monitor|down-after-milliseconds|failover-timeout|parallel-syncs|auth-user|auth-pass) )' "$conf" || true
  fi
} >"$tmp"
mv "$tmp" "$conf"
echo "sentinel-config: wrote $conf"
