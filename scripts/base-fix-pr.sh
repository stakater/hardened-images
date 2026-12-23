#!/usr/bin/env bash
# One commit with every image's base bump, for the re-scan's rolling branch:
#   scripts/base-fix-pr.sh <patch dir>
#
# <patch dir> holds, per image, <name>.patch (its base bump: the Containerfile
# and, if it locks UBI packages, rpms.lock.yaml; scripts/fix-kind.sh says
# "base") and <name>.txt (what scripts/auto-fix.sh did). Run on a clean
# checkout of main, it applies them all as one commit on the branch
# BASE_FIX_BRANCH (default auto/fix-base) and prints:
#   changed=true|false   false: no patch, or origin already holds this fix
#                        (scripts/fix-unchanged.sh), so nothing to push
#   images=<a b ...>     the images in the commit
#
# The same digests move in tools.env and the new-image templates.
#
# When UBI publishes a new base, every image gets the same one-line change.
# One branch, one pull request and one run of the checks, capped at 6 jobs at
# a time, instead of one per image: 68 per-image runs held all of the
# organisation's runners on 2026-12-22 (story DX.5). It pushes nothing; the
# re-scan workflow does, with its token.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

DIR=${1:?usage: base-fix-pr.sh <patch dir>}
BRANCH=${BASE_FIX_BRANCH:-auto/fix-base}
ROOT=$(cd "$(dirname "$0")/.." && pwd)

die() {
  echo "base-fix-pr: $*" >&2
  exit 1
}

patches=$(find "$DIR" -maxdepth 1 -name '*.patch' | sort)
if [ -z "$patches" ]; then
  echo "base-fix-pr: no base bump today" >&2
  echo "changed=false"
  exit 0
fi

git checkout -q -B "$BRANCH"
names=() notes=''
while IFS= read -r p; do
  name=$(basename "$p" .patch)
  git apply --index "$p" || die "$(basename "$p") does not apply to main: rebuild it, do not skip it"
  names+=("$name")
  [ ! -f "$DIR/$name.txt" ] || notes+="$name: $(tr '\n' ' ' <"$DIR/$name.txt")"$'\n'
done <<<"$patches"

# The same digest moves wherever else the factory pins it: tools.env
# (UBI_MINIMAL_IMAGE: the CVE gate's self-test and the smoke test's stand-in)
# and the new-image templates. Otherwise each base bump needs a follow-up
# pull request, and the self-test fails on every pull request until it lands
# (#759, SA-10632). Pairs are read from the patches: a removed line's digest
# and the next added line's.
pairs=$(while IFS= read -r p; do
  awk '/^-[^-]/ && match($0, /@sha256:[0-9a-f]+/) { old = substr($0, RSTART + 8, RLENGTH - 8); next }
       /^\+[^+]/ && old != "" && match($0, /@sha256:[0-9a-f]+/) { new = substr($0, RSTART + 8, RLENGTH - 8); if (new != old) print old, new; old = ""; next }
       { old = "" }' "$p"
done <<<"$patches" | sort -u)
pinned=$(ls tools.env scripts/templates/*/Containerfile 2>/dev/null || true)
if [ -n "$pairs" ] && [ -n "$pinned" ]; then
  while read -r old new; do
    # shellcheck disable=SC2086 # one argument per file; no spaces in these paths
    grep -lE "@sha256:$old([^0-9a-f]|\$)" $pinned 2>/dev/null | while IFS= read -r f; do
      sed -E -i.bak "s/@sha256:$old([^0-9a-f]|\$)/@sha256:$new\1/g" "$f" && rm -f "$f.bak"
      git add "$f"
      echo "base-fix-pr: $f: $old -> $new" >&2
    done
  done <<<"$pairs"
fi

git commit -q -m "Base image bump for ${#names[@]} image(s), found by the re-scan

$notes
Prepared by scripts/auto-fix.sh and scripts/base-fix-pr.sh. Not reviewed by a person yet."

if "$ROOT/scripts/fix-unchanged.sh" "$BRANCH" images; then
  echo "base-fix-pr: origin/$BRANCH already holds this fix: nothing to push" >&2
  echo "changed=false"
else
  echo "changed=true"
fi
echo "images=${names[*]}"
