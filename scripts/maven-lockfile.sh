#!/usr/bin/env bash
# Write an image's Maven lockfiles (story L.3, ADR-003 decision 10 a):
#   scripts/maven-lockfile.sh images/<name> <out-dir>
#   scripts/maven-lockfile.sh check <dir>
#
# The first form fetches the image's source at its pinned commit with its
# patches (scripts/fetch-source.sh), except earlier lockfile patches
# (patches/*-maven-lockfile-*.patch), and runs chains-project/maven-lockfile
# there with the arguments in image.yaml build.maven.args. Repositories:
# Red Hat's GA repository first, then Maven Central. It writes to <out-dir>:
#   patches/NNNN-maven-lockfile-<module>.patch  one per lockfile.json, to commit
#   deviations.yaml                             their image.yaml entries
#   summary.txt                                 counts, sizes, time, hosts
# The patches are what the tool wrote, never edited. -Dreduced=false keeps
# the versions that lose a conflict, whose POMs an offline Maven still reads.
#
# The second form fails if any lockfile.json under <dir> has an artifact
# without a resolved URL or a checksum. maven-lockfile writes "" when no
# repository answered (README), and Hermeto then stops on an empty URL.
#
# Uses the network: run by .github/workflows/maven-lockfile.yaml, never in a
# build. The tool is the Central release of MAVEN_LOCKFILE_VERSION (a
# release on Central cannot be replaced); its tag must still point at
# MAVEN_LOCKFILE_COMMIT. Maven and the JDK are MAVEN_IMAGE's.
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

if [ "${1:-}" = check ]; then
  check "${2:?usage: maven-lockfile.sh check <dir>}"
  exit 0
fi

DIR=${1:?usage: maven-lockfile.sh images/<name> <out-dir>}
OUT=${2:?usage: maven-lockfile.sh images/<name> <out-dir>}
DIR=${DIR%/}
[ -f "$DIR/image.yaml" ] || die "missing $DIR/image.yaml"
if ! [[ "${MAVEN_LOCKFILE_COMMIT:-}" =~ ^[a-f0-9]{40}$ ]] || [ -z "${MAVEN_LOCKFILE_VERSION:-}" ]; then
  die "tools.env must pin MAVEN_LOCKFILE_VERSION and MAVEN_LOCKFILE_COMMIT (40 hex)"
fi
tagged=$(git ls-remote https://github.com/chains-project/maven-lockfile "refs/tags/$MAVEN_LOCKFILE_VERSION" | awk '{ print $1 }')
[ "$tagged" = "$MAVEN_LOCKFILE_COMMIT" ] ||
  die "tag $MAVEN_LOCKFILE_VERSION points to '$tagged', not the pinned $MAVEN_LOCKFILE_COMMIT"
args=$("$ENGINE" run --rm -i "$YQ_IMAGE" '(.build.maven.args // []) | .[]' <"$DIR/image.yaml") ||
  die "could not read $DIR/image.yaml"
[ -n "$args" ] || die "$DIR/image.yaml has no build.maven.args (the modules and flags of the build)"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$OUT/patches"
start=$SECONDS

# The image, without its earlier lockfiles: those are what this replaces.
cp -R "$DIR" "$WORK/img"
rm -f "$WORK/img"/patches/*-maven-lockfile-*.patch
"$(dirname "$0")/fetch-source.sh" "$WORK/img" "$WORK/src"
# A baseline commit of the patched source, so the patches hold the lockfiles only.
git -C "$WORK/src" -c user.name=factory -c user.email=factory@invalid add -A
git -C "$WORK/src" -c user.name=factory -c user.email=factory@invalid commit -q -m patched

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
echo "maven-lockfile: generating for $DIR (maven-lockfile $MAVEN_LOCKFILE_VERSION, ${mvn_args[*]})" >&2
"$ENGINE" run --rm --platform linux/amd64 -u 0 -w /src \
  -v "$WORK/src:/src" -v "$WORK/settings.xml:/settings.xml:ro" \
  "$MAVEN_IMAGE" mvn -B -ntp -s /settings.xml -Dmaven.repo.local=/tmp/m2 \
  "io.github.chains-project:maven-lockfile:${MAVEN_LOCKFILE_VERSION#v}:generate" \
  -Dreduced=false -DincludeMavenPlugins=true -DchecksumAlgorithm=SHA-256 "${mvn_args[@]}" >&2 ||
  die "maven-lockfile failed"
gen_seconds=$((SECONDS - start))

locks=$(cd "$WORK/src" && find . -name lockfile.json -not -path '*/node_modules/*' | sed 's|^\./||' | sort)
[ -n "$locks" ] || die "maven-lockfile wrote no lockfile.json"
# Copy them out first, so a failed check still leaves them to read.
while IFS= read -r l; do mkdir -p "$OUT/lockfiles/$(dirname "$l")" && cp "$WORK/src/$l" "$OUT/lockfiles/$l"; done <<<"$locks"

n=100
: >"$OUT/deviations.yaml"
while IFS= read -r l; do
  m=$(dirname "$l")
  slug=root
  [ "$m" = . ] || slug=$(echo "$m" | tr '/' '-')
  p=$(printf '%04d-maven-lockfile-%s.patch' "$n" "$slug")
  git -C "$WORK/src" add -N -- "$l"
  git -C "$WORK/src" diff -- "$l" >"$OUT/patches/$p"
  printf '  - patch: patches/%s\n    kind: lockfile\n    reason: Maven lockfile of module %s, written by scripts/maven-lockfile.sh (maven-lockfile %s)\n    upstreamPR: none; Keycloak does not use maven-lockfile\n' \
    "$p" "$m" "$MAVEN_LOCKFILE_VERSION" >>"$OUT/deviations.yaml"
  n=$((n + 1))
done <<<"$locks"

urls=$(cd "$OUT/lockfiles" && find . -name lockfile.json -exec jq -r '.. | objects | .resolved? // empty' {} + | sort -u)
{
  echo "image: $DIR"
  echo "maven-lockfile: $MAVEN_LOCKFILE_VERSION ($MAVEN_LOCKFILE_COMMIT)"
  echo "maven image: $MAVEN_IMAGE"
  echo "arguments: ${mvn_args[*]}"
  echo "generation seconds: $gen_seconds"
  echo "lockfiles: $(printf '%s\n' "$locks" | wc -l | tr -d ' ')"
  echo "lockfile bytes: $(find "$OUT/lockfiles" -name lockfile.json -exec cat {} + | wc -c | tr -d ' ')"
  echo "patch bytes, largest: $(find "$OUT/patches" -name '*.patch' -exec wc -c {} + | awk '$2 != "total" { print $1 }' | sort -n | tail -n 1)"
  echo "distinct URLs: $(printf '%s\n' "$urls" | grep -c . || true)"
  echo "URLs by host:"
  printf '%s\n' "$urls" | awk -F/ 'NF > 2 { print $3 }' | sort | uniq -c
  echo "redhat- versions among them: $(printf '%s\n' "$urls" | grep -c 'redhat-' || true)"
} | tee "$OUT/summary.txt" >&2

check "$OUT/lockfiles"
echo "maven-lockfile: wrote $OUT/patches, $OUT/deviations.yaml and $OUT/summary.txt" >&2
