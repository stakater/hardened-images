#!/usr/bin/env bash
# Find, and with --apply remove, what earlier test runs of ours left on the
# dedicated OpenShift test cluster, and what is dead there (story P.2i,
# SA-10168):
#   scripts/cluster-hygiene.sh            list, one line per object, exit 0
#   scripts/cluster-hygiene.sh --apply    delete exactly the "remove" lines
#
# Each line is "remove - <kind.group/name>: <reason>" or
# "person - <kind.group/name>: <reason>" (needs a person; never deleted).
# Candidates:
#   (a) objects labelled stakater.com/test-owner=hardened-images or
#       stakater.com/smoke-run (smoke-test.sh sets both): no test runs while
#       this holds the cluster's concurrency group, so none is a running
#       test's. One whose test-owner is someone else's is not ours.
#   (b) unmarked objects matching what one of our image tests installs: a CRD
#       of a group in any images/*/smoke/crd-groups.txt (not "unserved"), or
#       a webhook configuration, ClusterRole or ClusterRoleBinding matching
#       scripts/hygiene-ours.txt; only if nothing else manages it (no OLM
#       label, no ownerReferences, no Helm release whose namespace still
#       exists). Named as ours but still serving or binding outside a smoke-*
#       namespace, or a CRD whose group a live webhook checks: a person. A
#       CRD of such a group that something does manage is never removable,
#       but it is listed, for a person, with who manages it: it fails the CRD
#       guard of every image that installs its group (scripts/smoke-test.sh).
#   (c) webhook configurations every webhook of which calls a Service that
#       does not exist (the API server waits for it until it times out),
#       whatever their name; partly dead, or managed by something: a person.
# A CRD that would be removed is listed only after its custom resources are
# counted: any outside a smoke-* namespace, any unmarked cluster-scoped one,
# or a list that fails makes it "in use": a person.
# A listed object that is being deleted and is still there says since when,
# and which finalizers hold it: --apply cannot remove it if the controller
# that would release them is gone (docs/testing.md).
#
# Never listed: the runner's own RBAC (runner_protected, lib.sh), what
# scripts/leftovers-allowed.txt names, OpenShift's own objects (a name
# starting system: or openshift, or a release.openshift.io annotation). The
# log is public: names and reasons only, namespace names only, no spec.
# --apply deletes webhooks first, then CRDs, then RBAC, then the rest, by
# name; then gets each again and fails if any is still there.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

ROOT=$(cd "$(dirname "$0")/.." && pwd)
OURS=${HYGIENE_OURS:-$ROOT/scripts/hygiene-ours.txt}
ALLOWED=${SMOKE_LEFTOVERS_ALLOWED:-$ROOT/scripts/leftovers-allowed.txt}
TIMEOUT=${HYGIENE_DELETE_TIMEOUT:-180}
die() {
  echo "cluster-hygiene: $*" >&2
  exit 1
}
usage() {
  echo "usage: scripts/cluster-hygiene.sh [--apply]" >&2
  exit 2
}
APPLY=false
case "$#:${1:-}" in
  0:) ;;
  1:--apply) APPLY=true ;;
  *) usage ;;
esac

W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
# The runner has no kubectl of its own.
if ! command -v kubectl >/dev/null; then
  mkdir "$W/bin"
  pinned_kubectl "$W/bin" || die "could not get kubectl from $KUBECTL_IMAGE"
  export PATH="$W/bin:$PATH"
fi
get() { # <file> <kubectl args...>
  local out=$1
  shift
  kubectl "$@" >"$W/$out" 2>"$W/err" || die "cannot run kubectl $*: $(head -c 300 "$W/err")"
}

kinds=$(cluster_listable_kinds) || die "cannot read which cluster-scoped kinds this identity can list"
[ -n "$kinds" ] || die "this identity can list no cluster-scoped kind"
csv=$(printf '%s\n' "$kinds" | paste -sd, -)
get labelled.json get "$csv" -l stakater.com/smoke-run -o json
get owned.json get "$csv" -l stakater.com/test-owner -o json
runner_protected >"$W/runner" ||
  die "cannot tell who this identity is, or read the ClusterRoleBindings, so the runner's own RBAC cannot be told from a leftover"
get crd.json get customresourcedefinitions.apiextensions.k8s.io -o json
get mwc.json get mutatingwebhookconfigurations.admissionregistration.k8s.io -o json
get vwc.json get validatingwebhookconfigurations.admissionregistration.k8s.io -o json
get cr.json get clusterroles.rbac.authorization.k8s.io -o json
get crb.json get clusterrolebindings.rbac.authorization.k8s.io -o json
get services.json get services -A -o json
get namespaces get namespaces -o name

