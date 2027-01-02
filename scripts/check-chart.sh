#!/usr/bin/env bash
# The static rules of a chart under charts/<name>/ (ADR-012 revision 6, story
# C.3 step 2):
#   scripts/check-chart.sh charts/<name>
#
# Every chart: the ledger charts/<name>/chart.yaml says kind: chart and is
# exactly one of the two forms: an upstream pin (a wrapper, rule 21) or
# source: stakater (a chart the factory writes, rule 36).
#
# BOTH forms get the image list (rules 7 and 8) and the pod rules (rule 10), on
# an offline render - that is what SA-10550 added. A wrapper differs only in what
# is upstream's to own:
#   - its pinned upstream chart is fetched and its archive checked against the
#     ledger's sha256 (rule 5, scripts/chart-upstream.sh) and vendored into the
#     work copy before anything renders. That fetch is the one networked step;
#     everything after it is offline.
#   - it has exactly one dependency, upstream's chart at the pinned version, with
#     no alias (rule 2: an alias renames every object the chart makes);
#   - its licence is upstream's, recorded in the ledger, so rule 41 does not
#     apply; and its tests are upstream's, so rule 42 does not either;
#   - ci/*-values.yaml scenarios are optional for it: its DEFAULTS are the
#     scenario that matters, being what oc-mirror, Zarf and Hauler read.
#
# One image, two spellings: a chart whose image helper prints
# "registry/repository:tag" cannot emit a bare repository@digest, so the lists
# are compared as repository@digest. The annotation must still be digest only.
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
#     ways), but for an image the ledger names for a scenario (scenario:
#     <name>, a value that switches the image: that scenario must render it),
#     every other scenario's images in it, and every one on the approved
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
# The custom resources' schemas (datreeio/CRDs-catalog main, 2026-12-30).
CRDS_CATALOG_COMMIT=${CRDS_CATALOG_COMMIT:-30883252474b5f2f5eba6a187d7bdc40da0678da}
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
# A wrapper (rule 21) is checked too, since SA-10550: the same image list and
# the same pod rules, on a render made with its pinned upstream chart vendored
# in. What differs is only what is upstream's to own: it has one dependency
# rather than none, its licence and its tests are upstream's, and its scenarios
# are optional.
WRAP=false
[ "$pinned" = false ] || WRAP=true

