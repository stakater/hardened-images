#!/usr/bin/env bats
# Functional test of charts/redis, scenario sentinel (the chart's defaults: a
# master, two replicas and three Sentinels), story C.3 step 4. Run by the
# chart test (scripts/chart-test.sh through images/redis-8-12/functional/
# test.sh) against the release's first Redis pod, TEST_POD (<fullname>-0);
# the master may be any Redis pod, and moves during the test.
#   - every Sentinel names the same master, which reports role master, every
#     other Redis pod its replica with the link up, and the Sentinels have
#     their quorum;
#   - a write on the master Sentinel names, acknowledged by every replica,
#     is read on each;
#   - controls: Sentinel refuses a client with no user; app may ask Sentinel
#     for the master but may not fail over; a replica refuses writes;
#   - failover: SENTINEL FAILOVER moves the master; a master that stops
#     answering (CLIENT PAUSE) is replaced within the bound and rejoins as a
#     replica; a master pod deleted gracefully hands over first (preStop);
#     one forced deletion of the master pod. After each: exactly one master,
#     every Sentinel agrees, and what was written before is still there.
# The bound is down-after-milliseconds + failover-timeout + 10 s (plan C.3).
# Passwords are read inside the pods from the users Secret the chart mounts.
# Keys carry a suffix unique to the run, so a second run in the same
# namespace passes; with the image replaced by one that does nothing there is
# no redis-cli and setup fails (ADR-010).

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export POD=${TEST_POD:?TEST_POD must name the release first Redis pod}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export RUN=$(date +%s)$RANDOM
  export STS=${POD%-0}
  export SEN=$STS-sentinel
  local n s
  n=$(kubectl -n "$NS" get statefulset "$STS" -o jsonpath='{.spec.replicas}')
  s=$(kubectl -n "$NS" get statefulset "$SEN" -o jsonpath='{.spec.replicas}')
  [ "${n:-0}" -ge 2 ] && [ "${s:-0}" -ge 1 ] || {
    echo "statefulsets $STS ($n) and $SEN ($s): not a Sentinel install" >&2
    return 1
  }
  export NREDIS=$n NSEN=$s
  export SET
  SET=$(kubectl -n "$NS" exec "$POD" -c redis -- printenv MASTER_SET) || return 1
  # From the sentinel-config init container, wherever it is in the list (the
  # chart test puts its own no-internet init container first).
  local down fo
  down=$(kubectl -n "$NS" get statefulset "$SEN" -o jsonpath='{.spec.template.spec.initContainers[?(@.name=="sentinel-config")].env[?(@.name=="DOWN_AFTER")].value}')
  fo=$(kubectl -n "$NS" get statefulset "$SEN" -o jsonpath='{.spec.template.spec.initContainers[?(@.name=="sentinel-config")].env[?(@.name=="FAILOVER_TIMEOUT")].value}')
  case "$down:$fo" in *[!0-9:]* | :* | *:) echo "could not read down-after-milliseconds ($down) and failover-timeout ($fo) from $SEN" >&2; return 1 ;; esac
  export DOWN_S=$((down / 1000)) BOUND=$(((down + fo) / 1000 + 10))
}

setup() {
  bats_require_minimum_version 1.5.0
  bats_load_library bats-support
  bats_load_library bats-assert
}

