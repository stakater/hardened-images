#!/usr/bin/env bash
# Smoke test for a Crossplane package (kind: xpkg): a real Crossplane installs it.
# Run by scripts/smoke-test.sh in place of the generic pod, with TEST_NAMESPACE,
# TEST_IMAGE, TEST_NAME, TEST_PACKAGE_TYPE (provider or function),
# TEST_PACKAGE_VERSION, TEST_TIMEOUT and TEST_RUN_AS_USER set, and optionally
# TEST_WRITABLE (image.yaml's smoke.writable).
#
# Crossplane does not run an image we hand it. It pulls a package from a
# registry, reads /package.yaml from it, installs the CRDs, and runs the
# package image as the controller's pod. So this:
#   1. installs Crossplane (upstream's chart, our published image, both pinned
#      by CROSSPLANE_IMAGE in tools.env) into the test namespace;
#   2. starts a registry there and pushes the image under test to it;
#   3. asks Crossplane to install that package, with a DeploymentRuntimeConfig
#      that runs it as restricted pod security and OpenShift require: an
#      arbitrary UID in group 0, a read-only root filesystem, no capabilities.
# Passes when Crossplane reports the package Installed and Healthy, and its
# pod runs the image under test and has not restarted.
#
# The pod's image is set to TEST_IMAGE, which is already on the node, because
# the node cannot pull from a registry inside the cluster. It is the same
# image Crossplane read the package from.
# Story X.1, docs/planning/x1-crossplane-packages.md.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
NAME=${TEST_NAME:?TEST_NAME must be set}
TYPE=${TEST_PACKAGE_TYPE:?TEST_PACKAGE_TYPE must be set}
VERSION=${TEST_PACKAGE_VERSION:?TEST_PACKAGE_VERSION must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
uid=${TEST_RUN_AS_USER:-}
# Paths the pod needs to write to (image.yaml's smoke.writable), as a JSON
# list. Each becomes an emptyDir: the root filesystem is read-only.
writable=${TEST_WRITABLE:-[]}

case "$TYPE" in
  provider) KIND=Provider ;;
  function) KIND=Function ;;
  *)
    echo "xpkg-smoke: package.type must be provider or function, got '$TYPE'" >&2
    exit 1
    ;;
esac
for tool in helm kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "xpkg-smoke: $tool is required" >&2
    exit 1
  }
done

