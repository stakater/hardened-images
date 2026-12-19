#!/usr/bin/env bash
# Point an image's Containerfile at the current digest of its UBI base:
#   scripts/bump-base.sh images/<name>
# Prints changed=true or changed=false. This is the fix for a vulnerability in
# a UBI package: Red Hat ships the fixed package in a newer base image
# (ADR-003 §5, ADR-004).
#
# An image with UBI packages of its own (rpms.lock.yaml) is relocked against
# the base, whether or not the base moved: a fixed RPM is published before a
# base that carries it, and a lock resolved against an old base fails
# check-image rule 27 (ADR-003 decision 15). changed=true if either changed.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

DIR=${1:?usage: bump-base.sh images/<name>}
CF="${DIR%/}/Containerfile"
arg() { sed -n "s/^ARG $1=//p" "$CF" | head -n1; }
registry=$(arg BASE_REGISTRY)
image=$(arg BASE_IMAGE)
current=$(arg BASE_TAG)
tag=${current%%@*}
[ -n "$registry" ] && [ -n "$image" ] && [ -n "$tag" ] || {
  echo "bump-base: $CF does not declare BASE_REGISTRY, BASE_IMAGE and BASE_TAG" >&2
  exit 1
}

digest=$(crane digest "$registry/$image:$tag" | tr -d '[:space:]')
[[ "$digest" =~ ^sha256:[a-f0-9]{64}$ ]] || {
  echo "bump-base: the registry did not return a digest for $registry/$image:$tag (got '$digest')" >&2
  exit 1
}

changed=false
if [ "$current" != "$tag@$digest" ]; then
  sed -i.bak "s|^ARG BASE_TAG=.*|ARG BASE_TAG=$tag@$digest|" "$CF" && rm -f "$CF.bak"
  changed=true
  echo "bump-base: $registry/$image ${current#*@} -> $digest" >&2
fi

LOCK="${DIR%/}/rpms.lock.yaml"
if [ -f "$LOCK" ]; then
  before=$(cat "$LOCK")
  "$(dirname "$0")/rpm-lock.sh" "$DIR" || {
    echo "bump-base: could not relock the image's RPMs (scripts/rpm-lock.sh $DIR)" >&2
    exit 1
  }
  [ "$before" = "$(cat "$LOCK")" ] || changed=true
fi
echo "changed=$changed"
