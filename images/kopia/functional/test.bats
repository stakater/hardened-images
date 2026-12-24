#!/usr/bin/env bats
# Functional test for kopia (ADR-010), in bats (story T.2, SA-9844). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh, once
# smoke/deploy.sh has started our own SeaweedFS (S3, the Service "seaweedfs",
# the bucket "kopia") and the pod "kopia" of the image under test, which
# serves a repository in that bucket (kopia server start, over TLS), in the
# test namespace.
#
# Proves kopia does its jobs, with nothing outside the namespace: every
# command runs in the kopia pod (read-only root filesystem, no route to the
# internet), with kopia from the image, against a repository of this run's
# own under its own prefix in the bucket, with its own configuration file.
#   - repository create makes an encrypted repository on S3;
#   - snapshot create of a directory (a binary file, text, a nested
#     directory, an empty file, a symbolic link) makes a snapshot the
#     repository lists;
#   - snapshot restore gives back every file with the same content, and
#     snapshot verify reads every file back from the repository;
#   - a second snapshot, after one file changed, makes a second snapshot;
#     the first one still restores the old content, and diff names the
#     change;
#   - a client connects to the repository server in the pod over TLS (the
#     certificate checked by its fingerprint) as a repository user, and takes
#     a snapshot through it that the server's repository lists;
#   - the server serves the web UI built here from source, logged in.
# Controls: the wrong repository password is refused and lists nothing; the
# server refuses a request with no login or a wrong one, and a repository
# user with the wrong password; and restoring a snapshot ID that does not
# exist fails and writes nothing.
# Each run uses its own prefix, password, configuration and directories, so a
# second run on the same namespace passes (scripts/smoke-test.sh runs it
# twice). bats runs the cases in this order; each starts from what the last
# left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  local run
  run="$(date +%s)$RANDOM"
  export RUN=$run
  # smoke/deploy.sh's S3 and server credentials (the test's only).
  export S3="s3 --bucket=kopia --endpoint=seaweedfs:8333 --disable-tls"
  export PREFIX="functional-$run/"
  export PASS="functional-test-only-password-$run"
  export CONF="/tmp/functional-$run/repository.config"
  export SRC="/tmp/source-$run"
  export OUT="/tmp/restore-$run"
  export SERVER_USER=smoke-admin
  export SERVER_PASSWORD=smoke-test-only-server-password
  export CLIENT_PASSWORD=smoke-test-only-client-password
  kubectl -n "$NS" wait --for=condition=Ready pod/kopia --timeout="${TIMEOUT}s" >/dev/null 2>&1 || {
    echo "the kopia pod is not Ready in namespace $NS (smoke/deploy.sh starts it)" >&2
    return 1
  }
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# in_pod <bash script>: run it in the kopia pod. kubectl exec has no deadline
# of its own (SA-10582): bounded gives it one.
in_pod() {
  bounded "$TIMEOUT" kubectl -n "$NS" exec kopia -c kopia -- /bin/bash -c "$1" </dev/null
}
# kopia_with <config file> <password> <args>...: kopia from the image, with
# that configuration file and password, not the server's, and a cache
# directory next to the file. The image's KOPIA_CACHE_DIRECTORY, /app/cache,
# is one directory for whatever repository the container connects to: kopia
# keeps the repository's format there, so a second repository with the same
# cache would be read with the server's (first CI run: "invalid repository
# password").
kopia_with() {
  local conf=$1 pass=$2
  shift 2
  bounded "$TIMEOUT" kubectl -n "$NS" exec kopia -c kopia -- \
    env KOPIA_CONFIG_PATH="$conf" KOPIA_CACHE_DIRECTORY="${conf%/*}/cache" KOPIA_PASSWORD="$pass" kopia "$@" </dev/null
}
k() { kopia_with "$CONF" "$PASS" "$@"; }
# sums <directory>: every regular file's path (relative) and SHA-256, and
# every link's target, sorted.
sums() {
  in_pod "set -e; cd '$1'; find . -type f -exec sha256sum {} + | sort; find . -type l -printf '%p -> %l\n' | sort"
}
# snapshot_ids: the IDs of this run's snapshots of $SRC, oldest first.
snapshot_ids() {
  local out
  out=$(k snapshot list "$SRC" --json 2>/dev/null) || return 1
  jq -r 'sort_by(.startTime) | .[].id' <<<"$out"
}
# curl_server <curl arguments>...: a request to the repository server, from
# inside the pod (TLS with the certificate it made, so -k).
curl_server() {
  in_pod "curl -sSk -o /dev/null -w '%{http_code}' $* https://127.0.0.1:51515/"
}
# fingerprint: the SHA-256 of the server's certificate, from its log.
fingerprint() {
  kubectl -n "$NS" logs kopia -c kopia | sed -n 's/^SERVER CERT SHA256: //p' | tail -n 1
}

@test "repository create makes an encrypted repository in a SeaweedFS bucket over S3" {
  # shellcheck disable=SC2086 # S3 is several arguments
  run k repository create $S3 --prefix="$PREFIX"
  assert_success
  run k repository status
  assert_success
  assert_output --partial "Storage type:        s3"
  assert_output --regexp "Encryption: +[A-Z]"
}

