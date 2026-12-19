#!/usr/bin/env bash
# Add test-run records to the history branch (T.2 step 6,
# docs/planning/t2-step6-test-history.md):
#   scripts/history-push.sh <records-dir>
#
# <records-dir> holds <image>/<run>/ directories from scripts/test-record.sh.
# They are added under runs/ on the orphan branch HISTORY_BRANCH (default
# test-history) of HISTORY_URL (default: this checkout's origin), which is
# created on first use. Records are only ever added: a record that is already
# there is left as it is. When someone else pushed first, it fetches again and
# retries, so no record is lost.
#
# HISTORY_URL may carry a token; it is never printed.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

RECORDS=${1:?usage: history-push.sh <records-dir>}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
BRANCH=${HISTORY_BRANCH:-test-history}
URL=${HISTORY_URL:-$(git -C "$ROOT" remote get-url origin)}

die() {
  echo "history-push: $*" >&2
  exit 1
}
[ -d "$RECORDS" ] || die "no such directory: $RECORDS"
RECORDS=$(cd "$RECORDS" && pwd)
count=$(find "$RECORDS" -mindepth 2 -maxdepth 2 -type d | wc -l | tr -d ' ')
[ "$count" -gt 0 ] || {
  echo "history-push: no records in $RECORDS; nothing to push"
  exit 0
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
git -C "$work" init -q
git -C "$work" config user.name "${HISTORY_AUTHOR:-hardened-images test history}"
git -C "$work" config user.email "${HISTORY_EMAIL:-41898282+github-actions[bot]@users.noreply.github.com}"
git -C "$work" remote add origin "$URL"

for attempt in 1 2 3 4 5; do
  if git -C "$work" fetch -q --depth 1 origin "$BRANCH" 2>/dev/null; then
    git -C "$work" checkout -q -B "$BRANCH" FETCH_HEAD
  elif git -C "$work" ls-remote origin >/dev/null 2>&1; then
    # The remote answers but has no such branch: start it.
    git -C "$work" checkout -q --orphan "$BRANCH"
    git -C "$work" rm -rq --cached . 2>/dev/null || true
  else
    die "cannot reach the history remote"
  fi
  mkdir -p "$work/runs"
  # Add, never replace: cp -n leaves a record that is already there.
  for image in "$RECORDS"/*/; do
    mkdir -p "$work/runs/$(basename "$image")"
    for run in "$image"*/; do
      dest="$work/runs/$(basename "$image")/$(basename "$run")"
      [ -e "$dest" ] || cp -R "$run" "$dest"
    done
  done
  git -C "$work" add runs
  if git -C "$work" diff --cached --quiet; then
    echo "history-push: every record is already on $BRANCH"
    exit 0
  fi
  git -C "$work" commit -q -m "Test history: $count run(s)"
  if git -C "$work" push -q origin "HEAD:refs/heads/$BRANCH" 2>/dev/null; then
    echo "history-push: $count run(s) added to $BRANCH"
    exit 0
  fi
  echo "history-push: the push was refused (attempt $attempt); fetching again" >&2
  git -C "$work" reset -q --hard
  git -C "$work" clean -qfd
  sleep "$attempt"
done
die "could not push to $BRANCH after 5 attempts"
