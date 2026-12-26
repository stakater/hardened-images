#!/usr/bin/env bash
# Upstream's hashed pip lock as the image carries it (story Y.1, ADR-003
# decision 19):
#   scripts/pip-upstream-lock.sh <upstream lock> [<package> <requirement>]...
#
# Prints upstream's file with each named package's requirement replaced by
# the given one (build.python.replace in image.yaml: a sdist that cannot be
# used, taken from upstream's release source archive instead, the owner's
# decision for cramjam 2.14.0, SA-10825). Everything else is upstream's, byte
# for byte, comments and "# via" lines included. A requirement is the line
# that starts with the package's name (compared as PEP 503 normalises names)
# and the lines that continue it. A package that is not in the file, or is in
# it twice, fails.
#
# scripts/pip-lock.sh writes images/<name>/pip/requirements.txt from it, and
# scripts/fetch-source.sh checks that file against it on every build.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

F=${1:?usage: pip-upstream-lock.sh <upstream lock> [<package> <requirement>]...}
shift
[ -f "$F" ] || {
  echo "pip-upstream-lock: no such file: $F" >&2
  exit 1
}
[ $(($# % 2)) -eq 0 ] || {
  echo "pip-upstream-lock: each package needs its requirement" >&2
  exit 1
}
pairs=""
while [ "$#" -gt 0 ]; do
  [ -n "$1" ] && [ -n "$2" ] || {
    echo "pip-upstream-lock: an empty package or requirement" >&2
    exit 1
  }
  pairs="$pairs$1"$'\t'"$2"$'\n'
  shift 2
done

PAIRS=$pairs awk '
function norm(s) { s = tolower(s); gsub(/[-_.]+/, "-", s); return s }
BEGIN {
  n = split(ENVIRON["PAIRS"], lines, "\n")
  for (i = 1; i <= n; i++) {
    if (lines[i] == "") continue
    t = index(lines[i], "\t")
    p = norm(substr(lines[i], 1, t - 1)); want[p] = substr(lines[i], t + 1); seen[p] = 0
  }
}
skip { if ($0 !~ /\\[[:space:]]*$/) skip = 0; next }
/^[A-Za-z0-9]/ {
  name = $0; sub(/[^A-Za-z0-9._-].*$/, "", name); name = norm(name)
  if (name in want) {
    seen[name]++
    print want[name]
    if ($0 ~ /\\[[:space:]]*$/) skip = 1
    next
  }
}
{ print }
END {
  for (p in want) if (seen[p] != 1) { print "pip-upstream-lock: " p " is in the upstream lock " seen[p] " times, not once" > "/dev/stderr"; bad = 1 }
  exit bad
}' "$F" || exit 1
