#!/usr/bin/env bash
# Prove the CVE gate sees C/C++ compiled into an image (ADR-008 rev 4, story
# L.2, SA-10138), Python packages in a virtual environment (story Y.1,
# part 3 below) and Erlang (ADR-008 rev 6, story L.4, part 4), with the real
# scanners:
#   scripts/test-gate.sh
#
# Builds two images from UBI minimal that carry only a compiled-in sources
# list (scripts/sources-sbom.sh), from tests/fixtures/gate-zlib, and runs
# scripts/scan-image.sh on each:
#   1. zlib v1.3: the gate must fail, and trivy must name CVE-2026-22184,
#      a fixable HIGH it files under zlib itself;
#   2. zlib v1.4 (the fixed version): the gate must pass (control: the base
#      and the method are clean, so the failure in 1 is zlib's).
# And that it sees a Go image's own module (story V.4, SA-10720): a Go binary
# built the factory way (fetch-source.sh, prefetch.sh, the Go template's
# Containerfile) from tests/fixtures/gate-go, a throwaway upstream of the
# module github.com/kopia/kopia with a dependency patch:
#   3. tagged v0.22.3: go version -m must name v0.22.3+dirty as the main
#      module's version, and the gate must fail, trivy naming CVE-2026-45695
#      (CRITICAL, fixed in kopia 0.23.0). A binary that says "(devel)" passes
#      unseen: no scanner can match an advisory against a module with no
#      version;
#   4. tagged v0.23.1: v0.23.1+dirty, and the gate must pass (control).
# And Erlang (part 4, cases 7 and 8 below):
#   7. tests/fixtures/gate-erlang: Erlang/OTP 27.3.2 by its CPE and the Hex
#      package cowboy 2.0.0 from a lock.mk: the gate must fail, grype must
#      name CVE-2025-32433 (OTP) and both scanners cowboy; trivy must still
#      report nothing for OTP (a canary: if it starts to, ADR-008 rev 6 and
#      SA-10845 are out of date);
#   8. OTP 29.2.1 and cowboy 2.22.0: the gate must pass (control).
# Needs the network for the bases and the vulnerability databases. Each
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
# This run's own image name (SA-10722: several jobs may share one engine);
# the tag stays the case's name (zlib's and Erlang's cases, all different).
GATE_REPO=localhost/stakater/$(run_name gate)

