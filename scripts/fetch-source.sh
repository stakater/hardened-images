#!/usr/bin/env bash
# Fetch an image's upstream source at its pinned commit (ADR-003 §1, §6):
#   scripts/fetch-source.sh images/<name> <output-dir>
#
# 1. Fetches upstream.commit, and only that commit.
# 2. Fails unless the tag upstream.version points at that commit. A tag that
#    was moved or re-pointed after we pinned it stops the build. An upstream
#    with no release has a snapshot name instead (ADR-002 rev 25,
#    v<base>_git<UTC date>.<hash>; or, until it moves, a Go pseudo-version, rev
#    16): its parts must be the commit's, and the commit on the default branch.
# 3. Fetches each of build.extraSources the same way, into its path inside the
#    main source (ADR-003 decision 10). An entry with submoduleOf is a git
#    submodule of an earlier one (or of ".", the main source): it must be
#    pinned at the commit that parent records for its path (story L.2).
# 4. Applies images/<name>/patches/*.patch, which may touch dependency
#    manifests and lockfiles only; in a pom.xml, only what ADR-003 decision
#    18 allows (pom_check); or, for a kind: script deviation, exactly the
#    non-compiled files it names (story B.1, script_check).
# 5. Removes upstream's vendor/ directory when image.yaml sets
#    build.dropVendor (ADR-003 §7).
# .git is left in place: Hermeto refuses a source directory that is not a git
# repository. scripts/prefetch.sh moves it out of the source once the prefetch
# is done (to src.git, for a Go build that stamps its version; story V.4).
#
# Every call to an upstream server (git ls-remote, git fetch) goes through
# net_git, which asks again when the server did not answer: an HTTP 5xx, 408 or
# 429, a timeout, a refused or reset connection (SA-10395: Savannah's HTTP 500
# failed nfs-server-provisioner's builds, and answered minutes later). Any
# other error fails at once. A moved tag or a wrong commit is never retried:
# those are decided on what the server answered, after it answered.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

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

