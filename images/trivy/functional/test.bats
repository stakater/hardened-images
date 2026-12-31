#!/usr/bin/env bats
# Functional test for trivy (ADR-010), in bats (story T.2, SA-9844). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh, once
# smoke/deploy.sh has started the pod "trivy" of the image under test in the
# test namespace.
#
# Proves trivy does the jobs trivy-operator's scan jobs give it that need no
# download, as such a job runs it: in a pod with a read-only root filesystem
# and no route to the internet, on files written there for the run.
#   - a GitHub token in a file is reported as an exposed secret, in that
#     file, and the scan exits with the exit code asked for;
#   - a requirements.txt is listed in a CycloneDX SBOM, each package with
#     its purl;
#   - a Kubernetes Deployment that may write to its root filesystem fails
#     check KSV-0014, with the checks built into trivy (no download).
# Controls: the same file without the token reports no secret and exits 0;
# an empty directory lists no package; a hardened Deployment does not fail
# KSV-0014; and a vulnerability scan with no database, told not to download
# one, fails and says why. A scan with a vulnerability database is not tested
# here: the factory has no offline copy a test may use yet (image.yaml notes).
# Each run works in its own directory, so a second run on the same namespace
# passes (scripts/smoke-test.sh runs it twice).
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  local run
  run="$(date +%s)$RANDOM"
  export RUN=$run
  # No "test" or "example" in a scanned path: trivy's secret scanner skips
  # files under such paths by design.
  export DIR="/tmp/scan-$run"
  # No version check and no telemetry: both would ask the internet.
  export OFFLINE="--cache-dir $DIR/cache --skip-version-check --disable-telemetry"
  kubectl -n "$NS" wait --for=condition=Ready pod/trivy --timeout="${TIMEOUT}s" >/dev/null 2>&1 || {
    echo "the trivy pod is not Ready in namespace $NS (smoke/deploy.sh starts it)" >&2
    return 1
  }
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# in_pod <bash script>: run it in the trivy pod, in this run's directory.
# kubectl exec has no deadline of its own (SA-10582): bounded gives it one.
in_pod() {
  bounded "$((TIMEOUT * 2))" kubectl -n "$NS" exec trivy -c trivy -- /bin/bash -c "mkdir -p '$DIR' && cd '$DIR' && $1" </dev/null
}
# put <path>: write stdin to <path> in this run's directory in the pod. It
# goes as base64 in the command: bounded runs kubectl in the background,
# where its standard input is /dev/null.
put() {
  local b64
  b64=$(base64 | tr -d '\n')
  in_pod "mkdir -p \"\$(dirname '$1')\" && printf %s '$b64' | base64 -d > '$1'"
}
# report <file>: a report trivy wrote in this run's directory, as JSON on stdout.
report() {
  bounded "$TIMEOUT" kubectl -n "$NS" exec trivy -c trivy -- cat "$DIR/$1" </dev/null
}

@test "a GitHub token in a file is reported as an exposed secret, in that file" {
  # A token of this run's own, in the form GitHub gives one (ghp_ and 36
  # letters and digits); it opens nothing.
  run in_pod "mkdir -p leak/app && printf 'GITHUB_TOKEN=ghp_%s\nLOG_LEVEL=info\n' \"\$(printf %s '$RUN' | sha256sum | cut -c1-36)\" > leak/app/settings.env &&
    trivy fs $OFFLINE --no-progress --scanners secret --format json --exit-code 3 --output leak.json leak"
  assert_failure 3
  run report leak.json
  assert_success
  local json=$output
  run jq -r '[.Results[]? | select(.Secrets != null) | .Secrets[] | select(.RuleID == "github-pat") | .Severity] | join(",")' <<<"$json"
  assert_success
  assert_output "CRITICAL"
  run jq -r '[.Results[]? | select((.Secrets // []) | length > 0) | .Target] | join(",")' <<<"$json"
  assert_output "app/settings.env"
}

