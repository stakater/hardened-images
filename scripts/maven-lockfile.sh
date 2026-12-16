#!/usr/bin/env bash
# Write an image's Maven lockfiles (story L.3, ADR-003 decision 18):
#   scripts/maven-lockfile.sh images/<name> <out-dir>
#   scripts/maven-lockfile.sh check <dir>
#   scripts/maven-lockfile.sh reactor <dir>
#   scripts/maven-lockfile.sh unpack <lockfiles.tar> <source-dir>
#
# The first form fetches the image's source at its pinned commit with its
# patches (scripts/fetch-source.sh) and runs chains-project/maven-lockfile
# there with the arguments in image.yaml build.maven.args. Repositories:
# Red Hat's GA repository first, then Maven Central. -Dreduced=false keeps
# the versions that lose a conflict, whose POMs an offline Maven still reads.
# Then the reactor form, then the check form, and it writes to <out-dir>:
#   lockfiles/<module>/lockfile.json   what the tool wrote, less the reactor
#   lockfiles.tar.gz                   the same, one file, with PROVENANCE.json
#   summary.txt                        counts, sizes, time, hosts
# With MAVEN_LOCKFILE_PUSH=<repository> it pushes lockfiles.tar.gz as the
# one layer of an OCI image, tagged <upstream version>-<MAVEN_LOCKFILE_RUN, or
# the time> (a tag never used before), and writes its digest reference to
# <out-dir>/reference: that, in image.yaml
# build.maven.lockfiles, is what scripts/prefetch.sh fetches. Lockfiles are
# not kept in git (owner, 2026-12-14): 157 MB for Keycloak.
#
# The check form fails if any lockfile.json under <dir> has an artifact
# without a resolved URL or a checksum. maven-lockfile writes "" when no
# repository answered (README), and Hermeto then stops on an empty URL.
#
# The reactor form removes, from every lockfile.json under <dir>, the
# dependencies that are modules of the reactor being locked (their
# groupId:artifactId:version is one of the lockfiles' own). What such a
# module depends on stays, in its place: this module's resolution of it may
# differ from the module's own lockfile. maven-lockfile
# records them with an empty checksum on purpose (its issue #1650), and they
# have no URL when the release is not published (Keycloak 26.6.9); they must
# come from the reactor anyway, never from a repository (invariant 1). The
# list comes from the lockfiles, never by hand.
#
# The unpack form is scripts/prefetch.sh's, after it fetched the lockfile
# image by digest: the tar may hold only lockfile.json files and
# PROVENANCE.json, as plain files at relative paths; every lockfile must pass
# the check; each must belong to a module of <source-dir> that has a pom.xml
# and no lockfile.json. It writes one lockfile, <source-dir>/.hermeto-maven/
# lockfile.json, that names every URL of them all once, and prints that
# directory. Hermeto only flattens a lockfile into the artifacts to fetch, but
# fetches per lockfile: Keycloak's 49 ask 36,392 times for 1,961 files. Two
# different checksums for one URL fail. Maven Central's URLs become Google's
# public mirror of it: Central answers a burst of about a hundred requests with
# 404 and Retry-After of 24 hours (seen in CI and here, 2026-12-16). The
# lockfile's checksum, from Central, still decides what is accepted.
#
# The first form uses the network: run by
# .github/workflows/maven-lockfile.yaml, never in a build. The tool is
# MAVEN_LOCKFILE_IMAGE, our patched maven-lockfile with the JDK and Maven it
# runs in (tools/maven-lockfile/), under a version Maven Central does not have,
# so only that build can run.
set -euo pipefail

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

die() {
  echo "maven-lockfile: $*" >&2
  exit 1
}

