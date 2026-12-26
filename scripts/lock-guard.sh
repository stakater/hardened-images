#!/usr/bin/env bash
# The guards of the lock workflows, which write an image's lock on a GitHub
# runner and push it to a branch: rpm-lock.yaml (rpms.lock.yaml, story U.2,
# SA-10521) and pip-lock.yaml (pip/requirements.txt and
# pip/requirements-build.txt, story Y.1, SA-10623). <kind> is rpm or pip.
#
#   scripts/lock-guard.sh <kind> inputs <image> <branch> <ref> <checkout>
#     fails unless the workflow was dispatched from main (<ref> is
#     refs/heads/main: only main's reviewed scripts run with its write token),
#     <branch> is a plain branch name that is neither main nor auto/* (the
#     re-scan's and the approved list's, which their workflows rebuild and
#     force-push), and the image has the input of its lock in <checkout>:
#     rpm, images/<image>/rpms.in.yaml; pip, build.python in
#     images/<image>/image.yaml.
#
#   scripts/lock-guard.sh <kind> changes <image> <checkout>
#     after the lock script: fails if a lock file is missing or empty, or if
#     anything else in <checkout> changed (tracked or not); prints
#     changed=true when a lock file is new or modified, changed=false when
#     nothing changed.
#
# It pushes nothing and needs no token.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

die() {
  echo "lock-guard: $*" >&2
  exit 1
}
usage() { die "usage: lock-guard.sh rpm|pip inputs <image> <branch> <ref> <checkout> | rpm|pip changes <image> <checkout>"; }

image_name() { # <image>
  [[ "$1" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || die "not an image name: '$1' (the directory under images/)"
}
locks() { # <image>: the files the lock script writes, one per line
  case "$kind" in
    rpm) echo "images/$1/rpms.lock.yaml" ;;
    pip) printf 'images/%s/pip/requirements.txt\nimages/%s/pip/requirements-build.txt\n' "$1" "$1" ;;
  esac
}

kind=${1:-}
case "$kind" in rpm | pip) shift ;; *) usage ;; esac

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
  case "$kind" in
    rpm) [ -f "$dir/images/$image/rpms.in.yaml" ] || die "images/$image has no rpms.in.yaml on $branch: nothing to lock" ;;
    pip) grep -qE '^  python:' "$dir/images/$image/image.yaml" 2>/dev/null ||
      die "images/$image has no build.python in image.yaml on $branch: nothing to lock" ;;
  esac
  echo "lock-guard: $kind lock of images/$image on $branch" >&2
  ;;
changes)
  [ "$#" -eq 3 ] || usage
  image=$2 dir=$3
  image_name "$image"
  want=$(locks "$image")
  while IFS= read -r lock; do
    [ -s "$dir/$lock" ] || die "no lockfile: $lock is missing or empty"
  done <<<"$want"
  status=$(git -C "$dir" status --porcelain --untracked-files=all)
  others=$(printf '%s\n' "$status" | sed -n 's/^...//p' | grep -vxF "$want" || true)
  [ -z "$others" ] || die "files other than $(printf '%s' "$want" | paste -sd' ' -) changed: $(printf '%s' "$others" | paste -sd' ' -)"
  if [ -n "$status" ]; then
    echo "changed=true"
  else
    echo "lock-guard: $(printf '%s' "$want" | paste -sd' ' -) unchanged" >&2
    echo "changed=false"
  fi
  ;;
*) usage ;;
esac
