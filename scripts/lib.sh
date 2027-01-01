#!/usr/bin/env bash
# Shared by the factory scripts. Source it; do not run it.
#
# Sets ENGINE (docker unless overridden) and loads the pinned tool images from
# tools.env. A variable already set in the environment wins, so a caller can
# override one tool without editing the file.

ENGINE=${ENGINE:-docker}

_lib_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
[ -f "$_lib_root/tools.env" ] || {
  echo "lib.sh: $_lib_root/tools.env not found" >&2
  exit 1
}
while IFS='=' read -r _key _value; do
  case "$_key" in '' | \#*) continue ;; esac
  [ -n "${!_key:-}" ] || export "$_key=$_value"
done <"$_lib_root/tools.env"
unset _lib_root _key _value

# SOURCES_LISTED: a jq test, on image.yaml as JSON, of whether the image
# carries a compiled-in sources list (scripts/sources-sbom.sh, ADR-008 rev 4
# and rev 6): a compiledIn extra source, the main source's own purl or CPE,
# vendor.info files, or the lock of a signed source archive. Shared by
# sources-sbom.sh, scan-image.sh and site-data.sh, so the three cannot drift.
# shellcheck disable=SC2034 # used by the scripts that source this file
SOURCES_LISTED='(any(.build.extraSources[]?; .compiledIn == true)) or (.upstream.purl != null) or (.upstream.cpe != null) or (((.build.sourcesSbom.vendorInfo // []) | length) > 0) or (.upstream.sourceDist.lock != null)'

# script_file_problem <path>: why a kind: script deviation (story B.1, ADR-002
# rev 26, ADR-003 rev 18 §6) may not change this file of upstream's source, or
# nothing when it may. Such a deviation changes a file that is shipped and run
# as it is (a shell script or similar), never a source that is compiled, a
# build file, or a dependency manifest (those have their own deviations).
# Shared by fetch-source.sh and check-image.sh rule 41, so the two cannot drift.
script_file_problem() {
  local p=$1 base ext
  case "/$p/" in
    //* | */../* | */./* | *//*) echo "not a relative path inside the source" && return ;;
    */.git/* | */vendor/* | */node_modules/* | */third_party/*) echo "inside a vendored or generated directory" && return ;;
  esac
  base=${p##*/}
  ext=""
  case "$base" in *.*) ext=${base##*.} ;; esac
  case "$ext" in
    go | c | h | cc | cpp | cxx | c++ | hh | hpp | hxx | inc | m | mm | rs | java | kt | kts | scala | groovy | clj | cs | fs | vb | swift | zig | d | nim | cr | hs | ml | mli | erl | ex | exs | dart | f | f90 | for | s | S | asm | wasm | proto | y | yy | l | ll | js | mjs | cjs | jsx | ts | mts | cts | tsx | vue | svelte | sass | scss | less)
      echo "a compiled (or bundled) source, by its extension .$ext" && return ;;
    mk | cmake | am | ac | m4 | in | bazel | bzl | gradle | sbt | csproj | sln | gyp | gypi | ninja | spec | lock)
      echo "a build file, by its extension .$ext" && return ;;
  esac
  case "$base" in
    Makefile | GNUmakefile | makefile | CMakeLists.txt | configure | meson.build | meson_options.txt | BUILD | WORKSPACE | MODULE.bazel | build.rs | Cargo.toml | Containerfile | Dockerfile | Dockerfile.* | Containerfile.* | Justfile | justfile | Taskfile.yml | Taskfile.yaml | Rakefile | setup.py | setup.cfg | pyproject.toml | go.mod | go.sum | go.work | go.work.sum | package.json | package-lock.json | pnpm-lock.yaml | yarn.lock | requirements*.txt | pom.xml | lockfile.json | artifacts.lock.yaml | build.xml | .goreleaser.yml | .goreleaser.yaml)
      echo "a build file or dependency manifest, by its name" && return ;;
  esac
}

