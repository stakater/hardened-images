#!/usr/bin/env bash
# Write an image's alignment to Red Hat's from-source builds of its Maven
# dependencies (ADR-003 decision 18, story L.3):
#   scripts/maven-align.sh images/<name>
#
# The image's kind: alignment deviation names the patch and alignedTo, the
# root POM Red Hat published for its build of the same release (for Keycloak,
# org.keycloak:keycloak-parent:26.6.9.redhat-00002 in Red Hat's GA Maven
# repository, no login). For every pom.xml of upstream's source at the pinned
# commit whose module Red Hat published at that version, it takes from
# Red Hat's POM:
#   - *.version properties, the parent's version, and literal <version>s of
#     dependencies and plugins, where Red Hat's value is a redhat- build;
#   - the Quarkus platform BOM import's groupId (com.redhat.quarkus.platform);
#   - managed dependencies Red Hat added, with literal versions, in the root.
# Never Keycloak's own artifacts (org.keycloak, keycloak.* properties), its
# own version, or Red Hat's names (archive prefix, build name): those are not
# versions of a dependency, or not literal. Everything else of Red Hat's POM
# (formatting, removed repositories) is left as upstream has it.
#
# Uses the network (git, Red Hat's Maven repository). Writes the patch, then
# runs fetch-source.sh on the image, which checks the patch as it would for a
# build. RH_MAVEN_REPO overrides the repository (tests use a file:// one).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

