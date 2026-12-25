#!/usr/bin/env bash
# Write a Python image's hashed lock (ADR-003 decision 19, story Y.1):
#   scripts/pip-lock.sh images/<name>
#
# Writes images/<name>/pip/requirements.txt (what the image installs) and
# images/<name>/pip/requirements-build.txt (every package needed to build
# those from their sdists, offline), each a header, then --require-hashes,
# then the requirements with every file's sha256:
#   - build.python.upstreamLock: upstream's own hashed lock at the pinned
#     commit (fetched with scripts/fetch-source.sh), with only the
#     replacements build.python.replace records (scripts/pip-upstream-lock.sh),
#     never compiled again;
#   - build.python.requires: the top-level name==version list, resolved with
#     pip-compile --generate-hashes.
# The build lock is pybuild-deps compile --generate-hashes of the runtime
# lock (of upstream's file as upstream has it, when a requirement is
# replaced: the replacement is the same project from its source archive),
# with the same replacements where a replaced package is a build dependency.
#
# It runs in the Python the Containerfile's build stage names (ARG
# PYTHON_REGISTRY/PYTHON_IMAGE/PYTHON_TAG, pinned by digest), so environment
# markers resolve for the interpreter that installs the lock, and the header
# records it (check-image rule 40 fails when it moves). The generators come
# from scripts/pip-lock.requirements.txt, by version and hash.
#
# Uses the network: run it when build.python, upstream's lock or the build
# stage's Python changes, never in a build. On a branch, the manual workflow
# pip-lock.yaml runs it and commits the two files. Leaves the old lock in
# place if anything fails. PIP_LOCK_PLATFORM (default linux/amd64, ADR-002
# rule 8) is for a workstation whose engine holds only another platform's
# copy of the image; the header names the platform used.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
SCRIPTS=$(cd "$(dirname "$0")" && pwd)
TOOLS="$SCRIPTS/pip-lock.requirements.txt"
PLATFORM=${PIP_LOCK_PLATFORM:-linux/amd64}

DIR=${1:?usage: pip-lock.sh images/<name>}
DIR=${DIR%/}
CF="$DIR/Containerfile"

die() {
  echo "pip-lock: $*" >&2
  exit 1
}

[ -f "$DIR/image.yaml" ] || die "$DIR has no image.yaml"
[ -f "$CF" ] || die "$DIR has no Containerfile"
JSON=$("$ENGINE" run --rm -i "$YQ_IMAGE" -o=json '.' <"$DIR/image.yaml") || die "could not read $DIR/image.yaml"
get() { printf '%s' "$JSON" | jq -r "$1 // \"\""; }
[ "$(get '.build | has("python")')" = true ] || die "$DIR/image.yaml has no build.python: nothing to lock"
UP=$(get .build.python.upstreamLock)
REQUIRES=$(get '(.build.python.requires // [])[]')
if [ -n "$UP" ] && [ -n "$REQUIRES" ]; then
  die "build.python has both upstreamLock and requires; it needs one (check-image rule 40)"
elif [ -z "$UP" ] && [ -z "$REQUIRES" ]; then
  die "build.python needs upstreamLock or requires (check-image rule 40)"
fi
arg() { sed -n "s/^ARG $1=//p" "$CF" | head -n 1; }
PY="$(arg PYTHON_REGISTRY)/$(arg PYTHON_IMAGE):$(arg PYTHON_TAG)"
[[ "$PY" =~ ^[^/[:space:]]+/[^:[:space:]]+:[^@[:space:]]+@sha256:[a-f0-9]{64}$ ]] ||
  die "the build stage's Python must be pinned by digest (ARG PYTHON_REGISTRY, PYTHON_IMAGE, PYTHON_TAG=tag@sha256:...), got '$PY'"
[ -f "$TOOLS" ] || die "missing $TOOLS"
"$SCRIPTS/pip-req-check.sh" "$TOOLS" || die "$TOOLS is not a hashed lock"
tool_version() { sed -n "s/^$1==\([^ ]*\).*/\1/p" "$TOOLS" | head -n 1; }
GENERATOR="pip-tools $(tool_version pip-tools), pybuild-deps $(tool_version pybuild-deps), $PLATFORM"

OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT
chmod 0777 "$OUT" # the generators run as root in their container; they write here

