#!/usr/bin/env bash
# A fix comes with a test that fails without it (story Q.1, gate 2):
#   scripts/check-regression-test.sh <base> <head>
#
# A pull request is a fix when its branch starts with fix/, or a commit
# subject in <base>..<head> says fix, fixes, fixed or fixing. A fix must
# change a test: tests/, an image's functional/ or contracts/, a stack's
# test.sh, or a chart's own tests (charts/<name>/tests/: unit, scripts,
# functional, chart-test; ADR-012 rev 6). Not asked of:
#   - a change to docs only (docs/, *.md);
#   - a vulnerability fix: branch auto/fix-* (the re-scan's), or every fix
#     subject names a CVE; the CVE gate is its test (ADR-008);
#   - a pull request with the label no-regression-test, which a person adds
#     with the reason in the pull request (an agent asks first,
#     .claude/settings.json).
# With RUN_ON_BASE=1 and a change under tests/, it also runs the head's
# tests/run.sh on the merge base's code, and fails unless at least one case
# fails there: a test that passes without the fix does not test it. With
# RUN_ON_BASE=1, a change under charts/<name>/tests/ and none under tests/,
# each such chart's check (scripts/check-chart.sh, its unit and script suites
# among its rules) runs on the merge base's chart with the head's tests, and
# at least one chart's must fail there. CHECK_CHART names another check (the
# unit tests of this script).
#
# Environment: BRANCH (the pull request's branch), LABELS (its labels,
# comma-separated), RUN_ON_BASE. .github/workflows/regression-test.yaml runs it.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

BASE=${1:?usage: check-regression-test.sh <base> <head>}
HEAD=${2:?usage: check-regression-test.sh <base> <head>}
BRANCH=${BRANCH:-}
LABELS=${LABELS:-}

say() { echo "check-regression-test: $*"; }
fail() {
  echo "check-regression-test: $*" >&2
  exit 1
}

# Commits, not names: in the base's worktree below, HEAD names the base.
HEAD=$(git rev-parse --verify -q "$HEAD^{commit}") || fail "cannot read the commit $2"
mb=$(git merge-base "$BASE" "$HEAD" 2>/dev/null) || fail "cannot read the commits $BASE..$2 (a shallow checkout? fetch-depth 0)"
subjects=$(git log --no-merges --format=%s "$mb..$HEAD")
files=$(git diff --name-only "$mb" "$HEAD")

