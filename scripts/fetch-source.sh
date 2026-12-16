#!/usr/bin/env bash
# Fetch an image's upstream source at its pinned commit (ADR-003 §1, §6):
#   scripts/fetch-source.sh images/<name> <output-dir>
#
# 1. Fetches upstream.commit, and only that commit.
# 2. Fails unless the tag upstream.version points at that commit. A tag that
#    was moved or re-pointed after we pinned it stops the build. An upstream
#    with no release has a Go pseudo-version instead (ADR-002 rev 16): its
#    time must be the commit's, and the commit on the default branch.
# 3. Fetches each of build.extraSources the same way, into its path inside the
#    main source (ADR-003 decision 10). An entry with submoduleOf is a git
#    submodule of an earlier one (or of ".", the main source): it must be
#    pinned at the commit that parent records for its path (story L.2).
# 4. Applies images/<name>/patches/*.patch, which may touch dependency
#    manifests and lockfiles only.
# 5. Removes upstream's vendor/ directory when image.yaml sets
#    build.dropVendor (ADR-003 §7).
# .git is left in place: Hermeto refuses a source directory that is not a git
# repository. scripts/prefetch.sh removes it once the prefetch is done.
set -euo pipefail

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

DIR=${1:?usage: fetch-source.sh images/<name> <output-dir>}
OUT=${2:?usage: fetch-source.sh images/<name> <output-dir>}
DIR=${DIR%/}
YAML="$DIR/image.yaml"

die() {
  echo "fetch-source: $*" >&2
  exit 1
}

[ -f "$YAML" ] || die "missing $YAML"
if [ -e "$OUT" ] && [ -n "$(ls -A "$OUT" 2>/dev/null)" ]; then
  die "output directory $OUT is not empty"
fi

JSON=$("$ENGINE" run --rm -i "$YQ_IMAGE" -o=json '.' <"$YAML") || die "could not read $YAML (is $ENGINE running?)"
get() { printf '%s' "$JSON" | jq -r "$1 // \"\""; }
REPO=$(get .upstream.repo)
VERSION=$(get .upstream.version)
COMMIT=$(get .upstream.commit)
# upstream.tag, when upstream's tag is not its version (PostgreSQL tags 18.7
# as REL_18_7; story D.2): the tag checked below. Otherwise the version is.
TAG=$(get .upstream.tag)
TAG=${TAG:-$VERSION}
[ -n "$REPO" ] && [ -n "$VERSION" ] && [ -n "$COMMIT" ] || die "$YAML must set upstream.repo, upstream.version and upstream.commit"

# An upstream with no release (ADR-002 rev 16) has a Go pseudo-version,
# v0.0.0-<commit time, UTC>-<first 12 of the commit>, and no tag to check. It
# is checked as the go command checks one: below, the time must be the
# commit's and the commit must be on the default branch.
# Or upstream's own build version (rev 18), v<major>.<minor>.<commits since the
# root>-g<short commit>, as upstream's Makefile computes it: the hash must be the
# commit's and the count, checked below on the full history, must match.
# Or the version of what upstream packages (rev 20), v<appVersion>-g<short
# commit>, when upstream.versionFrom names the Chart.yaml that says it: the hash
# must be the commit's and the appVersion, read below at that commit, must match.
VERSION_FROM=$(get .upstream.versionFrom)
pseudo_time=""
build_count=""
untagged=""
app_version=""
if [ -n "$VERSION_FROM" ]; then
  [[ "$VERSION_FROM" =~ ^([A-Za-z0-9_][A-Za-z0-9._-]*/)*Chart\.yaml$ ]] ||
    die "upstream.versionFrom must be the path of a Chart.yaml inside the source, got '$VERSION_FROM'"
  [[ "$VERSION" =~ ^v([0-9]+(\.[0-9]+)+)-g([0-9a-f]{7,12})$ ]] ||
    die "upstream.version with versionFrom must be v<appVersion>-g<short commit>, got '$VERSION'"
  app_version=${BASH_REMATCH[1]}
  untagged=1
  [ "${BASH_REMATCH[3]}" = "${COMMIT:0:${#BASH_REMATCH[3]}}" ] ||
    die "version $VERSION names commit ${BASH_REMATCH[3]}, not the pinned commit $COMMIT. Do not build."
