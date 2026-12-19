#!/usr/bin/env bash
# Check a Crossplane package's metadata before the image is pushed:
#   scripts/check-package.sh <package.yaml> <provider|function>
#
# What Crossplane's package specification asks of package.yaml
# (contributing/specifications/xpkg.md in crossplane/crossplane), plus one
# rule of ours (ADR-005 rule 3):
#   - exactly one meta.pkg.crossplane.io object, of the kind image.yaml says;
#   - every other object is a CustomResourceDefinition;
#   - a provider defines at least one;
#   - it depends on no package outside stakater/: Crossplane would pull that
#     one from upstream's registry.
# Story X.1, docs/planning/x1-crossplane-packages.md.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

FILE=${1:?usage: check-package.sh <package.yaml> <provider|function>}
TYPE=${2:?usage: check-package.sh <package.yaml> <provider|function>}

case "$TYPE" in
  provider) KIND=Provider ;;
  function) KIND=Function ;;
  *)
    echo "check-package: the type must be provider or function, got '$TYPE'" >&2
    exit 1
    ;;
esac
[ -s "$FILE" ] || {
  echo "check-package: $FILE is missing or empty" >&2
  exit 1
}

# A check that cannot run must fail, never pass by default.
DOCS=$("$ENGINE" run --rm -i "$YQ_IMAGE" ea -o=json '[.]' <"$FILE") || {
  echo "check-package: could not read $FILE as a YAML stream (is $ENGINE running?)" >&2
  exit 1
}

errors=0
err() {
  errors=$((errors + 1))
  echo "check-package: $1" >&2
}
q() { printf '%s' "$DOCS" | jq -r "$1"; }

metas=$(q '[.[] | select(. != null) | select((.apiVersion // "") | startswith("meta.pkg.crossplane.io/"))] | length')
[ "$metas" = 1 ] || err "package.yaml must hold exactly one meta.pkg.crossplane.io object, found $metas"

meta_kind=$(q '[.[] | select(. != null) | select((.apiVersion // "") | startswith("meta.pkg.crossplane.io/")) | .kind] | first // ""')
[ "$meta_kind" = "$KIND" ] || err "the package must be a $KIND, but its meta object is a '${meta_kind:-missing}'"

strays=$(q '[.[] | select(. != null) | select(((.apiVersion // "") | startswith("meta.pkg.crossplane.io/")) | not) | select(.kind != "CustomResourceDefinition") | .kind // "an object with no kind"] | unique | join(", ")')
[ -z "$strays" ] || err "besides the meta object a package may only hold CustomResourceDefinitions, found: $strays"

crds=$(q '[.[] | select(. != null) | select(.kind == "CustomResourceDefinition")] | length')
if [ "$TYPE" = provider ] && [ "$crds" -lt 1 ]; then
  err "a provider must define at least one CustomResourceDefinition, found none"
fi

# ADR-005 rule 3: every dependency is one of our packages.
deps=$(q '[.[] | select(. != null) | select((.apiVersion // "") | startswith("meta.pkg.crossplane.io/")) | (.spec.dependsOn // [])[] | (.provider // .function // .configuration // .package // "unnamed")] | .[]')
while IFS= read -r dep; do
  [ -n "$dep" ] || continue
  case "$dep" in
    ghcr.io/stakater/* | registry.connect.redhat.com/stakater/*) ;;
    *) err "depends on $dep, which is not one of our packages (ADR-005 rule 3)" ;;
  esac
done <<EOF2
$deps
EOF2

if [ "$errors" -gt 0 ]; then
  exit 1
fi
echo "ok   - package.yaml: one $KIND, $crds CustomResourceDefinition(s), no dependency outside stakater/"
