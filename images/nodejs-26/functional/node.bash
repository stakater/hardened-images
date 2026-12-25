# Helpers for Node.js's functional test (source it). Uses only kubectl and
# jq, like the tests themselves.

# node_pod <namespace> <pod> <label> <image> <configmap>
# Run the image as a pod under restricted pod security (an arbitrary UID in
# group 0 when TEST_RUN_AS_USER is set, read-only root filesystem, no
# capabilities), with no route to the internet: node /app/server.js, the
# ConfigMap <configmap> at /app, and emptyDirs at /home/node (HOME, npm's
# cache) and /work. The arguments replace the image's command (node), as a
# product's pod spec would. Ready when the server answers /healthz: a node
# that is missing or exits never does. Waits until Ready; on failure prints
# the pod's logs and returns 1. Uses TEST_RUN_AS_USER, TEST_NO_INTERNET_INIT
# and TEST_TIMEOUT as smoke/deploy scripts do.
node_pod() {
  local ns=$1 pod=$2 label=$3 image=$4 cm=$5 init_list
  init_list=$(if [ -n "${TEST_NO_INTERNET_INIT:-}" ]; then printf '[%s]' "$TEST_NO_INTERNET_INIT"; else echo '[]'; fi)
  jq -n --arg pod "$pod" --arg label "$label" --arg image "$image" --arg cm "$cm" \
    --arg uid "${TEST_RUN_AS_USER:-}" --argjson init "$init_list" '
    {
    apiVersion: "v1", kind: "Pod",
    metadata: { name: $pod, labels: { "stakater.com/functional": $label, "stakater.com/no-internet": "true" } },
    spec: {
      restartPolicy: "Never", automountServiceAccountToken: false, terminationGracePeriodSeconds: 5,
      securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)),
      volumes: [
        { name: "app", configMap: { name: $cm } },
        { name: "home", emptyDir: {} },
        { name: "work", emptyDir: {} }
      ],
      initContainers: $init,
      containers: [ {
        name: "node", image: $image, imagePullPolicy: "IfNotPresent",
        args: [ "node", "/app/server.js" ],
        ports: [ { name: "http", containerPort: 8080 } ],
        volumeMounts: [
          { name: "app", mountPath: "/app", readOnly: true },
          { name: "home", mountPath: "/home/node" },
          { name: "work", mountPath: "/work" }
        ],
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
        readinessProbe: { httpGet: { path: "/healthz", port: 8080 }, periodSeconds: 2, failureThreshold: 60 }
      } ]
    } }' | kubectl -n "$ns" apply -f - >/dev/null || return 1
  if ! kubectl -n "$ns" wait --for=condition=Ready "pod/$pod" --timeout="$((${TEST_TIMEOUT:-90} * 2))s" >/dev/null 2>&1; then
    echo "node_pod: $pod did not become Ready: the server did not start" >&2
    kubectl -n "$ns" logs "$pod" --all-containers --tail=20 >&2 || true
    return 1
  fi
}