if [ -n "$UP" ]; then
  # Upstream's file at the pinned commit. fetch-source.sh is given a copy of
  # the image directory without pip/, so it does not compare against the lock
  # being replaced.
  mkdir "$OUT/image"
  (cd "$DIR" && tar cf - --exclude ./pip .) | (cd "$OUT/image" && tar xf -)
  "$SCRIPTS/fetch-source.sh" "$OUT/image" "$OUT/src" >&2 || die "could not fetch upstream's source"
  [ -f "$OUT/src/$UP" ] || die "upstream's source has no $UP (build.python.upstreamLock)"
  repl=()
  while IFS=$'\t' read -r p r; do
    [ -n "$p" ] && repl+=("$p" "$r")
  done < <(get '(.build.python.replace // [])[] | [.package // "", .requirement // ""] | @tsv')
  "$SCRIPTS/pip-upstream-lock.sh" "$OUT/src/$UP" ${repl[@]+"${repl[@]}"} >"$OUT/runtime.txt" ||
    die "could not apply build.python.replace to upstream's $UP"
  cp "$OUT/src/$UP" "$OUT/build-input.txt"
  FROM="upstream's $UP at $(get .upstream.version) ($(get .upstream.commit))$([ "${#repl[@]}" -eq 0 ] || echo ", with build.python.replace")"
else
  printf '%s\n' "$REQUIRES" >"$OUT/requirements.in"
  FROM="build.python.requires"
fi

# shellcheck disable=SC2016 # expanded inside the container
GENERATE='
set -euo pipefail
python3 -m venv /tmp/tools
/tmp/tools/bin/pip install -q --disable-pip-version-check --no-deps --require-hashes -r /tools/requirements.txt
cd /out
if [ -f requirements.in ]; then
  /tmp/tools/bin/pip-compile -q --generate-hashes --allow-unsafe --strip-extras --no-emit-index-url \
    --no-header -o runtime.txt requirements.in
  cp runtime.txt build-input.txt
fi
/tmp/tools/bin/pybuild-deps compile --generate-hashes -o build.txt build-input.txt
'
echo "pip-lock: locking $DIR from $FROM in $PY ($GENERATOR)" >&2
"$ENGINE" run --rm --platform "$PLATFORM" -u 0 -v "$OUT:/out" -v "$TOOLS:/tools/requirements.txt:ro" \
  "$PY" bash -c "$GENERATE" >&2 || die "the generator failed; $DIR/pip is unchanged"
for f in runtime.txt build.txt; do
  [ -s "$OUT/$f" ] || die "the generator wrote no $f; $DIR/pip is unchanged"
done
# A replaced package may be a build dependency too (cramjam: python-snappy's
# setup_requires): its sdist is no more usable there, so the build lock gets
# the same replacement (check-image rule 40 fails on a replaced package still
# pinned by version).
if [ -n "$UP" ] && [ "${#repl[@]}" -gt 0 ]; then
  brepl=()
  i=0
  while [ "$i" -lt "${#repl[@]}" ]; do
    p=${repl[$i]} r=${repl[$((i + 1))]}
    if awk -v p="$p" 'function norm(s) { s = tolower(s); gsub(/[-_.]+/, "-", s); return s }
      /^[A-Za-z0-9]/ { n = $0; sub(/[^A-Za-z0-9._-].*$/, "", n); if (norm(n) == norm(p)) found = 1 }
      END { exit !found }' "$OUT/build.txt"; then
      brepl+=("$p" "$r")
    fi
    i=$((i + 2))
  done
  if [ "${#brepl[@]}" -gt 0 ]; then
    "$SCRIPTS/pip-upstream-lock.sh" "$OUT/build.txt" "${brepl[@]}" >"$OUT/build-replaced.txt" ||
      die "could not apply build.python.replace to the build lock"
    mv "$OUT/build-replaced.txt" "$OUT/build.txt"
  fi
fi

header() { # <what the file is>
  echo "# Written by scripts/pip-lock.sh; do not edit (ADR-003 decision 19, story Y.1)."
  echo "# $1"
  echo "# from: $FROM"
  echo "# python: $PY"
  echo "# generator: $GENERATOR"
  echo "--require-hashes"
}
{ header "What the image installs, from source." && cat "$OUT/runtime.txt"; } >"$OUT/requirements.txt"
{ header "Every package needed to build requirements.txt from its sdists, offline." && cat "$OUT/build.txt"; } >"$OUT/requirements-build.txt"
for f in requirements.txt requirements-build.txt; do
  "$SCRIPTS/pip-req-check.sh" "$OUT/$f" || die "the generator's $f is not a hashed lock; $DIR/pip is unchanged"
done
mkdir -p "$DIR/pip"
mv "$OUT/requirements.txt" "$DIR/pip/requirements.txt"
mv "$OUT/requirements-build.txt" "$DIR/pip/requirements-build.txt"
echo "pip-lock: wrote $DIR/pip/requirements.txt and requirements-build.txt" >&2
