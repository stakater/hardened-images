#!/usr/bin/env bash
# Prove the CVE gate sees C/C++ compiled into an image (ADR-008 rev 4, story
# L.2, SA-10138), and Erlang (ADR-008 rev 6, story L.4), with the real
# scanners:
#   scripts/test-gate.sh
#
# Builds two images from UBI minimal that carry only a compiled-in sources
# list (scripts/sources-sbom.sh), from tests/fixtures/gate-zlib, and runs
# scripts/scan-image.sh on each:
#   1. zlib v1.3: the gate must fail, and trivy must name CVE-2026-22184,
#      a fixable HIGH it files under zlib itself;
#   2. zlib v1.4 (the fixed version): the gate must pass (control: the base
#      and the method are clean, so the failure in 1 is zlib's);
#   3. tests/fixtures/gate-erlang: Erlang/OTP 27.3.2 by its CPE and the Hex
#      package cowboy 2.0.0 from a lock.mk: the gate must fail, grype must
#      name CVE-2025-32433 (OTP) and both scanners cowboy; trivy must still
#      report nothing for OTP (a canary: if it starts to, ADR-008 rev 6 and
#      SA-10845 are out of date);
#   4. OTP 29.2.1 and cowboy 2.22.0: the gate must pass (control).
# Needs the network for the base and the vulnerability databases. Each
# case's evidence is kept in GATE_OUT (default .ctx/test-gate/<case>).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd)
FIXTURE="$ROOT/tests/fixtures/gate-zlib"
NAME=gate-zlib
OUT=${GATE_OUT:-$ROOT/.ctx/test-gate}
SCAN="$OUT/scan" # one context for both, so the databases download once

# gate <case> <sed expression for image.yaml>: builds and scans; sets
# gate_rc to the gate's exit status. Anything else that fails stops the test.
# FIXTURE and NAME say which fixture; a lock.mk beside its image.yaml is the
# "archive" sources-sbom.sh reads the lock from (sed-edited the same way).
gate() {
  local dir="$OUT/$1" ref="localhost/stakater/$NAME:$1"
  gate_rc=0
  rm -rf "$dir" && mkdir -p "$dir/img" "$dir/build" "$SCAN/hermeto-output"
  sed -e "$2" "$FIXTURE/image.yaml" >"$dir/img/image.yaml"
  [ ! -f "$FIXTURE/lock.mk" ] || sed -e "$2" "$FIXTURE/lock.mk" >"$dir/img/lock.mk"
  "$ROOT/scripts/sources-sbom.sh" "$dir/img" "$dir/build/sources.spdx.json" "" "$dir/img" >&2
  cat >"$dir/build/Containerfile" <<CF
ARG BASE
FROM \${BASE}
COPY sources.spdx.json /usr/share/$NAME/sources.spdx.json
CF
  "$ENGINE" build -q --build-arg "BASE=$UBI_MINIMAL_IMAGE" -f "$dir/build/Containerfile" -t "$ref" "$dir/build" >&2
  echo '{"spdxVersion":"SPDX-2.3","packages":[]}' >"$SCAN/hermeto-output/bom.json"
  rm -rf "$SCAN/evidence" # this case's reports only, never the last case's
  "$ROOT/scripts/scan-image.sh" "$ref" "$dir/img" "$SCAN" >"$dir/scan.log" 2>&1 || gate_rc=$?
  rm -rf "$dir/evidence" && cp -R "$SCAN/evidence" "$dir/evidence"
  "$ENGINE" rmi -f "$ref" >/dev/null 2>&1 || true
}

# packages <evidence dir>: the packages the scanners' reports name, one line,
# comma-separated: trivy's table (its Library column) and grype's (NAME).
packages() {
  {
    if [ -f "$1/trivy.txt" ]; then
      awk -F'│' 'NF > 3 && $3 ~ /(CVE|GHSA)-/ { gsub(/^ +| +$/, "", $2); if ($2 != "") print $2 }' "$1/trivy.txt"
    fi
    for f in "$1/grype.txt" "$1/grype-sources.txt"; do
      if [ -f "$f" ]; then awk '$0 ~ /(CVE|GHSA)-[0-9]/ && $1 != "NAME" { print $1 }' "$f"; fi
    done
  } | sort -u | paste -sd, - | sed 's/,/, /g'
}

gate vulnerable 's/x/x/'
if [ "$gate_rc" = 0 ]; then
  echo "FAIL - zlib v1.3 in the compiled-in sources passed the gate: the gate does not see compiled-in C/C++" >&2
  exit 1
