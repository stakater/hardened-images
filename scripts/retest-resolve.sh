#!/usr/bin/env bash
# Re-test only what is published (story DX.4):
#   scripts/pr-images.sh <base> <head> | scripts/retest-resolve.sh
# Reads pr-images.sh's JSON on stdin and prints it again, with every image in
# "retest" that has no release of its current upstream version moved to
# "dirs" (built, as before DX.4), and every stack in "retestStacks" with such
# an image moved to "stacks". A new image, or a bump merged whose publish has
# not run yet, is built. A lookup that fails fails this script: a registry that
# did not answer is never read as "nothing published".
#
# For tests/run.sh only: RETEST_RESOLVE_LOOKUP=<command>, called with
# images/<name>, stands in for scripts/published-release.sh.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

ROOT=$(cd "$(dirname "$0")/.." && pwd)
LOOKUP=${RETEST_RESOLVE_LOOKUP:-$ROOT/scripts/published-release.sh}
SLUG='[a-z0-9]([a-z0-9-]*[a-z0-9])?'

die() {
  echo "retest-resolve: $*" >&2
  exit 1
}

json=$(cat)
jq -e 'has("retest") and has("retestStacks")' <<<"$json" >/dev/null || die "no retest lists in the input (pr-images.sh before DX.4?)"

# published <images/name>: 0 if it has a release of its current version
declare_published=''
published() {
  local ref
  case " $declare_published " in *" $1=yes "*) return 0 ;; *" $1=no "*) return 1 ;; esac
  ref=$("$LOOKUP" "$1") || die "could not look up the published release of $1"
  if [ -n "$ref" ]; then
    declare_published+=" $1=yes"
    echo "retest-resolve: $1 re-tests $ref" >&2
    return 0
  fi
  declare_published+=" $1=no"
  echo "retest-resolve: $1 has no release of its current version: built instead" >&2
  return 1
}

build=() keep=()
while IFS= read -r d; do
  [ -n "$d" ] || continue
  if published "$d"; then keep+=("$d"); else build+=("$d"); fi
done < <(jq -r '.retest[]' <<<"$json")

sbuild=() skeep=()
while IFS= read -r s; do
  [ -n "$s" ] || continue
  [ -f "$s/images" ] || die "$s has no images file"
  all=1
  while IFS= read -r line; do
    line=${line%%#*}
    line=$(printf '%s' "$line" | tr -d '[:space:]')
    [ -n "$line" ] || continue
    [[ "$line" =~ ^$SLUG$ ]] || die "'$line' in $s/images is not an image name"
    published "images/$line" || all=0
  done <"$s/images"
  if [ "$all" = 1 ]; then skeep+=("$s"); else sbuild+=("$s"); fi
done < <(jq -r '.retestStacks[]' <<<"$json")

list() { if [ "$#" -gt 0 ]; then printf '%s\n' "$@" | jq -R . | jq -cs .; else echo '[]'; fi; }
jq -c --argjson b "$(list "${build[@]+"${build[@]}"}")" --argjson k "$(list "${keep[@]+"${keep[@]}"}")" \
  --argjson sb "$(list "${sbuild[@]+"${sbuild[@]}"}")" --argjson sk "$(list "${skeep[@]+"${skeep[@]}"}")" \
  '.dirs = (.dirs + $b | unique) | .retest = $k | .stacks = (.stacks + $sb | unique) | .retestStacks = $sk' <<<"$json"
