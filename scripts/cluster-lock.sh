#!/usr/bin/env bash
# One lock on the OpenShift test cluster, for every pipeline of every
# repository that tests on it (story P.2h, SA-10148):
#   scripts/cluster-lock.sh run [--shared] [--group <g>]... -- <cmd...>
#
# Takes the lock, runs <cmd>, always releases the lock, and exits with the
# command's status. GitHub concurrency groups order the jobs of one
# repository only; a run lists the cluster before and after itself and fails
# if something it did not make changed (ADR-007 rev 6 rule 1), so a job of
# another repository must not run at the same time. Other repositories call
# this script from a pinned commit of hardened-images (docs/testing.md).
#
# The contract every repository follows (docs/planning/p2h-openshift-cluster-lock.md):
# 1. One Lease (coordination.k8s.io/v1): openshift-test-cluster, in the
#    namespace openshift-test-lock, created if absent.
# 2. The holder writes holderIdentity (<repo>/<run id>/<attempt>/<job>),
#    acquireTime, renewTime and leaseDurationSeconds, and renews renewTime
#    every third of the duration.
# 3. Expired: now > (renewTime, or acquireTime if it has none) +
#    (leaseDurationSeconds, or 7200 s if it has none). Only an expired lease
#    (or one with no holder) is taken over, by a replace carrying the
#    resourceVersion read, so of two takers one gets a Conflict.
# 4. Release: delete, only while still the holder, with the resourceVersion
#    read as a precondition.
#
# Taking: absent, create it (a create of a name that exists fails); losing
# a race, read it again; held and not expired, wait, saying by whom and since
# when, polling from CLUSTER_LOCK_POLL seconds (10) doubling to 60, for at
# most CLUSTER_LOCK_WAIT seconds (7200), then fail. Any other kubectl error
# fails at once. Our leaseDurationSeconds is CLUSTER_LOCK_DURATION (600). A
# run whose lock was taken from it fails.
#
# <job> is CLUSTER_LOCK_JOB if set (a matrix job names its entry), else
# GITHUB_JOB. kubectl from KUBECTL_IMAGE (tools.env) if the machine has none;
# credentials are the runner pod's service account.
#
# Shared and group locks (story P.2l, ADR-007 rev 8 rule 7). Without options
# the contract above, unchanged: the whole cluster, alone. --shared joins a
# session on the same Lease instead: holder hardened-images/shared, each
# member with its own renewal time in the annotation stakater.com/lock-members
# ({"<holder>": "<time>"}); every write carries the resourceVersion read; a
# member not renewed within the lease duration is dropped by the next writer;
# the last member out deletes the Lease. A session whose acquireTime is
# CLUSTER_LOCK_SESSION_MAX seconds (2700, 45 minutes) old takes no new member,
# so a whole-cluster taker, which sees the Lease held as always, waits at most
# that long plus the members' runs. --group <g> (repeatable) also takes one
# exclusive Lease openshift-test-group-<g> per group, in sorted order, after
# the session, by the same contract as the whole-cluster lock.
#
# The command gets CLUSTER_LOCK_MODE: exclusive (the whole cluster), first
# (it started the shared session) or member (it joined a live one). A member
# never sweeps (scripts/smoke-sweep.sh): the sweep would delete the projects of
# the session's other members while they run (ADR-007 rev 8, clarification of
# 2027-01-01).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

NS=openshift-test-lock
NAME=openshift-test-cluster
DURATION=${CLUSTER_LOCK_DURATION:-600}
WAIT=${CLUSTER_LOCK_WAIT:-7200}
POLL=${CLUSTER_LOCK_POLL:-10}
ME="${GITHUB_REPOSITORY:-local}/${GITHUB_RUN_ID:-$$}/${GITHUB_RUN_ATTEMPT:-1}/${CLUSTER_LOCK_JOB:-${GITHUB_JOB:-local}}"

SESSION=hardened-images/shared
MEMBERS=stakater.com/lock-members
SESSION_MAX=${CLUSTER_LOCK_SESSION_MAX:-2700}

usage() {
  echo "usage: cluster-lock.sh run [--shared] [--group <g>]... -- <cmd...>" >&2
  exit 2
}
[ "${1:-}" = run ] || usage
shift
SHARED="" GROUPS_WANTED=""
while [ $# -gt 0 ] && [ "$1" != -- ]; do
  case "$1" in
    --shared) SHARED=1 ;;
    --group)
      [ $# -ge 2 ] && [[ "$2" =~ ^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$ ]] || usage
      GROUPS_WANTED="$GROUPS_WANTED $2"
      shift
      ;;
    *) usage ;;
  esac
  shift