NET_ATTEMPTS=4
# How git (and curl under it) reports a server that did not answer.
NET_TRANSIENT='returned error: (408|429|5[0-9][0-9])|Could not resolve host|Failed to connect|Connection (timed out|reset|refused)|Operation timed out|Timeout was reached|early EOF|RPC failed|unexpected disconnect|remote end hung up unexpectedly|Empty reply from server|Recv failure|Send failure|SSL_ERROR|gnutls_handshake|TLS connect error|transfer closed'
# net_git <git arguments>: git, asked again with a growing pause
# (FETCH_RETRY_SECONDS, 20 by default) when the server did not answer. Its
# output is passed on only from the attempt that succeeded.
net_git() {
  local attempt=1 rc out err pause
  out=$(mktemp) err=$(mktemp)
  while :; do
    rc=0
    git "$@" >"$out" 2>"$err" || rc=$?
    cat "$err" >&2
    if [ "$rc" -eq 0 ]; then
      cat "$out"
      rm -f "$out" "$err"
      return 0
    fi
    if ! grep -Eq -- "$NET_TRANSIENT" "$err"; then
      echo "fetch-source: git $* failed (exit $rc), and not because the server did not answer: not retried" >&2
      rm -f "$out" "$err"
      return "$rc"
    fi
    if [ "$attempt" -ge "$NET_ATTEMPTS" ]; then
      echo "fetch-source: git $* failed after $NET_ATTEMPTS attempts: the server did not answer. Nothing is wrong with the pin: re-run the job." >&2
      rm -f "$out" "$err"
      return "$rc"
    fi
    pause=$((attempt * ${FETCH_RETRY_SECONDS:-20}))
    echo "fetch-source: attempt $attempt of $NET_ATTEMPTS got no answer from the server; retrying in ${pause}s" >&2
    sleep "$pause"
    attempt=$((attempt + 1))
  done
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
# Or (rev 25, story R.2, the form every untagged pin moves to) a snapshot name,
# v<base>_git<YYYYMMDD>[_<n>].<first 7 of the commit>: below, the base must be
# the newest release tag that is an ancestor of the commit (0.0.0 when none is),
# the date the commit's committer date in UTC, and n, when given, the number of
# that day's commits among its ancestors (scripts/snapshot-version.sh).
VERSION_FROM=$(get .upstream.versionFrom)
pseudo_time=""
snap_date=""
snap_base=""
snap_seq=""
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
elif [[ "$VERSION" =~ ^v([0-9]+(\.[0-9]+)*)_git([0-9]{8})(_([0-9]+))?\.([0-9a-f]{7})$ ]]; then
  snap_base=${BASH_REMATCH[1]}
  snap_date=${BASH_REMATCH[3]}
  snap_seq=${BASH_REMATCH[5]}
  untagged=1
  [ "${BASH_REMATCH[6]}" = "${COMMIT:0:7}" ] ||
    die "snapshot $VERSION names commit ${BASH_REMATCH[6]}, not the pinned commit $COMMIT. Do not build."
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
  refs=$(net_git ls-remote "$REPO" "refs/tags/$TAG" "refs/tags/$TAG^{}") || die "could not list tags of $REPO"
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
net_git -C "$OUT" fetch -q --depth 1 origin "$COMMIT" || die "could not fetch commit $COMMIT from $REPO"
git -C "$OUT" -c advice.detachedHead=false checkout -q FETCH_HEAD
head=$(git -C "$OUT" rev-parse HEAD)
[ "$head" = "$COMMIT" ] || die "checked out $head, expected $COMMIT"
# The release tag, checked above to point at the commit, for prefetch.sh: it
# tags the checkout with it once Hermeto is done, so that go build stamps the
# release as the main module's version (story V.4, SA-10720).
[ -n "$untagged" ] || printf '%s\n' "$TAG" >"$OUT/.git/stakater-release-tag"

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
  net_git -C "$OUT" fetch -q origin HEAD || die "could not fetch the default branch of $REPO"
  git -C "$OUT" merge-base --is-ancestor "$COMMIT" FETCH_HEAD ||
    die "commit $COMMIT is not on the default branch of $REPO. An untagged upstream is pinned at a commit of its default branch. Do not build."
  if [ -n "$snap_date" ]; then
    # The ancestors and the tags, to find the base. The tags are removed
    # again, so that the prefetch sees the source as it did before.
    [ ! -f "$OUT/.git/shallow" ] || net_git -C "$OUT" fetch -q --unshallow origin || die "could not fetch the full history of $REPO"
    net_git -C "$OUT" fetch -q origin '+refs/tags/*:refs/tags/*' || die "could not fetch the tags of $REPO"
    parts=$("$(dirname "$0")/snapshot-version.sh" --parts "$OUT" "$COMMIT") || die "could not derive the snapshot name of $COMMIT"
    git -C "$OUT" for-each-ref --format='delete %(refname)' refs/tags | git -C "$OUT" update-ref --stdin
    read -r want_base want_date want_seq _ <<<"$parts"
    [ "$snap_date" = "$want_date" ] ||
      die "snapshot $VERSION: the date $snap_date is not the commit's committer date in UTC, $want_date. Do not build."
    [ "$snap_base" = "$want_base" ] ||
      die "snapshot $VERSION: the base $snap_base is not the newest release tag that is an ancestor of the commit, $want_base (0.0.0 when none is). Do not build."
    [ -z "$snap_seq" ] || [ "$snap_seq" = "$want_seq" ] ||
      die "snapshot $VERSION: _$snap_seq is not the number of commits of the commit's UTC day among its ancestors, _$want_seq. Do not build."
  fi
  if [ -n "$build_count" ]; then
    # Upstream's formula: commits from the root (excluded) to the commit.
    [ ! -f "$OUT/.git/shallow" ] || net_git -C "$OUT" fetch -q --unshallow origin || die "could not fetch the full history of $REPO"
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
    e_refs=$(net_git ls-remote "$e_repo" "refs/tags/$e_version" "refs/tags/$e_version^{}") || die "could not list tags of $e_repo"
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
  net_git -C "$OUT/$e_path" fetch -q --depth 1 origin "$e_commit" || die "could not fetch commit $e_commit from $e_repo"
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

# Patches: dependency manifests and lockfiles only (ADR-003 §6), unless the
# patch is a kind: script deviation (script_check, below).
allowed() {
  case "$(basename "$1")" in
    go.mod | go.sum | go.work | go.work.sum | requirements*.txt | package.json | package-lock.json | Cargo.lock) return 0 ;;
    lockfile.json) return 0 ;; # maven-lockfile's file: a Maven lockfile of our own (story L.3)
    artifacts.lock.yaml) return 0 ;; # Hermeto's generic lock: only downloads image.yaml lists (rule 33)
    pom.xml) return 0 ;;       # what may change in it is checked by pom_check
    *) return 1 ;;
  esac
}

