#!/usr/bin/env bash
# Adds a publish run's digests to the approved list through ONE rolling pull
# request (ADR-011, story A.2, SA-9930):
#
#   scripts/approved-pr.sh <published-dir>
#
# <published-dir> holds one file per image the run published, each one line:
# "<name> <digest> <tag>", or per chart, "<name> <digest> <version> chart"
# (publish-charts.yaml, ADR-011 revision 3: approved/charts.yaml). Each is
# added with approved-add.sh (--chart for a chart) on branch
# APPROVED_BRANCH (default auto/approved):
#   - while a pull request from that branch is open, on top of it with main
#     merged in, and the run's table is added to it as a comment;
#   - otherwise from main, and the pull request is opened. A branch left from
#     a merged or closed pull request is replaced; a branch that no pull
#     request has yet is another run's, a moment ahead, and is built on.
# A push refused because another run pushed first is fetched and retried, so
# no digest is lost and parallel publishes never open competing requests.
# Then verify is started on the branch: a pull request opened with a
# workflow's token starts no workflow.
#
# REMOTE_URL (default: this checkout's origin) may carry a token; it is never
# printed. RUN_URL names the publish run in the text. Needs gh, git and jq.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

PUBLISHED=${1:?usage: approved-pr.sh <published-dir>}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
BRANCH=${APPROVED_BRANCH:-auto/approved}
URL=${REMOTE_URL:-$(git -C "$ROOT" remote get-url origin)}
RUN=${RUN_URL:-a publish run}

die() {
  echo "approved-pr: $*" >&2
  exit 1
}
if [ ! -d "$PUBLISHED" ] || [ -z "$(ls -A "$PUBLISHED")" ]; then
  echo "approved-pr: nothing was published"
  exit 0
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
git -C "$work" init -q
git -C "$work" config user.name "github-actions[bot]"
git -C "$work" config user.email "41898282+github-actions[bot]@users.noreply.github.com"
git -C "$work" remote add origin "$URL"

rows="$work/.git/approved-rows" body="$work/.git/approved-body"
for attempt in 1 2 3 4 5; do
  git -C "$work" fetch -q origin main 2>/dev/null || die "cannot fetch main"
  main=$(git -C "$work" rev-parse FETCH_HEAD)
  tip=""
  if git -C "$work" fetch -q origin "$BRANCH" 2>/dev/null; then
    tip=$(git -C "$work" rev-parse FETCH_HEAD)
  fi
  prs=$(gh pr list --head "$BRANCH" --state all --json number,state,headRefOid) || die "cannot list pull requests"
  open=$(jq -r '[.[] | select(.state == "OPEN")][0].number // empty' <<<"$prs")
  base=$main
  if [ -n "$tip" ] && { [ -n "$open" ] ||
    ! jq -e --arg t "$tip" 'any(.[]; .state != "OPEN" and .headRefOid == $t)' <<<"$prs" >/dev/null; }; then
    base=$tip
  fi
  git -C "$work" checkout -q -f -B "$BRANCH" "$base"
  # A reused branch takes in main: an image admitted since the branch was cut
  # must be there, or the list's lint fails on the branch (run 48782274469).
  if [ "$base" != "$main" ] && ! git -C "$work" merge -q --no-edit "$main" 2>/dev/null; then
    git -C "$work" merge --abort
    echo "::warning title=main not merged::$BRANCH conflicts with main; a person must resolve it on the pull request"
  fi
  : >"$rows"
  names=""
  for f in "$PUBLISHED"/*; do
    kind=""
    read -r name digest tag kind <"$f"
    if [ "$kind" = chart ]; then
      APPROVED_LIST="$work/approved/images.yaml" APPROVED_CHARTS="$work/approved/charts.yaml" \
        "$ROOT/scripts/approved-add.sh" --chart "$name" "$digest" "$tag"
      label="$name (chart)"
    else
      APPROVED_LIST="$work/approved/images.yaml" "$ROOT/scripts/approved-add.sh" "$name" "$digest" "$tag"
      label=$name
    fi
    names="${names:+$names, }$label"
    echo "| \`$label\` | \`$tag\` | \`$digest\` |" >>"$rows"
  done
  if git -C "$work" diff --quiet -- approved/; then
    echo "approved-pr: the list on $BRANCH already has every digest; nothing to do"
    exit 0
  fi
  git -C "$work" add -- approved/
  git -C "$work" commit -q -m "Approved list: add $names releases

Added by $RUN with scripts/approved-add.sh (story A.2). Not reviewed by a person yet."
  # The lease: the branch must still be where it was fetched (or absent).
  if git -C "$work" push -q --force-with-lease="refs/heads/$BRANCH:$tip" origin "HEAD:refs/heads/$BRANCH" 2>/dev/null; then
    break
  fi
  [ "$attempt" -lt 5 ] || die "could not push $BRANCH after 5 attempts"
  echo "approved-pr: the push was refused (attempt $attempt); another run pushed first, fetching again" >&2
  sleep "${APPROVED_RETRY_SECONDS:-$attempt}"
done
echo "approved-pr: $names added on $BRANCH"

table() {
  echo "$RUN released these images to GHCR:"
  echo
  echo "| Image | Tag | Digest |"
  echo "|---|---|---|"
  cat "$rows"
}
if [ -z "$open" ]; then
  {
    table
    echo
    echo "\`scripts/approved-add.sh\` added each digest to its factory entry in \`approved/images.yaml\`. Older digests stay approved until someone removes them (ADR-011, story A.2). Later publish runs add theirs to this pull request, each as a comment, until it is merged."
    echo
    echo "**Review before merging: a merge approves these digests for Stakater products.** \`verify\` reports on this pull request as the status \`verify (dispatched)\`."
  } >"$body"
  if ! gh pr create --head "$BRANCH" --base main --title "Approved list: add published releases" --body-file "$body"; then
    # Another run may have opened it a moment ago.
    open=$(gh pr list --head "$BRANCH" --state open --json number | jq -r '.[0].number // empty')
    [ -n "$open" ] || echo "::warning title=Pull request not opened::Branch $BRANCH is pushed, but the pull request could not be opened. Is 'Allow GitHub Actions to create and approve pull requests' enabled (docs/setup.md 2a)?"
  fi
fi
if [ -n "$open" ]; then
  gh pr comment "$open" --body "$(table)" || echo "::warning title=Comment not added::$names added on $BRANCH, but pull request #$open has no comment saying so"
fi
gh workflow run verify --ref "$BRANCH" || echo "::warning title=verify not started::run it on $BRANCH by hand"
