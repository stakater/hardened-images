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
# Also deleted: every webhook configuration whose service is in a smoke-
# namespace (a controller such as Kyverno's registers one at run time, with no
# run label; ADR-007 rev 8 rule 6). And before it gives up on an object of
# ours still terminating, it clears what holds it (rule 4): for a held CRD,
# and for each CRD a held smoke- namespace names as still holding content,
# it removes the finalizers of the custom resources whose controller went
# with its test: one in a smoke- namespace, or cluster-scoped of a CRD that
# carries the run label; never one whose stakater.com/test-owner is another
# owner's; only while no pod is running or pending in its namespace (for a
# cluster-scoped one, the namespace its CRD's run label names). Each is
# printed as "cleared - ...", and the sweep waits again. A finalizer of a
# built-in kind (a namespace's, a CRD's) is never removed.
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

# A job that joined a live shared session (scripts/cluster-lock.sh) never
# sweeps: every smoke- project and run label then includes the session's
# other members, still running. The session's first member swept; each job
# still removes its own run (ADR-007 rev 8, clarification of 2027-01-01).
if [ "${CLUSTER_LOCK_MODE:-}" = member ]; then
  echo "smoke-sweep: skipped: this job joined a live shared session, whose first member swept; this run still removes its own objects"
  exit 0
fi

LABEL=stakater.com/smoke-run
# webhooks_serving <ERE>: the webhook configurations (kubectl names) with a
# webhook whose service is in a namespace matching <ERE>. One a controller
# registers at run time (Kyverno's) carries no run label, but it is the run's
# by the service it calls, in the run's project (ADR-007 rev 8 rule 6).
webhooks_serving() {
  local out
  out=$(kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o json) || return 1
  [ -n "$out" ] || return 0
  jq -r --arg re "$1" '.items[] | select(any(.webhooks[]?; (.clientConfig.service.namespace // "") | test($re)))
    | "\(.kind | ascii_downcase).admissionregistration.k8s.io/\(.metadata.name)"' <<<"$out"
}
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
webhooks=$(webhooks_serving '^smoke-') || die "cannot list the webhook configurations"
projects=false
kubectl api-resources --api-group=project.openshift.io -o name 2>/dev/null | grep -qx projects.project.openshift.io && projects=true

swept=0 failed=0 deleted=""
# Nothing to sweep is an empty list, not a failure: grep finds no line and
# exits 1, which the ERR trap would report (2026-12-20, every OpenShift run).
for obj in $(printf '%s\n%s\n%s\n' "$objects" "$webhooks" "$(printf '%s\n' "$namespaces" | grep '^namespace/smoke-' || true)" | { grep -v '^$' || true; } | sort -u); do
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
# wait_gone: keep in $pending what is still held, up to SMOKE_SWEEP_TIMEOUT.
wait_gone() {
  local deadline obj why still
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
}
# clear_crd <crd name>: remove the finalizers of its custom resources that are
# ours and whose controller is gone (ADR-007 rev 8 rule 4); counts in $cleared.
clear_crd() {
  local crd=$1 def run items ns name owner fins where podns running
  def=$(kubectl get "customresourcedefinition.apiextensions.k8s.io/$crd" --ignore-not-found -o json 2>"$err") ||
    die "cannot read CRD $crd: $(head -c 300 "$err")"
  [ -n "$def" ] || return 0 # a built-in kind, or gone
  run=$(jq -r '.metadata.labels["stakater.com/smoke-run"] // ""' <<<"$def")
  items=$(kubectl get "$crd" -A -o json 2>"$err") || die "cannot list the custom resources of $crd: $(head -c 300 "$err")"
  [ -n "$items" ] || return 0
  # "|", not a tab: read joins empty fields between whitespace separators.
  while IFS='|' read -r ns name owner fins; do
    [ -n "$name" ] || continue
    if [ -n "$owner" ] && [ "$owner" != hardened-images ]; then
      echo "kept  - $crd/$name${ns:+ in $ns} (finalizers: $fins): its test owner is $owner"
      continue
    fi
    if [ -n "$ns" ]; then
      case "$ns" in smoke-*) ;; *) continue ;; esac # not in a project of ours
      podns=$ns where="in $ns, a project of ours"
    else
      [ -n "$run" ] || continue # a cluster-scoped one of a CRD no run of ours made
      podns=$run where="cluster-scoped, of a CRD run $run made"
    fi
    running=$(kubectl -n "$podns" get pods -o json 2>"$err" |
      jq '[.items[]? | select(.status.phase == "Running" or .status.phase == "Pending")] | length') ||
      die "cannot list the pods in $podns: $(head -c 300 "$err")"
    if [ "${running:-0}" -gt 0 ]; then
      echo "kept  - $crd/$name${ns:+ in $ns} (finalizers: $fins): $running pod(s) still running in $podns could release it"
      continue
    fi
    kubectl ${ns:+-n "$ns"} patch "$crd/$name" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>"$err" ||
      die "could not clear the finalizers of $crd/$name${ns:+ in $ns}: $(head -c 300 "$err")"
    echo "cleared - $crd/$name${ns:+ in $ns} (finalizers: $fins): $where, no pod left in $podns to release it"
    cleared=$((cleared + 1))
  done < <(jq -r '.items[]? | select((.metadata.finalizers // []) | length > 0)
    | [(.metadata.namespace // ""), .metadata.name, (.metadata.labels["stakater.com/test-owner"] // ""), (.metadata.finalizers | join(", "))] | join("|")' <<<"$items")
}
pending=$deleted
wait_gone
# Rule 4: what still holds an object of ours. A held CRD is held by its own
# custom resources; a held namespace names the CRDs whose resources remain.
cleared=0
if [ -n "$pending" ]; then
  crds=""
  for obj in $pending; do
    case "$obj" in
      customresourcedefinition.apiextensions.k8s.io/*) crds="$crds ${obj#*/}" ;;
      namespace/smoke-*)
        out=$(kubectl get "$obj" --ignore-not-found -o json 2>"$err") || die "cannot read $obj: $(head -c 300 "$err")"
        [ -z "$out" ] || crds="$crds $(jq -r '[.status.conditions[]? | select(.type == "NamespaceContentRemaining") | .message
          | scan("([a-z0-9][a-z0-9.-]*) has [0-9]+ resource instances") | .[0]] | join(" ")' <<<"$out")"
        ;;
    esac
  done
  for crd in $(tr ' ' '\n' <<<"$crds" | { grep -v '^$' || true; } | sort -u); do
    clear_crd "$crd"
  done
  [ "$cleared" -eq 0 ] || wait_gone
fi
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
cleared_note=""
[ "$cleared" -eq 0 ] || cleared_note=", $cleared custom resource(s) whose controller was gone cleared of their finalizers"
if [ "$stuck" -gt 0 ]; then
  echo "smoke-sweep: $swept object(s) left by earlier runs removed$cleared_note, $stuck still terminating (a finalizer holds each: a person must clear them)"
else
  echo "smoke-sweep: $swept object(s) left by earlier runs removed$cleared_note"
fi
exit "$failed"
