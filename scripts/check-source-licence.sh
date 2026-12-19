#!/usr/bin/env bash
# The upstream source carries the licence image.yaml declares, and no licence
# docs/licences.yaml puts in 'never' (story Q.1, gate 6):
#   scripts/check-source-licence.sh images/<name> <source dir> [<evidence dir>]
#
# Runs the pinned trivy's licence scan over everything fetch-source.sh fetched
# (upstream and any extra sources), offline: the licences written in the
# source, never a lookup in a package registry (Maven Central answered 429 to
# exactly that on 2026-12-19). A scan that fails fails the check.
# build-image.sh runs it after the fetch, before the network-free build.
#
# Identifiers are compared without -only, -or-later and +, so trivy's
# AGPL-3.0 matches upstream.license AGPL-3.0-only. An expression
# ("Apache-2.0 OR MIT") counts as each of its identifiers.
#
# Writes <evidence dir>/source-licences.json (trivy's report) and
# source-licences.txt (each licence and the files it was found in).
# SOURCE_LICENCE_SCAN=<file> uses that trivy report instead of scanning
# (tests); LICENCE_POLICY=<file> another policy (tests).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

DIR=${1:?usage: check-source-licence.sh images/<name> <source dir> [<evidence dir>]}
DIR=${DIR%/}
SRC=${2:?usage: check-source-licence.sh images/<name> <source dir> [<evidence dir>]}
EV=${3:-}
NAME=$(basename "$DIR")
POLICY_FILE=${LICENCE_POLICY:-$(dirname "$0")/../docs/licences.yaml}

fail() {
  echo "check-source-licence: $NAME: $*" >&2
  exit 1
}

license=$("$ENGINE" run --rm -i "$YQ_IMAGE" '.upstream.license // ""' <"$DIR/image.yaml") ||
  fail "could not read $DIR/image.yaml"
[ -n "$license" ] || fail "upstream.license is not set"
never=$("$ENGINE" run --rm -i "$YQ_IMAGE" '.licences | to_entries | .[] | select(.value == "never") | .key' <"$POLICY_FILE") ||
  fail "could not read the licence policy $POLICY_FILE"

if [ -n "${SOURCE_LICENCE_SCAN:-}" ]; then
  report=$(cat "$SOURCE_LICENCE_SCAN") || fail "could not read $SOURCE_LICENCE_SCAN"
else
  [ -d "$SRC" ] || fail "no source at $SRC"
  src_abs=$(cd "$SRC" && pwd)
  report=$("$ENGINE" run --rm -v "$src_abs:/src:ro" "$TRIVY_IMAGE" \
    fs --scanners license --license-full --offline-scan --format json --quiet /src) ||
    fail "the licence scan of the source failed (trivy, $TRIVY_IMAGE)"
fi
printf '%s' "$report" | jq -e '.Results | type == "array"' >/dev/null 2>&1 ||
  fail "the licence scan returned no results: not a trivy report"

# ids: each licence name's identifiers, without -only, -or-later or +; an
# expression counts as each of its identifiers. One jq pass (thousands of
# findings in a large source).
IDS='def ids: gsub("[()]"; " ") | split(" ")[] | select(. != "" and . != "OR" and . != "AND" and . != "WITH") | sub("(-only|-or-later|\\+)$"; "");'
if [ -n "$EV" ]; then
  mkdir -p "$EV"
  printf '%s\n' "$report" >"$EV/source-licences.json"
  printf '%s' "$report" | jq -r '.Results[]?.Licenses[]? | "\(.Name)\t\(.FilePath // "")"' | sort -u >"$EV/source-licences.txt"
fi
found_ids=$(printf '%s' "$report" | jq -r "$IDS"' [.Results[]?.Licenses[]?.Name | ids] | unique | .[]')
want=$(jq -rn --arg l "$license" "$IDS"' [$l | ids][0]')

errors=0
grep -qxF "$want" <<<"$found_ids" || {
  echo "check-source-licence: $NAME: upstream.license is '$license', but the source's licence scan does not find it (found: $(tr '\n' ' ' <<<"$found_ids"))" >&2
  errors=$((errors + 1))
}
# Every licence in 'never', with up to five files that carry it.
bad=$(printf '%s' "$report" | jq -r --arg never "$never" "$IDS"'
  ([$never | split("\n")[] | select(. != "") | ids]) as $n
  | [.Results[]?.Licenses[]? | . as $f | (.Name | ids) as $i | select(any($n[]; . == $i)) | {id: $i, file: ($f.FilePath // "")}]
  | group_by(.id)[] | "\(.[0].id): \([.[].file][:5] | join(" "))"')
while IFS= read -r b; do
  [ -n "$b" ] || continue
  echo "check-source-licence: $NAME: the source carries a licence docs/licences.yaml puts in 'never': $b" >&2
  errors=$((errors + 1))
done <<<"$bad"

[ "$errors" -eq 0 ] || exit 1
echo "check-source-licence: $NAME: the source carries $license, and nothing in 'never'"
