#!/usr/bin/env bash
# Deploy the image under test with one of the Helm charts its image.yaml
# declares (story T.3, rule 36). scripts/chart-test.sh runs scripts/smoke-test.sh
# with this as its deploy step (SMOKE_DEPLOY), so the namespace, the
# no-internet policy, the functional test, its second run, the do-nothing
# stand-in and the leftovers check are the smoke test's own.
#
# Gets, besides the smoke test's TEST_* variables: CHART_IMAGE_DIR
# (images/<name>), CHART_NAME (which declared chart), CHART_PREVIOUS_IMAGE (the
# previous published release, for upgradeFrom), HELM (the helm to run).
#
#   1. The chart, pinned: an oci:// chart or an https:// repository's chart at
#      its version, whose archive must match the declared digest; or a chart in
#      the pinned upstream source (TEST_SOURCE), whose Chart.yaml must be the
#      declared version.
#   1b. preInstall, if the entry names one: a script in the image's directory,
#      run in the test namespace before the install, for what the chart's own
#      defaults need to exist first (a users or TLS secret). It is there so a
#      test can install the chart's real defaults instead of weakening them.
#   2. Installed as release ct-<chart name>, with the image's values file and
#      the image under test set at the values paths image.yaml names, through
#      scripts/chart-postrender.sh (no-internet label and init container, the
#      arbitrary UID). With upgradeFrom: the chart's earlier version is
#      installed first with CHART_PREVIOUS_IMAGE, then upgraded to this one;
#      for a local chart (one the factory writes, story C.4 case 5), the
#      earlier version is its published one (upgradeFromChart, its manifest
#      digest checked against upgradeFromDigest), installed with the image
#      under test. upgradeData, if named: run with write after the earlier
#      version is up, and with check after the upgrade.
#   3. Passes only if some pod of the release runs the image under test, every
#      workload is ready, and, with helmTest, the chart's own helm test passes.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
DIR=${CHART_IMAGE_DIR:?CHART_IMAGE_DIR must be set}
# Its own test-fixture pins (images/<name>/test-pins.env, story DX.6).
load_image_pins "$DIR"
CHART_NAME=${CHART_NAME:?CHART_NAME must be set}
HELM=${HELM:-helm}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
RELEASE="ct-$CHART_NAME"

die() {
  echo "chart-deploy: $*" >&2
  exit 1
}
command -v "$HELM" >/dev/null || die "helm is required (HELM=$HELM)"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

JSON=$("$ROOT/scripts/yaml-to-json.sh" "$DIR/image.yaml") || die "could not read $DIR/image.yaml"
c=$(jq -c --arg n "$CHART_NAME" '(.charts // [])[] | select(.name == $n)' <<<"$JSON")
[ -n "$c" ] || die "$DIR/image.yaml declares no chart named $CHART_NAME"
field() { jq -r --arg f "$1" '.[$f] // "" | tostring' <<<"$c"; }

sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