# A pom.xml change (ADR-003 decision 18) is one of three things, and nothing
# else: a <version> value or *.version property changed (SA-10100); the
# Quarkus platform BOM import moved from io.quarkus.platform to Red Hat's
# com.redhat.quarkus.platform; a managed dependency (groupId, artifactId,
# literal version, type) added. The last two only in the root pom.xml, only
# for a kind: alignment deviation, and only as Red Hat's published POM
# (alignedTo) has them: the same managed dependency, and the same
# quarkus.version. scripts/maven-align.sh writes such a patch.
RH_MAVEN_REPO=${RH_MAVEN_REPO:-https://maven.repository.redhat.com/ga}
POM_CHECK_AWK=$(
  cat <<'AWK'
# usage: awk -v FILE=<path> -f pomdiff.awk <before pom.xml> <after pom.xml>
# Prints BAD, SWAP, ADD <file> <g:a:v>, QV <quarkus.version> lines.
function tagof(l, t) { t = l; sub(/^[ \t]*</, "", t); sub(/>.*$/, "", t); return t }
function closeof(l, t) { t = l; sub(/^[^<]*<[^>]*>[^<]*<\//, "", t); sub(/>.*$/, "", t); return t }
function valof(l) { sub(/^[^>]*>/, "", l); sub(/<.*$/, "", l); return l }
function blank(l) { sub(/>[^<]*</, "><", l); return l }
function simple(l) { return l ~ /^[ \t]*<[A-Za-z0-9_.-]+>[^<]*<\/[A-Za-z0-9_.-]+>[ \t]*(<!--.*-->)?[ \t]*$/ && tagof(l) == closeof(l) }
function isver(l, t) { t = tagof(l); return simple(l) && (t == "version" || t ~ /\.version$/) }
function bad(m) { print "BAD " FILE ": " m; nbad++ }
FNR == 1 { f++; dm = 0; inb = 0 }
/<dependencyManagement>/ { dm = 1 }
/<\/dependencyManagement>/ { dm = 0 }
f == 1 {
  nb++; B[nb] = $0
  if (dm && /<dependency>/) { g = a = "" }
  if (dm && simple($0) && tagof($0) == "groupId" && g == "") g = valof($0)
  if (dm && simple($0) && tagof($0) == "artifactId" && a == "") a = valof($0)
  if (dm && /<\/dependency>/) managed[g ":" a] = 1
  next
}
# The patched file: a managed dependency that is new is held apart, the
# rest is kept to compare line by line.
dm && /^[ \t]*<dependency>[ \t]*$/ { inb = 1; nbl = 0; bl[++nbl] = $0; g = a = v = ""; shape = 1; next }
inb {
  bl[++nbl] = $0
  if (/^[ \t]*<\/dependency>[ \t]*$/) {
    inb = 0
    # The Quarkus BOM moved to Red Hat's groupId is the same entry, compared below.
    if (!((g ":" a) in managed) && !(g ":" a == "com.redhat.quarkus.platform:quarkus-bom" && ("io.quarkus.platform:quarkus-bom" in managed))) {
      if (!shape || g == "" || a == "" || v == "" || v ~ /\$/) bad("added managed dependency " g ":" a " is not groupId, artifactId, a literal version and a type")
      else print "ADD " FILE " " g ":" a ":" v
      next
    }
    for (i = 1; i <= nbl; i++) K[++nk] = bl[i]
    next
  }
  if (simple($0) && tagof($0) == "groupId" && g == "") g = valof($0)
  else if (simple($0) && tagof($0) == "artifactId" && a == "") a = valof($0)
  else if (simple($0) && tagof($0) == "version" && v == "") v = valof($0)
  else if (!(simple($0) && tagof($0) == "type")) shape = 0
  next
}
{ K[++nk] = $0 }
END {
  if (inb) for (i = 1; i <= nbl; i++) K[++nk] = bl[i]
  if (nk != nb) { bad("lines added or removed other than whole managed dependencies (not a managed dependency)"); exit }
  for (i = 1; i <= nb; i++) {
    if (B[i] == K[i]) continue
    if (isver(B[i]) && isver(K[i]) && blank(B[i]) == blank(K[i])) { if (tagof(K[i]) == "quarkus.version") print "QV " valof(K[i]); continue }
    if (simple(B[i]) && simple(K[i]) && blank(B[i]) == blank(K[i]) && tagof(B[i]) == "groupId" && valof(B[i]) == "io.quarkus.platform" && valof(K[i]) == "com.redhat.quarkus.platform" && K[i + 1] ~ /<artifactId>quarkus-bom<\/artifactId>/) { print "SWAP " FILE; continue }
    bad("not a version-only change: " B[i] " -> " K[i])
  }
}
AWK
)
# The managed dependencies of a POM, as groupId:artifactId:version.
# shellcheck disable=SC2016 # an awk program: $0 is awk's
MANAGED_AWK='
/<dependencyManagement>/ { dm = 1 } /<\/dependencyManagement>/ { dm = 0 }
dm && /<dependency>/ { g = a = v = "" }
dm && /<groupId>/ { g = $0; gsub(/.*<groupId>|<\/groupId>.*/, "", g) }
dm && /<artifactId>/ { a = $0; gsub(/.*<artifactId>|<\/artifactId>.*/, "", a) }
dm && /<version>/ { v = $0; gsub(/.*<version>|<\/version>.*/, "", v) }
dm && /<\/dependency>/ { print g ":" a ":" v }'
# pom_check <patch> <dir of the files before it>: run after the patch applied.
pom_check() {
  local patch=$1 before=$2 out="" f bad rel dev aligned g a v rhpom managed gav qv rhqv
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    [ -f "$before/$f" ] || { out="$out
BAD $f: a new pom.xml"; continue; }
    [ -f "$OUT/$f" ] || { out="$out
BAD $f: a removed pom.xml"; continue; }
    out="$out
$(awk -v FILE="$f" "$POM_CHECK_AWK" "$before/$f" "$OUT/$f")"
  done <<<"$(cd "$before" && find . -name pom.xml | sed 's|^\./||'; printf '%s\n' "$new_poms")"
  bad=$(printf '%s\n' "$out" | sed -n 's/^BAD //p' | head -n 3)
  [ -z "$bad" ] || die "patch $patch: $bad. A pom.xml patch may change only <version> values and *.version properties (SA-10100), or align to Red Hat's builds as a kind: alignment deviation (ADR-003 decision 18)."
  printf '%s\n' "$out" | grep -qE '^(SWAP|ADD) ' || return 0
  rel="patches/$(basename "$patch")"
  dev=$(printf '%s' "$JSON" | jq -c --arg p "$rel" '[(.deviations // [])[] | select(.patch == $p)][0] // {}')
  aligned=$(jq -r 'if .kind == "alignment" then .alignedTo // "" else "" end' <<<"$dev")
  [[ "$aligned" =~ ^[^:]+:[^:]+:[^:]*redhat-[^:]*$ ]] ||
    die "patch $patch moves the Quarkus BOM or adds managed dependencies: only a kind: alignment deviation with alignedTo <groupId>:<artifactId>:<redhat version> may (ADR-003 decision 18)"
  ! printf '%s\n' "$out" | grep -E '^(SWAP|ADD) ' | grep -qvE '^(SWAP|ADD) pom\.xml( |$)' ||
    die "patch $patch: an alignment may move the Quarkus BOM or add managed dependencies in the root pom.xml only"
  IFS=: read -r g a v <<<"$aligned"
  rhpom=$(curl -fsS "$RH_MAVEN_REPO/${g//.//}/$a/$v/$a-$v.pom") || die "could not read Red Hat's $aligned from $RH_MAVEN_REPO"
  managed=$(printf '%s\n' "$rhpom" | awk "$MANAGED_AWK")
  while IFS= read -r gav; do
    [ -z "$gav" ] && continue
    printf '%s\n' "$managed" | grep -qxF "$gav" || die "patch $patch adds $gav, which Red Hat's $aligned does not manage"
  done <<<"$(printf '%s\n' "$out" | sed -n 's/^ADD [^ ]* //p')"
  if printf '%s\n' "$out" | grep -q '^SWAP '; then
    printf '%s\n' "$managed" | grep -q '^com\.redhat\.quarkus\.platform:quarkus-bom:' ||
      die "patch $patch moves the Quarkus BOM, but Red Hat's $aligned does not import com.redhat.quarkus.platform:quarkus-bom"
    qv=$(printf '%s\n' "$out" | sed -n 's/^QV //p' | head -n 1)
    rhqv=$(printf '%s\n' "$rhpom" | sed -n 's/.*<quarkus\.version>\([^<]*\)<\/quarkus\.version>.*/\1/p' | head -n 1)
    [ -n "$qv" ] && [ "$qv" = "$rhqv" ] ||
      die "patch $patch moves the Quarkus BOM, so it must set quarkus.version to Red Hat's '$rhqv' (it sets '$qv')"
  fi
}
# A kind: script deviation (story B.1, ADR-002 rev 26, ADR-003 rev 18 §6): a
# behaviour change to an upstream file that is not compiled, decided by the
# owner. Its patch must change exactly the files the deviation names, each one
# already in the source and none a compiled source, a build file or a
# dependency manifest (script_file_problem, lib.sh); it may not add, delete,
# rename or change the mode of a file. check-image.sh rule 41 checks the rest
# of the record (owner, date, offer upstream, DEP-3 header).
script_check() { # <patch> <patches/name> <files it touches>
  local patch=$1 rel=$2 touched named f why abs
  touched=$(printf '%s\n' "$3" | sed '/^$/d' | LC_ALL=C sort -u)
  named=$(printf '%s' "$JSON" | jq -r --arg p "$rel" '[(.deviations // [])[] | select(.patch == $p)][0].files // [] | .[]' | LC_ALL=C sort -u)
  [ -n "$named" ] || die "patch $patch: its kind: script deviation names no files"
  [ "$touched" = "$named" ] ||
    die "patch $patch touches [$(echo "$touched" | paste -sd, -)], but its kind: script deviation names [$(echo "$named" | paste -sd, -)]: they must be the same files (story B.1)"
  while IFS= read -r f; do
    why=$(script_file_problem "$f")
    [ -z "$why" ] || die "patch $patch touches $f, $why: a kind: script deviation may change only a file that is not compiled (story B.1)"
    [ -f "$OUT/$f" ] || die "patch $patch touches $f, which does not exist in the source: a kind: script deviation only changes files that exist (story B.1)"
  done <<<"$touched"
  abs="$(cd "$(dirname "$patch")" && pwd)/$(basename "$patch")"
  why=$(git -C "$OUT" apply --summary "$abs" | grep -E '^ (create|delete|rename|copy|mode change) ' || true)
  [ -z "$why" ] || die "patch $patch: $(echo "$why" | head -n 1 | sed 's/^ //'): a kind: script deviation only changes files that exist, in place (story B.1)"
}

# SKIP_PATCHES=1 gives upstream's pristine source: scripts/fix-go-deps.sh
# regenerates the dependency patch from it.
shopt -s nullglob
patches=("$DIR"/patches/*.patch)
[ -z "${SKIP_PATCHES:-}" ] || patches=()
for patch in ${patches[@]+"${patches[@]}"}; do
  files=$(git -C "$OUT" apply --numstat "$(cd "$(dirname "$patch")" && pwd)/$(basename "$patch")" | cut -f3) ||
    die "patch $patch does not apply to $VERSION"
  rel="patches/$(basename "$patch")"
  kind=$(printf '%s' "$JSON" | jq -r --arg p "$rel" '[(.deviations // [])[] | select(.patch == $p)][0].kind // ""')
  if [ "$kind" = script ]; then
    script_check "$patch" "$rel" "$files"
  else
    while IFS= read -r f; do
      [ -z "$f" ] && continue
      allowed "$f" || die "patch $patch touches $f. Patches may change dependency manifests and lockfiles only (ADR-003 §6), or a script a kind: script deviation names (story B.1)."
    done <<<"$files"
  fi
  # pom.xml: keep the files as they were, apply, then compare (pom_check).
  poms=$(printf '%s\n' "$files" | grep -E '(^|/)pom\.xml$' || true)
  before="" new_poms=""
  if [ -n "$poms" ]; then
    before=$(mktemp -d)
    while IFS= read -r f; do
      if [ -f "$OUT/$f" ]; then mkdir -p "$before/$(dirname "$f")" && cp "$OUT/$f" "$before/$f"; else new_poms="$new_poms$f"$'\n'; fi
    done <<<"$poms"
  fi
  git -C "$OUT" apply "$(cd "$(dirname "$patch")" && pwd)/$(basename "$patch")" || die "patch $patch does not apply to $VERSION"
  if [ -n "$before" ]; then
    pom_check "$patch" "$before"
    rm -rf "$before"
  fi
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

# A Python image that installs upstream's own hashed lock (ADR-003 decision
# 19, story Y.1): the copy in images/<name>/pip/requirements.txt, after its
# header (everything up to its --require-hashes line), must be upstream's
# file at this commit, with only the replacements build.python.replace
# records (scripts/pip-upstream-lock.sh). scripts/pip-lock.sh writes the copy;
# before it has, there is nothing to compare (check-image rule 41 fails then).
UPSTREAM_LOCK=$(get .build.python.upstreamLock)
if [ -n "$UPSTREAM_LOCK" ] && [ -f "$DIR/pip/requirements.txt" ]; then
  case "$UPSTREAM_LOCK" in /* | ../* | */../* | *..) die "build.python.upstreamLock must be a path inside the source, got '$UPSTREAM_LOCK'" ;; esac
  [ -f "$OUT/$UPSTREAM_LOCK" ] || die "build.python.upstreamLock names $UPSTREAM_LOCK, which $VERSION does not have"
  repl=()
  while IFS=$'\t' read -r p r; do
    [ -n "$p" ] && repl+=("$p" "$r")
  done < <(printf '%s' "$JSON" | jq -r '(.build.python.replace // [])[] | [.package // "", .requirement // ""] | @tsv')
  want=$("$(dirname "$0")/pip-upstream-lock.sh" "$OUT/$UPSTREAM_LOCK" ${repl[@]+"${repl[@]}"}) ||
    die "could not apply build.python.replace to upstream's $UPSTREAM_LOCK"
  have=$(awk 'found { print; next } /^[[:space:]]*--require-hashes[[:space:]]*$/ { found = 1 }' "$DIR/pip/requirements.txt")
  [ "$have" = "$want" ] ||
    die "$DIR/pip/requirements.txt is not upstream's $UPSTREAM_LOCK at $VERSION (with build.python.replace): run scripts/pip-lock.sh $DIR"
  echo "fetch-source: $DIR/pip/requirements.txt is upstream's $UPSTREAM_LOCK$([ "${#repl[@]}" -eq 0 ] || echo ", with $((${#repl[@]} / 2)) recorded replacement(s)")" >&2
fi

echo "fetch-source: $REPO $VERSION @ $COMMIT -> $OUT" >&2
