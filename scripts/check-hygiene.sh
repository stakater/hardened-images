#!/usr/bin/env bash
# Checks applied to every image, whatever is in it (ADR-010 layer 4):
#   scripts/check-hygiene.sh <directory>
#
# The directory holds what scripts/test-image.sh extracts from a built image:
#   config.json      the image's configuration (User, Entrypoint, Env)
#   files.txt        a `tar -tv` listing of its filesystem
#   passwd, shadow   its /etc/passwd and /etc/shadow (shadow may be absent)
#   base-setuid.txt  the setuid and setgid files of the base image, one path
#                    per line (may be absent: then none are expected)
#
# Each check is copied from someone who tests images for a living
# (docs/references.md section 10):
#   - the user is a number, so Kubernetes can tell it is not root
#     (Hummingbird image-metadata);
#   - there is an entrypoint or a command (Hummingbird image-metadata);
#   - PATH has no ".", empty or relative entry (Hummingbird root-path-no-dot,
#     a CIS rule);
#   - no password hash and no empty root password in /etc/passwd or
#     /etc/shadow (Docker Official Images no-hard-coded-passwords);
#   - no setuid or setgid file beyond the base image's (dockle CIS-DI-0008);
#   - nothing left behind by the build: no .git directory, nothing in /tmp or
#     /var/tmp (dockle DKL-LI-0003).
# Reports every failure and exits 1 if there is any.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

DIR=${1:?usage: check-hygiene.sh <directory>}
failures=0
fail() {
  failures=$((failures + 1))
  echo "FAIL - $1"
}
ok() { echo "ok   - $1"; }

# A check that cannot run must fail.
for f in config.json files.txt passwd; do
  [ -s "$DIR/$f" ] || {
    echo "check-hygiene: $DIR/$f is missing or empty" >&2
    exit 1
  }
done
cfg() { jq -r "$1 // \"\"" "$DIR/config.json"; }

user=$(cfg .User)
if [[ "$user" =~ ^[1-9][0-9]*(:[0-9]+)?$ ]]; then
  ok "the user is a number and not root ($user)"
else
  fail "the user must be numeric and not 0, so that Kubernetes can verify it is not root; got '${user:-unset}'"
fi

starts=$(jq -r '((.Entrypoint // []) + (.Cmd // [])) | length' "$DIR/config.json")
if [ "$starts" -gt 0 ]; then
  ok "it says what to run (an entrypoint or a command)"
else
  fail "the image has neither an entrypoint nor a command: it would start nothing"
fi

path=$(jq -r '(.Env // [])[] | select(startswith("PATH=")) | sub("^PATH="; "")' "$DIR/config.json" | head -n 1)
bad_path=""
if [ -n "$path" ]; then
  case "$path" in :* | *: | *::*) bad_path="an empty entry" ;; esac
  old_ifs=$IFS
  IFS=:
  for entry in $path; do
    case "$entry" in
      /*) ;;
      *) bad_path="the entry '$entry', which is not an absolute path" ;;
    esac
  done
  IFS=$old_ifs
fi
if [ -z "$bad_path" ]; then
  ok "PATH has only absolute entries"
else
  fail "PATH ($path) has $bad_path: a program could be run from wherever the process happens to be"
fi

# A password field that holds a hash starts with "$". "x", "*", "!" and "!!"
# mean "no password here". An empty field for root means root needs none.
# passwords <file>: "<file>: <user>" for each password hash, "<file>: root (empty)" for an empty root password
passwords() {
  [ -f "$DIR/$1" ] || return 0
  awk -F: -v file="$1" '$2 ~ /^\$/ { print "hash " file ": " $1 } $1 == "root" && $2 == "" { print "empty " file }' "$DIR/$1"
}
found=$(
  passwords passwd
  passwords shadow
)
hashes=$(printf '%s\n' "$found" | sed -n 's/^hash //p')
empty_root=$(printf '%s\n' "$found" | sed -n 's/^empty //p')
if [ -z "$hashes" ] && [ -z "$empty_root" ]; then
  ok "no password hash and no empty root password"
else
  [ -z "$hashes" ] || fail "a password hash is baked into the image: $(printf '%s' "$hashes" | tr '\n' ' ')"
  [ -z "$empty_root" ] || fail "root has an empty password in $(printf '%s' "$empty_root" | tr '\n' ' ')"
fi

# The mode is the first column of a tar listing; "s" or "S" in the owner's or
# the group's execute position is setuid or setgid. Symbolic links are skipped.
listing() { awk '$1 !~ /^l/ { print $1 " " $NF }' "$DIR/files.txt"; }
special=$(listing | awk '{ m = $1; if (substr(m, 4, 1) ~ /[sS]/ || substr(m, 7, 1) ~ /[sS]/) print $2 }' | sed 's|^\./||' | sort -u)
added=""
while IFS= read -r file; do
  [ -n "$file" ] || continue
  if [ -f "$DIR/base-setuid.txt" ] && grep -qxF "$file" "$DIR/base-setuid.txt"; then
    continue
  fi
  added="$added $file"
done <<EOF2
$special
EOF2
if [ -z "$added" ]; then
  ok "no setuid or setgid file beyond the base image's"
else
  fail "setuid or setgid files the base image does not have:$added"
fi

left=$(listing | awk '{ print $2 }' | sed 's|^\./||' |
  grep -E '(^|/)\.git(/|$)|^tmp/.+|^var/tmp/.+' | head -n 5 | tr '\n' ' ' || true)
if [ -z "$left" ]; then
  ok "nothing left behind by the build (.git, /tmp, /var/tmp)"
else
  fail "left behind by the build: $left"
fi

[ "$failures" -eq 0 ] || exit 1
