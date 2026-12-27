# Helpers for HAProxy's smoke deploy and functional test (source it). Uses
# only kubectl and jq, like the tests themselves.

# no_internet_init: the init container the smoke test hands over
# (TEST_NO_INTERNET_INIT), as a JSON list.
haproxy_init_list() {
  if [ -n "${TEST_NO_INTERNET_INIT:-}" ]; then printf '[%s]' "$TEST_NO_INTERNET_INIT"; else echo '[]'; fi
}

# haproxy_pod_security: the pod-level security context of every pod here,
# restricted, with the run's UID in group 0 when TEST_RUN_AS_USER is set.
haproxy_pod_security() {
  jq -cn --arg uid "${TEST_RUN_AS_USER:-}" '{ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
    + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)'
}

# haproxy_config <namespace> <configmap> <label> <key=file>...
# Make (or replace) a ConfigMap of HAProxy configuration files, one key each.
haproxy_config() {
  local ns=$1 name=$2 label=$3 from=()
  shift 3
  for kv in "$@"; do from+=(--from-file="$kv"); done
  kubectl -n "$ns" create configmap "$name" "${from[@]}" --dry-run=client -o json |
    jq --arg label "$label" '.metadata.labels = { "stakater.com/functional": $label }' |
    kubectl -n "$ns" apply -f - >/dev/null
}

# haproxy_pod <namespace> <pod> <label> <image> <configmap>
# Start the image as a pod under restricted pod security (an arbitrary UID in
# group 0 when TEST_RUN_AS_USER is set, read-only root filesystem, no
# capabilities), with no route to the internet, its default entrypoint and
# command, and the ConfigMap mounted where upstream's image reads its
# configuration, /usr/local/etc/haproxy (haproxy.cfg), as upstream's charts
# mount it. Ready when its monitor page, /healthz on port 8404, answers: the
# configuration must declare it. Waits until Ready; on failure prints the
# pod's logs and returns 1. Uses TEST_TIMEOUT as deploy.sh does.
haproxy_pod() {
  local ns=$1 pod=$2 label=$3 image=$4 config=$5
  jq -n --arg pod "$pod" --arg label "$label" --arg image "$image" --arg config "$config" \
    --argjson psc "$(haproxy_pod_security)" --argjson init "$(haproxy_init_list)" '
    {
    apiVersion: "v1", kind: "Pod",
    metadata: { name: $pod, labels: { "stakater.com/functional": $label, "stakater.com/no-internet": "true" } },
    spec: {
      restartPolicy: "Never", automountServiceAccountToken: false, terminationGracePeriodSeconds: 5,
      securityContext: $psc,
      volumes: [ { name: "config", configMap: { name: $config } } ],
      initContainers: $init,
      containers: [ {
        name: "haproxy", image: $image, imagePullPolicy: "IfNotPresent",
        ports: [ { name: "http", containerPort: 8080 }, { name: "health", containerPort: 8404 } ],
        volumeMounts: [ { name: "config", mountPath: "/usr/local/etc/haproxy", readOnly: true } ],
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
        readinessProbe: { httpGet: { path: "/healthz", port: 8404 }, periodSeconds: 2, failureThreshold: 60 }
      } ]
    } }' | kubectl -n "$ns" apply -f - >/dev/null || return 1
  if ! kubectl -n "$ns" wait --for=condition=Ready "pod/$pod" --timeout="$((${TEST_TIMEOUT:-90} * 2))s" >/dev/null 2>&1; then
    echo "haproxy_pod: $pod did not become Ready: HAProxy did not start" >&2
    kubectl -n "$ns" logs "$pod" --all-containers --tail=20 >&2 || true
    return 1
  fi
}

# backend_pod <namespace> <pod> <label> <name>
# A backend HTTP server: Traefik's whoami (WHOAMI_IMAGE, test-pins.env) on port
# 8080, under the same restrictions, answering every path with what it
# received and "Name: <name>"; /health answers 200. Waits until Ready.
backend_pod() {
  local ns=$1 pod=$2 label=$3 name=$4
  jq -n --arg pod "$pod" --arg label "$label" --arg name "$name" \
    --arg image "${WHOAMI_IMAGE:?WHOAMI_IMAGE must be set (test-pins.env)}" \
    --argjson psc "$(haproxy_pod_security)" --argjson init "$(haproxy_init_list)" '
    {
    apiVersion: "v1", kind: "Pod",
    metadata: { name: $pod, labels: { "stakater.com/functional": $label, "stakater.com/no-internet": "true" } },
    spec: {
      restartPolicy: "Never", automountServiceAccountToken: false, terminationGracePeriodSeconds: 1,
      securityContext: $psc,
      initContainers: $init,
      containers: [ {
        name: "whoami", image: $image, imagePullPolicy: "IfNotPresent",
        args: [ "--port", "8080", "--name", $name ],
        ports: [ { containerPort: 8080 } ],
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
        readinessProbe: { httpGet: { path: "/health", port: 8080 }, periodSeconds: 2, failureThreshold: 60 }
      } ]
    } }' | kubectl -n "$ns" apply -f - >/dev/null || return 1
  kubectl -n "$ns" wait --for=condition=Ready "pod/$pod" --timeout="$((${TEST_TIMEOUT:-90} * 2))s" >/dev/null 2>&1
}

# pod_ip <namespace> <pod>
pod_ip() { kubectl -n "$1" get pod "$2" -o jsonpath='{.status.podIP}'; }
