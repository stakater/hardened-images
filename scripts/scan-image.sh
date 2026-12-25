#!/usr/bin/env bash
# SBOM and CVE gate for a built image (ADR-008 §1, §4, §6):
#   scripts/scan-image.sh <image-ref> images/<name> <context-dir>
#
# Writes into <context-dir>/evidence/:
#   sbom.image.spdx.json   syft scan of the final image (OS packages + binary)
#   sbom.deps.spdx.json    Hermeto's SBOM of the build inputs (from prefetch)
#   trivy.txt, grype.txt   the two scan reports
#   scanner-db.txt         with SCANNER_DB_DIR: the database snapshot both
#                          used (its digest and build times), or why none
#   vex-temporary.trivyignore, vex-temporary.grype.yaml
#                          only when the VEX file has unexpired temporary
#                          exceptions: generated from it for this run, never
#                          committed (ADR-008 rev 5)
#   sources.spdx.json, grype-sources.txt
#                          for an image with compiled-in sources (ADR-008
#                          rev 4, story L.2): the list the image carries at
#                          /usr/share/<name>/sources.spdx.json, and grype's
#                          scan of it. No scanner sees C/C++ compiled into a
#                          shared object; trivy reads this list in the image,
#                          grype only when given the file.
# Fails on any fixable CRITICAL or HIGH vulnerability that the image's VEX file
# does not cover, reported by EITHER scanner. Two, because each finds what the
# other misses: on 2026-11-28 grype reported fixable high findings in the etcd
# modules of three published images, and in one more, that trivy did not; and
# trivy reported one in another image that grype did not (ADR-008 rev 3).
# Both always run, so one run shows everything there is to fix.
# A scanner that could not run (say, its database download failed) is retried
# three times with backoff, then fails the gate as "could not run", apart from
# findings (SA-9931). The VEX file itself is checked first (scripts/check-vex.sh).
#
# The vulnerability databases (story DX.7 step 1): with SCANNER_DB_DIR set to
# a snapshot scripts/scanner-db.sh pull wrote, both scanners read it, mounted
# read-only, and download nothing (trivy --skip-db-update, grype
# GRYPE_DB_AUTO_UPDATE=false); evidence/scanner-db.txt names its digest and
# both databases' build times. A snapshot that is missing or too old fails
# the gate (scanner-db.sh check), unless SCANNER_DB_ON_MISSING=download, when
# they download as without SCANNER_DB_DIR and the evidence says so. Unset (a
# person's laptop), they download their own, as before.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

REF=${1:?usage: scan-image.sh <image-ref> images/<name> <context-dir>}
DIR=${2:?usage: scan-image.sh <image-ref> images/<name> <context-dir>}
CTX=${3:?usage: scan-image.sh <image-ref> images/<name> <context-dir>}
DIR=$(cd "${DIR%/}" && pwd)
ROOT=$(cd "$(dirname "$0")/.." && pwd)

"$ROOT/scripts/check-vex.sh" "$DIR"
db_mode=""
if [ -n "${SCANNER_DB_DIR:-}" ]; then
  db_mode=$("$ROOT/scripts/scanner-db.sh" check "$SCANNER_DB_DIR")
  SCANNER_DB_DIR=$(cd "$SCANNER_DB_DIR" && pwd)
fi

mkdir -p "$CTX/evidence" "$CTX/.trivy-cache" "$CTX/.grype-cache"
CTX=$(cd "$CTX" && pwd)
EV="$CTX/evidence"

# Where each scanner's database comes from: its own download into this
# context, or the snapshot, read-only. trivy's cache stays writable for what
# it writes besides the database (its layer cache, and the Java database it
# downloads for an image with Java archives, SA-10841).
rm -f "$EV/scanner-db.txt"
trivy_db=(-v "$CTX/.trivy-cache:/root/.cache/trivy") trivy_db_flag=()
grype_db=(-v "$CTX/.grype-cache:/db" -e GRYPE_DB_CACHE_DIR=/db)
if [ -n "$db_mode" ]; then
  cp "$SCANNER_DB_DIR/scanner-db.txt" "$EV/scanner-db.txt"
  if [ "$db_mode" = snapshot ]; then
    trivy_db+=(-v "$SCANNER_DB_DIR/trivy/db:/root/.cache/trivy/db:ro") trivy_db_flag=(--skip-db-update)
    grype_db=(-v "$SCANNER_DB_DIR/grype:/db:ro" -e GRYPE_DB_CACHE_DIR=/db -e GRYPE_DB_AUTO_UPDATE=false)
    echo "scan-image: vulnerability databases from $(sed -n 's/^snapshot=//p' "$EV/scanner-db.txt"), no download" >&2
  else
    echo "scan-image: WARNING - no scanner database snapshot ($(sed -n 's/^reason=//p' "$EV/scanner-db.txt")); the scanners download their own (SCANNER_DB_ON_MISSING=download)" >&2
  fi
