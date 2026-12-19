#!/usr/bin/env bash
# The list of sources compiled into an image, for the CVE gate (story L.2,
# ADR-008 rev 4):
#   scripts/sources-sbom.sh images/<name> <output-file>
#
# No scanner reads a package list out of a C/C++ shared object, so the image
# carries one: an SPDX 2.3 document with one package per build.extraSources
# entry marked compiledIn: true. Its Containerfile copies it to
# /usr/share/<name>/sources.spdx.json, where trivy reads it in the image (by
# its pkg:conan purls) and scan-image.sh hands it to grype (by its CPEs).
# Each package gets the entry's purl and cpe when image.yaml declares them;
# otherwise its GitHub purl at the pinned commit, which identifies the source
# but which no vulnerability database matches. Writes nothing when the image
# has no compiled-in source.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

DIR=${1:?usage: sources-sbom.sh images/<name> <output-file>}
OUT=${2:?usage: sources-sbom.sh images/<name> <output-file>}
DIR=${DIR%/}

JSON=$("$ENGINE" run --rm -i "$YQ_IMAGE" -o=json '.' <"$DIR/image.yaml") || {
  echo "sources-sbom: could not read $DIR/image.yaml (is $ENGINE running?)" >&2
  exit 1
}
if ! printf '%s' "$JSON" | jq -e '[.build.extraSources[]? | select(.compiledIn == true)] | length > 0' >/dev/null; then
  echo "sources-sbom: $DIR has no compiled-in source; nothing to write" >&2
  exit 0
fi

printf '%s' "$JSON" | jq --arg name "$(basename "$DIR")" --arg created "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{
  spdxVersion: "SPDX-2.3", dataLicense: "CC0-1.0", SPDXID: "SPDXRef-DOCUMENT",
  name: ("sources compiled into " + $name),
  documentNamespace: ("https://github.com/stakater/hardened-images/sources/" + $name + "/" + $created),
  creationInfo: { created: $created, creators: ["Tool: scripts/sources-sbom.sh"] },
  packages: [ .build.extraSources | map(select(.compiledIn == true)) | to_entries[] | .key as $i | .value
    | (.repo | sub("^https://github.com/"; "") | sub("\\.git$"; "")) as $gh
    | {
        SPDXID: ("SPDXRef-Source-" + ($i | tostring)),
        name: ($gh | split("/") | last),
        versionInfo: (.version // .commit),
        downloadLocation: ("git+" + .repo + "@" + .commit),
        filesAnalyzed: false,
        licenseConcluded: "NOASSERTION", licenseDeclared: "NOASSERTION", copyrightText: "NOASSERTION",
        externalRefs: (
          [ { referenceCategory: "PACKAGE-MANAGER", referenceType: "purl",
              referenceLocator: (.purl // ("pkg:github/" + $gh + "@" + .commit)) } ]
          + [ [.cpe // empty] | flatten[] | { referenceCategory: "SECURITY", referenceType: "cpe23Type", referenceLocator: . } ] )
      } ],
  relationships: []
}' >"$OUT"
echo "sources-sbom: $(jq '.packages | length' "$OUT") compiled-in sources listed in $OUT" >&2