elif [[ "$VERSION" =~ ^v0\.0\.0-([0-9]{14})-([0-9a-f]{12})$ ]]; then
  pseudo_time=${BASH_REMATCH[1]}
  untagged=1
  [ "${BASH_REMATCH[2]}" = "${COMMIT:0:12}" ] ||
    die "pseudo-version $VERSION names commit ${BASH_REMATCH[2]}, not the pinned commit $COMMIT. Do not build."
elif [[ "$VERSION" =~ ^v[0-9]+\.[0-9]+\.([0-9]+)-g([0-9a-f]{7,12})$ ]]; then
  build_count=${BASH_REMATCH[1]}
  untagged=1
  [ "${BASH_REMATCH[2]}" = "${COMMIT:0:${#BASH_REMATCH[2]}}" ] ||
    die "build version $VERSION names commit ${BASH_REMATCH[2]}, not the pinned commit $COMMIT. Do not build."
else
  # The tag must point at the pinned commit. Annotated tags are dereferenced
  # (the ^{} line); lightweight tags point at the commit directly.
  refs=$(git ls-remote "$REPO" "refs/tags/$TAG" "refs/tags/$TAG^{}") || die "could not list tags of $REPO"
  tag_commit=$(printf '%s\n' "$refs" | awk '$2 ~ /\^\{\}$/ { print $1 }')
  [ -n "$tag_commit" ] || tag_commit=$(printf '%s\n' "$refs" | awk 'NF { print $1 }' | head -n1)
  [ -n "$tag_commit" ] || die "tag $TAG not found in $REPO"
  [ "$tag_commit" = "$COMMIT" ] ||
    die "tag $TAG points at $tag_commit, not the pinned commit $COMMIT. The tag moved, or image.yaml is wrong. Do not build."
fi

mkdir -p "$OUT"
git -C "$OUT" init -q
# No background gc or maintenance after a fetch: it rewrites .git/shallow
# while the next fetch reads it ("shallow file has changed since we read it",
# the --unshallow of a build version, SA-10372). A throwaway checkout needs neither.
git -C "$OUT" config gc.auto 0
git -C "$OUT" config maintenance.auto false
git -C "$OUT" remote add origin "$REPO"
git -C "$OUT" fetch -q --depth 1 origin "$COMMIT" || die "could not fetch commit $COMMIT from $REPO"
git -C "$OUT" -c advice.detachedHead=false checkout -q FETCH_HEAD
head=$(git -C "$OUT" rev-parse HEAD)
[ "$head" = "$COMMIT" ] || die "checked out $head, expected $COMMIT"

if [ -n "$untagged" ]; then
  if [ -n "$app_version" ]; then
    [ -f "$OUT/$VERSION_FROM" ] && [ ! -L "$OUT/$VERSION_FROM" ] || die "the source has no file $VERSION_FROM (upstream.versionFrom)"
    # As text: YAML reads an unquoted 6.10 as the number 6.1.
    found=$(sed -nE "s/^appVersion:[[:space:]]*[\"']?v?([^\"'[:space:]#]+).*/\1/p" "$OUT/$VERSION_FROM")
    [ "$found" = "$app_version" ] ||
      die "version $VERSION: the appVersion in $VERSION_FROM is '$found', not $app_version. Do not build."
  fi
  if [ -n "$pseudo_time" ]; then
    commit_time=$(TZ=UTC git -C "$OUT" log -1 --date=format-local:%Y%m%d%H%M%S --format=%cd "$COMMIT")
    [ "$commit_time" = "$pseudo_time" ] ||
      die "pseudo-version $VERSION: the timestamp $pseudo_time is not the commit's time, $commit_time (UTC). Do not build."
  fi
  # GitHub serves a fork's or a pull request's commit from the upstream's
  # address too, so a commit is only upstream's if its default branch has it.
  # The fetch brings the branch's history down to the commit (all of it, if
  # the commit is not there).
  git -C "$OUT" fetch -q origin HEAD || die "could not fetch the default branch of $REPO"
  git -C "$OUT" merge-base --is-ancestor "$COMMIT" FETCH_HEAD ||
    die "commit $COMMIT is not on the default branch of $REPO. An untagged upstream is pinned at a commit of its default branch. Do not build."
  if [ -n "$build_count" ]; then
    # Upstream's formula: commits from the root (excluded) to the commit.
    [ ! -f "$OUT/.git/shallow" ] || git -C "$OUT" fetch -q --unshallow origin || die "could not fetch the full history of $REPO"
    roots=$(git -C "$OUT" rev-list --parents "$COMMIT" | grep -E '^[0-9a-f]{40}$')
    # shellcheck disable=SC2086 # roots is a list of commits
    count=$(git -C "$OUT" rev-list --count $roots..$COMMIT)
    [ "$count" = "$build_count" ] ||
      die "build version $VERSION: the commit count $build_count is not the commit's, $count. Do not build."
  fi
