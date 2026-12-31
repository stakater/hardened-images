#!/usr/bin/env bats
# Script unit tests of chart/files/sentinel.sh (plan C.3 step 4, R4, R9): the
# init container of a Sentinel pod, which writes sentinel.conf on the
# Sentinel's own volume. The first time it chooses the master to monitor (what
# another Sentinel says, else a Redis pod that is master, else ordinal 0);
# after that it keeps what Sentinel itself wrote (the master, epochs, known
# replicas and Sentinels) and only writes the settings and credentials again.

setup() {
  bats_require_minimum_version 1.5.0
  bats_load_library bats-support
  bats_load_library bats-assert
  S="$BATS_TEST_DIRNAME/../../chart/files/sentinel.sh"
  ACL="$BATS_TEST_DIRNAME/../../chart/files/acl.sh"
  D=$BATS_TEST_TMPDIR
  mkdir -p "$D/bin" "$D/users" "$D/data" "$D/stub"
  cp "$BATS_TEST_DIRNAME/lib/redis-cli-stub" "$D/bin/redis-cli"
  if ! command -v sha256sum >/dev/null; then
    printf '#!/bin/sh\nexec shasum -a 256 "$@"\n' >"$D/bin/sha256sum" && chmod +x "$D/bin/sha256sum"
  fi
  for u in admin app probe sentinel; do printf '%s-secret\n' "$u" >"$D/users/$u"; done
  printf 'user default off\nuser admin on allchannels +@all\nuser sentinel on allchannels +@all\nuser app on -@all +ping\nuser probe on -@all +ping\n' >"$D/rules"
  H=r-headless.ns.svc.cluster.local
  SH=r-sentinel-headless.ns.svc.cluster.local
  export PATH="$D/bin:$PATH" STUB_DIR="$D/stub" USERS_DIR="$D/users" AUTH_ENABLED=true \
    ACL_SCRIPT="$ACL" ACL_RULES="$D/rules" CONF="$D/data/sentinel.conf" MASTER_SET=mymaster \
    QUORUM=2 DOWN_AFTER=10000 FAILOVER_TIMEOUT=30000 PARALLEL_SYNCS=1 \
    REDIS_PORT=6379 SENTINEL_PORT=26379 POD_HOST="r-sentinel-1.$SH" \
    REDIS_HOSTS="r-0.$H r-1.$H r-2.$H" SENTINEL_HOSTS="r-sentinel-0.$SH r-sentinel-1.$SH r-sentinel-2.$SH"
}
sha() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }

@test "the first time, with nobody to ask, it monitors ordinal 0 by name, hostnames on" {
  run sh "$S"
  assert_success
  run cat "$CONF"
  assert_line 'port 26379'
  assert_line 'protected-mode yes'
  assert_line 'sentinel resolve-hostnames yes'
  assert_line 'sentinel announce-hostnames yes'
  assert_line "sentinel announce-ip r-sentinel-1.$SH"
  assert_line "sentinel monitor mymaster r-0.$H 6379 2"
  assert_line 'sentinel down-after-milliseconds mymaster 10000'
  assert_line 'sentinel failover-timeout mymaster 30000'
  assert_line 'sentinel parallel-syncs mymaster 1'
}

@test "resolve-hostnames comes before the monitor line, and auth-pass after it" {
  sh "$S"
  r=$(grep -n '^sentinel resolve-hostnames' "$CONF" | cut -d: -f1)
  m=$(grep -n '^sentinel monitor' "$CONF" | cut -d: -f1)
  a=$(grep -n '^sentinel auth-pass' "$CONF" | cut -d: -f1)
  [ "$r" -lt "$m" ] && [ "$m" -lt "$a" ]
}

@test "the first time, it monitors the master another Sentinel names" {
  mkdir -p "$STUB_DIR/r-sentinel-0.$SH:26379"
  printf 'r-2.%s\n6379\n' "$H" >"$STUB_DIR/r-sentinel-0.$SH:26379/SENTINEL_get-master-addr-by-name_mymaster"
  sh "$S"
  run grep '^sentinel monitor' "$CONF"
  assert_output "sentinel monitor mymaster r-2.$H 6379 2"
}

@test "the first time, with no Sentinel to ask, it monitors a Redis pod that is master" {
  mkdir -p "$STUB_DIR/r-1.$H:6379"
  printf 'master\n0\n' >"$STUB_DIR/r-1.$H:6379/ROLE"
  sh "$S"
  run grep '^sentinel monitor' "$CONF"
  assert_output "sentinel monitor mymaster r-1.$H 6379 2"
}

