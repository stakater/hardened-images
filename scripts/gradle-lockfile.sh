#!/usr/bin/env bash
# Write an image's Gradle lockfile (story L.5, ADR-003 decision 21):
#   scripts/gradle-lockfile.sh images/<name> <out-dir>
#   scripts/gradle-lockfile.sh record <gradle-user-home> <name> <version> <repository>...
#   scripts/gradle-lockfile.sh unpack <lockfiles.tar> <source-dir> <build path>...
#
# The first form fetches the image's source at its pinned commit, with its
# patches and extra sources (scripts/fetch-source.sh), and runs each of the
# image's Gradle builds (image.yaml build.gradle.builds, in order: a path in
# the source and the arguments) once, with the network, in the JDK its
# Containerfile pins (ARG JDK_IMAGE, ARG JDK_TAG) and the Gradle distribution
# its build.buildTools names (the same zip, by the sha256 of its
# artifacts.lock.yaml), from an empty Gradle user home. Only the repositories
# of build.gradle.repositories are used: scripts/gradle-init.gradle replaces
# every other one, as in the offline build. Gradle also writes its own
# dependency verification file (--write-verification-metadata sha256), which
# the offline build then enforces. Copied from scripts/maven-lockfile.sh
# (story L.3): what one build downloaded is what the offline build needs.
# It writes to <out-dir>:
#   lockfiles/lockfile.json                 every file, with its URL and sha256
#   lockfiles/verification-metadata-<n>.xml Gradle's, for build n (0, 1, ...)
#   lockfiles.tar.gz                        the same, with PROVENANCE.json
#   summary.txt                             counts, time, hosts
# With GRADLE_LOCKFILE_PUSH=<repository> it pushes lockfiles.tar.gz as the one
# layer of an OCI image, tagged <upstream version>-<GRADLE_LOCKFILE_RUN, or
# the time> (a tag never used before), and writes its digest reference to
# <out-dir>/reference: that, in image.yaml build.gradle.lockfiles, is what
# scripts/prefetch.sh fetches.
#
# The record form prints the lockfile, in the format Hermeto's x-maven reads
# (the format of maven-lockfile.sh). Gradle keeps every file it downloaded in
# caches/modules-2/files-2.1/<group>/<module>/<version>/<sha1>/<file>, and
# nothing it built; for each, the first repository (in the order given) whose
# published .sha1 of that path is the file's own SHA-1 is where it came from,
# and where a repository publishes no .sha1, the file there must have the
# same sha256. A file no repository serves fails (a download from an Ivy
# repository, such as a JDK or Node.js, is one: those come from a pinned
# toolchain image). So does a SNAPSHOT, a cache whose directory name is not
# the file's SHA-1, and a JDK Gradle provisioned for itself.
#
# The unpack form is scripts/prefetch.sh's, after it fetched the lockfile
# image by digest: the tar may hold only lockfile.json, PROVENANCE.json and
# verification-metadata-<n>.xml, as plain files, one of these for each build
# path given; the lockfile must pass maven-lockfile.sh check. lockfile.json
# goes to <source-dir>/.hermeto-gradle/ (printed); verification file n goes
# to <source-dir>/<path n>/gradle/verification-metadata.xml, which must not
# exist already (an upstream that commits one: the decision is the owner's).
#
# The first form uses the network: run by
# .github/workflows/gradle-lockfile.yaml, never in a build. Run it again when
# the version, a patch, an extra source, the JDK, Gradle or build.gradle
# changes: the offline build fails on a file the lockfile does not name.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
HERE=$(cd "$(dirname "$0")" && pwd)

die() {
  echo "gradle-lockfile: $*" >&2
  exit 1
}

sha256() { if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }
sha1() { if command -v sha1sum >/dev/null; then sha1sum "$@"; else shasum -a 1 "$@"; fi; }

