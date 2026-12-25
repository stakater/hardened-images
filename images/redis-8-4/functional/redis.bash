# Helpers for Redis's smoke deploy and functional test (source it). Uses only
# kubectl and jq, like the tests themselves.

# redis_pod <namespace> <pod> <label> <image> <claim or ""> [arguments...]
# Start the image as a pod under restricted pod security (an arbitrary UID in
# group 0 when TEST_RUN_AS_USER is set, read-only root filesystem, no
# capabilities), with no route to the internet. /data, the image's working
# directory, is the PersistentVolumeClaim <claim>, or an emptyDir when it is
# "". With no arguments the image runs its own command (redis-server); the
# arguments are the container's args, which replace that command, as a
# product's pod spec would. Ready when redis-cli PING gets an answer (an
# error reply, NOAUTH, is an answer too): a server that exits never is.
# Waits until Ready; on failure prints the pod's logs and returns 1. Uses
# TEST_RUN_AS_USER, TEST_NO_INTERNET_INIT and TEST_TIMEOUT as deploy.sh does.
redis_pod() {
  local ns=$1 pod=$2 label=$3 image=$4 claim=$5 init_list args='[]'
  shift 5
  init_list=$(if [ -n "${TEST_NO_INTERNET_INIT:-}" ]; then printf '[%s]' "$TEST_NO_INTERNET_INIT"; else echo '[]'; fi)
  # The arguments as a JSON list, one per line: jq's own --args would read an
  # argument such as --save as one of its options (valkey_pod, 2026-12-09).
  [ "$#" -eq 0 ] || args=$(printf '%s\n' "$@" | jq -R . | jq -cs .)
  jq -n --arg pod "$pod" --arg label "$label" --arg image "$image" --arg claim "$claim" \
    --arg uid "${TEST_RUN_AS_USER:-}" --argjson init "$init_list" --argjson args "$args" '
    {
    apiVersion: "v1", kind: "Pod",
    metadata: { name: $pod, labels: { "stakater.com/functional": $label, "stakater.com/no-internet": "true" } },
    spec: {
      restartPolicy: "Never", automountServiceAccountToken: false, terminationGracePeriodSeconds: 10,
      securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)),
      volumes: [ { name: "data" } + (if $claim == "" then { emptyDir: {} } else { persistentVolumeClaim: { claimName: $claim } } end) ],
      initContainers: $init,
      containers: [ ({
        name: "redis", image: $image, imagePullPolicy: "IfNotPresent",
        ports: [ { name: "redis", containerPort: 6379 } ],
        volumeMounts: [ { name: "data", mountPath: "/data" } ],
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
        readinessProbe: { exec: { command: [ "redis-cli", "PING" ] }, periodSeconds: 2, failureThreshold: 60 }
      } + (if ($args | length) > 0 then { args: $args } else {} end)) ]
    } }' | kubectl -n "$ns" apply -f - >/dev/null || return 1
  if ! kubectl -n "$ns" wait --for=condition=Ready "pod/$pod" --timeout="$((${TEST_TIMEOUT:-90} * 2))s" >/dev/null 2>&1; then
    echo "redis_pod: $pod did not become Ready: Redis did not start" >&2
    kubectl -n "$ns" logs "$pod" --all-containers --tail=20 >&2 || true
    return 1
  fi
}

# redis_cli <namespace> <pod> <arguments...>: redis-cli inside the pod, as a
# client would send one command. The reply is printed (an error reply too,
# on stderr), so a test checks it.
redis_cli() {
  local ns=$1 pod=$2
  shift 2
  kubectl -n "$ns" exec "$pod" -c redis -- redis-cli "$@"
}
