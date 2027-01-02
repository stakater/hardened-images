#!/usr/bin/env bash
# Payload and upgrade tests (ADR-010 decision 10, story T.2):
#   scripts/e2e.sh [go test arguments, for example -run TestCloudNativePG]
#
# Creates a throwaway kind cluster, runs `go test` for tests/e2e inside
# GO_IMAGE (tools.env) on kind's network, and deletes the cluster. The same
# on a laptop and in CI (.github/workflows/e2e.yaml). The tests take their
# images from the approved list (approved/images.yaml) and their fixtures from
# tools.env (POSTGRESQL_IMAGE, ...).
#
# E2E_IMAGE_<NAME> overrides an approved image, only to show a test fails
# against a broken one. E2E_CLUSTER names the cluster (default: a name no
# other run uses, run_name in lib.sh, printed at the start); E2E_KEEP=1 keeps
# it afterwards. Only a cluster this run created is deleted; one of that name
# already there is another run's, and the run fails (SA-10722).
#
# charts/redis's nightly suite (story C.3 step 5, tests/e2e/redis_*_test.go)
# needs several nodes: E2E_WORKERS=<n> adds that many workers to the cluster.
# Every run mounts the engine's GHCR login into each node when it is in plain
# auths (as scripts/smoke-kind.sh does; E2E_REGISTRY_AUTH names another
# file), on the pinned KIND_NODE_IMAGE, so the kubelet can pull the private
# factory images; without one the pulls are anonymous and fail. The chart is rendered here, with
# the pinned Helm, once per namespace the Redis tests use (REDIS_RENDER_DIR in
# the test container): its defaults, plus the users Secret the tests make.
# E2E_REDIS_VALUES=<values file in this repository> adds a values file, only
# to show a scenario fails against a broken setup (tests/e2e/testdata/).
# E2E_TIMEOUT is go test's -timeout (default 45m).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CLUSTER=${E2E_CLUSTER:-$(run_name e2e)}
command -v kind >/dev/null || {
  echo "e2e: kind is required" >&2
  exit 1
}

work=$(mktemp -d)
created=""
cleanup() {
  [ -z "$created" ] || [ -n "${E2E_KEEP:-}" ] || kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

kind_name_free "$CLUSTER" E2E_CLUSTER

# The chart's renders for the Redis tests: one per namespace, since the pods'
# stable names carry it (charts/redis/chart/templates/_helpers.tpl).
mkdir "$work/redis"
values=()
if [ -n "${E2E_REDIS_VALUES:-}" ]; then
  [ -f "$ROOT/$E2E_REDIS_VALUES" ] || {
    echo "e2e: E2E_REDIS_VALUES=$E2E_REDIS_VALUES is not a file in this repository" >&2
    exit 1
  }
  values=(-f "/work/$E2E_REDIS_VALUES")
  echo "e2e: the Redis chart rendered with $E2E_REDIS_VALUES (a red run)" >&2
fi
for ns in redis-failover redis-partition redis-durability redis-upgrade; do
  "$ENGINE" run --rm -v "$ROOT:/work:ro" -w /work "$HELM_IMAGE" template redis charts/redis/chart \
    --namespace "$ns" --skip-tests --set auth.existingSecret=e2e-redis-users ${values[@]+"${values[@]}"} >"$work/redis/$ns.yaml"
done

config=()
WORKERS=${E2E_WORKERS:-0}
case "$WORKERS" in '' | *[!0-9]*)
  echo "e2e: E2E_WORKERS must be a number, not $WORKERS" >&2
  exit 1
  ;;
esac
# Every factory image is private (ADR-002 rev 23): the nodes pull with the
# engine's GHCR login, whatever the number of workers.
AUTH=${E2E_REGISTRY_AUTH:-${DOCKER_CONFIG:-$HOME/.docker}/config.json}
mount=""
if [ -f "$AUTH" ] && jq -e '(.credsStore // .credHelpers) == null and ((.auths["ghcr.io"].auth // "") != "")' "$AUTH" >/dev/null 2>&1; then
  mount=$(printf '  extraMounts:\n  - containerPath: /var/lib/kubelet/config.json\n    hostPath: %s\n' "$AUTH")
  echo "e2e: the nodes pull from GHCR with the engine's login ($AUTH)" >&2
fi
if [ "$WORKERS" -gt 0 ] || [ -n "$mount" ]; then
  {
    printf 'kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\nnodes:\n- role: control-plane\n'
    [ -z "$mount" ] || printf '%s\n' "$mount"
    i=0
    while [ "$i" -lt "$WORKERS" ]; do
      printf -- '- role: worker\n'
      [ -z "$mount" ] || printf '%s\n' "$mount"
      i=$((i + 1))
    done
  } >"$work/kind.yaml"
  config=(--config "$work/kind.yaml" --image "$KIND_NODE_IMAGE")
fi

echo "e2e: cluster $CLUSTER" >&2
created=1
kind create cluster --name "$CLUSTER" ${config[@]+"${config[@]}"} --wait 180s >/dev/null
kind get kubeconfig --internal --name "$CLUSTER" >"$work/kubeconfig"

# E2E_FIXTURE=<script in this repository>: run on this machine before the
# tests, against the cluster from outside (KUBECONFIG), with the pinned Helm
# (HELM), for a suite whose setup needs helm and the host's network (Harbor's:
# the operators and charts of tests/e2e/harbor/fixture.sh, story C.4 step 6).
# A fixture that fails fails the run.
if [ -n "${E2E_FIXTURE:-}" ]; then
  [ -x "$ROOT/$E2E_FIXTURE" ] || {
    echo "e2e: E2E_FIXTURE=$E2E_FIXTURE is not an executable file in this repository" >&2
    exit 1
  }
  kind get kubeconfig --name "$CLUSTER" >"$work/kubeconfig-host"
  if [ "$(uname -s)" = Linux ]; then
    mkdir -p "$work/bin" && pinned_helm "$work/bin" && helm_bin="$work/bin/helm"
  else
    helm_bin=$(command -v helm) || {
      echo "e2e: helm is required for E2E_FIXTURE" >&2
      exit 1
    }
  fi
  echo "e2e: fixture $E2E_FIXTURE" >&2
  KUBECONFIG="$work/kubeconfig-host" HELM="$helm_bin" "$ROOT/$E2E_FIXTURE"
fi

# Only the environment the tests read is passed in.
envs=(-e KUBECONFIG=/kubeconfig -e REDIS_RENDER_DIR=/redis -e GOTOOLCHAIN=local -e "POSTGRESQL_IMAGE=$POSTGRESQL_IMAGE" -e "UBI_MINIMAL_IMAGE=$UBI_MINIMAL_IMAGE")
while IFS= read -r v; do
  envs+=(-e "$v")
done < <(env | grep -E '^E2E_IMAGE_[A-Z0-9_]+=' || true)

"$ENGINE" run --rm --network kind -v "$ROOT:/work:ro" -v "$work/kubeconfig:/kubeconfig:ro" \
  -v "$work/redis:/redis:ro" -w /work/tests/e2e "${envs[@]}" "$GO_IMAGE" go test -v -timeout "${E2E_TIMEOUT:-45m}" ./... "$@"
