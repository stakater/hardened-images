#!/usr/bin/env bats
# Functional test for restic (ADR-010), in bats (story T.2, SA-9844). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh, once
# smoke/deploy.sh has started our own SeaweedFS (S3, the Service "seaweedfs")
# and the pod "restic" of the image under test, in the test namespace.
#
# Proves restic does its job, backing files up to an S3 repository and
# restoring them, with nothing outside the namespace: every command runs in
# the restic pod (read-only root filesystem, no route to the internet),
# through the image's entrypoint, against a repository of this run's own in
# a SeaweedFS bucket.
#   - init makes an encrypted repository on S3;
#   - backup of a directory (a binary file, text, a nested directory, an
#     empty file, a symbolic link) makes a snapshot the repository lists;
#   - restore of that snapshot gives back every file with the same content,
#     and check finds the repository sound;
#   - a second backup, after one file changed, makes a second snapshot; the
#     first one still restores the old content, and diff names the change;
#   - forget --prune keeps the newest snapshot only.
# Controls: the wrong password is refused and lists nothing; and restoring a
# snapshot ID that does not exist fails and writes nothing.
# Each run uses its own bucket, password and directories, so a second run on
# the same namespace passes (scripts/smoke-test.sh runs it twice).
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  local run
  run="$(date +%s)$RANDOM"
  export RUN=$run
  export REPO="s3:http://seaweedfs:8333/restic-functional-$run"
  export PASS="functional-test-only-password-$run"
  export SRC="/tmp/source-$run"
  export OUT="/tmp/restore-$run"
  kubectl -n "$NS" wait --for=condition=Ready pod/restic --timeout="${TIMEOUT}s" >/dev/null 2>&1 || {
    echo "the restic pod is not Ready in namespace $NS (smoke/deploy.sh starts it)" >&2
    return 1
  }
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# in_pod <bash script>: run it in the restic pod. kubectl exec has no deadline
# of its own (SA-10582): bounded gives it one.
in_pod() {
  bounded "$TIMEOUT" kubectl -n "$NS" exec restic -c restic -- /bin/bash -c "$1" </dev/null
}
# restic_with <password> <args>...: restic, through the image's entrypoint,
# on this run's repository.
restic_with() {
  local pass=$1
  shift
  bounded "$TIMEOUT" kubectl -n "$NS" exec restic -c restic -- \
    env RESTIC_REPOSITORY="$REPO" RESTIC_PASSWORD="$pass" /entrypoint.sh "$@" </dev/null
}
r() { restic_with "$PASS" "$@"; }
# sums <directory>: every regular file's path (relative) and SHA-256, and
# every link's target, sorted.
sums() {
  in_pod "set -e; cd '$1'; find . -type f -exec sha256sum {} + | sort; find . -type l -printf '%p -> %l\n' | sort"
}
# snapshot_ids: the IDs of this run's repository's snapshots, oldest first.
snapshot_ids() {
  local out
  out=$(r snapshots --json 2>/dev/null) || return 1
  jq -r 'sort_by(.time) | .[].id' <<<"$out"
}

@test "init makes an encrypted repository in a SeaweedFS bucket over S3" {
  run r init
  assert_success
  assert_output --partial "created restic repository"
  run r cat config
  assert_success
  assert_output --partial '"version"'
}

@test "backup of a directory makes a snapshot the repository lists" {
  run in_pod "set -e
    mkdir -p '$SRC/nested/deeper'
    head -c 3145728 /dev/urandom > '$SRC/random.bin'
    printf 'restic functional test %s\n' '$RUN' > '$SRC/hello.txt'
    seq 1 20000 > '$SRC/nested/numbers.txt'
    printf 'deep\n' > '$SRC/nested/deeper/leaf.txt'
    : > '$SRC/empty'
    ln -s nested/numbers.txt '$SRC/link'"
  assert_success
  run r backup "$SRC" --tag functional --json
  assert_success
  # run gives stdout and stderr together: read only the JSON lines.
  id=$(printf '%s\n' "$output" | jq -rR 'fromjson? | select(.message_type == "summary") | .snapshot_id')
  [ -n "$id" ] && [ "$id" != null ] || {
    printf '%s\n' "$output" | tail -n 5
    false
  }
  run snapshot_ids
  assert_success
  assert_output --partial "$id"
  assert_equal "$(printf '%s\n' "$output" | grep -c .)" 1
}

@test "restore of the snapshot gives back every file with the same content, and check finds the repository sound" {
  id=$(snapshot_ids | head -n 1)
  [ -n "$id" ]
  run r restore "$id" --target "$OUT"
  assert_success
  want=$(sums "$SRC")
  got=$(sums "$OUT$SRC")
  [ -n "$want" ]
  assert_equal "$got" "$want"
  assert_equal "$(grep -c . <<<"$want")" 6
  run r check --read-data
  assert_success
  assert_output --partial "no errors were found"
}

@test "a second backup after a change makes a second snapshot; the first still restores the old content, and diff names the change" {
  run in_pod "printf 'changed %s\n' '$RUN' > '$SRC/hello.txt'"
  assert_success
  run r backup "$SRC" --tag functional
  assert_success
  run snapshot_ids
  assert_success
  assert_equal "$(printf '%s\n' "$output" | grep -c .)" 2
  first=$(printf '%s\n' "$output" | head -n 1)
  second=$(printf '%s\n' "$output" | tail -n 1)
  run r diff "$first" "$second"
  assert_success
  assert_line --regexp "^M +$SRC/hello.txt$"
  run r restore "$first" --target "$OUT-first" --include "$SRC/hello.txt"
  assert_success
  run in_pod "cat '$OUT-first$SRC/hello.txt'"
  assert_output "restic functional test $RUN"
}

@test "forget --prune keeps the newest snapshot only" {
  newest=$(snapshot_ids | tail -n 1)
  [ -n "$newest" ]
  run r forget --keep-last 1 --prune
  assert_success
  run snapshot_ids
  assert_success
  assert_output "$newest"
}

@test "control: the wrong password is refused and lists nothing" {
  run restic_with "not-the-password-$RUN" snapshots
  assert_failure
  assert_output --partial "wrong password"
  refute_output --partial "$SRC"
}

@test "control: restoring a snapshot ID that does not exist fails and writes nothing" {
  run r restore 0123456789abcdef --target "$OUT-none"
  assert_failure
  assert_output --regexp "no matching ID found|no snapshot matched|snapshot .* not found"
  run in_pod "test -e '$OUT-none'"
  assert_failure
}
