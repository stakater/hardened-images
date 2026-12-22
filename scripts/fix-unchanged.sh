#!/usr/bin/env bash
# Does a fix branch already hold this fix?
#   scripts/fix-unchanged.sh <branch> [<path>...]
# Exits 0 when origin/<branch> exists and changes <path> (images/ if none is
# given) exactly as the last commit of HEAD does, compared by patch-id, so a
# branch built on an older main still counts as the same fix. Exits 1 when the
# branch is missing or holds a different fix; then the caller pushes it.
#
# The daily re-scan rebuilds each fix branch from main. Pushing it again when
# nothing in the fix changed started its checks again every day, on every
# open fix branch (story DX.5).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

BRANCH=${1:?usage: fix-unchanged.sh <branch> [<path>...]}
shift
[ "$#" -gt 0 ] || set -- images

git fetch -q origin "+refs/heads/$BRANCH:refs/remotes/origin/$BRANCH" 2>/dev/null || exit 1
git fetch -q origin main 2>/dev/null || {
  echo "fix-unchanged: cannot fetch origin/main" >&2
  exit 2
}
fork=$(git merge-base origin/main "origin/$BRANCH") || exit 1
theirs=$(git diff "$fork" "origin/$BRANCH" -- "$@" | git patch-id --stable | cut -d' ' -f1)
ours=$(git diff 'HEAD^' HEAD -- "$@" | git patch-id --stable | cut -d' ' -f1)
[ -n "$ours" ] && [ "$theirs" = "$ours" ]
