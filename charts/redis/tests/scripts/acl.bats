#!/usr/bin/env bats
# Script unit tests of chart/files/acl.sh (plan C.3, Checks 3): the init
# container that writes Redis's ACL file from the rules and the users Secret.
# Runs on the host (scripts/bats.sh), against fixture files; a sha256sum
# shim stands in on a Mac, which has only shasum.

setup() {
  bats_require_minimum_version 1.5.0
  bats_load_library bats-support
  bats_load_library bats-assert
  ACL="$BATS_TEST_DIRNAME/../../chart/files/acl.sh"
  D=$BATS_TEST_TMPDIR
  mkdir -p "$D/users" "$D/acl" "$D/bin"
  if ! command -v sha256sum >/dev/null; then
    printf '#!/bin/sh\nexec shasum -a 256 "$@"\n' >"$D/bin/sha256sum" && chmod +x "$D/bin/sha256sum"
  fi
  export PATH="$D/bin:$PATH" ACL_RULES="$D/users.acl.in" ACL_FILE="$D/acl/users.acl" USERS_DIR="$D/users"
  printf 'user default off resetpass resetkeys resetchannels -@all\nuser admin on ~* &* +@all\nuser app on ~* &* +@all -@dangerous\n' >"$ACL_RULES"
  printf 'admin-secret-1' >"$D/users/admin"
  printf 'app-secret-2\n' >"$D/users/app"
}
sha() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }

@test "each user that is on gets the SHA-256 of its password, the default user stays off" {
  run sh "$ACL"
  assert_success
  run cat "$ACL_FILE"
  assert_line --index 0 'user default off resetpass resetkeys resetchannels -@all'
  assert_line --index 1 "user admin on ~* &* +@all #$(sha admin-secret-1)"
  assert_line --index 2 "user app on ~* &* +@all -@dangerous #$(sha app-secret-2)"
}

@test "a trailing newline in the Secret is not part of the password" {
  sh "$ACL"
  grep -q "#$(sha app-secret-2)\$" "$ACL_FILE"
}

@test "no password is written to the ACL file or printed" {
  run sh "$ACL"
  assert_success
  refute_output --partial admin-secret-1
  run grep -c -e admin-secret-1 -e app-secret-2 "$ACL_FILE"
  assert_output 0
}

@test "the ACL file is readable by its owner only" {
  sh "$ACL"
  run ls -l "$ACL_FILE"
  assert_output --regexp '^-rw-------'
}

@test "a user with no key in the Secret fails, and names the user" {
  rm "$D/users/app"
  run sh "$ACL"
  assert_failure
  assert_output --partial "user app"
  [ ! -e "$ACL_FILE" ]
}

@test "an empty password fails" {
  : >"$D/users/admin"
  run sh "$ACL"
  assert_failure
  assert_output --partial "empty"
}

@test "a password with white space fails, which an ACL file cannot hold" {
  printf 'two words' >"$D/users/admin"
  run sh "$ACL"
  assert_failure
  assert_output --partial "white space"
  refute_output --partial "two words"
}

@test "a line that is not a user rule fails" {
  printf 'requirepass x\n' >>"$ACL_RULES"
  run sh "$ACL"
  assert_failure
  assert_output --partial "user"
}

@test "with authentication off, the nopass default user is written as it is" {
  printf 'user default on nopass ~* &* +@all\n' >"$ACL_RULES"
  rm -r "$D/users"
  run sh "$ACL"
  assert_success
  run cat "$ACL_FILE"
  assert_output 'user default on nopass ~* &* +@all'
}
