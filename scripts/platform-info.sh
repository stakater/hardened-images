#!/usr/bin/env bash
# The platform a test ran on, as JSON (T.2 step 6, docs/planning/t2-step6-test-history.md):
#   scripts/platform-info.sh [--kind <node image>]
#
# Reads the cluster kubectl points at: the server's Kubernetes version and the
# first node's architecture and OS image. OpenShift is said only when its
# ClusterVersion answers, with that version. --kind says kind made the cluster
# (smoke-kind.sh passes its pinned node image), and adds kind's version.
# Otherwise the platform is "kubernetes". Copied from Prow's finished.json
# metadata map, which TestGrid turns into column headers (references §13).
#
# Fails, printing nothing, if the cluster cannot be read: a platform is never
# guessed.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

node_image=
if [ "${1:-}" = --kind ]; then
  node_image=${2:?usage: platform-info.sh [--kind <node image>]}
fi

die() {
  echo "platform-info: $*" >&2
  exit 1
}

version=$(kubectl version -o json 2>/dev/null) || die "cannot read the cluster's version"
k8s=$(printf '%s' "$version" | jq -r '.serverVersion.gitVersion // empty')
[ -n "$k8s" ] || die "the cluster gave no server version"
node=$(kubectl get nodes -o json 2>/dev/null) || die "cannot read the cluster's nodes"
arch=$(printf '%s' "$node" | jq -r '.items[0].status.nodeInfo.architecture // "unknown"')
os=$(printf '%s' "$node" | jq -r '.items[0].status.nodeInfo.osImage // "unknown"')
openshift=$(kubectl get clusterversion version -o jsonpath='{.status.desired.version}' 2>/dev/null || true)

platform=kubernetes kind_version=
if [ -n "$openshift" ]; then
  platform=openshift
elif [ -n "$node_image" ]; then
  platform=kind
  kind_version=$(kind version 2>/dev/null | awk '{print $2}') || true
fi

jq -n --arg platform "$platform" --arg k8s "$k8s" --arg arch "$arch" --arg os "$os" \
  --arg openshift "$openshift" --arg kind "$kind_version" --arg node "$node_image" \
  --arg runner "${ImageOS:-}${ImageVersion:+ $ImageVersion}" '
  { platform: $platform, "kubernetes-version": $k8s, arch: $arch, "node-os": $os }
  + (if $openshift != "" then { "openshift-version": $openshift } else {} end)
  + (if $platform == "kind" then { "kind-version": (if $kind == "" then "unknown" else $kind end), "node-image": $node } else {} end)
  + (if $runner != "" then { runner: $runner } else {} end)'
