#!/usr/bin/env bats
# Functional test for openbao-snapshot-agent (ADR-010), in bats (story T.2,
# SA-9844). Run by scripts/smoke-test.sh, through functional/test.sh and
# scripts/bats.sh, once smoke/deploy.sh has started, in the test namespace,
# our own OpenBao (raft, unsealed, Kubernetes auth with the roles "snapshot"
# and "other"), our own SeaweedFS (S3, the Service "seaweedfs") and the pod
# "agent" of the image under test, with the service account "snapshot".
#
# Proves the agent does its job, end to end, as a CronJob's job runs it:
# /bao-snapshot.sh logs in to OpenBao with the pod's service account token,
# takes a raft snapshot and uploads it with rclone (the script deviation,
# patch 0003) to a bucket of this run's own, through s3cmd's variables.
#   - the run exits 0, and exactly one object bao_<date>.snapshot lands under
#     S3_URI, with a non-zero size, and it is a raft snapshot (gzip: what
#     bao operator raft snapshot save writes).
# Control: with the role "other", bound to another service account, OpenBao
# refuses the login: the run exits non-zero and nothing lands under its
# S3_URI.
# S3_EXPIRE_DAYS (deleting old snapshots) is not tested: objects cannot be
# made older than a day here.
# Each run uses its own bucket, and empties /bao-snapshots first, so a second
# run on the same namespace passes (scripts/smoke-test.sh runs it twice).

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  local run
  run="snap-$(date +%s)$RANDOM"
  export BUCKET=$run
  kubectl -n "$NS" wait --for=condition=Ready pod/agent --timeout="${TIMEOUT}s" >/dev/null 2>&1 || {
    echo "the agent pod is not Ready in namespace $NS (smoke/deploy.sh starts it)" >&2
    return 1
  }
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  client_pod "$NS" snapshot-client "${TEST_RUN_AS_USER:-}" "${AWS_CLI_IMAGE:?AWS_CLI_IMAGE must be set (tools.env)}" || {
    echo "the S3 client pod did not start" >&2
    return 1
  }
  # The credentials SeaweedFS was started with (smoke/deploy.sh).
  KEY=$(kubectl -n "$NS" get pod seaweedfs -o jsonpath='{.spec.containers[0].env[?(@.name=="AWS_ACCESS_KEY_ID")].value}')
  SECRET=$(kubectl -n "$NS" get pod seaweedfs -o jsonpath='{.spec.containers[0].env[?(@.name=="AWS_SECRET_ACCESS_KEY")].value}')
  export KEY SECRET
  s3 s3api create-bucket --bucket "$BUCKET" >/dev/null || {
    echo "could not make the bucket $BUCKET on SeaweedFS" >&2
    return 1
  }
}

teardown_file() {
  kubectl -n "$NS" delete pod snapshot-client --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# s3 <aws arguments...>: one AWS CLI call in the client pod, against
# SeaweedFS. Short timeouts: a server that is not there fails fast.
s3() {
  kubectl -n "$NS" exec -i snapshot-client -- env AWS_ACCESS_KEY_ID="$KEY" AWS_SECRET_ACCESS_KEY="$SECRET" \
    AWS_DEFAULT_REGION=us-east-1 AWS_MAX_ATTEMPTS=1 AWS_PAGER= \
    aws --endpoint-url http://seaweedfs:8333 --cli-connect-timeout 5 --cli-read-timeout 30 "$@"
}
# objects <prefix>: "<key> <size>" per object under it, nothing if none.
objects() {
  s3 s3api list-objects-v2 --bucket "$BUCKET" --prefix "$1" \
    --query 'Contents[].[Key, Size]' --output text </dev/null | grep -v '^None$' || true
}
# agent <S3_URI> [VAR=value...]: the snapshot script in the agent pod, as a
# CronJob runs it, from an empty /bao-snapshots.
agent() {
  local uri=$1
  shift
  bounded "$TIMEOUT" kubectl -n "$NS" exec agent -c agent -- \
    /bin/sh -c 'rm -f /bao-snapshots/* && exec env "$@" /bao-snapshot.sh' sh S3_URI="$uri" "$@" </dev/null
}

@test "a raft snapshot of OpenBao lands in the bucket, with a non-zero size" {
  run agent "s3://$BUCKET/ok/"
  assert_success
  assert_output --partial "Using OpenBao auth path: kubernetes"
  run objects ok/
  assert_success
  [ "$(printf '%s\n' "$output" | grep -c .)" = 1 ] || fail "expected exactly one object under ok/, got: $output"
  assert_output --regexp '^ok/bao_[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{4}\.snapshot[[:space:]]+[1-9][0-9]*$'
  key=$(printf '%s\n' "$output" | awk '{ print $1 }')
  # A raft snapshot is a gzip archive: its first two bytes are 1f 8b.
  run bash -c "kubectl -n '$NS' exec -i snapshot-client -- env AWS_ACCESS_KEY_ID='$KEY' AWS_SECRET_ACCESS_KEY='$SECRET' \
    AWS_DEFAULT_REGION=us-east-1 AWS_MAX_ATTEMPTS=1 aws --endpoint-url http://seaweedfs:8333 s3 cp 's3://$BUCKET/$key' - </dev/null | head -c 2 | od -An -tx1 | tr -d ' \n'"
  assert_output 1f8b
}

@test "control: with a role bound to another service account, the login is refused and nothing is uploaded" {
  run agent "s3://$BUCKET/wrong/" BAO_ROLE=other
  assert_failure
  run objects wrong/
  assert_success
  assert_output ""
}
