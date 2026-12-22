#!/usr/bin/env bash
# This repository is public. It may cite Jira keys (they open only with a
# Stakater login), but it must never name:
#   - a private repository: describe one instead ("SCO's charts", "MTO's
#     operator"). Owner's decision, 2026-12-06.
#   - a customer or prospect: describe the need instead ("a product that asks
#     for it"). Owner's decision, 2026-12-22, after a customer's name reached
#     an ADR on a public branch.
#
#   scripts/check-public.sh          the files git tracks in this repository
#   scripts/check-public.sh <dir>    every file under <dir> (for the tests)
#
# The customer names are a deny-list kept OUT of this repository, one name per
# line (# comments and blank lines ignored), matched as whole words in any case:
#   PUBLIC_DENYLIST_TEXT   the list itself (CI: the repository secret
#                          PUBLIC_DENYLIST, docs/setup.md)
#   PUBLIC_DENYLIST        a file with the list; default
#                          ~/.config/stakater/public-denylist
#   PUBLIC_DENYLIST=none   names are not checked, and the output says so; for
#                          a contributor without the list. CI never sets it
# No list at all fails: a check that cannot run must fail (CLAUDE.md).
#
# A hit is reported as <file>:<line> only, never with the name: CI logs of a
# public repository are public, and printing the name would publish it.
#
# Exit status: 0 clean, 1 a private repository or a customer is named, or no
# deny-list.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# Split so that this file does not match itself.
PATTERN="stakater""-ab/"

if [ $# -gt 0 ]; then
  files=$(grep -rIl -- '' "$1" || true)
else
  cd "$(dirname "$0")/.."
  files=$(git ls-files)
fi

rc=0
found=$(printf '%s\n' "$files" | sed '/^$/d' | tr '\n' '\0' | xargs -0 grep -Il -- "$PATTERN" 2>/dev/null || true)
if [ -n "$found" ]; then
  echo "check-public: these files name a private repository; describe it instead:" >&2
  printf '%s\n' "$found" | sed 's/^/  /' >&2
  rc=1
fi

list=$(mktemp)
trap 'rm -f "$list"' EXIT
if [ -n "${PUBLIC_DENYLIST_TEXT:-}" ]; then
  printf '%s\n' "$PUBLIC_DENYLIST_TEXT" >"$list"
elif [ "${PUBLIC_DENYLIST:-}" = none ]; then
  echo "check-public: PUBLIC_DENYLIST=none: customer names NOT checked (CI checks them on every pull request)" >&2
  : >"$list"
else
  src=${PUBLIC_DENYLIST:-$HOME/.config/stakater/public-denylist}
  if [ ! -s "$src" ]; then
    echo "check-public: no deny-list of customer names at $src (set PUBLIC_DENYLIST to the file the owner gives you, or PUBLIC_DENYLIST=none to skip only that part, said in the output)" >&2
    exit 1
  fi
  cp "$src" "$list"
fi
# One name per line, without comments, blank lines or surrounding space.
names=$(sed -e 's/#.*//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$list" | sed '/^$/d')
if [ -n "$names" ]; then
  printf '%s\n' "$names" >"$list"
  # -H always names the file, so cut keeps <file>:<line> and drops the text
  # (with the name in it). A file name containing ':' is cut short, never
  # leaked.
  hits=$(printf '%s\n' "$files" | sed '/^$/d' | tr '\n' '\0' |
    xargs -0 grep -HIinwF -f "$list" -- 2>/dev/null | cut -d: -f1,2 || true)
  if [ -n "$hits" ]; then
    echo "check-public: these lines name a customer or prospect; describe the need instead (the name is not printed: this log is public):" >&2
    printf '%s\n' "$hits" | sed 's/^/  /' >&2
    rc=1
  fi
fi

[ "$rc" = 0 ] && echo "check-public: no private repository or customer is named"
exit "$rc"
