#!/usr/bin/env bash
# The guards of the rpm-lock workflow (story U.2, SA-10521), which writes an
# image's rpms.lock.yaml on a GitHub runner and pushes it to a branch:
#
#   scripts/rpm-lock-guard.sh inputs <image> <branch> <ref> <checkout>
#     fails unless the workflow was dispatched from main (<ref> is
#     refs/heads/main: only main's reviewed scripts run with its write token),
#     <branch> is a plain branch name that is neither main nor auto/* (the
#     re-scan's and the approved list's, which their workflows rebuild and
#     force-push), and <checkout>/images/<image>/rpms.in.yaml exists.
#
#   scripts/rpm-lock-guard.sh changes <image> <checkout>
#     after scripts/rpm-lock.sh: fails if images/<image>/rpms.lock.yaml is
#     missing or empty, or if anything else in <checkout> changed (tracked or
#     not); prints changed=true when the lock is new or modified, changed=false
#     when nothing changed.
#
# It pushes nothing and needs no token.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

die() {
  echo "rpm-lock-guard: $*" >&2
  exit 1
}
usage() { die "usage: rpm-lock-guard.sh inputs <image> <branch> <ref> <checkout> | changes <image> <checkout>"; }

image_name() { # <image>
  [[ "$1" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || die "not an image name: '$1' (the directory under images/)"
}

case "${1:-}" in
inputs)
  [ "$#" -eq 5 ] || usage
  image=$2 branch=$3 ref=$4 dir=$5
  [ "$ref" = refs/heads/main ] ||
    die "dispatched from '$ref': run it from main (refs/heads/main), so that only reviewed scripts run with a write token"
  [[ "$branch" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ && "$branch" != *..* && "$branch" != */ && "$branch" != *.lock && "$branch" != *//* ]] ||
    die "not a plain branch name: '$branch'"
  [ "$branch" != main ] || die "refusing main: the lock goes to a feature branch, through a pull request"
  [[ "$branch" != auto/* ]] || die "refusing $branch: auto/ branches belong to the workflows that rebuild and force-push them"
  image_name "$image"
  [ -f "$dir/images/$image/rpms.in.yaml" ] || die "images/$image has no rpms.in.yaml on $branch: nothing to lock"
  echo "rpm-lock-guard: images/$image on $branch" >&2
  ;;
changes)
  [ "$#" -eq 3 ] || usage
  image=$2 dir=$3
  image_name "$image"
  lock="images/$image/rpms.lock.yaml"
  [ -s "$dir/$lock" ] || die "no lockfile: $lock is missing or empty"
  status=$(git -C "$dir" status --porcelain --untracked-files=all)
  others=$(printf '%s\n' "$status" | sed -n 's/^...//p' | grep -vxF "$lock" || true)
  [ -z "$others" ] || die "files other than $lock changed: $(printf '%s' "$others" | paste -sd' ' -)"
  if [ -n "$status" ]; then
    echo "changed=true"
  else
    echo "rpm-lock-guard: $lock is unchanged" >&2
    echo "changed=false"
  fi
  ;;
*) usage ;;
esac
