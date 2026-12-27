#!/bin/sh
# Writes Redis's ACL file (charts/redis, R9), in the init container "acl".
#
# ACL_RULES: one "user <name> <rules>" line per user, from the chart's
#   ConfigMap, with no password.
# USERS_DIR: the users Secret, one file per user, the file's content that
#   user's password (a trailing newline is dropped).
# ACL_FILE: written here (an in-memory emptyDir), readable by its owner only.
#
# A user that is on gets "#<SHA-256 of its password>", so the password itself
# is in no file Redis reads and in no log. A user that is off, or nopass (the
# default user with authentication off), is written as it is. Fails, naming
# the user and never the password, when a password is missing, empty or holds
# white space (an ACL file cannot).
set -eu

rules=${ACL_RULES:?ACL_RULES must name the rules file}
out=${ACL_FILE:?ACL_FILE must name the ACL file to write}
users=${USERS_DIR:-/etc/redis/users}

die() {
  echo "acl: $*" >&2
  rm -f "$tmp"
  exit 1
}

umask 077
tmp="$out.tmp.$$"
: >"$tmp"
n=0
while IFS= read -r line || [ -n "$line" ]; do
  case $line in '' | '#'*) continue ;; esac
  set -f
  # shellcheck disable=SC2086 # split the rule into its words, on purpose
  set -- $line
  set +f
  [ "$#" -ge 2 ] && [ "$1" = user ] || die "a rule must be 'user <name> <rules>', got: $line"
  name=$2
  n=$((n + 1))
  case " $* " in
    *" off "* | *" nopass "*)
      printf '%s\n' "$line" >>"$tmp"
      continue
      ;;
  esac
  [ -f "$users/$name" ] || die "no password for user $name: the users Secret has no key $name"
  pw=$(cat "$users/$name")
  [ -n "$pw" ] || die "the password of user $name is empty"
  case $pw in *[[:space:]]*) die "the password of user $name holds white space, which an ACL file cannot" ;; esac
  hash=$(printf '%s' "$pw" | sha256sum | cut -d' ' -f1)
  printf '%s #%s\n' "$line" "$hash" >>"$tmp"
done <"$rules"
mv "$tmp" "$out"
echo "acl: wrote $n user(s) to $out"
