#!/usr/bin/env bash
# Install one of our own published Crossplane functions as a helper for a
# functional test, or remove it again:
#   scripts/functional-helper-function.sh install <name> <image-reference>
#   scripts/functional-helper-function.sh remove <name>
#
# Some functions cannot be tested alone: one that marks resources ready, or
# selects configuration, needs another function in the same pipeline to make
# resources. The helper is a published image of ours, pinned by digest in
# tools.env (ADR-010, story T.1). It runs under the same restrictions as the
# package under test: an arbitrary UID in group 0, a read-only root
# filesystem, no capabilities, /tmp as an empty volume.
#
# The helper is a private GHCR package (ADR-002 rev 23), and Crossplane's
# package manager pulls it itself, not the node: when the engine's GHCR login
# is in plain auths (CI's docker login; TEST_REGISTRY_AUTH names another
# file), its ghcr.io entry alone becomes a pull secret <name>-pull in
# TEST_NAMESPACE, named in the Function's packagePullSecrets (Crossplane puts
# it on the helper's pod too). Without one the pull is anonymous and fails.
#
# Needs TEST_NAMESPACE (the namespace Crossplane runs in), and takes
# TEST_RUN_AS_USER and TEST_TIMEOUT. Uses only kubectl and jq.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

ACTION=${1:?usage: functional-helper-function.sh install|remove <name> [<image-reference>]}
NAME=${2:?usage: functional-helper-function.sh install|remove <name> [<image-reference>]}
NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
uid=${TEST_RUN_AS_USER:-}

case "$ACTION" in
  remove)
    kubectl delete function.pkg.crossplane.io "$NAME" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    kubectl delete deploymentruntimeconfig.pkg.crossplane.io "$NAME" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    kubectl -n "$NS" delete secret "$NAME-pull" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    exit 0
    ;;
  install) ;;
  *)
    echo "functional-helper-function: unknown action '$ACTION'" >&2
    exit 1
    ;;
esac
IMAGE=${3:?functional-helper-function: install needs the image reference}

# The login goes from the file to the cluster through pipes only, never printed.
AUTH=${TEST_REGISTRY_AUTH:-${DOCKER_CONFIG:-$HOME/.docker}/config.json}
pull=""
if [ -f "$AUTH" ] && jq -e '(.credsStore // .credHelpers) == null and ((.auths["ghcr.io"].auth // "") != "")' "$AUTH" >/dev/null 2>&1; then
  pull="$NAME-pull"
  jq '{ auths: { "ghcr.io": .auths["ghcr.io"] } }' "$AUTH" |
    kubectl -n "$NS" create secret generic "$pull" --type=kubernetes.io/dockerconfigjson \
      --from-file=.dockerconfigjson=/dev/stdin --dry-run=client -o json |
    kubectl -n "$NS" apply -f - >/dev/null
fi

jq -n --arg name "$NAME" --arg image "$IMAGE" --arg uid "$uid" --arg pull "$pull" '
  ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
    + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0, fsGroup: 0 } end)) as $pod
  | { apiVersion: "v1", kind: "List", items: [
    { apiVersion: "pkg.crossplane.io/v1beta1", kind: "DeploymentRuntimeConfig",
      metadata: { name: $name },
      spec: { deploymentTemplate: { spec: { selector: {}, template: { spec: {
        securityContext: $pod,
        containers: [ {
          name: "package-runtime",
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
          volumeMounts: [ { name: "tmp", mountPath: "/tmp" } ]
        } ],
        volumes: [ { name: "tmp", emptyDir: {} } ]
      } } } } } },
    { apiVersion: "pkg.crossplane.io/v1", kind: "Function",
      metadata: { name: $name },
      spec: ({ package: $image, runtimeConfigRef: { name: $name } }
        + (if $pull == "" then {} else { packagePullSecrets: [ { name: $pull } ] } end)) }
  ] }' | kubectl apply -f - >/dev/null

for condition in Installed Healthy; do
  kubectl wait "function.pkg.crossplane.io/$NAME" --for="condition=$condition" --timeout="$((TIMEOUT * 3))s" >/dev/null 2>&1 || {
    echo "functional-helper-function: Crossplane did not report the helper $NAME ($IMAGE) $condition within $((TIMEOUT * 3))s" >&2
    kubectl get "function.pkg.crossplane.io/$NAME" -o json | jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
    kubectl -n "$NS" get pods >&2 || true
    exit 1
  }
done
echo "ok   - helper function $NAME is installed and healthy ($IMAGE)"
