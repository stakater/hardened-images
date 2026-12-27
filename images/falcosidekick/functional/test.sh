#!/usr/bin/env bash
# Functional test for falcosidekick (ADR-010), run by scripts/smoke-test.sh
# with TEST_NAMESPACE, TEST_POD and TEST_TIMEOUT once the image is up as pod
# "smoke", with the environment of image.yaml's smoke.env: one output, a
# webhook to http://sidekick-stub:8080/, minimum priority "warning", and a
# custom field stakater_test=functional.
#
# Proves its job, taking Falco's alerts over HTTP and forwarding them, from a
# client pod in the same namespace (UBI minimal's curl):
#   1. it answers /ping;
#   2. a Critical alert posted to / is accepted, and reaches the stub webhook
#      (a small Python server in UBI, which prints each body it is sent) with
#      its rule, priority and output, and with the custom field added.
# Controls:
#   - a Debug alert, below the minimum priority, is accepted but never
#     reaches the stub (a Critical alert sent after it does);
#   - a body that is not a Falco alert, and a GET, are refused with 400.
# Every alert carries a token unique to the run, so a second run in the same
# namespace proves itself; the stub is reused if an earlier run left it.
# Against an image that is not falcosidekick (the do-nothing stand-in)
# nothing answers, and every case fails.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
POD=${TEST_POD:-smoke}
TIMEOUT=${TEST_TIMEOUT:-90}
UID_=${TEST_RUN_AS_USER:-}
RUN=$(date +%s)$RANDOM
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=scripts/functional-lib.sh
. "$HERE/../../../scripts/functional-lib.sh"
# The stub's image (UBI, which has Python 3) and the client's (UBI minimal,
# which has curl): pins of tools.env, which the smoke test hands every
# functional test.
UBI_IMAGE=${UBI_IMAGE:?UBI_IMAGE must be set (tools.env)}
UBI_MINIMAL_IMAGE=${UBI_MINIMAL_IMAGE:?UBI_MINIMAL_IMAGE must be set (tools.env)}
CLIENT=sidekick-client

failures=0
ok() { echo "ok   - $*"; }
fail() {
  echo "FAIL - $*" >&2
  failures=$((failures + 1))
}
cleanup() {
  kubectl -n "$NS" delete pod "$CLIENT" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}
trap cleanup EXIT

# The stub webhook: the name smoke.env points the image at. Kept between
# runs (applying it again changes nothing), so the image's connections to it
# stay good.
kubectl -n "$NS" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: sidekick-stub
data:
  stub.py: |
    import sys
    from http.server import BaseHTTPRequestHandler, HTTPServer

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
            print("STUB " + body.decode("utf-8", "replace").replace("\n", " "), flush=True)
            self.send_response(200)
            self.send_header("Content-Length", "0")
            self.end_headers()

        def log_message(self, *args):
            pass

    HTTPServer(("0.0.0.0", 8080), Handler).serve_forever()
---
apiVersion: v1
kind: Service
metadata:
  name: sidekick-stub
spec:
  selector: { app: sidekick-stub }
  ports:
    - port: 8080
      targetPort: 8080
EOF
jq -n --arg image "$UBI_IMAGE" --arg uid "$UID_" '{
  apiVersion: "v1", kind: "Pod",
  metadata: { name: "sidekick-stub", labels: { app: "sidekick-stub" } },
  spec: {
    automountServiceAccountToken: false,
    securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
      + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
    containers: [ {
      name: "stub", image: $image, command: [ "python3", "/stub/stub.py" ],
      ports: [ { containerPort: 8080 } ],
      readinessProbe: { tcpSocket: { port: 8080 }, periodSeconds: 2 },
      volumeMounts: [ { name: "stub", mountPath: "/stub", readOnly: true } ],
      securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } }
    } ],
    volumes: [ { name: "stub", configMap: { name: "sidekick-stub" } } ]
  } }' | kubectl -n "$NS" apply -f - >/dev/null
