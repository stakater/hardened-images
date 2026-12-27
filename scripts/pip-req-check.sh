#!/usr/bin/env bash
# Check one hashed pip requirements file (story Y.1, ADR-003 decision 19):
#   scripts/pip-req-check.sh <requirements file>
#
# Hermeto requires hashes only when a file asks for them (0.64.0, main.py:
# "No hash options used, will not require hashes"), so the factory checks
# them itself, in check-image.sh rule 40 and again in prefetch.sh before
# Hermeto runs. A requirement is one logical line (backslash continuations
# joined, comments dropped). The file must:
#   - say --require-hashes on its first line that is not a comment;
#   - pin every requirement exactly, name==version (extras and an environment
#     marker allowed), with at least one --hash=sha256:<64 hex>; or name an
#     https source archive (name @ https://...) with exactly one hash;
#   - have no git+ or other VCS requirement (pip cannot hash one), no editable
#     or local path, and no option line but --require-hashes (no index, extra
#     index, trusted host, find-links, constraint or nested file).
# Prints every problem as "<file>: <problem>" and exits 1 if there is any.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

F=${1:?usage: pip-req-check.sh <requirements file>}
[ -f "$F" ] || {
  echo "$F: no such file" >&2
  exit 1
}
[ -s "$F" ] || {
  echo "$F: empty" >&2
  exit 1
}

awk -v F="$F" '
function problem(m) { print F ": " m; bad = 1 }
{
  line = $0
  sub(/[[:space:]]+#.*$/, "", line)          # an inline comment
  if (line ~ /^[[:space:]]*#/) line = ""      # a comment line
  if (sub(/\\[[:space:]]*$/, "", line)) { buf = buf line " "; next }
  logical = buf line; buf = ""
  gsub(/^[[:space:]]+|[[:space:]]+$/, "", logical)
  if (logical == "") next
  n++
  if (n == 1) {
    if (logical != "--require-hashes") problem("the first line that is not a comment must be --require-hashes, got: " logical)
    next
  }
  if (logical == "--require-hashes") next
  if (logical ~ /^-/) { problem("only --require-hashes may be an option line, got: " logical); next }
  req = logical; hashes = 0
  while (match(req, /--hash[= ][^[:space:]]+/)) {
    h = substr(req, RSTART, RLENGTH); sub(/^--hash[= ]/, "", h)
    if (h !~ /^sha256:[a-f0-9]+$/ || length(h) != 71) problem("a hash must be sha256:<64 hex>, got " h " in: " logical)
    hashes++
    req = substr(req, 1, RSTART - 1) substr(req, RSTART + RLENGTH)
  }
  gsub(/^[[:space:]]+|[[:space:]]+$/, "", req)
  spec = req; sub(/[[:space:]]*;.*$/, "", spec)   # the environment marker
  if (spec ~ /(^|[[:space:]@])(git|hg|svn|bzr)\+/) { problem("a VCS requirement cannot be hashed: " logical); next }
  if (spec ~ /^-e|^\.|^\//) { problem("an editable or local requirement: " logical); next }
  if (hashes == 0) { problem("no --hash on: " logical); next }
  if (spec ~ /[[:space:]]@[[:space:]]/) {
    url = spec; sub(/^[^@]*@[[:space:]]*/, "", url)
    if (url !~ /^https:\/\/[^[:space:]]+$/) problem("a direct reference must be an https URL to a source archive, got: " logical)
    if (hashes != 1) problem("a direct reference must have exactly one --hash, got " hashes ": " logical)
    next
  }
  if (spec !~ /^[A-Za-z0-9][A-Za-z0-9._-]*(\[[A-Za-z0-9._,-]+\])?[[:space:]]*==[[:space:]]*[A-Za-z0-9][A-Za-z0-9.+!_-]*$/)
    problem("must be pinned exactly, name==version: " logical)
}
END {
  if (buf != "") problem("ends in a line continuation")
  if (n == 0) problem("no --require-hashes and no requirement")
  exit bad
}' "$F" >&2 || exit 1
