#!/usr/bin/env bash
# Deploy prometheus-config-reloader for the smoke test (scripts/smoke-test.sh).
#
# The reloader only does something next to a Prometheus, so this runs one pod
# named "prometheus", as MTO's Prometheus chart does: our own Prometheus
# (PROMETHEUS_IMAGE in tools.env, the approved digest), started with
# --web.enable-lifecycle so it can be asked to reload, and the image under test
# as its sidecar, watching the same configuration volume (a ConfigMap) and
# calling Prometheus's /-/reload when it changes. Under restricted pod
# security: non-root, read-only root filesystems, no capabilities, an emptyDir
# for Prometheus's data.
#
# Passes when both containers are Ready: Prometheus answers /-/ready and the
# reloader answers /healthz.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
PROM=${PROMETHEUS_IMAGE:?PROMETHEUS_IMAGE must be set (tools.env)}
TIMEOUT=${TEST_TIMEOUT:-90}
uid=${TEST_RUN_AS_USER:-}

# The images start only once the pod has no route to the internet
# (scripts/smoke-test.sh hands over the init container that waits for that).
init=${TEST_NO_INTERNET_INIT:-}

# The configuration the functional test changes. It scrapes Prometheus itself.
kubectl -n "$NS" apply -f - >/dev/null <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata:
  name: prometheus-config
data:
  prometheus.yml: |
    global:
      scrape_interval: 15s
    scrape_configs:
      - job_name: prometheus
        static_configs:
          - targets: ["localhost:9090"]
YAML

# fsGroup only with a fixed UID (kind): OpenShift's restricted-v2 assigns its own
# and rejects 0 (seen 2026-12-04).
jq -n --arg image "$IMAGE" --arg prom "$PROM" --arg uid "$uid" --argjson init "$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)" '
  { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } as $restricted
  | {
  apiVersion: "v1", kind: "Pod",
  metadata: { name: "prometheus", labels: { "app.kubernetes.io/name": "prometheus", "stakater.com/no-internet": "true" } },
  spec: {
    automountServiceAccountToken: false,
    securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
      + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), fsGroup: 0 } end)),
    initContainers: $init,
    containers: [
      {
        name: "prometheus", image: $prom, imagePullPolicy: "IfNotPresent",
        args: [ "--config.file=/etc/config/prometheus.yml", "--storage.tsdb.path=/prometheus", "--web.enable-lifecycle" ],
        ports: [ { containerPort: 9090 } ],
        securityContext: $restricted,
        readinessProbe: { httpGet: { path: "/-/ready", port: 9090 }, periodSeconds: 3, failureThreshold: 60 },
        volumeMounts: [ { name: "config", mountPath: "/etc/config", readOnly: true }, { name: "data", mountPath: "/prometheus" } ]
      },
      {
        name: "config-reloader", image: $image, imagePullPolicy: "IfNotPresent",
        args: [ "--watched-dir=/etc/config", "--reload-url=http://127.0.0.1:9090/-/reload", "--listen-address=0.0.0.0:8080" ],
        ports: [ { containerPort: 8080 } ],
        securityContext: $restricted,
        readinessProbe: { httpGet: { path: "/healthz", port: 8080 }, periodSeconds: 3, failureThreshold: 60 },
        volumeMounts: [ { name: "config", mountPath: "/etc/config", readOnly: true } ]
      }
    ],
    volumes: [
      { name: "config", configMap: { name: "prometheus-config" } },
      { name: "data", emptyDir: {} }
    ]
  }
}' | kubectl -n "$NS" apply -f - >/dev/null
echo "ok   - pod admitted under restricted pod security"

if ! kubectl -n "$NS" wait --for=condition=Ready pod/prometheus --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1; then
  echo "deploy: the pod did not become Ready within $((TIMEOUT * 2))s" >&2
  kubectl -n "$NS" get pod prometheus -o jsonpath='{range .status.containerStatuses[*]}{.name}: ready={.ready} restarts={.restartCount} {.state}{"\n"}{end}' >&2 || true
  kubectl -n "$NS" logs prometheus -c config-reloader --tail=10 >&2 || true
  exit 1
fi
echo "ok   - Prometheus answers /-/ready and the reloader /healthz (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities)"