@test "Sentinel's own users: default off, each password as its hash, Redis reached as sentinel" {
  sh "$S"
  run cat "$CONF"
  assert_line 'user default off'
  assert_line "user admin on allchannels +@all #$(sha admin-secret)"
  assert_line "user app on -@all +ping #$(sha app-secret)"
  assert_line 'sentinel auth-user mymaster sentinel'
  assert_line 'sentinel auth-pass mymaster sentinel-secret'
  assert_line 'sentinel sentinel-user sentinel'
  assert_line 'sentinel sentinel-pass sentinel-secret'
  refute_output --partial admin-secret
  refute_output --partial app-secret
}

@test "on a restart it keeps what Sentinel wrote and writes the credentials again, once" {
  sh "$S"
  # What Sentinel rewrites after a failover: a new master, an epoch, a replica.
  sed -i.bak "s/^sentinel monitor mymaster .*/sentinel monitor mymaster r-2.$H 6379 2/" "$CONF"
  printf 'sentinel config-epoch mymaster 3\nsentinel known-replica mymaster r-0.%s 6379\nsentinel current-epoch 3\n' "$H" >>"$CONF"
  printf 'new-sentinel-secret\n' >"$D/users/sentinel"
  run sh "$S"
  assert_success
  run cat "$CONF"
  assert_line "sentinel monitor mymaster r-2.$H 6379 2"
  assert_line 'sentinel config-epoch mymaster 3'
  assert_line "sentinel known-replica mymaster r-0.$H 6379"
  assert_line 'sentinel current-epoch 3'
  assert_line 'sentinel auth-pass mymaster new-sentinel-secret'
  refute_output --partial 'mymaster sentinel-secret'
  run grep -c '^sentinel resolve-hostnames' "$CONF"
  assert_output 1
  run grep -c '^user admin ' "$CONF"
  assert_output 1
  run grep -c '^sentinel monitor' "$CONF"
  assert_output 1
}

@test "a changed quorum is applied on a restart" {
  sh "$S"
  QUORUM=3 run sh "$S"
  run grep '^sentinel monitor' "$CONF"
  assert_output "sentinel monitor mymaster r-0.$H 6379 3"
}

@test "nothing is printed of a password, and the file is readable by its owner only" {
  run sh "$S"
  refute_output --partial secret
  run ls -l "$CONF"
  assert_output --regexp '^-rw-------'
}

@test "no sentinel password: it fails, naming the key" {
  rm "$D/users/sentinel"
  run sh "$S"
  assert_failure
  assert_output --partial 'no key sentinel'
}

@test "with authentication off, no users and no credentials" {
  rm "$D/users/"*
  printf 'user default on nopass ~* &* +@all\n' >"$D/rules"
  AUTH_ENABLED=false run sh "$S"
  assert_success
  run grep -cE '^(sentinel (auth-|sentinel-)|user admin)' "$CONF"
  assert_output 0
  run grep -c '^protected-mode no$' "$CONF"
  assert_output 1
}

@test "on the Valkey image (valkey-cli, no awk), a restart keeps what Sentinel wrote" {
  load lib/valkey-image
  valkey_image "$D/bin"
  sh "$S"
  sed 's/^sentinel monitor mymaster .*/sentinel monitor mymaster r-2.'"$H"' 6379 2/' "$CONF" >"$CONF.new" && mv "$CONF.new" "$CONF"
  QUORUM=3 run sh "$S"
  assert_success
  assert_output --partial "r-2.$H is master"
  run grep '^sentinel monitor' "$CONF"
  assert_output "sentinel monitor mymaster r-2.$H 6379 3"
}

@test "with anonymous discovery, protected mode is off: its default user has no password on purpose, and protected mode would refuse every other pod (C.4 step 4)" {
  printf 'user default on nopass resetchannels -@all +sentinel|get-master-addr-by-name\nuser admin on allchannels +@all\nuser sentinel on allchannels +@all\nuser app on -@all +ping\nuser probe on -@all +ping\n' >"$D/rules"
  ANONYMOUS_DISCOVERY=true run sh "$S"
  assert_success
  run grep -c '^protected-mode no$' "$CONF"
  assert_output 1
  run grep -c '^sentinel sentinel-user sentinel$' "$CONF"
  assert_output 1
}

@test "with authentication on and no anonymous discovery, protected mode stays on" {
  ANONYMOUS_DISCOVERY=false run sh "$S"
  assert_success
  run grep -c '^protected-mode yes$' "$CONF"
  assert_output 1
}