# redis <pod> <user> <command...>, sentinel <n> <user> <command...>: redis-cli
# in that pod as that user, the password read there from the mounted Secret.
cli() {
  local pod=$1 c=$2 port=$3 user=$4
  shift 4
  # shellcheck disable=SC2016 # expanded by the pod's shell
  kubectl -n "$NS" exec "$pod" -c "$c" -- sh -c \
    'p=$1; u=$2; shift 2; REDISCLI_AUTH=$(cat "/etc/redis/users/$u") exec "${REDIS_CLI:-redis-cli}" -t 5 --no-auth-warning -p "$p" --user "$u" "$@"' cli "$port" "$user" "$@"
}
redis() { local pod=$1; shift; cli "$pod" redis 6379 "$@"; }
sentinel() { local n=$1; shift; cli "$SEN-$n" sentinel 26379 "$@"; }
# master_by <n>: the pod Sentinel n names as master.
master_by() { sentinel "$1" admin SENTINEL get-master-addr-by-name "$SET" | head -n 1 | cut -d. -f1; }
role_of() { redis "$1" admin ROLE 2>/dev/null | head -n 1; }
pods() { seq 0 $((NREDIS - 1)) | sed "s/^/$STS-/"; }
# one_master: exactly one Redis pod reports master, every Sentinel names it,
# and every other pod is a replica with its link up. Prints the master.
one_master() {
  local m="" p n r
  for p in $(pods); do
    r=$(role_of "$p")
    if [ "$r" = master ]; then
      [ -z "$m" ] || return 1
      m=$p
    fi
  done
  [ -n "$m" ] || return 1
  for n in $(seq 0 $((NSEN - 1))); do [ "$(master_by "$n")" = "$m" ] || return 1; done
  for p in $(pods); do
    [ "$p" = "$m" ] && continue
    redis "$p" admin INFO replication | tr -d '\r' | grep -q '^master_link_status:up$' || return 1
  done
  echo "$m"
}
# settled <seconds>: wait until one_master holds, print the master.
settled() {
  local deadline=$(($(date +%s) + $1)) m
  until m=$(one_master); do
    [ "$(date +%s)" -lt "$deadline" ] || {
      for p in $(pods); do echo "$p: $(role_of "$p")" >&2; done
      for n in $(seq 0 $((NSEN - 1))); do echo "sentinel $n: $(master_by "$n")" >&2; done
      return 1
    }
    sleep 2
  done
  echo "$m"
}
# can_fail_over: every Sentinel sees the master with no failover in progress,
# not down, and at least one replica it could promote (not down, not
# disconnected). A case that asks for a hand-over waits for this first: a
# failover an earlier case made may still be in progress (failover-timeout),
# and Sentinel then refuses another (-INPROG), so the hand-over cannot happen
# whatever the chart does (SA-11063: the preStop case failed on the second
# run of the suite, with a replica still starting).
can_fail_over() {
  local n flags good replicas stale
  for n in $(seq 0 $((NSEN - 1))); do
    flags=$(sentinel "$n" admin SENTINEL MASTER "$SET" | sed -n '/^flags$/{n;p;}')
    case "$flags" in "" | *failover_in_progress* | *s_down* | *o_down*) echo "sentinel $n: master flags '$flags'"; return 1 ;; esac
    replicas=$(sentinel "$n" admin SENTINEL REPLICAS "$SET")
    good=$(printf '%s\n' "$replicas" | promotable)
    [ "$good" -ge 1 ] || { echo "sentinel $n: no replica it could promote (none up with its link to the master up)"; return 1; }
    stale=$(printf '%s\n' "$replicas" | reporting_master)
    [ "$stale" -eq 0 ] || { echo "sentinel $n: still sees $stale replica(s) reporting master"; return 1; }
  done
}
# promotable: how many replicas, in SENTINEL REPLICAS on stdin (a key line,
# then its value), Sentinel could promote now: not s_down, o_down or
# disconnected, and with their link to the master up (master-link-status ok).
# Right after a failover both replicas resync; Sentinel then refuses the
# preStop hook's FAILOVER until one has synced, which on a busy runner took
# 27 s, past the grace period (PR #927, 2026-12-30, SA-11063). It is the same
# condition the chart's readiness probe puts on a replica.
# And the Sentinel must see it reporting slave (role-reported): a Sentinel
# asks a replica for INFO only every 10 s, so right after an old master is
# turned back into a replica it may still hold "master" for it, and then it
# demotes that replica again the moment it is promoted; the leader waits for
# a promotion that never comes until failover-timeout, past the grace period
# (PR #997's run 52961025599, 2026-12-31: the pause case's old master,
# converted 10 s before, was the one the preStop hand-over chose).
promotable() {
  awk 'function good() { return f !~ /s_down|o_down|disconnected/ && st == "ok" && r == "slave" }
       NR % 2 == 1 { k = $0; next }
       k == "name" { if (seen) c += good(); seen = 1; f = ""; st = ""; r = "" }
       k == "flags" { f = $0 }
       k == "role-reported" { r = $0 }
       k == "master-link-status" { st = $0 }
       END { if (seen) c += good(); print c + 0 }'
}
# reporting_master: how many replicas, in SENTINEL REPLICAS on stdin, this
# Sentinel still sees reporting master (role-reported). One is enough to
# break a hand-over even beside a replica it could promote: the leader may
# choose it, and this Sentinel demotes it the moment it is promoted (PR #997's
# run 52985420541, 2026-12-31: Sentinel 2 converted the paused case's old
# master at 15:05:12.9; the hand-over chose it at 15:05:22.5; Sentinel 2
# demoted it at 15:05:22.9, before its next INFO had seen it as a replica).
reporting_master() {
  awk 'NR % 2 == 1 { k = $0; next }
       k == "role-reported" && $0 == "master" { c++ }
       END { print c + 0 }'
}
# ready_to_hand_over <seconds>: can_fail_over, waited for; fails naming why.
ready_to_hand_over() {
  local deadline=$(($(date +%s) + $1)) why
  until why=$(can_fail_over); do
    [ "$(date +%s)" -lt "$deadline" ] || { echo "not ready to fail over within $1s: $why" >&2; return 1; }
    sleep 2
  done
}
# write <key> <value>: on the master, acknowledged by every replica.
write() {
  local m
  m=$(settled "$TIMEOUT") || return 1
  [ "$(redis "$m" app SET "$1" "$2")" = OK ] || return 1
  [ "$(redis "$m" app WAIT $((NREDIS - 1)) 5000)" = $((NREDIS - 1)) ]
}
# everywhere <key> <value>: every Redis pod has it.
everywhere() {
  local p
  for p in $(pods); do [ "$(redis "$p" app GET "$1")" = "$2" ] || { echo "$p: $(redis "$p" app GET "$1")" >&2; return 1; }; done
}

