#!/usr/bin/env bats
# Functional test for provider-http (ADR-010), in bats (story T.2, SA-9844).
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once scripts/xpkg-smoke.sh has Crossplane install the package.
#
# Proves the provider does its two jobs against an HTTP API:
#   - a Request manages an item on the API: the provider creates it (POST),
#     reads it back (GET), reports the Request Synced and Ready, and deletes
#     it (DELETE) when the Request is deleted;
#   - a DisposableRequest is sent once: the API receives one notification,
#     and no second one after the provider's next poll.
# Controls: the API holds no item and no notification before the provider
# acts, so what it holds afterwards is the provider's doing; and a
# DisposableRequest to a host that does not exist is reported as an error,
# never Ready, with no response.
#
# The API is a small HTTP server written here, run in this namespace as a pod
# of GIT_SERVER_IMAGE (tools.env: Red Hat's ubi9/python-312, which has
# Python's standard library and nothing of ours). It keeps its items in
# memory and a log of every call it served. Paths starting with /_ are the
# test's own view of that state and are left out of the log. The test reads
# them through the API server's pod proxy, so it needs only kubectl. The pod
# is made again on every run: a run does not depend on a clean namespace.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export SERVER=http-server
  export REQUEST=requests.http.m.crossplane.io/functional
  export NOTIFY=disposablerequests.http.m.crossplane.io/functional-notify
  export UNREACHABLE=disposablerequests.http.m.crossplane.io/functional-unreachable
  export PROVIDER_LABEL=pkg.crossplane.io/provider=provider-http
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# server_view <path>: the server's own view of its state, through the pod proxy.
server_view() { kubectl get --raw "/api/v1/namespaces/$NS/pods/$SERVER:8080/proxy/_$1"; }

# conditions <resource>: its conditions and the provider's last lines, on stderr.
conditions() {
  kubectl -n "$NS" get "$1" -o json | jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
  kubectl -n "$NS" logs -l "$PROVIDER_LABEL" --tail=15 >&2 || true
}

# wait_for <resource> <condition>...: each condition True within the timeout.
wait_for() {
  local resource=$1 condition
  shift
  for condition in "$@"; do
    kubectl -n "$NS" wait "$resource" --for="condition=$condition" --timeout="${TIMEOUT}s" >/dev/null 2>&1 || {
      conditions "$resource"
      fail "$resource did not become $condition within ${TIMEOUT}s"
    }
  done
}

# The item the Request made is gone from the server.
item_gone() { [ "$(server_view items | jq 'length')" = 0 ]; }

# The provider tried the unreachable host and recorded the error.
unreachable_failed() {
  [ -n "$(kubectl -n "$NS" get "$UNREACHABLE" -o jsonpath='{.status.error}' 2>/dev/null)" ]
}