# vendor_dependencies <chart source dir> <chart work dir>: fetch every
# dependency the local chart declares and verify it against the pin in the
# ledger beside it (<chart source dir>/../chart.yaml, ADR-012 rule 5). Fails
# closed: a dependency the ledger does not pin is not vendored, because a
# hardened chart may not carry an unverified dependency, and a check that
# cannot run must fail (CLAUDE.md).
vendor_dependencies() {
  local src=$1 work_chart=$2 ledger deps n i name repo ver pin_name pin_sha tgz got
  ledger="$src/../chart.yaml"
  deps=$("$ROOT/scripts/yaml-to-json.sh" "$src/Chart.yaml" | jq -c '.dependencies // []') ||
    die "$CHART_NAME: could not read $localpath/Chart.yaml"
  n=$(jq 'length' <<<"$deps")
  [ "$n" -gt 0 ] || return 0
  [ -f "$ledger" ] ||
    die "$CHART_NAME: $localpath declares $n dependenc(ies) but there is no ledger at $localpath/../chart.yaml to pin them (ADR-012 rule 21)"
  local L
  L=$("$ROOT/scripts/yaml-to-json.sh" "$ledger") || die "$CHART_NAME: could not read $localpath/../chart.yaml"
  pin_name=$(jq -r '.upstream.chart // ""' <<<"$L")
  pin_sha=$(jq -r '.upstream.sha256 // ""' <<<"$L")
  mkdir -p "$work_chart/charts"
  for ((i = 0; i < n; i++)); do
    name=$(jq -r ".[$i].name" <<<"$deps")
    repo=$(jq -r ".[$i].repository // \"\"" <<<"$deps")
    ver=$(jq -r ".[$i].version // \"\"" <<<"$deps")
    [ "$name" = "$pin_name" ] ||
      die "$CHART_NAME: $localpath depends on $name, which the ledger does not pin (it pins ${pin_name:-nothing})"
    [ -n "$pin_sha" ] ||
      die "$CHART_NAME: the ledger declares no upstream.sha256 for $name: a dependency is pinned by its archive's checksum (ADR-012 rule 5)"
    case "$repo" in
      oci://*) "$HELM" pull "$repo/$name" --version "$ver" --destination "$work_chart/charts" >/dev/null 2>"$work/dep.err" ;;
      https://*) "$HELM" pull "$name" --repo "$repo" --version "$ver" --destination "$work_chart/charts" >/dev/null 2>"$work/dep.err" ;;
      *) die "$CHART_NAME: $name has repository '$repo'; a local chart's dependency must come from oci:// or https://" ;;
    esac || die "$CHART_NAME: could not fetch dependency $name $ver from $repo: $(tail -n 3 "$work/dep.err")"
    tgz=$(find "$work_chart/charts" -maxdepth 1 -name "$name-$ver.tgz" | head -n1)
    [ -n "$tgz" ] || die "$CHART_NAME: helm pull wrote no archive for dependency $name $ver"
    got=$(sha256 "$tgz")
    [ "$got" = "$pin_sha" ] ||
      die "$CHART_NAME: dependency $name $ver is sha256:$got, the ledger pins sha256:$pin_sha: the chart changed under its version, or the pin is wrong"
    # stderr, NOT stdout: fetch() returns the chart's path on stdout, so a
    # progress line there is captured with it and handed to helm as part of the
    # chart argument ("invalid chart URL format", seen in CI 2026-12-21).
    echo "ok   - dependency $name $ver matches the ledger's pin (sha256:$pin_sha)" >&2
  done
}

# fetch <version> <digest> <dest dir>: the chart at that version, checked; prints
# its path. Its stdout IS the return value: anything else printed there becomes
# part of the path its caller hands to helm, so progress goes to stderr.
fetch() {
  local version=$1 digest=$2 dest=$3 chart source localpath tgz
  chart=$(field chart) source=$(field source) localpath=$(field local)
  mkdir -p "$dest"
  if [ -n "$localpath" ]; then
    # A chart this repository builds (SA-10572, ADR-012 revision 4 rule 23).
    # There is no published archive to pin, because the chart under test is the
    # one in this commit; what must still be pinned is every dependency it
    # vendors, and the pin lives in the ledger beside the chart (rule 21), not
    # in image.yaml, so there is one source of truth for it.
    case "$localpath" in /* | *..*) die "$CHART_NAME: local must be a relative path inside this repository, got $localpath" ;; esac
    # Against the repository root, as source: is against TEST_SOURCE; the tests
    # point it elsewhere the same way.
    local src="${CHART_LOCAL_ROOT:-$ROOT}/$localpath"
    [ -f "$src/Chart.yaml" ] || die "$CHART_NAME: no chart at $localpath in this repository"
    local got
    got=$(sed -n 's/^version:[[:space:]]*"\{0,1\}\([^"[:space:]]*\)"\{0,1\}.*/\1/p' "$src/Chart.yaml" | head -n1)
    [ "$got" = "$version" ] || die "$CHART_NAME: the chart at $localpath is version $got, image.yaml declares $version"
    mkdir -p "$dest/chart"
    cp -R "$src/." "$dest/chart/"
    rm -rf "$dest/chart/charts" "$dest/chart/Chart.lock"
    vendor_dependencies "$src" "$dest/chart"
    echo "$dest/chart"
    return
  fi
  if [ -n "$source" ]; then
    local path="${TEST_SOURCE:?TEST_SOURCE must point at the pinned upstream source}/$source"
    [ -f "$path/Chart.yaml" ] || die "$CHART_NAME: no chart at $source in the pinned upstream source"
    local got
    got=$(sed -n 's/^version:[[:space:]]*"\{0,1\}\([^"[:space:]]*\)"\{0,1\}.*/\1/p' "$path/Chart.yaml" | head -n1)
    [ "$got" = "$version" ] || die "$CHART_NAME: the chart at $source is version $got, image.yaml declares $version"
    echo "$path"
    return
  fi
  case "$chart" in
    oci://*) "$HELM" pull "$chart" --version "$version" --destination "$dest" >/dev/null 2>"$work/pull.err" ;;
    https://*) "$HELM" pull "$(field repoChart)" --repo "$chart" --version "$version" --destination "$dest" >/dev/null 2>"$work/pull.err" ;;
    *) die "$CHART_NAME: chart must be oci:// or https://, got $chart" ;;
  esac || die "$CHART_NAME: could not fetch $chart version $version: $(tail -n 3 "$work/pull.err")"
  tgz=$(find "$dest" -maxdepth 1 -name '*.tgz' | head -n1)
  [ -n "$tgz" ] || die "$CHART_NAME: helm pull wrote no chart archive"
  [ "sha256:$(sha256 "$tgz")" = "$digest" ] ||
    die "$CHART_NAME: $chart $version is sha256:$(sha256 "$tgz"), image.yaml pins $digest: the chart changed under its version, or the pin is wrong"
  echo "$tgz"
}

