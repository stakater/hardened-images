#!/usr/bin/env bash
# One lock on the OpenShift test cluster, for every pipeline of every
# repository that tests on it (story P.2h, SA-10148):
#   scripts/cluster-lock.sh run -- <cmd...>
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

usage() {
  echo "usage: cluster-lock.sh run -- <cmd...>" >&2
  exit 2
}
[ "${1:-}" = run ] && [ "${2:-}" = -- ] && [ $# -ge 3 ] || usage
shift 2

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
read_lease() {
  local out err
  err=$(mktemp)
  out=$(kubectl -n "$NS" get lease "$NAME" --ignore-not-found -o json 2>"$err") || {
    say "cannot read the cluster lock (lease $NAME in $NS): $(cat "$err")"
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

acquire() {
  local lease holder state waited=0 poll=$POLL rc t since
  ensure_namespace
  while :; do
    lease=$(read_lease) || return 1
    t=$(now_iso)
    if [ -z "$lease" ]; then
      rc=0
      kc "$(jq -n --arg ns "$NS" --arg n "$NAME" --arg me "$ME" --arg t "$t" --argjson d "$DURATION" \
        '{apiVersion: "coordination.k8s.io/v1", kind: "Lease", metadata: {name: $n, namespace: $ns},
          spec: {holderIdentity: $me, acquireTime: $t, renewTime: $t, leaseDurationSeconds: $d, leaseTransitions: 0}}')" \
        -n "$NS" create -f - || rc=$?
      [ "$rc" = 3 ] && continue
      return "$rc"
    fi
    holder=$(holder_of "$lease")
    # Contract rule 3; jq reads the time without its fraction of a second.
    state=$(jq -r '.spec as $s
      | if ($s.holderIdentity // "") == "" then "free"
        elif (($s.renewTime // $s.acquireTime // "1970-01-01T00:00:00Z") | sub("\\.[0-9]+"; "") | fromdateiso8601)
          + ($s.leaseDurationSeconds // 7200) < now then "expired"
        else "held" end' <<<"$lease")
    if [ "$state" != held ]; then
      [ "$state" != expired ] || say "the lock of $holder has expired (renewed $(jq -r '.spec.renewTime // "never"' <<<"$lease")): taking it over"
      rc=0
      kc "$(jq --arg me "$ME" --arg t "$t" --argjson d "$DURATION" '
        .spec.leaseTransitions = ((.spec.leaseTransitions // 0) + (if (.spec.holderIdentity // "") == "" then 0 else 1 end))
        | .spec.holderIdentity = $me | .spec.acquireTime = $t | .spec.renewTime = $t | .spec.leaseDurationSeconds = $d' <<<"$lease")" \
        -n "$NS" replace -f - || rc=$?
      [ "$rc" = 3 ] && continue
      return "$rc"
    fi
    since="held by $holder since $(jq -r '.spec.acquireTime // "unknown"' <<<"$lease"), renewed $(jq -r '.spec.renewTime // "never"' <<<"$lease")"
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

# renew_loop <parent pid>: renew every third of the duration while the
# parent lives; if someone else holds the lock, say so and stop (the release
# then fails the run). A failed read or write is retried at the next turn:
# two remain before the lease expires.
renew_loop() {
  local parent=$1 every=$((DURATION / 3)) lease holder
  [ "$every" -ge 1 ] || every=1
  while kill -0 "$parent" 2>/dev/null; do
    # Its output elsewhere, so a sleep left behind holds no caller's pipe.
    sleep "$every" >/dev/null 2>&1 &
    wait $! || true
    kill -0 "$parent" 2>/dev/null || return 0
    lease=$(read_lease) || continue
    holder=$(holder_of "$lease")
    if [ "$holder" != "$ME" ]; then
      say "FAIL - lost the cluster lock while the command ran: it is held by ${holder:-nobody}"
      return 0
    fi
    kc "$(jq --arg t "$(now_iso)" '.spec.renewTime = $t' <<<"$lease")" -n "$NS" replace -f - || true
  done
}

# release: contract rule 4. Fails if the lock is no longer ours.
# shellcheck disable=SC2329 # called from finish, the EXIT trap
release() {
  local lease holder rc tries=0
  while [ "$tries" -lt 5 ]; do
    tries=$((tries + 1))
    lease=$(read_lease) || return 1
    holder=$(holder_of "$lease")
    if [ -z "$lease" ] || [ "$holder" != "$ME" ]; then
      say "FAIL - lost the cluster lock while the command ran: it is held by ${holder:-nobody}; left alone"
      return 1
    fi
    rc=0
    kc "$(jq -n --arg rv "$(jq -r .metadata.resourceVersion <<<"$lease")" \
      '{kind: "DeleteOptions", apiVersion: "v1", preconditions: {resourceVersion: $rv}}')" \
      delete --raw "/apis/coordination.k8s.io/v1/namespaces/$NS/leases/$NAME" -f - || rc=$?
    [ "$rc" = 3 ] && continue
    [ "$rc" = 0 ] && say "released the cluster lock"
    return "$rc"
  done
  say "could not release the cluster lock: it kept changing"
  return 1
}

RENEWER="" CMD="" HELD=""
# shellcheck disable=SC2329 # the EXIT trap
finish() {
  local rc=$?
  trap - EXIT INT TERM
  [ -z "$CMD" ] || kill -TERM "$CMD" 2>/dev/null || true
  [ -z "$RENEWER" ] || {
    kill "$RENEWER" 2>/dev/null || true
    wait "$RENEWER" 2>/dev/null || true
  }
  # release says so, and leaves it alone, if it is no longer ours.
  if [ -n "$HELD" ] && ! release; then
    [ "$rc" != 0 ] || rc=1
  fi
  [ -z "$BIN" ] || rm -rf "$BIN"
  exit "$rc"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

acquire
HELD=1
say "took the cluster lock (lease $NAME in $NS) as $ME"
renew_loop "$$" &
RENEWER=$!
# In the background and waited for, so a signal reaches the trap at once.
"$@" &
CMD=$!
rc=0
wait "$CMD" || rc=$?
CMD=""
exit "$rc"
