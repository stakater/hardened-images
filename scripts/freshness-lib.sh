#!/usr/bin/env bash
# Sourced, never run (story Q.1, gate 4): a script that decides what is built
# or published says which commit it decided on, and outside CI refuses a
# checkout that is behind origin/main. On 2026-12-18 an old local copy of
# changed-images.sh listed 60 images to publish where CI's listed none.
#
#   assert_fresh <script name>
#
# In CI (CI set, as GitHub Actions sets it) the checkout is the run's own: only
# the commit is printed. ALLOW_STALE=1 runs anyway, and says so. Otherwise it
# fetches origin's main and fails unless HEAD contains it; it fails too when it
# cannot fetch, because a check that cannot run must not pass. Prints to
# stderr: the scripts' standard output is data their callers read.
assert_fresh() {
  local name=$1 repo head
  repo=$(cd "$(dirname "$0")" && git rev-parse --show-toplevel 2>/dev/null) || {
    echo "$name: not in a git checkout, so it cannot tell whether it is current; set ALLOW_STALE=1 to run anyway" >&2
    return 1
  }
  head=$(git -C "$repo" rev-parse --short HEAD 2>/dev/null) || head=unknown
  if [ -n "${CI:-}" ]; then
    echo "$name: decided on commit $head (CI)" >&2
    return 0
  fi
  if [ "${ALLOW_STALE:-}" = 1 ]; then
    echo "$name: decided on commit $head (ALLOW_STALE=1: not checked against origin/main)" >&2
    return 0
  fi
  if ! git -C "$repo" fetch -q origin main 2>/dev/null; then
    echo "$name: cannot fetch origin/main to check that this checkout ($head) is current; set ALLOW_STALE=1 to run anyway" >&2
    return 1
  fi
  if ! git -C "$repo" merge-base --is-ancestor FETCH_HEAD HEAD; then
    echo "$name: this checkout ($head) is behind origin/main ($(git -C "$repo" rev-parse --short FETCH_HEAD)): its scripts may decide differently from CI's. Update it, or set ALLOW_STALE=1 to run anyway" >&2
    return 1
  fi
  echo "$name: decided on commit $head, current with origin/main" >&2
}