fi

# More pinned sources (ADR-003 decision 10): a part of the image that upstream
# ships as a binary, built here from its own repository. Each is fetched at
# exactly its commit into a path inside the main source. With a tag, the tag
# must point at the commit; without one, the entry must say why (untagged).
# Git submodules (story L.2): a source's gitlinks, recorded before its .git is
# removed, as "<source path> <gitlink path> <commit>" lines. An entry with
# submoduleOf lands on the empty directory its parent's checkout left there,
# and must be pinned at the commit the parent records.
GITLINKS=$(mktemp)
trap 'rm -f "$GITLINKS"' EXIT
gitlinks() { # <source path, or "."> <directory>
  git -C "$2" ls-tree -r HEAD | awk -v src="$1" -v pre="${1#.}" -F '\t' '
    { split($1, f, " ") } f[2] == "commit" { print src, (pre == "" ? "" : pre "/") $2, f[3] }' >>"$GITLINKS"
}
gitlinks . "$OUT"
fetched=" . "
extras=$(printf '%s' "$JSON" | jq -c '(.build.extraSources // [])[]')
while IFS= read -r extra; do
  [ -n "$extra" ] || continue
  e() { printf '%s' "$extra" | jq -r "$1 // \"\""; }
  e_path=$(e .path)
  e_repo=$(e .repo)
  e_commit=$(e .commit)
  e_version=$(e .version)
  e_untagged=$(e .untagged)
  e_of=$(e .submoduleOf)
  [ -n "$e_path" ] && [ -n "$e_repo" ] && [ -n "$e_commit" ] || die "every build.extraSources entry needs path, repo and commit"
  case "/$e_path/" in
    //* | */../* | */./*) die "build.extraSources path '$e_path' must be a relative path inside the source directory" ;;
  esac
  if [ -n "$e_of" ]; then
    [[ "$fetched" == *" $e_of "* ]] ||
      die "build.extraSources entry '$e_path': submoduleOf '$e_of' is not '.' or an entry fetched before it (a parent comes before its submodules)"
    pinned=$(awk -v src="$e_of" -v path="$e_path" '$1 == src && $2 == path { print $3 }' "$GITLINKS")
    [ -n "$pinned" ] || die "build.extraSources entry '$e_path' is not a git submodule of '$e_of' at its pinned commit"
    [ "$pinned" = "$e_commit" ] ||
      die "submodule $e_path of $e_of is pinned at $pinned, image.yaml says $e_commit. Do not build."
    [ -d "$OUT/$e_path" ] && [ -z "$(ls -A "$OUT/$e_path")" ] ||
      die "build.extraSources entry '$e_path': the submodule's directory in '$e_of' is missing or not empty"
  else
    [ ! -e "$OUT/$e_path" ] || die "build.extraSources path '$e_path' already exists in the main source"
  fi
  if [ -n "$e_version" ]; then
    e_refs=$(git ls-remote "$e_repo" "refs/tags/$e_version" "refs/tags/$e_version^{}") || die "could not list tags of $e_repo"
    e_tag=$(printf '%s\n' "$e_refs" | awk '$2 ~ /\^\{\}$/ { print $1 }')
    [ -n "$e_tag" ] || e_tag=$(printf '%s\n' "$e_refs" | awk 'NF { print $1 }' | head -n1)
    [ -n "$e_tag" ] || die "tag $e_version not found in $e_repo"
    [ "$e_tag" = "$e_commit" ] ||
      die "tag $e_version of $e_repo points at $e_tag, not the pinned commit $e_commit. The tag moved, or image.yaml is wrong. Do not build."
  else
    [ -n "$e_untagged" ] ||
      die "build.extraSources entry for $e_repo has no version (a tag). If there is no tag, set untagged to the reason and what identifies the commit."
  fi
  mkdir -p "$OUT/$e_path"
  git -C "$OUT/$e_path" init -q
  git -C "$OUT/$e_path" remote add origin "$e_repo"
  git -C "$OUT/$e_path" fetch -q --depth 1 origin "$e_commit" || die "could not fetch commit $e_commit from $e_repo"
  git -C "$OUT/$e_path" -c advice.detachedHead=false checkout -q FETCH_HEAD
  e_head=$(git -C "$OUT/$e_path" rev-parse HEAD)
  [ "$e_head" = "$e_commit" ] || die "checked out $e_head of $e_repo, expected $e_commit"
  gitlinks "$e_path" "$OUT/$e_path"
  fetched="$fetched$e_path "
  # Plain files from here on: patches are applied from the main source's
  # root, and the build context must not carry git history.
  rm -rf "$OUT/$e_path/.git"
  echo "fetch-source: $e_repo ${e_version:-untagged} @ $e_commit -> $OUT/$e_path" >&2
