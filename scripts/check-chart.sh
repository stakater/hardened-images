#!/usr/bin/env bash
# The static rules of a chart under charts/<name>/ (ADR-012 revision 6, story
# C.3 step 2):
#   scripts/check-chart.sh charts/<name>
#
# Every chart: the ledger charts/<name>/chart.yaml says kind: chart and is
# exactly one of the two forms: an upstream pin (a wrapper, rule 21) or
# source: stakater (a chart the factory writes, rule 36). A wrapper's render and
# image-list rules are SA-10550's, not this script's; it says so.
#
# A chart the factory writes (charts/<name>/chart/), every rule failing with
# its reason:
#   - Chart.yaml: apiVersion v2, a SemVer version and an appVersion (rule 40),
#     no dependencies (rule 37);
#   - the packaged chart holds LICENSE, the Apache License 2.0 (rule 41);
#   - ci/default-values.yaml exists: the default scenario, which every other
#     rule renders; each ci/*-values.yaml passes helm lint --strict (the strict
#     values.schema.json included) and renders;
#   - each render is valid for Kubernetes, strictly (kubeconform, schemas pinned
#     below), for the oldest Kubernetes we test and for its newest schemas;
#   - helm.sh/images (rule 7): every entry by digest only, the same list as the
#     ledger's images, the default render's images exactly that list (both
#     ways), every other scenario's images in it, and every one on the approved
#     list (scripts/approved.sh check, ADR-011);
#   - the pod rules of rule 10, offline, on every scenario: runAsNonRoot and
#     RuntimeDefault seccomp at pod level, no service-account token, no host
#     namespaces or hostPath; every container with no privilege escalation, a
#     read-only root filesystem, all capabilities dropped and none added; and
#     in the default render no fixed runAsUser, runAsGroup or fsGroup;
#   - the template unit tests, charts/<name>/tests/unit/*_test.yaml, exist and
#     pass (helm-unittest, rule 42);
#   - a script in chart/files/ has script tests, charts/<name>/tests/scripts/
#     *.bats, and they pass (scripts/bats.sh). shellcheck runs on the scripts
#     in make lint-shell.
#
# helm, helm-unittest and kubeconform run from their images in tools.env.
# kubeconform reads Kubernetes' schemas from yannh/kubernetes-json-schema at
# KUBECONFORM_SCHEMA_COMMIT, over the network (⚠️ it has no schemas newer than
# 1.34 at that commit, so "master" there stands in for 1.35 and 1.36).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd)

DIR=${1:?usage: check-chart.sh charts/<name>}
DIR=${DIR%/}
KUBECONFORM_SCHEMA_COMMIT=${KUBECONFORM_SCHEMA_COMMIT:-d1c4696e4196b30341bd6831f1eaead0585ce936}
# The oldest Kubernetes the chart supports, and the newest schemas there are.
KUBE_VERSIONS=${KUBE_VERSIONS:-1.34.12 master}

errors=0
err() {
  echo "FAIL - $(basename "$DIR"): $*"
  errors=$((errors + 1))
}
done_() {
  if [ "$errors" -gt 0 ]; then
    echo "check-chart: $DIR: $errors problem(s)"
    exit 1
  fi
  echo "ok   - $(basename "$DIR"): every chart rule holds"
  exit 0
}

[ -f "$DIR/chart.yaml" ] || {
  echo "check-chart: $DIR: no ledger ($DIR/chart.yaml, ADR-012 rule 21)" >&2
  exit 1
}
L=$("$ROOT/scripts/yaml-to-json.sh" "$DIR/chart.yaml") || {
  echo "check-chart: $DIR/chart.yaml does not parse" >&2
  exit 1
}
[ "$(jq -r '.kind // ""' <<<"$L")" = chart ] || err "the ledger must say kind: chart"
stakater=$(jq -r '.source == "stakater"' <<<"$L")
pinned=$(jq -r '.upstream != null' <<<"$L")
if [ "$stakater" = false ] && [ "$pinned" = false ]; then
  err "the ledger has neither an upstream pin (a wrapper, rule 21) nor source: stakater (a chart we write, rule 36)"
  done_
