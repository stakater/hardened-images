#!/usr/bin/env bash
# Remove what earlier smoke-test runs left on a long-lived cluster:
#   scripts/smoke-sweep.sh
#
# Deletes every cluster-scoped object that carries the label
# stakater.com/smoke-run (a run puts it on its namespace when it makes it,
# and on every cluster-scoped object that appeared during the run, before its
# cleanup), and every namespace whose name starts with "smoke-". A project is
# deleted through OpenShift's project API, so the runner needs no right to
# delete namespaces it did not make. The runner's own RBAC (runner_protected,
# scripts/lib.sh) is kept even if it carries the label. Waits up to
# SMOKE_SWEEP_TIMEOUT seconds (default 120) for the deletes to finish, then
# prints one "swept - <object>" line per object that is gone, one
# "still terminating - <object> (finalizers: ...)" line per object a finalizer
# still holds, and a count. A held object does not fail the sweep (it would
# fail every image's run): the run whose test installs it fails, at the CRD
# guard (scripts/smoke-test.sh), and scripts/cluster-hygiene.sh lists it.
#
# Runs at the start of every run on OpenShift (scripts/smoke-test.sh with
# SMOKE_LEFTOVERS=fail) and nightly (.github/workflows/openshift-janitor.yaml).
# Safe only while no other run is in progress: every job on the cluster
# shares the concurrency group openshift-smoke, and holds the cluster lock
# (scripts/cluster-lock.sh) against other repositories' jobs. Fails if it
# cannot list or delete.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

LABEL=stakater.com/smoke-run
die() {
  echo "smoke-sweep: $*" >&2
  exit 1
}
# The janitor's runner has no kubectl of its own.
if ! command -v kubectl >/dev/null; then
  BIN=$(mktemp -d)
  trap 'rm -rf "$BIN"' EXIT
  pinned_kubectl "$BIN" || die "could not get kubectl from $KUBECTL_IMAGE"
  export PATH="$BIN:$PATH"
fi

kinds=$(cluster_listable_kinds) || die "cannot read which cluster-scoped kinds this identity can list"
[ -n "$kinds" ] || die "this identity can list no cluster-scoped kind, so nothing can be swept"
# kubectl's warnings (a deprecated kind) go to stderr and are never read as
# object names (2026-12-07: the words of one were "deleted", SA-10141).
err=$(mktemp)
objects=$(kubectl get "$(printf '%s\n' "$kinds" | paste -sd, -)" -l "$LABEL" -o name 2>"$err") ||
  die "cannot list the objects labelled $LABEL: $(cat "$err")"
rm -f "$err"
# The runner's own RBAC is never swept, even if a run labelled it (2026-12-04:
# a sweep deleted the runner's ClusterRole).
mine=$(runner_protected) ||
  die "cannot tell who this identity is, or read the ClusterRoleBindings, so the runner's own RBAC cannot be told from a leftover"
namespaces=""
if printf '%s\n' "$kinds" | grep -qx namespaces; then
  err=$(mktemp)
  namespaces=$(kubectl get namespaces -o name 2>"$err") || die "cannot list namespaces: $(cat "$err")"
  rm -f "$err"
fi
projects=false
kubectl api-resources --api-group=project.openshift.io -o name 2>/dev/null | grep -qx projects.project.openshift.io && projects=true

swept=0 failed=0 deleted=""
# Nothing to sweep is an empty list, not a failure: grep finds no line and
# exits 1, which the ERR trap would report (2026-12-20, every OpenShift run).
for obj in $(printf '%s\n%s\n' "$objects" "$(printf '%s\n' "$namespaces" | grep '^namespace/smoke-' || true)" | { grep -v '^$' || true; } | sort -u); do
  if grep -qxF -- "$obj" <<<"$mine"; then
    echo "kept  - $obj (the runner's own RBAC)"
    continue
  fi
  target=$obj
  if [ "$projects" = true ] && [[ "$obj" == namespace/* ]]; then
    target="projects.project.openshift.io/${obj#namespace/}"
  fi
  if kubectl delete "$target" --wait=false --ignore-not-found >/dev/null 2>&1; then
    deleted="$deleted $obj"
  else
    echo "smoke-sweep: could not delete $obj" >&2
    failed=1
  fi
done
# A delete is only a request: an object a finalizer holds stays, "Terminating"
# (2026-12-10: three such were printed as swept by every run for a day).
# held_of <object>: nothing once it is gone, else what holds it. An object
# whose kind the cluster no longer serves went with its CRD, swept just now.
held_of() {
  local out
  if ! out=$(kubectl get "$1" --ignore-not-found -o json 2>"$err"); then
    ! grep -q "doesn't have a resource type" "$err" || return 0
    die "cannot tell whether $1 is gone: $(head -c 300 "$err")"
  fi
  [ -z "$out" ] || jq -r "$HELD_JQ"'held' <<<"$out"
}
err=$(mktemp)
pending=$deleted
deadline=$(($(date +%s) + ${SMOKE_SWEEP_TIMEOUT:-120}))
while [ -n "$pending" ]; do
  still=""
  for obj in $pending; do
    why=$(held_of "$obj") || exit 1
    [ -z "$why" ] || still="$still $obj"
  done
  pending=$still
  [ -n "$pending" ] && [ "$(date +%s)" -lt "$deadline" ] || break
  sleep 3
done
stuck=0
for obj in $deleted; do
  why=""
  case " $pending " in *" $obj "*) why=$(held_of "$obj") || exit 1 ;; esac
  if [ -n "$why" ]; then
    echo "still terminating - $obj ($why)"
    stuck=$((stuck + 1))
  else
    echo "swept - $obj"
    swept=$((swept + 1))
  fi
done
rm -f "$err"
if [ "$stuck" -gt 0 ]; then
  echo "smoke-sweep: $swept object(s) left by earlier runs removed, $stuck still terminating (a finalizer holds each: a person must clear them)"
else
  echo "smoke-sweep: $swept object(s) left by earlier runs removed"
fi
exit "$failed"
