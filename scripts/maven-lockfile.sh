#!/usr/bin/env bash
# Write an image's Maven lockfile (story L.3, ADR-003 decision 18 c):
#   scripts/maven-lockfile.sh images/<name> <out-dir>
#   scripts/maven-lockfile.sh record <maven-local-repository> <name> <version>
#   scripts/maven-lockfile.sh check <dir>
#   scripts/maven-lockfile.sh unpack <lockfiles.tar> <source-dir>
#
# The first form fetches the image's source at its pinned commit with its
# patches (scripts/fetch-source.sh) and runs the image's own build once, with
# the network, in the toolchain its Containerfile pins and with the arguments
# in image.yaml build.maven.args, from an empty local repository. What that
# build downloaded is what the offline build needs: the record form lists it.
# (A tool that reads the POMs instead, maven-lockfile, missed 214 files that
# Maven asks for only while it builds, 2026-12-16. Nixpkgs' buildMavenPackage
# records a build the same way.) Repositories: Red Hat's GA repository first,
# then Maven Central through Google's public mirror, because Central answers a
# burst of requests with 404 and Retry-After of 24 hours. Maven runs with -C:
# a file that does not match its repository's checksum fails the build.
# It writes to <out-dir>:
#   lockfiles/lockfile.json   every file, with its URL and sha256
#   lockfiles.tar.gz          the same, with PROVENANCE.json
#   summary.txt               counts, time, hosts
# With MAVEN_LOCKFILE_PUSH=<repository> it pushes lockfiles.tar.gz as the
# one layer of an OCI image, tagged <upstream version>-<MAVEN_LOCKFILE_RUN, or
# the time> (a tag never used before), and writes its digest reference to
# <out-dir>/reference: that, in image.yaml
# build.maven.lockfiles, is what scripts/prefetch.sh fetches (owner,
# 2026-12-14: not kept in git).
#
# The record form prints the lockfile, in the format Hermeto's x-maven reads.
# Maven notes in each directory's _remote.repositories which repository a file
# came from; a file it built itself has none, so the modules built here are
# never recorded (invariant 1). A repository this script does not know fails.
#
# The check form fails if an artifact in a lockfile.json under <dir> has no
# URL or no checksum.
#
# The unpack form is scripts/prefetch.sh's, after it fetched the lockfile
# image by digest: the tar may hold only lockfile.json and PROVENANCE.json, as
# plain files; the lockfile must pass the check. It goes to
# <source-dir>/.hermeto-maven/, which is printed.
#
# The first form uses the network: run by
# .github/workflows/maven-lockfile.yaml, never in a build. Run it again when
# the version, a patch, the toolchain or build.maven.args changes: the offline
# build fails on a file the lockfile does not name.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

REDHAT_GA=https://maven.repository.redhat.com/ga
CENTRAL=https://maven-central.storage-download.googleapis.com/maven2
JDK_REPOSITORY=registry.access.redhat.com/ubi9/openjdk-21

die() {
  echo "maven-lockfile: $*" >&2
  exit 1
}

check() {
  local f bad n=0
  while IFS= read -r f; do
    n=$((n + 1))
    bad=$(jq -r '[.dependencies[] | select((.resolved // "") == "" or (.checksum // "") == "")
        | "\(.groupId // "?"):\(.artifactId // "?"):\(.version // "?")"] | unique | .[]' "$f" 2>/dev/null) ||
      die "$f is not a lockfile"
    [ -z "$bad" ] || die "$f has an artifact without a resolved URL or checksum: $(printf '%s ' "$bad")"
    jq -e '.dependencies | length > 0' "$f" >/dev/null || die "$f names no artifact"
  done < <(find "$1" -name lockfile.json | sort)
  [ "$n" -gt 0 ] || die "no lockfile.json under $1"
}

# pack <dir> <file.tar.gz>: GNU tar and gzip in the pinned UBI image, so the
# same files give the same bytes here and on a runner.
pack() {
  local d f
  d=$(cd "$1" && pwd) f=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
  # shellcheck disable=SC2016 # expanded inside the container
  "$ENGINE" run --rm -v "$d:/in:ro" -v "$(dirname "$f"):/out" -w /in "$UBI_IMAGE" sh -c \
    'find . -type f | LC_ALL=C sort | tar --format=ustar --owner=0 --group=0 --numeric-owner --mtime=1970-01-01 --no-recursion -cf - -T - | gzip -n >"/out/$1"' \
    sh "$(basename "$f")" || die "could not pack $1"
}

sha256() { if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }

