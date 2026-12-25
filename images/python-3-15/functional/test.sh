#!/usr/bin/env bash
# Functional test for python (ADR-010), run by scripts/smoke-test.sh with
# TEST_NAMESPACE, TEST_IMAGE and TEST_TIMEOUT. Everything runs as pods of the
# image under test, under restricted pod security (non-root, read-only root
# filesystem, no capabilities), with the scripts from a ConfigMap:
#   1. a small HTTP server written with the standard library answers a
#      client in another pod (UBI minimal's curl) with JSON it computed with
#      hashlib, sqlite3 and decimal;
#   2. the modules people need import and work: ssl (a default context loads
#      UBI's CA bundle), sqlite3, ctypes (calls libc), lzma, bz2, zlib and
#      zstd (each round-trips), readline, curses, uuid and pyexpat;
#   3. pip reports its version, and venv makes an environment with pip in it,
#      with no network, on a writable volume;
# Controls: a script that raises exits 1 with its traceback, and importing a
# module that does not exist fails with ModuleNotFoundError.
# Every object carries a suffix unique to the run, so the test can run twice
# in one namespace; against an image without Python (the do-nothing stand-in)
# every case fails.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
UID_=${TEST_RUN_AS_USER:-}
RUN=$(date +%s)$RANDOM
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=scripts/functional-lib.sh
. "$HERE/../../../scripts/functional-lib.sh"
# The client's image (UBI minimal, which has curl): a pin of tools.env, which
# the smoke test hands every functional test.
UBI_MINIMAL_IMAGE=${UBI_MINIMAL_IMAGE:?UBI_MINIMAL_IMAGE must be set (tools.env)}

failures=0
ok() { echo "ok   - $*"; }
fail() {
  echo "FAIL - $*" >&2
  failures=$((failures + 1))
}
cleanup() {
  kubectl -n "$NS" delete pod "py-server-$RUN" "py-client-$RUN" "py-checks-$RUN" "py-pip-$RUN" \
    "py-raise-$RUN" "py-missing-$RUN" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete configmap "py-$RUN" --ignore-not-found >/dev/null 2>&1 || true
}
trap cleanup EXIT

kubectl -n "$NS" create configmap "py-$RUN" \
  --from-literal=server.py='import decimal, hashlib, json, sqlite3
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        db = sqlite3.connect(":memory:")
        db.execute("create table t (n integer)")
        db.executemany("insert into t values (?)", [(i,) for i in range(1, 11)])
        total = db.execute("select sum(n) from t").fetchone()[0]
        body = json.dumps({
            "path": self.path,
            "sha256": hashlib.sha256(self.path.encode()).hexdigest(),
            "sqlite_sum": total,
            "decimal": str(decimal.Decimal("0.1") + decimal.Decimal("0.2")),
        }).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

ThreadingHTTPServer(("0.0.0.0", 8000), Handler).serve_forever()
' \
  --from-literal=checks.py='import bz2, ctypes, curses, lzma, pyexpat, readline, sqlite3, ssl, uuid, zlib
from compression import zstd
data = b"stakater " * 1000
for name, mod in (("lzma", lzma), ("bz2", bz2), ("zlib", zlib), ("zstd", zstd)):
    assert mod.decompress(mod.compress(data)) == data, name
ctx = ssl.create_default_context()
assert ctx.cert_store_stats()["x509_ca"] > 0, "no CA certificates loaded"
assert ctypes.CDLL(None).strlen(b"hello") == 5, "ctypes"
assert sqlite3.connect(":memory:").execute("select 6 * 7").fetchone()[0] == 42, "sqlite3"
assert uuid.uuid4().version == 4, "uuid"
p = pyexpat.ParserCreate(); seen = []
p.StartElementHandler = lambda n, a: seen.append(n)
p.Parse("<a><b/></a>", True)
assert seen == ["a", "b"], seen
print("checks ok:", ssl.OPENSSL_VERSION, "sqlite", sqlite3.sqlite_version, "readline", readline.backend)
' \
  --from-literal=raise.py='raise ValueError("control: this script raises")
' >/dev/null

# pod <name> <volume: yes|no> <command...>: a pod of the image under test.
pod() {
  local name=$1 vol=$2
  shift 2
  jq -n --arg name "$name" --arg image "$IMAGE" --arg cm "py-$RUN" --arg uid "$UID_" --arg vol "$vol" \
    --argjson cmd "$(printf '%s\n' "$@" | jq -R . | jq -s .)" '{
    apiVersion: "v1", kind: "Pod", metadata: { name: $name, labels: { "stakater.com/functional": "python" } },
    spec: ({ restartPolicy: "Never", terminationGracePeriodSeconds: 2, automountServiceAccountToken: false,
      securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
      containers: [ ({ name: "python", image: $image, imagePullPolicy: "IfNotPresent", command: $cmd,
        env: [ { name: "TMPDIR", value: "/work/tmp" } ],
        volumeMounts: ([ { name: "scripts", mountPath: "/app", readOnly: true } ]
          + (if $vol == "yes" then [ { name: "work", mountPath: "/work" } ] else [] end)),
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } }) ],
      volumes: ([ { name: "scripts", configMap: { name: $cm } } ]
        + (if $vol == "yes" then [ { name: "work", emptyDir: {} } ] else [] end)) }) }' |
    kubectl -n "$NS" apply -f - >/dev/null
}
finished() { # <pod>: true once the pod has succeeded or failed
  case "$(kubectl -n "$NS" get pod "$1" -o jsonpath='{.status.phase}' 2>/dev/null)" in Succeeded | Failed) return 0 ;; *) return 1 ;; esac
}
# run <name> <volume> <command...>: run a pod to its end; prints its exit code, then its log.
run() {
  local name=$1
  pod "$@"
  eventually "$TIMEOUT" finished "$name" || true
  kubectl -n "$NS" get pod "$name" -o jsonpath='{.status.containerStatuses[0].state.terminated.exitCode}' 2>/dev/null || true
  echo
  kubectl -n "$NS" logs "$name" 2>&1 || true
}