@test "snapshot create of a directory makes a snapshot the repository lists" {
  run in_pod "set -e
    mkdir -p '$SRC/nested/deeper'
    head -c 3145728 /dev/urandom > '$SRC/random.bin'
    printf 'kopia functional test %s\n' '$RUN' > '$SRC/hello.txt'
    seq 1 20000 > '$SRC/nested/numbers.txt'
    printf 'deep\n' > '$SRC/nested/deeper/leaf.txt'
    : > '$SRC/empty'
    ln -s nested/numbers.txt '$SRC/link'"
  assert_success
  run k snapshot create "$SRC" --json
  assert_success
  # run gives stdout and stderr together: read only the JSON.
  id=$(printf '%s\n' "$output" | jq -rR 'fromjson? | .id // empty' | head -n 1)
  [ -n "$id" ] || {
    printf '%s\n' "$output" | tail -n 5
    false
  }
  run snapshot_ids
  assert_success
  assert_output "$id"
}

@test "snapshot restore gives back every file with the same content, and verify reads every file back" {
  id=$(snapshot_ids | head -n 1)
  [ -n "$id" ]
  run k snapshot restore "$id" "$OUT"
  assert_success
  want=$(sums "$SRC")
  got=$(sums "$OUT")
  [ -n "$want" ]
  assert_equal "$got" "$want"
  assert_equal "$(grep -c . <<<"$want")" 6
  run k snapshot verify --verify-files-percent=100
  assert_success
  assert_output --regexp "Read [1-9][0-9]* files"
}

@test "a second snapshot after a change; the first still restores the old content, and diff names the change" {
  run in_pod "printf 'changed %s\n' '$RUN' > '$SRC/hello.txt'"
  assert_success
  run k snapshot create "$SRC"
  assert_success
  run snapshot_ids
  assert_success
  assert_equal "$(printf '%s\n' "$output" | grep -c .)" 2
  first=$(printf '%s\n' "$output" | head -n 1)
  second=$(printf '%s\n' "$output" | tail -n 1)
  run k diff "$first" "$second"
  assert_success
  assert_output --partial "changed ./hello.txt"
  run k snapshot restore "$first/hello.txt" "$OUT-first.txt"
  assert_success
  run in_pod "cat '$OUT-first.txt'"
  assert_output "kopia functional test $RUN"
}

@test "a client takes a snapshot through the repository server, over TLS, as a repository user" {
  fp=$(fingerprint)
  [ -n "$fp" ]
  conf="/tmp/client-$RUN/repository.config"
  run kopia_with "$conf" "$CLIENT_PASSWORD" repository connect server --url=https://127.0.0.1:51515 \
    --server-cert-fingerprint="$fp" --override-username=smoke --override-hostname=client
  assert_success
  assert_output --partial "Connected to repository API Server"
  run in_pod "mkdir -p '$SRC-client' && printf 'through the server %s\n' '$RUN' > '$SRC-client/c.txt'"
  assert_success
  run kopia_with "$conf" "$CLIENT_PASSWORD" snapshot create "$SRC-client"
  assert_success
  assert_output --partial "Created snapshot"
  # The server's own connection (its repository, not this run's) lists it.
  run bounded "$TIMEOUT" kubectl -n "$NS" exec kopia -c kopia -- kopia snapshot list --all </dev/null
  assert_success
  assert_output --partial "smoke@client:$SRC-client"
}

@test "the server serves the web UI built here, logged in" {
  run in_pod "curl -sSfk -u '$SERVER_USER:$SERVER_PASSWORD' https://127.0.0.1:51515/"
  assert_success
  assert_output --partial "built from source by Stakater"
  asset=$(printf '%s\n' "$output" | grep -o 'assets/index-[A-Za-z0-9_-]*\.js' | head -n 1)
  [ -n "$asset" ]
  run in_pod "curl -sSfk -o /dev/null -w '%{http_code}' -u '$SERVER_USER:$SERVER_PASSWORD' https://127.0.0.1:51515/$asset"
  assert_success
  assert_output "200"
}

@test "control: the wrong repository password is refused and lists nothing" {
  conf="/tmp/wrong-$RUN/repository.config"
  # shellcheck disable=SC2086 # S3 is several arguments
  run kopia_with "$conf" "not-the-password-$RUN" repository connect $S3 --prefix="$PREFIX"
  assert_failure
  assert_output --partial "invalid repository password"
  run kopia_with "$conf" "not-the-password-$RUN" snapshot list --all
  assert_failure
  refute_output --partial "$SRC"
}

@test "control: the server refuses no login, a wrong login, and a repository user's wrong password" {
  run curl_server
  assert_success
  assert_output "401"
  run curl_server -u "'$SERVER_USER:not-the-password'"
  assert_success
  assert_output "401"
  fp=$(fingerprint)
  [ -n "$fp" ]
  run kopia_with "/tmp/client-wrong-$RUN/repository.config" "not-the-password-$RUN" repository connect server \
    --url=https://127.0.0.1:51515 --server-cert-fingerprint="$fp" --override-username=smoke --override-hostname=client
  assert_failure
  assert_output --partial "access denied"
}

@test "control: restoring a snapshot ID that does not exist fails and writes nothing" {
  run k snapshot restore 0123456789abcdef0123456789abcdef "$OUT-none"
  assert_failure
  assert_output --partial "not found"
  run in_pod "test -e '$OUT-none'"
  assert_failure
}
