#!/usr/bin/env bash
# Level 1 smoke test: run scripts/smoke-test.sh on a throwaway kind cluster.
#   scripts/smoke-kind.sh <local-image-ref> images/<name>
#
# Creates a cluster, loads the locally built image into it, runs the smoke
# test, and deletes the cluster. Needs kind and kubectl on the machine; the
# node image is pinned in tools.env.
#
# The cluster is this run's own: SMOKE_CLUSTER names it, by default a name no
# other run uses (run_name in lib.sh), and only a cluster this run created is
# deleted. A cluster of that name already there is another run's: the run
# fails and leaves it alone (SA-10722: several jobs may share one engine).
#
# SMOKE_PLATFORM_OUT, if set, receives the platform it ran on, as JSON
# (scripts/platform-info.sh), for the test record and result (T.2 step 6).
#
# This approximates OpenShift's restricted security context with Kubernetes'
# restricted pod security. It is NOT a test on OpenShift.
#
# Private images (story DS.3): when the engine's login file holds GHCR
# credentials in plain auths (CI's docker login does), it is mounted into the
# node at /var/lib/kubelet/config.json, so the kubelet can pull a private
# release, the upgrade test's previous one included. kind's documented way
# (kind.sigs.k8s.io/docs/user/private-registries, "Mount a Config File to Each
# Node", read 2026-12-20). A login kept by a credential helper (credsStore,
# credHelpers: Docker Desktop, macOS) is not in the file and is not mounted:
# pulls stay anonymous, as before. SMOKE_REGISTRY_AUTH names another file.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd)

REF=${1:?usage: smoke-kind.sh <local-image-ref> images/<name>}
DIR=${2:?usage: smoke-kind.sh <local-image-ref> images/<name>}
# Its own test-fixture pins (images/<name>/test-pins.env, story DX.6).
load_image_pins "$DIR"
CLUSTER=${SMOKE_CLUSTER:-$(run_name smoke)}

for tool in kind kubectl; do
  command -v "$tool" >/dev/null || {
    echo "smoke-kind: $tool is required" >&2
    exit 1
  }
done

KUBECONFIG=$(mktemp)
export KUBECONFIG
created=""
cleanup() {
  [ -z "$created" ] || kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true
  rm -f "$KUBECONFIG" "${KIND_CONFIG:-}"
}
trap cleanup EXIT
kind_name_free "$CLUSTER" SMOKE_CLUSTER

AUTH=${SMOKE_REGISTRY_AUTH:-${DOCKER_CONFIG:-$HOME/.docker}/config.json}
config=()
if [ -f "$AUTH" ] && jq -e '(.credsStore // .credHelpers) == null and ((.auths["ghcr.io"].auth // "") != "")' "$AUTH" >/dev/null 2>&1; then
  KIND_CONFIG=$(mktemp)
  printf 'kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\nnodes:\n- role: control-plane\n  extraMounts:\n  - containerPath: /var/lib/kubelet/config.json\n    hostPath: %s\n' "$AUTH" >"$KIND_CONFIG"
  config=(--config "$KIND_CONFIG")
  echo "smoke-kind: the node pulls from GHCR with the engine's login ($AUTH)" >&2
fi
echo "smoke-kind: cluster $CLUSTER" >&2
created=1
kind create cluster --name "$CLUSTER" --image "$KIND_NODE_IMAGE" ${config[@]+"${config[@]}"} --wait 120s >&2
if [ -n "${SMOKE_PLATFORM_OUT:-}" ]; then
  "$ROOT/scripts/platform-info.sh" --kind "$KIND_NODE_IMAGE" >"$SMOKE_PLATFORM_OUT"
fi
kind load docker-image "$REF" --name "$CLUSTER" >&2
# scripts/xpkg-smoke.sh loads a Crossplane package's dependencies onto the
# same node (story X.2).
export SMOKE_KIND_CLUSTER="$CLUSTER"
# The cluster is deleted next, so a leftover is reported, not failed; on a
# long-lived cluster (level 2) it fails the run.
rc=0
SMOKE_LEFTOVERS=${SMOKE_LEFTOVERS:-report} "$ROOT/scripts/smoke-test.sh" "$REF" "$DIR" || rc=$?
# Then the image in each Helm chart it declares (story T.3), on this cluster.
SMOKE_LEFTOVERS=${SMOKE_LEFTOVERS:-report} "$ROOT/scripts/chart-test.sh" "$REF" "$DIR" || rc=1
[ "$rc" -eq 0 ] || exit "$rc"
