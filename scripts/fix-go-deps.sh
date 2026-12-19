#!/usr/bin/env bash
# Regenerate an image's dependency patch with the given Go module bumps:
#   scripts/fix-go-deps.sh images/<name> <module@version>...
#
# Starts from upstream's pristine source at the pinned commit, bumps exactly
# the named modules (plus any the image already bumped, at the higher version),
# and writes patches/0001-bump-vulnerable-go-modules.patch. The patch touches
# go.mod and go.sum only (ADR-003 §6). Prints the bumps, one per line, as
# "module old -> new".
#
# `go get` runs in the image's own pinned toolchain image and needs the network.
# No `go mod tidy`: it rewrites more than the fix needs.
#
# The module bumped is the one the image builds: the gomod entry of
# build.prefetch (cert-manager builds cmd/<name>, a module of its own).
#   scripts/fix-go-deps.sh --module-dir images/<name>
# prints that directory, relative to the source root.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd)

# module_dir <image dir>: the one gomod path in build.prefetch.
module_dir() {
  local paths
  paths=$("$ROOT/scripts/yaml-to-json.sh" "$1/image.yaml" | jq -r '
    .build.prefetch // "[]" | (if type == "string" then fromjson else . end)
    | (if type == "array" then .[] else . end) | select(.type == "gomod") | .path // "."')
  [ "$(printf '%s' "$paths" | grep -c .)" = 1 ] || {
    echo "fix-go-deps: $1 must name exactly one Go module (a gomod entry in build.prefetch), found: ${paths:-none}" >&2
    return 1
  }
  printf '%s\n' "${paths#./}"
}
if [ "${1:-}" = --module-dir ]; then
  module_dir "${2:?usage: fix-go-deps.sh --module-dir images/<name>}"
  exit
fi

DIR=${1:?usage: fix-go-deps.sh images/<name> <module@version>...}
shift
[ $# -gt 0 ] || {
  echo "fix-go-deps: no modules to bump" >&2
  exit 1
}
DIR=$(cd "${DIR%/}" && pwd)
PATCH="$DIR/patches/0001-bump-vulnerable-go-modules.patch"
MOD=$(module_dir "$DIR")
go_tag=$(sed -n 's/^ARG GO_TAG=//p' "$DIR/Containerfile" | head -n1)
[ -n "$go_tag" ] || {
  echo "fix-go-deps: $DIR/Containerfile has no ARG GO_TAG" >&2
  exit 1
}

# Wanted versions: the ones asked for now, and the ones already bumped. For a
# module in both, the higher version wins.
previous=$("$ROOT/scripts/yaml-to-json.sh" "$DIR/image.yaml" |
  jq -r '(.deviations // [])[] | (.bumps // [])[] | capture("^(?<m>\\S+) \\S+ -> (?<v>\\S+)$") | "\(.m)@\(.v)"' 2>/dev/null || true)
# shellcheck disable=SC2086 # previous is a list of words
targets=$(printf '%s\n' "$@" $previous | grep . | jq -rR '
  capture("^(?<m>.+)@(?<v>.+)$")' | jq -rs '
  def parts: ltrimstr("v") | split("-")[0] | split(".") | map(tonumber? // 0);
  group_by(.m)[] | max_by(.v | parts) | "\(.m)@\(.v)"')

work=$(mktemp -d)
trap 'rm -rf "$work" 2>/dev/null || true' EXIT
SKIP_PATCHES=1 "$ROOT/scripts/fetch-source.sh" "$DIR" "$work/src" >&2

# shellcheck disable=SC2086 # targets is a list of arguments
log=$("$ENGINE" run --rm -v "$work/src:/src" -w "/src/$MOD" -e GOFLAGS=-mod=mod -e GOTOOLCHAIN=local \
  "docker.io/library/golang:$go_tag" \
  sh -c 'git config --global --add safe.directory /src && go get "$@" 2>&1 && go mod verify >&2' sh $targets) || {
  printf '%s\n' "$log" >&2
  echo "fix-go-deps: go get failed" >&2
  exit 1
}

mkdir -p "$DIR/patches"
git -C "$work/src" diff -- "$MOD/go.mod" "$MOD/go.sum" >"$PATCH"
[ -s "$PATCH" ] || {
  echo "fix-go-deps: the bumps changed nothing; is upstream already at these versions?" >&2
  exit 1
}
# An image that drops upstream's vendor/ (build.dropVendor, ADR-003 §7) has
# those files deleted by fetch-source.sh, not by go get. They are not part of
# the patch and are not a change this script made.
drop_vendor=$("$ROOT/scripts/yaml-to-json.sh" "$DIR/image.yaml" | jq -r '.build.dropVendor // false')
modre=""
[ "$MOD" = . ] || modre="${MOD//./\\.}/"
ignore="^ M ${modre}(go\\.mod|go\\.sum)\$"
[ "$drop_vendor" != "true" ] || ignore="$ignore|^ D vendor/"
# Extra pinned sources (build.extraSources, ADR-003 decision 10) are put into
# the tree by fetch-source.sh too, as untracked directories.
while IFS= read -r top; do
  [ -n "$top" ] || continue
  ignore="$ignore|^\\?\\? ${top//./\\.}/\$"
done <<EOF2
$("$ROOT/scripts/yaml-to-json.sh" "$DIR/image.yaml" | jq -r '(.build.extraSources // [])[] | .path | split("/")[0]' | sort -u)
EOF2
others=$(git -C "$work/src" status --porcelain | grep -vE "$ignore" || true)
[ -z "$others" ] || {
  echo "fix-go-deps: go get changed files other than go.mod and go.sum:" >&2
  printf '%s\n' "$others" >&2
  exit 1
}

# Report only the modules that were asked for, not what they pulled along.
for t in $targets; do
  m=${t%@*}
  printf '%s\n' "$log" | sed -n "s|^go: upgraded $m \\(.*\\) => \\(.*\\)$|$m \\1 -> \\2|p"
done
