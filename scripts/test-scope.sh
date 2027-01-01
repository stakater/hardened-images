#!/usr/bin/env bash
# Whether an image's test can collide with another test on the OpenShift test
# cluster (story P.2l, ADR-007 rev 8 rules 5 and 7):
#   scripts/test-scope.sh <image dir>          namespaced, scoped or serial
#   scripts/test-scope.sh --locks <image dir>  the options for cluster-lock.sh
#
# Derived from the facts, never written 148 times:
#   scoped      its test declares CRD groups (smoke/crd-groups.txt), it is a
#               Crossplane package (kind: xpkg), it deploys a chart (charts:),
#               or smoke/*.yaml, smoke/deploy.sh, smoke/cleanup.sh or
#               functional/ names a cluster-scoped kind (CLUSTER_KINDS below);
#   namespaced  otherwise.
# image.yaml test.cluster may declare a more careful value (serial, or scoped
# for a namespaced one), never a less careful one: that fails here and in
# check-image rule 44.
#
# --locks: serial, nothing (the whole cluster, alone); namespaced, --shared;
# scoped, --shared and one --group per declared group, each reduced to the
# shortest group any image declares that it equals or ends with ".<group>"
# (so aws.m.upbound.io and upbound.io share one lock). A derivation that
# misses a cluster-scoped kind is still safe: a namespaced test runs with a
# ServiceAccount that can write nothing outside its project (rule 6).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

usage() {
  echo "usage: test-scope.sh [--locks] <image dir>" >&2
  exit 2
}
LOCKS=""
[ "${1:-}" != --locks ] || {
  LOCKS=1
  shift
}
[ $# = 1 ] && [ -f "$1/image.yaml" ] || usage
DIR=${1%/}
ROOT=$(cd "$(dirname "$0")/.." && pwd)

# The kinds a test may name that live outside its project.
CLUSTER_KINDS='ClusterRole|ClusterRoleBinding|CustomResourceDefinition|ValidatingWebhookConfiguration|MutatingWebhookConfiguration|ValidatingAdmissionPolicy|ValidatingAdmissionPolicyBinding|APIService|Namespace|PersistentVolume|StorageClass|VolumeSnapshotClass|CSIDriver|PriorityClass|RuntimeClass|IngressClass|GatewayClass|SecurityContextConstraints|ClusterIssuer|ClusterSecretStore|ClusterPolicy|ClusterImagePolicy'

# TEST_SCOPE_JSON: image.yaml already read as JSON (check-image.sh).
json=${TEST_SCOPE_JSON:-}
[ -n "$json" ] || json=$("$ROOT/scripts/yaml-to-json.sh" "$DIR/image.yaml") || {
  echo "test-scope: cannot read $DIR/image.yaml" >&2
  exit 1
}
declared=$(jq -r '.test.cluster // ""' <<<"$json")
case "$declared" in "" | namespaced | scoped | serial) ;; *)
  echo "test-scope: $DIR: test.cluster must be namespaced, scoped or serial, not '$declared'" >&2
  exit 1
  ;;
esac

groups_of() { # <image dir>: its declared CRD groups, one per line
  [ -f "$1/smoke/crd-groups.txt" ] || return 0
  sed 's/#.*//' "$1/smoke/crd-groups.txt" | awk 'NF { print $1 }'
}

why=""
[ -z "$(groups_of "$DIR")" ] || why="it declares CRD groups"
[ -n "$why" ] || [ "$(jq -r '.kind // ""' <<<"$json")" != xpkg ] || why="it is a Crossplane package"
[ -n "$why" ] || [ "$(jq -r '(.charts // []) | length' <<<"$json")" = 0 ] || why="it deploys a chart"
if [ -z "$why" ]; then
  files=$(find "$DIR/smoke" "$DIR/functional" -type f \( -name '*.yaml' -o -name '*.yml' -o -name '*.sh' -o -name '*.bats' \) 2>/dev/null || true)
  # shellcheck disable=SC2086 # one path per line, none with a space
  hit=$([ -z "$files" ] || grep -lE "(^|[^A-Za-z])($CLUSTER_KINDS)([^A-Za-z]|$)" $files 2>/dev/null | head -n 1 || true)
  [ -z "$hit" ] || why="${hit#"$DIR"/} names a cluster-scoped kind"
fi
derived=namespaced
[ -z "$why" ] || derived=scoped

rank() { case "$1" in namespaced) echo 0 ;; scoped) echo 1 ;; serial) echo 2 ;; esac }
scope=$derived
if [ -n "$declared" ]; then
  if [ "$(rank "$declared")" -lt "$(rank "$derived")" ]; then
    echo "test-scope: $DIR declares test.cluster: $declared, less careful than its test is ($derived: $why)" >&2
    exit 1
  fi
  scope=$declared
fi

if [ -z "$LOCKS" ]; then
  echo "$scope"
  exit 0
fi
case "$scope" in
  serial) exit 0 ;;
  namespaced)
    echo --shared
    exit 0
    ;;
esac
# Every group any image declares, to reduce each of ours to the shortest.
all=$(for d in "$ROOT"/images/*/; do groups_of "${d%/}"; done | sort -u)
out="--shared"
for g in $(groups_of "$DIR" | sort -u); do
  best=$g
  for a in $all; do
    if { [ "$g" = "$a" ] || [[ "$g" == *".$a" ]]; } && [ "${#a}" -lt "${#best}" ]; then best=$a; fi
  done
  case " $out " in *" --group $best "*) ;; *) out="$out --group $best" ;; esac
done
echo "$out"