done
[ "${1:-}" = -- ] && [ $# -ge 2 ] || usage
shift
# A group lock without the session would run beside a whole-cluster holder.
[ -z "$GROUPS_WANTED" ] || [ -n "$SHARED" ] || usage
GROUPS_WANTED=$(tr ' ' '\n' <<<"$GROUPS_WANTED" | { grep -v '^$' || true; } | sort -u)

say() { echo "cluster-lock: $*" >&2; }
die() {
  say "$*"
  exit 1
}

BIN=""
if ! command -v kubectl >/dev/null; then
  BIN=$(mktemp -d)
  pinned_kubectl "$BIN" || die "could not get kubectl from $KUBECTL_IMAGE"
  export PATH="$BIN:$PATH"
fi

now_iso() { date -u +%Y-%m-%dT%H:%M:%S.000000Z; }
# kc <stdin> <kubectl args...>: 0 done, 3 lost a race (AlreadyExists or
# Conflict), 1 any other error, which it prints.
kc() {
  local in=$1 err rc=0
  shift
  err=$(mktemp)
  kubectl "$@" >/dev/null 2>"$err" <<<"$in" || rc=1
  if [ "$rc" = 1 ]; then
    if grep -qE '\((AlreadyExists|Conflict)\)' "$err"; then rc=3; else say "kubectl $* failed: $(cat "$err")"; fi
  fi
  rm -f "$err"
  return "$rc"
}
# read_lease: the Lease as JSON, or nothing if there is none. Fails if it
# cannot be read.
read_lease() { # [<name>]
  local out err name=${1:-$NAME}
  err=$(mktemp)
  out=$(kubectl -n "$NS" get lease "$name" --ignore-not-found -o json 2>"$err") || {
    say "cannot read the cluster lock (lease $name in $NS): $(cat "$err")"
    rm -f "$err"
    return 1
  }
  rm -f "$err"
  printf '%s' "$out"
}
holder_of() { jq -r '.spec.holderIdentity // ""' <<<"$1"; }
# The namespace, made by whichever job comes first; a race to make it is fine.
ensure_namespace() {
  local found rc=0
  found=$(kubectl get namespace "$NS" --ignore-not-found -o name 2>/dev/null) || {
    say "cannot read whether namespace $NS exists"
    return 1
  }
  [ -z "$found" ] || return 0
  kc "" create namespace "$NS" || rc=$?
  [ "$rc" != 1 ]
}

# JQ_LOCK: jq definitions for the shared session. members: the live members
# (renewed within the duration); with_me($me; $t): the session with this
# member renewed at $t and the stale ones dropped.
# shellcheck disable=SC2016 # jq source, not shell
JQ_LOCK='
def secs: sub("\\.[0-9]+"; "") | fromdateiso8601;
def members: (.metadata.annotations["'"$MEMBERS"'"] // "{}" | fromjson)
  | with_entries(select((.value | secs) + '"$DURATION"' >= now));
def set_members($m): .metadata.annotations = ((.metadata.annotations // {}) + {"'"$MEMBERS"'": ($m | tojson)});
'
# acquire [<name>] [shared]: take lease <name> (the whole-cluster lock by
# default), exclusively, or join its shared session.
acquire() {
  local name=${1:-$NAME} mode=${2:-} lease holder state waited=0 poll=$POLL rc t since who=$ME
  [ "$mode" != shared ] || who=$SESSION
  ensure_namespace
  while :; do
    lease=$(read_lease "$name") || return 1
    t=$(now_iso)
    if [ -z "$lease" ]; then
      rc=0
      kc "$(jq -n --arg ns "$NS" --arg n "$name" --arg me "$who" --arg t "$t" --argjson d "$DURATION" \
        '{apiVersion: "coordination.k8s.io/v1", kind: "Lease", metadata: {name: $n, namespace: $ns},
          spec: {holderIdentity: $me, acquireTime: $t, renewTime: $t, leaseDurationSeconds: $d, leaseTransitions: 0}}' |
        if [ "$mode" = shared ]; then jq --arg me "$ME" --arg t "$t" "$JQ_LOCK"'set_members({($me): $t})'; else cat; fi)" \
        -n "$NS" create -f - || rc=$?
      [ "$rc" = 3 ] && continue
      LOCK_MODE=first
      return "$rc"
    fi
    holder=$(holder_of "$lease")
    # Contract rule 3; jq reads the time without its fraction of a second.
    state=$(jq -r '.spec as $s
      | if ($s.holderIdentity // "") == "" then "free"
        elif (($s.renewTime // $s.acquireTime // "1970-01-01T00:00:00Z") | sub("\\.[0-9]+"; "") | fromdateiso8601)
          + ($s.leaseDurationSeconds // 7200) < now then "expired"
        else "held" end' <<<"$lease")
    if [ "$state" = held ] && [ "$mode" = shared ] && [ "$holder" = "$SESSION" ]; then
      # A live session: join it, unless it is too old to take new members.
      if jq -e --argjson max "$SESSION_MAX" "$JQ_LOCK"'(.spec.acquireTime // "1970-01-01T00:00:00Z" | secs) + $max >= now' <<<"$lease" >/dev/null; then
        rc=0
        kc "$(jq --arg me "$ME" --arg t "$t" "$JQ_LOCK"'set_members(members + {($me): $t}) | .spec.renewTime = $t' <<<"$lease")" \
          -n "$NS" replace -f - || rc=$?
        [ "$rc" = 3 ] && continue
        LOCK_MODE=member
        return "$rc"
      fi
      holder="$SESSION (no new member: the session began over $SESSION_MAX s ago)"
    elif [ "$state" != held ]; then
      [ "$state" != expired ] || say "the lock of $holder has expired (renewed $(jq -r '.spec.renewTime // "never"' <<<"$lease")): taking it over"
      rc=0
      kc "$(jq --arg me "$who" --arg t "$t" --argjson d "$DURATION" '
        .spec.leaseTransitions = ((.spec.leaseTransitions // 0) + (if (.spec.holderIdentity // "") == "" then 0 else 1 end))
        | .spec.holderIdentity = $me | .spec.acquireTime = $t | .spec.renewTime = $t | .spec.leaseDurationSeconds = $d
        | del(.metadata.annotations["'"$MEMBERS"'"])' <<<"$lease" |
        if [ "$mode" = shared ]; then jq --arg me "$ME" --arg t "$t" "$JQ_LOCK"'set_members({($me): $t})'; else cat; fi)" \
        -n "$NS" replace -f - || rc=$?
      [ "$rc" = 3 ] && continue
      LOCK_MODE=first
      return "$rc"
    fi
    since="held by $holder since $(jq -r '.spec.acquireTime // "unknown"' <<<"$lease"), renewed $(jq -r '.spec.renewTime // "never"' <<<"$lease")"
    [ "$name" = "$NAME" ] || since="$name $since"
    [ "$waited" -lt "$WAIT" ] || {
      say "FAIL - did not get the cluster lock within $WAIT s: $since"
      return 1
    }
    say "waiting for the cluster lock ($waited s so far): $since"
    [ $((waited + poll)) -le "$WAIT" ] || poll=$((WAIT - waited))
    sleep "$poll"
    waited=$((waited + poll))
    poll=$((poll * 2))
    [ "$poll" -le 60 ] || poll=60
  done
}

# label <name>: nothing for the whole-cluster lock, whose messages other
# repositories read; " (<name>)" for a group lock.
label() { [ "$1" = "$NAME" ] || printf ' (%s)' "$1"; }
# ours <lease> <name> <mode>: this job still holds <name> (a member of the
# session, for shared).
ours() {
  [ -n "$1" ] || return 1
  if [ "$3" = shared ]; then
    [ "$(holder_of "$1")" = "$SESSION" ] && jq -e --arg me "$ME" "$JQ_LOCK"'members | has($me)' <<<"$1" >/dev/null
  else
    [ "$(holder_of "$1")" = "$ME" ]
  fi
}
# renew_loop <parent pid>: renew every held lease every third of the
# duration while the parent lives; if one is no longer ours, say so and stop
# (the release then fails the run). A failed read or write is retried at the
# next turn: two remain before the lease expires.
renew_loop() {
  local parent=$1 every=$((DURATION / 3)) lease held name mode t holder
  [ "$every" -ge 1 ] || every=1
  while kill -0 "$parent" 2>/dev/null; do
    # Its output elsewhere, so a sleep left behind holds no caller's pipe.
    sleep "$every" >/dev/null 2>&1 &
    wait $! || true
    kill -0 "$parent" 2>/dev/null || return 0
    for held in $HELD; do
      name=${held%%:*} mode=${held#*:}
      lease=$(read_lease "$name") || continue
      if ! ours "$lease" "$name" "$mode"; then
        holder=$(holder_of "$lease")
        say "FAIL - lost the cluster lock$(label "$name") while the command ran: it is held by ${holder:-nobody}"
        return 0
      fi
      t=$(now_iso)
      if [ "$mode" = shared ]; then
        kc "$(jq --arg me "$ME" --arg t "$t" "$JQ_LOCK"'set_members(members + {($me): $t}) | .spec.renewTime = $t' <<<"$lease")" -n "$NS" replace -f - || true
      else
        kc "$(jq --arg t "$t" '.spec.renewTime = $t' <<<"$lease")" -n "$NS" replace -f - || true
      fi
    done
  done
}

# release <name> <mode>: contract rule 4, or leaving the session (the last
# member deletes the Lease). Fails if the lock is no longer ours.
# shellcheck disable=SC2329 # called from finish, the EXIT trap
release() {
  local name=$1 mode=$2 lease rc tries=0 left holder
  while [ "$tries" -lt 5 ]; do
    tries=$((tries + 1))
    lease=$(read_lease "$name") || return 1
    if ! ours "$lease" "$name" "$mode"; then
      holder=$(holder_of "$lease")
      say "FAIL - lost the cluster lock$(label "$name") while the command ran: it is held by ${holder:-nobody}; left alone"
      return 1
    fi
    rc=0
    left=0
    [ "$mode" != shared ] || left=$(jq --arg me "$ME" "$JQ_LOCK"'members | del(.[$me]) | length' <<<"$lease")
    if [ "$left" -gt 0 ]; then
      kc "$(jq --arg me "$ME" "$JQ_LOCK"'set_members(members | del(.[$me]))' <<<"$lease")" -n "$NS" replace -f - || rc=$?
    else
      kc "$(jq -n --arg rv "$(jq -r .metadata.resourceVersion <<<"$lease")" \
        '{kind: "DeleteOptions", apiVersion: "v1", preconditions: {resourceVersion: $rv}}')" \
        delete --raw "/apis/coordination.k8s.io/v1/namespaces/$NS/leases/$name" -f - || rc=$?
    fi
    [ "$rc" = 3 ] && continue
    if [ "$rc" = 0 ]; then
      if [ "$left" -gt 0 ]; then say "left the shared session on the cluster lock ($left member(s) still in it)"; else say "released the cluster lock$(label "$name")"; fi
    fi
    return "$rc"
  done
  say "could not release the cluster lock$(label "$name"): it kept changing"
  return 1
}

RENEWER="" CMD="" HELD=""
# shellcheck disable=SC2329 # the EXIT trap
finish() {
  local rc=$? held order=""
  trap - EXIT INT TERM
  [ -z "$CMD" ] || kill -TERM "$CMD" 2>/dev/null || true
  [ -z "$RENEWER" ] || {
    kill "$RENEWER" 2>/dev/null || true
    wait "$RENEWER" 2>/dev/null || true
  }
  # Groups first, the session or whole-cluster lock last. release says so,
  # and leaves it alone, if it is no longer ours.
  for held in $HELD; do order="$held $order"; done
  for held in $order; do
    release "${held%%:*}" "${held#*:}" || { [ "$rc" != 0 ] || rc=1; }
  done
  [ -z "$BIN" ] || rm -rf "$BIN"
  exit "$rc"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

LOCK_MODE=""
if [ -n "$SHARED" ]; then
  acquire "$NAME" shared
  HELD="$NAME:shared"
  if [ "$LOCK_MODE" = first ]; then
    say "started a shared session on the cluster lock (lease $NAME in $NS) as $ME"
  else
    say "joined the shared session on the cluster lock (lease $NAME in $NS) as $ME"
  fi
  export CLUSTER_LOCK_MODE=$LOCK_MODE
else
  acquire "$NAME"
  HELD="$NAME:exclusive"
  say "took the cluster lock (lease $NAME in $NS) as $ME"
  export CLUSTER_LOCK_MODE=exclusive
fi
for g in $GROUPS_WANTED; do
  acquire "openshift-test-group-$g"
  HELD="$HELD openshift-test-group-$g:exclusive"
  say "took the group lock openshift-test-group-$g as $ME"
done
renew_loop "$$" &
RENEWER=$!
# In the background and waited for, so a signal reaches the trap at once.
"$@" &
CMD=$!
rc=0
wait "$CMD" || rc=$?
CMD=""
exit "$rc"
