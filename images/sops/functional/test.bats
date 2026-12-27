#!/usr/bin/env bats
# Functional test for sops (ADR-010), in bats (story T.2, SA-9844). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh, once
# smoke/deploy.sh has started the pod "sops" of the image under test in the
# test namespace.
#
# Proves sops does its job, encrypting files to an age key and decrypting
# them with it, with nothing outside the namespace: every sops command runs
# in the sops pod (read-only root filesystem, no route to the internet).
# Two age key pairs are made for the run, on the host (functional/age-key.sh:
# the image has no age-keygen, as upstream's has none).
#   - a YAML file encrypted to key A keeps its keys and hides every value;
#   - decrypted with key A, it is the original, byte for byte;
#   - a Kubernetes Secret encrypted with --encrypted-regex keeps its metadata
#     readable and hides only data and stringData, and decrypts back;
#   - a binary file round-trips unchanged;
#   - a file encrypted to keys A and B decrypts with either;
#   - a PGP key made in the pod with gpg (UBI's, which sops runs) encrypts
#     and decrypts a file.
# Controls: key B cannot decrypt a file encrypted to key A only, and prints
# none of its secret; a file whose ciphertext was changed is refused; and
# with an empty keyring the PGP-encrypted file is refused.
# Each run uses its own keys and files, so a second run on the same
# namespace passes (scripts/smoke-test.sh runs it twice).
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  local run keys
  run="$(date +%s)$RANDOM"
  export RUN=$run
  export DIR="/tmp/sops-functional-$run"
  export SECRET="functional-test-only-value-$run"
  keys=$("$BATS_TEST_DIRNAME/age-key.sh") || return 1
  export KEY_A=${keys%%$'\n'*} RECIPIENT_A=${keys##*$'\n'}
  keys=$("$BATS_TEST_DIRNAME/age-key.sh") || return 1
  export KEY_B=${keys%%$'\n'*} RECIPIENT_B=${keys##*$'\n'}
  kubectl -n "$NS" wait --for=condition=Ready pod/sops --timeout="${TIMEOUT}s" >/dev/null 2>&1 || {
    echo "the sops pod is not Ready in namespace $NS (smoke/deploy.sh starts it)" >&2
    return 1
  }
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# same <file> <file>, in a pod script: the two files have the same content
# (UBI minimal has no cmp).
# shellcheck disable=SC2016 # expanded in the pod, not here
SAME='same() { [ "$(sha256sum < "$1")" = "$(sha256sum < "$2")" ]; }; '
# in_pod <bash script>: run it in the sops pod, in this run's directory, with
# no age key. kubectl exec has no deadline of its own (SA-10582): bounded
# gives it one.
in_pod() {
  bounded "$TIMEOUT" kubectl -n "$NS" exec sops -c sops -- /bin/bash -c "$SAME mkdir -p '$DIR' && cd '$DIR' && $1" </dev/null
}
# sops_with <age identity> <args>...: sops in the pod, in this run's
# directory, with that key (SOPS_AGE_KEY) and no version check (no internet).
sops_with() {
  local key=$1
  shift
  bounded "$TIMEOUT" kubectl -n "$NS" exec sops -c sops -- \
    env SOPS_AGE_KEY="$key" /bin/bash -c "cd '$DIR' && exec sops \"\$@\"" sops "$@" </dev/null
}

@test "a YAML file encrypted to an age key keeps its keys and hides every value" {
  run in_pod "printf 'user: alice\npassword: $SECRET\nport: 5432\n' > plain.yaml &&
    sops encrypt --age '$RECIPIENT_A' plain.yaml > enc.yaml && cat enc.yaml"
  assert_success
  refute_output --partial "$SECRET"
  refute_output --partial "alice"
  assert_output --regexp "password: ENC\[AES256_GCM,data:"
  assert_output --regexp "user: ENC\[AES256_GCM,data:"
  assert_output --partial "recipient: $RECIPIENT_A"
  assert_output --partial "mac: ENC[AES256_GCM,data:"
}

@test "decrypted with the same age key, it is the original, byte for byte" {
  run sops_with "$KEY_A" decrypt --output dec.yaml enc.yaml
  assert_success
  run in_pod "same plain.yaml dec.yaml && cat dec.yaml"
  assert_success
  assert_output --partial "password: $SECRET"
}

@test "control: another age key cannot decrypt it, and prints none of its secret" {
  run sops_with "$KEY_B" decrypt enc.yaml
  assert_failure
  refute_output --partial "$SECRET"
  assert_output --partial "Failed to get the data key"
}

@test "control: a file whose ciphertext was changed is refused" {
  # Double one character of the password's ciphertext: it no longer
  # authenticates, and sops must not hand back what it decrypted.
  run in_pod "sed -E 's/^(password: ENC\[AES256_GCM,data:)(.)/\1\2\2/' enc.yaml > tampered.yaml &&
    ! same enc.yaml tampered.yaml"
  assert_success
  run sops_with "$KEY_A" decrypt tampered.yaml
  assert_failure
  refute_output --partial "$SECRET"
}

@test "a Kubernetes Secret with --encrypted-regex keeps its metadata readable and hides only its data" {
  run in_pod "printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: db-$RUN\n  namespace: apps\ntype: Opaque\nstringData:\n  password: $SECRET\n' > secret.yaml &&
    sops encrypt --age '$RECIPIENT_A' --encrypted-regex '^(data|stringData)\$' secret.yaml > secret.enc.yaml && cat secret.enc.yaml"
  assert_success
  refute_output --partial "$SECRET"
  assert_output --partial "name: db-$RUN"
  assert_output --partial "kind: Secret"
  assert_output --regexp "password: ENC\[AES256_GCM,data:"
  run sops_with "$KEY_A" decrypt secret.enc.yaml
  assert_success
  assert_output --partial "password: $SECRET"
  assert_output --partial "name: db-$RUN"
}

@test "a binary file round-trips unchanged" {
  run in_pod "head -c 65536 /dev/urandom > blob.bin &&
    sops encrypt --age '$RECIPIENT_A' --input-type binary --output-type json blob.bin > blob.enc.json &&
    ! same blob.bin blob.enc.json"
  assert_success
  run sops_with "$KEY_A" decrypt --input-type json --output-type binary --output blob.out blob.enc.json
  assert_success
  run in_pod "same blob.bin blob.out"
  assert_success
}

@test "a file encrypted to two age keys decrypts with either" {
  run in_pod "sops encrypt --age '$RECIPIENT_A,$RECIPIENT_B' plain.yaml > both.yaml"
  assert_success
  run sops_with "$KEY_A" decrypt both.yaml
  assert_success
  assert_output --partial "password: $SECRET"
  run sops_with "$KEY_B" decrypt both.yaml
  assert_success
  assert_output --partial "password: $SECRET"
}

@test "a PGP key made in the pod with UBI's gpg encrypts and decrypts a file" {
  # A key of this run's own, with no passphrase, in a keyring of its own:
  # sops runs gpg for PGP keys, and the image carries UBI's.
  run in_pod "export GNUPGHOME=\$PWD/gnupg && mkdir -m 700 -p \$GNUPGHOME &&
    gpg --batch --passphrase '' --quick-gen-key 'sops functional test $RUN <test@example.invalid>' ed25519 cert never >/dev/null 2>&1 &&
    fpr=\$(gpg --batch --with-colons --list-keys test@example.invalid | awk -F: '\$1 == \"fpr\" { print \$10; exit }') &&
    gpg --batch --passphrase '' --quick-add-key \"\$fpr\" cv25519 encr never >/dev/null 2>&1 &&
    sops encrypt --pgp \"\$fpr\" plain.yaml > pgp.yaml && cat pgp.yaml && sops decrypt pgp.yaml"
  assert_success
  assert_output --regexp "password: ENC\[AES256_GCM,data:"
  assert_output --partial "-----BEGIN PGP MESSAGE-----"
  assert_output --partial "password: $SECRET"
}

@test "control: without the PGP key's keyring, the file is refused" {
  run in_pod "export GNUPGHOME=\$PWD/gnupg-empty && mkdir -m 700 -p \$GNUPGHOME && sops decrypt pgp.yaml"
  assert_failure
  refute_output --partial "$SECRET"
}
