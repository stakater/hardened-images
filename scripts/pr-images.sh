#!/usr/bin/env bash
# What a pull request must build and test, and what it only re-tests, as JSON
# (stories DX.3 and DX.4):
#   scripts/pr-images.sh <base-sha> <head-sha>
#   {"dirs":[...],"stacks":[...],"retest":["images/<name>",...],"retestStacks":["stacks/<name>",...]}
# dirs and stacks are built from this checkout and tested. retest and
# retestStacks are tested on their newest published release, with this
# checkout's scripts and tests (retest-resolve.sh moves an image with no such
# release to dirs). Build wins: nothing is in both.
#
# Only what the change can affect:
#   - a file under images/<name>/ that a merge would publish a new release
#     for (change-kind-lib.sh, the same rule as changed-images.sh): that image
#     is built; so is every image whose own files read its directory
#     (images/<name>/), repeated until nothing is added; and every stack that
#     lists any of those. An image that only uses our published build of it
#     (pinned in tools.env) is not listed: a source change does not change what
#     its test runs, and a tools.env bump tests everything;
#   - a file under images/<name>/ that changes only its tests (functional/,
#     smoke/, charts/: the chart test's values and preInstall, the test
#     fields of image.yaml): the same images and stacks,
#     re-tested (DX.4);
#   - a file under stacks/<name>/: that stack and the images it lists;
#   - images/<name>/image.yaml changed only in notes (free text, never built
#     into the image; SA-10730, DX.6) or in staging.visibility and
#     staging.public (who may pull, ADR-002 rev 29; no other staging field),
#     compared parsed with yq: nothing. If yq cannot run, the image, as for
#     any other change;
#   - docs/, approved/, site/, .claude/ and top-level *.md: nothing;
#   - renovate-presets/, the Renovate presets consumers extend (story R.3,
#     ADR-014): nothing. No build or test reads them; make verify validates them;
#   - what cannot change a built image or what its tests run: nothing. The rules
#     (check-image.sh), tests/, renovate.json, the other workflows, verify.mk
#     (the Makefile reads it only for goals no image or stack job runs;
#     SA-10773), and the scripts in STATIC_SCRIPTS, which only those use. make
#     verify covers them on every pull request, every image included;
#   - a check the sweep runs on published releases (check-labels.sh,
#     check-parity.sh): every image and stack, never nothing. The sweep fails
#     only on a finding the new version lost, not on one it adds, and does not
#     sweep how check-parity reads an image (SA-10782). They are TEST_SCRIPTS
#     (DX.4): every image and stack is re-tested, and the re-test runs them
#     (test-image.sh) on each published release;
#   - deploy/, what the cluster's owners apply (runner RBAC, the build
#     runners): nothing. No build or test reads it;
#   - .github/actionlint.yaml, .github/build-runners.yaml and
#     .github/openshift-runners.yaml: nothing. The
#     first configures the workflow linter, the second holds the build
#     runners' label and maximum for tests/run.sh (ADR-007 rev 7);
#   - scripts/leftovers-allowed.txt and scripts/smoke-sweep.sh: nothing. Only
#     a long-lived cluster's run fails on a leftover, or sweeps; a pull
#     request's kind cluster only reports them (smoke-kind.sh), and make verify
#     checks the file's lines and the sweep (tests/run.sh);
#   - scripts/cluster-lock.sh: nothing. Only the self-hosted OpenShift jobs
#     take the lock, and no pull request runs one (ADR-007 rev 3);
#   - tools/<name>/, the source of a pipeline tool: nothing. Images are built
#     with its published image, pinned in tools.env; that bump is what tests
#     them. The tools workflow builds and self-tests the source;
#   - a script only tests use (BY_USER): the images and stacks that name it,
#     re-tested;
#   - a script that only tests an image (TEST_SCRIPTS): every image and stack,
#     re-tested. tests/run.sh checks that nothing the build runs calls one;
#   - a script of the chart test (CHART_SCRIPTS): the images whose image.yaml
#     declares charts, re-tested. smoke-kind.sh runs chart-test.sh for every
#     image, but for one without charts it stops before any cluster work, and
#     that path is in tests/run.sh, which make verify runs on every pull request;
#   - a script of a Crossplane package's smoke test (XPKG_SCRIPTS): the images
#     whose image.yaml says kind: xpkg (smoke-test.sh hands only those to
#     xpkg-smoke.sh), and the images and stacks that name it (SA-10771),
#     re-tested;
#   - the stack test (STACK_SCRIPTS): every stack, re-tested (it only runs
#     images, built or published; it changes none);
#   - charts/<name>/, a chart the factory builds: the images and stacks that
#     name its directory, re-tested;
#   - a pin in tools.env: the images and stacks that name its variable, or that
#     use a BY_USER script that does; everything if a pipeline script, the
#     Makefile or the image workflows name it (verify.mk does not count);
#   - anything else (the other scripts, Makefile, the image workflows, ...):
#     every image and every stack. Unknown means everything, never nothing.
# An all-zero <base> (not a pull request) lists everything. Images and stacks
# that no longer exist at <head> are left out. The publish workflow does not
# use this: it publishes what changed-images.sh lists.
# Everything built means nothing only re-tested.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR
export LC_ALL=C # one sort order for sort, comm and the JSON lists