# What our tests install: CRD groups per image, and named objects.
for f in "$ROOT"/images/*/smoke/crd-groups.txt; do
  [ -f "$f" ] || continue
  img=$(basename "$(dirname "$(dirname "$f")")")
  sed 's/#.*//' "$f" | awk -v img="$img" 'NF && $2 != "unserved" { print img "\t" $1 }'
done | jq -R -s 'split("\n") | map(select(. != "") | split("\t") | { image: .[0], group: .[1] })' >"$W/groups.json"
grep -vE '^[[:space:]]*(#|$)' "$OURS" |
  jq -R -s 'split("\n") | map(select(. != "") | capture("^(?<re>.*?)  # (?<why>.*)$"))' >"$W/ours.json"
sed -e 's/#.*//' -e 's/[[:space:]]*$//' -e '/^$/d' "$ALLOWED" | jq -R -s 'split("\n") | map(select(. != ""))' >"$W/allowed.json"
jq -R -s 'split("\n") | map(select(. != ""))' "$W/runner" >"$W/runner.json"
sed 's#^namespace/##' "$W/namespaces" | jq -R -s 'split("\n") | map(select(. != ""))' >"$W/ns.json"
jq '[.items[] | "\(.metadata.namespace)/\(.metadata.name)"]' "$W/services.json" >"$W/svc.json"

# One line per candidate: order, status, kubectl name, reason, and "crd" when
# its custom resources must still be counted.
jq -r -n \
  --slurpfile labelled "$W/labelled.json" --slurpfile owned "$W/owned.json" \
  --slurpfile crd "$W/crd.json" --slurpfile mwc "$W/mwc.json" --slurpfile vwc "$W/vwc.json" \
  --slurpfile cr "$W/cr.json" --slurpfile crb "$W/crb.json" \
  --slurpfile groups "$W/groups.json" --slurpfile ours "$W/ours.json" --slurpfile allowed "$W/allowed.json" \
  --slurpfile runner "$W/runner.json" --slurpfile ns "$W/ns.json" --slurpfile svc "$W/svc.json" "$HELD_JQ"'