fi
if [ "$stakater" = true ] && [ "$pinned" = true ]; then
  err "the ledger has both an upstream pin and source: stakater: a chart is a wrapper or ours, never both (rule 36)"
  done_
fi
if [ "$pinned" = true ]; then
  echo "note - $(basename "$DIR"): a wrapper (upstream pin); its render and image-list rules are SA-10550's, not checked here"
  done_
fi

CHART="$DIR/chart"
[ -f "$CHART/Chart.yaml" ] || {
  err "no chart at $CHART"
  done_
}

# A writable copy: helm package writes an archive, helm-unittest a snapshot
# directory. Under .ctx, which the container engine can mount on a Mac too.
work="$ROOT/.ctx/check-chart/$(basename "$DIR").$$"
rm -rf "$work" && mkdir -p "$work"
trap 'rm -rf "$work"' EXIT
cp -R "$DIR" "$work/c"
mkdir -p "$work/out"
helm_() { "$ENGINE" run --rm -v "$work/c:/c:ro" -v "$work/out:/out" -w /c "$HELM_IMAGE" "$@"; }
yq_json() { "$ENGINE" run --rm -i "$YQ_IMAGE" -o=json -I=0 '.' | jq -s 'map(select(. != null))'; }

# --- Chart.yaml (rules 37, 40)
C=$("$ROOT/scripts/yaml-to-json.sh" "$CHART/Chart.yaml") || {
  err "chart/Chart.yaml does not parse"
  done_
}
[ "$(jq -r '.apiVersion // ""' <<<"$C")" = v2 ] || err "Chart.yaml: apiVersion must be v2"
jq -e '(.version // "" | tostring) | test("^[0-9]+\\.[0-9]+\\.[0-9]+(-[0-9A-Za-z.-]+)?$")' <<<"$C" >/dev/null ||
  err "Chart.yaml: version must be SemVer (rule 40), got '$(jq -r '.version // ""' <<<"$C")'"
[ -n "$(jq -r '.appVersion // "" | tostring' <<<"$C")" ] || err "Chart.yaml: appVersion, the version of the software in the default image, is required (rule 40)"
[ "$(jq '.dependencies // [] | length' <<<"$C")" = 0 ] ||
  err "Chart.yaml declares dependencies: a chart we write has none (rule 37)"

# --- LICENSE, in the package (rule 41)
if [ ! -f "$CHART/LICENSE" ]; then
  err "chart/LICENSE is missing: the packaged chart carries its licence, Apache-2.0 (rule 41)"
elif ! grep -q 'Apache License' "$CHART/LICENSE" || ! grep -q 'Version 2\.0' "$CHART/LICENSE"; then
  err "chart/LICENSE is not the Apache License, Version 2.0 (rule 41)"
elif ! helm_ package chart --destination /out >"$work/package.log" 2>&1; then
  err "helm package failed: $(tail -n 3 "$work/package.log")"
else
  tgz=$(find "$work/out" -name '*.tgz' | head -n1)
  # grep reads to the end (no -q): with pipefail, grep -q closing the pipe
  # early made tar's next write fail, and the check with it (SA-10862's kind).
  tar -tzf "$tgz" | grep -E '^[^/]+/LICENSE$' >/dev/null || err "the package leaves out LICENSE (.helmignore?): the packaged chart must carry it (rule 41)"
fi

# --- scenarios: lint and render
[ -f "$CHART/ci/default-values.yaml" ] || {
  err "no ci/default-values.yaml: the default scenario every rule renders"
  done_
}
scenarios=$(cd "$CHART/ci" && ls -- *-values.yaml)
for s in $scenarios; do
  name=${s%-values.yaml}
  helm_ lint --strict chart --values "chart/ci/$s" >"$work/lint-$name.log" 2>&1 ||
    err "helm lint --strict, scenario $name: $(grep -E 'ERROR|Error|error' "$work/lint-$name.log" | head -n 5)"
  if helm_ template ct chart --namespace check --values "chart/ci/$s" >"$work/render-$name.yaml" 2>"$work/render-$name.err"; then
    yq_json <"$work/render-$name.yaml" >"$work/render-$name.json" || err "scenario $name: the render is not YAML"
  else
    err "scenario $name does not render: $(tail -n 3 "$work/render-$name.err")"
    echo '[]' >"$work/render-$name.json"
  fi