record() {
  local repo=$1 name=$2 version=$3 t unknown
  t=$(mktemp -d)
  # <repository id> <path>, for each file Maven downloaded.
  (cd "$repo" && find . -name _remote.repositories | LC_ALL=C sort | while IFS= read -r f; do
    sed -nE "s|^([^#>]+)>(.+)=\$|\\2 ${f%/*}/\\1|p" "$f"
  done) | sed 's| \./| |' >"$t/all"
  unknown=$(awk '$1 != "redhat-ga" && $1 != "central" { print $1 }' "$t/all" | sort -u | paste -sd' ' -)
  [ -z "$unknown" ] || die "files came from a repository this script does not know: $unknown"
  [ -s "$t/all" ] || die "$repo holds nothing Maven downloaded"
  (cd "$repo" && cut -d' ' -f2 "$t/all" | while IFS= read -r f; do sha256 "$f" || exit 1; done) | cut -d' ' -f1 >"$t/sums" ||
    die "a file Maven noted is not in $repo"
  paste -d' ' "$t/all" "$t/sums" | LC_ALL=C sort -k2 | jq -R -s --arg ga "$REDHAT_GA/" --arg central "$CENTRAL/" --arg name "$name" --arg version "$version" '
    [split("\n")[] | select(. != "") | split(" ") | .[1] as $p | ($p | split("/")) as $d
      | { groupId: ($d[:-3] | join(".")), artifactId: $d[-3], version: $d[-2], checksumAlgorithm: "SHA-256", checksum: .[2],
          resolved: ((if .[0] == "redhat-ga" then $ga else $central end) + $p) }]
    | { groupId: "image", artifactId: $name, version: $version, pom: {}, dependencies: ., mavenPlugins: [] }'
  rm -rf "$t"
}

unpack() {
  local tar=$1 src=$2 t names bad out=.hermeto-maven
  t=$(mktemp -d)
  names=$(tar -tf "$tar") || die "$tar is not a tar archive"
  bad=$(printf '%s\n' "$names" | grep -vE '^(\./)?(PROVENANCE|lockfile)\.json$|^\./?$' || true)
  [ -z "$bad" ] || die "the lockfile image holds more than a lockfile: $(printf '%s ' "$bad")"
  bad=$(tar -tvf "$tar" | grep -vE '^[-d]' || true)
  [ -z "$bad" ] || die "the lockfile image holds something other than plain files: $bad"
  tar -xf "$tar" -C "$t" || die "could not unpack $tar"
  check "$t"
  [ ! -e "$src/$out" ] || die "the source already has $out"
  mkdir "$src/$out"
  cp "$t/lockfile.json" "$src/$out/lockfile.json"
  echo "$out"
  echo "maven-lockfile: $(jq '.dependencies | length' "$t/lockfile.json") files to fetch" >&2
  [ ! -f "$t/PROVENANCE.json" ] || echo "maven-lockfile: provenance: $(jq -c . "$t/PROVENANCE.json")" >&2
  rm -rf "$t"
}

case "${1:-}" in
  unpack)
    unpack "${2:?usage: maven-lockfile.sh unpack <lockfiles.tar> <source-dir>}" "${3:?usage: maven-lockfile.sh unpack <lockfiles.tar> <source-dir>}"
    exit 0
    ;;
  record)
    record "${2:?usage: maven-lockfile.sh record <maven-local-repository> <name> <version>}" "${3:?}" "${4:?}"
    exit 0
    ;;
  check)
    check "${2:?usage: maven-lockfile.sh check <dir>}"
    exit 0
    ;;
esac

DIR=${1:?usage: maven-lockfile.sh images/<name> <out-dir>}
OUT=${2:?usage: maven-lockfile.sh images/<name> <out-dir>}
DIR=${DIR%/}
[ -f "$DIR/image.yaml" ] || die "missing $DIR/image.yaml"
yaml() { "$ENGINE" run --rm -i "$YQ_IMAGE" "$1" <"$DIR/image.yaml"; }
args=$(yaml '(.build.maven.args // []) | .[]') || die "could not read $DIR/image.yaml"
[ -n "$args" ] || die "$DIR/image.yaml has no build.maven.args (the modules and flags of the build)"
version=$(yaml .upstream.version) commit=$(yaml .upstream.commit)
jdk=$(sed -n 's/^ARG JDK_TAG=//p' "$DIR/Containerfile")
[[ "$jdk" =~ @sha256:[a-f0-9]{64}$ ]] || die "$DIR/Containerfile must pin its toolchain in ARG JDK_TAG, by digest"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$OUT/lockfiles" "$WORK/m2"
OUT=$(cd "$OUT" && pwd)
push_ref=""
if [ -n "${MAVEN_LOCKFILE_PUSH:-}" ]; then
  [[ "$MAVEN_LOCKFILE_PUSH" =~ ^[a-z0-9.-]+(:[0-9]+)?/[a-z0-9._/-]+$ ]] ||
    die "MAVEN_LOCKFILE_PUSH must be a repository (no tag, no digest), got '$MAVEN_LOCKFILE_PUSH'"
  tag="${version}-${MAVEN_LOCKFILE_RUN:-$(date -u +%Y%m%d%H%M%S)}"
  # Before the build: a used tag is never written again.
  "$(dirname "$0")/assert-tag-free.sh" "$MAVEN_LOCKFILE_PUSH" "$tag"
  push_ref="$MAVEN_LOCKFILE_PUSH:$tag"