# where <file> <maven path> <repository>...: the repository URL the file came from.
where() {
  local file=$1 path=$2 want1 want256 r got t
  shift 2
  want1=$(sha1 "$file" | cut -d' ' -f1)
  want256=$(sha256 "$file" | cut -d' ' -f1)
  for r in "$@"; do
    # (trap - ERR: a repository without the file is an answer, not an error.)
    if got=$(trap - ERR; curl -fsSL --retry 3 "$r/$path.sha1" 2>/dev/null); then
      [ "$(printf '%s' "$got" | tr -d '[:space:]' | cut -c1-40)" != "$want1" ] || {
        echo "$r"
        return 0
      }
      continue
    fi
    t=$(mktemp)
    if (trap - ERR; curl -fsSL --retry 3 -o "$t" "$r/$path" 2>/dev/null) && [ "$(sha256 "$t" | cut -d' ' -f1)" = "$want256" ]; then
      rm -f "$t"
      echo "$r"
      return 0
    fi
    rm -f "$t"
  done
  return 1
}

record() {
  local home=$1 name=$2 version=$3 cache t f rel group module ver sum s1 file path repo bad=""
  shift 3
  [ "$#" -gt 0 ] || die "record needs at least one repository"
  cache=$home/caches/modules-2/files-2.1
  [ -d "$cache" ] || die "$home holds nothing Gradle downloaded (no $cache)"
  if [ -d "$home/jdks" ] && [ -n "$(ls -A "$home/jdks")" ]; then
    die "Gradle provisioned a JDK for itself ($home/jdks): the JDK comes from the pinned toolchain image, never a download"
  fi
  t=$(mktemp -d)
  : >"$t/rows"
  while IFS= read -r f; do
    rel=${f#"$cache"/}
    IFS=/ read -r group module ver sum file <<<"$rel"
    [ -n "$file" ] || die "unexpected file in Gradle's cache: $rel"
    case "$ver" in *-SNAPSHOT) die "a SNAPSHOT cannot be pinned: $group:$module:$ver" ;; esac
    # Gradle names the directory by the SHA-1 without its leading zeros.
    s1=$(sha1 "$f" | cut -d' ' -f1)
    [ "${s1#"${s1%%[!0]*}"}" = "${sum#"${sum%%[!0]*}"}" ] || die "$rel: the file's SHA-1 is not its cache directory's name"
    path="$(printf '%s' "$group" | tr . /)/$module/$ver/$file"
    if repo=$(where "$f" "$path" "$@"); then
      printf '%s\t%s\t%s\t%s\t%s\n' "$group" "$module" "$ver" "$(sha256 "$f" | cut -d' ' -f1)" "$repo/$path" >>"$t/rows"
    else
      bad="$bad $group:$module:$ver/$file"
    fi
  done < <(find "$cache" -type f | LC_ALL=C sort)
  [ -z "$bad" ] || die "files no listed repository serves with the same checksum:$bad"
  [ -s "$t/rows" ] || die "$home holds nothing Gradle downloaded"
  LC_ALL=C sort -t$'\t' -k5 "$t/rows" | jq -R -s --arg name "$name" --arg version "$version" '
    [split("\n")[] | select(. != "") | split("\t")
      | { groupId: .[0], artifactId: .[1], version: .[2], checksumAlgorithm: "SHA-256", checksum: .[3], resolved: .[4] }]
    | { groupId: "image", artifactId: $name, version: $version, pom: {}, dependencies: ., mavenPlugins: [] }'
  rm -rf "$t"
}

