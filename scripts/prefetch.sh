#!/usr/bin/env bash
# Prefetch an image's dependencies with Hermeto (ADR-003 §2):
#   scripts/prefetch.sh images/<name> <context-dir>
#
# Expects <context-dir>/src from scripts/fetch-source.sh. Leaves, next to it:
#   hermeto-output/   the dependencies and bom.json (the dependency SBOM)
#   hermeto.env       environment the Containerfile sources before building
# This is the only step of the build that uses the network.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
# Where the Containerfile copies hermeto-output/ to inside the build stage.
IN_BUILD_DIR=/tmp/hermeto-output

DIR=${1:?usage: prefetch.sh images/<name> <context-dir>}
CTX=${2:?usage: prefetch.sh images/<name> <context-dir>}
DIR=${DIR%/}

die() {
  echo "prefetch: $*" >&2
  exit 1
}

[ -d "$CTX/src/.git" ] || die "$CTX/src is not a git checkout; run scripts/fetch-source.sh first (Hermeto needs .git)"
CTX=$(cd "$CTX" && pwd)

# One read: build.prefetch (one line of JSON), build.maven.lockfiles,
# build.gradle.lockfiles, the paths of build.gradle.builds (one line), then
# the paths of build.extraSources (for keep_vcs).
# (One line: the expression is one argument.)
q='(.build.prefetch // ""), (.build.maven.lockfiles // ""), (.build.gradle.lockfiles // ""), ((.build.gradle.builds // []) | map(.path) | join(" ")), ([(.build.extraSources // [])[].path] | join(" "))'
read_out=$("$ENGINE" run --rm -i "$YQ_IMAGE" "$q" <"$DIR/image.yaml") ||
  die "could not read $DIR/image.yaml"
PREFETCH=$(printf '%s\n' "$read_out" | sed -n 1p)
LOCKS=$(printf '%s\n' "$read_out" | sed -n 2p)
GLOCKS=$(printf '%s\n' "$read_out" | sed -n 3p)
GPATHS=$(printf '%s\n' "$read_out" | sed -n 4p)
EXTRA_PATHS=$(printf '%s\n' "$read_out" | sed -n 5p)

# The checkout's git metadata leaves the source, so the build context's src/
# carries none, and is kept beside it at src.git, tagged with the release tag
# fetch-source.sh checked (it points at the pinned commit). A Go build that
# copies it to /src/.git gets the release stamped as its main module's
# version: v<release>, or v<release>+dirty when the tree differs from the tag
# (a dependency patch), as Chainguard's builds are; without it Go stamps
# "(devel)", and no scanner can match an advisory against the module itself
# (story V.4, SA-10720). What the pipeline itself puts in the source (the
# extra sources, the lockfiles below) is not upstream's tree changed, so git
# is told to leave it out.
MAVEN_DIR="" GRADLE_DIR=""
keep_vcs() {
  local git="$CTX/src/.git" tag found p
  rm -rf "$CTX/src.git"
  if [ -f "$git/stakater-release-tag" ]; then
    tag=$(cat "$git/stakater-release-tag")
    rm -f "$git/stakater-release-tag"
    if found=$(git -C "$CTX/src" rev-parse -q --verify "refs/tags/$tag^{commit}"); then
      [ "$found" = "$(git -C "$CTX/src" rev-parse HEAD)" ] || die "the checkout's tag $tag is $found, not the pinned commit"
    else
      git -C "$CTX/src" tag "$tag" HEAD
    fi
  fi
  mkdir -p "$git/info"
  # shellcheck disable=SC2086 # EXTRA_PATHS is a list of paths
  for p in $EXTRA_PATHS "$RPM_PATH" "$GENERIC_PATH" $MAVEN_DIR $GRADLE_DIR; do
    printf '/%s/\n' "$p" >>"$git/info/exclude"
  done
  mv "$git" "$CTX/src.git"
}
[ -n "$PREFETCH" ] || die "$DIR/image.yaml has no build.prefetch"

# UBI packages of the image's own (ADR-003 decision 15): Hermeto's rpm fetcher
# reads the lock from inside the source, so it is copied there, and joins the
# same fetch, so there is one dependency SBOM. The Containerfile installs from
# hermeto-output/deps/rpm/x86_64/repos.d with the network off.
RPM_PATH=.hermeto-rpm
if [ -f "$DIR/rpms.lock.yaml" ]; then
  [ ! -e "$CTX/src/$RPM_PATH" ] || die "the upstream source already has $RPM_PATH; cannot place the RPM lock there"
  mkdir "$CTX/src/$RPM_PATH"
  cp "$DIR/rpms.lock.yaml" "$CTX/src/$RPM_PATH/rpms.lock.yaml"
  PREFETCH=$(printf '%s' "$PREFETCH" | jq -c --arg p "$RPM_PATH" '(if type == "array" then . else [.] end) + [{type: "rpm", path: $p}]') ||
    die "build.prefetch is not JSON: '$PREFETCH'"