# publish: (story DS.6, docs/planning/ds6-chart-publishing.md): a person's
# decision that the chart may be published, with the trademark reading of
# rule 43. Only for a chart we write (a wrapper is not published yet), with
# every field, dates as dates and the policy by https; and then Chart.yaml's
# name must be the directory's, the repository Helm and ADR-013 name.
if jq -e 'has("publish")' <<<"$L" >/dev/null; then
  [ "$stakater" = true ] ||
    err "publish: is for a chart the factory writes (source: stakater); a wrapper is not published yet (DS.6 plan, Out of scope)"
  while IFS= read -r problem; do
    [ -z "$problem" ] || err "publish: $problem"
  done < <(jq -r '.publish as $p
    | def date: (. // "" | tostring | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$"));
      def text: (. // "" | tostring | length > 0);
    if ($p | type) != "object" then "must be a block: decided, by, trademark (policy, read, finding)"
    else
      (if ($p.decided | date) then empty else "decided must be a date (YYYY-MM-DD)" end),
      (if ($p.by | text) then empty else "by must name who decided" end),
      (if ($p.trademark.policy // "" | tostring | test("^https://[^ ]+$")) then empty else "trademark.policy must be the policy'"'"'s https:// address (rule 43)" end),
      (if ($p.trademark.read | date) then empty else "trademark.read must be a date (YYYY-MM-DD, rule 43)" end),
      (if ($p.trademark.finding | text) then empty else "trademark.finding must say what the policy allows for this name (rule 43)" end)
    end' <<<"$L")
  cname=$("$ROOT/scripts/yaml-to-json.sh" "$DIR/chart/Chart.yaml" 2>/dev/null | jq -r '.name // ""') || cname=""
  [ "$cname" = "$(basename "$DIR")" ] ||
    err "publish: Chart.yaml's name is '$cname', not the directory's '$(basename "$DIR")': Helm would publish it to another repository (ADR-013)"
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
if [ "$WRAP" = false ]; then
  [ "$(jq '.dependencies // [] | length' <<<"$C")" = 0 ] ||
    err "Chart.yaml declares dependencies: a chart we write has none (rule 37)"
else
  # Exactly one dependency, upstream's chart at the pinned version, and no
  # alias: an alias puts the chart's name into every object's name and label, so
  # moving from upstream's chart to ours would be a migration (rule 2).
  up_name=$(jq -r '.upstream.chart // ""' <<<"$L")
  up_ver=$(jq -r '.upstream.version // "" | tostring' <<<"$L")
  [ "$(jq '.dependencies // [] | length' <<<"$C")" = 1 ] ||
    err "a wrapper has exactly one dependency, upstream's chart (rule 21), got $(jq '.dependencies // [] | length' <<<"$C")"
  [ "$(jq -r '.dependencies[0].name // ""' <<<"$C")" = "$up_name" ] ||
    err "the dependency is $(jq -r '.dependencies[0].name // ""' <<<"$C"), the ledger pins $up_name (rule 21: one list, one pin)"
  [ "$(jq -r '.dependencies[0].version // "" | tostring' <<<"$C")" = "$up_ver" ] ||
    err "the dependency is at version $(jq -r '.dependencies[0].version // "" | tostring' <<<"$C"), the ledger pins $up_ver (rule 5)"
  [ "$(jq -r '.dependencies[0].alias // ""' <<<"$C")" = "" ] ||
    err "the dependency has an alias: our values must sit under upstream's own name, or every object is renamed (rule 2)"
fi

# --- LICENSE, in the package (rule 41). A wrapper redistributes upstream's
# chart under upstream's own licence, recorded in the ledger, so rule 41 is not
# its rule.
if [ "$WRAP" = true ]; then
  [ -n "$(jq -r '.upstream.license // ""' <<<"$L")" ] ||
    err "the ledger records no upstream.license: a wrapper redistributes upstream's chart under upstream's licence (docs/licences.md)"
elif [ ! -f "$CHART/LICENSE" ]; then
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

# --- a wrapper's pinned upstream, fetched and checked (rule 5)
# The one step here that uses the network; everything after it is offline. It
# goes into the work copy, never into git (revision 1 rule 3).
if [ "$WRAP" = true ]; then
  rm -rf "$work/c/chart/charts" "$work/c/chart/Chart.lock"
  if ! "$ROOT/scripts/chart-upstream.sh" "$DIR" "$work/c/chart/charts" >"$work/upstream.path" 2>"$work/upstream.err"; then
    err "the pinned upstream chart: $(tail -n 2 "$work/upstream.err")"
    done_
  fi
  echo "ok   - $(basename "$DIR"): $(grep '^ok' "$work/upstream.err" | head -n1 | sed 's/^ok *- *//')"
fi

# --- scenarios: lint and render
# ci/<name>-values.yaml is a scenario. A chart we write must have the default
# one (rule 42: the tests are ours, so the scenarios are too). A wrapper need
# not: its defaults are the scenario that matters, because they are what
# oc-mirror and the rest read, and upstream's own values cover the others.
if [ -d "$CHART/ci" ]; then
  scenarios=$(cd "$CHART/ci" && ls -- *-values.yaml)
else
  scenarios=""
fi
if [ "$WRAP" = false ] && [ ! -f "$CHART/ci/default-values.yaml" ]; then
  err "no ci/default-values.yaml: the default scenario every rule renders"
  done_
fi
[ -n "$scenarios" ] || scenarios=default-values.yaml
for s in $scenarios; do
  name=${s%-values.yaml}
  vals=()
  [ -f "$CHART/ci/$s" ] && vals=(--values "chart/ci/$s")
  helm_ lint --strict chart ${vals[@]+"${vals[@]}"} >"$work/lint-$name.log" 2>&1 ||
    err "helm lint --strict, scenario $name: $(grep -E 'ERROR|Error|error' "$work/lint-$name.log" | head -n 5)"
  if helm_ template ct chart --namespace check ${vals[@]+"${vals[@]}"} >"$work/render-$name.yaml" 2>"$work/render-$name.err"; then
    yq_json <"$work/render-$name.yaml" >"$work/render-$name.json" || err "scenario $name: the render is not YAML"
  else
    err "scenario $name does not render: $(tail -n 3 "$work/render-$name.err")"
    echo '[]' >"$work/render-$name.json"
  fi
done

# --- kubeconform, strict, every scenario and version
# Kubernetes' own kinds from kubernetes-json-schema; a custom resource's
# (cert-manager, CloudNativePG, its Barman Cloud plugin, C.4 step 4) from
# datreeio/CRDs-catalog at CRDS_CATALOG_COMMIT; and what neither has, from
# scripts/chart-schemas/ (each file says the CRD and checksum it came from,
# scripts/chart-schema.sh): the OpenShift 4.19 Route. A kind none of them has
# fails: a check that cannot run must fail.
mkdir -p "$ROOT/.ctx/kubeconform-cache"
schemas="https://raw.githubusercontent.com/yannh/kubernetes-json-schema/$KUBECONFORM_SCHEMA_COMMIT/{{.NormalizedKubernetesVersion}}-standalone{{.StrictSuffix}}/{{.ResourceKind}}{{.KindSuffix}}.json"
crd_schemas="https://raw.githubusercontent.com/datreeio/CRDs-catalog/$CRDS_CATALOG_COMMIT/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json"
local_schemas="/schemas/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json"
for s in $scenarios; do
  name=${s%-values.yaml}
  [ -s "$work/render-$name.yaml" ] || continue
  for v in $KUBE_VERSIONS; do
    "$ENGINE" run --rm -i -v "$ROOT/.ctx/kubeconform-cache:/cache" -v "$ROOT/scripts/chart-schemas:/schemas:ro" "$KUBECONFORM_IMAGE" \
      -strict -summary -cache /cache -kubernetes-version "$v" -schema-location "$schemas" \
      -schema-location "$crd_schemas" -schema-location "$local_schemas" - \
      <"$work/render-$name.yaml" >"$work/kc.log" 2>&1 ||
      err "kubeconform (Kubernetes $v), scenario $name: $(grep -v '^Summary' "$work/kc.log" | head -n 5)"
  done
done

# --- the image list (rule 7), by digest, approved
# One image, two spellings: a chart whose image helper prints
# "registry/repository:tag" cannot emit a bare repository@digest, so its render
# says repository:tag@sha256:... (valkey-io/valkey-helm does, and upstream means
# it to: its version label strips "@sha.*" from the tag). Both name the same
# image and the digest is what resolves, so the lists are compared as
# repository@digest. The annotation itself must still be digest only, and the
# render must still carry a digest; only the comparison is normalised.
norm_refs() { # stdin: one reference per line -> repository@digest, tag dropped
  sed -E 's/^(.*[^@])(:[^:/@]+)?@sha256:([a-f0-9]{64})$/\1@sha256:\3/; s/:[^:/@]+@sha256:/@sha256:/'
}
digest_only='^[a-z0-9.-]+(:[0-9]+)?(/[a-z0-9._-]+)+@sha256:[a-f0-9]{64}$'
list=$(jq -r '.annotations["helm.sh/images"] // ""' <<<"$C" | yq_json | jq -r '.[0] // [] | .[].image' | sort -u)
# The annotation is always there; an empty list ([]) only for a chart whose
# renders start no image (harbor-config, made of a provider's resources):
# the checks below still find any image a render runs that it does not list.
jq -e '.annotations // {} | has("helm.sh/images")' <<<"$C" >/dev/null ||
  err "Chart.yaml has no helm.sh/images annotation listing the chart's images (rule 7; [] for a chart that runs none)"
ledger_list=$(jq -r '.images // [] | .[].image' <<<"$L" | sort -u)
[ "$list" = "$ledger_list" ] || err "the ledger's images and Chart.yaml's helm.sh/images differ (rule 7: one list): ledger [$(tr "\n" " " <<<"$ledger_list")], helm.sh/images [$(tr "\n" " " <<<"$list")]"
# A CloudNativePG Cluster's imageName is an image the chart runs, as a pod's
# is (charts/harbor-config, C.4 step 4): the operator starts its pods from it.
pod_images='.[] | ((if .kind == "Pod" then .spec elif .kind == "CronJob" then .spec.jobTemplate.spec.template.spec elif (.spec.template.spec // null) != null then .spec.template.spec else empty end)
  | ((.initContainers // []) + (.containers // []) + (.ephemeralContainers // []))[] | .image),
  (if .kind == "Cluster" and ((.apiVersion // "") | startswith("postgresql.cnpg.io/")) then (.spec.imageName // empty) else empty end)'
for i in $list; do
  [[ "$i" =~ $digest_only ]] || err "helm.sh/images lists $i, which is not by digest only (repository@sha256:<64 hex>, rule 7)"
done
list_n=$(norm_refs <<<"$list" | sort -u)
rendered=$(jq -r "$pod_images" "$work/render-default.json" | sort -u)
for i in $rendered; do
  [[ "$i" =~ @sha256:[a-f0-9]{64}$ ]] || err "the default render runs $i, which is not by digest (rule 6)"
  grep -qxF "$(norm_refs <<<"$i")" <<<"$list_n" || err "image $i is rendered but not in helm.sh/images (rule 7)"
done
rendered_n=$(norm_refs <<<"$rendered" | sort -u)
# An image the ledger names for a scenario (scenario: <name>) is one a value
# switches to instead of the default's, as charts/redis's image.flavor valkey
# (C.4 step 3a): the chart can run it, so it is listed (rule 7), and it is
# checked against that scenario's render rather than the default's (rule 8).
for i in $list_n; do
  sc=$(jq -r --arg i "$i" '.images // [] | .[] | select(.image == $i) | .scenario // ""' <<<"$L" | head -n 1)
  if [ -z "$sc" ]; then
    grep -qxF "$i" <<<"$rendered_n" || err "image $i is listed in helm.sh/images but not rendered by the defaults (rule 7: a part that is off has no entry)"
  elif [ ! -f "$CHART/ci/$sc-values.yaml" ]; then
    err "image $i is listed for scenario $sc, but there is no scenario ci/$sc-values.yaml to render it (rule 8)"
  elif ! jq -r "$pod_images" "$work/render-$sc.json" | norm_refs | grep -qxF "$i"; then
    err "image $i is listed for scenario $sc, which does not render it (rule 8)"
  fi
done
for s in $scenarios; do
  name=${s%-values.yaml}
  for i in $(jq -r "$pod_images" "$work/render-$name.json" | sort -u); do
    grep -qxF "$(norm_refs <<<"$i")" <<<"$list_n" || err "scenario $name renders $i, which helm.sh/images does not list (rule 7)"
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

# --- template unit tests (rule 42). A wrapped chart has upstream's tests
# behind it; rule 42 is for a chart we write.
if [ "$WRAP" = true ]; then
  :
elif ! ls "$DIR"/tests/unit/*_test.yaml >/dev/null 2>&1; then
  err "no unit tests: charts/<name>/tests/unit/*_test.yaml (helm-unittest, rule 42)"
elif ! "$ENGINE" run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$work/c:/c" -w /c "$HELM_UNITTEST_IMAGE" \
  --strict -f '../tests/unit/*_test.yaml' chart >"$work/unit.log" 2>&1; then
  err "helm-unittest failed: $(grep -E 'FAIL|Error|- ' "$work/unit.log" | head -n 15)"
else
  echo "ok   - $(basename "$DIR"): unit tests: $(grep -E '^Tests:' "$work/unit.log" | tr -s ' ')"
fi

# --- script tests
if [ "$WRAP" = false ] && ls "$CHART"/files/*.sh >/dev/null 2>&1; then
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
