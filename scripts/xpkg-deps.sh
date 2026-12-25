#!/usr/bin/env bash
# The packages a Crossplane package depends on, and what the smoke test
# installs for each:
#   scripts/xpkg-deps.sh <package.yaml>
# One line per entry of spec.dependsOn in the package's meta object:
#   <name in dependsOn> <pinned reference from tools.env> <provider|function>
# and nothing for a package with no dependencies.
#
# A dependency must be one of ours, under ghcr.io/stakater/ubi/ (ADR-005 rule
# 3; it is also the prefix the smoke test's ImageConfig mirrors), and must
# have a pin in tools.env: the variable named after the last element of its
# name, upper-cased, '-' to '_', plus _IMAGE, holding that same repository by
# tag and digest. Either missing fails, naming the dependency: a check that
# cannot run must fail. scripts/xpkg-smoke.sh installs each one before the
# package under test. Story X.2, docs/planning/x2-xpkg-dependencies.md.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

FILE=${1:?usage: xpkg-deps.sh <package.yaml>}
[ -s "$FILE" ] || {
  echo "xpkg-deps: $FILE is missing or empty" >&2
  exit 1
}
DOCS=$("$ENGINE" run --rm -i "$YQ_IMAGE" ea -o=json '[.]' <"$FILE") || {
  echo "xpkg-deps: could not read $FILE as a YAML stream (is $ENGINE running?)" >&2
  exit 1
}
# name, then kind. Crossplane v2 also takes package: with kind: (Provider,
# Function, Configuration).
deps=$(printf '%s' "$DOCS" | jq -r '.[] | select(. != null) | select((.apiVersion // "") | startswith("meta.pkg.crossplane.io/"))
  | (.spec.dependsOn // [])[]
  | if .provider then [.provider, "provider"] elif .function then [.function, "function"]
    elif .configuration then [.configuration, "configuration"]
    elif .package then [.package, ((.kind // "unknown") | ascii_downcase)]
    else ["unnamed", "unknown"] end
  | @tsv')

errors=0
out=""
while IFS=$'\t' read -r name kind; do
  [ -n "$name" ] || continue
  case "$name" in
    ghcr.io/stakater/ubi/*) ;;
    *)
      echo "xpkg-deps: depends on $name, which is not one of our packages under ghcr.io/stakater/ubi/ (ADR-005 rule 3)" >&2
      errors=$((errors + 1))
      continue
      ;;
  esac
  case "$kind" in
    provider | function) ;;
    *)
      echo "xpkg-deps: depends on $name, a $kind: the smoke test installs only providers and functions" >&2
      errors=$((errors + 1))
      continue
      ;;
  esac
  base=${name##*/}
  var=$(printf '%s_IMAGE' "$base" | tr 'a-z-' 'A-Z_')
  pin=${!var:-}
  if [ -z "$pin" ]; then
    echo "xpkg-deps: depends on $name, which has no pin in tools.env ($var=$name:<tag>@sha256:<digest>)" >&2
    errors=$((errors + 1))
    continue
  fi
  if [ "${pin%%:*}" != "$name" ] || ! [[ "$pin" =~ ^[^@]+:[^@:]+@sha256:[a-f0-9]{64}$ ]]; then
    echo "xpkg-deps: $var in tools.env must be $name:<tag>@sha256:<digest>, got $pin" >&2
    errors=$((errors + 1))
    continue
  fi
  out+="$name $pin $kind"$'\n'
done <<EOF2
$deps
EOF2

[ "$errors" -eq 0 ] || exit 1
printf '%s' "$out"