BASE=${1:?usage: pr-images.sh <base-sha> <head-sha>}
HEAD=${2:?usage: pr-images.sh <base-sha> <head-sha>}
# A decision from a stale checkout is not CI's decision (story Q.1, gate 4).
# shellcheck source=scripts/freshness-lib.sh
. "$(dirname "$0")/freshness-lib.sh"
assert_fresh pr-images.sh
SLUG='[a-z0-9]([a-z0-9-]*[a-z0-9])?'
# tests/run.sh checks that nothing the image and stack jobs run calls one, but
# for check-image.sh (the build runs it first; make verify runs it for every
# image), this script, change-kind-lib.sh and ci-base.sh (they only choose;
# tests/run.sh tests the choice). test-gate.sh is the CVE gate's self-test: it builds only its own
# fixture, in images.yaml's gate-selftest job, which runs on every pull request
# that workflow starts for, whatever this script lists (SA-10710).
# test-hermetic.sh and test-smoke.sh are the same for the network and smoke
# self-tests (jobs hermetic and smoke-selftest): they build only their
# fixtures under tests/fixtures/ (SA-10836). What they call that the image
# jobs also run (prefetch.sh, smoke-kind.sh) is not listed here.
STATIC_SCRIPTS='advisory-review|approved-add|approved-pr|auto-fix|base-fix-pr|build-tool|bump-base|change-kind-lib|changed-charts|changed-images|chart-test-result|check-chart|chart-schema|check-image|check-pages|check-public|check-regression-test|check-secret-reads|check-sweep|check-tool|ci-base|daily-report|e2e|fix-go-deps|fix-kind|fix-targets|fix-unchanged|history-push|new-image|pr-images|publish-chart|pyxis-probe|report-findings|report-test|rescan-image|retest-openshift|rpm-lock|rpm-lock-guard|scan-findings|scanner-db|sign-chart|site-data|site-pages|test-gate|test-hermetic|test-scope|test-smoke|timed|update-deviations|verify-hook'
BY_USER='approved|functional-helper-function|functional-lib|netbird-network'
CHART_SCRIPTS='chart-cleanup|chart-deploy|chart-postrender|chart-test'
XPKG_SCRIPTS='xpkg-deps|xpkg-smoke|xpkg-smoke-cleanup'
# Scripts that only test a built image (DX.4): tests/run.sh checks that nothing
# the build runs calls one. xpkg-smoke and xpkg-smoke-cleanup are also
# XPKG_SCRIPTS, which is matched first: a change to one re-tests the Crossplane
# packages, not every image.
STACK_SCRIPTS='stack-test'
TEST_SCRIPTS='check-hygiene|check-labels|check-package|check-parity|platform-info|previous-release|published-release|retest-image|retest-resolve|smoke-kind|smoke-test|test-image|xpkg-smoke|xpkg-smoke-cleanup'
# shellcheck source=scripts/change-kind-lib.sh
. "$(dirname "$0")/change-kind-lib.sh"

json() { jq -R 'select(. != "")' | jq -cs .; }
# Directories under <top> at HEAD with a plain slug name that hold <file>.
dirs_with() { # <top> <file>
  git ls-tree -d --name-only "$HEAD" "$1/" | { grep -E "^$1/$SLUG\$" || true; } |
    while IFS= read -r d; do
      if git cat-file -e "$HEAD:$d/$2" 2>/dev/null; then echo "$d"; fi
    done
}
stack_images() { # <stack-dir>: the images it lists, as images/<name>
  git show "$HEAD:$1/images" 2>/dev/null | { grep -E "^$SLUG\$" || true; } | sed 's|^|images/|'
}

all_images=$(dirs_with images image.yaml | sort)
# The images whose image.yaml declares charts (rule 36); charts: [] declares none.
chart_images() {
  { git grep -lE '^charts:' "$HEAD" -- 'images/*/image.yaml' || true; } | sed 's/^[^:]*://' |
    while IFS= read -r y; do
      git show "$HEAD:$y" | grep -qE '^charts:[[:space:]]*\[\][[:space:]]*$' || dirname "$y"
    done
}
# The Crossplane packages: the images whose image.yaml says kind: xpkg.
xpkg_images() {
  { git grep -lE '^kind:[[:space:]]*xpkg[[:space:]]*$' "$HEAD" -- 'images/*/image.yaml' || true; } |
    sed 's/^[^:]*://' | while IFS= read -r y; do dirname "$y"; done
}
all_stacks=$(dirs_with stacks images | sort)

