#!/usr/bin/env bash
# Deploy Kyverno for the smoke test (scripts/smoke-test.sh), with the image
# under test as one of its five components. Shared by the five Kyverno images:
# their own smoke/deploy.sh runs this one, and so does stacks/kyverno.
#
# Kyverno's admission controller (with kyvernopre, its init container) and its
# background, cleanup and reports controllers only work together, so this
# installs upstream's own chart, 3.10.0 (Kyverno v1.20.0), pinned by checksum,
# with:
#   - the image under test (TEST_IMAGE) as the component named by
#     KYVERNO_COMPONENT (default: from the image's name, TEST_NAME);
#   - for the other four, KYVERNO_<COMPONENT>_IMAGE: upstream's images,
#     pinned by digest in the image's test-pins.env, unless the caller sets
#     ours (the stack).
# The chart is rendered, given what the test needs, and applied, not
# installed as a Helm release (the chart has no value for an init container,
# and its Helm hooks run upstream's kyverno-cli image, which is not built
# here: --no-hooks). Changed from the chart's defaults, for a cluster the test
# shares:
#   - Kyverno's webhooks match only the test namespace (config.webhooks), and
#     do not exclude it (config.excludeKyvernoNamespace=false), so a policy in
#     this namespace applies to it and to nothing else on the cluster;
#   - no ValidatingAdmissionPolicy is generated from a policy
#     (features.generateValidatingAdmissionPolicy), so what enforces a policy
#     is Kyverno's own webhook, never a native object left behind;
#   - without a fixed UID (OpenShift assigns one), no container keeps the
#     chart's runAsUser 65534.
# The component under test also runs as the arbitrary UID in group 0
# (TEST_RUN_AS_USER), with no route to the internet: the init container
# handed over as TEST_NO_INTERNET_INIT and the label stakater.com/no-internet.
# smoke/cleanup.sh removes what this creates outside the namespace, and the
# webhook configurations Kyverno makes itself.
#
# Passes when the four deployments are available, every container runs the
# image it was given, the component under test has not restarted, and
# Kyverno's policy webhook answers (a policy is admitted through it).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
case "${KYVERNO_COMPONENT:-${TEST_NAME:-}}" in
  kyverno | admission) COMPONENT=admission ;;
  kyvernopre | init) COMPONENT=init ;;
  kyverno-background-controller | background) COMPONENT=background ;;
  kyverno-cleanup-controller | cleanup) COMPONENT=cleanup ;;
  kyverno-reports-controller | reports) COMPONENT=reports ;;
  *) echo "deploy: KYVERNO_COMPONENT (or TEST_NAME) must name a Kyverno image, got '${KYVERNO_COMPONENT:-${TEST_NAME:-}}'" >&2 && exit 1 ;;
esac

# Upstream's chart, from its Helm repository, checked against the checksum of
# the file fetched on 2026-12-26 (index.yaml digest, the same). The chart and
# the images move together: bump CHART_* when upstream.version moves.
CHART_VERSION=3.10.0
APP_VERSION=v1.20.0
CHART_SHA256=55961392dc0821eb367323f0e9585c061dd4407ef7ada921bd56ea1642c2a301
CHART_URL=https://kyverno.github.io/kyverno/kyverno-$CHART_VERSION.tgz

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
chart="$ROOT/.ctx/charts/kyverno-$CHART_VERSION.tgz"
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

# The image of each component: the one under test, or the caller's.
images='{}'
for c in admission init background cleanup reports; do
  var=KYVERNO_$(printf '%s' "$c" | tr '[:lower:]' '[:upper:]')_IMAGE
  if [ "$c" = "$COMPONENT" ]; then
    ref=$IMAGE
  else
    ref=${!var:?$var must be set (test-pins.env of the image)}
    # A pinned upstream image must be the chart's version.
    case "$ref" in *@*) case "$ref" in *":$APP_VERSION@"*) ;; *) die "$var is $ref, not Kyverno $APP_VERSION, the chart's version" ;; esac ;; esac
  fi
  images=$(jq -c --arg c "$c" --arg r "$ref" '.[$c] = $r' <<<"$images")
done

uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
webhooks=$(jq -cn --arg ns "$NS" '{namespaceSelector: {matchExpressions: [{key: "kubernetes.io/metadata.name", operator: "In", values: [$ns]}]}}')
values=$(mktemp)
trap 'rm -f "$values"' EXIT
jq -n --argjson w "$webhooks" '{
  config: { excludeKyvernoNamespace: false, webhooks: $w },
  features: { generateValidatingAdmissionPolicy: { enabled: false } },
  webhooksCleanup: { enabled: false },
  crds: { migration: { enabled: false } }
}' >"$values"
manifests=$(helm template kyverno "$chart" --namespace "$NS" --no-hooks -f "$values" |
  kubectl create --dry-run=client -o json -f -) || die "could not render upstream's chart"
