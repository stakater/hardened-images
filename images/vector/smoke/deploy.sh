#!/usr/bin/env bash
# Deploy Vector for the smoke test (scripts/smoke-test.sh), in the shape of
# SCO's audit pipeline (story L.1):
#
#   http_server (JSON events) -> remap (VRL) -> filter -> aws_s3 sink
#   internal_metrics -> prometheus_exporter
#
# The S3 sink writes to an S3-compatible store in the same namespace: Versity's
# S3 gateway (VERSITYGW_IMAGE, test-pins.env), which keeps each object as a plain
# file, so the functional test reads them back with kubectl exec. The sink has
# end-to-end acknowledgements: the HTTP source answers only once its buffer
# has the events. With a persistent volume (VECTOR_DATA_CLAIM,
# functional/upgrade.bats) that is a disk buffer in Vector's data directory,
# which outlives the pod. Without one it is Vector's default memory buffer,
# and the answer means the events are in the bucket: a disk buffer on an
# emptyDir would outlive nothing, and Vector 0.63's disk buffer can leave the
# last write unread until the next one (vectordotdev/vector#22946, fixed
# after 0.63.0 by #27436), so a test that sends one burst and waits would
# fail at random (SA-10284).
#
# Vector runs under restricted pod security, an arbitrary UID, a read-only
# root filesystem, no capabilities, and no route to the internet.
#
# Environment, besides what the smoke test gives (TEST_NAMESPACE, TEST_IMAGE,
# TEST_TIMEOUT, TEST_RUN_AS_USER, TEST_NO_INTERNET_INIT):
#   VECTOR_SMOKE_NAME   name of the pod and prefix of everything (vector-smoke)
#   VECTOR_DATA_CLAIM   a PersistentVolumeClaim for /var/lib/vector (default:
#                       an emptyDir)
#   VECTOR_PART         all (default), store (the S3 store only) or vector
#                       (the Vector pod only)
# Passes when what it deployed is ready and has not restarted.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
STORE_IMAGE=${VERSITYGW_IMAGE:?VERSITYGW_IMAGE must be set (test-pins.env)}
TIMEOUT=${TEST_TIMEOUT:-90}
uid=${TEST_RUN_AS_USER:-}
NAME=${VECTOR_SMOKE_NAME:-vector-smoke}
CLAIM=${VECTOR_DATA_CLAIM:-}
PART=${VECTOR_PART:-all}
# Test credentials for the throwaway store, not a secret.
KEY=vector-smoke
SECRET=vector-smoke-not-a-secret

pod_spec_base() { # the restricted pod security context, as JSON
  # fsGroup 0 only with a fixed UID (kind): restricted-v2 on OpenShift refuses
  # it, and gives the pod an fsGroup from the range of the namespace itself.
  jq -n --arg uid "$uid" '{ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
    + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), fsGroup: 0 } end)'
}
SC='{ "allowPrivilegeEscalation": false, "readOnlyRootFilesystem": true, "capabilities": { "drop": ["ALL"] } }'

