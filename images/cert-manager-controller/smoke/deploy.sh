#!/usr/bin/env bash
# Deploy cert-manager for the smoke test (scripts/smoke-test.sh), with the
# image under test as one of its three components. Shared by the three
# cert-manager images: their own smoke/deploy.sh runs this one, and so does
# stacks/cert-manager.
#
# cert-manager's controller, CA injector and webhook only work together, so
# this installs upstream's own chart, v1.21.3, pinned by checksum, with:
#   - the image under test (TEST_IMAGE) as the component named by
#     CERT_MANAGER_COMPONENT (default: the image's name without
#     "cert-manager-", from TEST_NAME);
#   - for the other two, CERT_MANAGER_<COMPONENT>_IMAGE: upstream's images,
#     pinned by digest in tools.env, unless the caller sets ours (the stack).
# startupapicheck is off, as in SCO's values. The chart already meets
# restricted pod security. The component under test also runs as the
# arbitrary UID in group 0 (TEST_RUN_AS_USER), with no route to the internet:
# the init container handed over as TEST_NO_INTERNET_INIT and the label
# stakater.com/no-internet. The chart has no value for an init container, so
# it is rendered, given those, and applied, not installed as a Helm release;
# smoke/cleanup.sh removes what it creates outside the namespace.
#
# Passes when the three deployments are available, the component under test
# runs TEST_IMAGE without restarts, and the API server accepts a cert-manager
# resource through the webhook (what startupapicheck would check).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
COMPONENT=${CERT_MANAGER_COMPONENT:-${TEST_NAME#cert-manager-}}
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)

# Upstream's chart, from its Helm repository, checked against the checksum of
# the file fetched on 2026-12-04. The chart and the images move together:
# bump all three when upstream.version moves.
CHART_VERSION=v1.21.3
CHART_SHA256=9ec67938b2981d8b333af61b3fcf53e26b4f6f5deb7ccda3de4ea116bb373a17
CHART_URL=https://charts.jetstack.io/charts/cert-manager-$CHART_VERSION.tgz

die() {
  echo "deploy: $*" >&2
  exit 1
}
for tool in helm kubectl jq curl; do
  command -v "$tool" >/dev/null || die "$tool is required"
done
case "$COMPONENT" in controller | cainjector | webhook) ;; *) die "CERT_MANAGER_COMPONENT must be controller, cainjector or webhook, got '$COMPONENT'" ;; esac
if [ -n "${TEST_PACKAGE_VERSION:-}" ] && [ "$TEST_PACKAGE_VERSION" != "$CHART_VERSION" ]; then
  die "the image is $TEST_PACKAGE_VERSION but the chart pinned here is $CHART_VERSION: update CHART_VERSION and CHART_SHA256"
fi

sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
chart="$ROOT/.ctx/charts/cert-manager-$CHART_VERSION.tgz"
if [ ! -f "$chart" ] || [ "$(sha256 "$chart")" != "$CHART_SHA256" ]; then
  mkdir -p "$(dirname "$chart")"
  curl -fsSL --retry 3 -o "$chart.part" "$CHART_URL" || die "could not download $CHART_URL"
  got=$(sha256 "$chart.part")
  [ "$got" = "$CHART_SHA256" ] || {
    rm -f "$chart.part"
    die "$CHART_URL has checksum $got, expected $CHART_SHA256"
  }
  mv "$chart.part" "$chart"
fi

