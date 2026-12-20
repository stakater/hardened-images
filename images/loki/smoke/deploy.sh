#!/usr/bin/env bash
# Deploy Loki for the smoke test (scripts/smoke-test.sh).
#
# Loki keeps its index, chunks and write-ahead log under /loki, so it cannot
# use the generic smoke pod, which has no writable path. This runs it as one
# pod named "loki" under restricted pod security: non-root, a read-only root
# filesystem, no capabilities, and a volume at /loki. It uses the image's own
# command and configuration file (upstream's cmd/loki/loki-docker-config.yaml):
# -target=all, every component in one process, with filesystem storage. A
# Service "loki" in front of it lets the functional test's client reach it.
#
# Passes when the pod is Ready, which means Loki answers /ready, and has not
# restarted.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
uid=${TEST_RUN_AS_USER:-}

# The image starts only once the pod has no route to the internet
# (scripts/smoke-test.sh hands over the init container that waits for that).
init=${TEST_NO_INTERNET_INIT:-}
# The data directory is a volume that outlives the pod, so the functional test
# can stop Loki, start it again and ask for what it stored before.
kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: loki-data
spec:
  accessModes: [ReadWriteOnce]
  resources:
    requests:
      storage: 1Gi
---
apiVersion: v1
kind: Service
metadata:
  name: loki
spec:
  selector:
    app.kubernetes.io/name: loki
  ports:
    - name: http
      port: 3100
      targetPort: 3100
YAML

# fsGroup only with a fixed UID (kind): OpenShift's restricted-v2 assigns its own
# and rejects 0 (seen 2026-12-04, Prometheus).
jq -n --arg image "$IMAGE" --arg uid "$uid" --argjson init "$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)" '{
  apiVersion: "v1", kind: "Pod",
  metadata: { name: "loki", labels: { "app.kubernetes.io/name": "loki", "stakater.com/no-internet": "true" } },
  spec: {
    restartPolicy: "Never",
    automountServiceAccountToken: false,
    securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
      + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), fsGroup: 0 } end)),
    initContainers: $init,
    containers: [ {
      name: "loki", image: $image, imagePullPolicy: "IfNotPresent",
      ports: [ { containerPort: 3100 } ],
      securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
      readinessProbe: { httpGet: { path: "/ready", port: 3100 }, periodSeconds: 3, failureThreshold: 60 },
      volumeMounts: [ { name: "data", mountPath: "/loki" } ]
    } ],
    volumes: [ { name: "data", persistentVolumeClaim: { claimName: "loki-data" } } ]
  }
}' | kubectl -n "$NS" apply -f - >/dev/null
echo "ok   - pod admitted under restricted pod security"

# Poll, so a container that exits is reported at once and not after the timeout.
# Loki answers /ready only some 15 seconds after its ingester has joined its ring.
deadline=$(($(date +%s) + TIMEOUT * 2))
while :; do
  ready=$(kubectl -n "$NS" get pod loki -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  phase=$(kubectl -n "$NS" get pod loki -o jsonpath='{.status.phase}' 2>/dev/null || true)
  [ "$ready" = "True" ] && break
  case "$phase" in Failed | Succeeded)
    echo "deploy: Loki exited before becoming ready (phase $phase)" >&2
    kubectl -n "$NS" logs loki --tail=20 >&2 || true
    exit 1
    ;;
  esac
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "deploy: Loki did not answer /ready within $((TIMEOUT * 2))s" >&2
    kubectl -n "$NS" logs loki --tail=20 >&2 || true
    exit 1
  fi
  sleep 3
done
echo "ok   - Loki answers /ready (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities)"

restarts=$(kubectl -n "$NS" get pod loki -o jsonpath='{.status.containerStatuses[0].restartCount}')
[ "$restarts" = "0" ] || {
  echo "deploy: Loki restarted ($restarts)" >&2
  exit 1
}
echo "ok   - no restarts"