check() {
  local f bad n=0
  while IFS= read -r f; do
    n=$((n + 1))
    # Every artifact entry (coordinates and a checksumAlgorithm) except the
    # module's own POM (it has a relativePath) must name a URL and a checksum.
    # metaData.config has a checksumAlgorithm too, and no coordinates.
    bad=$(jq -r '[.. | objects | select(has("groupId") and has("checksumAlgorithm") and (has("relativePath") | not))
        | select((.resolved // "") == "" or (.checksum // "") == "")
        | "\(.groupId // "?"):\(.artifactId // "?"):\(.version // "?")"] | unique | .[]' "$f") ||
      die "$f is not a lockfile"
    [ -z "$bad" ] || die "$f has an artifact without a resolved URL or checksum: $(printf '%s ' "$bad")"
  done < <(find "$1" -name lockfile.json -not -path '*/node_modules/*' | sort)
  [ "$n" -gt 0 ] || die "no lockfile.json under $1"
  echo "maven-lockfile: $n lockfiles; every artifact has a URL and a checksum" >&2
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

reactor() {
  local f gavs
  gavs=$(find "$1" -name lockfile.json -not -path '*/node_modules/*' -exec jq -c '"\(.groupId):\(.artifactId):\(.version)"' {} + | jq -sc 'unique')
  [ "$gavs" != "[]" ] || die "no lockfile.json under $1"
  while IFS= read -r f; do
    jq -c --argjson r "$gavs" '
      def own: type == "object" and has("groupId") and has("artifactId") and has("version")
        and ("\(.groupId):\(.artifactId):\(.version)" | IN($r[]));
      # A module of the reactor gives way to what it depends on, in its place.
      def drop: if type == "array" then [ .[] | if own then ((.children // []) | drop | .[]) else drop end ]
        elif type == "object" then map_values(drop) else . end;
      drop' "$f" >"$f.new" && mv "$f.new" "$f"
  done < <(find "$1" -name lockfile.json -not -path '*/node_modules/*')
  echo "maven-lockfile: dropped the reactor's own modules ($(jq 'length' <<<"$gavs") GAVs) from its lockfiles" >&2
}

CENTRAL_MIRROR=https://maven-central.storage-download.googleapis.com/maven2/
unpack() {
  local tar=$1 src=$2 t names bad m out=.hermeto-maven
  t=$(mktemp -d)
  names=$(tar -tf "$tar") || die "$tar is not a tar archive"
  bad=$(printf '%s\n' "$names" | sed 's|^\./||' | grep -vE '^$|/$|^PROVENANCE\.json$|^([A-Za-z0-9._-]+/)*lockfile\.json$' || true)
  bad="$bad$(printf '%s\n' "$names" | grep -E '(^|/)\.\.(/|$)|^/' || true)"
  [ -z "$bad" ] || die "the lockfile image holds more than lockfiles: $(printf '%s ' "$bad")"
  bad=$(tar -tvf "$tar" | grep -vE '^[-d]' || true)
  [ -z "$bad" ] || die "the lockfile image holds something other than plain files: $bad"
  tar -xf "$tar" -C "$t" || die "could not unpack $tar"
  check "$t"
  while IFS= read -r m; do
    [ -f "$src/$m/pom.xml" ] || die "a lockfile for $m, but the source has no module $m (no $m/pom.xml)"
    [ ! -e "$src/$m/lockfile.json" ] || die "the source already has $m/lockfile.json"
  done < <(cd "$t" && find . -name lockfile.json | sed 's|^\./||; s|/\{0,1\}lockfile\.json$||; s|^$|.|' | LC_ALL=C sort)
  [ ! -e "$src/$out" ] || die "the source already has $out"
  mkdir "$src/$out"
  # Per file first, so Keycloak's 97 MB are never in memory together. The
  # artifacts are those check looks at; the topmost module names the result.
  find "$t" -name lockfile.json | LC_ALL=C sort | while IFS= read -r m; do
    jq -c '[.. | objects | select(has("groupId") and has("checksumAlgorithm") and (has("relativePath") | not) and has("resolved"))
      | {groupId, artifactId, version, checksumAlgorithm, checksum, resolved}] | unique | .[]' "$m" || die "$m is not a lockfile"
  done | LC_ALL=C sort -u | jq -s . >"$t/artifacts.json"
  bad=$(jq -r 'group_by(.resolved) | map(select(length > 1) | .[0].resolved) | join(" ")' "$t/artifacts.json")
  [ -z "$bad" ] || die "the lockfiles give different checksums or names for $bad"
  m=$(find "$t" -name lockfile.json | awk '{ print gsub("/", "/"), $0 }' | LC_ALL=C sort -k1,1n -k2 | sed -n '1s/^[0-9]* //p')
  jq --arg mirror "$CENTRAL_MIRROR" '{groupId, artifactId, version, pom: {}, mavenPlugins: [],
      dependencies: ($a[0] | map(.resolved |= sub("^https://repo\\.maven\\.apache\\.org/maven2/"; $mirror)))}' --slurpfile a "$t/artifacts.json" "$m" >"$src/$out/lockfile.json"
  echo "maven-lockfile: merged into one: $(jq '.dependencies | length' "$src/$out/lockfile.json") artifacts" >&2
  echo "$out"
  [ ! -f "$t/PROVENANCE.json" ] || echo "maven-lockfile: provenance: $(jq -c . "$t/PROVENANCE.json")" >&2
  rm -rf "$t"
}

if [ "${1:-}" = unpack ]; then
  unpack "${2:?usage: maven-lockfile.sh unpack <lockfiles.tar> <source-dir>}" "${3:?usage: maven-lockfile.sh unpack <lockfiles.tar> <source-dir>}"
  exit 0
fi
if [ "${1:-}" = reactor ]; then
  reactor "${2:?usage: maven-lockfile.sh reactor <dir>}"
  exit 0
fi
if [ "${1:-}" = check ]; then
  check "${2:?usage: maven-lockfile.sh check <dir>}"
  exit 0
fi

DIR=${1:?usage: maven-lockfile.sh images/<name> <out-dir>}
OUT=${2:?usage: maven-lockfile.sh images/<name> <out-dir>}
DIR=${DIR%/}
[ -f "$DIR/image.yaml" ] || die "missing $DIR/image.yaml"
[ -n "${MAVEN_LOCKFILE_IMAGE:-}" ] || die "tools.env must pin MAVEN_LOCKFILE_IMAGE"
args=$("$ENGINE" run --rm -i "$YQ_IMAGE" '(.build.maven.args // []) | .[]' <"$DIR/image.yaml") ||
  die "could not read $DIR/image.yaml"
[ -n "$args" ] || die "$DIR/image.yaml has no build.maven.args (the modules and flags of the build)"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$OUT"
start=$SECONDS
push_ref=""
if [ -n "${MAVEN_LOCKFILE_PUSH:-}" ]; then
  [[ "$MAVEN_LOCKFILE_PUSH" =~ ^[a-z0-9.-]+(:[0-9]+)?/[a-z0-9._/-]+$ ]] ||
    die "MAVEN_LOCKFILE_PUSH must be a repository (no tag, no digest), got '$MAVEN_LOCKFILE_PUSH'"
  version=$("$ENGINE" run --rm -i "$YQ_IMAGE" '.upstream.version' <"$DIR/image.yaml")
  tag="${version}-${MAVEN_LOCKFILE_RUN:-$(date -u +%Y%m%d%H%M%S)}"
  # Before an hour of generation: a used tag is never written again.
  "$(dirname "$0")/assert-tag-free.sh" "$MAVEN_LOCKFILE_PUSH" "$tag"
  push_ref="$MAVEN_LOCKFILE_PUSH:$tag"
fi

"$(dirname "$0")/fetch-source.sh" "$DIR" "$WORK/src"

cat >"$WORK/settings.xml" <<'EOF'
<settings>
  <profiles>
    <profile>
      <id>repositories</id>
      <repositories>
        <repository><id>redhat-ga</id><url>https://maven.repository.redhat.com/ga</url><snapshots><enabled>false</enabled></snapshots></repository>
        <repository><id>central</id><url>https://repo.maven.apache.org/maven2</url><snapshots><enabled>false</enabled></snapshots></repository>
      </repositories>
      <pluginRepositories>
        <pluginRepository><id>redhat-ga</id><url>https://maven.repository.redhat.com/ga</url><snapshots><enabled>false</enabled></snapshots></pluginRepository>
        <pluginRepository><id>central</id><url>https://repo.maven.apache.org/maven2</url><snapshots><enabled>false</enabled></snapshots></pluginRepository>
      </pluginRepositories>
    </profile>
  </profiles>
  <activeProfiles><activeProfile>repositories</activeProfile></activeProfiles>
</settings>
EOF

mvn_args=()
while IFS= read -r a; do mvn_args+=("$a"); done <<<"$args"
echo "maven-lockfile: generating for $DIR ($MAVEN_LOCKFILE_IMAGE, ${mvn_args[*]})" >&2
# The patched plugin is in the image's own local repository; Maven needs it
# writable. There is one -stakater- version in it.
# shellcheck disable=SC2016 # expanded inside the container
run_tool='cp -r /opt/maven-lockfile/repository /tmp/m2 &&
  v=$(cd /tmp/m2/io/github/chains-project/maven-lockfile && ls -d *-stakater-*) &&
  exec mvn -B -ntp -s /settings.xml -Dmaven.repo.local=/tmp/m2 \
    "io.github.chains-project:maven-lockfile:$v:generate" \
    -Dreduced=false -DincludeMavenPlugins=true -DchecksumAlgorithm=SHA-256 "$@"'
"$ENGINE" run --rm --platform linux/amd64 -u 0 -w /src \
  -v "$WORK/src:/src" -v "$WORK/settings.xml:/settings.xml:ro" \
  "$MAVEN_LOCKFILE_IMAGE" sh -c "$run_tool" sh "${mvn_args[@]}" >&2 ||
  die "maven-lockfile failed"
gen_seconds=$((SECONDS - start))

locks=$(cd "$WORK/src" && find . -name lockfile.json -not -path '*/node_modules/*' | sed 's|^\./||' | sort)
[ -n "$locks" ] || die "maven-lockfile wrote no lockfile.json"
# Copy them out first, so a failed check still leaves them to read.
while IFS= read -r l; do mkdir -p "$OUT/lockfiles/$(dirname "$l")" && cp "$WORK/src/$l" "$OUT/lockfiles/$l"; done <<<"$locks"

reactor "$OUT/lockfiles"
urls=$(cd "$OUT/lockfiles" && find . -name lockfile.json -exec jq -r '.. | objects | .resolved? // empty' {} + | sort -u)
{
  echo "image: $DIR"
  echo "maven-lockfile: $MAVEN_LOCKFILE_IMAGE"
  echo "arguments: ${mvn_args[*]}"
  echo "generation seconds: $gen_seconds"
  echo "lockfiles: $(printf '%s\n' "$locks" | wc -l | tr -d ' ')"
  echo "lockfile bytes: $(find "$OUT/lockfiles" -name lockfile.json -exec cat {} + | wc -c | tr -d ' ')"
  echo "distinct URLs: $(printf '%s\n' "$urls" | grep -c . || true)"
  echo "URLs by host:"
  printf '%s\n' "$urls" | awk -F/ 'NF > 2 { print $3 }' | sort | uniq -c
  echo "redhat- versions among them: $(printf '%s\n' "$urls" | grep -c 'redhat-' || true)"
} | tee "$OUT/summary.txt" >&2

check "$OUT/lockfiles"

# One file, the same bytes for the same lockfiles: sorted, no owners, no times.
commit=$("$ENGINE" run --rm -i "$YQ_IMAGE" '.upstream.commit' <"$DIR/image.yaml")
jq -n --arg image "$(basename "$DIR")" --arg commit "$commit" --arg tool "$MAVEN_LOCKFILE_IMAGE" \
  --arg args "${mvn_args[*]}" \
  --arg run "${RUN_URL:-local}" '{ image: $image, upstreamCommit: $commit, generator: "scripts/maven-lockfile.sh",
    mavenLockfile: $tool, arguments: $args, run: $run }' \
  >"$OUT/lockfiles/PROVENANCE.json"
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