fi

"$(dirname "$0")/fetch-source.sh" "$DIR" "$WORK/src"

# "central" is Maven's built-in repository, so it is named here to replace it.
repositories() { # <element>
  printf '<%s><id>redhat-ga</id><url>%s</url><snapshots><enabled>false</enabled></snapshots></%s>' "$1" "$REDHAT_GA" "$1"
  printf '<%s><id>central</id><url>%s</url><snapshots><enabled>false</enabled></snapshots></%s>' "$1" "$CENTRAL" "$1"
}
cat >"$WORK/settings.xml" <<EOF
<settings>
  <profiles>
    <profile>
      <id>repositories</id>
      <repositories>$(repositories repository)</repositories>
      <pluginRepositories>$(repositories pluginRepository)</pluginRepositories>
    </profile>
  </profiles>
  <activeProfiles><activeProfile>repositories</activeProfile></activeProfiles>
</settings>
EOF

mvn_args=()
while IFS= read -r a; do mvn_args+=("$a"); done <<<"$args"
echo "maven-lockfile: building $DIR once with the network ($JDK_REPOSITORY:$jdk, ${mvn_args[*]})" >&2
start=$SECONDS
# As in the image's build: no upstream .mvn configuration (MAVEN_BASEDIR).
# shellcheck disable=SC2016 # expanded inside the container
"$ENGINE" run --rm --platform linux/amd64 -u 0 -w /src \
  -v "$WORK/src:/src" -v "$WORK/m2:/m2" -v "$WORK/settings.xml:/settings.xml:ro" \
  "$JDK_REPOSITORY:$jdk" sh -c 'rc=0
    mkdir -p /tmp/maven-base
    MAVEN_BASEDIR=/tmp/maven-base mvn -B -ntp -C -s /settings.xml -Dmaven.repo.local=/m2 "$@" install || rc=$?
    chown -R "$0" /src /m2
    exit "$rc"' "$(id -u):$(id -g)" "${mvn_args[@]}" >&2 ||
  die "the build failed"

record "$WORK/m2" "$(basename "$DIR")" "$version" >"$OUT/lockfiles/lockfile.json"
check "$OUT/lockfiles"
urls=$(jq -r '.dependencies[].resolved' "$OUT/lockfiles/lockfile.json")
{
  echo "image: $DIR"
  echo "toolchain: $JDK_REPOSITORY:$jdk"
  echo "arguments: ${mvn_args[*]}"
  echo "build seconds: $((SECONDS - start))"
  echo "files: $(printf '%s\n' "$urls" | grep -c .)"
  echo "files by host:"
  printf '%s\n' "$urls" | awk -F/ 'NF > 2 { print $3 }' | sort | uniq -c
} | tee "$OUT/summary.txt" >&2

# One file, the same bytes for the same lockfile: sorted, no owners, no times.
jq -n --arg image "$(basename "$DIR")" --arg commit "$commit" --arg jdk "$JDK_REPOSITORY:$jdk" --arg args "${mvn_args[*]}" \
  --arg run "${RUN_URL:-local}" '{ image: $image, upstreamCommit: $commit, generator: "scripts/maven-lockfile.sh",
    toolchain: $jdk, arguments: $args, run: $run }' >"$OUT/lockfiles/PROVENANCE.json"
pack "$OUT/lockfiles" "$OUT/lockfiles.tar.gz"

if [ -n "$push_ref" ]; then
  # An image with this one layer and no base, pushed once; its digest is the
  # reference image.yaml pins.
  auth=${REGISTRY_AUTH_FILE:-${DOCKER_CONFIG:-$HOME/.docker}/config.json}
  [ -f "$auth" ] || die "no registry login ($auth) to push $push_ref"
  "$ENGINE" run --rm -v "$auth:/auth/config.json:ro" -e DOCKER_CONFIG=/auth -v "$OUT:/out:ro" \
    "$CRANE_IMAGE" append -f /out/lockfiles.tar.gz -t "$push_ref" >/dev/null ||
    die "could not push $push_ref"
  digest=$(crane digest "$push_ref") || die "could not read the digest of $push_ref"
  echo "${push_ref}@${digest}" >"$OUT/reference"
  echo "pushed: ${push_ref}@${digest}" | tee -a "$OUT/summary.txt" >&2
fi
echo "maven-lockfile: wrote $OUT/lockfiles, lockfiles.tar.gz and summary.txt" >&2
