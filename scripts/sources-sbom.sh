#!/usr/bin/env bash
# The list of sources compiled into an image, for the CVE gate (story L.2,
# ADR-008 rev 4 and rev 6):
#   scripts/sources-sbom.sh images/<name> <output-file> [<source dir> [<archive dir>]]
#
# No scanner reads a package list out of a C/C++ shared object or a .beam
# file, so the image carries one: an SPDX 2.3 document. Its Containerfile
# copies it to /usr/share/<name>/sources.spdx.json, where trivy reads it in
# the image (by its purls) and scan-image.sh hands it to grype (by its CPEs).
# One package for each of:
#   - a build.extraSources entry marked compiledIn: true, with the entry's
#     purl and cpe when image.yaml declares them; otherwise its GitHub purl at
#     the pinned commit, which identifies the source but which no
#     vulnerability database matches (rev 4);
#   - the main source itself, when image.yaml declares upstream.purl or
#     upstream.cpe (rev 6, (a));
#   - each vendor.info file build.sourcesSbom.vendorInfo lists, read from
#     <source dir>: upstream's own record of code it vendors (Erlang/OTP's
#     pcre2, zstd, asmjit, ryu), with its name, version, licence and purl at
#     that version (rev 6, (b));
#   - each entry of upstream.sourceDist.lock, read from <archive dir> (the
#     archive check-source-dist.sh unpacked): a Hex entry as
#     pkg:hex/<package>@<version>, a git entry on GitHub as
#     pkg:github/<owner>/<repo>@<commit>; hex_core, erlang.mk's own Hex
#     client, which the archive does not carry, is not listed (rev 6, (c)).
# A listed vendor.info that is missing, or a lock that is, fails: the gate
# would otherwise pass without having seen them. Writes nothing when the
# image has none of these (SOURCES_LISTED, lib.sh).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

USAGE="usage: sources-sbom.sh images/<name> <output-file> [<source dir> [<archive dir>]]"
DIR=${1:?$USAGE}
OUT=${2:?$USAGE}
SRC=${3:-}
ARCHIVE=${4:-}
DIR=${DIR%/}
die() {
  echo "sources-sbom: $(basename "$DIR"): $*" >&2
  exit 1
}

JSON=$("$ENGINE" run --rm -i "$YQ_IMAGE" -o=json '.' <"$DIR/image.yaml") || {
  echo "sources-sbom: could not read $DIR/image.yaml (is $ENGINE running?)" >&2
  exit 1
}
if ! printf '%s' "$JSON" | jq -e "$SOURCES_LISTED" >/dev/null; then
  echo "sources-sbom: $DIR has no compiled-in source; nothing to write" >&2
  exit 0
fi

