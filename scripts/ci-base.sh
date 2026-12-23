#!/usr/bin/env bash
# The commit a run of images.yaml compares against, for scripts/pr-images.sh:
#   scripts/ci-base.sh <event> <branch> <all>
#
#   pull_request                 the base the merge commit merges into (HEAD^1)
#   any other event, on main     all zeros: everything
#   <all> = true                 all zeros: everything, asked for by a person
#   any other event, on a branch where the branch leaves origin/main
#                                (git merge-base): only what the branch changes
#
# A run started by hand, or by the daily re-scan (gh workflow run images --ref
# auto/fix-<name>), on a branch used to compare against all zeros and so built
# every image: 68 fix branches made 7,714 jobs on 2026-12-22 and held every
# runner of the organisation for hours (story DX.5). origin/main must be
# fetched (images.yaml checks out with fetch-depth 0); if it is not, this fails
# rather than guessing.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

EVENT=${1:?usage: ci-base.sh <event> <branch> <all>}
BRANCH=${2:?usage: ci-base.sh <event> <branch> <all>}
ALL=${3:-false}
ZERO=0000000000000000000000000000000000000000

if [ "$EVENT" = pull_request ]; then
  git rev-parse --verify -q 'HEAD^1' || {
    echo "ci-base: a pull request's merge commit has no first parent (fetch-depth?)" >&2
    exit 1
  }
elif [ "$ALL" = true ] || [ "$BRANCH" = main ]; then
  echo "$ZERO"
else
  git merge-base origin/main HEAD 2>/dev/null || {
    echo "ci-base: cannot find where $BRANCH leaves origin/main (is origin/main fetched? fetch-depth 0)" >&2
    exit 1
  }
fi
