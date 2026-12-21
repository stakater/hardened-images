#!/usr/bin/env bash
# Newest published release tag of an upstream version:
#   <list of tags> | scripts/latest-release.sh <upstream-version>
# Prints <version>-<highest release>, or nothing if none is published.
# The counterpart of next-release.sh.
#
#   <list of tags> | scripts/latest-release.sh --any
# The newest release of any version (versions in version order, then the
# release number): what an upgrade test starts from (T.2 step 2).
#
#   <list of tags> | scripts/latest-release.sh --newest-first
# Every release tag (<anything>-<number>, not a sha256- signature tag), newest
# first: the catalogue site's order. A snapshot name (ADR-002 rev 25,
# v1.4.0_git20261215.1a27121) sorts after its base release, by UTC date and
# same-day count, and before the next release; tests/run.sh holds the order.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

VERSION=${1:?usage: latest-release.sh <upstream-version>|--any|--newest-first < tags}
if [ "$VERSION" = --newest-first ]; then
  { grep -E -- '-[0-9]+$' || true; } | { grep -v '^sha256-' || true; } | sort -Vr
  exit 0
fi
if [ "$VERSION" = --any ]; then
  # <version>-<release>, the version starting with a digit or v+digit.
  grep -E '^v?[0-9][0-9A-Za-z.+_-]*-[0-9]+$' |
    sed -E 's/^(.*)-([0-9]+)$/\1\t\2/' |
    sort -t "$(printf '\t')" -k1,1V -k2,2n |
    tail -n 1 | tr '\t' '-' || true
  exit 0
fi
max=0
while IFS= read -r tag; do
  [ "${tag#"$VERSION"-}" != "$tag" ] || continue
  n=${tag#"$VERSION"-}
  [[ "$n" =~ ^[0-9]+$ ]] || continue
  n=$((10#$n))
  [ "$n" -gt "$max" ] && max=$n
done
[ "$max" -eq 0 ] || echo "$VERSION-$max"