unpack() {
  local tar=$1 src=$2 t names bad out=.hermeto-gradle i p want
  shift 2
  [ "$#" -gt 0 ] || die "unpack needs the build paths"
  t=$(mktemp -d)
  names=$(tar -tf "$tar") || die "$tar is not a tar archive"
  bad=$(printf '%s\n' "$names" | grep -vE '^(\./)?(PROVENANCE\.json|lockfile\.json|verification-metadata-[0-9]+\.xml)$|^\./?$' || true)
  [ -z "$bad" ] || die "the lockfile image holds more than a lockfile: $(printf '%s ' "$bad")"
  bad=$(tar -tvf "$tar" | grep -vE '^[-d]' || true)
  [ -z "$bad" ] || die "the lockfile image holds something other than plain files: $bad"
  tar -xf "$tar" -C "$t" || die "could not unpack $tar"
  "$HERE/maven-lockfile.sh" check "$t" >/dev/null || die "the lockfile in $tar was refused"
  want=$(seq 0 $(($# - 1)) | sed 's/^/verification-metadata-/; s/$/.xml/' | LC_ALL=C sort)
  [ "$(cd "$t" && find . -name 'verification-metadata-*.xml' | sed 's|^\./||' | LC_ALL=C sort)" = "$want" ] ||
    die "the lockfile image must hold one verification-metadata-<n>.xml for each of the $# builds, and no other"
  [ ! -e "$src/$out" ] || die "the source already has $out"
  i=0
  for p in "$@"; do
    [ -d "$src/$p" ] || die "the source has no build at $p"
    [ ! -e "$src/$p/gradle/verification-metadata.xml" ] ||
      die "$p/gradle/verification-metadata.xml is upstream's: an upstream that verifies its own dependencies needs a decision first"
    i=$((i + 1))
  done
  mkdir "$src/$out"
  cp "$t/lockfile.json" "$src/$out/lockfile.json"
  i=0
  for p in "$@"; do
    mkdir -p "$src/$p/gradle"
    cp "$t/verification-metadata-$i.xml" "$src/$p/gradle/verification-metadata.xml"
    i=$((i + 1))
  done
  echo "$out"
  echo "gradle-lockfile: $(jq '.dependencies | length' "$t/lockfile.json") files to fetch, verification for $# builds" >&2
  [ ! -f "$t/PROVENANCE.json" ] || echo "gradle-lockfile: provenance: $(jq -c . "$t/PROVENANCE.json")" >&2
  rm -rf "$t"
}

# pack <dir> <file.tar.gz>: GNU tar and gzip in the pinned UBI image, so the
# same files give the same bytes here and on a runner (as maven-lockfile.sh).
pack() {
  local d f
  d=$(cd "$1" && pwd) f=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
  # shellcheck disable=SC2016 # expanded inside the container
  "$ENGINE" run --rm -v "$d:/in:ro" -v "$(dirname "$f"):/out" -w /in "$UBI_IMAGE" sh -c \
    'find . -type f | LC_ALL=C sort | tar --format=ustar --owner=0 --group=0 --numeric-owner --mtime=1970-01-01 --no-recursion -cf - -T - | gzip -n >"/out/$1"' \
    sh "$(basename "$f")" || die "could not pack $1"
}

case "${1:-}" in
  record)
    [ "$#" -ge 5 ] || die "usage: gradle-lockfile.sh record <gradle-user-home> <name> <version> <repository>..."
    shift
    record "$@"
    exit 0
    ;;
  unpack)
    [ "$#" -ge 4 ] || die "usage: gradle-lockfile.sh unpack <lockfiles.tar> <source-dir> <build path>..."
    shift
    unpack "$@"
    exit 0
    ;;
esac

DIR=${1:?usage: gradle-lockfile.sh images/<name> <out-dir>}
OUT=${2:?usage: gradle-lockfile.sh images/<name> <out-dir>}
DIR=${DIR%/}
[ -f "$DIR/image.yaml" ] || die "missing $DIR/image.yaml"
JSON=$("$ENGINE" run --rm -i "$YQ_IMAGE" -o=json '.' <"$DIR/image.yaml") || die "could not read $DIR/image.yaml"
j() { printf '%s' "$JSON" | jq -r "$1"; }
version=$(j .upstream.version) commit=$(j .upstream.commit)
repos=$(j '(.build.gradle.repositories // [])[]')
[ -n "$repos" ] || die "$DIR/image.yaml has no build.gradle.repositories"
nbuilds=$(j '(.build.gradle.builds // []) | length')
[ "$nbuilds" -gt 0 ] || die "$DIR/image.yaml has no build.gradle.builds (each a path and the arguments of one Gradle build)"
gversion=$(j '[(.build.buildTools // [])[] | select(.name == "gradle")][0].version // ""')
gzip_name=$(j '[(.build.buildTools // [])[] | select(.name == "gradle")][0].tarball // ""')
[ -n "$gversion" ] && [ -n "$gzip_name" ] || die "$DIR/image.yaml build.buildTools has no gradle entry (ADR-003 decision 21)"
[ -f "$DIR/artifacts.lock.yaml" ] || die "missing $DIR/artifacts.lock.yaml (the Gradle distribution)"
gl=$("$ENGINE" run --rm -i "$YQ_IMAGE" -o=json '.' <"$DIR/artifacts.lock.yaml") || die "could not read $DIR/artifacts.lock.yaml"
gurl=$(printf '%s' "$gl" | jq -r --arg f "$gzip_name" '[.artifacts[]? | select(.filename == $f)][0].download_url // ""')
gsum=$(printf '%s' "$gl" | jq -r --arg f "$gzip_name" '[.artifacts[]? | select(.filename == $f)][0].checksum // ""')
[ -n "$gurl" ] && [[ "$gsum" =~ ^sha256:[a-f0-9]{64}$ ]] || die "$DIR/artifacts.lock.yaml must list $gzip_name with a sha256"
jdk_image=$(sed -n 's/^ARG JDK_IMAGE=//p' "$DIR/Containerfile")
jdk_tag=$(sed -n 's/^ARG JDK_TAG=//p' "$DIR/Containerfile")
[ -n "$jdk_image" ] || die "$DIR/Containerfile must name its JDK in ARG JDK_IMAGE"
[[ "$jdk_tag" =~ @sha256:[a-f0-9]{64}$ ]] || die "$DIR/Containerfile must pin its JDK in ARG JDK_TAG, by digest"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$OUT/lockfiles" "$WORK/gh" "$WORK/m2"
OUT=$(cd "$OUT" && pwd)
push_ref=""
if [ -n "${GRADLE_LOCKFILE_PUSH:-}" ]; then
  [[ "$GRADLE_LOCKFILE_PUSH" =~ ^[a-z0-9.-]+(:[0-9]+)?/[a-z0-9._/-]+$ ]] ||
    die "GRADLE_LOCKFILE_PUSH must be a repository (no tag, no digest), got '$GRADLE_LOCKFILE_PUSH'"
  tag="${version}-${GRADLE_LOCKFILE_RUN:-$(date -u +%Y%m%d%H%M%S)}"
  # Before the build: a used tag is never written again.
  "$HERE/assert-tag-free.sh" "$GRADLE_LOCKFILE_PUSH" "$tag"
  push_ref="$GRADLE_LOCKFILE_PUSH:$tag"
fi

"$HERE/fetch-source.sh" "$DIR" "$WORK/src"

# The Gradle distribution: the bytes the build checks, by the lock's sha256.
# (Its signature is checked by every build, offline, with gpgv: rule 29.)
curl -fsSL --retry 3 -o "$WORK/gradle.zip" "$gurl" || die "could not download $gurl"
[ "sha256:$(sha256 "$WORK/gradle.zip" | cut -d' ' -f1)" = "$gsum" ] || die "$gurl does not have the sha256 of artifacts.lock.yaml"
(cd "$WORK" && unzip -q gradle.zip && mv "gradle-$gversion" gradle) || die "$gzip_name does not unpack to gradle-$gversion/"
paths=()
args=()
for i in $(seq 0 $((nbuilds - 1))); do
  p=$(j ".build.gradle.builds[$i].path")
  a=$(j ".build.gradle.builds[$i].args // [] | @sh")
  [ -n "$a" ] || die "build.gradle.builds[$i] has no args"
  wp="$WORK/src/$p/gradle/wrapper/gradle-wrapper.properties"
  if [ -f "$wp" ] && ! grep -qE "^distributionUrl=.*/gradle-${gversion//./\\.}-(bin|all)\.zip$" "$wp"; then
    die "$p's wrapper names another Gradle than build.buildTools' $gversion: $(grep '^distributionUrl=' "$wp")"
  fi
  [ ! -e "$WORK/src/$p/gradle/verification-metadata.xml" ] ||
    die "$p/gradle/verification-metadata.xml is upstream's: an upstream that verifies its own dependencies needs a decision first"
  paths+=("$p")
  args+=("$a")
done
repo_list=$(printf '%s\n' "$repos" | paste -sd, -)
cp "$HERE/gradle-init.gradle" "$WORK/init.gradle"

echo "gradle-lockfile: building $DIR with the network ($jdk_image:$jdk_tag, Gradle $gversion, $nbuilds builds)" >&2
start=$SECONDS
i=0
for p in "${paths[@]}"; do
  echo "gradle-lockfile: build $i at $p: ${args[$i]}" >&2
  # As in the image's build: no daemon, no JDK provisioned by Gradle, every
  # repository replaced. --write-verification-metadata: Gradle's own record
  # of every artifact it resolved, with its sha256.
  # shellcheck disable=SC2016 # expanded inside the container
  "$ENGINE" run --rm --platform "${GRADLE_LOCKFILE_PLATFORM:-linux/amd64}" -u 0 -w "/src/$p" \
    -v "$WORK/src:/src" -v "$WORK/gh:/gh" -v "$WORK/m2:/m2" -v "$WORK/gradle:/opt/gradle:ro" -v "$WORK/init.gradle:/init.gradle:ro" \
    "$jdk_image:$jdk_tag" sh -c 'owner=$1 repos=$2 a=$3 rc=0
      eval "set -- $a"
      sh /opt/gradle/bin/gradle --no-daemon --console=plain -g /gh --init-script /init.gradle \
        -Dfactory.gradle.repositories="$repos" -Dmaven.repo.local=/m2 \
        -Dorg.gradle.java.installations.auto-download=false \
        --write-verification-metadata sha256 "$@" || rc=$?
      chown -R "$owner" /src /gh /m2
      exit "$rc"' sh "$(id -u):$(id -g)" "$repo_list" "${args[$i]}" >&2 ||
    die "build $i ($p) failed"
  cp "$WORK/src/$p/gradle/verification-metadata.xml" "$OUT/lockfiles/verification-metadata-$i.xml" ||
    die "build $i ($p) wrote no gradle/verification-metadata.xml"
  i=$((i + 1))
done

# shellcheck disable=SC2086 # one repository per word
record "$WORK/gh" "$(basename "$DIR")" "$version" $repos >"$OUT/lockfiles/lockfile.json"
"$HERE/maven-lockfile.sh" check "$OUT/lockfiles"
urls=$(jq -r '.dependencies[].resolved' "$OUT/lockfiles/lockfile.json")
{
  echo "image: $DIR"
  echo "toolchain: $jdk_image:$jdk_tag, Gradle $gversion"
  for k in $(seq 0 $((nbuilds - 1))); do echo "build $k: ${paths[$k]}: ${args[$k]}"; done
  echo "build seconds: $((SECONDS - start))"
  echo "files: $(printf '%s\n' "$urls" | grep -c .)"
  echo "files by host:"
  printf '%s\n' "$urls" | awk -F/ 'NF > 2 { print $3 }' | sort | uniq -c
} | tee "$OUT/summary.txt" >&2

jq -n --arg image "$(basename "$DIR")" --arg commit "$commit" --arg jdk "$jdk_image:$jdk_tag" --arg gradle "$gversion" \
  --argjson builds "$(j '.build.gradle.builds')" --argjson repos "$(j '.build.gradle.repositories')" \
  --arg run "${RUN_URL:-local}" '{ image: $image, upstreamCommit: $commit, generator: "scripts/gradle-lockfile.sh",
    toolchain: $jdk, gradle: $gradle, builds: $builds, repositories: $repos, run: $run }' >"$OUT/lockfiles/PROVENANCE.json"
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
echo "gradle-lockfile: wrote $OUT/lockfiles, lockfiles.tar.gz and summary.txt" >&2
