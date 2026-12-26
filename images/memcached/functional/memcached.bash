# Helpers for memcached's smoke deploy and functional test (source it). Uses
# only kubectl and jq, like the tests themselves.

# memcached_pod <namespace> <pod> <label> <image> [arguments...]
# Start the image as a pod under restricted pod security (an arbitrary UID in
# group 0 when TEST_RUN_AS_USER is set, read-only root filesystem, no
# capabilities), with no route to the internet and an emptyDir at /data, for
# extstore's file. With no arguments the image runs its own command
# (memcached); the arguments are the container's args, which replace that
# command, as a product's pod spec would. Ready when port 11211 accepts a
# connection: a server that exits never does. Waits until Ready; on failure
# prints the pod's logs and returns 1. Uses TEST_RUN_AS_USER,
# TEST_NO_INTERNET_INIT and TEST_TIMEOUT as deploy.sh does.
memcached_pod() {
  local ns=$1 pod=$2 label=$3 image=$4 init_list args='[]'
  shift 4
  init_list=$(if [ -n "${TEST_NO_INTERNET_INIT:-}" ]; then printf '[%s]' "$TEST_NO_INTERNET_INIT"; else echo '[]'; fi)
  # The arguments as a JSON list, one per line: jq's own --args would read an
  # argument such as -m as one of its options (valkey_pod, 2026-12-09).
  [ "$#" -eq 0 ] || args=$(printf '%s\n' "$@" | jq -R . | jq -cs .)
  jq -n --arg pod "$pod" --arg label "$label" --arg image "$image" \
    --arg uid "${TEST_RUN_AS_USER:-}" --argjson init "$init_list" --argjson args "$args" '
    {
    apiVersion: "v1", kind: "Pod",
    metadata: { name: $pod, labels: { "stakater.com/functional": $label, "stakater.com/no-internet": "true" } },
    spec: {
      restartPolicy: "Never", automountServiceAccountToken: false, terminationGracePeriodSeconds: 5,
      securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)),
      volumes: [ { name: "data", emptyDir: {} } ],
      initContainers: $init,
      containers: [ ({
        name: "memcached", image: $image, imagePullPolicy: "IfNotPresent",
        ports: [ { name: "memcached", containerPort: 11211 } ],
        volumeMounts: [ { name: "data", mountPath: "/data" } ],
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
        readinessProbe: { tcpSocket: { port: 11211 }, periodSeconds: 2, failureThreshold: 60 }
      } + (if ($args | length) > 0 then { args: $args } else {} end)) ]
    } }' | kubectl -n "$ns" apply -f - >/dev/null || return 1
  if ! kubectl -n "$ns" wait --for=condition=Ready "pod/$pod" --timeout="$((${TEST_TIMEOUT:-90} * 2))s" >/dev/null 2>&1; then
    echo "memcached_pod: $pod did not become Ready: memcached did not start" >&2
    kubectl -n "$ns" logs "$pod" --all-containers --tail=20 >&2 || true
    return 1
  fi
}

# memcached_text <namespace> <pod> <container> <host> <commands>
# Send text-protocol commands to memcached at <host>:11211 from inside a pod
# that has bash and timeout (UBI minimal, the client pod; or the memcached
# pod itself, for <host> 127.0.0.1), and print every reply, without the
# carriage returns. <commands> is printf %b text ("get k\r\n"); a final quit
# is added, so memcached closes the connection once it has answered them
# all. Fails if nothing listens there.
memcached_text() {
  local ns=$1 pod=$2 container=$3 host=$4 commands=$5
  # shellcheck disable=SC2016 # the script runs in the pod's bash
  kubectl -n "$ns" exec "$pod" -c "$container" -- bash -c '
    exec 3<>"/dev/tcp/$1/11211" || exit 1
    printf "%b" "$2quit\r\n" >&3
    timeout 10 cat <&3' _ "$host" "$commands" | tr -d '\r'
}
