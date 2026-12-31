#!/usr/bin/env bats
# Script unit tests of chart/files/bootstrap.sh (plan C.3 step 4, R5, Checks
# 3): how a Redis pod of architecture sentinel decides, before redis-server
# starts, whether it is the master or a replica, and of whom. Every branch of
# the plan's R5 diagram, against a stubbed redis-cli (lib/redis-cli-stub):
#   a majority of the Sentinels that answer name a master M -> follow M (or be
#     master if M is this pod);
#   no Sentinel knows one, a peer reports role master -> follow that peer;
#   none, and this is ordinal 0 -> master;
#   none, any other ordinal -> wait (bounded) and fail, never self-promote.

setup() {
  bats_require_minimum_version 1.5.0
  bats_load_library bats-support
  bats_load_library bats-assert
  S="$BATS_TEST_DIRNAME/../../chart/files/bootstrap.sh"
  D=$BATS_TEST_TMPDIR
  mkdir -p "$D/bin" "$D/users" "$D/run" "$D/stub"
  cp "$BATS_TEST_DIRNAME/lib/redis-cli-stub" "$D/bin/redis-cli"
  printf 'repl-secret\n' >"$D/users/replication"
  printf 'app-secret\n' >"$D/users/app"
  printf 'probe-secret\n' >"$D/users/probe"
  printf 'port 6379\ndir /data\n' >"$D/base.conf"
  H=r-headless.ns.svc.cluster.local
  SH=r-sentinel-headless.ns.svc.cluster.local
  export PATH="$D/bin:$PATH" STUB_DIR="$D/stub" USERS_DIR="$D/users" AUTH_ENABLED=true \
    BASE_CONF="$D/base.conf" OUT_CONF="$D/run/redis.conf" MASTER_SET=mymaster \
    REDIS_PORT=6379 SENTINEL_PORT=26379 SENTINEL_WAIT=0 PEER_WAIT=0 RETRY_SECONDS=0 \
    REDIS_HOSTS="r-0.$H r-1.$H r-2.$H" SENTINEL_HOSTS="r-sentinel-0.$SH r-sentinel-1.$SH r-sentinel-2.$SH"
}
# sentinel <n> <master host>: Sentinel n answers that the master is that host.
sentinel() {
  mkdir -p "$STUB_DIR/r-sentinel-$1.$SH:26379"
  printf '%s\n6379\n' "$2" >"$STUB_DIR/r-sentinel-$1.$SH:26379/SENTINEL_get-master-addr-by-name_mymaster"
}
# sentinel_unknown <n>: Sentinel n answers but knows no master (nil).
sentinel_unknown() {
  mkdir -p "$STUB_DIR/r-sentinel-$1.$SH:26379"
  printf '\n' >"$STUB_DIR/r-sentinel-$1.$SH:26379/SENTINEL_get-master-addr-by-name_mymaster"
}
# peer <n> <role>: Redis pod n is up and reports that role.
peer() {
  mkdir -p "$STUB_DIR/r-$1.$H:6379"
  printf '%s\n0\n' "$2" >"$STUB_DIR/r-$1.$H:6379/ROLE"
}
boot() { POD_NAME=r-$1 POD_HOST="r-$1.$H" run sh "$S"; }
conf() { cat "$OUT_CONF"; }

@test "the base configuration is kept, and the pod announces its stable name" {
  sentinel 0 "r-0.$H"
  boot 0
  assert_success
  run conf
  assert_line --index 0 'port 6379'
  assert_line 'dir /data'
  assert_line "replica-announce-ip r-0.$H"
}

@test "a majority of Sentinels name this pod: it starts as master" {
  sentinel 0 "r-1.$H"
  sentinel 1 "r-1.$H"
  boot 1
  assert_success
  assert_output --partial 'master'
  run grep -c '^replicaof ' "$OUT_CONF"
  assert_output 0
}

