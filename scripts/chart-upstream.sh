#!/usr/bin/env bash
# Fetch a wrapper's pinned upstream chart and verify its archive (ADR-012
# rule 5):
#
#   scripts/chart-upstream.sh <charts/<name>> <destination directory>
#
# Prints the archive's path on stdout. Its stdout is the return value, so
# everything else goes to stderr.
#
# The pin lives in the ledger beside the chart, charts/<name>/chart.yaml, under
# upstream: chart, version, sha256 and url. One place, because the chart and the
# thing that checks it must not each carry their own copy of the pin.
#
# Fetched, never committed (revision 1 rule 3): the archive is unreviewable in
# git and Renovate can bump a pin and a checksum. This is the only step here
# that uses the network; everything after it runs offline.
#
# ⚠️ Fetch by the ledger's url, and trust nothing else about it:
# https://valkey.io/valkey-helm/valkey-1.1.1.tgz answers HTTP 200 with an HTML
# page, not the archive (2026-12-20). The checksum is what catches that, which
# is why it is checked here and not left to helm.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

DIR=${1:?usage: chart-upstream.sh <charts/<name>> <destination>}
DEST=${2:?usage: chart-upstream.sh <charts/<name>> <destination>}
ROOT=$(cd "$(dirname "$0")/.." && pwd)

die() {
  echo "chart-upstream: $*" >&2
  exit 1
}
sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

[ -f "$DIR/chart.yaml" ] || die "$DIR has no ledger (chart.yaml)"
L=$("$ROOT/scripts/yaml-to-json.sh" "$DIR/chart.yaml") || die "$DIR/chart.yaml does not parse"
name=$(jq -r '.upstream.chart // ""' <<<"$L")
version=$(jq -r '.upstream.version // "" | tostring' <<<"$L")
pin=$(jq -r '.upstream.sha256 // ""' <<<"$L")
url=$(jq -r '.upstream.url // ""' <<<"$L")
[ -n "$name" ] || die "$DIR/chart.yaml has no upstream.chart"
[ -n "$version" ] || die "$DIR/chart.yaml has no upstream.version"
[ -n "$url" ] || die "$DIR/chart.yaml has no upstream.url"
[[ "$pin" =~ ^[a-f0-9]{64}$ ]] || die "$DIR/chart.yaml: upstream.sha256 must be 64 hex characters, got '${pin:-nothing}'"
case "$url" in https://*) ;; *) die "upstream.url must be https://, got $url" ;; esac

mkdir -p "$DEST"
tgz="$DEST/$name-$version.tgz"
# --fail so an error page is an error, not a file; -L because a release URL
# redirects. Even so, the checksum below is the thing that decides.
curl -sSL --fail --max-time 120 -o "$tgz" "$url" >&2 ||
  die "could not fetch $url"
got=$(sha256 "$tgz")
[ "$got" = "$pin" ] ||
  die "$url is sha256:$got, the ledger pins sha256:$pin: the chart changed under its version, the pin is wrong, or that URL does not serve the archive"
echo "ok   - upstream $name $version matches the ledger's pin (sha256:$pin)" >&2
echo "$tgz"