# gate <case> <sed expression for image.yaml>: builds and scans; sets
# gate_rc to the gate's exit status. Anything else that fails stops the test.
# FIXTURE and NAME say which fixture; a lock.mk beside its image.yaml is the
# "archive" sources-sbom.sh reads the lock from (sed-edited the same way).
gate() {
  local dir="$OUT/$1" ref="$GATE_REPO:$1"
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

# A throwaway upstream of the Go fixture: v0.22.3 (annotated), then v0.23.1
# (lightweight) one commit later.
GO_FIXTURE="$ROOT/tests/fixtures/gate-go"
GO_UP="$OUT/go-upstream"
rm -rf "$GO_UP" && mkdir -p "$GO_UP" && cp "$GO_FIXTURE"/src/* "$GO_UP/"
(
  cd "$GO_UP"
  git init -q -b main .
  git config user.email test@example.com
  git config user.name test
  git config uploadpack.allowAnySHA1InWant true
  git add . && git commit -q -m one && git tag -a v0.22.3 -m v0.22.3
  printf '// two\n' >>main.go
  git commit -q -am two && git tag v0.23.1
) >&2

# go_gate <case> <tag>: builds the fixture at <tag> the factory way and scans
# it; sets go_version to the main module's version go version -m reads in the
# binary, and gate_rc to the gate's exit status.
go_gate() {
  local dir="$OUT/$1" ref="localhost/stakater/gate-go:$1" commit cid
  gate_rc=0
  rm -rf "$dir" && mkdir -p "$dir/img" "$SCAN/hermeto-output"
  commit=$(git -C "$GO_UP" rev-parse "$2^{commit}")
  sed -e "s|__REPO__|file://$GO_UP|; s|__VERSION__|$2|; s|__COMMIT__|$commit|" "$GO_FIXTURE/image.yaml" >"$dir/img/image.yaml"
  cp -R "$GO_FIXTURE/patches" "$dir/img/patches"
  "$ROOT/scripts/fetch-source.sh" "$dir/img" "$dir/ctx/src" >&2
  "$ROOT/scripts/prefetch.sh" "$dir/img" "$dir/ctx" >&2
  sed -e "s|__NAME__|gate-go|g; s|__REPO__|kopia/kopia|g; s|__VERSION__|$2|g; s|__COMMIT__|$commit|g" \
    "$ROOT/scripts/templates/go/Containerfile" >"$dir/ctx/Containerfile"
  "$ENGINE" build -q --network=none --platform linux/amd64 -f "$dir/ctx/Containerfile" -t "$ref" "$dir/ctx" >&2
  cid=$("$ENGINE" create "$ref")
  "$ENGINE" cp "$cid:/usr/local/bin/app" "$dir/app" >/dev/null
  "$ENGINE" rm "$cid" >/dev/null
  go_version=$("$ENGINE" run --rm -v "$dir/app:/app:ro" "$GO_IMAGE" go version -m /app | awk '$1 == "mod" { print $3 }')
  echo '{"spdxVersion":"SPDX-2.3","packages":[]}' >"$SCAN/hermeto-output/bom.json"
  rm -rf "$SCAN/evidence"
  "$ROOT/scripts/scan-image.sh" "$ref" "$dir/img" "$SCAN" >"$dir/scan.log" 2>&1 || gate_rc=$?
  rm -rf "$dir/evidence" && cp -R "$SCAN/evidence" "$dir/evidence"
  "$ENGINE" rmi -f "$ref" >/dev/null 2>&1 || true
}

go_gate go-vulnerable v0.22.3
if [ "$go_version" != "v0.22.3+dirty" ]; then
  echo "FAIL - a Go binary built the factory way from tag v0.22.3 (with a dependency patch) names its module '$go_version', not v0.22.3+dirty: go build did not stamp the release (story V.4)" >&2
  exit 1
fi
if [ "$gate_rc" = 0 ]; then
  echo "FAIL - kopia's module at v0.22.3 passed the gate: it does not see advisories against a Go image's own module" >&2
  exit 1
fi
grep -q 'CVE-2026-45695' "$OUT/go-vulnerable/evidence/trivy.txt" || {
  tail -n 30 "$OUT/go-vulnerable/scan.log" >&2
  echo "FAIL - the gate failed for v0.22.3, but trivy did not report CVE-2026-45695: it failed for something else" >&2
  exit 1
}
echo "ok   - a Go binary built from tag v0.22.3 names v0.22.3+dirty, and fails the gate (trivy: CVE-2026-45695)"
echo "       grype: $(grep -Eo '(CVE|GHSA)-[0-9a-z-]+ +[A-Za-z]+' "$OUT/go-vulnerable/evidence/grype.txt" | tr -s ' ' | paste -sd, - || echo none)"

go_gate go-fixed v0.23.1
if [ "$go_version" != "v0.23.1+dirty" ]; then
  echo "FAIL - a Go binary built the factory way from tag v0.23.1 names its module '$go_version', not v0.23.1+dirty (story V.4)" >&2
  exit 1
fi
if [ "$gate_rc" != 0 ]; then
  tail -n 30 "$OUT/go-fixed/scan.log" >&2
  echo "FAIL - kopia's module at v0.23.1 failed the gate: the control is not clean, so case 3 proves nothing. In the control: $(packages "$OUT/go-fixed/evidence")" >&2
  echo "       The control is the Go template (scripts/templates/go/Containerfile) as it is. A finding in stdlib means its GO_TAG is behind the Go images': move it to theirs" >&2
  exit 1
fi
echo "ok   - a Go binary built from tag v0.23.1 names v0.23.1+dirty, and passes the gate"
echo "test-gate: the CVE gate sees compiled-in C/C++ and a Go image's own module. Evidence in $OUT"

# Part 3 (story Y.1, ADR-003 decision 19): a Python package installed in a
# virtual environment, as a Python image ships it. The image carries only the
# package's metadata in a venv's site-packages (tests/fixtures/gate-python):
#   5. PyYAML 5.3.1: the gate must fail, and trivy and grype must each name
#      PyYAML in their own report (CVE-2020-14343, critical, fixed in 5.4);
#   6. PyYAML 6.0.3: the gate must pass (control).
PY_FIXTURE="$ROOT/tests/fixtures/gate-python"
pygate() { # <case> <PyYAML version>: builds and scans; sets gate_rc
  local dir="$OUT/$1" ref="localhost/stakater/gate-python:$1" meta
  gate_rc=0
  meta="opt/gate-python/venv/lib/python3.12/site-packages/PyYAML-$2.dist-info"
  rm -rf "$dir" && mkdir -p "$dir/build/files/$meta" "$SCAN/hermeto-output"
  printf 'Metadata-Version: 2.1\nName: PyYAML\nVersion: %s\nSummary: YAML parser and emitter for Python\nLicense: MIT\n' "$2" \
    >"$dir/build/files/$meta/METADATA"
  printf 'yaml/__init__.py,,\nPyYAML-%s.dist-info/METADATA,,\n' "$2" >"$dir/build/files/$meta/RECORD"
  cat >"$dir/build/Containerfile" <<'CF'
ARG BASE
FROM ${BASE}
COPY files/ /
CF
  "$ENGINE" build -q --build-arg "BASE=$UBI_MINIMAL_IMAGE" -f "$dir/build/Containerfile" -t "$ref" "$dir/build" >&2
  echo '{"spdxVersion":"SPDX-2.3","packages":[]}' >"$SCAN/hermeto-output/bom.json"
  "$ROOT/scripts/scan-image.sh" "$ref" "$PY_FIXTURE" "$SCAN" >"$dir/scan.log" 2>&1 || gate_rc=$?
  rm -rf "$dir/evidence" && cp -R "$SCAN/evidence" "$dir/evidence"
  "$ENGINE" rmi -f "$ref" >/dev/null 2>&1 || true
}
pygate py-vulnerable 5.3.1
if [ "$gate_rc" = 0 ]; then
  echo "FAIL - PyYAML 5.3.1 in a venv passed the gate: the gate does not see Python packages" >&2
  exit 1
fi
for s in trivy grype; do
  grep -qi 'pyyaml' "$OUT/py-vulnerable/evidence/$s.txt" || {
    tail -n 30 "$OUT/py-vulnerable/scan.log" >&2
    echo "FAIL - $s did not report PyYAML 5.3.1 in the venv: each scanner must see a Python package on its own" >&2
    exit 1
  }
done
echo "ok   - PyYAML 5.3.1 in a venv fails the gate, and trivy and grype each report it"
pygate py-fixed 6.0.3
if [ "$gate_rc" != 0 ]; then
  tail -n 30 "$OUT/py-fixed/scan.log" >&2
  echo "FAIL - PyYAML 6.0.3 failed the gate: the control is not clean, so the case above proves nothing" >&2
  exit 1
fi
echo "ok   - PyYAML 6.0.3 in a venv passes the gate"
echo "test-gate: the CVE gate sees Python packages in a virtual environment. Evidence in $OUT"

# Part 4 (story L.4, ADR-008 rev 6): Erlang, cases 7 and 8.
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