def has($a; $x): any($a[]; . == $x);
def stuck: if .metadata.deletionTimestamp then "; stuck deleting since \(.metadata.deletionTimestamp) (\(held))" else "" end;
def kname: ((.kind // "") | ascii_downcase)
  + (if ((.apiVersion // "v1") | test("/")) then "." + (.apiVersion | sub("/[^/]*$"; "")) else "" end)
  + "/" + .metadata.name;
def labels: .metadata.labels // {};
def annos: .metadata.annotations // {};
def owner: labels["stakater.com/test-owner"];
def foreign: owner != null and owner != "hardened-images";
def ours_label: (owner == "hardened-images") or (owner == null and labels["stakater.com/smoke-run"] != null);
def testns: test("^smoke-");
def never: kname as $n | has($runner[0]; $n) or any($allowed[0][]; . as $re | $n | test($re))
  or (.metadata.name | test("^(system:|openshift)"))
  or (annos | keys | any(test("^(include\\.)?release\\.openshift\\.io/")));
def manager:
  (annos["meta.helm.sh/release-namespace"] // "") as $hns
  | if (labels | keys | any(startswith("operators.coreos.com/") or startswith("olm."))) then "managed by OLM"
    elif ((.metadata.ownerReferences // []) | length) > 0 then "owned by \(.metadata.ownerReferences[0].kind) \(.metadata.ownerReferences[0].name)"
    elif $hns != "" and has($ns[0]; $hns) then "Helm release \(annos["meta.helm.sh/release-name"] // "?") in namespace \($hns), which still exists"
    else null end;
def pattern: kname as $n | first($ours[0][] | select(.re as $re | $n | test($re))) // null;
def order: kname | if test("^(mutating|validating)webhookconfiguration\\.") then 1
  elif test("^customresourcedefinition\\.") then 2
  elif test("^clusterrole(binding)?\\.") then 3 else 4 end;
def line($status; $why; $crd): [order, $status, kname, $why + stuck, $crd] | @tsv;

# (a) labelled as a test of ours.
([$labelled[0].items[], $owned[0].items[]] | unique_by(kname)
  | map(select(ours_label and (never | not)))) as $mine
| ($mine | map(kname)) as $minenames
| def by_run: "labelled by a test run of ours (\(labels["stakater.com/smoke-run"] // "stakater.com/test-owner=hardened-images")); no test runs while this job holds the cluster";

# (c) and (b) webhook configurations.
([$mwc[0].items[], $vwc[0].items[]] | map(select(never | not))) as $hooks
| ($hooks | map(. as $h
    | ([.webhooks[]?.clientConfig.service // empty | "\(.namespace)/\(.name)"] | unique) as $svcs
    | ($svcs - $svc[0]) as $missing
    | pattern as $p
    | (if $p then "matches ours (scripts/hygiene-ours.txt)" else "not one of ours" end) as $mine_txt
    | if has($minenames; kname) then { h: $h, s: "remove", why: by_run }
      elif ($missing | length) > 0 then
        if ($missing | length) < ($svcs | length) then { h: $h, s: "person", why: "partly dead: \($missing | join(", ")) does not exist, its other services do; \($mine_txt): needs a person" }
        elif foreign then { h: $h, s: "person", why: "dead: \($missing | join(", ")) does not exist, but another test owner (\(owner)) marked it: needs a person" }
        elif manager then { h: $h, s: "person", why: "dead: \($missing | join(", ")) does not exist, but \(manager): needs a person" }
        else { h: $h, s: "remove", why: "dead: its service \($missing | join(", ")) does not exist, so the API server waits for it until it times out; \($mine_txt)" } end
      elif $p and (foreign | not) and (manager == null) then
        if all($svcs[]; split("/")[0] | testns) then { h: $h, s: "remove", why: "named as ours (scripts/hygiene-ours.txt), unmarked, nothing else manages it, its service only in a test namespace" }
        else { h: $h, s: "person", why: "named as ours (scripts/hygiene-ours.txt), but its service \([$svcs[] | select(split("/")[0] | testns | not)] | join(", ")) runs outside a test namespace: needs a person" } end
      else empty end)) as $hookv
| ($hookv | map(select(.s == "remove") | .h | kname)) as $hooksgone
| ([$hooks[] | select(has($hooksgone; kname) | not) | .webhooks[]?.rules[]?.apiGroups[]? | select(. != "*")] | unique) as $livegroups
| ([$hooks[] | select(has($hooksgone; kname) | not) | {n: .metadata.name, g: [.webhooks[]?.rules[]?.apiGroups[]?]}]) as $livehooks

# (b) CRDs.
| ($crd[0].items | map(select(never | not)) | map(. as $c
    | (.metadata.name | sub("^[^.]*\\."; "")) as $g
    | if has($minenames; kname) then { c: $c, s: "remove", why: by_run, crd: "crd" }
      elif foreign then empty
      else ([$groups[0][] | . as $e | select($e.group == $g or ($g | endswith("." + $e.group))) | .image] | unique) as $imgs
        | if ($imgs | length) == 0 then empty
          elif manager then { c: $c, s: "person", why: "an unmarked CRD of a group the tests of \($imgs | join(", ")) install (smoke/crd-groups.txt), which fails their CRD guard, but \(manager): not removed, needs a person", crd: "" }
          elif has($livegroups; $g) then { c: $c, s: "person", why: "an unmarked CRD of a group our tests install, but the live webhook configuration \([$livehooks[] | select(has(.g; $g)) | .n] | join(", ")) checks its group: needs a person", crd: "" }
          else { c: $c, s: "remove", why: "an unmarked CRD of a group the tests of \($imgs | join(", ")) install (smoke/crd-groups.txt); nothing else manages it", crd: "crd" } end
      end)) as $crdv

# (b) RBAC: bindings first, then the roles they use.
| ($crb[0].items | map(select(never | not)) | map(. as $b
    | if has($minenames; kname) then { o: $b, s: "remove", why: by_run }
      elif foreign or manager or (pattern == null) then empty
      else ([.subjects[]? | select(.kind == "ServiceAccount") | .namespace | select((testns | not) and has($ns[0]; .))] | unique) as $live
        | if ($live | length) > 0 then { o: $b, s: "person", why: "named as ours (scripts/hygiene-ours.txt), but binds a service account in \($live | join(", ")), which exists: needs a person" }
          else { o: $b, s: "remove", why: "named as ours (scripts/hygiene-ours.txt), unmarked, nothing else manages it, binds no service account of a live namespace" } end
      end)) as $crbv
| ($crbv | map(select(.s == "remove") | .o.metadata.name)) as $crbgone
| ($cr[0].items | map(select(never | not)) | map(. as $r
    | if has($minenames; kname) then { o: $r, s: "remove", why: by_run }
      elif foreign or manager or (pattern == null) then empty
      else ([$crb[0].items[] | select(.roleRef.kind == "ClusterRole" and .roleRef.name == $r.metadata.name and (has($crbgone; .metadata.name) | not)) | .metadata.name]) as $users
        | if ($users | length) > 0 then { o: $r, s: "person", why: "named as ours (scripts/hygiene-ours.txt), but the ClusterRoleBinding \($users | join(", ")) still uses it: needs a person" }
          else { o: $r, s: "remove", why: "named as ours (scripts/hygiene-ours.txt), unmarked, nothing else manages it, no binding uses it" } end
      end)) as $crv

| ($hookv[] | . as $v | $v.h | line($v.s; $v.why; ""))
  , ($crdv[] | . as $v | $v.c | line($v.s; $v.why; $v.crd))
  , ($crbv[], $crv[] | . as $v | $v.o | line($v.s; $v.why; ""))
  , ($mine[] | select(order == 4) | line("remove"; by_run; ""))
' >"$W/candidates.tsv" || die "could not classify the cluster's objects"

# Count each removable CRD's custom resources (namespace names only).
: >"$W/list.tsv"
while IFS=$'\t' read -r order status obj why crd; do
  if [ "$crd" = crd ]; then
    name=${obj#*/}
    if kubectl get "$name" -A -o json >"$W/crs.json" 2>/dev/null </dev/null; then
      IFS='|' read -r total clus outs nss <<<"$(jq -r '
        [.items[] | select(.metadata.namespace != null) | .metadata.namespace] as $n
        | [.items[] | select(.metadata.namespace == null and (.metadata.labels["stakater.com/test-owner"] // "") != "hardened-images")] as $c
        | ($n | unique) as $nss
        | [($n | length), ($c | length), ($nss | map(select(test("^smoke-") | not)) | join(", ")), ($nss | join(", "))]
        | map(tostring) | join("|")' "$W/crs.json")"
      if [ -n "$outs" ] || [ "$clus" -gt 0 ]; then
        status=person
        why="in use: $total namespaced custom resource(s)${outs:+, some outside test namespaces, in $outs}; $clus unmarked cluster-scoped: needs a person"
      elif [ "$total" -gt 0 ]; then
        why="$why; $total custom resource(s), only in test namespaces: $nss"
      else
        why="$why; no custom resources"
      fi
    else
      status=person
      why="$why, but could not list its custom resources: needs a person"
    fi
  fi
  printf '%s\t%s\t%s\t%s\n' "$order" "$status" "$obj" "$why" >>"$W/list.tsv"
done <"$W/candidates.tsv"
LC_ALL=C sort -t$'\t' -k1,1n -k3,3 "$W/list.tsv" | awk -F'\t' '{ printf "%-6s - %s: %s\n", $2, $3, $4 }'
removable=$(awk -F'\t' '$2 == "remove"' "$W/list.tsv" | LC_ALL=C sort -t$'\t' -k1,1n -k3,3 | cut -f3)
nrem=$(printf '%s' "$removable" | grep -c . || true)
nper=$(awk -F'\t' '$2 == "person"' "$W/list.tsv" | grep -c . || true)
echo "cluster-hygiene: $nrem removable, $nper need a person"

if [ "$APPLY" = false ]; then
  echo "cluster-hygiene: dry run, nothing deleted (--apply deletes the $nrem removable objects)"
  exit 0
fi
projects=false
kubectl api-resources --api-group=project.openshift.io -o name 2>/dev/null | grep -qx projects.project.openshift.io && projects=true
failed=0
for obj in $removable; do
  target=$obj
  if [ "$projects" = true ] && [[ "$obj" == namespace/* ]]; then target="projects.project.openshift.io/${obj#namespace/}"; fi
  if kubectl delete "$target" --ignore-not-found --timeout="${TIMEOUT}s" >/dev/null 2>"$W/err"; then
    echo "deleted - $obj"
  else
    echo "cluster-hygiene: could not delete $obj: $(head -c 300 "$W/err")" >&2
    failed=1
  fi
done
left=""
for obj in $removable; do
  if ! still=$(kubectl get "$obj" --ignore-not-found -o name 2>/dev/null); then
    left="$left $obj(could not check)"
  elif [ -n "$still" ]; then
    left="$left $obj"
  fi
done
[ -z "$left" ] || die "still there after --apply:$left"
[ "$failed" = 0 ] || die "some deletes failed (above)"
echo "cluster-hygiene: $nrem object(s) removed"