fi

# Scan a saved archive, so the scanners need no access to the container engine.
"$ENGINE" save "$REF" -o "$EV/image.tar"
trap 'rm -f "$EV/image.tar"' EXIT

"$ENGINE" run --rm -v "$EV:/ev" "$SYFT_IMAGE" scan "docker-archive:/ev/image.tar" -q -o "spdx-json=/ev/sbom.image.spdx.json"
[ -s "$EV/sbom.image.spdx.json" ] || {
  echo "scan-image: syft wrote no SBOM" >&2
  exit 1
}

if [ -s "$CTX/hermeto-output/bom.json" ]; then
  cp "$CTX/hermeto-output/bom.json" "$EV/sbom.deps.spdx.json"
else
  echo "scan-image: no dependency SBOM at $CTX/hermeto-output/bom.json (was the image built by build-image.sh?)" >&2
  exit 1
fi

# Compiled-in sources (ADR-008 rev 4): an image whose image.yaml lists any
# must carry their list, or the gate would pass without having seen them.
sources=0
compiled=$("$ENGINE" run --rm -i "$YQ_IMAGE" '[.build.extraSources[]? | select(.compiledIn == true)] | length' <"$DIR/image.yaml")
if [ "$compiled" != 0 ]; then
  name=$("$ENGINE" run --rm -i "$YQ_IMAGE" '.name' <"$DIR/image.yaml")
  cid=$("$ENGINE" create "$REF")
  copied=0
  "$ENGINE" cp "$cid:/usr/share/$name/sources.spdx.json" "$EV/sources.spdx.json" && copied=1
  "$ENGINE" rm "$cid" >/dev/null
  if [ "$copied" != 1 ] || [ ! -s "$EV/sources.spdx.json" ]; then
    echo "scan-image: image.yaml lists $compiled compiled-in sources, but the image does not carry their list at /usr/share/$name/sources.spdx.json (scripts/sources-sbom.sh; ADR-008 rev 4)" >&2
    exit 1
  fi
  sources=1
fi

# ${arr[@]+"${arr[@]}"}: bash 3.2 (macOS) treats an empty array as unset under set -u.
vex=()
if [ -f "$DIR/vex.openvex.json" ]; then
  vex=(-v "$DIR/vex.openvex.json:/vex.openvex.json:ro")
  vex_flag=(--vex /vex.openvex.json)
else
  vex_flag=()
fi

# scan <report> <command...>: runs one scanner into <report>. Both scanners
# exit 2 for findings (grype always, trivy by --exit-code 2) and 1 or more
# for anything else: the scan could not run, most often because the
# vulnerability database download failed. That is retried with backoff
# (SA-9931); findings are not.
ATTEMPTS=3
scan() {
  local report=$1 attempt=1 rc
  shift
  while :; do
    "$@" | tee "$report"
    rc=${PIPESTATUS[0]}
    case $rc in 0 | 2) return "$rc" ;; esac
    [ "$attempt" -lt "$ATTEMPTS" ] || return "$rc"
    echo "scan-image: ${report##*/} attempt $attempt of $ATTEMPTS could not run (exit $rc); retrying in $((attempt * ${SCAN_RETRY_SECONDS:-30}))s" >&2
    sleep $((attempt * ${SCAN_RETRY_SECONDS:-30}))
    attempt=$((attempt + 1))
  done
}

