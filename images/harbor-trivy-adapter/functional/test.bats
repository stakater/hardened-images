#!/usr/bin/env bats
# Functional test for Harbor's Trivy adapter (ADR-010, story C.4 step 2,
# Jira SA-11102). Run by scripts/smoke-test.sh, through functional/test.sh and
# scripts/bats.sh, once the image is up as pod "smoke", started with the
# Redis address redis://redis:6379 and its working directories on an emptyDir
# (image.yaml smoke.env).
#
# Starts, in the namespace, the Redis the adapter queues its scan jobs in:
# the factory's Valkey (VALKEY_IMAGE, tools.env), a test fixture, never
# shipped, behind the Service redis. Proves, from a client pod (curl):
#   - the scanner API's metadata: the scanner is Trivy, the adapter reports
#     its pinned version (0.40.0), and it offers its two capabilities, a
#     vulnerability report and an SBOM, each for OCI and Docker manifests;
#   - a scan request is accepted (202, with an id), queued in Redis and picked
#     up by the worker, which runs Trivy: the registry it names does not
#     exist, so the job fails with Trivy's own error, and the report says so;
# Control: a report for a scan that was never requested is 404.
# Not here: a scan with a vulnerability database and an SBOM of a real
# artifact, which need Harbor itself (the Harbor chart's suite, SA-11106).
# A second run in the same namespace finds Valkey and its Service there and
# asks for a new scan, with a new id.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export POD=${TEST_POD:-smoke}
  local valkey=${VALKEY_IMAGE:?VALKEY_IMAGE must be set (tools.env)}
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  if ! kubectl -n "$NS" get pod trivy-redis >/dev/null 2>&1; then
    # No password on this fixture, so protected mode is turned off: with it on,
    # Valkey refuses every client that is not on its own loopback, and the
    # adapter answers 500 for every report (seen in PR #992's run).
    valkey_pod "$NS" trivy-redis trivy-adapter-redis "$valkey" --save "" --appendonly no --protected-mode no
  fi
  jq -n '{ apiVersion: "v1", kind: "Service", metadata: { name: "redis" },
    spec: { selector: { "stakater.com/functional": "trivy-adapter-redis" },
            ports: [ { port: 6379, targetPort: 6379 } ] } }' | kubectl -n "$NS" apply -f - >/dev/null
  # Redis must answer before any case asks the adapter (PR #992's run: the
  # first case ran while Valkey was still starting, and every report was 500).
  kubectl -n "$NS" wait --for=condition=Ready pod/trivy-redis --timeout="$((${TEST_TIMEOUT:-90} * 2))s" >/dev/null ||
    { echo "the test's Valkey (trivy-redis) did not become Ready" >&2; return 1; }
  client_pod "$NS" trivy-client "${TEST_RUN_AS_USER:-}"
  BASE="http://$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.podIP}'):8080"
  export BASE
  # The adapter reports ready once it reaches Redis.
  ready() { [ "$(kubectl -n "$NS" exec trivy-client -- curl -s -m 10 -o /dev/null -w '%{http_code}' "$BASE/probe/ready")" = 200 ]; }
  eventually "$((${TEST_TIMEOUT:-90} * 2))" ready || { echo "the adapter did not report ready (it does not reach Redis)" >&2; return 1; }
  # The adapter looked the name redis up before this test made its Service,
  # and the cluster's DNS keeps that answer, "no such host", for a while
  # (CoreDNS caches a denial for up to 30 s, per replica): PR #992's run
  # 52941891992 got "dial tcp: lookup redis ...: no such host". Wait until the
  # adapter's own lookups find the Service; any other answer is the cases'.
  resolves() {
    ! kubectl -n "$NS" exec trivy-client -- curl -s -m 15 -H "Accept: application/vnd.security.vulnerability.report; version=1.1" \
      "$BASE/api/v1/scan/dns-probe/report" | grep -q 'no such host'
  }
  eventually "$((${TEST_TIMEOUT:-90} * 2))" resolves || { echo "the adapter still cannot resolve the Service redis" >&2; return 1; }
}

teardown_file() {
  kubectl -n "$NS" delete pod trivy-client --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

curl_() { kubectl -n "$NS" exec trivy-client -- curl -s -m 15 "$@"; }

VULN='application/vnd.security.vulnerability.report; version=1.1'

@test "the metadata names Trivy, the adapter's pinned version 0.40.0, and its two capabilities" {
  run curl_ "$BASE/api/v1/metadata"
  assert_success
  run jq -e '.scanner.name == "Trivy"
    and .properties["org.label-schema.version"] == "0.40.0"
    and ([.capabilities[].type] | sort) == ["sbom", "vulnerability"]
    and ([.capabilities[].consumes_mime_types[]] | unique) == ["application/vnd.docker.distribution.manifest.v2+json", "application/vnd.oci.image.manifest.v1+json"]' <<<"$output"
  assert_success
}

@test "control: a report for a scan that was never requested is 404" {
  run curl_ -w '\n%{http_code}' -H "Accept: $VULN" "$BASE/api/v1/scan/never-requested-$RANDOM$RANDOM/report"
  # The adapter's own message, if the code is not 404, says why (a Redis error
  # is a 500 with "getting scan job: <the error>").
  [ "$(tail -n 1 <<<"$output")" = 404 ] || fail "expected 404, got: $output"
}

job_done() { # <id>: the report is no longer pending (302)
  [ "$(curl_ -o /dev/null -w '%{http_code}' -H "Accept: $VULN" "$BASE/api/v1/scan/$1/report")" != 302 ]
}

@test "a scan request is queued in Redis and the worker runs Trivy on it" {
  local body id
  body=$(jq -nc --arg d "sha256:$(printf '0%.0s' $(seq 64))" '{
    registry: { url: "http://registry.invalid", authorization: "" },
    artifact: { repository: "library/functional-test", digest: $d, mime_type: "application/vnd.oci.image.manifest.v1+json" },
    enabled_capabilities: [ { type: "vulnerability", produces_mime_types: ["application/vnd.security.vulnerability.report; version=1.1"] } ] }')
  run curl_ -w '\n%{http_code}' -X POST \
    -H 'Content-Type: application/vnd.scanner.adapter.scan.request+json; version=1.0' \
    -H 'Accept: application/vnd.scanner.adapter.scan.response+json; version=1.0' \
    --data "$body" "$BASE/api/v1/scan"
  assert_success
  assert_line --index 1 202
  id=$(head -n 1 <<<"$output" | jq -r '.id')
  [ -n "$id" ] && [ "$id" != null ] || fail "no scan id in: $output"
  eventually "$((${TEST_TIMEOUT:-90} * 2))" job_done "$id" || fail "the scan job $id was never picked up from Redis"
  run curl_ -w '\n%{http_code}' -H "Accept: $VULN" "$BASE/api/v1/scan/$id/report"
  assert_line --index 1 500
  # The job failed in Trivy (the registry it names does not exist), and the
  # report carries the error Trivy gave.
  head -n 1 <<<"$output" | grep -qi 'trivy' || fail "the failed job's error does not come from Trivy: $output"
}
