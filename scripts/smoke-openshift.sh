#!/usr/bin/env bash
# Level 2 smoke test: run scripts/smoke-test.sh on OpenShift.
#   scripts/smoke-openshift.sh <image-ref> images/<name>
#
# Runs a published image, by digest, on the OpenShift cluster kubectl points
# at: the smoke test, the functional test, its re-run, the mutation check and,
# given SMOKE_PREVIOUS_IMAGE, the upgrade test, exactly as level 1 runs them on
# kind. The cluster assigns the UID, and every pod must be admitted under the
# restricted-v2 SCC; those of an image that declares a security profile, under
# an SCC the run makes for it (scripts/smoke-test.sh; ADR-010 rev 5).
#
# The cluster is dedicated to these tests and outlives every run; the runner
# is cluster-admin there (ADR-007 rev 6). So by default each run gets a fresh
# project, made with a ProjectRequest and deleted after; what earlier runs
# left is swept first; and the run fails if any cluster-scoped object it
# created is still there after its cleanup, if one that was there before it
# was changed or deleted (rule 1), or if the cluster already has a CRD its
# test installs (rule 2, smoke/crd-groups.txt).
# SMOKE_NAMESPACE=<ns> instead runs in one existing namespace that the
# cluster's owners made (#70's mode), emptied before and after.
#
# SMOKE_PLATFORM_OUT, if set, receives the platform (scripts/platform-info.sh),
# even when the test fails, for the test record and the signed result. It
# must be OpenShift: a run elsewhere is not level 2.
#
# kubectl comes from KUBECTL_IMAGE and helm from HELM_IMAGE (tools.env). Credentials are whatever it
# finds: the pod's service account on the in-cluster runner (given to kubectl
# as a kubeconfig that names its files, so request flags keep it; SA-11006), a
# kubeconfig on a laptop. See docs/planning/p2b-level2-openshift.md.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd)

REF=${1:?usage: smoke-openshift.sh <image-ref> images/<name>}
DIR=${2:?usage: smoke-openshift.sh <image-ref> images/<name>}
# Its own test-fixture pins (images/<name>/test-pins.env, story DX.6).
load_image_pins "$DIR"
SMOKE_TEST=${SMOKE_TEST:-$ROOT/scripts/smoke-test.sh}
CHART_TEST=${CHART_TEST:-$ROOT/scripts/chart-test.sh}
PLATFORM_INFO=${PLATFORM_INFO:-$ROOT/scripts/platform-info.sh}

BIN=$(mktemp -d)
# Stopped from outside (scripts/lib.sh run_with_limit sends SIGTERM to the
# whole process group), the smoke test still cleans the cluster up, with the
# kubectl in $BIN, after this script has had the signal. So a stop keeps $BIN
# (a temporary directory on a throwaway runner) and runs nothing more. Before,
# $BIN went at once, the cleanup found no kubectl and did nothing, and
# cloudnative-pg's CRDs stayed on the shared cluster (run 50738201685), where
# they refused the next run (ADR-007 rev 6, rule 2).
stopped=""
trap '[ -n "$stopped" ] || rm -rf "$BIN"' EXIT
trap 'stopped=1; exit 143' TERM

# The binary from the pinned image, not whatever the machine has.
pinned_kubectl "$BIN" || {
  echo "smoke-openshift: could not get kubectl from $KUBECTL_IMAGE" >&2
  exit 1
}
# helm too: deploy scripts install fixtures' charts, and the runner has none.
pinned_helm "$BIN" || {
  echo "smoke-openshift: could not get helm from $HELM_IMAGE" >&2
  exit 1
}
export PATH="$BIN:$PATH"

# On the in-cluster runner kubectl finds the pod's service account by itself,
# but only while no request flag is given: --request-timeout (and the like)
# turns that off, and kubectl then asks localhost:8080 (cloudnative-pg's Pooler
# test, runs 52234604623 and 52250133188, SA-11006). With no kubeconfig of its
# own, the run gets one that names the service account's files, so every flag
# works. It holds their paths, never the token.
SA=${SMOKE_SERVICE_ACCOUNT_DIR:-/var/run/secrets/kubernetes.io/serviceaccount}
if [ -z "${KUBECONFIG:-}" ] && [ ! -f "$HOME/.kube/config" ] &&
  [ -n "${KUBERNETES_SERVICE_HOST:-}" ] && [ -f "$SA/token" ]; then
  host=$KUBERNETES_SERVICE_HOST
  case "$host" in *:*) host="[$host]" ;; esac
  cat >"$BIN/kubeconfig" <<EOF
apiVersion: v1
kind: Config
clusters:
- name: in-cluster
  cluster:
    server: https://$host:${KUBERNETES_SERVICE_PORT:-443}
    certificate-authority: $SA/ca.crt
users:
- name: runner
  user:
    tokenFile: $SA/token
contexts:
- name: in-cluster
  context:
    cluster: in-cluster
    user: runner
    namespace: $(cat "$SA/namespace" 2>/dev/null || echo default)
current-context: in-cluster
EOF
  export KUBECONFIG="$BIN/kubeconfig"
fi

project=1
[ -z "${SMOKE_NAMESPACE:-}" ] || project=""
rc=0
SMOKE_PROJECT_REQUEST="$project" \
  SMOKE_RUN_AS_USER="" \
  SMOKE_REQUIRE_SCC=restricted-v2 \
  SMOKE_LEFTOVERS=fail \
  "$SMOKE_TEST" "$REF" "$DIR" || rc=$?
# Then the image in each Helm chart it declares (story T.3), on OpenShift too.
SMOKE_PROJECT_REQUEST="$project" SMOKE_RUN_AS_USER="" SMOKE_REQUIRE_SCC=restricted-v2 \
  SMOKE_LEFTOVERS=fail HELM="$BIN/helm" SMOKE_TEST="$SMOKE_TEST" \
  "$CHART_TEST" "$REF" "$DIR" || rc=1

if [ -n "${SMOKE_PLATFORM_OUT:-}" ]; then
  if ! "$PLATFORM_INFO" >"$SMOKE_PLATFORM_OUT"; then
    rm -f "$SMOKE_PLATFORM_OUT"
    echo "FAIL - could not read the platform (the runner needs get on nodes and clusterversions.config.openshift.io, deploy/openshift-runner/)" >&2
    exit 1
  fi
  platform=$(jq -r '.platform' "$SMOKE_PLATFORM_OUT")
  if [ "$platform" != openshift ]; then
    echo "FAIL - this cluster is $platform, not OpenShift: this is not a level 2 run" >&2
    exit 1
  fi
  echo "ok   - ran on OpenShift $(jq -r '."openshift-version"' "$SMOKE_PLATFORM_OUT")"
fi
exit "$rc"
