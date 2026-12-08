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
# scripts/lib.sh) is kept even if it carries the label. Prints one
# "swept - <object>" line per object, and a count.
#
# Runs at the start of every run on OpenShift (scripts/smoke-test.sh with
# SMOKE_LEFTOVERS=fail) and nightly (.github/workflows/openshift-janitor.yaml).
# Safe only while no other run is in progress: every job on the cluster
# shares the concurrency group openshift-smoke, and holds the cluster lock
# (scripts/cluster-lock.sh) against other repositories' jobs. Fails if it
# cannot list or delete.
set -euo pipefail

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

swept=0 failed=0
for obj in $(printf '%s\n%s\n' "$objects" "$(printf '%s\n' "$namespaces" | grep '^namespace/smoke-' || true)" | grep -v '^$' | sort -u); do
  if grep -qxF -- "$obj" <<<"$mine"; then
    echo "kept  - $obj (the runner's own RBAC)"
    continue
  fi
  target=$obj
  if [ "$projects" = true ] && [[ "$obj" == namespace/* ]]; then
    target="projects.project.openshift.io/${obj#namespace/}"
  fi
  if kubectl delete "$target" --wait=false --ignore-not-found >/dev/null 2>&1; then
    echo "swept - $obj"
    swept=$((swept + 1))
  else
    echo "smoke-sweep: could not delete $obj" >&2
    failed=1
  fi
done
echo "smoke-sweep: $swept object(s) left by earlier runs removed"
exit "$failed"
