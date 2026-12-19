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
#   2. Installed as release ct-<chart name>, with the image's values file and
#      the image under test set at the values paths image.yaml names, through
#      scripts/chart-postrender.sh (no-internet label and init container, the
#      arbitrary UID). With upgradeFrom: the chart's earlier version is
#      installed first with CHART_PREVIOUS_IMAGE, then upgraded to this one.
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

# fetch <version> <digest> <dest dir>: the chart at that version, checked; prints its path
fetch() {
  local version=$1 digest=$2 dest=$3 chart source tgz
  chart=$(field chart) source=$(field source)
  mkdir -p "$dest"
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
  name=${ref%%@*}
  [ "$name" = "$ref" ] || digest=${ref#*@}
  case "${name##*/}" in *:*) tag=${name##*:} name=${name%:*} ;; esac
  [ -n "$tag" ] || tag=latest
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

values=()
v=$(field values)
[ -z "$v" ] || values=(--values "$DIR/$v")
render=(--post-renderer "$ROOT/scripts/chart-postrender.sh")
wait_=(--wait --timeout "$((TIMEOUT * 3))s")

upgrade_from=$(field upgradeFrom)
if [ -n "$upgrade_from" ]; then
  prev=${CHART_PREVIOUS_IMAGE:-}
  [ -n "$prev" ] || die "$CHART_NAME: upgradeFrom $upgrade_from needs the previous published release (CHART_PREVIOUS_IMAGE)"
  old=$(fetch "$upgrade_from" "$(field upgradeFromDigest)" "$work/old")
  args=()
  while IFS= read -r a; do args+=("$a"); done < <(image_args "$prev")
  "$HELM" install "$RELEASE" "$old" --namespace "$NS" ${values[@]+"${values[@]}"} "${args[@]}" "${render[@]}" "${wait_[@]}" >"$work/install.log" 2>&1 ||
    die "$CHART_NAME: installing chart $upgrade_from with the previous release failed: $(tail -n 5 "$work/install.log")"
  echo "ok   - chart $CHART_NAME $upgrade_from installed with the previous release ($prev)"
fi

new=$(fetch "$(field version)" "$(field digest)" "$work/new")
args=()
while IFS= read -r a; do args+=("$a"); done < <(image_args "$IMAGE")
verb=install
[ -z "$upgrade_from" ] || verb=upgrade
"$HELM" "$verb" "$RELEASE" "$new" --namespace "$NS" ${values[@]+"${values[@]}"} "${args[@]}" "${render[@]}" "${wait_[@]}" >"$work/install.log" 2>&1 ||
  die "$CHART_NAME: helm $verb of chart $(field version) failed: $(tail -n 5 "$work/install.log")"
echo "ok   - chart $CHART_NAME $(field version) ${verb}ed with the image under test, under restricted pod security with no route to the internet"

# Every pod of the release Ready. helm --wait does not wait for a StatefulSet
# whose update strategy is OnDelete (openbao-helm's): a server that never
# starts would only show in the helm test.
if ! kubectl -n "$NS" wait pod -l "app.kubernetes.io/instance=$RELEASE" --for=condition=Ready --timeout="$((TIMEOUT * 3))s" >"$work/wait.log" 2>&1; then
  die "$CHART_NAME: the chart's pods are not Ready: $(kubectl -n "$NS" get pods -l "app.kubernetes.io/instance=$RELEASE" --no-headers 2>&1 | head -n 5)"
fi
echo "ok   - every pod of the chart is Ready"

# The image under test, not a default: some pod of the release runs it.
running=$(kubectl -n "$NS" get pods -l "app.kubernetes.io/instance=$RELEASE" -o json 2>/dev/null |
  jq -r --arg ref "$IMAGE" '[.items[] | select(.metadata.deletionTimestamp == null) | select([.spec.containers[].image] | index($ref))] | length')
if [ "${running:-0}" -eq 0 ]; then
  running=$(kubectl -n "$NS" get pods -o json | jq -r --arg ref "$IMAGE" '[.items[] | select([.spec.containers[].image] | index($ref))] | length')
fi
[ "${running:-0}" -gt 0 ] || die "$CHART_NAME: no pod runs the image under test ($IMAGE): check image.repository/tag in image.yaml's charts entry"
echo "ok   - $running pod(s) of the chart run the image under test"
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
