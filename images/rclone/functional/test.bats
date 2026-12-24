#!/usr/bin/env bats
# Functional test for rclone (ADR-010), in bats (story T.2, SA-9844). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh, once
# smoke/deploy.sh has started our own SeaweedFS (S3, the Service "seaweedfs")
# and the pod "rclone" of the image under test, in the test namespace, with
# an S3 remote "s3" configured from its environment.
#
# Proves rclone does its job, copying, checking and syncing files between
# local disk and S3, with nothing outside the namespace: every command runs
# in the rclone pod (read-only root filesystem, no route to the internet),
# against a bucket of this run's own on SeaweedFS.
#   - the remote configured from the environment is listed, with no
#     configuration file;
#   - copy of a directory (a binary file, text, a nested directory, an empty
#     file) to S3 puts every file there, and ls lists them with their sizes;
#   - check finds source and destination the same, and a copy back from S3
#     gives every file with the same content;
#   - sync, after a file changed, a file was added and one deleted locally,
#     makes S3 the same as the source: the new content, the new file, and the
#     deleted file removed from S3.
# Controls: the wrong secret is refused and lists nothing; and check reports
# a difference, naming the file, when one exists.
# rclone mount is not tested: it needs /dev/fuse, which a restricted pod
# never has.
# Each run uses its own bucket and directories, so a second run on the same
# namespace passes (scripts/smoke-test.sh runs it twice).
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  local run
  run="$(date +%s)$RANDOM"
  export RUN=$run
  export DEST="s3:rclone-functional-$run/data"
  export SRC="/tmp/source-$run"
  export OUT="/tmp/back-$run"
  kubectl -n "$NS" wait --for=condition=Ready pod/rclone --timeout="${TIMEOUT}s" >/dev/null 2>&1 || {
    echo "the rclone pod is not Ready in namespace $NS (smoke/deploy.sh starts it)" >&2
    return 1
  }
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# in_pod <bash script>: run it in the rclone pod. kubectl exec has no deadline
# of its own (SA-10582): bounded gives it one.
in_pod() {
  bounded "$TIMEOUT" kubectl -n "$NS" exec rclone -c rclone -- /bin/bash -c "$1" </dev/null
}
# rc <args>...: rclone in the pod, with the remote "s3" of its environment.
# One try at each level: a server that refuses must fail fast.
rc() {
  bounded "$TIMEOUT" kubectl -n "$NS" exec rclone -c rclone -- \
    rclone --retries 1 --low-level-retries 1 "$@" </dev/null
}
# sums <directory>: every regular file's path (relative) and SHA-256, sorted.
sums() {
  in_pod "set -e; cd '$1'; find . -type f -exec sha256sum {} + | sort"
}

@test "the S3 remote configured from the environment is listed, with no configuration file" {
  run rc listremotes
  assert_success
  assert_line "s3:"
}

@test "copy of a directory to S3 puts every file there, and ls lists them with their sizes" {
  run in_pod "set -e
    mkdir -p '$SRC/nested/deeper'
    head -c 3145728 /dev/urandom > '$SRC/random.bin'
    printf 'rclone functional test %s\n' '$RUN' > '$SRC/hello.txt'
    seq 1 20000 > '$SRC/nested/numbers.txt'
    printf 'deep\n' > '$SRC/nested/deeper/leaf.txt'
    : > '$SRC/empty'"
  assert_success
  run rc copy "$SRC" "$DEST"
  assert_success
  run rc lsf -R --files-only "$DEST"
  assert_success
  assert_equal "$(printf '%s\n' "$output" | sort | tr '\n' ' ')" "empty hello.txt nested/deeper/leaf.txt nested/numbers.txt random.bin "
  run rc ls "$DEST"
  assert_success
  assert_line --regexp "^ *3145728 random.bin$"
  assert_line --regexp "^ *0 empty$"
}

@test "check finds source and S3 the same, and a copy back from S3 gives every file with the same content" {
  run rc check "$SRC" "$DEST"
  assert_success
  assert_output --partial "0 differences found"
  assert_output --partial "5 matching files"
  run rc copy "$DEST" "$OUT"
  assert_success
  want=$(sums "$SRC")
  got=$(sums "$OUT")
  [ -n "$want" ]
  assert_equal "$(grep -c . <<<"$want")" 5
  assert_equal "$got" "$want"
}

@test "sync after a change, an addition and a deletion makes S3 the same as the source, and removes the deleted file" {
  run in_pod "set -e
    printf 'changed by sync, run %s\n' '$RUN' > '$SRC/hello.txt'
    printf 'added\n' > '$SRC/added.txt'
    rm '$SRC/nested/numbers.txt'"
  assert_success
  # Before the sync, S3 still has the deleted file.
  run rc lsf -R --files-only "$DEST"
  assert_line "nested/numbers.txt"
  run rc sync "$SRC" "$DEST"
  assert_success
  run rc lsf -R --files-only "$DEST"
  assert_success
  assert_equal "$(printf '%s\n' "$output" | sort | tr '\n' ' ')" "added.txt empty hello.txt nested/deeper/leaf.txt random.bin "
  refute_line "nested/numbers.txt"
  run rc cat "$DEST/hello.txt"
  assert_success
  assert_output "changed by sync, run $RUN"
  run rc check "$SRC" "$DEST"
  assert_success
  assert_output --partial "0 differences found"
}

@test "control: the wrong secret is refused and lists nothing" {
  run bounded "$TIMEOUT" kubectl -n "$NS" exec rclone -c rclone -- \
    env RCLONE_CONFIG_S3_SECRET_ACCESS_KEY="not-the-secret-$RUN" \
    rclone --retries 1 --low-level-retries 1 lsf -R "$DEST" </dev/null
  assert_failure
  assert_output --partial "SignatureDoesNotMatch"
  refute_output --partial "hello.txt"
}

@test "control: check reports a difference, naming the file, when source and S3 differ" {
  run in_pod "printf 'changed after the sync, not copied, run %s\n' '$RUN' > '$SRC/hello.txt'"
  assert_success
  run rc check "$SRC" "$DEST"
  assert_failure
  assert_output --partial "1 differences found"
  assert_output --partial "hello.txt"
}
