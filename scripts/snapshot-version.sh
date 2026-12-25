#!/usr/bin/env bash
# The snapshot name of an upstream commit that no release tag names (ADR-002
# rev 25, story R.2):
#   scripts/snapshot-version.sh [--seq|--parts] <git directory> <commit>
# prints v<base>_git<YYYYMMDD>.<hash>; with --seq, v<base>_git<YYYYMMDD>_<n>.<hash>;
# with --parts, "<base> <YYYYMMDD> <n> <hash>". Each part is derived from the
# commit, never chosen, and each copies a distribution's practice
# (docs/planning/r2-readable-versions-and-changes.md, "Prior art 1"):
#   <base>  the newest release tag (v?N(.N)*, no pre-release) that is an
#           ancestor of the commit, without its v (Go, Nixpkgs); 0.0.0 when none
#           is (Go, Chainguard): a bare 0 would sort after a later 0.1.0.
#   <date>  the commit's committer date in UTC (Go's pseudo-versions).
#   <n>     the number of that UTC day's commits among the commit's ancestors,
#           itself included (Debian's sequence number for a second snapshot of
#           one day). It grows as a pin moves forward on one day. It follows
#           "_", not Debian's ".", so that it sorts after the day's first pin,
#           whatever that pin's hash.
#   <hash>  the first 7 characters of the commit (Debian, Fedora).
# "_git" is Alpine's post-release suffix, valid in an OCI tag. The name sorts
# after its base release and before the next one with sort -V (GNU and Apple).
# The repository needs the commit's whole history and upstream's tags; a
# shallow clone fails, because it cannot show the ancestors.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

usage="usage: snapshot-version.sh [--seq|--parts] <git directory> <commit>"
mode=name
case "${1:-}" in
  --seq | --parts) mode=${1#--} && shift ;;
esac
SRC=${1:?$usage}
COMMIT=${2:?$usage}

die() {
  echo "snapshot-version: $*" >&2
  exit 1
}

[ "$(git -C "$SRC" rev-parse --is-shallow-repository 2>/dev/null)" = false ] ||
  die "$SRC is not a full clone (shallow, or not a repository): the commit's ancestors and tags cannot be read. Fetch the whole history and the tags first"
full=$(git -C "$SRC" rev-parse --verify -q "$COMMIT^{commit}") || die "no commit $COMMIT in $SRC"

base=$(git -C "$SRC" for-each-ref --merged "$full" --format='%(refname:lstrip=2)' refs/tags |
  { grep -E '^v?[0-9]+(\.[0-9]+)*$' || true; } | sed 's/^v//' | sort -V | tail -n 1)
base=${base:-0.0.0}
day=$(TZ=UTC git -C "$SRC" log -1 --date=format-local:%Y%m%d --format=%cd "$full")
n=$(TZ=UTC git -C "$SRC" log --date=format-local:%Y%m%d --format=%cd "$full" | grep -c "^$day\$")
hash=${full:0:7}

case "$mode" in
  name) echo "v${base}_git${day}.${hash}" ;;
  seq) echo "v${base}_git${day}_${n}.${hash}" ;;
  parts) echo "$base $day $n $hash" ;;
esac