# 1. An HTTP server, asked by a client in another pod.
pod "py-server-$RUN" no python3 /app/server.py
if kubectl -n "$NS" wait --for=condition=Ready "pod/py-server-$RUN" --timeout="${TIMEOUT}s" >/dev/null 2>&1 &&
  eventually 30 sh -c "kubectl -n '$NS' get pod 'py-server-$RUN' -o jsonpath='{.status.podIP}' | grep -q ." &&
  client_pod "$NS" "py-client-$RUN" "$UID_" "$UBI_MINIMAL_IMAGE"; then
  ip=$(kubectl -n "$NS" get pod "py-server-$RUN" -o jsonpath='{.status.podIP}')
  want_sha=$(printf '%s' "/hello-$RUN" | sha256sum | cut -d' ' -f1)
  answer=""
  eventually 30 sh -c "kubectl -n '$NS' exec 'py-client-$RUN' -- curl -fsS --max-time 5 'http://$ip:8000/hello-$RUN' >/dev/null" || true
  answer=$(kubectl -n "$NS" exec "py-client-$RUN" -- curl -fsS --max-time 5 "http://$ip:8000/hello-$RUN" 2>&1 || true)
  if [ "$(jq -r '.sha256' <<<"$answer" 2>/dev/null)" = "$want_sha" ] &&
    [ "$(jq -r '.sqlite_sum' <<<"$answer" 2>/dev/null)" = "55" ] &&
    [ "$(jq -r '.decimal' <<<"$answer" 2>/dev/null)" = "0.3" ] &&
    [ "$(jq -r '.path' <<<"$answer" 2>/dev/null)" = "/hello-$RUN" ]; then
    ok "a Python HTTP server answers a client in another pod with what it computed (sha256, sqlite3 sum 55, decimal 0.3)"
  else
    fail "the HTTP server's answer is not what it should compute: $(head -c 300 <<<"$answer")"
  fi
else
  fail "the Python HTTP server did not become Ready, or the client pod did not start"
  kubectl -n "$NS" logs "py-server-$RUN" 2>&1 | tail -5 >&2 || true
fi

# 2. The modules people need.
out=$(run "py-checks-$RUN" no python3 /app/checks.py)
if [ "$(head -n1 <<<"$out")" = "0" ] && grep -q '^checks ok: OpenSSL 3' <<<"$out"; then
  ok "ssl, sqlite3, ctypes, lzma, bz2, zlib, zstd, readline, curses, uuid and pyexpat work: $(grep '^checks ok' <<<"$out" | cut -c11-)"
else
  fail "the module checks did not pass: $(tail -n 5 <<<"$out" | tr '\n' ' ')"
fi

# 3. pip, and a venv with pip in it, offline, on a writable volume.
out=$(run "py-pip-$RUN" yes sh -c 'mkdir -p /work/tmp && python3 -m pip --version && python3 -m venv /work/venv && /work/venv/bin/python -m pip --version')
if [ "$(head -n1 <<<"$out")" = "0" ] && [ "$(grep -c '^pip [0-9]' <<<"$out")" = "2" ] && grep -q '^pip .* from /work/venv/' <<<"$out"; then
  ok "pip reports its version, and venv makes an environment with pip in it, offline: $(grep -m1 '^pip ' <<<"$out" | cut -d' ' -f1-2)"
else
  fail "pip or venv did not work: $(tail -n 5 <<<"$out" | tr '\n' ' ')"
fi

# Controls.
out=$(run "py-raise-$RUN" no python3 /app/raise.py)
if [ "$(head -n1 <<<"$out")" = "1" ] && grep -q '^Traceback' <<<"$out" && grep -q '^ValueError: control: this script raises' <<<"$out"; then
  ok "(control) a script that raises exits 1 with its traceback"
else
  fail "(control) a script that raises did not exit 1 with its traceback: $(tail -n 3 <<<"$out" | tr '\n' ' ')"
fi
out=$(run "py-missing-$RUN" no python3 -c "import no_such_module_$RUN")
if [ "$(head -n1 <<<"$out")" = "1" ] && grep -q "^ModuleNotFoundError: No module named 'no_such_module_$RUN'" <<<"$out"; then
  ok "(control) importing a module that does not exist fails"
else
  fail "(control) importing a missing module did not fail as it should: $(tail -n 3 <<<"$out" | tr '\n' ' ')"
fi

[ "$failures" -eq 0 ] || {
  echo "python functional test: $failures case(s) failed" >&2
  exit 1
}
echo "python functional test: all cases passed"