fi
grep -q 'CVE-2026-22184' "$OUT/vulnerable/evidence/trivy.txt" || {
  tail -n 30 "$OUT/vulnerable/scan.log" >&2
  echo "FAIL - the gate failed for zlib v1.3, but trivy did not report CVE-2026-22184: it failed for something else" >&2
  exit 1
}
echo "ok   - zlib v1.3 in the compiled-in sources fails the gate (trivy: CVE-2026-22184)"
echo "       grype on the list: $(grep -Eo 'CVE-[0-9]+-[0-9]+ +[A-Za-z]+' "$OUT/vulnerable/evidence/grype-sources.txt" | tr -s ' ' | paste -sd, - || echo none)"

gate fixed 's/v1\.3/v1.4/; s/@1\.3/@1.4/; s/zlib:1\.3:/zlib:1.4:/; s/09155eaa2f9270dc4ed1fa13e2b4b2613e6e4851/99623ef7097352da7993ba614161fd6a311e046e/'
if [ "$gate_rc" != 0 ]; then
  tail -n 30 "$OUT/fixed/scan.log" >&2
  pkgs=$(packages "$OUT/fixed/evidence")
  [ -n "$pkgs" ] || pkgs="no package named in the scanners' reports (see the log above)"
  echo "FAIL - zlib v1.4 failed the gate: the control is not clean, so the first case proves nothing. In the control: $pkgs" >&2
  echo "       The control is UBI minimal ($UBI_MINIMAL_IMAGE) and the zlib v1.4 list. A finding in a UBI package most often means this branch pins UBI minimal older than main does: merge main, or move UBI_MINIMAL_IMAGE in tools.env (SA-10710)" >&2
  exit 1
fi
echo "ok   - zlib v1.4 in the compiled-in sources passes the gate"

FIXTURE="$ROOT/tests/fixtures/gate-erlang"
NAME=gate-erlang
gate erlang-vulnerable 's/x/x/'
if [ "$gate_rc" = 0 ]; then
  echo "FAIL - Erlang/OTP 27.3.2 and cowboy 2.0.0 in the sources list passed the gate: the gate does not see Erlang" >&2
  exit 1
fi
ev="$OUT/erlang-vulnerable/evidence"
grep -q 'CVE-2025-32433' "$ev/grype-sources.txt" || {
  tail -n 30 "$OUT/erlang-vulnerable/scan.log" >&2
  echo "FAIL - grype did not report CVE-2025-32433 for Erlang/OTP 27.3.2 (by its CPE): the gate does not see OTP" >&2
  exit 1
}
if ! grep -q 'cowboy' "$ev/grype-sources.txt" || ! grep -q 'cowboy' "$ev/trivy.txt"; then
  tail -n 30 "$OUT/erlang-vulnerable/scan.log" >&2
  echo "FAIL - the Hex package cowboy 2.0.0 was not reported by both scanners (pkg:hex): trivy $(grep -c cowboy "$ev/trivy.txt" || true), grype $(grep -c cowboy "$ev/grype-sources.txt" || true)" >&2
  exit 1
fi
if grep -qiE 'otp|CVE-2025-32433' "$ev/trivy.txt"; then
  echo "FAIL - trivy now reports Erlang/OTP: the gate no longer rests on grype alone for it. Update ADR-008 rev 6 ('What each scanner sees') and SA-10845, then this canary" >&2
  exit 1
fi
echo "ok   - Erlang/OTP 27.3.2 (grype: CVE-2025-32433) and cowboy 2.0.0 (trivy and grype) fail the gate; trivy still sees nothing for OTP (SA-10845)"

gate erlang-fixed 's/27\.3\.2/29.2.1/g; s/hex 2\.0\.0/hex 2.22.0/; s/_commit := 2\.0\.0/_commit := 2.22.0/'
if [ "$gate_rc" != 0 ]; then
  tail -n 30 "$OUT/erlang-fixed/scan.log" >&2
  pkgs=$(packages "$OUT/erlang-fixed/evidence")
  echo "FAIL - Erlang/OTP 29.2.1 and cowboy 2.22.0 failed the gate: the control is not clean, so the Erlang case proves nothing. In the control: ${pkgs:-no package named}" >&2
  exit 1
fi
echo "ok   - Erlang/OTP 29.2.1 and cowboy 2.22.0 pass the gate"
echo "test-gate: the CVE gate sees compiled-in C/C++ and Erlang. Evidence in $OUT"