kubectl -n "$NS" wait --for=condition=Ready pod/sidekick-stub --timeout="${TIMEOUT}s" >/dev/null

client_pod "$NS" "$CLIENT" "$UID_"
IP=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.podIP}')
[ -n "$IP" ]
BASE="http://$IP:2801"

# req <curl arguments...>: the HTTP status, then the body, from the client.
req() {
  bounded 40 kubectl -n "$NS" exec "$CLIENT" -c client -- \
    curl -s -m 20 -w '\n%{http_code}' "$@" 2>/dev/null || true
}
status() { req "$@" | tail -n 1; }
# alert <priority> <token>: post a Falco alert; prints the HTTP status.
alert() {
  local now body
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  body=$(jq -cn --arg p "$1" --arg t "$2" --arg now "$now" '{
    output: ("Stakater functional test " + $t), priority: $p, rule: "Stakater functional test",
    time: $now, source: "syscall", hostname: "functional-test",
    output_fields: { "proc.name": "cat", "fd.name": "/etc/shadow", "stakater.token": $t } }')
  status -X POST -H 'Content-Type: application/json' --data "$body" "$BASE/"
}
# received <token>: the body the stub was sent with this token, if any.
received() {
  kubectl -n "$NS" logs sidekick-stub 2>/dev/null | grep -F "$1" | sed -n 's/^STUB //p' | head -n 1
}
arrived() { [ -n "$(received "$1")" ]; }

# 1. It answers /ping.
if [ "$(req "$BASE/ping" | head -n 1)" = pong ]; then ok "/ping answers pong"; else fail "/ping did not answer pong"; fi

# 2. A Critical alert is accepted and forwarded, with the custom field.
critical="crit-$RUN"
code=$(alert Critical "$critical")
if [ "$code" = 200 ]; then ok "a Critical alert is accepted (200)"; else fail "a Critical alert got HTTP '$code', not 200"; fi
if eventually "$TIMEOUT" arrived "$critical"; then
  got=$(received "$critical")
  if jq -e --arg t "$critical" '.rule == "Stakater functional test" and .priority == "Critical"
      and .output == ("Stakater functional test " + $t) and .output_fields["stakater.token"] == $t
      and .output_fields.stakater_test == "functional"' <<<"$got" >/dev/null 2>&1; then
    ok "the webhook got it with its rule, priority, output and the custom field"
  else
    fail "the webhook got it, but not as sent with the custom field: $got"
  fi
else
  fail "the Critical alert did not reach the webhook in ${TIMEOUT}s"
fi

# Control: a Debug alert, below the minimum priority, is not forwarded. A
# Critical alert sent after it is, so the pipeline was working all along.
debug="debug-$RUN"
after="after-$RUN"
code=$(alert Debug "$debug")
if [ "$code" = 200 ]; then ok "a Debug alert is accepted (200)"; else fail "a Debug alert got HTTP '$code', not 200"; fi
code=$(alert Critical "$after")
if eventually "$TIMEOUT" arrived "$after"; then
  sleep 5
  if arrived "$debug"; then
    fail "control: a Debug alert, below the minimum priority, reached the webhook"
  else
    ok "control: a Debug alert, below the minimum priority, is not forwarded"
  fi
else
  fail "the Critical alert after the Debug one did not reach the webhook (HTTP '$code')"
fi

# Controls: what is not a Falco alert is refused.
code=$(status -X POST -H 'Content-Type: application/json' --data '{"hello":"world"}' "$BASE/")
if [ "$code" = 400 ]; then ok "control: a body that is not a Falco alert is refused (400)"; else fail "control: a body that is not a Falco alert got HTTP '$code', not 400"; fi
code=$(status "$BASE/")
if [ "$code" = 400 ]; then ok "control: a GET of / is refused (400)"; else fail "control: a GET of / got HTTP '$code', not 400"; fi

[ "$failures" -eq 0 ] || {
  echo "$failures case(s) failed" >&2
  exit 1
}
echo "all cases passed"