done

# --- kubeconform, strict, every scenario and version
mkdir -p "$ROOT/.ctx/kubeconform-cache"
schemas="https://raw.githubusercontent.com/yannh/kubernetes-json-schema/$KUBECONFORM_SCHEMA_COMMIT/{{.NormalizedKubernetesVersion}}-standalone{{.StrictSuffix}}/{{.ResourceKind}}{{.KindSuffix}}.json"
for s in $scenarios; do
  name=${s%-values.yaml}
  [ -s "$work/render-$name.yaml" ] || continue
  for v in $KUBE_VERSIONS; do
    "$ENGINE" run --rm -i -v "$ROOT/.ctx/kubeconform-cache:/cache" "$KUBECONFORM_IMAGE" \
      -strict -summary -cache /cache -kubernetes-version "$v" -schema-location "$schemas" - \
      <"$work/render-$name.yaml" >"$work/kc.log" 2>&1 ||
      err "kubeconform (Kubernetes $v), scenario $name: $(grep -v '^Summary' "$work/kc.log" | head -n 5)"
  done
done

# --- the image list (rule 7), by digest, approved
digest_only='^[a-z0-9.-]+(:[0-9]+)?(/[a-z0-9._-]+)+@sha256:[a-f0-9]{64}$'
list=$(jq -r '.annotations["helm.sh/images"] // ""' <<<"$C" | yq_json | jq -r '.[0] // [] | .[].image' | sort -u)
[ -n "$list" ] || err "Chart.yaml has no helm.sh/images annotation listing the chart's images (rule 7)"
ledger_list=$(jq -r '.images // [] | .[].image' <<<"$L" | sort -u)
[ "$list" = "$ledger_list" ] || err "the ledger's images and Chart.yaml's helm.sh/images differ (rule 7: one list): ledger [$(tr "\n" " " <<<"$ledger_list")], helm.sh/images [$(tr "\n" " " <<<"$list")]"
pod_images='.[] | (if .kind == "Pod" then .spec elif .kind == "CronJob" then .spec.jobTemplate.spec.template.spec elif (.spec.template.spec // null) != null then .spec.template.spec else empty end)
  | ((.initContainers // []) + (.containers // []) + (.ephemeralContainers // []))[] | .image'
for i in $list; do
  [[ "$i" =~ $digest_only ]] || err "helm.sh/images lists $i, which is not by digest only (repository@sha256:<64 hex>, rule 7)"
done
rendered=$(jq -r "$pod_images" "$work/render-default.json" | sort -u)
for i in $rendered; do
  [[ "$i" =~ @sha256:[a-f0-9]{64}$ ]] || err "the default render runs $i, which is not by digest (rule 6)"
  grep -qxF "$i" <<<"$list" || err "image $i is rendered but not in helm.sh/images (rule 7)"
done
for i in $list; do
  grep -qxF "$i" <<<"$rendered" || err "image $i is listed in helm.sh/images but not rendered by the defaults (rule 7: a part that is off has no entry)"
done
for s in $scenarios; do
  name=${s%-values.yaml}
  for i in $(jq -r "$pod_images" "$work/render-$name.json" | sort -u); do
    grep -qxF "$i" <<<"$list" || err "scenario $name renders $i, which helm.sh/images does not list (rule 7)"
  done
done
for i in $list; do
  APPROVED_LIST="${APPROVED_LIST:-$ROOT/approved/images.yaml}" "$ROOT/scripts/approved.sh" check "$i" >"$work/approved.log" 2>&1 ||
    err "image $i is not approved (ADR-011, rule 6): $(tail -n 2 "$work/approved.log")"
done

# --- the pod rules (rule 10), offline. (jq's // treats false as missing, so
# a field that must be false is compared, never defaulted.)
# shellcheck disable=SC2016 # jq programs: $o and $s are jq's
pods='.[] | (.kind + "/" + .metadata.name) as $o
  | (if .kind == "Pod" then .spec elif .kind == "CronJob" then .spec.jobTemplate.spec.template.spec elif (.spec.template.spec // null) != null then .spec.template.spec else empty end)
  | {o: $o, s: .}'
# shellcheck disable=SC2016
pod_rules="$pods"' | .o as $o | .s as $s
  | (if ($s.securityContext.runAsNonRoot // false) != true then "\($o): the pod sets no securityContext.runAsNonRoot: true" else empty end),
    (if ($s.securityContext.seccompProfile.type // "") != "RuntimeDefault" then "\($o): the pod sets no seccompProfile RuntimeDefault" else empty end),
    (if $s.automountServiceAccountToken != false then "\($o): automountServiceAccountToken is not false: nothing here calls the API" else empty end),
    (if ($s.hostNetwork // false) or ($s.hostPID // false) or ($s.hostIPC // false) then "\($o): a host namespace" else empty end),
    ($s.volumes // [] | .[] | select(.hostPath != null) | "\($o): a hostPath volume, \(.name)"),
    ((($s.initContainers // []) + ($s.containers // []))[] | .name as $c | (.securityContext // {}) as $x
    | (if $x.allowPrivilegeEscalation != false then "\($o) container \($c): allowPrivilegeEscalation is not false" else empty end),
      (if ($x.readOnlyRootFilesystem // false) != true then "\($o) container \($c): readOnlyRootFilesystem is not true" else empty end),
      (if ($x.capabilities.drop // [] | index("ALL")) == null then "\($o) container \($c): capabilities.drop does not hold ALL" else empty end),
      (if ($x.capabilities.add // []) != [] then "\($o) container \($c): adds capabilities" else empty end),
      (if ($x.privileged // false) then "\($o) container \($c): privileged" else empty end),
      (if $x.runAsNonRoot == false then "\($o) container \($c): runAsNonRoot false" else empty end))'
# shellcheck disable=SC2016
no_uid="$pods"' | .o as $o | .s as $s
  | ([$s.securityContext // {}] + [(($s.initContainers // []) + ($s.containers // []))[] | .securityContext // {}])[]
  | to_entries[] | select(.key == "runAsUser" or .key == "runAsGroup" or .key == "fsGroup")
  | "\($o): \(.key) \(.value) is fixed in the defaults: OpenShift restricted-v2 assigns it (rule 10)"'
for s in $scenarios; do
  name=${s%-values.yaml}
  while IFS= read -r m; do [ -z "$m" ] || err "scenario $name: $m (rule 10)"; done < <(jq -r "$pod_rules" "$work/render-$name.json")
done
while IFS= read -r m; do [ -z "$m" ] || err "$m"; done < <(jq -r "$no_uid" "$work/render-default.json")

# --- template unit tests (rule 42)
if ! ls "$DIR"/tests/unit/*_test.yaml >/dev/null 2>&1; then
  err "no unit tests: charts/<name>/tests/unit/*_test.yaml (helm-unittest, rule 42)"
elif ! "$ENGINE" run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$work/c:/c" -w /c "$HELM_UNITTEST_IMAGE" \
  --strict -f '../tests/unit/*_test.yaml' chart >"$work/unit.log" 2>&1; then
  err "helm-unittest failed: $(grep -E 'FAIL|Error|- ' "$work/unit.log" | head -n 15)"
else
  echo "ok   - $(basename "$DIR"): unit tests: $(grep -E '^Tests:' "$work/unit.log" | tr -s ' ')"
fi

# --- script tests
if ls "$CHART"/files/*.sh >/dev/null 2>&1; then
  if ! ls "$DIR"/tests/scripts/*.bats >/dev/null 2>&1; then
    err "chart/files/ has scripts but there are no script tests (charts/<name>/tests/scripts/*.bats)"
  else
    for b in "$DIR"/tests/scripts/*.bats; do
      "$ROOT/scripts/bats.sh" "$b" >"$work/bats.log" 2>&1 ||
        err "script tests $(basename "$b") failed: $(grep -E '^FAIL' "$work/bats.log" | head -n 10)"
    done
  fi
fi

done_
