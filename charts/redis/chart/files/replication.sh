#!/bin/sh
# Writes a pod's replication settings (charts/redis, architecture
# replication, plan C.3 step 3), in the init container "replication", into
# the in-memory file redis.conf includes.
#
# POD_NAME: this pod's name, <statefulset>-<ordinal>. Ordinal 0 is the
#   master: the file says so and holds nothing else. Every other ordinal is a
#   replica of MASTER_HOST:MASTER_PORT, ordinal 0's stable headless-DNS name.
# AUTH_ENABLED: true, and a replica authenticates to the master as the
#   replication user (+psync +replconf +ping only), its password read from
#   USERS_DIR/replication (the users Secret).
# OUT_FILE: written here, readable by its owner only. The password is in it
#   because Redis must send it (masterauth); it is in no ConfigMap, argument
#   or log, and the file is in memory only.
set -eu

pod=${POD_NAME:?POD_NAME must be set (the downward API, metadata.name)}
out=${OUT_FILE:?OUT_FILE must name the file to write}
users=${USERS_DIR:-/etc/redis/users}
ordinal=${pod##*-}
case $ordinal in '' | *[!0-9]*)
  echo "replication: pod name $pod does not end in an ordinal (-<n>)" >&2
  exit 1
  ;;
esac

umask 077
tmp="$out.tmp.$$"
if [ "$ordinal" = 0 ]; then
  printf '# %s is the master (ordinal 0)\n' "$pod" >"$tmp"
  mv "$tmp" "$out"
  echo "replication: $pod is the master"
  exit 0
fi

host=${MASTER_HOST:?MASTER_HOST must be set}
port=${MASTER_PORT:-6379}
{
  printf '# %s is a replica of ordinal 0\n' "$pod"
  printf 'replicaof %s %s\n' "$host" "$port"
} >"$tmp"
if [ "${AUTH_ENABLED:-true}" = true ]; then
  [ -f "$users/replication" ] || {
    rm -f "$tmp"
    echo "replication: no password for the replication user: the users Secret has no key replication" >&2
    exit 1
  }
  pw=$(cat "$users/replication")
  case $pw in '' | *[[:space:]]*)
    rm -f "$tmp"
    echo "replication: the password of user replication is empty or holds white space" >&2
    exit 1
    ;;
  esac
  printf 'masteruser replication\nmasterauth %s\n' "$pw" >>"$tmp"
fi
mv "$tmp" "$out"
echo "replication: $pod is a replica of $host:$port"