@test "control: the HTTP server starts with no item and no notification" {
  read -r -d '' script <<'PY' || true
import http.server, json
items, log, notes, seq = {}, [], [], [0]

class Handler(http.server.BaseHTTPRequestHandler):
    def reply(self, code, obj):
        data = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return json.loads(self.rfile.read(n)) if n else {}

    def serve(self):
        path = self.path.split("?")[0].rstrip("/")
        if path.startswith("/_"):
            views = {"/_healthz": {"ok": True}, "/_items": items, "/_log": log, "/_notifications": notes}
            if self.command == "GET" and path in views:
                return self.reply(200, views[path])
            return self.reply(404, {"error": "not found"})
        log.append(self.command + " " + path)
        key = path[len("/items/"):] if path.startswith("/items/") else None
        if self.command == "POST" and path == "/items":
            seq[0] += 1
            key = str(seq[0])
            items[key] = dict(self.body(), id=key)
            return self.reply(201, items[key])
        if self.command == "POST" and path == "/notifications":
            notes.append(self.body())
            return self.reply(200, {"status": "sent", "count": len(notes)})
        if key in items:
            if self.command == "GET":
                return self.reply(200, items[key])
            if self.command == "PUT":
                items[key] = dict(self.body(), id=key)
                return self.reply(200, items[key])
            if self.command == "DELETE":
                del items[key]
                return self.reply(200, {})
        self.reply(404, {"error": "not found"})

    do_GET = do_POST = do_PUT = do_DELETE = serve

http.server.ThreadingHTTPServer(("", 8080), Handler).serve_forever()
PY
  init_list=$(if [ -n "${TEST_NO_INTERNET_INIT:-}" ]; then printf '[%s]' "$TEST_NO_INTERNET_INIT"; else echo '[]'; fi)
  # A server left by an earlier run holds that run's state: make it again.
  kubectl -n "$NS" delete pod "$SERVER" --ignore-not-found --wait=true --timeout=90s >/dev/null
  jq -n --arg name "$SERVER" --arg image "${GIT_SERVER_IMAGE:?GIT_SERVER_IMAGE must be set (tools.env)}" \
    --arg uid "${TEST_RUN_AS_USER:-}" --arg script "$script" --argjson init "$init_list" '{
    apiVersion: "v1", kind: "List", items: [
      { apiVersion: "v1", kind: "Pod",
        metadata: { name: $name, labels: { "stakater.com/functional": $name, "stakater.com/no-internet": "true" } },
        spec: {
          restartPolicy: "Never", automountServiceAccountToken: false, terminationGracePeriodSeconds: 2,
          securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
            + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)),
          initContainers: $init,
          containers: [ {
            name: "server", image: $image, imagePullPolicy: "IfNotPresent",
            command: [ "python3", "-c", $script ],
            env: [ { name: "PYTHONDONTWRITEBYTECODE", value: "1" }, { name: "PYTHONUNBUFFERED", value: "1" } ],
            ports: [ { containerPort: 8080 } ],
            readinessProbe: { httpGet: { path: "/_healthz", port: 8080 }, periodSeconds: 2 },
            securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } }
          } ]
        } },
      { apiVersion: "v1", kind: "Service", metadata: { name: $name },
        spec: { selector: { "stakater.com/functional": $name }, ports: [ { port: 8080 } ] } }
    ] }' | kubectl -n "$NS" apply -f - >/dev/null
  kubectl -n "$NS" wait --for=condition=Ready "pod/$SERVER" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    kubectl -n "$NS" logs "$SERVER" --all-containers --tail=20 >&2 || true
    fail "the HTTP server did not become Ready"
  }
  run server_view items
  assert_success
  assert_output '{}'
  run server_view notifications
  assert_success
  assert_output '[]'
}

@test "a Request: the provider created the item, read it back, and the Request is Synced and Ready" {
  kubectl -n "$NS" get pods -l "$PROVIDER_LABEL" -o name | grep -q . || fail "no provider-http pod in namespace $NS"
  base="http://$SERVER.$NS.svc.cluster.local:8080"
  jq -n --arg ns "$NS" --arg base "$base" '{ apiVersion: "v1", kind: "List", items: [
    { apiVersion: "http.m.crossplane.io/v1alpha2", kind: "ProviderConfig",
      metadata: { name: "functional", namespace: $ns },
      spec: { credentials: { source: "None" } } },
    { apiVersion: "http.m.crossplane.io/v1alpha2", kind: "Request",
      metadata: { name: "functional", namespace: $ns },
      spec: {
        providerConfigRef: { name: "functional", kind: "ProviderConfig" },
        forProvider: {
          headers: { "Content-Type": ["application/json"] },
          payload: { baseUrl: ($base + "/items"), body: "{\"name\": \"made-by-provider-http\"}" },
          mappings: [
            { action: "CREATE", url: ".payload.baseUrl", body: "{ name: .payload.body.name }" },
            { action: "OBSERVE", url: "(.payload.baseUrl + \"/\" + (.response.body.id | tostring))" },
            { action: "UPDATE", method: "PUT", url: "(.payload.baseUrl + \"/\" + (.response.body.id | tostring))",
              body: "{ name: .payload.body.name }" },
            { action: "REMOVE", url: "(.payload.baseUrl + \"/\" + (.response.body.id | tostring))" }
          ] } } }
  ] }' | kubectl apply -f - >/dev/null

  wait_for "$REQUEST" Synced Ready
  run kubectl -n "$NS" get "$REQUEST" -o jsonpath='{.status.response.body}'
  assert_success
  id=$(printf '%s' "$output" | jq -r .id)
  run server_view items
  assert_success
  run jq -c --arg id "$id" '.[$id]' <<<"$output"
  assert_output "{\"name\":\"made-by-provider-http\",\"id\":\"$id\"}"
  # One item made, and read back by the provider.
  run server_view log
  assert_success
  [ "$(jq '[.[] | select(. == "POST /items")] | length' <<<"$output")" = 1 ] ||
    fail "the server was asked to create the item more than once, or never: $output"
  jq -e --arg get "GET /items/$id" 'index($get) != null' <<<"$output" >/dev/null ||
    fail "the provider never read the item back ($output)"
}

