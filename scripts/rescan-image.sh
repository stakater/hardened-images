#!/usr/bin/env bash
# Scan the newest published release of an image for vulnerabilities:
#   scripts/rescan-image.sh images/<name> <output-dir>
#
# Looks up the newest release of the image's current upstream version on GHCR
# and scans it with trivy by the build gate's rule: fixable CRITICAL and HIGH,
# with the image's VEX file given to trivy. Unlike the gate it does not run
# grype, and does not set temporary exceptions aside or check their expiry
# (ADR-008 section 6, known limits). The GHCR digest is the digest Red Hat has.
#
# Writes <output-dir>/trivy.json and <output-dir>/findings.jsonl, and prints
# key=value lines: published, tag, ref, findings, and with SCANNER_DB_DIR
# scanner_db (the snapshot's digest, or none). Exits 0 whether or not there
# are findings; it fails only if it could not look.
#
# With SCANNER_DB_DIR (story DX.7 step 1), trivy reads the database snapshot
# scripts/scanner-db.sh pull wrote there, read-only, with --skip-db-update,
# as the gate does (scan-image.sh), and <output-dir>/scanner-db.txt names it.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd)

DIR=${1:?usage: rescan-image.sh images/<name> <output-dir>}
OUT=${2:?usage: rescan-image.sh images/<name> <output-dir>}
DIR=$(cd "${DIR%/}" && pwd)
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)

db_mode=""
if [ -n "${SCANNER_DB_DIR:-}" ]; then
  db_mode=$("$ROOT/scripts/scanner-db.sh" check "$SCANNER_DB_DIR")
  SCANNER_DB_DIR=$(cd "$SCANNER_DB_DIR" && pwd)
fi

plan=$("$ROOT/scripts/publish-plan.sh" "$DIR")
repo=$(printf '%s\n' "$plan" | sed -n 's/^staging_repository=//p')
version=$(printf '%s\n' "$plan" | sed -n 's/^version=//p')

tags=$("$ROOT/scripts/list-tags.sh" "$repo")
tag=$(printf '%s\n' "$tags" | "$ROOT/scripts/latest-release.sh" "$version")
if [ -z "$tag" ]; then
  echo "published=false"
  echo "rescan-image: no release of $version is published at $repo" >&2
  exit 0
fi
ref="$repo:$tag"

mounts=(-v "$OUT:/out")
flags=()
if [ -f "$DIR/vex.openvex.json" ]; then
  mounts+=(-v "$DIR/vex.openvex.json:/vex.openvex.json:ro")
  flags+=(--vex /vex.openvex.json)
fi
auth=${REGISTRY_AUTH_FILE:-${DOCKER_CONFIG:-$HOME/.docker}/config.json}
[ -f "$auth" ] && mounts+=(-v "$auth:/root/.docker/config.json:ro")
scanner_db=""
if [ -n "$db_mode" ]; then
  cp "$SCANNER_DB_DIR/scanner-db.txt" "$OUT/scanner-db.txt"
  scanner_db=$(sed -n 's/^snapshot=//p' "$OUT/scanner-db.txt")
  if [ "$db_mode" = snapshot ]; then
    mounts+=(-v "$SCANNER_DB_DIR/trivy/db:/root/.cache/trivy/db:ro")
    flags+=(--skip-db-update)
  fi
fi

"$ENGINE" run --rm "${mounts[@]}" "$TRIVY_IMAGE" image --scanners vuln --ignore-unfixed \
  --severity CRITICAL,HIGH --no-progress --format json -o /out/trivy.json \
  ${flags[@]+"${flags[@]}"} "$ref" >&2

"$ROOT/scripts/scan-findings.sh" "$OUT/trivy.json" >"$OUT/findings.jsonl"
echo "published=true"
echo "tag=$tag"
echo "ref=$ref"
echo "findings=$(grep -c . "$OUT/findings.jsonl" || true)"
[ -z "$db_mode" ] || echo "scanner_db=$scanner_db"