@test "every Sentinel names the same master, every other pod is its replica, and the Sentinels have their quorum" {
  run settled "$((TIMEOUT * 2))"
  assert_success
  for n in $(seq 0 $((NSEN - 1))); do
    run sentinel "$n" admin SENTINEL CKQUORUM "$SET"
    assert_output --partial OK
  done
}

@test "a write on the master Sentinel names, acknowledged by every replica, is read on each" {
  write "sent:$RUN" "via sentinel $RUN" || fail "the write was not acknowledged by every replica"
  run everywhere "sent:$RUN" "via sentinel $RUN"
  assert_success
}

@test "control: Sentinel refuses a client with no user, and app may ask for the master but not fail over" {
  run kubectl -n "$NS" exec "$SEN-0" -c sentinel -- sh -c 'unset REDISCLI_AUTH; exec "${REDIS_CLI:-redis-cli}" -p 26379 SENTINEL get-master-addr-by-name "$1"' cli "$SET"
  assert_output --partial NOAUTH
  run sentinel 0 app SENTINEL get-master-addr-by-name "$SET"
  assert_line --index 0 --regexp "^$STS-[0-9]+\\."
  run sentinel 0 app SENTINEL FAILOVER "$SET"
  assert_output --partial NOPERM
}

@test "control: a replica refuses writes" {
  local m p
  m=$(settled "$TIMEOUT") || fail "no settled master"
  for p in $(pods); do
    [ "$p" = "$m" ] && continue
    run redis "$p" app SET "on-replica:$RUN" x
    assert_output --partial READONLY
  done
}

@test "SENTINEL FAILOVER moves the master to a replica; writes go to the new one; nothing is lost" {
  local old new
  old=$(settled "$TIMEOUT") || fail "no settled master"
  write "before-failover:$RUN" kept || fail "write before the failover"
  run sentinel 0 admin SENTINEL FAILOVER "$SET"
  assert_output OK
  local deadline=$(($(date +%s) + BOUND))
  until new=$(one_master) && [ "$new" != "$old" ]; do
    [ "$(date +%s)" -lt "$deadline" ] || fail "the master did not move within ${BOUND}s (still ${new:-none})"
    sleep 2
  done
  write "after-failover:$RUN" new-master || fail "no write through the new master $new"
  run everywhere "before-failover:$RUN" kept
  assert_success
  run role_of "$old"
  assert_output slave
}

