#!/usr/bin/env bash
# Deploy Mimir for the smoke test (scripts/smoke-test.sh).
#
# Mimir needs a configuration file and writable directories, so it cannot use
# the generic smoke pod. This runs it as one pod named "mimir" under
# restricted pod security: non-root, a read-only root filesystem, no
# capabilities. Its configuration (a ConfigMap, at /etc/mimir) is upstream's
# demo configuration (docs/configurations/demo.yaml at mimir-3.2.7), made to
# keep everything under /data, a volume (the ruler's directory too, which the
# demo leaves at its default under the working directory): -target=all, every component in one
# process, with filesystem storage, one replica per series, and no usage
# statistics sent to Grafana. A Service "mimir" in front of it lets the
# functional test's clients reach it.
#
# Passes when the pod is Ready, which means Mimir answers /ready, and has not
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
# can stop Mimir, start it again and ask for what it stored before.
kubectl -n "$NS" apply -f - >/dev/null <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata:
  name: mimir-config
data:
  mimir.yaml: |
    multitenancy_enabled: false
    usage_stats:
      enabled: false
    server:
      http_listen_port: 8080
    activity_tracker:
      filepath: /data/metrics-activity.log
    blocks_storage:
      backend: filesystem
      bucket_store:
        sync_dir: /data/tsdb-sync
      filesystem:
        dir: /data/blocks
      tsdb:
        dir: /data/tsdb
    compactor:
      data_dir: /data/compactor
      sharding_ring:
        kvstore:
          store: memberlist
    distributor:
      ring:
        instance_addr: 127.0.0.1
        kvstore:
          store: memberlist
    ingester:
      ring:
        instance_addr: 127.0.0.1
        kvstore:
          store: memberlist
        replication_factor: 1
    # Mimir's default is ./data-ruler/, under the working directory (/),
    # which is read-only (seen in CI, 2026-12-20).
    ruler:
      rule_path: /data/ruler
    ruler_storage:
      backend: filesystem
      filesystem:
        dir: /data/rules
    store_gateway:
      sharding_ring:
        replication_factor: 1
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: mimir-data
spec:
  accessModes: [ReadWriteOnce]
  resources:
    requests:
      storage: 1Gi
---
apiVersion: v1
kind: Service
metadata:
  name: mimir
spec:
  selector:
    app.kubernetes.io/name: mimir
  ports:
    - name: http
      port: 8080
      targetPort: 8080
YAML

# fsGroup only with a fixed UID (kind): OpenShift's restricted-v2 assigns its own
# and rejects 0 (seen 2026-12-04, Prometheus).
jq -n --arg image "$IMAGE" --arg uid "$uid" --argjson init "$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)" '{
  apiVersion: "v1", kind: "Pod",
  metadata: { name: "mimir", labels: { "app.kubernetes.io/name": "mimir", "stakater.com/no-internet": "true" } },
  spec: {
    restartPolicy: "Never",
    automountServiceAccountToken: false,
    securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
      + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), fsGroup: 0 } end)),
    initContainers: $init,
    containers: [ {
      name: "mimir", image: $image, imagePullPolicy: "IfNotPresent",
      args: [ "-config.file=/etc/mimir/mimir.yaml" ],
      ports: [ { containerPort: 8080 } ],
      securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
      readinessProbe: { httpGet: { path: "/ready", port: 8080 }, periodSeconds: 3, failureThreshold: 60 },
      volumeMounts: [
        { name: "config", mountPath: "/etc/mimir", readOnly: true },
        { name: "data", mountPath: "/data" }
      ]
    } ],
    volumes: [
      { name: "config", configMap: { name: "mimir-config" } },
      { name: "data", persistentVolumeClaim: { claimName: "mimir-data" } }
    ]
  }
}' | kubectl -n "$NS" apply -f - >/dev/null
echo "ok   - pod admitted under restricted pod security"

# Poll, so a container that exits is reported at once and not after the timeout.
# Mimir answers /ready only once its ingester has joined its ring, some 15
# seconds after it starts (seen on a build of mimir-3.2.7, 2026-12-20).
deadline=$(($(date +%s) + TIMEOUT * 2))
while :; do
  ready=$(kubectl -n "$NS" get pod mimir -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  phase=$(kubectl -n "$NS" get pod mimir -o jsonpath='{.status.phase}' 2>/dev/null || true)
  [ "$ready" = "True" ] && break
  case "$phase" in Failed | Succeeded)
    echo "deploy: Mimir exited before becoming ready (phase $phase)" >&2
    kubectl -n "$NS" logs mimir -c mimir --tail=20 >&2 || true
    exit 1
    ;;
  esac
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "deploy: Mimir did not answer /ready within $((TIMEOUT * 2))s" >&2
    kubectl -n "$NS" logs mimir -c mimir --tail=20 >&2 || true
    exit 1
  fi
  sleep 3
done
echo "ok   - Mimir answers /ready (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities)"

restarts=$(kubectl -n "$NS" get pod mimir -o jsonpath='{.status.containerStatuses[?(@.name=="mimir")].restartCount}')
[ "$restarts" = "0" ] || {
  echo "deploy: Mimir restarted ($restarts)" >&2
  exit 1
}
echo "ok   - no restarts"