@test "a majority of Sentinels name another pod: it starts as its replica" {
  sentinel 0 "r-2.$H"
  sentinel 1 "r-2.$H"
  sentinel 2 "r-0.$H"
  boot 0
  assert_success
  run conf
  assert_line "replicaof r-2.$H 6379"
}

@test "Sentinels that disagree with no majority are not followed; a peer that is master is" {
  sentinel 0 "r-2.$H"
  sentinel 1 "r-0.$H"
  peer 0 master
  boot 1
  assert_success
  run conf
  assert_line "replicaof r-0.$H 6379"
}

@test "no Sentinel knows a master and a peer reports master: it starts as that peer's replica" {
  sentinel_unknown 0
  peer 2 master
  peer 0 slave
  boot 1
  assert_success
  run conf
  assert_line "replicaof r-2.$H 6379"
}

@test "no Sentinel answers, no peer is master, and this is ordinal 0: it starts as master" {
  boot 0
  assert_success
  run grep -c '^replicaof ' "$OUT_CONF"
  assert_output 0
}

@test "even with data: ordinal 0 with no master known anywhere is master (nobody else can start first)" {
  peer 1 slave
  boot 0
  assert_success
  run grep -c '^replicaof ' "$OUT_CONF"
  assert_output 0
}

@test "no Sentinel, no master, not ordinal 0: it waits and fails, it never promotes itself" {
  peer 0 slave
  boot 2
  assert_failure
  assert_output --partial 'no master'
  [ ! -e "$OUT_CONF" ]
}

@test "it keeps asking the peers until the bound, then fails" {
  PEER_WAIT=2 RETRY_SECONDS=1 POD_NAME=r-1 POD_HOST="r-1.$H" run sh "$S"
  assert_failure
  run grep -c "r-0.$H:6379 .* ROLE" "$STUB_DIR/log"
  [ "$output" -ge 2 ]
}

@test "every pod gets the replication user's credentials, so a master Sentinel demotes can sync" {
  boot 0
  run conf
  assert_line 'masteruser replication'
  assert_line 'masterauth repl-secret'
}

@test "it asks Sentinel as app and the peers as probe, the passwords by environment only" {
  sentinel_unknown 0
  boot 0
  run cat "$STUB_DIR/log"
  assert_line --partial "r-sentinel-0.$SH:26379 user=app auth=yes SENTINEL get-master-addr-by-name mymaster"
  assert_line --partial "r-1.$H:6379 user=probe auth=yes ROLE"
  refute_output --partial secret
  refute_output --partial 'password'
}

@test "no password is printed, and the configuration is readable by its owner only" {
  sentinel 0 "r-2.$H"
  boot 0
  refute_output --partial secret
  run ls -l "$OUT_CONF"
  assert_output --regexp '^-rw-------'
}

@test "with authentication off it asks with no user and writes no credentials" {
  rm "$D/users/"*
  sentinel 0 "r-2.$H"
  AUTH_ENABLED=false POD_NAME=r-0 POD_HOST="r-0.$H" run sh "$S"
  assert_success
  run grep -cE '^(masteruser|masterauth)' "$OUT_CONF"
  assert_output 0
  run grep -c 'user=-' "$STUB_DIR/log"
  [ "$output" -ge 1 ]
}

@test "a pod name with no ordinal fails" {
  POD_NAME=redis POD_HOST=x run sh "$S"
  assert_failure
  assert_output --partial ordinal
}

@test "on the Valkey image (valkey-cli, no awk), a majority of Sentinels is still followed" {
  load lib/valkey-image
  valkey_image "$D/bin"
  sentinel 0 "r-2.$H"
  sentinel 1 "r-2.$H"
  sentinel 2 "r-1.$H"
  boot 0
  assert_success
  assert_output --partial "2 of 3 Sentinels that answered name r-2.$H as master"
  run conf
  assert_line "replicaof r-2.$H 6379"
}