# Each source as {name, version, download, license, purl, cpe: [...]}, one
# JSON object a line.
entries=$(printf '%s' "$JSON" | jq -c '
  (.build.extraSources // [] | map(select(.compiledIn == true))[]
    | (.repo | sub("^https://github.com/"; "") | sub("\\.git$"; "")) as $gh
    | {name: ($gh | split("/") | last), version: (.version // .commit), download: ("git+" + .repo + "@" + .commit),
       license: "NOASSERTION", purl: (.purl // ("pkg:github/" + $gh + "@" + .commit)), cpe: [.cpe // empty] | flatten}),
  (select(.upstream.purl != null or .upstream.cpe != null) | .upstream
    | (.repo | sub("^https://github.com/"; "") | sub("\\.git$"; "")) as $gh
    | {name: ($gh | split("/") | last), version: .version, download: ("git+" + .repo + "@" + .commit),
       license: (.license // "NOASSERTION"), purl: (.purl // ("pkg:github/" + $gh + "@" + .commit)), cpe: [.cpe // empty] | flatten})')

vendor=$(printf '%s' "$JSON" | jq -r '(.build.sourcesSbom.vendorInfo // [])[]')
if [ -n "$vendor" ]; then
  [ -n "$SRC" ] && [ -d "$SRC" ] || die "build.sourcesSbom.vendorInfo needs the source directory (the third argument)"
  while IFS= read -r vi; do
    [ -f "$SRC/$vi" ] || die "build.sourcesSbom.vendorInfo lists $vi, which is not in the source"
    # vendor.info is JSON after a header of // comment lines.
    e=$(grep -v '^[[:space:]]*//' "$SRC/$vi" | jq -c --arg vi "$vi" '
      if type == "array" and length > 0 then .[] else error("\($vi): not a list of packages") end
      | if (.name // "") == "" or (.versionInfo // "") == "" or (.purl // "") == "" then error("\($vi): \(.ID // "an entry") needs name, versionInfo and purl") else . end
      | {name, version: .versionInfo, download: (.downloadLocation // "NOASSERTION"), license: (.licenseDeclared // "NOASSERTION"),
         purl: ((.purl | sub("@.*$"; "")) + "@" + .versionInfo), cpe: []}') || die "could not read $vi as upstream's vendor.info"
    entries="$entries"$'\n'"$e"
  done <<<"$vendor"
fi

lock=$(printf '%s' "$JSON" | jq -r '.upstream.sourceDist.lock // ""')
if [ -n "$lock" ]; then
  [ -n "$ARCHIVE" ] && [ -f "$ARCHIVE/$lock" ] || die "upstream.sourceDist.lock is $lock, but there is no unpacked archive with it (the fourth argument)"
  e=$(awk '
    $1 ~ /^dep_[a-z0-9_]+$/ && $2 == ":=" && ($3 == "hex" || $3 == "git") { n = substr($1, 5); m[n] = $3; a[n] = $4; b[n] = $5; order[++k] = n }
    END { for (i = 1; i <= k; i++) { n = order[i]; print n "\t" m[n] "\t" a[n] "\t" b[n] } }' "$ARCHIVE/$lock" |
    while IFS=$'\t' read -r n m a b; do
      [ "$n" != hex_core ] || continue
      if [ "$m" = hex ]; then
        pkg=${b:-$n}
        jq -cn --arg n "$pkg" --arg v "$a" '{name: $n, version: $v, download: ("https://repo.hex.pm/tarballs/" + $n + "-" + $v + ".tar"), license: "NOASSERTION", purl: ("pkg:hex/" + $n + "@" + $v), cpe: []}'
      else
        gh=$(printf '%s' "$a" | sed -nE 's#^https://github\.com/([^/]+/[^/]+)$#\1#p' | sed 's/\.git$//')
        [ -n "$gh" ] || {
          echo "sources-sbom: $lock: the git entry $n is not on GitHub ($a): no purl for it" >&2
          exit 1
        }
        jq -cn --arg n "$n" --arg gh "$gh" --arg c "$b" --arg u "$a" '{name: $n, version: $c, download: ("git+" + $u + "@" + $c), license: "NOASSERTION", purl: ("pkg:github/" + $gh + "@" + $c), cpe: []}'
      fi
    done) || die "could not read $lock"
  entries="$entries"$'\n'"$e"
fi

printf '%s\n' "$entries" | jq -s --arg name "$(basename "$DIR")" --arg created "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
  map(select(. != null)) | {
  spdxVersion: "SPDX-2.3", dataLicense: "CC0-1.0", SPDXID: "SPDXRef-DOCUMENT",
  name: ("sources compiled into " + $name),
  documentNamespace: ("https://github.com/stakater/hardened-images/sources/" + $name + "/" + $created),
  creationInfo: { created: $created, creators: ["Tool: scripts/sources-sbom.sh"] },
  packages: [ to_entries[] | .key as $i | .value | {
        SPDXID: ("SPDXRef-Source-" + ($i | tostring)),
        name, versionInfo: .version, downloadLocation: .download,
        filesAnalyzed: false,
        licenseConcluded: "NOASSERTION", licenseDeclared: .license, copyrightText: "NOASSERTION",
        externalRefs: (
          [ { referenceCategory: "PACKAGE-MANAGER", referenceType: "purl", referenceLocator: .purl } ]
          + [ .cpe[] | { referenceCategory: "SECURITY", referenceType: "cpe23Type", referenceLocator: . } ] )
      } ],
  relationships: []
}' >"$OUT"
echo "sources-sbom: $(jq '.packages | length' "$OUT") compiled-in sources listed in $OUT" >&2