# image_values <values prefix> <reference>: helm --set flags that render
# exactly <reference>, a tag, a digest or both.
image_values() {
  local prefix=$1 ref=$2 name tag="" digest=""
  name=${ref%%@*}
  [ "$name" = "$ref" ] || digest=${ref#*@}
  case "${name##*/}" in *:*)
    tag=${name##*:}
    name=${name%:*}
    ;;
  esac
  printf -- '--set=%simage.repository=%s\n' "$prefix" "$name"
  [ -z "$tag" ] || printf -- '--set=%simage.tag=%s\n' "$prefix" "$tag"
  [ -z "$digest" ] || printf -- '--set=%simage.digest=%s\n' "$prefix" "$digest"
}
flags=()
for c in controller cainjector webhook; do
  var=CERT_MANAGER_$(printf '%s' "$c" | tr '[:lower:]' '[:upper:]')_IMAGE
  prefix="$c."
  [ "$c" != controller ] || prefix=""
  if [ "$c" = "$COMPONENT" ]; then
    ref=$IMAGE
  else
    ref=${!var:?$var must be set (tools.env)}
    # A pinned upstream image must be the chart's version.
    case "$ref" in *@*) case "$ref" in *":$CHART_VERSION@"*) ;; *) die "$var is $ref, not cert-manager $CHART_VERSION, the chart's version" ;; esac ;; esac
  fi
  while IFS= read -r f; do flags+=("$f"); done < <(image_values "$prefix" "$ref")
done

uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
manifests=$(helm template cert-manager "$chart" --namespace "$NS" \
  --set crds.enabled=true --set startupapicheck.enabled=false \
  --set global.leaderElection.namespace="$NS" "${flags[@]}" |
  kubectl create --dry-run=client -o json -f -) || die "could not render upstream's chart"
# The component under test: the arbitrary UID in group 0, and no route to the
# internet, from before its first start.
# kubectl prints one JSON object per manifest, not a List: gather them into one.
manifests=$(jq -s --arg c "$COMPONENT" --arg uid "$uid" --arg init "$init" '
  { apiVersion: "v1", kind: "List", items: . }
  | .items |= map(if .kind == "Deployment" and .metadata.labels["app.kubernetes.io/component"] == $c then
    .spec.template.metadata.labels["stakater.com/no-internet"] = "true"
    | .spec.template.spec.securityContext += (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)
    | .spec.template.spec.initContainers = (if $init == "" then [] else [ $init | fromjson ] end)
  else . end)' <<<"$manifests")
# Server-side: the CRDs are too large for the annotation client-side apply keeps.
kubectl -n "$NS" apply --server-side --force-conflicts -f - <<<"$manifests" >/dev/null || die "could not apply upstream's chart"

for d in $(kubectl -n "$NS" get deployments -l app.kubernetes.io/instance=cert-manager -o name); do
  kubectl -n "$NS" rollout status "$d" --timeout="$((TIMEOUT * 2))s" >/dev/null || die "$d did not become available"
done
deployment=$(kubectl -n "$NS" get deployments -l "app.kubernetes.io/instance=cert-manager,app.kubernetes.io/component=$COMPONENT" -o name)
[ -n "$deployment" ] || die "the chart made no deployment for the $COMPONENT"
image=$(kubectl -n "$NS" get "$deployment" -o jsonpath='{.spec.template.spec.containers[0].image}')
[ "$image" = "$IMAGE" ] || die "the $COMPONENT runs $image, not the image under test ($IMAGE)"
echo "ok   - cert-manager $CHART_VERSION is up from upstream's chart; its $COMPONENT runs the image under test (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities${init:+, no route to the internet})"

# What startupapicheck does: the API server can reach the webhook, so
# cert-manager's resources can be created at all.
probe() {
  kubectl -n "$NS" create --dry-run=server -f - >/dev/null 2>&1 <<YAML
apiVersion: cert-manager.io/v1
kind: Issuer
metadata:
  name: deploy-probe
spec:
  selfSigned: {}
YAML
}
deadline=$(($(date +%s) + TIMEOUT * 2))
until probe; do
  [ "$(date +%s)" -lt "$deadline" ] || die "the API server still cannot create cert-manager resources after $((TIMEOUT * 2))s (is the webhook serving, with its CA injected?)"
  sleep 3
done
echo "ok   - the API server accepts cert-manager resources through its webhook"

restarts=$(kubectl -n "$NS" get pods -l "app.kubernetes.io/instance=cert-manager,app.kubernetes.io/component=$COMPONENT" -o jsonpath='{.items[*].status.containerStatuses[0].restartCount}')
[ "$restarts" = "0" ] || die "the $COMPONENT restarted ($restarts)"
echo "ok   - no restarts"