if [[ "$BASE" =~ ^0+$ ]]; then
  everything=1
else
  everything=0
  files=$(git diff --name-only "$BASE" "$HEAD")
fi

# users <pattern>: the images and stacks with a file that matches, as paths.
users() {
  { git grep -lwE "$1" "$HEAD" -- images/ stacks/ || true; } | sed -nE "s#^[^:]*:((images|stacks)/$SLUG)/.*#\\1#p" | sort -u
}
# add <paths from users>: built. rt_add: re-tested.
add() {
  local u
  while IFS= read -r u; do
    case "$u" in
      images/*) stack_imgs+="$u"$'\n' ;;
      stacks/*)
        stacks+="$u"$'\n'
        stack_imgs+="$(stack_images "$u")"$'\n'
        ;;
    esac
  done <<<"$1"
}
rt_add() {
  local u
  while IFS= read -r u; do
    case "$u" in
      images/*) rt_stack_imgs+="$u"$'\n' ;;
      stacks/*)
        rt_stacks+="$u"$'\n'
        rt_stack_imgs+="$(stack_images "$u")"$'\n'
        ;;
    esac
  done <<<"$1"
}
# tool_pins: the variables whose line in tools.env changed, or nothing and a
# failure if a line that is neither a pin nor a comment did.
tool_pins() {
  local lines
  lines=$(git diff -U0 "$BASE" "$HEAD" -- tools.env | grep -E '^[+-]' | grep -vE '^(\+\+\+|---) |^[+-][[:space:]]*(#|$)' || true)
  ! grep -qvE '^[+-][A-Z0-9_]+=' <<<"${lines:-+A=}" || return 1
  sed -E 's/^.([A-Z0-9_]+)=.*/\1/' <<<"$lines" | sort -u
}

# notes_only <dir>: its image.yaml at BASE and at HEAD, parsed with one yq run,
# are equal once notes, staging.visibility and staging.public are deleted (and
# a staging they leave empty). Fails if yq cannot run, so the image is
# listed: unknown means test it.
# shellcheck source=scripts/lib.sh
notes_only() {
  { git show "$BASE:$1/image.yaml" && printf '\n---\n' && git show "$HEAD:$1/image.yaml"; } 2>/dev/null |
    (. "$(dirname "$0")/lib.sh" && "$ENGINE" run --rm -i "$YQ_IMAGE" ea -o=json -I=0 '[.] | map(del(.notes, .staging.visibility, .staging.public) | del(.staging | select(type == "!!map" and length == 0)))') |
    jq -e 'length == 2 and .[0] == .[1]' >/dev/null
}

images='' stacks='' stack_imgs='' touched='' rt_images='' rt_stacks='' rt_stack_imgs='' rt_all=0
if [ "$everything" = 0 ]; then
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    if [[ "$f" =~ ^images/($SLUG)/image\.yaml$ ]] && notes_only "images/${BASH_REMATCH[1]}"; then
      :
    elif [[ "$f" =~ ^images/($SLUG)/ ]]; then
      touched+="images/${BASH_REMATCH[1]}"$'\n'
    elif [[ "$f" =~ ^stacks/($SLUG)/ ]]; then
      stacks+="stacks/${BASH_REMATCH[1]}"$'\n'
      stack_imgs+="$(stack_images "stacks/${BASH_REMATCH[1]}")"$'\n'
    elif [[ "$f" =~ ^(docs|approved|site|\.claude|tests|tools|deploy|renovate-presets)/ || "$f" =~ ^[^/]+\.md$ || "$f" = renovate.json || "$f" = verify.mk || "$f" = scripts/leftovers-allowed.txt || "$f" = scripts/smoke-sweep.sh || "$f" = scripts/cluster-lock.sh || "$f" =~ ^\.github/(actionlint|build-runners|openshift-runners)\.yaml$ ]]; then
      :
    elif [[ "$f" =~ ^scripts/(($STATIC_SCRIPTS)\.sh$|templates/|chart-schemas/) ]]; then
      :
    elif [[ "$f" =~ ^\.github/workflows/ && ! "$f" =~ /(images|build-certify)\.yaml$ ]]; then
      :
    elif [[ "$f" =~ ^scripts/($BY_USER)\.sh$ ]]; then
      rt_add "$(users "${BASH_REMATCH[1]}\.sh")"
    elif [[ "$f" =~ ^scripts/($XPKG_SCRIPTS)\.sh$ ]]; then
      rt_images+="$(xpkg_images)"$'\n'
      rt_add "$(users "${BASH_REMATCH[1]}\.sh")"
    elif [[ "$f" =~ ^scripts/($STACK_SCRIPTS)\.sh$ ]]; then
      rt_stacks+="$all_stacks"$'\n'
    elif [[ "$f" =~ ^scripts/($TEST_SCRIPTS)\.sh$ ]]; then
      rt_all=1
    elif [[ "$f" =~ ^scripts/($CHART_SCRIPTS)\.sh$ ]]; then
      rt_images+="$(chart_images)"$'\n'
    elif [[ "$f" =~ ^charts/($SLUG)/ ]]; then
      rt_add "$(users "charts/${BASH_REMATCH[1]}")"
    elif [ "$f" = tools.env ] && pins=$(tool_pins); then
      for pin in $pins; do
        # Every script that names the pin, but for the static ones.
        in_scripts=$({ git grep -lw "$pin" "$HEAD" -- scripts/ Makefile .github/workflows/images.yaml .github/workflows/build-certify.yaml || true; } |
          sed 's/^[^:]*://' | grep -vE "^scripts/(($STATIC_SCRIPTS)\.sh$|templates/)" || true)
        if grep -qvE "^scripts/($BY_USER)\.sh$" <<<"${in_scripts:-scripts/approved.sh}"; then
          everything=1
          break 2
        fi
        add "$(users "$pin")"
        for s in $in_scripts; do add "$(users "$(basename "$s" .sh)\.sh")"; done
      done
    else
      everything=1
      break
    fi
  done <<<"$files"