fi

# A Python application's hashed lock (ADR-003 decision 19, story Y.1): the
# two requirements files in images/<name>/pip/, copied into the source for
# one pip entry of this same fetch. Sdists only: no binary filter, so Hermeto
# fetches no wheel. Hermeto would accept an unhashed file (it requires hashes
# only when a file asks for them), so each file is checked first.
PIP_PATH=.hermeto-pip
if [ -e "$DIR/pip" ]; then
  for f in requirements.txt requirements-build.txt; do
    [ -f "$DIR/pip/$f" ] || die "$DIR/pip has no $f: a Python image needs both files (check-image rule 40)"
    "$(dirname "$0")/pip-req-check.sh" "$DIR/pip/$f" || die "$DIR/pip/$f is not a hashed lock (check-image rule 40)"
  done
  [ ! -e "$CTX/src/$PIP_PATH" ] || die "the upstream source already has $PIP_PATH; cannot place the pip lock there"
  mkdir "$CTX/src/$PIP_PATH"
  cp "$DIR/pip/requirements.txt" "$DIR/pip/requirements-build.txt" "$CTX/src/$PIP_PATH/"
  PREFETCH=$(printf '%s' "$PREFETCH" | jq -c --arg p "$PIP_PATH" '(if type == "array" then . else [.] end) +
    [{type: "pip", path: $p, requirements_files: ["requirements.txt"], requirements_build_files: ["requirements-build.txt"]}]') ||
    die "build.prefetch is not JSON: '$PREFETCH'"
fi

# A Maven image's lockfile (ADR-003 decision 18 c): one OCI image, pinned by
# digest in build.maven.lockfiles and fetched by that digest (crane checks
# what it reads against it). scripts/maven-lockfile.sh unpack checks it and
# puts it in the source, for one x-maven entry of this same fetch.
if [ -n "$LOCKS" ]; then
  [[ "$LOCKS" =~ ^[^@[:space:]]+@sha256:[a-f0-9]{64}$ ]] || die "build.maven.lockfiles must be <repository>@sha256:<digest>, got '$LOCKS'"
  ltmp=$(mktemp -d)
  crane export "$LOCKS" - >"$ltmp/lockfiles.tar" || die "could not fetch the lockfile image $LOCKS"
  mdir=$("$(dirname "$0")/maven-lockfile.sh" unpack "$ltmp/lockfiles.tar" "$CTX/src") || die "the lockfile image $LOCKS was refused"
  MAVEN_DIR=$mdir
  rm -rf "$ltmp"
  PREFETCH=$(printf '%s' "$PREFETCH" | jq -c --arg p "$mdir" \
    '(if type == "array" then . else [.] end) + [{type: "x-maven", path: $p}]') || die "build.prefetch is not JSON: '$PREFETCH'"
  echo "prefetch: the Maven lockfile from $LOCKS" >&2
fi
# A Gradle image's record (ADR-003 decision 21, story L.5): one OCI image,
# pinned by digest in build.gradle.lockfiles, fetched by that digest.
# scripts/gradle-lockfile.sh unpack checks it, puts the lockfile in the
# source for one x-maven entry of this same fetch (Hermeto lays the files out
# as a Maven repository, deps/maven, and checks each sha256), and puts each
# build's Gradle verification metadata in that build's gradle/ directory, so
# Gradle checks every file again. The init script that replaces the build's
# repositories with deps/maven goes into the build context, for the
# Containerfile to COPY.
if [ -n "$GLOCKS" ]; then
  [[ "$GLOCKS" =~ ^[^@[:space:]]+@sha256:[a-f0-9]{64}$ ]] || die "build.gradle.lockfiles must be <repository>@sha256:<digest>, got '$GLOCKS'"
  [ -n "$GPATHS" ] || die "build.gradle.builds lists no build"
  ltmp=$(mktemp -d)
  crane export "$GLOCKS" - >"$ltmp/lockfiles.tar" || die "could not fetch the lockfile image $GLOCKS"
  # shellcheck disable=SC2086 # one build path per word
  gdir=$("$(dirname "$0")/gradle-lockfile.sh" unpack "$ltmp/lockfiles.tar" "$CTX/src" $GPATHS) || die "the lockfile image $GLOCKS was refused"
  GRADLE_DIR=$gdir
  rm -rf "$ltmp"
  cp "$(dirname "$0")/gradle-init.gradle" "$CTX/gradle-init.gradle"
  PREFETCH=$(printf '%s' "$PREFETCH" | jq -c --arg p "$gdir" \
    '(if type == "array" then . else [.] end) + [{type: "x-maven", path: $p}]') || die "build.prefetch is not JSON: '$PREFETCH'"
  echo "prefetch: the Gradle lockfile from $GLOCKS" >&2
fi
# '[]' (story L.2): every input is a pinned source (build.extraSources), so
# there is nothing to prefetch. Hermeto refuses an empty list ("at least one
# package must be defined", 0.64.0), so it does not run; the steps after this
# one still find a dependency SBOM (with no packages) and an environment file.
# Build tools from their signed release tarballs (ADR-003 decision 16, story
# D.2): the image's artifacts.lock.yaml, fetched by Hermeto's generic fetcher
# into hermeto-output/deps/generic/. check-image.sh rule 29 limits what it may
# hold; build.prefetch itself never names the generic fetcher (rule 6).
GENERIC_PATH=.hermeto-generic
if [ -f "$DIR/artifacts.lock.yaml" ]; then
  [ ! -e "$CTX/src/$GENERIC_PATH" ] || die "the upstream source already has $GENERIC_PATH; cannot place the generic lock there"
  mkdir "$CTX/src/$GENERIC_PATH"
  cp "$DIR/artifacts.lock.yaml" "$CTX/src/$GENERIC_PATH/artifacts.lock.yaml"
  PREFETCH=$(printf '%s' "$PREFETCH" | jq -c --arg p "$GENERIC_PATH" '(if type == "array" then . else [.] end) + [{type: "generic", path: $p}]') ||
    die "build.prefetch is not JSON: '$PREFETCH'"
fi

if printf '%s' "$PREFETCH" | jq -e '. == []' >/dev/null 2>&1; then
  mkdir -p "$CTX/hermeto-output"
  jq -n --arg name "$(basename "$DIR")" --arg created "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{
    spdxVersion: "SPDX-2.3", dataLicense: "CC0-1.0", SPDXID: "SPDXRef-DOCUMENT",
    name: ("prefetched dependencies of " + $name + ": none"),
    documentNamespace: ("https://github.com/stakater/hardened-images/prefetch/" + $name + "/" + $created),
    creationInfo: { created: $created, creators: ["Tool: scripts/prefetch.sh"] },
    packages: [], relationships: [] }' >"$CTX/hermeto-output/bom.json"
  : >"$CTX/hermeto.env"
  keep_vcs
  echo "prefetch: nothing to prefetch (build.prefetch is '[]'); empty dependency SBOM in $CTX/hermeto-output" >&2
  exit 0