DIR=${1:?usage: maven-align.sh images/<name>}
DIR=${DIR%/}
RH_MAVEN_REPO=${RH_MAVEN_REPO:-https://maven.repository.redhat.com/ga}

die() {
  echo "maven-align: $*" >&2
  exit 1
}

[ -f "$DIR/image.yaml" ] || die "missing $DIR/image.yaml"
dev=$("$ENGINE" run --rm -i "$YQ_IMAGE" -o=json '[(.deviations // [])[] | select(.kind == "alignment")]' <"$DIR/image.yaml") ||
  die "could not read $DIR/image.yaml"
[ "$(jq 'length' <<<"$dev")" = 1 ] || die "$DIR/image.yaml must have exactly one kind: alignment deviation"
PATCH=$(jq -r '.[0].patch // ""' <<<"$dev")
ALIGNED=$(jq -r '.[0].alignedTo // ""' <<<"$dev")
[[ "$PATCH" =~ ^patches/[^/]+\.patch$ ]] || die "the alignment deviation needs patch: patches/<name>.patch"
[[ "$ALIGNED" =~ ^[^:]+:[^:]+:[^:]*redhat-[^:]*$ ]] || die "the alignment deviation needs alignedTo: <groupId>:<artifactId>:<redhat version>"
RHV=${ALIGNED##*:}

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
SKIP_PATCHES=1 "$(dirname "$0")/fetch-source.sh" "$DIR" "$WORK/src"

# A module's groupId:artifactId (the groupId may be inherited from the parent).
# shellcheck disable=SC2016 # an awk program: $0 is awk's
GA_AWK='
/<parent>/ { p = 1 } /<\/parent>/ { p = 0; next }
p && /<groupId>/ && pg == "" { pg = $0 }
!p && /<groupId>/ && g == "" { g = $0 }
!p && /<artifactId>/ { a = $0; exit }
END { x = (g != "") ? g : pg; gsub(/.*<groupId>|<\/groupId>.*/, "", x); gsub(/.*<artifactId>|<\/artifactId>.*/, "", a); print x ":" a }'
ALIGN_AWK=$(
  cat <<'AWK'
function val(l) { sub(/^[^>]*>/, "", l); sub(/<.*$/, "", l); return l }
function tag(l) { sub(/^[ \t]*</, "", l); sub(/>.*$/, "", l); return l }
function setval(l, v,   pre, post) { pre = l; sub(/>[^<]*<\/.*$/, ">", pre); post = l; sub(/^[^>]*>[^<]*/, "", post); return pre v post }
function lit(v) { return v != "" && v !~ /\$\{/ }
function open_block(t) { d++; bt[d] = t; bg[d] = ""; ba[d] = ""; bv[d] = ""; bty[d] = ""; bgl[d] = 0; bvl[d] = 0; bdm[d] = indm }
# One line of either file: track properties, dependencyManagement and blocks.
function scan(l, n,   t) {
  if (l ~ /<properties>/) inprops = 1
  if (l ~ /<\/properties>/) inprops = 0
  if (l ~ /<dependencyManagement>/) indm = 1
  if (l ~ /<\/dependencyManagement>/) indm = 0
  if (l ~ /<(dependency|plugin|parent|extension)>/) { t = l; sub(/^[ \t]*</, "", t); sub(/>.*$/, "", t); open_block(t); return }
  if (d > 0 && l ~ /<groupId>/) { bg[d] = val(l); bgl[d] = n; return }
  if (d > 0 && l ~ /<artifactId>/) { ba[d] = val(l); return }
  if (d > 0 && l ~ /^[ \t]*<version>/) { bv[d] = val(l); bvl[d] = n; return }
  if (d > 0 && l ~ /<type>/) { bty[d] = val(l); return }
  if (d > 0 && l ~ /<\/(dependency|plugin|parent|extension)>/) { close_block(); d--; return }
  if (inprops && d == 0 && l ~ /^[ \t]*<[A-Za-z0-9_.-]+>[^<]*<\/[A-Za-z0-9_.-]+>/) prop_line(tag(l), val(l), n)
}
function close_block(   k) {
  k = bg[d] ":" ba[d]
  if (file == 1) {
    if (lit(bv[d])) { rhver[bt[d] ":" k] = bv[d]; if (bdm[d] && bt[d] == "dependency") { nrdm++; rdm[nrdm] = k ":" bv[d] ":" bty[d] } }
    if (bdm[d] && k == "com.redhat.quarkus.platform:quarkus-bom") rhswap = 1
    return
  }
  if (file == 2) { if (bdm[d]) updm[k] = 1; return }
  if (bg[d] ~ /^org\.keycloak/ || !lit(bv[d])) {
    if (bdm[d] && k == "io.quarkus.platform:quarkus-bom" && rhswap) { r = line[bgl[d]]; sub(/io\.quarkus\.platform/, "com.redhat.quarkus.platform", r); repl[bgl[d]] = r }
    return
  }
  v = rhver[bt[d] ":" k]
  if (v ~ /redhat-/ && v != bv[d]) repl[bvl[d]] = setval(line[bvl[d]], v)
}
function prop_line(name, v, n,   r) {
  if (file == 1) { rhprop[name] = v; return }
  if (file != 3) return
  r = rhprop[name]
  if (name ~ /\.version$/ && name !~ /^keycloak\./ && lit(v) && r ~ /redhat-/ && r !~ /\$\{/ && r != v && r != OWN) repl[n] = setval(line[n], r)
}
FNR == 1 { file++; d = 0; inprops = 0; indm = 0 }
{ if (file == 3) line[FNR] = $0; scan($0, FNR); if (file == 3 && indm && !dmdeps && $0 ~ /<dependencies>/) { dmdeps = FNR } }
END {
  nadd = 0
  if (dmdeps) for (j = 1; j <= nrdm; j++) { split(rdm[j], f, ":"); if (!((f[1] ":" f[2]) in updm) && f[1] !~ /^org\.keycloak/) nadd++ }
  nrepl = 0; for (i in repl) nrepl++
  if (nrepl + nadd == 0) exit 3
  for (i = 1; i <= FNR; i++) {
    print (i in repl) ? repl[i] : line[i]
    if (i == dmdeps) for (j = 1; j <= nrdm; j++) {
      split(rdm[j], f, ":")
      if ((f[1] ":" f[2]) in updm || f[1] ~ /^org\.keycloak/) continue
      print "            <dependency>"
      print "                <groupId>" f[1] "</groupId>"
      print "                <artifactId>" f[2] "</artifactId>"
      print "                <version>" f[3] "</version>"
      if (f[4] != "") print "                <type>" f[4] "</type>"
      print "            </dependency>"
    }
  }
}
AWK
)

compared=0 changed=0
while IFS= read -r pom; do
  ga=$(awk "$GA_AWK" "$WORK/src/$pom")
  g=${ga%%:*} a=${ga#*:}
  curl -fsS -o "$WORK/rh.pom" "$RH_MAVEN_REPO/${g//.//}/$a/$RHV/$a-$RHV.pom" 2>/dev/null || continue
  compared=$((compared + 1))
  status=0
  awk -v OWN="$RHV" "$ALIGN_AWK" "$WORK/rh.pom" "$WORK/src/$pom" "$WORK/src/$pom" >"$WORK/new" || status=$?
  [ "$status" = 3 ] && continue
  [ "$status" = 0 ] || die "could not align $pom"
  # Keep upstream's file ending: awk ends every line with a newline.
  if [ -n "$(tail -c 1 "$WORK/src/$pom")" ]; then printf '%s' "$(cat "$WORK/new")" >"$WORK/src/$pom"; else cat "$WORK/new" >"$WORK/src/$pom"; fi
  changed=$((changed + 1))
done <<<"$(cd "$WORK/src" && find . -name pom.xml -not -path '*/node_modules/*' -not -path '*/target/*' | sed 's|^\./||' | sort)"
[ "$compared" -gt 0 ] || die "Red Hat's repository has no POM of this source at $RHV"
[ "$changed" -gt 0 ] || die "nothing to align: upstream's POMs already have Red Hat's versions"

mkdir -p "$DIR/patches"
git -C "$WORK/src" diff >"$DIR/$PATCH"
echo "maven-align: $compared POMs compared with Red Hat's $RHV, $changed changed; wrote $DIR/$PATCH" >&2
# The patch must pass the check every build makes.
"$(dirname "$0")/fetch-source.sh" "$DIR" "$WORK/check" >/dev/null
echo "maven-align: $DIR/$PATCH passes fetch-source's pom.xml check" >&2
