#!/usr/bin/env bash
# Is GitHub Pages switched on for the catalogue site? Keep one issue open while
# it is off:
#   scripts/check-pages.sh <owner/repo>
#
# Pages was switched off twice (2026-12-04, 2026-12-06) by something outside
# this repository, and the public site answered 404 for a day before anyone
# noticed: a red deploy is easy to miss (Jira SA-9929).
#
# off and no open issue -> open one, exit 1.
# off and an open issue -> update it, exit 1.
# on and an open issue  -> close it, exit 0.
# the setting cannot be read -> exit 1: a check that cannot run never passes.
# Uses the gh CLI with the token in GH_TOKEN. Needs issues: write.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

REPO=${1:?usage: check-pages.sh <owner/repo>}
TITLE="GitHub Pages is switched off: the catalogue site is down"
LABEL=site

if ! state=$(gh api "repos/$REPO" --jq .has_pages 2>/dev/null); then
  echo "check-pages: could not read whether Pages is on for $REPO" >&2
  exit 1
fi
case "$state" in
  true | false) ;;
  *)
    echo "check-pages: could not read whether Pages is on for $REPO (got '$state')" >&2
    exit 1
    ;;
esac

open=$(gh issue list --state open --label "$LABEL" --search "\"$TITLE\" in:title" --json number,title \
  --jq "map(select(.title == \"$TITLE\"))[0].number // empty" 2>/dev/null || true)

if [ "$state" = true ]; then
  if [ -n "$open" ]; then
    gh issue close "$open" --comment "GitHub Pages is switched on again."
    echo "check-pages: Pages is on; closed issue #$open"
  else
    echo "check-pages: Pages is on"
  fi
  exit 0
fi

body=$(mktemp)
trap 'rm -f "$body"' EXIT
{
  echo "GitHub Pages is switched **off** for \`$REPO\`, so the public catalogue site answers 404 and every deploy fails."
  echo
  echo "To switch it back on, a repository admin either opens https://github.com/$REPO/settings/pages and sets the source to **GitHub Actions**, or runs:"
  echo
  echo '```'
  echo "gh api -X POST repos/$REPO/pages -f build_type=workflow"
  echo '```'
  echo
  echo "Then re-run the \`site\` workflow. Something outside this repository switched it off; who or what is still unknown (Jira SA-9929): an organisation admin can read the audit log for \`repo.pages\` events."
  echo
  echo "_Last checked by the site workflow on $(date -u +%Y-%m-%d)._"
} >"$body"

if [ -n "$open" ]; then
  gh issue edit "$open" --body-file "$body" >/dev/null
  echo "check-pages: Pages is off; updated issue #$open" >&2
else
  gh label create "$LABEL" --color D93F0B --description "The catalogue site" --force >/dev/null 2>&1 || true
  url=$(gh issue create --title "$TITLE" --label "$LABEL" --body-file "$body")
  echo "check-pages: Pages is off; opened $url" >&2
fi
exit 1