done <<EOF2
$extras
EOF2

# Patches: dependency manifests and lockfiles only (ADR-003 §6).
allowed() {
  case "$(basename "$1")" in
    go.mod | go.sum | go.work | go.work.sum | requirements*.txt | package.json | package-lock.json | Cargo.lock) return 0 ;;
    *) return 1 ;;
  esac
}
# SKIP_PATCHES=1 gives upstream's pristine source: scripts/fix-go-deps.sh
# regenerates the dependency patch from it.
shopt -s nullglob
patches=("$DIR"/patches/*.patch)
[ -z "${SKIP_PATCHES:-}" ] || patches=()
for patch in ${patches[@]+"${patches[@]}"}; do
  files=$(git -C "$OUT" apply --numstat "$(cd "$(dirname "$patch")" && pwd)/$(basename "$patch")" | cut -f3) ||
    die "patch $patch does not apply to $VERSION"
  while IFS= read -r f; do
    [ -z "$f" ] && continue
    allowed "$f" || die "patch $patch touches $f. Patches may change dependency manifests and lockfiles only (ADR-003 §6)."
  done <<<"$files"
  git -C "$OUT" apply "$(cd "$(dirname "$patch")" && pwd)/$(basename "$patch")" || die "patch $patch does not apply to $VERSION"
  echo "fetch-source: applied $(basename "$patch")" >&2
done

# An upstream that vendors its dependencies (ADR-003 §7): drop the copy, so the
# prefetch fetches them and verifies them against go.sum, as for every other
# image. A declaration with nothing to drop is stale, and fails.
drop_vendor=$(printf '%s' "$JSON" | jq -r '.build.dropVendor // false')
if [ "$drop_vendor" = "true" ]; then
  [ -f "$OUT/vendor/modules.txt" ] ||
    die "$YAML sets build.dropVendor, but $VERSION has no vendor/modules.txt. Remove the setting."
  rm -rf "$OUT/vendor"
  echo "fetch-source: dropped upstream's vendor/ (build.dropVendor)" >&2
fi

echo "fetch-source: $REPO $VERSION @ $COMMIT -> $OUT" >&2
