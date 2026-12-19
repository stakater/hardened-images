#!/usr/bin/env bash
# Deploy Prometheus for the smoke test (scripts/smoke-test.sh).
#
# Prometheus keeps its time series in a data directory, so it cannot use the
# generic smoke pod, which has no writable path. This runs it as one pod named
# "prometheus" under restricted pod security: non-root, a read-only root
# filesystem, no capabilities, and a volume for the data directory. It uses
# the configuration file in the image, which makes it scrape itself.
#
# Passes when the pod is Ready, which means Prometheus answers /-/ready, and
# has not restarted.
#
# For the upgrade test (functional/upgrade.bats, T.2 step 2):
# PROMETHEUS_SMOKE_NAME names the pod (default prometheus) and its claim
# <name>-data, and PROMETHEUS_CONFIG, if set, names a ConfigMap mounted over
# /etc/prometheus in place of the configuration file in the image.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
uid=${TEST_RUN_AS_USER:-}
NAME=${PROMETHEUS_SMOKE_NAME:-prometheus}
CONFIG=${PROMETHEUS_CONFIG:-}

# The image starts only once the pod has no route to the internet
# (scripts/smoke-test.sh hands over the init container that waits for that).
init=${TEST_NO_INTERNET_INIT:-}
# The data directory is a volume that outlives the pod, so the functional test
# can stop Prometheus, start it again and ask for what it stored before.
kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: $NAME-data
spec:
  accessModes: [ReadWriteOnce]
  resources:
    requests:
      storage: 1Gi
YAML

# fsGroup only with a fixed UID (kind): OpenShift's restricted-v2 assigns its own
# and rejects 0 (seen 2026-12-04).
jq -n --arg name "$NAME" --arg config "$CONFIG" --arg image "$IMAGE" --arg uid "$uid" --argjson init "$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)" '{
  apiVersion: "v1", kind: "Pod",
  metadata: { name: $name, labels: { "app.kubernetes.io/name": "prometheus", "stakater.com/no-internet": "true" } },
  spec: {
    restartPolicy: "Never",
    automountServiceAccountToken: false,
    securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
      + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), fsGroup: 0 } end)),
    initContainers: $init,
    containers: [ {
      name: "prometheus", image: $image, imagePullPolicy: "IfNotPresent",
      ports: [ { containerPort: 9090 } ],
      securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
      readinessProbe: { httpGet: { path: "/-/ready", port: 9090 }, periodSeconds: 3, failureThreshold: 60 },
      volumeMounts: ([ { name: "data", mountPath: "/prometheus" } ]
        + (if $config == "" then [] else [ { name: "config", mountPath: "/etc/prometheus", readOnly: true } ] end))
    } ],
    volumes: ([ { name: "data", persistentVolumeClaim: { claimName: ($name + "-data") } } ]
      + (if $config == "" then [] else [ { name: "config", configMap: { name: $config } } ] end))
  }
}' | kubectl -n "$NS" apply -f - >/dev/null
echo "ok   - pod admitted under restricted pod security"

# Poll, so a container that exits is reported at once and not after the timeout.
deadline=$(($(date +%s) + TIMEOUT * 2))
while :; do
  ready=$(kubectl -n "$NS" get pod "$NAME" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  phase=$(kubectl -n "$NS" get pod "$NAME" -o jsonpath='{.status.phase}' 2>/dev/null || true)
  [ "$ready" = "True" ] && break
  case "$phase" in Failed | Succeeded)
    echo "deploy: Prometheus exited before becoming ready (phase $phase)" >&2
    exit 1
    ;;
  esac
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "deploy: Prometheus did not answer /-/ready within $((TIMEOUT * 2))s" >&2
    exit 1
  fi
  sleep 3
done
echo "ok   - Prometheus answers /-/ready (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities)"

restarts=$(kubectl -n "$NS" get pod "$NAME" -o jsonpath='{.status.containerStatuses[0].restartCount}')
[ "$restarts" = "0" ] || {
  echo "deploy: Prometheus restarted ($restarts)" >&2
  exit 1
}
echo "ok   - no restarts"