# kubectl prints one JSON object per manifest, not a List: gather them into
# one. Then each container gets its component's image; the component under
# test (for kyvernopre, the admission controller's pod, whose init container
# it is) gets the arbitrary UID in group 0 and no route to the internet.
manifests=$(jq -s --arg c "$COMPONENT" --arg uid "$uid" --arg init "$init" --argjson img "$images" '
  def comp: .metadata.labels["app.kubernetes.io/component"] | sub("-controller$"; "");
  def secure($under): if $uid == "" then .securityContext |= del(.runAsUser, .runAsGroup)
    elif $under then .securityContext += { runAsUser: ($uid | tonumber), runAsGroup: 0 } else . end;
  { apiVersion: "v1", kind: "List", items: . }
  | .items |= map(if .kind == "Deployment" then
      comp as $k
      | ($k == $c or ($k == "admission" and $c == "init")) as $pod
      | .spec.template.spec.containers |= map(.image = $img[$k] | secure($pod and $c != "init"))
      | .spec.template.spec.initContainers |= ((. // []) | map(.image = $img.init | secure($c == "init")))
      | if $pod then
          .spec.template.metadata.labels["stakater.com/no-internet"] = "true"
          # The chart sets no pod-level securityContext: the init container
          # handed over sets none of its own, so restricted needs these here.
          | .spec.template.spec.securityContext += { runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
            + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)
          | .spec.template.spec.initContainers = (if $init == "" then [] else [ $init | fromjson ] end) + .spec.template.spec.initContainers
        else . end
    else . end)' <<<"$manifests")
# Server-side: the CRDs are too large for the annotation client-side apply keeps.
kubectl -n "$NS" apply --server-side --force-conflicts -f - <<<"$manifests" >/dev/null || die "could not apply upstream's chart"

for d in $(kubectl -n "$NS" get deployments -l app.kubernetes.io/part-of=kyverno -o name); do
  kubectl -n "$NS" rollout status "$d" --timeout="$((TIMEOUT * 3))s" >/dev/null || {
    kubectl -n "$NS" get pods -o wide >&2 || true
    die "$d did not become available"
  }
done
want=$(jq -r '[.admission, .init, .background, .cleanup, .reports] | sort | join(" ")' <<<"$images")
# Not counted: the init container handed over for no route to the internet.
skip=""
[ -z "$init" ] || skip=$(jq -r '.name' <<<"$init")
got=$(kubectl -n "$NS" get deployments -l app.kubernetes.io/part-of=kyverno -o json |
  jq -r --arg skip "$skip" '[.items[].spec.template.spec | (.containers[], (.initContainers // [])[]) | select(.name != $skip) | .image] | sort | join(" ")')
[ "$got" = "$want" ] || die "Kyverno runs '$got', expected '$want'"
echo "ok   - Kyverno $APP_VERSION is up from upstream's chart $CHART_VERSION; its $COMPONENT runs the image under test (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities${init:+, no route to the internet})"

# The policy webhook answers: a policy is admitted through it (a server-side
# dry run: nothing is stored). Kyverno registers its webhooks itself, after it
# starts, so wait for it.
probe() {
  kubectl -n "$NS" create --dry-run=server -f - >/dev/null 2>&1 <<YAML
apiVersion: policies.kyverno.io/v1
kind: NamespacedValidatingPolicy
metadata:
  name: deploy-probe
spec:
  validationActions: [Audit]
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: [v1]
        operations: [CREATE]
        resources: [configmaps]
  validations:
    - expression: "true"
YAML
}
deadline=$(($(date +%s) + TIMEOUT * 2))
until kubectl get validatingwebhookconfiguration kyverno-policy-validating-webhook-cfg >/dev/null 2>&1 && probe; do
  [ "$(date +%s)" -lt "$deadline" ] || die "Kyverno's policy webhook is still not serving after $((TIMEOUT * 2))s"
  sleep 3
done
echo "ok   - Kyverno's policy webhook is registered and admits a policy"

sel=app.kubernetes.io/component=$([ "$COMPONENT" = init ] && echo admission || echo "$COMPONENT")-controller
restarts=$(kubectl -n "$NS" get pods -l "$sel" -o json | jq '[.items[].status | (.containerStatuses // [])[], (.initContainerStatuses // [])[] | .restartCount] | add // 0')
[ "$restarts" = 0 ] || die "the $COMPONENT restarted ($restarts)"
echo "ok   - no restarts"
