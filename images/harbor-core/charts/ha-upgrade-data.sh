#!/usr/bin/env bash
# upgradeData of the harbor-ha scenario (story C.4 case 5, check-image rule 36;
# scripts/chart-deploy.sh runs it):
#   write  after charts/harbor's published earlier version is up with the image
#          under test: an image is pushed with crane to the project library,
#          and its digest kept in the ConfigMap harbor-upgrade-data;
#   check  after helm upgrade to the chart under test: with the admin password
#          read again from the chart's Secret (its lookup must keep it), that
#          tag still has that digest, and crane validate --remote pulls every
#          blob (from the S3 store, through the database's record of it) and
#          checks it against its digest.
# Gets TEST_NAMESPACE, CHART_RELEASE, TEST_TIMEOUT, TEST_RUN_AS_USER and the
# pins of tools.env. Every name it makes is in the namespace.
set -Eeuo pipefail

ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
# shellcheck source=scripts/lib.sh
. "$ROOT/scripts/lib.sh"
load_image_pins "$ROOT/images/harbor-core"

STEP=${1:?usage: ha-upgrade-data.sh write|check}
NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
RELEASE=${CHART_RELEASE:?CHART_RELEASE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
UID_=${TEST_RUN_AS_USER:-}
CRANE=${CRANE_IMAGE:?CRANE_IMAGE must be set (tools.env)}
UBI=${UBI_MINIMAL_IMAGE:?UBI_MINIMAL_IMAGE must be set (tools.env)}
REG=$RELEASE-core:80
TAG=$REG/library/upgrade-data:1

pw=$(kubectl -n "$NS" get secret "$RELEASE-internal" -o jsonpath='{.data.HARBOR_ADMIN_PASSWORD}' | base64 -d)
[ -n "$pw" ] || {
  echo "upgrade data: no admin password in the Secret $RELEASE-internal" >&2
  exit 1
}
jq -n --arg reg "$REG" --arg auth "$(printf 'admin:%s' "$pw" | base64 | tr -d '\n')" '{
  apiVersion: "v1", kind: "Secret", metadata: { name: "harbor-upgrade-login" },
  stringData: { "config.json": ({ auths: { ($reg): { auth: $auth } } } | tojson) } }' |
  kubectl -n "$NS" apply -f - >/dev/null

# crane_pod <name> <steps JSON: [[name, crane args...], ...]>: each step a
# crane init container, in order, logged in as admin; 0 only if all succeed.
crane_pod() {
  local name=$1 steps=$2 phase deadline
  kubectl -n "$NS" delete pod "$name" --ignore-not-found --wait=true --timeout=90s >/dev/null 2>&1 || true
  jq -n --arg name "$name" --arg crane "$CRANE" --arg ubi "$UBI" --arg uid "$UID_" --argjson steps "$steps" '
    def sc: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } };
    def mounts: [ { name: "work", mountPath: "/work" }, { name: "login", mountPath: "/login", readOnly: true } ];
    { apiVersion: "v1", kind: "Pod", metadata: { name: $name },
      spec: {
        restartPolicy: "Never", automountServiceAccountToken: false, enableServiceLinks: false,
        securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
          + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
        volumes: [ { name: "work", emptyDir: {} }, { name: "login", secret: { secretName: "harbor-upgrade-login" } } ],
        initContainers: (
          [ { name: "layer", image: $ubi, imagePullPolicy: "IfNotPresent", securityContext: sc, volumeMounts: mounts,
              command: [ "/bin/sh", "-c", "head -c 2048 /dev/zero >/work/layer.tar" ] } ]
          + [ $steps[] | { name: .[0], image: $crane, imagePullPolicy: "IfNotPresent", securityContext: sc, volumeMounts: mounts,
              env: [ { name: "DOCKER_CONFIG", value: "/login" } ], args: (["--insecure"] + .[1:]) } ]),
        containers: [ { name: "done", image: $ubi, imagePullPolicy: "IfNotPresent", securityContext: sc, command: [ "true" ] } ] } }' |
    kubectl -n "$NS" apply -f - >/dev/null || return 1
  deadline=$(($(date +%s) + TIMEOUT * 2))
  while :; do
    phase=$(kubectl -n "$NS" get pod "$name" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    case "$phase" in Succeeded | Failed) break ;; esac
    [ "$(date +%s)" -lt "$deadline" ] || break
    sleep 2
  done
  [ "$phase" = Succeeded ]
}
step_digest() { kubectl -n "$NS" logs "$1" -c "$2" 2>&1 | grep -o 'sha256:[0-9a-f]\{64\}' | tail -n 1; }
step_log() { kubectl -n "$NS" logs "$1" -c "$2" 2>&1 | tail -n 5; }

case "$STEP" in
  write)
    crane_pod harbor-upgrade-write "$(jq -cn --arg t "$TAG" '[["push", "append", "-f", "/work/layer.tar", "-t", $t]]')" || {
      echo "upgrade data: the push to $TAG failed: $(step_log harbor-upgrade-write push)" >&2
      exit 1
    }
    d=$(step_digest harbor-upgrade-write push)
    [ -n "$d" ] || {
      echo "upgrade data: the push to $TAG printed no digest" >&2
      exit 1
    }
    kubectl -n "$NS" create configmap harbor-upgrade-data --from-literal=digest="$d" --dry-run=client -o yaml | kubectl -n "$NS" apply -f - >/dev/null
    kubectl -n "$NS" delete pod harbor-upgrade-write --ignore-not-found --wait=false >/dev/null 2>&1 || true
    echo "ok   - before the upgrade: $TAG pushed as $d"
    ;;
  check)
    want=$(kubectl -n "$NS" get configmap harbor-upgrade-data -o jsonpath='{.data.digest}')
    [ -n "$want" ] || {
      echo "upgrade data: no digest kept before the upgrade (ConfigMap harbor-upgrade-data)" >&2
      exit 1
    }
    crane_pod harbor-upgrade-check "$(jq -cn --arg t "$TAG" '[["digest", "digest", $t], ["pull", "validate", "--remote", $t]]')" || {
      echo "upgrade data: after the upgrade $TAG does not pull: digest: $(step_log harbor-upgrade-check digest) | pull: $(step_log harbor-upgrade-check pull)" >&2
      exit 1
    }
    got=$(step_digest harbor-upgrade-check digest)
    kubectl -n "$NS" delete pod harbor-upgrade-check --ignore-not-found --wait=false >/dev/null 2>&1 || true
    [ "$got" = "$want" ] || {
      echo "upgrade data: after the upgrade $TAG is '$got', it was pushed as $want" >&2
      exit 1
    }
    echo "ok   - after the upgrade: $TAG is still $want, and every blob pulls and matches"
    ;;
  *)
    echo "usage: ha-upgrade-data.sh write|check" >&2
    exit 2
    ;;
esac