FIX_WORD='(^|[^[:alnum:]])fix(es|ed|ing)?([^[:alnum:]]|$)'
fix_subjects=$(grep -Ei "$FIX_WORD" <<<"$subjects" || true)
case "$BRANCH" in
  fix/*) is_fix=1 ;;
  *) [ -n "$fix_subjects" ] && is_fix=1 || is_fix=0 ;;
esac
[ "$is_fix" = 1 ] || {
  say "not a fix (branch '$BRANCH', no commit subject says fix): no regression test asked"
  exit 0
}

if [ -n "$files" ] && ! grep -vqE '^docs/|\.md$' <<<"$files"; then
  say "a fix to the docs only: no regression test asked"
  exit 0
fi
case "$BRANCH" in
  auto/fix-*)
    say "the re-scan's vulnerability fix: the CVE gate is its test"
    exit 0
    ;;
esac
if [ -n "$fix_subjects" ] && ! grep -vqE 'CVE-[0-9]{4}-[0-9]+' <<<"$fix_subjects"; then
  say "a vulnerability fix (every fix commit names a CVE): the CVE gate is its test"
  exit 0
fi
case ",$LABELS," in
  *,no-regression-test,*)
    say "a fix without a regression test, by the label no-regression-test: its reason is in the pull request"
    exit 0
    ;;
esac

tests_changed=$(grep -E '^tests/|^images/[^/]+/(functional|contracts)/|^stacks/[^/]+/test\.(sh|bats)$|^charts/[^/]+/tests/' <<<"$files" || true)
[ -n "$tests_changed" ] ||
  fail "a fix with no regression test: change tests/, an image's functional/ or contracts/, a stack's test.sh or test.bats, or a chart's charts/<name>/tests/, with a case that fails without the fix. Or a person adds the label no-regression-test, with the reason in the pull request. Files changed: $(tr '\n' ' ' <<<"$files")"
say "a fix, with tests changed: $(tr '\n' ' ' <<<"$tests_changed")"

charts_changed=$(sed -n 's#^charts/\([^/]*\)/tests/.*#\1#p' <<<"$tests_changed" | sort -u)
grep -q '^tests/' <<<"$tests_changed" || [ -n "$charts_changed" ] || {
  say "no change under tests/: a functional test is proven by the smoke test's run against a do-nothing image, not here"
  exit 0
}
[ "${RUN_ON_BASE:-}" = 1 ] || exit 0

# The head's tests on the merge base's code: at least one case must fail.
wt=$(mktemp -d "${TMPDIR:-/tmp}/regression-base.XXXXXX")
# The cleanup never changes the verdict: the base's tests may leave files the
# runner's user cannot remove (containers' root-owned .ctx/<image>/
# hermeto-output), and a failing rm under errexit made the gate exit 1 after
# it had passed (PR #917). What is left is named, and the exit status stays.
cleanup() {
  local rc=$? left
  git worktree remove --force "$wt" >/dev/null 2>&1 || rm -rf "$wt" 2>/dev/null || {
    # awk reads to the end: head would break the pipe (PR #873).
    left=$(find "$wt" -mindepth 1 -maxdepth 4 2>/dev/null | awk 'NR <= 10') || true
    echo "check-regression-test: warning: could not remove the base's worktree $wt; left: $(tr '\n' ' ' <<<"$left")" >&2
  }
  exit "$rc"
}
trap cleanup EXIT
git worktree add -q --detach "$wt" "$mb"
if ! grep -q '^tests/' <<<"$tests_changed"; then
  # A chart's own tests only: the head's tests of each changed chart, on the
  # base's chart. A chart the base does not have fails its check there too.
  red=""
  for c in $charts_changed; do
    rm -rf "$wt/charts/$c/tests"
    git -C "$wt" checkout -q "$HEAD" -- "charts/$c/tests"
    say "running the head's charts/$c/tests on the merge base $(git rev-parse --short "$mb")'s chart"
    if (cd "$wt" && ${CHECK_CHART:-scripts/check-chart.sh} "charts/$c") >"$wt.log" 2>&1; then
      tail -3 "$wt.log" >&2
    else
      awk '/FAIL/ && n++ < 10 { print "  without the fix: " $0 }' "$wt.log"
      red="$red $c"
    fi
    rm -f "$wt.log"
  done
  # shellcheck disable=SC2086 # chart names, one per word, never globs
  [ -n "$red" ] || fail "the head's chart tests all pass on the base too:$(printf ' charts/%s' $charts_changed): none of them fails without the fix, so none tests it"
  # shellcheck disable=SC2086 # chart names, one per word, never globs
  say "the head's tests of$(printf ' charts/%s' $red) fail on the base, as a regression test must"
  exit 0
fi
git -C "$wt" checkout -q "$HEAD" -- tests
say "running the head's tests/run.sh on the merge base $(git rev-parse --short "$mb")"
if (cd "$wt" && tests/run.sh) >"$wt.log" 2>&1; then
  tail -3 "$wt.log" >&2
  rm -f "$wt.log"
  fail "the head's tests all pass on the base too: none of them fails without the fix, so none tests it"
fi
# The first ten, read by awk to the end: head would close the pipe early, and
# with pipefail a long list then failed the check (PR #873, 2026-12-25).
awk '/^FAIL - / && n++ < 10 { print "  without the fix: " $0 }' "$wt.log"
rm -f "$wt.log"
say "the head's tests fail on the base, as a regression test must"