# CROSSPLANE_IMAGE is <repository>:<version>-<release>@sha256:<digest>.
repository=${CROSSPLANE_IMAGE%%:*}
tag=${CROSSPLANE_IMAGE#*:}
chart=${tag%%-*}
chart=${chart#v}

# Restricted pod security, and with a UID given, that arbitrary UID in group 0.
# Without one (on OpenShift, which assigns it), null removes the chart's fixed
# UID and GID 65532: restricted-v2 admits only a UID in the project's range.
security=$(jq -cn --arg uid "$uid" '
  { runAsNonRoot: true, allowPrivilegeEscalation: false, readOnlyRootFilesystem: true,
    capabilities: { drop: ["ALL"] }, seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then { runAsUser: null, runAsGroup: null } else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)')
pod_security=$(jq -cn --arg uid "$uid" '
  { runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0, fsGroup: 0 } end)')

# 1. Crossplane. It owns Crossplane's cluster-scoped objects, and
# scripts/xpkg-smoke-cleanup.sh removes them: the OpenShift cluster outlives
# the test.
crossplane_claim "$NS" || exit 1
helm upgrade --install xpkg-smoke-crossplane crossplane \
  --repo https://charts.crossplane.io/stable --version "$chart" --namespace "$NS" \
  --set "image.repository=$repository" --set "image.tag=$tag" --set image.pullPolicy=IfNotPresent \
  --set-json "securityContextCrossplane=$security" \
  --set-json "securityContextRBACManager=$security" \
  --wait --timeout "$((TIMEOUT * 3))s" >/dev/null
echo "ok   - Crossplane $chart is up ($CROSSPLANE_IMAGE)"

# 2. A registry in the namespace, and the image under test pushed to it.
jq -n --arg image "$REGISTRY_IMAGE" --argjson pod "$pod_security" '
  { apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "Pod",
      metadata: { name: "xpkg-smoke-registry", labels: { "stakater.com/xpkg-smoke": "registry" } },
      spec: {
        automountServiceAccountToken: false,
        securityContext: $pod,
        containers: [ {
          name: "registry", image: $image, ports: [ { containerPort: 5000 } ],
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
          readinessProbe: { httpGet: { path: "/v2/", port: 5000 }, periodSeconds: 2 },
          volumeMounts: [ { name: "data", mountPath: "/var/lib/registry" } ]
        } ],
        volumes: [ { name: "data", emptyDir: {} } ]
      } },
    { apiVersion: "v1", kind: "Service", metadata: { name: "xpkg-smoke-registry" },
      spec: { selector: { "stakater.com/xpkg-smoke": "registry" }, ports: [ { port: 5000 } ] } }
  ] }' | kubectl -n "$NS" apply -f - >/dev/null
kubectl -n "$NS" wait --for=condition=Ready pod/xpkg-smoke-registry --timeout="${TIMEOUT}s" >/dev/null

work=$(mktemp -d)
pf_pid=""
push_cid=""
cleanup() {
  [ -z "$pf_pid" ] || kill "$pf_pid" >/dev/null 2>&1 || true
  [ -z "$push_cid" ] || "$ENGINE" rm -f "$push_cid" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

"$ENGINE" save "$IMAGE" -o "$work/image.tar"
chmod 0644 "$work/image.tar" # docker cp keeps the mode; crane may not run as root
# All interfaces, so the crane container can reach the forwarded port through
# the host. The port is chosen by kubectl and read from its output.
kubectl -n "$NS" port-forward --address 0.0.0.0 pod/xpkg-smoke-registry :5000 >"$work/pf.log" 2>&1 &
pf_pid=$!
port=""
for _ in $(seq 1 30); do
  port=$(sed -n 's/^Forwarding from 0\.0\.0\.0:\([0-9]*\) -> 5000.*/\1/p' "$work/pf.log" | head -n 1)
  [ -n "$port" ] && break
  sleep 1
done
[ -n "$port" ] || {
  echo "xpkg-smoke: could not forward a port to the registry" >&2
  cat "$work/pf.log" >&2
  exit 1
}
# The image goes into crane's container by copy, not a bind mount: on the
# OpenShift runner the container engine cannot see the runner's files, and a
# path it cannot see is mounted as an empty directory (SA-10174).
if ! {
  push_cid=$("$ENGINE" create --add-host=host.docker.internal:host-gateway \
    "$CRANE_IMAGE" push --insecure /image.tar "host.docker.internal:$port/stakater/$NAME:$VERSION" 2>"$work/push.log") &&
    "$ENGINE" cp "$work/image.tar" "$push_cid:/image.tar" 2>>"$work/push.log" &&
    "$ENGINE" start -a "$push_cid" >/dev/null 2>>"$work/push.log"
}; then
  echo "xpkg-smoke: could not push the image to the registry in the cluster" >&2
  cat "$work/push.log" >&2
  exit 1
fi
"$ENGINE" rm -f "$push_cid" >/dev/null 2>&1 || true
push_cid=""
kill "$pf_pid" >/dev/null 2>&1 || true
wait "$pf_pid" 2>/dev/null || true
pf_pid=""
# Crossplane speaks plain HTTP only to a registry named by a private address,
# so the package is named by the Service's cluster IP, not its DNS name.
ip=$(kubectl -n "$NS" get service xpkg-smoke-registry -o jsonpath='{.spec.clusterIP}')
package="$ip:5000/stakater/$NAME:$VERSION"
echo "ok   - the image under test is in the cluster's registry as $package"

# 3. The package, installed by Crossplane.
jq -n --arg name "$NAME" --arg kind "$KIND" --arg package "$package" --arg image "$IMAGE" \
  --argjson pod "$pod_security" --argjson writable "$writable" \
  --argjson init "$(if [ -n "${TEST_NO_INTERNET_INIT:-}" ]; then printf '[%s]' "$TEST_NO_INTERNET_INIT"; else echo '[]'; fi)" '
  { apiVersion: "v1", kind: "List", items: [
    { apiVersion: "pkg.crossplane.io/v1beta1", kind: "DeploymentRuntimeConfig",
      metadata: { name: ("xpkg-smoke-" + $name) },
      spec: { deploymentTemplate: { spec: { selector: {}, template: {
        # No route to the internet for the package under test (the policy is
        # applied by scripts/smoke-test.sh).
        metadata: { labels: { "stakater.com/no-internet": "true" } },
        spec: {
        securityContext: $pod,
        initContainers: $init,
        containers: [ {
          name: "package-runtime", image: $image, imagePullPolicy: "IfNotPresent",
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
          volumeMounts: ($writable | to_entries | map({ name: "writable-\(.key)", mountPath: .value }))
        } ],
        volumes: ($writable | to_entries | map({ name: "writable-\(.key)", emptyDir: {} }))
      } } } } } },
    { apiVersion: "pkg.crossplane.io/v1", kind: $kind,
      metadata: { name: $name },
      spec: { package: $package, runtimeConfigRef: { name: ("xpkg-smoke-" + $name) } } }
  ] }' | kubectl apply -f - >/dev/null

resource="$TYPE.pkg.crossplane.io/$NAME"
for condition in Installed Healthy; do
  kubectl wait "$resource" --for="condition=$condition" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    echo "xpkg-smoke: Crossplane did not report the package $condition within $((TIMEOUT * 2))s" >&2
    kubectl get "$resource" -o json | jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
    kubectl -n "$NS" get pods >&2 || true
    kubectl -n "$NS" logs -l "pkg.crossplane.io/$TYPE=$NAME" --tail=20 >&2 || true
    exit 1
  }
done
crds=$(kubectl get crd -o json | jq --arg name "$NAME" --arg kind "${KIND}Revision" \
  '[.items[] | select(any(.metadata.ownerReferences[]?; .kind == $kind and (.name | startswith($name + "-"))))] | length')
echo "ok   - Crossplane installed the package: Installed and Healthy, $crds CRD(s) of its own"

pod=$(kubectl -n "$NS" get pods -l "pkg.crossplane.io/$TYPE=$NAME" -o json)
running=$(printf '%s' "$pod" | jq -r '.items[0].spec.containers[0].image // ""')
[ "$running" = "$IMAGE" ] || {
  echo "xpkg-smoke: the package's pod runs '$running', not the image under test ($IMAGE)" >&2
  exit 1
}
readonly_root=$(printf '%s' "$pod" | jq -r '.items[0].spec.containers[0].securityContext.readOnlyRootFilesystem // false')
[ "$readonly_root" = true ] || {
  echo "xpkg-smoke: the package's pod does not have a read-only root filesystem" >&2
  exit 1
}
restarts=$(printf '%s' "$pod" | jq -r '[.items[0].status.containerStatuses[]?.restartCount] | add // 0')
[ "$restarts" = 0 ] || {
  echo "xpkg-smoke: the package's pod restarted ($restarts)" >&2
  exit 1
}
echo "ok   - its pod runs the image under test (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet), no restarts"
