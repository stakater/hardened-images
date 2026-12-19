#!/usr/bin/env bash
# Deploy External Secrets Operator for the smoke test (scripts/smoke-test.sh).
#
# The image is three jobs, chosen by arguments: the controller, the admission
# webhook and the certificate controller (which makes the webhook's
# certificate and puts its CA in the webhook configurations). They only work
# together, so this renders upstream's own chart, 2.15.0, pinned by checksum,
# with its CRDs, and with the image under test (TEST_IMAGE) for all three.
# The chart's containers meet restricted pod security; its pods set nothing,
# so they get runAsNonRoot and RuntimeDefault seccomp, which the init
# container below needs. Each pod also runs as the
# arbitrary UID in group 0 (TEST_RUN_AS_USER; the chart's fixed UID 1000 is
# dropped where the cluster assigns one) with no route to the internet: the
# init container handed over as TEST_NO_INTERNET_INIT and the label
# stakater.com/no-internet. The chart has no value for an init container, so it
# is rendered, given those, and applied, as for cert-manager; smoke/cleanup.sh
# removes what it creates outside the namespace.
#
# Passes when the three deployments are available, run TEST_IMAGE without
# restarts, and the API server accepts an External Secrets resource through
# the webhook.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)

# Upstream's chart, from its GitHub release, checked against the checksum of
# the file fetched on 2026-12-07 (the same digest as charts.external-secrets.io's
# index). Chart 2.15.0 is app v2.15.0: bump both when upstream.version moves.
CHART_VERSION=2.15.0
APP_VERSION=v2.15.0
CHART_SHA256=ed94d41cc67e392ea45e370345eb491b0fdc21387f1aaaefcf8e2e6c85089e1d
CHART_URL=https://github.com/external-secrets/external-secrets/releases/download/helm-chart-$CHART_VERSION/external-secrets-$CHART_VERSION.tgz

die() {
  echo "deploy: $*" >&2
  exit 1
}
for tool in helm kubectl jq curl; do
  command -v "$tool" >/dev/null || die "$tool is required"
done
if [ -n "${TEST_PACKAGE_VERSION:-}" ] && [ "$TEST_PACKAGE_VERSION" != "$APP_VERSION" ]; then
  die "the image is $TEST_PACKAGE_VERSION but the chart pinned here is for $APP_VERSION: update CHART_VERSION, APP_VERSION and CHART_SHA256"
fi

sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
chart="$ROOT/.ctx/charts/external-secrets-$CHART_VERSION.tgz"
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

uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
manifests=$(helm template external-secrets "$chart" --namespace "$NS" --set installCRDs=true |
  kubectl create --dry-run=client -o json -f -) || die "could not render upstream's chart"
# Every deployment runs the image under test, as the arbitrary UID in group 0,
# with no route to the internet from before its first start.
# kubectl prints one JSON object per manifest, not a List: gather them into one.
manifests=$(jq -s --arg image "$IMAGE" --arg uid "$uid" --arg init "$init" '
  { apiVersion: "v1", kind: "List", items: . }
  | .items |= map(if .kind == "Deployment" then
    .spec.template.metadata.labels["stakater.com/no-internet"] = "true"
    | .spec.template.spec.securityContext += { runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
      + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)
    | .spec.template.spec.containers |= map(.image = $image
      | .securityContext |= (if $uid == "" then del(.runAsUser) else . + { runAsUser: ($uid | tonumber), runAsGroup: 0 } end))
    | .spec.template.spec.initContainers = (if $init == "" then [] else [ $init | fromjson ] end)
  else . end)' <<<"$manifests")
[ "$(jq '[.items[] | select(.kind == "Deployment")] | length' <<<"$manifests")" = 3 ] ||
  die "the chart did not render the three deployments (controller, webhook, cert-controller)"
# Server-side: the CRDs are too large for the annotation client-side apply keeps.
kubectl -n "$NS" apply --server-side --force-conflicts -f - <<<"$manifests" >/dev/null || die "could not apply upstream's chart"

for d in $(kubectl -n "$NS" get deployments -l app.kubernetes.io/instance=external-secrets -o name); do
  kubectl -n "$NS" rollout status "$d" --timeout="$((TIMEOUT * 2))s" >/dev/null || {
    kubectl -n "$NS" logs "$d" --tail=20 >&2 || true
    die "$d did not become available"
  }
done
echo "ok   - External Secrets Operator $APP_VERSION is up from upstream's chart $CHART_VERSION; its controller, webhook and cert-controller run the image under test (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities${init:+, no route to the internet})"

# The API server can reach the webhook, with the CA the cert-controller
# injected, so External Secrets resources can be created at all.
probe() {
  kubectl -n "$NS" create --dry-run=server -f - >/dev/null 2>&1 <<YAML
apiVersion: external-secrets.io/v1
kind: SecretStore
metadata:
  name: deploy-probe
spec:
  provider:
    fake:
      data: []
YAML
}
deadline=$(($(date +%s) + TIMEOUT * 2))
until probe; do
  [ "$(date +%s)" -lt "$deadline" ] || die "the API server still cannot create External Secrets resources after $((TIMEOUT * 2))s (is the webhook serving, with its CA injected?)"
  sleep 3
done
echo "ok   - the API server accepts External Secrets resources through its webhook"

restarts=$(kubectl -n "$NS" get pods -l app.kubernetes.io/instance=external-secrets -o jsonpath='{range .items[*]}{.status.containerStatuses[0].restartCount}{" "}{end}')
case " $restarts" in *" "[1-9]*) die "a pod restarted (restart counts: $restarts)" ;; esac
echo "ok   - no restarts"