fi

if [ "$everything" = 1 ]; then
  jq -cn --argjson d "$(json <<<"$all_images")" --argjson s "$(json <<<"$all_stacks")" '{dirs: $d, stacks: $s, retest: [], retestStacks: []}'
  exit 0
fi

# A touched image a merge would publish is built; one whose only changes are its tests is re-tested.
publish=$(publishing_images "$BASE" "$HEAD")
while IFS= read -r dir; do
  [ -n "$dir" ] || continue
  if grep -qxF "$dir" <<<"$publish"; then images+="$dir"$'\n'; else rt_images+="$dir"$'\n'; fi
done < <(sort -u <<<"$touched")

# closure <images>: those images, and every image whose own files read the
# directory of one already in the set, until none is added.
closure() {
  local set more pattern dir
  set=$(sed '/^$/d' <<<"$1" | sort -u)
  while [ -n "$set" ]; do
    pattern=''
    while IFS= read -r dir; do
      [ -z "$dir" ] || pattern+="|$dir/"
    done <<<"$set"
    more=$({ git grep -l -E "${pattern#|}" "$HEAD" -- images/ || true; } | sed -E 's|^[^:]*:images/([^/]+)/.*|images/\1|' | sort -u |
      comm -23 - <(printf '%s\n' "$set"))
    [ -n "$more" ] || break
    set=$(printf '%s\n%s\n' "$set" "$more" | sort -u)
  done
  printf '%s\n' "$set"
}
images=$(closure "$images")
rt_images=$(closure "$rt_images")
if [ "$rt_all" = 1 ]; then
  rt_images=$all_images
  rt_stacks="$all_stacks"$'\n'
fi

# Stacks that run any of those images: built, or else re-tested.
for s in $all_stacks; do
  if stack_images "$s" | grep -qxF -f <(printf '%s\n' "$images"); then
    stacks+="$s"$'\n'
  elif stack_images "$s" | grep -qxF -f <(printf '%s\n' "$rt_images"); then
    rt_stacks+="$s"$'\n'
  fi
done

# Only what exists at HEAD; build wins.
keep() { grep -xF -f <(printf '%s\n' "$1") || true; }
# minus <list>: stdin without the lines of <list> (an empty list removes nothing).
minus() { grep -vxF -f <(printf '%s\n' "$1" | sed '/^$/d') || true; }
dirs_l=$(printf '%s\n%s\n' "$images" "$stack_imgs" | sort -u | keep "$all_images")
stacks_l=$(printf '%s\n' "$stacks" | sort -u | keep "$all_stacks")
rt_l=$(printf '%s\n%s\n' "$rt_images" "$rt_stack_imgs" | sort -u | keep "$all_images" | minus "$dirs_l")
rts_l=$(printf '%s\n' "$rt_stacks" | sort -u | keep "$all_stacks" | minus "$stacks_l")
jq -cn --argjson d "$(json <<<"$dirs_l")" --argjson s "$(json <<<"$stacks_l")" \
  --argjson r "$(json <<<"$rt_l")" --argjson rs "$(json <<<"$rts_l")" \
  '{dirs: $d, stacks: $s, retest: $r, retestStacks: $rs}'
