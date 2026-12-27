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
echo "e2e: cluster $CLUSTER" >&2
created=1
kind create cluster --name "$CLUSTER" --wait 180s >/dev/null
kind get kubeconfig --internal --name "$CLUSTER" >"$work/kubeconfig"

# Only the environment the tests read is passed in.
envs=(-e KUBECONFIG=/kubeconfig -e GOTOOLCHAIN=local -e "POSTGRESQL_IMAGE=$POSTGRESQL_IMAGE" -e "UBI_MINIMAL_IMAGE=$UBI_MINIMAL_IMAGE")
while IFS= read -r v; do
  envs+=(-e "$v")
done < <(env | grep -E '^E2E_IMAGE_[A-Z0-9_]+=' || true)

"$ENGINE" run --rm --network kind -v "$ROOT:/work:ro" -v "$work/kubeconfig:/kubeconfig:ro" \
  -w /work/tests/e2e "${envs[@]}" "$GO_IMAGE" go test -v -timeout 45m ./... "$@"