# load_image_pins <images/<name> or stacks/<name>>: export the test-fixture
# pins in its test-pins.env, the way tools.env is loaded above: a variable
# already set wins. A pin only one image's or stack's tests use lives there,
# not in tools.env, so an admission edits only its own directory (story DX.6,
# SA-10697). No file: nothing to load. Every script that runs one image's or
# stack's tests calls it (tests/run.sh checks that).
load_image_pins() {
  local f="${1%/}/test-pins.env" k v
  [ -f "$f" ] || return 0
  while IFS='=' read -r k v; do
    case "$k" in '' | \#*) continue ;; esac
    [ -n "${!k:-}" ] || export "$k=$v"
  done <"$f"
}

# run_name <prefix>: a name for a kind cluster, container, network or local
# image tag that this run alone uses (SA-10722, story DX.5). Several jobs may
# share one container engine (self-hosted runners), so a fixed name would let
# one job delete or overwrite another's. A random part always (two matrix
# entries of one job share the run, the attempt and the job), then, in CI, the
# run, attempt and job, to trace a leftover to its run. Lowercase letters,
# digits and '-', at most 40 characters (kind names a node <name>-control-plane);
# the prefix is cut first, so the random part survives.
run_name() {
  local prefix rand ci=""
  prefix=$(printf '%s' "$1" | tr 'A-Z_' 'a-z-' | tr -cd 'a-z0-9-' | cut -c1-16)
  rand=$(od -An -N4 -tx1 /dev/urandom | tr -cd 'a-f0-9')
  [ ${#rand} -eq 8 ] || {
    echo "run_name: could not read 4 random bytes from /dev/urandom" >&2
    return 1
  }
  [ -z "${GITHUB_RUN_ID:-}" ] || ci="-$GITHUB_RUN_ID-${GITHUB_RUN_ATTEMPT:-1}-${GITHUB_JOB:-}"
  printf '%s-%s%s\n' "${prefix%-}" "$rand" "$ci" | tr 'A-Z_' 'a-z-' | tr -cd 'a-z0-9-\n' | cut -c1-40 | sed 's/-*$//'
}

# kind_name_free <name> <what sets it>: fails, saying so, when a kind cluster
# of that name already exists. It is another run's, or one a person made:
# never delete it, and never run on it (SA-10722).
kind_name_free() {
  local clusters
  clusters=$(kind get clusters 2>/dev/null) || clusters=""
  if printf '%s\n' "$clusters" | grep -qxF -- "$1"; then
    echo "${0##*/}: a kind cluster named $1 already exists. It is not this run's, so it is left alone: unset $2 for a name of this run's own, or delete that cluster yourself" >&2
    return 1
  fi
}

# start_registry <name> [host port]: a throwaway registry container <name> on a
# network of the same name, published on 127.0.0.1; prints its host port. The
# engine chooses a free port unless one is given, and the port is read back,
# never assumed (SA-10722). Remove both with stop_registry <name>.
start_registry() {
  local name=$1 asked=${2:-} got
  "$ENGINE" network create "$name" >/dev/null || return 1
  "$ENGINE" run -d --name "$name" --network "$name" -p "127.0.0.1:$asked:5000" "$REGISTRY_IMAGE" >/dev/null || return 1
  got=$("$ENGINE" port "$name" 5000/tcp 2>/dev/null | sed -n 's/^127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p' | head -n 1)
  if [ -z "$got" ] || { [ -n "$asked" ] && [ "$got" != "$asked" ]; }; then
    echo "${0##*/}: could not read back the host port of registry $name (asked for '${asked:-any}', the engine said '$got')" >&2
    return 1
  fi
  echo "$got"
}
stop_registry() {
  "$ENGINE" rm -f "$1" >/dev/null 2>&1 || true
  "$ENGINE" network rm "$1" >/dev/null 2>&1 || true
}

# registry_auth: sets REGISTRY_AUTH_ARGS to the container-engine options that
# hand a tool in a container the current engine login (~/.docker/config.json,
# or the file named by REGISTRY_AUTH_FILE), or to nothing when there is none.
# Every tool that reads a private package needs it (crane, cosign, trivy,
# grype: all read DOCKER_CONFIG); without it they see a private package as
# missing (every GHCR package is private since 2026-12-31).
registry_auth() {
  local auth=${REGISTRY_AUTH_FILE:-${DOCKER_CONFIG:-$HOME/.docker}/config.json}
  REGISTRY_AUTH_ARGS=()
  if [ -f "$auth" ]; then REGISTRY_AUTH_ARGS=(-v "$auth:/auth/config.json:ro" -e DOCKER_CONFIG=/auth); fi
}

# crane <args...>: run crane from its pinned image, with the registry
# credentials of the current container-engine login if there is one
# (~/.docker/config.json, or the file named by REGISTRY_AUTH_FILE).
# REGISTRY_INSECURE=1 allows a plain-HTTP registry; TOOL_NETWORK joins a
# container network. Both are for the local rehearsal. CRANE_MOUNT
# (<host dir>:<path>[:ro]) mounts a directory, for a saved image.
crane() {
  local mounts=()
  registry_auth
  mounts=(${REGISTRY_AUTH_ARGS[@]+"${REGISTRY_AUTH_ARGS[@]}"})
  [ -z "${CRANE_MOUNT:-}" ] || mounts+=(-v "$CRANE_MOUNT")
  "$ENGINE" run --rm ${TOOL_NETWORK:+--network "$TOOL_NETWORK"} ${mounts[@]+"${mounts[@]}"} \
    "$CRANE_IMAGE" ${REGISTRY_INSECURE:+--insecure} "$@"
}

# mirror_of <registry/repository@sha256:...>: the same digest in our mirror of
# upstream reference images (story T.4, SA-10785), the upstream repository's
# last path element under UPSTREAM_MIRROR: public.ecr.aws/eks/x@sha256:d becomes
# ghcr.io/stakater/mirror/x@sha256:d. Flat, because GHCR refused to create the
# nested public.ecr.aws/eks/... package from Actions (DENIED, 2026-12-27); two
# upstream repositories with the same last element would share one package,
# which digests keep apart. Private, like every
# package (ADR-002 rev 23). scripts/mirror-upstream.sh fills it;
# scripts/check-parity.sh reads it.
UPSTREAM_MIRROR=${UPSTREAM_MIRROR:-ghcr.io/stakater/mirror}
mirror_of() {
  printf '%s/%s\n' "$UPSTREAM_MIRROR" "${1##*/}"
}

# run_with_limit <seconds> <cmd...>: run <cmd> and return its exit status; if
# it has not finished after <seconds>, say so on stderr, send TERM to its whole
# process group (so its own traps print what they know and clean up), KILL
# what is left RUN_LIMIT_GRACE seconds later (default 120), and return 124, as
# timeout(1) does. macOS has no timeout(1). Prow's entrypoint has the same
# timeout and grace_period (docs/references.md section 19).
run_with_limit() {
  local limit=$1 pid timer rc=0 waited=0
  shift
  # Job control gives the command its own process group, to stop it whole.
  set -m
  "$@" &
  pid=$!
  set +m
  # The clock is one plain process, so there is nothing of it to leave behind.
  sleep "$limit" &
  timer=$!
  while kill -0 "$pid" 2>/dev/null && kill -0 "$timer" 2>/dev/null; do sleep 1; done
  if kill -0 "$pid" 2>/dev/null; then
    echo "FAIL - the test did not finish within $limit s (stopped)" >&2
    kill -TERM -- "-$pid" 2>/dev/null || true
    # Let its traps print what they know and clean up, then stop what is left.
    while kill -0 -- "-$pid" 2>/dev/null && [ "$waited" -lt "${RUN_LIMIT_GRACE:-120}" ]; do
      sleep 1
      waited=$((waited + 1))
    done
    kill -KILL -- "-$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    rc=124
  else
    wait "$pid" || rc=$?
  fi
  kill "$timer" 2>/dev/null || true
  wait "$timer" 2>/dev/null || true
  return "$rc"
}

# pinned_kubectl <dir>: put kubectl from KUBECTL_IMAGE (tools.env) into <dir>,
# for a machine that has none (the OpenShift runner) or whose own is not the
# pinned one.
pinned_kubectl() { pinned_binary "$KUBECTL_IMAGE" /bin/kubectl "$1"; }
# pinned_helm <dir>: the same for helm, from HELM_IMAGE (tools.env).
pinned_helm() { pinned_binary "$HELM_IMAGE" /usr/bin/helm "$1"; }
# chart_tagged_ref <ref>: the reference with a tag. A digest-only one
# (name@sha256:...) gets "latest" before its digest; the digest still decides
# what is pulled. A chart that takes the image as repository and tag renders
# <name>:<tag>@<digest>, never name@digest, so the chart test sets, looks for
# and replaces this exact string (story T.3; issue #542: on OpenShift the
# published image is tested by digest alone, and no pod matched it).
chart_tagged_ref() {
  local ref=$1 name digest=""
  name=${ref%%@*}
  [ "$name" = "$ref" ] || digest="@${ref#*@}"
  case "${name##*/}" in *:*) ;; *) name="$name:latest" ;; esac
  printf '%s%s\n' "$name" "$digest"
}

