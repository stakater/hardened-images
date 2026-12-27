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
# When upstream offers a choice of licences and we take one (story Q.2,
# SA-10506: Redis 8 offers RSALv2, SSPLv1 or AGPLv3 in LICENSE.txt),
# image.yaml says so in upstream.licenseChoice: offers (every licence offered)
# and statedIn (the file that offers them). Then upstream.license must be one
# of the offers and be found in statedIn, and a 'never' licence found in
# statedIn is set aside, and named, if it is one of the offers. A 'never'
# licence anywhere else, or not offered, still fails.
#
# Identifiers are compared without -only, -or-later and +, so trivy's
# AGPL-3.0 matches upstream.license AGPL-3.0-only. An expression
# ("Apache-2.0 OR MIT") counts as each of its identifiers.
#
# Writes <evidence dir>/source-licences.json (trivy's report) and
# source-licences.txt (each licence and the files it was found in).
# SOURCE_LICENCE_SCAN=<file> uses that trivy report instead of scanning
# (tests); LICENCE_POLICY=<file> another policy (tests).
#
# SOURCE_LICENCE_TIMEOUT (a duration, default 30m) is trivy's --timeout for
# the scan. trivy's own default is 5m, and the JDK's source (about 70,000
# files) ran out of it on busy GitHub runners: "semaphore acquire: context
# deadline exceeded", exactly 5m after trivy started (SA-10867, 2026-12-26).
# 30m fits in the image job's 60 minutes. A scan that still runs out fails,
# and says so.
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
TIMEOUT=${SOURCE_LICENCE_TIMEOUT:-30m}

fail() {
  echo "check-source-licence: $NAME: $*" >&2
  exit 1
}
[[ "$TIMEOUT" =~ ^[0-9]+[smh]$ ]] ||
  fail "SOURCE_LICENCE_TIMEOUT is '$TIMEOUT', not a duration (such as 30m)"

license=$("$ENGINE" run --rm -i "$YQ_IMAGE" '.upstream.license // ""' <"$DIR/image.yaml") ||
  fail "could not read $DIR/image.yaml"
[ -n "$license" ] || fail "upstream.license is not set"
choice=$("$ENGINE" run --rm -i "$YQ_IMAGE" -o=json '.upstream.licenseChoice // {}' <"$DIR/image.yaml") ||
  fail "could not read upstream.licenseChoice from $DIR/image.yaml"
offers=$(printf '%s' "$choice" | jq -r '(.offers // [])[]')
stated=$(printf '%s' "$choice" | jq -r '.statedIn // ""')
if [ "$choice" != "{}" ]; then
  [ -n "$offers" ] && [ -n "$stated" ] ||
    fail "upstream.licenseChoice must have offers and statedIn (check-image rule 38)"
  grep -qxF "$license" <<<"$offers" ||
    fail "upstream.license '$license' is not among upstream.licenseChoice.offers ($(tr '\n' ' ' <<<"$offers"))"
fi
never=$("$ENGINE" run --rm -i "$YQ_IMAGE" '.licences | to_entries | .[] | select(.value == "never") | .key' <"$POLICY_FILE") ||
  fail "could not read the licence policy $POLICY_FILE"

if [ -n "${SOURCE_LICENCE_SCAN:-}" ]; then
  report=$(cat "$SOURCE_LICENCE_SCAN") || fail "could not read $SOURCE_LICENCE_SCAN"
else
  [ -d "$SRC" ] || fail "no source at $SRC"
  src_abs=$(cd "$SRC" && pwd)
  scan_err=$(mktemp)
  trap 'rm -f "$scan_err"' EXIT
  if ! report=$("$ENGINE" run --rm -v "$src_abs:/src:ro" "$TRIVY_IMAGE" \
    fs --scanners license --license-full --offline-scan --timeout "$TIMEOUT" --format json --quiet /src 2>"$scan_err"); then
    cat "$scan_err" >&2
    grep -q 'context deadline exceeded' "$scan_err" &&
      fail "the licence scan of the source did not finish within $TIMEOUT (trivy --timeout; raise SOURCE_LICENCE_TIMEOUT)"
    fail "the licence scan of the source failed (trivy, $TRIVY_IMAGE)"
  fi
  cat "$scan_err" >&2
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
if [ -n "$stated" ]; then
  in_stated=$(printf '%s' "$report" | jq -r --arg f "$stated" "$IDS"' [.Results[]?.Licenses[]? | select(.FilePath == $f) | .Name | ids] | unique | .[]')
  grep -qxF "$want" <<<"$in_stated" || {
    echo "check-source-licence: $NAME: upstream.licenseChoice.statedIn is $stated, but the licence scan does not find $license in it (found there: $(tr '\n' ' ' <<<"$in_stated"))" >&2
    errors=$((errors + 1))
  }
fi
# Every licence in 'never', with up to five files that carry it; a finding of
# an offered licence in the file that offers the choice is set aside.
# shellcheck disable=SC2016 # a jq program: $n, $o and $f are jq's variables
never_findings='([$never | split("\n")[] | select(. != "") | ids]) as $n
  | ([$offers | split("\n")[] | select(. != "") | ids]) as $o
  | [.Results[]?.Licenses[]? | . as $f | (.Name | ids) as $i | select(any($n[]; . == $i))
     | {id: $i, file: ($f.FilePath // ""), chosen: ($stated != "" and ($f.FilePath // "") == $stated and any($o[]; . == $i))}]'
bad=$(printf '%s' "$report" | jq -r --arg never "$never" --arg offers "$offers" --arg stated "$stated" "$IDS$never_findings"'
  | map(select(.chosen | not)) | group_by(.id)[] | "\(.[0].id): \([.[].file][:5] | join(" "))"')
aside=$(printf '%s' "$report" | jq -r --arg never "$never" --arg offers "$offers" --arg stated "$stated" "$IDS$never_findings"'
  | map(select(.chosen)) | map(.id) | unique | join(", ")')
while IFS= read -r b; do
  [ -n "$b" ] || continue
  echo "check-source-licence: $NAME: the source carries a licence docs/licences.yaml puts in 'never': $b" >&2
  errors=$((errors + 1))
done <<<"$bad"

[ "$errors" -eq 0 ] || exit 1
if [ -n "$aside" ]; then
  echo "check-source-licence: $NAME: set aside, upstream offers a choice and we take $license: $aside in $stated (upstream.licenseChoice)"
  echo "check-source-licence: $NAME: the source carries $license, and nothing else in 'never'"
else
  echo "check-source-licence: $NAME: the source carries $license, and nothing in 'never'"
fi
