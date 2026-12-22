#!/usr/bin/env bash
# What kind of fix scripts/auto-fix.sh left in the working tree for an image:
#   scripts/fix-kind.sh images/<name>
# Prints one word:
#   none   nothing changed
#   base   only the UBI base: its Containerfile, and its rpms.lock.yaml if it
#          locks UBI packages (scripts/bump-base.sh). Every image gets the same
#          kind of change when UBI publishes a new base, so the re-scan puts
#          all of them on one rolling branch, auto/fix-base (story DX.5)
#   other  anything else (a dependency patch, image.yaml): its own branch,
#          auto/fix-<name>, as before
#   empty-lock
#          the re-lock of rpms.lock.yaml locks no package: the new base
#          already has every package the image upgraded. check-image rule 27
#          refuses an empty lock, so the re-scan pushes nothing for the image
#          and warns: a person removes rpms.in.yaml, rpms.lock.yaml and the
#          install from the Containerfile (2026-12-22: keycloak,
#          netbird-dashboard and operaton held the base pull request back)
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

DIR=${1:?usage: fix-kind.sh images/<name>}
DIR=${DIR%/}

changed=$(git status --porcelain --untracked-files=all -- "$DIR" | cut -c4-)
if [ -z "$changed" ]; then
  echo none
elif grep -qx "$DIR/rpms.lock.yaml" <<<"$changed" && [ -f "$DIR/rpms.lock.yaml" ] &&
  ! grep -qE '^[[:space:]]*- url:' "$DIR/rpms.lock.yaml"; then
  echo empty-lock
elif ! grep -qvxE "$DIR/(Containerfile|rpms\.lock\.yaml)" <<<"$changed"; then
  echo base
else
  echo other
fi