# Temporary exceptions (ADR-008 section 6: affected or under_investigation,
# with an owner and an expiry at most 30 days out, checked above). No scanner
# honours those statuses by itself, so the gate sets exactly those
# vulnerabilities aside for both, from the VEX file, and says so. Once one
# expires, check-vex.sh fails the gate.
trivy_temp=() grype_temp=()
temporary=$("$ROOT/scripts/check-vex.sh" "$DIR" temporary)
if [ -n "$temporary" ]; then
  : >"$EV/vex-temporary.trivyignore"
  echo "ignore:" >"$EV/vex-temporary.grype.yaml"
  while read -r id until; do
    echo "scan-image: $id is set aside until $until by a temporary exception in $DIR/vex.openvex.json"
    echo "$id" >>"$EV/vex-temporary.trivyignore"
    echo "  - vulnerability: $id" >>"$EV/vex-temporary.grype.yaml"
  done <<<"$temporary"
  trivy_temp=(--ignorefile /ev/vex-temporary.trivyignore)
  grype_temp=(-c /ev/vex-temporary.grype.yaml)
fi

trivy_rc=0
scan "$EV/trivy.txt" "$ENGINE" run --rm -v "$EV:/ev" "${trivy_db[@]}" ${vex[@]+"${vex[@]}"} "$TRIVY_IMAGE" \
  image --input /ev/image.tar --scanners vuln --ignore-unfixed --severity CRITICAL,HIGH \
  --exit-code 2 --no-progress ${trivy_db_flag[@]+"${trivy_db_flag[@]}"} ${vex_flag[@]+"${vex_flag[@]}"} ${trivy_temp[@]+"${trivy_temp[@]}"} || trivy_rc=$?
# grype: fixable findings only, failing from high upwards (high and critical).
grype_rc=0
scan "$EV/grype.txt" "$ENGINE" run --rm -v "$EV:/ev" "${grype_db[@]}" ${vex[@]+"${vex[@]}"} "$GRYPE_IMAGE" \
  docker-archive:/ev/image.tar --only-fixed --fail-on high -o table ${vex_flag[@]+"${vex_flag[@]}"} ${grype_temp[@]+"${grype_temp[@]}"} || grype_rc=$?
# grype again, on the compiled-in sources list: syft's image catalogers do not
# read an SBOM file inside the image, so grype is given it (matched by CPE).
results="trivy:$trivy_rc:trivy
grype:$grype_rc:grype"
if [ "$sources" = 1 ]; then
  sources_rc=0
  scan "$EV/grype-sources.txt" "$ENGINE" run --rm -v "$EV:/ev" "${grype_db[@]}" ${vex[@]+"${vex[@]}"} "$GRYPE_IMAGE" \
    sbom:/ev/sources.spdx.json --only-fixed --fail-on high -o table ${vex_flag[@]+"${vex_flag[@]}"} ${grype_temp[@]+"${grype_temp[@]}"} || sources_rc=$?
  results="$results
grype-sources:$sources_rc:grype (compiled-in sources)"
fi

# A scan that could not run and a scan that found something both fail the
# gate, but they are said apart: the first is re-run, the second is fixed.
# Each result is a line <report>:<exit status>:<what to call it>.
found=""
failed=0
while IFS=: read -r report rc label; do
  case $rc in
    0) ;;
    2) found="${found:+$found and }$label (see $EV/$report.txt)" ;;
    *)
      echo "scan-image: $label could not run after $ATTEMPTS attempts (exit $rc; e.g. its vulnerability database download failed). This is not a finding: re-run the job." >&2
      failed=1
      ;;
  esac
done <<EOF2
$results
EOF2
if [ -n "$found" ]; then
  echo "scan-image: fixable CRITICAL or HIGH vulnerabilities found by $found." >&2
  echo "scan-image: fix by bumping the base digest or a dependency (ADR-002 rule 2), or record an OpenVEX exception (ADR-008 §6)." >&2
  failed=1
fi
[ "$failed" -eq 0 ] || exit 1
if [ "$sources" = 1 ]; then
  echo "scan-image: no fixable CRITICAL or HIGH vulnerabilities, by trivy and by grype, in the image and in its compiled-in sources list (only the sources a database knows by purl or CPE: ADR-008 rev 4). Evidence in $EV" >&2
else
  echo "scan-image: no fixable CRITICAL or HIGH vulnerabilities, by trivy and by grype. Evidence in $EV" >&2
fi
