#!/usr/bin/env bats
# Functional test for SeaweedFS (ADR-010). Run by scripts/smoke-test.sh,
# through functional/test.sh and scripts/bats.sh, once the image is up as pod
# "smoke": weed mini, with its S3 gateway on 8333 and the credentials of
# image.yaml's smoke.env.
#
# Proves, with the AWS CLI (AWS_CLI_IMAGE) from a client pod in the same
# namespace, its jobs as an S3 store: a bucket is made, an object put, read
# back byte for byte and listed; and Object Lock: a bucket made with it has
# versioning and Object Lock on, and a version under COMPLIANCE retention or
# a legal hold cannot be deleted, while it can be once the hold is released.
# Controls: wrong credentials are refused, an object never put is not found,
# and a bucket made without Object Lock refuses a retention.
# Each run uses its own bucket names, so a second run on the same pod passes.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export POD=${TEST_POD:-smoke}
  export RUN="fn-$(date +%s)-$RANDOM"
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  client_pod "$NS" seaweedfs-client "${TEST_RUN_AS_USER:-}" "${AWS_CLI_IMAGE:?AWS_CLI_IMAGE must be set (tools.env)}"
  ENDPOINT="http://$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.podIP}'):8333"
  # The credentials the server was started with (image.yaml's smoke.env).
  KEY=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.spec.containers[0].env[?(@.name=="AWS_ACCESS_KEY_ID")].value}')
  SECRET=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.spec.containers[0].env[?(@.name=="AWS_SECRET_ACCESS_KEY")].value}')
  export ENDPOINT KEY SECRET
}

teardown_file() {
  kubectl -n "$NS" delete pod seaweedfs-client --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
}

# aws_ <secret> <aws arguments...>: one AWS CLI call in the client pod. Stdin
# goes through, for "s3 cp -". One attempt, short timeouts: a server that is
# not there fails fast.
aws_() {
  local secret=$1
  shift
  kubectl -n "$NS" exec -i seaweedfs-client -- env AWS_ACCESS_KEY_ID="$KEY" AWS_SECRET_ACCESS_KEY="$secret" \
    AWS_DEFAULT_REGION=us-east-1 AWS_MAX_ATTEMPTS=1 AWS_PAGER= \
    aws --endpoint-url "$ENDPOINT" --cli-connect-timeout 5 --cli-read-timeout 30 "$@"
}
s3() { aws_ "$SECRET" "$@" </dev/null; }
version_of() { s3 s3api list-object-versions --bucket "$1" --prefix "$2" --query 'Versions[0].VersionId' --output text; }

@test "control: a request with the wrong secret is refused" {
  run aws_ not-the-secret s3api list-buckets </dev/null
  assert_failure
  assert_output --partial SignatureDoesNotMatch
}

@test "a bucket is made, and an object put into it reads back the same and is listed" {
  run s3 s3api create-bucket --bucket "$RUN-plain"
  assert_success
  run aws_ "$SECRET" s3 cp - "s3://$RUN-plain/greeting.txt" <<<"hello from $RUN"
  assert_success
  run s3 s3 cp "s3://$RUN-plain/greeting.txt" -
  assert_success
  assert_output "hello from $RUN"
  run s3 s3api list-objects-v2 --bucket "$RUN-plain" --query 'Contents[].Key' --output text
  assert_success
  assert_output greeting.txt
}

@test "control: an object that was never put is not found" {
  run s3 s3api head-object --bucket "$RUN-plain" --key never-put.txt
  assert_failure
  assert_output --partial 404
}

@test "a bucket made with Object Lock has Object Lock and versioning on" {
  run s3 s3api create-bucket --bucket "$RUN-locked" --object-lock-enabled-for-bucket
  assert_success
  run s3 s3api get-object-lock-configuration --bucket "$RUN-locked" --query ObjectLockConfiguration.ObjectLockEnabled --output text
  assert_output Enabled
  run s3 s3api get-bucket-versioning --bucket "$RUN-locked" --query Status --output text
  assert_output Enabled
}

@test "a version under COMPLIANCE retention cannot be deleted, and stays readable" {
  until=$(date -u -d "@$(($(date +%s) + 86400))" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r "$(($(date +%s) + 86400))" +%Y-%m-%dT%H:%M:%SZ)
  run s3 s3api put-object --bucket "$RUN-locked" --key audit.log --object-lock-mode COMPLIANCE --object-lock-retain-until-date "$until"
  assert_success
  v=$(version_of "$RUN-locked" audit.log)
  [ -n "$v" ] && [ "$v" != None ] || fail "no version of audit.log: '$v'"
  run s3 s3api get-object-retention --bucket "$RUN-locked" --key audit.log --version-id "$v" --query Retention.Mode --output text
  assert_output COMPLIANCE
  run s3 s3api delete-object --bucket "$RUN-locked" --key audit.log --version-id "$v"
  assert_failure
  assert_output --partial AccessDenied
  run s3 s3api delete-object --bucket "$RUN-locked" --key audit.log --version-id "$v" --bypass-governance-retention
  assert_failure
  assert_output --partial AccessDenied
  run s3 s3api head-object --bucket "$RUN-locked" --key audit.log --version-id "$v"
  assert_success
}

@test "a version under a legal hold cannot be deleted until the hold is released" {
  run s3 s3api put-object --bucket "$RUN-locked" --key held.log --object-lock-legal-hold-status ON
  assert_success
  v=$(version_of "$RUN-locked" held.log)
  [ -n "$v" ] && [ "$v" != None ] || fail "no version of held.log: '$v'"
  run s3 s3api delete-object --bucket "$RUN-locked" --key held.log --version-id "$v"
  assert_failure
  assert_output --partial AccessDenied
  run s3 s3api put-object-legal-hold --bucket "$RUN-locked" --key held.log --version-id "$v" --legal-hold Status=OFF
  assert_success
  run s3 s3api delete-object --bucket "$RUN-locked" --key held.log --version-id "$v"
  assert_success
}

@test "control: a bucket made without Object Lock refuses a retention" {
  run s3 s3api put-object --bucket "$RUN-plain" --key retained.txt --object-lock-mode COMPLIANCE --object-lock-retain-until-date 2099-01-01T00:00:00Z
  assert_failure
  assert_output --partial InvalidRequest
}