@test "deleting the Request deleted the item on the server" {
  id=$(kubectl -n "$NS" get "$REQUEST" -o jsonpath='{.status.response.body}' | jq -r .id)
  kubectl -n "$NS" delete "$REQUEST" --timeout="${TIMEOUT}s" >/dev/null
  eventually "$TIMEOUT" item_gone || fail "the item is still on the server ${TIMEOUT}s after its Request was deleted"
  run server_view log
  jq -e --arg del "DELETE /items/$id" 'index($del) != null' <<<"$output" >/dev/null ||
    fail "the server never got a DELETE for the item ($output)"
}

@test "a DisposableRequest is sent once" {
  url="http://$SERVER.$NS.svc.cluster.local:8080/notifications"
  jq -n --arg ns "$NS" --arg url "$url" '{
    apiVersion: "http.m.crossplane.io/v1alpha2", kind: "DisposableRequest",
    metadata: { name: "functional-notify", namespace: $ns },
    spec: {
      providerConfigRef: { name: "functional", kind: "ProviderConfig" },
      forProvider: {
        url: $url, method: "POST",
        headers: { "Content-Type": ["application/json"] },
        body: "{\"message\": \"sent once by provider-http\"}",
        expectedResponse: ".body.status == \"sent\"" } } }' | kubectl apply -f - >/dev/null

  wait_for "$NOTIFY" Synced Ready
  run kubectl -n "$NS" get "$NOTIFY" -o jsonpath='{.status.response.statusCode}'
  assert_output 200
  # The provider polls a DisposableRequest every 30 seconds. Past one poll,
  # the server must still hold that one notification.
  sleep 35
  notifications=$(server_view notifications) || fail "could not read the server's notifications"
  run jq -c . <<<"$notifications"
  assert_output '[{"message":"sent once by provider-http"}]'
}

@test "control: a DisposableRequest to a host that does not exist is an error, never Ready" {
  url="http://no-such-host.$NS.svc.cluster.local:8080/notifications"
  jq -n --arg ns "$NS" --arg url "$url" '{
    apiVersion: "http.m.crossplane.io/v1alpha2", kind: "DisposableRequest",
    metadata: { name: "functional-unreachable", namespace: $ns },
    spec: {
      providerConfigRef: { name: "functional", kind: "ProviderConfig" },
      forProvider: { url: $url, method: "POST", body: "{}", rollbackRetriesLimit: 1 } } }' | kubectl apply -f - >/dev/null

  eventually "$TIMEOUT" unreachable_failed || {
    conditions "$UNREACHABLE"
    fail "the provider recorded no error for the unreachable host within ${TIMEOUT}s"
  }
  run kubectl -n "$NS" get "$UNREACHABLE" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'
  refute_output True
  run kubectl -n "$NS" get "$UNREACHABLE" -o jsonpath='{.status.response.statusCode}'
  assert_output ''
}

@test "the DisposableRequests are deleted, and their finalizers released" {
  for dr in "$NOTIFY" "$UNREACHABLE"; do
    kubectl -n "$NS" delete "$dr" --ignore-not-found --timeout="${TIMEOUT}s" >/dev/null ||
      fail "$dr was not deleted within ${TIMEOUT}s"
  done
}
