#!/usr/bin/env bash
# Run a stack: several of our images that only work together, built from this
# checkout and run with each other on a throwaway kind cluster.
#   scripts/stack-test.sh stacks/<name>
#
# A stack directory holds:
#   images    one image name per line (a directory under images/); # comments
#   test.sh   executable; deploys the images together and exits 0 if they work
#
# Each image's own smoke test runs it next to upstream's builds of its peers.
# That cannot show that OUR builds work with each other; this does (story E.1).
#
# For every image <name>, test.sh gets, with <NAME> in capitals and "-" as "_":
#   TEST_IMAGE_<NAME>   the locally built image reference
#   TEST_SOURCE_<NAME>  its pinned upstream source, left by the build
# and TEST_ROOT (this repository), TEST_TIMEOUT.
#
# STACK_CLUSTER names the kind cluster; by default a name no other run uses
# (run_name in lib.sh). Only a cluster this run created is deleted; one of that
# name already there is another run's, and the run fails (SA-10722).
# STACK_SKIP_BUILD=1 reuses images already built (localhost/stakater/<name>:build).
# STACK_FROM_PUBLISHED=1 runs each image's newest published release instead of
# a build (story DX.4: a pull request that changes only tests): looked up with
# scripts/published-release.sh, pulled, and its pinned source fetched for
# TEST_SOURCE_<NAME>. An image with no release fails the stack: the caller
# (scripts/retest-resolve.sh) builds such a stack instead.
# The node pulls from GHCR with the engine's login when it is in plain auths
# (STACK_REGISTRY_AUTH names another file), as scripts/smoke-kind.sh does.
# STACK_NO_CLUSTER=1 runs test.sh against the current kubeconfig, with no kind
# cluster and no image loading; the unit tests use it.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd)

DIR=${1:?usage: stack-test.sh stacks/<name>}
DIR=${DIR%/}
NAME=$(basename "$DIR")
CLUSTER=${STACK_CLUSTER:-$(run_name "stack-$NAME")}
die() {
  echo "stack-test: $*" >&2
  exit 1
}

[ -f "$DIR/images" ] || die "$DIR/images is missing: it lists the images of the stack"
[ -f "$DIR/test.sh" ] || die "$DIR/test.sh is missing"
[ -x "$DIR/test.sh" ] || die "$DIR/test.sh is not executable"

images=()
while IFS= read -r line; do
  line=${line%%#*}
  line=$(printf '%s' "$line" | tr -d '[:space:]')
  [ -n "$line" ] || continue
  [[ "$line" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || die "'$line' in $DIR/images is not an image name"
  [ -f "$ROOT/images/$line/image.yaml" ] || die "$DIR/images names '$line', but there is no images/$line"
  images+=("$line")
done <"$DIR/images"
# The test-fixture pins of the stack and of each of its images
# (test-pins.env, story DX.6): its test may run each image's own tests.
load_image_pins "$DIR"
for image in "${images[@]}"; do load_image_pins "$ROOT/images/$image"; done
[ "${#images[@]}" -ge 2 ] || die "$DIR/images must list at least two images; one image is what the smoke test is for"

refs=()
LOOKUP=${STACK_PUBLISHED_LOOKUP:-$ROOT/scripts/published-release.sh}
for image in "${images[@]}"; do
  ref="localhost/stakater/$image:build"
  if [ -n "${STACK_FROM_PUBLISHED:-}" ]; then
    ref=$("$LOOKUP" "$ROOT/images/$image") || die "could not look up the published release of $image"
    [ -n "$ref" ] || die "$image has no release of its current version: build the stack instead"
    if [ -z "${STACK_NO_CLUSTER:-}" ]; then
      echo "--- published: $image $ref" >&2
      "$ENGINE" pull --platform linux/amd64 "$ref" >&2 || die "could not pull $ref"
      rm -rf "$ROOT/.ctx/$image/src"
      "$ROOT/scripts/fetch-source.sh" "$ROOT/images/$image" "$ROOT/.ctx/$image/src" >&2 ||
        die "could not fetch the pinned source of $image"
    fi
  elif [ -z "${STACK_SKIP_BUILD:-}" ]; then
    echo "--- build: $image" >&2
    "$ROOT/scripts/build-image.sh" "$ROOT/images/$image" >/dev/null
  fi
  var=$(printf '%s' "$image" | tr 'a-z-' 'A-Z_')
  export "TEST_IMAGE_$var=$ref"
  export "TEST_SOURCE_$var=$ROOT/.ctx/$image/src"
  refs+=("$ref")
done
export TEST_ROOT="$ROOT" TEST_TIMEOUT="${TEST_TIMEOUT:-90}"

if [ -z "${STACK_NO_CLUSTER:-}" ]; then
  for tool in kind kubectl; do
    command -v "$tool" >/dev/null || die "$tool is required"
  done
  for ref in "${refs[@]}"; do
    "$ENGINE" image inspect "$ref" >/dev/null 2>&1 || die "$ref is not built (run without STACK_SKIP_BUILD)"
  done
  KUBECONFIG=$(mktemp)
  export KUBECONFIG
  created=""
  cleanup() {
    [ -z "$created" ] || kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true
    rm -f "$KUBECONFIG" "$KUBECONFIG.kind.yaml"
  }
  trap cleanup EXIT
  kind_name_free "$CLUSTER" STACK_CLUSTER
  echo "stack-test: cluster $CLUSTER" >&2
  created=1
  # Private images (story DS.3): the node pulls what the stack's pods name
  # but the run does not load (a pinned dependency such as Harbor's Valkey)
  # with the engine's GHCR login, as scripts/smoke-kind.sh does.
  AUTH=${STACK_REGISTRY_AUTH:-${DOCKER_CONFIG:-$HOME/.docker}/config.json}
  config=()
  if [ -f "$AUTH" ] && jq -e '(.credsStore // .credHelpers) == null and ((.auths["ghcr.io"].auth // "") != "")' "$AUTH" >/dev/null 2>&1; then
    printf 'kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\nnodes:\n- role: control-plane\n  extraMounts:\n  - containerPath: /var/lib/kubelet/config.json\n    hostPath: %s\n' "$AUTH" >"$KUBECONFIG.kind.yaml"
    config=(--config "$KUBECONFIG.kind.yaml")
    echo "stack-test: the node pulls from GHCR with the engine's login ($AUTH)" >&2
  fi
  kind create cluster --name "$CLUSTER" --image "$KIND_NODE_IMAGE" ${config[@]+"${config[@]}"} --wait 120s >&2
  kind load docker-image "${refs[@]}" --name "$CLUSTER" >&2
fi

echo "--- stack test: $DIR/test.sh (${images[*]})"
if "$DIR/test.sh"; then
  echo "stack-test: the images of stack $NAME work together"
else
  echo "FAIL - stack $NAME: the images do not work together" >&2
  exit 1
fi
