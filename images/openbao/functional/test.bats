#!/usr/bin/env bats
# Functional test for OpenBao (ADR-010, docs/planning/f1-functional-tests.md),
# in bats (story T.2, SA-9844). Same scenarios as the bash version.
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once the pod is up, in the same namespace.
#
# Proves OpenBao does its job as a secrets store:
#   - a secret that is written can be read back, with the same value;
#   - a request with a wrong token is refused, so it is not open to anyone;
#   - it serves the web UI built into this image (SA-9947): /ui/ is the UI's
#     page, and a script that page loads is served as JavaScript. Control: an
#     API path still answers as the API (JSON), not with the UI's page;
#   - it starts the way upstream's chart starts it (openbao-helm 0.30.8,
#     templates/_helpers.tpl "openbao.args"): /bin/sh -ec copies the config,
#     fills in the pod's address with sed and runs
#     /usr/local/bin/docker-entrypoint.sh bao server -config=..., with the
#     chart's environment (SKIP_CHOWN, SKIP_SETCAP). Our tests used to start
#     bao themselves and missed that the script was not in the image
#     (SA-10156). Control: a server from that config is a real one (raft),
#     not initialised, unlike the development server the smoke test runs;
#   - started that way, it still stops cleanly on SIGTERM: the two shells
#     before it must hand over to bao (exec), or the signal never reaches it
#     and Kubernetes kills the server after the grace period.
# Control: the secret does not exist before it is written. Its path is unique
# to this run, so the test can run again on the same server
# (scripts/smoke-test.sh does, T.2, SA-9845).
#
# It talks to the server with the image's own bao command, inside the pod, and
# over HTTP from a client pod (UBI minimal, which has curl) in the namespace.
# The root token is the fixed one the smoke test starts the server with; it
# exists only in this throwaway pod.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export POD=${TEST_POD:-smoke}
  export VALUE=smoke-value-$$
  SECRET=secret/smoke-$(date +%s)$RANDOM
  export SECRET
  CHART=bao-chart-$(date +%s)$RANDOM
  export CHART
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  client_pod "$NS" openbao-client "${TEST_RUN_AS_USER:-}"
  BASE="http://$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.podIP}'):8200"
  export BASE
}

teardown_file() {
  bao smoke-root kv metadata delete "$SECRET" >/dev/null 2>&1 || true
  kubectl -n "$NS" delete pod openbao-client --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete pod "$CHART" --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete configmap "$CHART" --wait=false >/dev/null 2>&1 || true
}

setup() {
  # kubectl exec says which container it picked on stderr; compare stdout only.
  bats_require_minimum_version 1.5.0
  bats_load_library bats-support
  bats_load_library bats-assert
}

bao() { # bao <token> <arguments...>: run the image's bao against the server in the pod
  local token=$1
  shift
  kubectl -n "$NS" exec "$POD" -- env BAO_ADDR=http://127.0.0.1:8200 BAO_TOKEN="$token" /usr/bin/bao "$@"
}

curl_() { kubectl -n "$NS" exec openbao-client -- curl -s -m 10 "$@"; }
# head_of <url>: the HTTP status and the content type, as "<status> <type>"
head_of() { curl_ -o /dev/null -w '%{http_code} %{content_type}' "$1" || echo "no answer"; }

@test "control: OpenBao answers, and the secret does not exist yet" {
  run bao smoke-root kv get -field=answer "$SECRET"
  assert_failure
  run bao smoke-root secrets list
  assert_success
}

@test "a secret written to OpenBao is read back with the same value" {
  run bao smoke-root kv put "$SECRET" answer="$VALUE"
  assert_success
  run --separate-stderr bao smoke-root kv get -field=answer "$SECRET"
  assert_success
  assert_output "$VALUE"
}

@test "a request with a wrong token is refused" {
  run --separate-stderr bao not-the-token kv get -field=answer "$SECRET"
  assert_failure
  refute_output --partial "$VALUE"
}

@test "control: an API path answers as the API, not with the UI's page" {
  run head_of "$BASE/v1/sys/health"
  assert_output --regexp '^200 application/json'
  run curl_ "$BASE/v1/sys/health"
  assert_output --partial '"initialized":true'
  refute_output --partial '<html'
}

@test "the web UI is served: its page, and a script the page loads" {
  run head_of "$BASE/ui/"
  assert_output --regexp '^200 text/html'
  run curl_ "$BASE/ui/"
  assert_success
  assert_output --partial '<html'
  # Without the tag "ui", OpenBao answers /ui/ with a stub page (also 200 HTML).
  refute_output --partial 'UI is not available in this binary'
  asset=$(printf '%s' "$output" | grep -o '/ui/assets/[A-Za-z0-9_.-]*\.js' | head -n1)
  [ -n "$asset" ] || fail "the UI's page loads no script from /ui/assets/: the UI was not built in"
  run head_of "$BASE$asset"
  assert_output --regexp '^200 (text|application)/javascript'
}