@test "control: the same file without the token reports no secret, and the scan exits 0" {
  run in_pod "mkdir -p clean/app && printf 'GITHUB_TOKEN=\nLOG_LEVEL=info\n' > clean/app/settings.env &&
    trivy fs $OFFLINE --no-progress --scanners secret --format json --exit-code 3 --output clean.json clean"
  assert_success
  run report clean.json
  assert_success
  local json=$output
  run jq -r '[.Results[]? | (.Secrets // [])[]] | length' <<<"$json"
  assert_success
  assert_output "0"
}

@test "a requirements.txt is listed in a CycloneDX SBOM, each package with its purl" {
  printf 'flask==2.0.1\nrequests==2.25.0\n' | put sbom/requirements.txt
  run in_pod "trivy fs $OFFLINE --no-progress --format cyclonedx --output sbom.cdx.json sbom"
  assert_success
  run report sbom.cdx.json
  assert_success
  local json=$output
  run jq -r '.bomFormat' <<<"$json"
  assert_output "CycloneDX"
  run jq -r '[.components[]? | .purl // empty] | sort | join(",")' <<<"$json"
  assert_success
  assert_output "pkg:pypi/flask@2.0.1,pkg:pypi/requests@2.25.0"
}

@test "control: an empty directory lists no package" {
  run in_pod "mkdir -p empty && trivy fs $OFFLINE --no-progress --format cyclonedx --output empty.cdx.json empty"
  assert_success
  run report empty.cdx.json
  assert_success
  local json=$output
  run jq -r '.bomFormat' <<<"$json"
  assert_output "CycloneDX"
  run jq -r '[.components[]? | .purl // empty] | length' <<<"$json"
  assert_output "0"
}

# ksv14 <report JSON>: the failed checks that are KSV-0014 (the root
# filesystem is not read-only), by trivy's ID, whatever its zero padding.
ksv14='[.Results[]? | (.Misconfigurations // [])[] | select(.Status == "FAIL")
  | select(((.ID // "") | test("^KSV-?0*14$")) or ((.AVDID // "") | test("KSV-?0*14$"))) | .Severity] | join(",")'

@test "a Deployment that may write to its root filesystem fails KSV-0014, with the built-in checks" {
  put manifests/open/deployment.yaml <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
spec:
  selector:
    matchLabels:
      app: web
  template:
    metadata:
      labels:
        app: web
    spec:
      containers:
        - name: web
          image: registry.invalid/web:1.0
EOF
  run in_pod "trivy config $OFFLINE --skip-check-update --format json --output open.json manifests/open"
  assert_success
  run report open.json
  assert_success
  local json=$output
  run jq -r "$ksv14" <<<"$json"
  assert_success
  assert_output "HIGH"
}

@test "control: a hardened Deployment does not fail KSV-0014" {
  put manifests/hardened/deployment.yaml <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
spec:
  selector:
    matchLabels:
      app: web
  template:
    metadata:
      labels:
        app: web
    spec:
      securityContext:
        runAsNonRoot: true
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: web
          image: registry.invalid/web:1.0
          securityContext:
            readOnlyRootFilesystem: true
            allowPrivilegeEscalation: false
            runAsNonRoot: true
            capabilities:
              drop: ["ALL"]
EOF
  run in_pod "trivy config $OFFLINE --skip-check-update --format json --output hardened.json manifests/hardened"
  assert_success
  run report hardened.json
  assert_success
  local json=$output
  # The scan ran: trivy read the Deployment.
  run jq -r '[.Results[]? | .Target] | join(",")' <<<"$json"
  assert_output --partial "deployment.yaml"
  run jq -r "$ksv14" <<<"$json"
  assert_success
  assert_output ""
}

@test "control: a vulnerability scan with no database, told not to download one, fails and says why" {
  run in_pod "trivy fs --cache-dir '$DIR/no-db' --skip-version-check --disable-telemetry --no-progress --scanners vuln --skip-db-update sbom"
  assert_failure
  assert_output --partial "--skip-db-update cannot be specified on the first run"
}
