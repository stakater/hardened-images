#!/usr/bin/env bash
# Deploy Tempo for the smoke test (scripts/smoke-test.sh).
#
# Tempo needs a configuration file, which its image (like upstream's) does not
# carry, and keeps its write-ahead logs and blocks under /var/tempo, so it
# cannot use the generic smoke pod, which has neither. This runs it as one pod
# named "tempo" under restricted pod security: non-root, a read-only root
# filesystem, no capabilities, its configuration from a ConfigMap and a volume
# at /var/tempo. It runs -target=all, every component in one process, with
# local storage, as upstream's example/docker-compose/single-binary does, and
# receives spans over OTLP (gRPC 4317, HTTP 4318) and Zipkin (9411). A Service
# "tempo" in front of it lets the functional test's client reach it.
#
# Passes when the pod is Ready, which means Tempo answers /ready, and has not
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
# can stop Tempo, start it again and ask for what it stored before. The
# receivers listen on every address: the collector's default is localhost.
# usage_report off: the pod has no route to stats.grafana.org.
kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: ConfigMap
metadata:
  name: tempo-config
data:
  tempo.yaml: |
    stream_over_http_enabled: true
    server:
      http_listen_port: 3200
    distributor:
      receivers:
        otlp:
          protocols:
            grpc:
              endpoint: "0.0.0.0:4317"
            http:
              endpoint: "0.0.0.0:4318"
        zipkin:
          endpoint: "0.0.0.0:9411"
    storage:
      trace:
        backend: local
        wal:
          path: /var/tempo/wal
        local:
          path: /var/tempo/blocks
    usage_report:
      reporting_enabled: false
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: tempo-data
spec:
  accessModes: [ReadWriteOnce]
  resources:
    requests:
      storage: 1Gi
---
apiVersion: v1
kind: Service
metadata:
  name: tempo
spec:
  selector:
    app.kubernetes.io/name: tempo
  ports:
    - name: http
      port: 3200
      targetPort: 3200
    - name: otlp-grpc
      port: 4317
      targetPort: 4317
    - name: otlp-http
      port: 4318
      targetPort: 4318
    - name: zipkin
      port: 9411
      targetPort: 9411
YAML

init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)
# fsGroup only with a fixed UID (kind): OpenShift's restricted-v2 assigns its own
# and rejects 0 (seen 2026-12-04, Prometheus).
jq -n --arg image "$IMAGE" --arg uid "$uid" --argjson init "$init_list" '{
  apiVersion: "v1", kind: "Pod",
  metadata: { name: "tempo", labels: { "app.kubernetes.io/name": "tempo", "stakater.com/no-internet": "true" } },
  spec: {
    restartPolicy: "Never",
    automountServiceAccountToken: false,
    securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
      + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), fsGroup: 0 } end)),
    initContainers: $init,
    containers: [ {
      name: "tempo", image: $image, imagePullPolicy: "IfNotPresent",
      args: [ "-target=all", "-config.file=/etc/tempo/tempo.yaml" ],
      ports: [ { containerPort: 3200 }, { containerPort: 4317 }, { containerPort: 4318 }, { containerPort: 9411 } ],
      securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
      readinessProbe: { httpGet: { path: "/ready", port: 3200 }, periodSeconds: 3, failureThreshold: 60 },
      volumeMounts: [
        { name: "config", mountPath: "/etc/tempo", readOnly: true },
        { name: "data", mountPath: "/var/tempo" }
      ]
    } ],
    volumes: [
      { name: "config", configMap: { name: "tempo-config" } },
      { name: "data", persistentVolumeClaim: { claimName: "tempo-data" } }
    ]
  }
}' | kubectl -n "$NS" apply -f - >/dev/null
echo "ok   - pod admitted under restricted pod security"

# Poll, so a container that exits is reported at once and not after the timeout.
# Tempo answers /ready some 15 to 25 seconds after it starts (seen on a build
# of v3.1.2, 2026-12-20).
deadline=$(($(date +%s) + TIMEOUT * 2))
while :; do
  ready=$(kubectl -n "$NS" get pod tempo -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  phase=$(kubectl -n "$NS" get pod tempo -o jsonpath='{.status.phase}' 2>/dev/null || true)
  [ "$ready" = "True" ] && break
  case "$phase" in Failed | Succeeded)
    echo "deploy: Tempo exited before becoming ready (phase $phase)" >&2
    kubectl -n "$NS" logs tempo -c tempo --tail=20 >&2 || true
    exit 1
    ;;
  esac
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "deploy: Tempo did not answer /ready within $((TIMEOUT * 2))s" >&2
    kubectl -n "$NS" logs tempo -c tempo --tail=20 >&2 || true
    exit 1
  fi
  sleep 3
done
echo "ok   - Tempo answers /ready (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities)"

restarts=$(kubectl -n "$NS" get pod tempo -o jsonpath='{.status.containerStatuses[0].restartCount}')
[ "$restarts" = "0" ] || {
  echo "deploy: Tempo restarted ($restarts)" >&2
  exit 1
}
echo "ok   - no restarts"