wait_ready() { # <pod>: until Ready; fail at once if it exits
  local pod=$1 deadline=$(($(date +%s) + TIMEOUT * 2)) ready phase
  while :; do
    ready=$(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
    phase=$(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    [ "$ready" = "True" ] && break
    case "$phase" in Failed | Succeeded)
      echo "deploy: pod $pod exited before it became ready (phase $phase)" >&2
      kubectl -n "$NS" logs "$pod" --all-containers --tail=30 >&2 2>/dev/null || true
      return 1
      ;;
    esac
    if [ "$(date +%s)" -ge "$deadline" ]; then
      echo "deploy: pod $pod did not become ready within $((TIMEOUT * 2))s" >&2
      kubectl -n "$NS" logs "$pod" --all-containers --tail=30 >&2 2>/dev/null || true
      return 1
    fi
    sleep 2
  done
  local restarts
  restarts=$(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.status.containerStatuses[*].restartCount}')
  [ "$restarts" = "0" ] || {
    echo "deploy: pod $pod restarted ($restarts)" >&2
    return 1
  }
}

deploy_store() {
  jq -n --arg name "$NAME-s3" --arg image "$STORE_IMAGE" --argjson psc "$(pod_spec_base)" --argjson sc "$SC" \
    --arg key "$KEY" --arg secret "$SECRET" '
    { apiVersion: "v1", kind: "List", items: [
      { apiVersion: "v1", kind: "Service", metadata: { name: $name },
        spec: { selector: { "app.kubernetes.io/name": $name }, ports: [ { name: "s3", port: 7070 } ] } },
      { apiVersion: "v1", kind: "Pod",
        metadata: { name: $name, labels: { "app.kubernetes.io/name": $name } },
        spec: {
          restartPolicy: "Never", automountServiceAccountToken: false, securityContext: $psc,
          containers: [ { name: "s3", image: $image, imagePullPolicy: "IfNotPresent",
            command: [ "/usr/local/bin/versitygw", "--port", ":7070", "--health", "/health", "posix", "--nometa", "/data" ],
            env: [ { name: "ROOT_ACCESS_KEY_ID", value: $key }, { name: "ROOT_SECRET_ACCESS_KEY", value: $secret } ],
            ports: [ { containerPort: 7070 } ],
            readinessProbe: { httpGet: { path: "/health", port: 7070 }, periodSeconds: 2, failureThreshold: 100 },
            securityContext: $sc,
            volumeMounts: [ { name: "data", mountPath: "/data" } ] } ],
          volumes: [ { name: "data", emptyDir: {} } ] } } ] }' | kubectl -n "$NS" apply -f - >/dev/null
  wait_ready "$NAME-s3"
  # The bucket: a directory, for the posix backend.
  kubectl -n "$NS" exec "$NAME-s3" -- mkdir -p /data/audit
  echo "ok   - the S3 store is up, with the bucket 'audit' ($STORE_IMAGE)"
}

deploy_vector() {
  local BUFFER=""
  [ -z "$CLAIM" ] || BUFFER='        buffer:
          type: disk
          max_size: 268435488
          when_full: block'
  # SCO's pipeline shape. Each event names its test run (.run); the sink
  # writes it under that prefix, so runs do not see each other's objects.
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: ConfigMap
metadata:
  name: $NAME-config
data:
  vector.yaml: |
    data_dir: /var/lib/vector
    sources:
      audit_in:
        type: http_server
        address: 0.0.0.0:8080
        decoding:
          codec: json
        framing:
          method: newline_delimited
      vector_metrics:
        type: internal_metrics
    transforms:
      audit_remap:
        type: remap
        inputs: [audit_in]
        source: |
          .pipeline = "stakater-audit"
          .user = upcase(string!(.user))
      audit_filter:
        type: filter
        inputs: [audit_remap]
        condition: '.level != "debug"'
    sinks:
      audit_s3:
        type: aws_s3
        inputs: [audit_filter]
        endpoint: http://$NAME-s3:7070
        region: us-east-1
        bucket: audit
        force_path_style: true
        # A literal prefix first: Vector 0.63 refuses a key template that starts
        # with event data (it confines object keys under a fixed prefix).
        key_prefix: "runs/{{ run }}/"
        filename_extension: json
        compression: none
        encoding:
          codec: json
        framing:
          method: newline_delimited
        auth:
          access_key_id: $KEY
          secret_access_key: $SECRET
        batch:
          timeout_secs: 1
        # The store may be down when Vector starts (upgrade.bats); delivery
        # is what the tests check.
        healthcheck:
          enabled: false
        acknowledgements:
          enabled: true
$BUFFER
      metrics_out:
        type: prometheus_exporter
        inputs: [vector_metrics]
        address: 0.0.0.0:9598
YAML

  local init init_list data
  init=${TEST_NO_INTERNET_INIT:-}
  init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)
  if [ -n "$CLAIM" ]; then
    data=$(jq -n --arg c "$CLAIM" '{ name: "data", persistentVolumeClaim: { claimName: $c } }')
  else
    data='{ "name": "data", "emptyDir": {} }'
  fi
  jq -n --arg name "$NAME" --arg image "$IMAGE" --argjson psc "$(pod_spec_base)" --argjson sc "$SC" \
    --argjson init "$init_list" --argjson data "$data" '
    { apiVersion: "v1", kind: "Pod",
      metadata: { name: $name, labels: { "app.kubernetes.io/name": $name, "stakater.com/no-internet": "true" } },
      spec: {
        restartPolicy: "Never", automountServiceAccountToken: false, securityContext: $psc,
        initContainers: $init,
        containers: [ { name: "vector", image: $image, imagePullPolicy: "IfNotPresent",
          args: [ "--config", "/etc/vector/smoke/vector.yaml" ],
          ports: [ { containerPort: 8080 }, { containerPort: 9598 } ],
          readinessProbe: { httpGet: { path: "/metrics", port: 9598 }, periodSeconds: 2, failureThreshold: 100 },
          securityContext: $sc,
          volumeMounts: [ { name: "config", mountPath: "/etc/vector/smoke", readOnly: true },
                          { name: "data", mountPath: "/var/lib/vector" } ] } ],
        volumes: [ { name: "config", configMap: { name: ($name + "-config") } }, $data ] } }' |
    kubectl -n "$NS" apply -f - >/dev/null
  echo "ok   - pod admitted under restricted pod security"
  wait_ready "$NAME"
  echo "ok   - Vector is up ($(kubectl -n "$NS" get pod "$NAME" -o jsonpath='{.spec.containers[0].image}'); UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet)"
}

case "$PART" in
  all) deploy_store && deploy_vector ;;
  store) deploy_store ;;
  vector) deploy_vector ;;
  *)
    echo "deploy: VECTOR_PART must be all, store or vector, got '$PART'" >&2
    exit 1
    ;;
esac
