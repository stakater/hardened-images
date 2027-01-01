#!/usr/bin/env bash
# Adds a published factory release to the approved list (ADR-011, story A.2):
#
#   scripts/approved-add.sh <name> <digest> <tag>
#   scripts/approved-add.sh --chart <name> <digest> <version>
#
# With --chart, a published chart (ADR-011 revision 3, story DS.6): the same,
# in approved/charts.yaml (or APPROVED_CHARTS), for a chart this repository
# writes (charts/<name>/chart.yaml), its repository
# ghcr.io/stakater/hardened/charts/<name> and its purpose the ledger's summary.
#
# The digest goes into the dmap of the factory entry <name>, with <tag> beside
# it. Older digests stay: they are approved until a person removes them. A
# factory image with no entry gets one, its purpose from images/<name>/image.yaml
# (summary). Only `source: factory` entries are ever changed. Adding a digest
# that is already there changes nothing.
#
# The file is edited as text, one line or one entry inserted, so its comments
# and layout survive; the result must pass `approved.sh lint` or the file is
# left as it was. The list is approved/images.yaml, or APPROVED_LIST if set.
# The publish workflow runs this and opens the pull request; a person merges.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/lib.sh
. "$ROOT/scripts/lib.sh"

LIST=${APPROVED_LIST:-$ROOT/approved/images.yaml}
KIND=image KEY=images SRCFILE=images/%s/image.yaml REPO_FMT=ghcr.io/stakater/ubi/%s
if [ "${1:-}" = --chart ]; then
  shift
  LIST=${APPROVED_CHARTS:-$ROOT/approved/charts.yaml}
  KIND=chart KEY=charts SRCFILE=charts/%s/chart.yaml REPO_FMT=ghcr.io/stakater/hardened/charts/%s
fi

die() {
  echo "approved-add: $*" >&2
  exit 2
}

[ $# -eq 3 ] || die "usage: approved-add.sh [--chart] <name> <digest> <tag>"
NAME=$1 DIGEST=$2 TAG=$3
[[ $NAME =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "name must be a lowercase slug, got '$NAME'"
[[ $DIGEST =~ ^sha256:[a-f0-9]{64}$ ]] || die "digest must be sha256:<64 hex>, got '$DIGEST'"
[[ $TAG =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] || die "not a tag: '$TAG'"
[ "$TAG" != latest ] || die "tag latest is not allowed (ADR-011, L5)"
[ -f "$LIST" ] || die "cannot read $LIST"

json=$("$ROOT/scripts/yaml-to-json.sh" "$LIST" 2>/dev/null) || die "cannot read $LIST (not YAML?)"
src=$(jq -r --arg n "$NAME" --arg k "$KEY" '[.[$k][]? | select(.name == $n)][0].source // ""' <<<"$json")
if [ -n "$src" ] && [ "$src" != factory ]; then
  die "$NAME is a $src entry: only factory entries are changed here"
fi
# shellcheck disable=SC2059 # the format is one of the two above
srcfile=$(printf "$SRCFILE" "$NAME")
# shellcheck disable=SC2059
REPOSITORY=$(printf "$REPO_FMT" "$NAME")
[ -f "$ROOT/$srcfile" ] || die "no $srcfile: only ${KIND}s built here are added"

if [ -n "$src" ] && jq -e --arg n "$NAME" --arg d "$DIGEST" \
  --arg k "$KEY" '.[$k][] | select(.name == $n) | .dmap | has($d)' <<<"$json" >/dev/null; then
  echo "approved-add: $NAME $DIGEST is already on the list"
  exit 0
fi

tmp=$(mktemp "${LIST%/*}/.approved-add.XXXXXX")
trap 'rm -f "$tmp"' EXIT

# insert_after <line> <text>: the list with <text> after that line, into $tmp.
# ENVIRON, not awk -v, which would read escapes in the text and, on macOS,
# refuses a newline in it.
insert_after() {
  ADD=$2 awk -v at="$1" '{ print } NR == at { print ENVIRON["ADD"] }' "$LIST" >"$tmp"
}

if [ -n "$src" ]; then
  # After the last digest line of the entry's dmap.
  line=$(awk -v n="  - name: $NAME" '
    $0 == n { in_entry = 1; next }
    /^  - / { in_entry = 0 }
    in_entry && /^      "sha256:/ { last = NR }
    END { print last + 0 }' "$LIST")
  [ "$line" -gt 0 ] || die "cannot find the dmap lines of $NAME in $LIST (edit it by hand)"
  insert_after "$line" "      \"$DIGEST\": [\"$TAG\"]"
  what="added $TAG ($DIGEST) to $NAME"
else
  purpose=$("$ROOT/scripts/yaml-to-json.sh" "$ROOT/$srcfile" | jq -r '.summary // ""')
  [ -n "$purpose" ] || die "$srcfile has no summary to use as the purpose"
  # After the last factory entry, or at the end if there is none.
  line=$(awk '
    function close_entry() { if (src == "factory" && cur) last = cur }
    /^  - name: / { close_entry(); src = ""; cur = 0 }
    /^    source: / { src = $2 }
    /^      "sha256:/ { cur = NR }
    END { close_entry(); print last + 0 }' "$LIST")
  entry=$(printf '  - name: %s\n    purpose: %s\n    source: factory\n    repository: %s\n    dmap:\n      "%s": ["%s"]' \
    "$NAME" "$(jq -n --arg p "$purpose" '$p')" "$REPOSITORY" "$DIGEST" "$TAG")
  if [ "$line" -eq 0 ] && grep -qx "$KEY: \[\]" "$LIST"; then
    # The first entry of an empty list: "charts: []" becomes the list.
    ADD="$KEY:
$entry" awk -v k="$KEY: []" '$0 == k { print ENVIRON["ADD"]; next } { print }' "$LIST" >"$tmp"
  else
    [ "$line" -gt 0 ] || line=$(wc -l <"$LIST" | tr -d ' ')
    insert_after "$line" "$entry"
  fi
  what="new entry $NAME with $TAG ($DIGEST)"
fi

if [ "$KIND" = chart ]; then
  # The charts list, with the images list it sits beside (no in-use files).
  APPROVED_CHARTS="$tmp" "$ROOT/scripts/approved.sh" lint "${APPROVED_LIST:-$ROOT/approved/images.yaml}" >/dev/null || die "the list would fail lint; $LIST is unchanged"
else
  "$ROOT/scripts/approved.sh" lint "$tmp" >/dev/null || die "the list would fail lint; $LIST is unchanged"
fi
cat "$tmp" >"$LIST"
echo "approved-add: $what"