# tool_ref <name:tag@sha256:...>: where a tool image is taken from. On the
# OpenShift runner (TOOLS_FROM_MIRROR=1), whose anonymous Docker Hub pulls are
# refused with 429 (run 52459539570, SA-11043), a Docker Hub tool comes from our
# mirror's copy of the same digest (mirror_of; filled by mirror-upstream.yaml
# with the pin's name), when the mirror has it. Otherwise, and everywhere
# else, the pin itself. The digest decides what runs, either way.
tool_ref() {
  local ref=$1 m
  if [ "${TOOLS_FROM_MIRROR:-}" = 1 ] && [[ "$ref" == docker.io/*@sha256:* ]]; then
    m=$(mirror_of "${ref%%@*}")
    m=${m%:*}@${ref##*@}
    if "$ENGINE" pull -q "$m" >/dev/null 2>&1; then
      echo "$m"
      return 0
    fi
    echo "note - $m is not in our mirror (mirror-upstream.yaml with the pin's name fills it): taking $ref" >&2
  fi
  echo "$ref"
}

pinned_binary() { # <image> <path in it> <dir>
  local cid
  cid=$("$ENGINE" create "$(tool_ref "$1")") || return 1
  "$ENGINE" cp "$cid:$2" "$3/$(basename "$2")" >/dev/null || {
    "$ENGINE" rm "$cid" >/dev/null 2>&1
    return 1
  }
  "$ENGINE" rm "$cid" >/dev/null 2>&1 || true
  chmod +x "$3/$(basename "$2")"
}

# cluster_listable_kinds: the cluster-scoped kinds (kubectl api-resources
# names) the current identity may list, one per line, from its own RBAC rules
# (kubectl auth can-i --list). Fails if either cannot be read. Used to list
# the whole cluster before and after a smoke test run (scripts/smoke-test.sh)
# and to sweep what runs left (scripts/smoke-sweep.sh).
cluster_listable_kinds() {
  local rules kinds kind
  rules=$(kubectl auth can-i --list 2>/dev/null) || return 1
  kinds=$(kubectl api-resources --namespaced=false --verbs=list -o name 2>/dev/null) || return 1
  for kind in $kinds; do
    # OpenShift's ProjectRequest is create-only: "list" answers with a Status
    # (may this user request a project?), which kubectl prints as
    # status/<unknown>, and the sweep then fails to delete it (2026-12-04).
    [ "$kind" != projectrequests.project.openshift.io ] || continue
    # OpenShift's authorization.openshift.io kinds and its projects are the
    # same objects as RBAC's and the namespaces, under another name: listed
    # twice, and the sweep fails to delete the alias (2026-12-04).
    case "$kind" in *.authorization.openshift.io | projects.project.openshift.io) continue ;; esac
    # A node's metrics are a reading, not an object: new on every scrape, so
    # the before/after listing would see every node "changed" (ADR-007 rev 6).
    [ "$kind" != nodes.metrics.k8s.io ] || continue
    # ComponentStatus (v1, deprecated since 1.19) is a status readout, not
    # objects a run can create; listing it only makes kubectl warn (SA-10141).
    [ "$kind" != componentstatuses ] || continue
    awk -v kind="$kind" '
      BEGIN { group = kind; if (!sub(/^[^.]*\./, "", group)) group = "" }
      NR == 1 { next }
      {
        # Resources  Non-Resource URLs  Resource Names  Verbs: the last two
        # are [..] lists; a rule limited to named objects lists no kind.
        n = split($0, part, "[")
        verbs = part[n]; names = part[n - 1]
        if (names !~ /^\][[:space:]]*$/) next
        if (verbs !~ /(^|[[:space:]])(list|\*)[][[:space:]]/) next
        r = $1
        if (r == kind || r == "*" || r == "*.*" || (group != "" && r == "*." group)) { found = 1; exit }
      }
      END { if (found) print kind }
    ' <<<"$rules"
  done
}

# runner_protected: the cluster-scoped objects that are the runner's own and
# that no run may label, count as a leftover or sweep, as `kubectl get -o name`
# prints them: every ClusterRoleBinding whose subjects include this identity
# (kubectl auth whoami), and the ClusterRoles they reference. On 2026-12-04
# the owner applied the runner's RBAC while a run was in progress; that run
# labelled it as its own and the next run's sweep deleted the runner's
# ClusterRole. Fails if it cannot tell who it is or read the bindings.
# shortcut: RoleBindings are not read (the runner cannot list them across
# namespaces); a ClusterRole only a RoleBinding gives it is not protected.
runner_protected() {
  local me crbs
  me=$(kubectl auth whoami -o jsonpath='{.status.userInfo.username}' 2>/dev/null) && [ -n "$me" ] || return 1
  crbs=$(kubectl get clusterrolebindings.rbac.authorization.k8s.io -o json 2>/dev/null) || return 1
  jq -r --arg me "$me" '.items[]
    | select(any(.subjects[]?; (.kind == "User" and .name == $me)
        or (.kind == "ServiceAccount" and "system:serviceaccount:\(.namespace):\(.name)" == $me)))
    | "clusterrolebinding.rbac.authorization.k8s.io/\(.metadata.name)",
      (select(.roleRef.kind == "ClusterRole") | "clusterrole.rbac.authorization.k8s.io/\(.roleRef.name)")' <<<"$crbs"
}

# delete_run_objects <kinds> [<ERE>]: for an image's smoke/cleanup.sh. Deletes,
# by name, the cluster-scoped objects of <kinds> (kubectl's comma list) that
# this run created, and whose kubectl name matches <ERE>: smoke-test.sh labels
# what appeared during the run stakater.com/smoke-run=$TEST_RUN_ID before the
# cleanup runs. Never an object that was there before the run (ADR-007 rev 6,
# rule 1). Best effort: the before/after listing fails the run on what stays.
delete_run_objects() {
  local obj objs
  [ -n "${TEST_RUN_ID:-}" ] || {
    echo "delete_run_objects: TEST_RUN_ID must be set (smoke-test.sh sets it)" >&2
    return 1
  }
  objs=$(kubectl get "$1" -l "stakater.com/smoke-run=$TEST_RUN_ID" -o name 2>/dev/null | { grep -E -- "${2:-.}" || true; })
  for obj in $objs; do
    kubectl delete "$obj" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  done
}

# Crossplane on a cluster that outlives the test (P.2b level 2). The tests that
# install Crossplane (images/crossplane/smoke/, scripts/xpkg-smoke.sh) own its
# cluster-scoped objects and remove them afterwards, so they must never adopt
# another Crossplane's.
#
# crossplane_claim <namespace>: fail if Crossplane's CRDs are already on the
# cluster (another Crossplane, or a run the sweep has not removed yet); else
# mark <namespace> as the owner. A check that cannot ask fails.
CROSSPLANE_OWNER=crossplane-smoke-owner
crossplane_claim() {
  local found err
  # A kubectl warning on stderr must not read as "already installed" (SA-10141).
  err=$(mktemp)
  found=$(kubectl get crd providers.pkg.crossplane.io --ignore-not-found -o name 2>"$err") || {
    echo "could not ask whether Crossplane is already installed: $(cat "$err")" >&2
    rm -f "$err"
    return 1
  }
  rm -f "$err"
  [ -z "$found" ] || {
    echo "Crossplane is already installed on this cluster ($found): this test installs its own, and removes it afterwards" >&2
    return 1
  }
  kubectl -n "$1" create configmap "$CROSSPLANE_OWNER" >/dev/null
}

# HELD_JQ: jq definition shared by the sweep, the CRD guard and
# cluster-hygiene. held: input an object that is being deleted and is still
# there; what holds it: its finalizers, and what the cluster says it is
# waiting for (a namespace names the finalizers of its content, a CRD says
# its custom resources are not gone). Names and counts only.
# shellcheck disable=SC2016,SC2034 # jq source, not shell; used by the scripts that source this
HELD_JQ='
def held:
  "finalizers: " + (([.metadata.finalizers[]?, .spec.finalizers[]?] | join(", ")) as $f | if $f == "" then "none" else $f end)
  + ([.status.conditions[]? | select(.status == "True" and (.type | test("Terminating|Remaining|Failure"))) | .message // empty]
     | if length > 0 then "; " + join("; ") else "" end);
'

# crossplane_delete_resources <namespace> <seconds> [force]: if <namespace>
# owns Crossplane, delete every custom resource of the CRDs its packages
# installed (a provider's ProviderConfigs and managed resources, the
# namespaced ".m." kinds too) and wait up to <seconds> for them to go. A
# provider puts its finalizer on them (in-use.crossplane.io on a
# ProviderConfig) and only the running provider releases it: removed first,
# the provider left a ProviderConfig that held its CRD and its namespace
# "Terminating" for good (2026-12-10, provider-helm and provider-keycloak on
# OpenShift; the cluster's admin removed the finalizers by hand). So
# scripts/smoke-test.sh calls this while the package still runs, before the
# mutation check replaces it. Prints what is still there and returns 1; with
# force (the cleanup, when nothing is left to release them: the run failed
# early, or the stand-in runs) their finalizers are removed instead. They are
# this run's own objects, of CRDs this run's Crossplane installed.
crossplane_delete_resources() {
  local crds left obj objns
  kubectl -n "$1" get configmap "$CROSSPLANE_OWNER" >/dev/null 2>&1 || return 0
  crds=$(kubectl get crd -o json 2>/dev/null | jq -r '[.items[]
    | select(any(.metadata.ownerReferences[]?; .kind | test("^(Provider|Function|Configuration)Revision$")))
    | .metadata.name] | join(",")' 2>/dev/null || true)
  [ -n "$crds" ] || return 0
  kubectl delete "$crds" --all -A --ignore-not-found --timeout="${2}s" >/dev/null 2>&1 || true
  left=$(kubectl get "$crds" -A -o json 2>/dev/null |
    jq -r '.items[] | [((.kind | ascii_downcase) + "." + (.apiVersion | sub("/[^/]*$"; "")) + "/" + .metadata.name), (.metadata.namespace // "")] | @tsv' 2>/dev/null || true)
  [ -n "$left" ] || return 0
  if [ "${3:-}" != force ]; then
    printf '%s\n' "$left" | cut -f1 | paste -sd' ' -
    return 1
  fi
  while IFS=$'\t' read -r obj objns; do
    # shellcheck disable=SC2086 # -n <namespace>, or nothing for a cluster-scoped one
    kubectl patch "$obj" ${objns:+-n "$objns"} --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
  done <<<"$left"
}

# crossplane_remove <namespace> <helm release> <timeout seconds>: uninstall the
# release. If <namespace> owns Crossplane, first delete what is left of the
# packages' custom resources (crossplane_delete_resources, with force), then
# every package and
# composite definition while Crossplane still runs (their finalizers are its
# to release, and their CRDs go with them), and the packages' revisions,
# which outlive them for a moment; after the uninstall, delete
# Crossplane's own CRDs (their objects go with them) and the webhook
# configurations its init step made. Best effort: the smoke test's
# before/after listing fails the run on anything left.
crossplane_remove() {
  local ns=$1 release=$2 timeout=$3 owned=""
  kubectl -n "$ns" get configmap "$CROSSPLANE_OWNER" >/dev/null 2>&1 && owned=1
  if [ -n "$owned" ]; then
    crossplane_delete_resources "$ns" 20 force
    kubectl delete compositeresourcedefinitions.apiextensions.crossplane.io,providers.pkg.crossplane.io,functions.pkg.crossplane.io,configurations.pkg.crossplane.io \
      --all --timeout="$((timeout * 2))s" >/dev/null 2>&1 || true
    # A package is gone before its revision is: Crossplane still has the
    # revision's finalizer to release, which takes a provider with hundreds
    # of CRDs a while. Uninstalled before that, it left the revision, its
    # CRDs and its ClusterRoles (2026-12-10, provider-keycloak on OpenShift;
    # provider-vault on kind). So wait for the revisions too.
    kubectl delete providerrevisions.pkg.crossplane.io,functionrevisions.pkg.crossplane.io,configurationrevisions.pkg.crossplane.io \
      --all --ignore-not-found --timeout="$((timeout * 2))s" >/dev/null 2>&1 || true
  fi
  helm uninstall "$release" --namespace "$ns" --wait --timeout "$((timeout * 2))s" >/dev/null 2>&1 || true
  [ -n "$owned" ] || return 0
  kubectl get crd -o name 2>/dev/null | grep -E '\.(apiextensions|ops|pkg|protection)\.crossplane\.io$' |
    xargs kubectl delete --ignore-not-found --timeout="$((timeout * 2))s" >/dev/null 2>&1 || true
  kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name 2>/dev/null | grep '/crossplane' |
    xargs kubectl delete --ignore-not-found >/dev/null 2>&1 || true
}

# STAGE_JQ: jq definitions shared by the daily report and the daily page (story
# N.2), so the two say the same thing. Prepend to a jq program.
#   stage            input: a run's cases; where it failed, first that applies:
#                    the time limit, the CRD guard, cleanup (leftovers), the
#                    control (mutation), the second run, the functional test,
#                    the image checks, otherwise deploy (anything before the
#                    functional test). Only the stage, never the check's text:
#                    that can hold cluster names and counts.
#   platform_text    input: a record's metadata; its versions, or null
#   issue_url($server; $repo; $image; $platform): the search for the image's
#                    issue, as scripts/report-test.sh titles it
# shellcheck disable=SC2016,SC2034 # jq source, not shell; used by the scripts that source this
STAGE_JQ='
def stage:
  [ .[] | select(.result == "failed") | .name ] as $f
  | if any($f[]; test("did not finish within")) then "time limit"
    elif ($f | length) == 0 then "no failed check recorded"
    else $f[0] as $n
      | if ($n | test("crd-groups\\.txt")) then "CRD guard"
        elif ($n | test("still there after its cleanup|after the run, so what it left|sweep what earlier runs left")) then "cleanup (leftovers)"
        elif ($n | test("^smoke: (upgrade )?mutation:")) then "control"
        elif ($n | test("does not pass a second time")) then "second run"
        elif ($n | test("^smoke: (functional test|upgrade test)")) then "functional"
        elif ($n | test("^test-image:")) then "image checks"
        else "deploy" end
    end;
def platform_text:
  if .platform == "openshift" then "OpenShift \(.["openshift-version"] // "version unknown") (Kubernetes \(.["kubernetes-version"] // "version unknown"))"
  elif .platform == "kind" then "kind \(.["kind-version"] // "version unknown") (Kubernetes \(.["kubernetes-version"] // "version unknown"))"
  else null end;
def issue_url($server; $repo; $image; $platform):
  $server + "/" + $repo + "/issues?q="
  + ("is:issue is:open in:title \"Published " + $image + (if $platform == "openshift" then " fails on OpenShift" else " fails its tests" end) + "\"" | @uri);
'