fi

hermeto() { "$ENGINE" run --rm -v "$CTX:$CTX" -w "$CTX" "$HERMETO_IMAGE" "$@"; }

# SPDX, to match the image SBOM (ADR-008 §1). Hermeto's default is CycloneDX.
hermeto fetch-deps --source ./src --output ./hermeto-output --sbom-output-type spdx "$PREFETCH"
hermeto generate-env ./hermeto-output -o ./hermeto.env --for-output-dir "$IN_BUILD_DIR"
hermeto inject-files ./hermeto-output --for-output-dir "$IN_BUILD_DIR"

[ -s "$CTX/hermeto-output/bom.json" ] || die "Hermeto produced no dependency SBOM (hermeto-output/bom.json)"

# Everything prefetched must be readable by whoever runs the build. Hermeto
# keeps each file's mode as its package had it, and some Rust crates carry
# files only their owner may read (0640). Hermeto runs as root in its
# container, so on a CI runner those files could not be read when the build
# context is sent, and the build saw them empty (seen 2026-11-29: cargo
# refused the vendored crates, "the listed checksum ... has changed").
# Changed from inside a container, because the files may belong to root.
"$ENGINE" run --rm -v "$CTX:$CTX" --entrypoint chmod "$HERMETO_IMAGE" -R a+rX "$CTX/hermeto-output" ||
  die "could not make the prefetched dependencies readable"

# The source must not carry git metadata: keep_vcs moves it to src.git.
keep_vcs
echo "prefetch: dependencies and SBOM in $CTX/hermeto-output" >&2