# The script openbao-helm 0.30.8 runs in standalone mode ("openbao.args" in
# templates/_helpers.tpl), word for word, with no extra arguments.
# shellcheck disable=SC2016 # expanded by the pod's shell, not here
CHART_SCRIPT='cp /openbao/config/extraconfig-from-values.hcl /tmp/storageconfig.hcl;
[ -n "${HOST_IP}" ] && sed -Ei "s|HOST_IP|${HOST_IP?}|g" /tmp/storageconfig.hcl;
[ -n "${POD_IP}" ] && sed -Ei "s|POD_IP|${POD_IP?}|g" /tmp/storageconfig.hcl;
[ -n "${HOSTNAME}" ] && sed -Ei "s|HOSTNAME|${HOSTNAME?}|g" /tmp/storageconfig.hcl;
[ -n "${API_ADDR}" ] && sed -Ei "s|API_ADDR|${API_ADDR?}|g" /tmp/storageconfig.hcl;
[ -n "${TRANSIT_ADDR}" ] && sed -Ei "s|TRANSIT_ADDR|${TRANSIT_ADDR?}|g" /tmp/storageconfig.hcl;
[ -n "${RAFT_ADDR}" ] && sed -Ei "s|RAFT_ADDR|${RAFT_ADDR?}|g" /tmp/storageconfig.hcl;
/usr/local/bin/docker-entrypoint.sh bao server -config=/tmp/storageconfig.hcl
'

# chart_server: the server pod as the chart makes it: its command and script,
# its environment, the config at /openbao/config/extraconfig-from-values.hcl
# (the chart's ConfigMap), a writable /tmp and home, under restricted pod
# security. Raft storage on an empty directory: OpenBao 2.x has no "file"
# storage. Ready once it serves, initialised or not.
chart_server() {
  kubectl -n "$NS" apply -f - >/dev/null <<YAML || return 1
apiVersion: v1
kind: ConfigMap
metadata:
  name: $CHART
data:
  extraconfig-from-values.hcl: |
    ui = true
    listener "tcp" {
      tls_disable     = 1
      address         = "[::]:8200"
      cluster_address = "[::]:8201"
    }
    storage "raft" {
      path    = "/openbao/data"
      node_id = "HOSTNAME"
    }
    api_addr     = "http://POD_IP:8200"
    cluster_addr = "http://POD_IP:8201"
YAML
  jq -n --arg name "$CHART" --arg image "${TEST_IMAGE:?TEST_IMAGE must be set}" --arg uid "${TEST_RUN_AS_USER:-}" \
    --arg script "$CHART_SCRIPT" '{
    apiVersion: "v1", kind: "Pod",
    metadata: { name: $name, labels: { "app.kubernetes.io/name": $name, "stakater.com/no-internet": "true" } },
    spec: {
      restartPolicy: "Never", automountServiceAccountToken: false,
      securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
      containers: [ {
        name: "openbao", image: $image, command: [ "/bin/sh", "-ec" ], args: [ $script ],
        env: [
          { name: "HOST_IP", valueFrom: { fieldRef: { fieldPath: "status.hostIP" } } },
          { name: "POD_IP", valueFrom: { fieldRef: { fieldPath: "status.podIP" } } },
          { name: "BAO_K8S_POD_NAME", valueFrom: { fieldRef: { fieldPath: "metadata.name" } } },
          { name: "BAO_ADDR", value: "http://127.0.0.1:8200" },
          { name: "SKIP_CHOWN", value: "true" },
          { name: "SKIP_SETCAP", value: "true" },
          { name: "HOSTNAME", valueFrom: { fieldRef: { fieldPath: "metadata.name" } } },
          { name: "HOME", value: "/home/openbao" } ],
        ports: [ { containerPort: 8200 } ],
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
        readinessProbe: { httpGet: { path: "/v1/sys/health?uninitcode=200&sealedcode=200", port: 8200 }, periodSeconds: 2 },
        volumeMounts: [ { name: "config", mountPath: "/openbao/config" }, { name: "data", mountPath: "/openbao/data" },
                        { name: "tmp", mountPath: "/tmp" }, { name: "home", mountPath: "/home/openbao" } ]
      } ],
      volumes: [ { name: "config", configMap: { name: $name } }, { name: "data", emptyDir: {} },
                 { name: "tmp", emptyDir: {} }, { name: "home", emptyDir: {} } ]
    } }' | kubectl -n "$NS" apply -f - >/dev/null || return 1
  kubectl -n "$NS" wait --for=condition=Ready "pod/$CHART" --timeout="${TEST_TIMEOUT:-90}s" >/dev/null
}

@test "it starts as openbao-helm starts it, through /usr/local/bin/docker-entrypoint.sh" {
  chart_server ||
    fail "not Ready when started as openbao-helm starts it. Its log: $(kubectl -n "$NS" logs "$CHART" 2>&1 | tail -n 5)"
  # Control: from the chart's config it is a real server, not yet initialised;
  # the development server the smoke test runs is initialised.
  run curl_ "http://$(kubectl -n "$NS" get pod "$CHART" -o jsonpath='{.status.podIP}'):8200/v1/sys/health"
  assert_output --partial '"initialized":false'
}

@test "started as openbao-helm starts it, it stops cleanly on SIGTERM" {
  # What the kubelet sends to the container's first process. A shell there
  # would ignore it, and the pod would never finish.
  run kubectl -n "$NS" exec "$CHART" -- /bin/sh -c 'kill -TERM 1'
  kubectl -n "$NS" wait --for=jsonpath='{.status.phase}'=Succeeded "pod/$CHART" --timeout=30s >/dev/null ||
    fail "did not stop with exit code 0. Its log: $(kubectl -n "$NS" logs "$CHART" 2>&1 | tail -n 5)"
}