# image_args <reference>: helm --set-string flags that make the chart use it
image_args() {
  local ref=$1 name digest="" tag="" registry repository reference
  reference=$(jq -r '.image.reference // ""' <<<"$c")
  if [ -n "$reference" ]; then
    printf -- '--set-string\n%s=%s\n' "$reference" "$ref"
    return
  fi
  ref=$(chart_tagged_ref "$ref")
  name=${ref%%@*}
  [ "$name" = "$ref" ] || digest=${ref#*@}
  tag=${name##*:} name=${name%:*}
  [ -z "$digest" ] || tag="$tag@$digest"
  registry=$(jq -r '.image.registry // ""' <<<"$c")
  repository=$(jq -r '.image.repository // ""' <<<"$c")
  if [ -n "$registry" ]; then
    printf -- '--set-string\n%s=%s\n--set-string\n%s=%s\n' "$registry" "${name%%/*}" "$repository" "${name#*/}"
  else
    printf -- '--set-string\n%s=%s\n' "$repository" "$name"
  fi
  local tagpath
  tagpath=$(jq -r '.image.tag // ""' <<<"$c")
  [ -z "$tagpath" ] || printf -- '--set-string\n%s=%s\n' "$tagpath" "$tag"
}

# diagnose: why the release's pods are not up. helm --wait says only "context
# deadline exceeded", which names the symptom and never the cause; four runs of
# about 75 minutes each were spent on causes this would have printed at once
# (charts/valkey, 2026-12-21). Everything here is best-effort: a diagnostic that
# fails must not replace the failure it is explaining.
diagnose() {
  echo "--- why the chart's pods are not up ---" >&2
  kubectl -n "$NS" get pods -o wide 2>&1 | head -20 >&2 || true
  # Per container: what it is waiting for, or why it stopped.
  kubectl -n "$NS" get pods -o json 2>/dev/null |
    jq -r '.items[] | .metadata.name as $p
      | ((.status.initContainerStatuses // []) + (.status.containerStatuses // []))[]
      | "\($p)/\(.name): ready=\(.ready) restarts=\(.restartCount) state=\(.state | keys[0]) \(.state[] | (.reason // "") + " " + (.message // ""))"' >&2 || true
  # Events explain a pod that has no containers at all: refused by admission,
  # unschedulable, a missing secret or volume.
  kubectl -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -20 >&2 || true
  # And what the containers that are not ready actually said.
  local p c
  while read -r p c; do
    [ -n "$p" ] || continue
    echo "--- logs: $p/$c ---" >&2
    kubectl -n "$NS" logs "$p" -c "$c" --tail=30 2>&1 | head -30 >&2 || true
  done < <(kubectl -n "$NS" get pods -o json 2>/dev/null |
    jq -r '.items[] | .metadata.name as $p
      | ((.status.initContainerStatuses // []) + (.status.containerStatuses // []))[]
      | select(.ready != true) | "\($p) \(.name)"' 2>/dev/null | head -6)
}

values=()
v=$(field values)
[ -z "$v" ] || values=(--values "$DIR/$v")
# openshiftValues: a second values file, only where the cluster serves the
# Route API (OpenShift), for what the chart can make only there: its Route
# (charts/harbor, story C.4). On kind it is left out, and the log says so.
# Only the chart under test takes it: an upgradeFrom release may predate the
# keys it sets.
ovalues=()
ov=$(field openshiftValues)
if [ -n "$ov" ]; then
  if kubectl get --raw /apis/route.openshift.io/v1 >/dev/null 2>&1; then
    ovalues=(--values "$DIR/$ov")
    echo "ok   - OpenShift (the Route API is served): $CHART_NAME also takes $ov"
  else
    echo "skip - $ov: the cluster serves no Route API (not OpenShift), so $CHART_NAME installs without it"
  fi
fi

# preInstall: what the chart's own defaults need to exist before it installs -
# the users secret for a chart whose defaults enable authentication and read the
# password from a secret (CLAUDE.md: secrets by reference only), a TLS secret,
# and so on. It runs in the test's namespace with the release name, so the test
# installs the chart's REAL defaults instead of weakening them to make an
# install succeed.
pre=$(field preInstall)
if [ -n "$pre" ]; then
  [ -x "$DIR/$pre" ] || die "$CHART_NAME: preInstall script $DIR/$pre is not executable"
  TEST_NAMESPACE="$NS" CHART_RELEASE="$RELEASE" CHART_NAME="$CHART_NAME" "$DIR/$pre" >"$work/pre.log" 2>&1 ||
    die "$CHART_NAME: preInstall script $pre failed: $(tail -n 5 "$work/pre.log")"
  echo "ok   - preInstall ($pre) prepared what the chart's defaults need"
fi
render=(--post-renderer "$ROOT/scripts/chart-postrender.sh")
wait_=(--wait --timeout "$((TIMEOUT * 3))s")

# fetch_published <oci address> <version> <digest> <dest dir>: a chart the
# factory published (story C.4 case 5), at that version, whose manifest digest
# as the registry serves it must be the pin (check-image rule 36 has checked
# the pin is on approved/charts.yaml); prints the archive's path.
fetch_published() {
  local chart=$1 version=$2 digest=$3 dest=$4 got tgz
  mkdir -p "$dest"
  "$HELM" pull "$chart" --version "$version" --destination "$dest" >"$work/pull.out" 2>"$work/pull.err" ||
    die "$CHART_NAME: could not fetch $chart version $version: $(tail -n 3 "$work/pull.err")"
  got=$(sed -n 's/^Digest:[[:space:]]*\(sha256:[a-f0-9]\{64\}\).*/\1/p' "$work/pull.out" "$work/pull.err" | head -n1)
  [ "$got" = "$digest" ] ||
    die "$CHART_NAME: the registry serves $chart $version as ${got:-an unreported digest}, image.yaml pins $digest"
  tgz=$(find "$dest" -maxdepth 1 -name '*.tgz' | head -n1)
  [ -n "$tgz" ] || die "$CHART_NAME: helm pull wrote no chart archive"
  echo "$tgz"
}

# upgrade_data <write|check>: the entry's upgradeData script, which writes
# data before the upgrade and checks after it that the data is still there.
data=$(field upgradeData)
upgrade_data() {
  [ -n "$data" ] || return 0
  [ -x "$DIR/$data" ] || die "$CHART_NAME: upgradeData script $DIR/$data is not executable"
  TEST_NAMESPACE="$NS" CHART_RELEASE="$RELEASE" CHART_NAME="$CHART_NAME" "$DIR/$data" "$1" >"$work/data.log" 2>&1 || {
    cat "$work/data.log" >&2
    die "$CHART_NAME: upgradeData script $data $1 failed: $(tail -n 5 "$work/data.log")"
  }
  sed 's/^/    /' "$work/data.log"
  echo "ok   - upgradeData ($data $1)"
}

upgrade_from=$(field upgradeFrom)
if [ -n "$upgrade_from" ]; then
  if [ -n "$(field local)" ]; then
    # Our own published chart: its earlier version with the image under test,
    # so an image with no earlier release still tests the chart's upgrade.
    prev=$IMAGE
    old=$(fetch_published "$(field upgradeFromChart)" "$upgrade_from" "$(field upgradeFromDigest)" "$work/old")
  else
    prev=${CHART_PREVIOUS_IMAGE:-}
    [ -n "$prev" ] || die "$CHART_NAME: upgradeFrom $upgrade_from needs the previous published release (CHART_PREVIOUS_IMAGE)"
    old=$(fetch "$upgrade_from" "$(field upgradeFromDigest)" "$work/old")
  fi
  args=()
  while IFS= read -r a; do args+=("$a"); done < <(image_args "$prev")
  if ! "$HELM" install "$RELEASE" "$old" --namespace "$NS" ${values[@]+"${values[@]}"} "${args[@]}" "${render[@]}" "${wait_[@]}" >"$work/install.log" 2>&1; then
    diagnose
    die "$CHART_NAME: installing chart $upgrade_from with $prev failed: $(tail -n 5 "$work/install.log")"
  fi
  echo "ok   - chart $CHART_NAME $upgrade_from installed with $prev"
  upgrade_data write
fi

new=$(fetch "$(field version)" "$(field digest)" "$work/new")
args=()
while IFS= read -r a; do args+=("$a"); done < <(image_args "$IMAGE")
verb=install
[ -z "$upgrade_from" ] || verb=upgrade
if ! "$HELM" "$verb" "$RELEASE" "$new" --namespace "$NS" ${values[@]+"${values[@]}"} ${ovalues[@]+"${ovalues[@]}"} "${args[@]}" "${render[@]}" "${wait_[@]}" >"$work/install.log" 2>&1; then
  diagnose
  die "$CHART_NAME: helm $verb of chart $(field version) failed: $(tail -n 5 "$work/install.log")"
fi
echo "ok   - chart $CHART_NAME $(field version) ${verb}ed with the image under test, under restricted pod security with no route to the internet"

# Every pod of the release Ready. helm --wait does not wait for a StatefulSet
# whose update strategy is OnDelete (openbao-helm's): a server that never
# starts would only show in the helm test.
# A pod being deleted is not the release's any more: after an upgrade the old
# ReplicaSet's pods terminate, never Ready, and kubectl wait counted them
# (PR #1070's run: every live pod Running 1/1, and the wait failed). As the
# smoke test's mutation step does (SA-11005), only pods with no
# deletionTimestamp are waited for, and there must be one.
live_ready() {
  kubectl -n "$NS" get pods -l "app.kubernetes.io/instance=$RELEASE" -o json 2>/dev/null |
    jq -e '[.items[] | select(.metadata.deletionTimestamp == null)]
      | length > 0 and all(.status.conditions // [] | any(.type == "Ready" and .status == "True"))' >/dev/null 2>&1
}
deadline=$(($(date +%s) + TIMEOUT * 3))
until live_ready; do
  if [ "$(date +%s)" -ge "$deadline" ]; then
    diagnose
    die "$CHART_NAME: the chart's pods are not Ready: $(kubectl -n "$NS" get pods -l "app.kubernetes.io/instance=$RELEASE" --no-headers 2>&1 | head -n 5)"
  fi
  sleep 3
done
echo "ok   - every pod of the chart is Ready"

# The image under test, not a default: some pod of the release runs it.
running=$(kubectl -n "$NS" get pods -l "app.kubernetes.io/instance=$RELEASE" -o json 2>/dev/null |
  jq -r --arg ref "$IMAGE" '[.items[] | select(.metadata.deletionTimestamp == null) | select([.spec.containers[].image] | index($ref))] | length')
if [ "${running:-0}" -eq 0 ]; then
  running=$(kubectl -n "$NS" get pods -o json | jq -r --arg ref "$IMAGE" '[.items[] | select([.spec.containers[].image] | index($ref))] | length')
fi
[ "${running:-0}" -gt 0 ] || die "$CHART_NAME: no pod runs the image under test ($IMAGE): check image.repository/tag in image.yaml's charts entry"
echo "ok   - $running pod(s) of the chart run the image under test"
[ -z "$upgrade_from" ] || upgrade_data check
# And none falls back to upstream's own image (upstream.image), which would
# test the chart with upstream's build instead of ours.
upstream=$(jq -r '.upstream.image // "" | sub("[:@][^/]*$"; "")' <<<"$JSON")
if [ -n "$upstream" ]; then
  fallback=$(kubectl -n "$NS" get pods -o json | jq -r --arg up "$upstream" '[.items[] | (.spec.containers // [])[], (.spec.initContainers // [])[]
    | .image | select(. == $up or startswith($up + ":") or startswith($up + "@"))] | unique | join(" ")') ||
    die "$CHART_NAME: could not list the chart's pods"
  [ -z "$fallback" ] || die "$CHART_NAME: a pod of the chart runs upstream's image ($fallback), not the image under test: set it in image.yaml's image values paths"
fi

if [ "$(field helmTest)" = true ]; then
  "$HELM" test "$RELEASE" --namespace "$NS" --timeout "$((TIMEOUT * 2))s" >"$work/test.log" 2>&1 ||
    die "$CHART_NAME: the chart's helm test failed: $(tail -n 8 "$work/test.log")"
  echo "ok   - the chart's own helm test passes"
fi