@test "a master that stops answering is replaced within the bound, and rejoins as a replica" {
  local old new
  old=$(settled "$TIMEOUT") || fail "no settled master"
  write "before-pause:$RUN" kept || fail "write before the pause"
  # Longer than down-after-milliseconds, shorter than the liveness probe's
  # patience, so Sentinel, not the kubelet, acts.
  redis "$old" admin CLIENT PAUSE $(((DOWN_S + 10) * 1000)) ALL >/dev/null
  local deadline=$(($(date +%s) + BOUND))
  until [ "$(master_by 0)" != "$old" ]; do
    [ "$(date +%s)" -lt "$deadline" ] || fail "Sentinel did not replace the paused master within ${BOUND}s"
    sleep 2
  done
  new=$(settled "$((BOUND + TIMEOUT))") || fail "no single master after the old one answered again"
  [ "$new" != "$old" ] || fail "the old master $old is master again"
  run role_of "$old"
  assert_output slave
  run everywhere "before-pause:$RUN" kept
  assert_success
}

@test "a master pod deleted gracefully hands over before it stops (preStop)" {
  local old new uid
  ready_to_hand_over $((TIMEOUT * 2)) || fail "the set never became able to fail over"
  old=$(settled "$TIMEOUT") || fail "no settled master"
  write "before-delete:$RUN" kept || fail "write before the delete"
  uid=$(kubectl -n "$NS" get pod "$old" -o jsonpath='{.metadata.uid}')
  local since grace
  since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  grace=$(kubectl -n "$NS" get pod "$old" -o jsonpath='{.spec.terminationGracePeriodSeconds}')
  kubectl -n "$NS" delete pod "$old" --wait=false >/dev/null
  # The hand-over happens while the pod stops, within its grace period
  # (the preStop hook's bound). A Sentinel may still be in the delay it
  # keeps between two failovers of one master, so the bound is the grace
  # period, not down-after-milliseconds; that it was the hook, and not
  # Sentinel noticing the pod gone, is in the Sentinels' own logs.
  local deadline=$(($(date +%s) + ${grace:-30}))
  until m=$(master_by 0) && [ "$m" != "$old" ]; do
    [ "$(date +%s)" -lt "$deadline" ] || fail "the master was not handed over within the ${grace}s grace period of the delete"
    sleep 1
  done
  local n asked=""
  for n in $(seq 0 $((NSEN - 1))); do
    if kubectl -n "$NS" logs "$SEN-$n" -c sentinel --since-time="$since" | grep -q "Executing user requested FAILOVER of '$SET'"; then asked=$n; fi
  done
  [ -n "$asked" ] || fail "no Sentinel logged the preStop hook's FAILOVER after the delete"
  kubectl -n "$NS" wait --for=delete "pod/$old" --timeout=60s >/dev/null 2>&1 || true
  deadline=$(($(date +%s) + TIMEOUT * 2))
  until [ "$(kubectl -n "$NS" get pod "$old" -o jsonpath='{.metadata.uid}' 2>/dev/null)" != "$uid" ] &&
    kubectl -n "$NS" wait --for=condition=Ready "pod/$old" --timeout=5s >/dev/null 2>&1; do
    [ "$(date +%s)" -lt "$deadline" ] || fail "$old did not come back"
    sleep 2
  done
  new=$(settled "$TIMEOUT") || fail "no single master after $old came back"
  [ "$new" != "$old" ] || fail "$old came back as master"
  run everywhere "before-delete:$RUN" kept
  assert_success
}

@test "one forced deletion of the master pod: exactly one master within the bound, and the data kept" {
  local old new uid
  ready_to_hand_over $((TIMEOUT * 2)) || fail "the set never became able to fail over"
  old=$(settled "$TIMEOUT") || fail "no settled master"
  write "before-force:$RUN" kept || fail "write before the forced delete"
  uid=$(kubectl -n "$NS" get pod "$old" -o jsonpath='{.metadata.uid}')
  kubectl -n "$NS" delete pod "$old" --grace-period=0 --force --wait=false >/dev/null 2>&1
  local deadline=$(($(date +%s) + TIMEOUT * 2))
  until [ "$(kubectl -n "$NS" get pod "$old" -o jsonpath='{.metadata.uid}' 2>/dev/null)" != "$uid" ] &&
    kubectl -n "$NS" wait --for=condition=Ready "pod/$old" --timeout=5s >/dev/null 2>&1; do
    [ "$(date +%s)" -lt "$deadline" ] || fail "$old did not come back"
    sleep 2
  done
  new=$(settled "$BOUND") || fail "not exactly one master, agreed by every Sentinel, within ${BOUND}s"
  run everywhere "before-force:$RUN" kept
  assert_success
  write "after-force:$RUN" ok || fail "no write through the master $new"
}
