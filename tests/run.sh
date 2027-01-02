#!/usr/bin/env bash
# Tests for the factory's own checks and scripts (story DX.2).
# Plain bash, no framework. Run from anywhere: tests/run.sh
#   tests/run.sh --list         the sections, numbered
#   tests/run.sh <section>...   only those (a name after the dashes, or a number)
# Each section (from a line `# ----- <name>` to the next) runs as its own bash
# process, in parallel, TEST_JOBS at once (SA-10754, tests/sections.sh): a
# section may use only what this prelude defines and what it defines itself.
set -uo pipefail

ROOT="${TESTS_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
cd "$ROOT" || exit 1
[ -n "${TESTS_SECTION:-}" ] || TESTS_ROOT="$ROOT" exec bash tests/sections.sh tests/run.sh "$@"
FIX="tests/fixtures"
TMP="${TESTS_TMP:?set by tests/sections.sh}"
# Git never searches above the test area, which holds every section's TMP
# (SA-10954; tests/sections.sh sets it too, and says why).
GIT_CEILING_DIRECTORIES=$(dirname "$TMP")
export GIT_CEILING_DIRECTORIES
# The scripts that decide what is built or published refuse a checkout behind
# origin/main outside CI (scripts/freshness-lib.sh, story Q.1 gate 4). The
# throwaway repositories these tests make have no origin, so the guard is off
# here; its own cases below turn it back on.
export ALLOW_STALE=1
rm -rf "$TMP"
mkdir -p "$TMP"
trap '[ -n "${KEEP_TMP:-}" ] || rm -rf "$TMP"' EXIT

pass=0
fail=0
ok() {
  pass=$((pass + 1))
  echo "ok   - $1"
}
ko() {
  fail=$((fail + 1))
  echo "FAIL - $1"
  [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/       /'
}
# A command this file's own shell cannot find is a helper from another
# section, or a typo: either way the case it is in proves nothing (an
# expect_fail with no pattern would pass). tests/sections.sh fails the run on
# any, naming each. Scripts the cases run are other processes, untouched.
# Bash 4 and later; bash 3.2 has no such hook, and says only "not found".
command_not_found_handle() {
  printf '%s\n' "$1" >>"$TMP.not-found"
  echo "tests/run.sh: $1: command not found" >&2
  return 127
}

# expect_pass <name> <cmd...>: the command must exit 0
expect_pass() {
  local name=$1 out
  shift
  if out=$("$@" 2>&1); then ok "$name"; else ko "$name" "$out"; fi
}

# expect_fail <name> <pattern> <cmd...>: the command must exit non-zero and
# its output must match <pattern> (extended regex; "" skips the match)
expect_fail() {
  local name=$1 pattern=$2 out
  shift 2
  if out=$("$@" 2>&1); then
    ko "$name" "expected failure, but it passed"
  # A here-string, not `printf | grep -q`: under pipefail grep's early exit
  # at its match would kill printf (SIGPIPE) and fail the match (SA-10862).
  elif [ -n "$pattern" ] && ! grep -Eq -- "$pattern" <<<"$out"; then
    ko "$name" "failed, but output did not match /$pattern/:
$out"
  else
    ok "$name"
  fi
}

# Shared by several sections: a section sees only this prelude and itself.
# mutate <case-name> <file> <sed-expression>: copy the good fixture and break it
mutate() {
  local dir="$TMP/$1/image-good"
  mkdir -p "$dir"
  cp "$FIX/image-good/image.yaml" "$FIX/image-good/Containerfile" "$dir/"
  cp -R "$FIX/image-good/functional" "$dir/"
  sed -i.bak -e "$3" "$dir/$2" && rm -f "$dir/$2.bak"
  echo "$dir"
}
PROFILE_OK='{"runAsUser": 0, "capabilities": ["CHOWN", "DAC_READ_SEARCH"], "reason": "opens files by handle", "decided": "2026-12-15"}'
NA='"vulnerability":{"name":"CVE-0000-00001"},"status":"not_affected","justification":"vulnerable_code_not_in_execute_path","impact_statement":"not reachable","x-stakater-owner":"a@stakater.com"'
THIS='"products":[{"@id":"pkg:oci/image-good?tag=v1.2.3-1"}]'
# A stub engine that stands in for crane: STUB_OUT is what it prints, STUB_RC
# its exit status.
STUB_ENGINE="$TMP/stub-engine"
cat >"$STUB_ENGINE" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$STUB_OUT"
exit "${STUB_RC:-0}"
STUB
chmod +x "$STUB_ENGINE"
WORKFLOW_FILES=(.github/workflows/*.yaml)
# D1, D2: two different digests.
D1=sha256:1111111111111111111111111111111111111111111111111111111111111111
D2=sha256:2222222222222222222222222222222222222222222222222222222222222222
# job_block <workflow> <job>: the text of one job of a workflow.
job_block() { awk -v j="  $2:" '$0 == j { on = 1; next } on && /^  [a-z]/ { exit } on' "$1"; }
# job_block's output is never piped into grep -q: grep's early exit at its
# match kills the writer (SIGPIPE), and under pipefail the case fails at
# random (SA-10862, #426, PR #968). Match a here-string of it instead.
no_job_block_pipe_to_grep_q() {
  local hits
  hits=$(grep -nE 'job_block[^|]*[|] *grep -q' tests/run.sh | grep -vE '^[0-9]+: *#|hits=\$\(grep' || true)
  [ -z "$hits" ] || { echo "job_block piped into grep -q: $hits"; return 1; }
}
# in_order <text> <fixed string>...: each string is in the text, on a later
# line than the one before it.
in_order() {
  local text=$1 at=0 n
  shift
  local s
  for s in "$@"; do
    n=$(grep -nF -- "$s" <<<"$text" | head -n1 | cut -d: -f1)
    [ -n "$n" ] && [ "$n" -gt "$at" ] || {
      echo "not found after line $at: $s"
      return 1
    }
    at=$n
  done
}
no_engine() { ENGINE=false "$@"; } # a container engine that cannot run yq
test_pins_files() { # [root]: every test-pins.env
  ls "${1:-.}"/images/*/test-pins.env "${1:-.}"/stacks/*/test-pins.env 2>/dev/null || true
}
# RULE_NOW, VEX_NOW: "today" is 2026-12-01T00:00:00Z, so expiry cases do not rot.
RULE_NOW=1796083200
VEX_NOW=1796083200
# vex_image <case> <statements-json>: the good fixture plus a VEX file
vex_image() {
  local dir="$TMP/vex/$1/image-good"
  mkdir -p "$dir"
  cp "$FIX/image-good/image.yaml" "$dir/"
  [ -z "$2" ] || cat >"$dir/vex.openvex.json" <<JSON
{
  "@context": "https://openvex.dev/ns/v0.2.0",
  "@id": "https://github.com/stakater/hardened-images/images/image-good/vex",
  "author": "tests",
  "timestamp": "2026-11-25T00:00:00Z",
  "version": 1,
  "statements": [$2]
}
JSON
  echo "$dir"
}
RPM_BASE_D=sha256:969c614c9128a36df6652a1b2a4e8cd20f3bb8ee0e95b4a2942389d374e82d74
rpm_image() { # <case-name>: the good fixture with a lock, its input and an install
  local dir
  dir=$(mutate "$1" Containerfile "s#^ARG BASE_TAG=.*#ARG BASE_TAG=latest@$RPM_BASE_D#")
  cp "$FIX/rpm/rpms.in.yaml" "$FIX/rpm/rpms.lock.yaml" "$dir/"
  sed -i.bak -e 's#^USER 1001#RUN --mount=type=bind,source=hermeto-output,target=/tmp/hermeto-output,rw microdnf install -y --nodocs --setopt=reposdir=/tmp/hermeto-output/deps/rpm/x86_64/repos.d jq \&\& microdnf clean all\
USER 1001#' "$dir/Containerfile" && rm -f "$dir/Containerfile.bak"
  echo "$dir"
}
rpm_sed() { sed -i.bak -e "$2" "$1" && rm -f "$1.bak"; } # <file> <sed expression>
# make_sandbox: a copy of the repo (new-image.sh's) at $SANDBOX, with a stub
# git, so new-image.sh never touches the network.
SANDBOX="$TMP/sandbox"
make_sandbox() {
  mkdir -p "$SANDBOX/scripts" "$SANDBOX/images" "$SANDBOX/bin"
  cp scripts/new-image.sh scripts/check-image.sh scripts/lib.sh "$SANDBOX/scripts/"
  cp tools.env "$SANDBOX/"
  # No existing image is copied in: the scaffold must come from the template,
  # not from whichever image happens to exist.
  cp -R scripts/templates "$SANDBOX/scripts/"
  cat >"$SANDBOX/bin/git" <<'STUB'
#!/usr/bin/env bash
# Stub for `git ls-remote <url> <ref>`.
#   v1.0.0 is an annotated tag: the ^{} ref gives the commit.
#   v2.0.0 is a lightweight tag: only the plain ref exists.
[ "$1" = "ls-remote" ] || exit 1
case "$3" in
  'refs/tags/v1.0.0^{}') printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\t%s\n' "$3" ;;
  'refs/tags/v1.0.0') printf '1111111111111111111111111111111111111111\t%s\n' "$3" ;;
  'refs/tags/v2.0.0') printf 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\t%s\n' "$3" ;;
esac
exit 0
STUB
  chmod +x "$SANDBOX/bin/git"
}
# has <path under the sandbox> <pattern>
has() { grep -q -- "$2" "$SANDBOX/$1"; }
# workflow_jobs <file>: one line per job, |-separated: name, runs-on line,
# if line, permissions, uses a secret (yes|no), concurrency group, queue.
workflow_jobs() {
  awk '
    function flush() { if (job != "") printf "%s|%s|%s|%s|%s|%s|%s\n", job, runs, cond, perm, sec, grp, queue }
    /^jobs:/ { injobs = 1; next }
    injobs && /^[^ #]/ { flush(); job = ""; injobs = 0 }
    injobs && /^  [A-Za-z0-9_-]+:/ {
      flush(); job = $1; sub(/:$/, "", job)
      runs = cond = perm = grp = queue = ""; sec = "no"; inperm = 0; next
    }
    injobs && job != "" {
      if (inperm && $0 ~ /^      [a-z-]+:/) { perm = perm " " $1 $2; next }
      inperm = 0
      if ($0 ~ /^    runs-on:/) runs = $0
      if ($0 ~ /^    if:/) cond = $0
      if ($0 ~ /^    permissions:/) { inperm = 1; perm = "permissions:"; next }
      if ($0 ~ /^      group:/) grp = $2
      if ($0 ~ /^      queue:/) queue = $2
      if ($0 ~ /secrets\./) sec = "yes"
    }
    END { flush() }
  ' "$1"
}

# -------------------------------------------------- one name, one function
# Every helper in this file shares one namespace: a function defined a second
# time silently replaces the first for every case after it, which then runs
# against the wrong helper and passes or fails for the wrong reason (SA-10783:
# hygiene() was defined twice). The same holds within each script. A
# definition is a line `name() {` or `name() (`; here-document bodies are
# skipped (a stub they write is another script), and one never closed fails,
# so that skipping cannot hide the rest of a file. The `function` keyword is
# not recognised: no script uses it, and the awk programs here do.
dup_functions() { # <file>...
  awk '
    FNR == 1 {
      if (hd != "") { print prev ": here-document " hd " never closed"; bad = 1 }
      split("", seen); hd = ""
    }
    { prev = FILENAME }
    hd != "" { if ($0 ~ "^[[:space:]]*" hd "[[:space:]]*$") hd = ""; next }
    /^[[:space:]]*#/ { next }
    match($0, /^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*\(\)[[:space:]]*[{(]/) {
      name = substr($0, RSTART, RLENGTH); sub(/^[[:space:]]*/, "", name); sub(/\(.*/, "", name)
      if (name in seen) { print FILENAME ": " name "() defined at line " seen[name] " and again at line " FNR; bad = 1 }
      else seen[name] = FNR
    }
    {
      line = $0
      while (match(line, /<<-?[[:space:]]*["\047]?[A-Za-z_][A-Za-z0-9_]*/)) {
        before = substr(line, 1, RSTART - 1)
        word = substr(line, RSTART, RLENGTH); line = substr(line, RSTART + RLENGTH)
        if (before ~ /<$/) continue
        sub(/^<<-?[[:space:]]*["\047]?/, "", word); hd = word
      }
    }
    END {
      if (hd != "") { print prev ": here-document " hd " never closed"; bad = 1 }
      exit bad
    }
  ' "$@"
}
expect_pass "functions: no function is defined twice in tests/run.sh or in any script" dup_functions tests/run.sh scripts/*.sh
DF="$TMP/dup-functions"
mkdir -p "$DF"
printf 'a() { :; }\nb() (\n  :\n)\n' >"$DF/good.sh"
printf 'helper() { :; }\nother() { :; }\n  helper() { echo again; }\n' >"$DF/twice.sh"
printf 'b() { :; }\n' >"$DF/also-b.sh"
cat >"$DF/heredocs.sh" <<'HEREDOCS'
cat >x <<'STUB'
main() { :; }
STUB
cat >y <<-EOF
main() { :; }
	EOF
main() { :; }
x=$(cat <<< "y")
HEREDOCS
printf 'cat >x <<STUB\nmain() { :; }\nmain() { :; }\n' >"$DF/unclosed.sh"
expect_pass "functions: distinct names pass" dup_functions "$DF/good.sh"
expect_fail "functions: a name defined twice fails, naming it and both lines" "twice.sh: helper\(\) defined at line 1 and again at line 3" dup_functions "$DF/twice.sh"
expect_pass "functions: the same name in two files is two namespaces" dup_functions "$DF/good.sh" "$DF/also-b.sh"
expect_pass "functions: a stub written by a here-document is another script, and <<< is no here-document" dup_functions "$DF/heredocs.sh"
expect_fail "functions: a here-document never closed fails, never hides the rest of the file" "unclosed.sh: here-document STUB never closed" dup_functions "$DF/unclosed.sh"

# ------------------------------------------------------------- tool pins
# One place for every tool image, so Renovate can keep them current and a bump
# is one line. A digest anywhere else is a pin nobody maintains.
stray_pins() {
  ! grep -nE '@sha256:[a-f0-9]{64}' Makefile scripts/*.sh .github/workflows/*.yaml
}
expect_pass "tool pins: no image digest outside tools.env" stray_pins
tools_env_shape() { # [file, default tools.env]
  awk '
    /^#/ { comment = $0; next }
    /^$/ { comment = ""; next }
    # A tool that is not an image (the RPM lock generator, ADR-003 decision
    # 15): its tag, then on the next line the commit the tag points to.
    version {
      if ($0 !~ /^[A-Z_]+_COMMIT=[a-f0-9]+$/ || length($0) - index($0, "=") != 40) { print "a NAME_VERSION line must be followed by NAME_COMMIT=<40 hex>: " $0; bad = 1 }
      version = 0; comment = ""; next
    }
    /^[A-Z_]+_VERSION=[^[:space:]]+$/ {
      if (comment !~ /^# renovate: datasource=github-tags depName=[^[:space:]]+$/) { print "no github-tags renovate comment above: " $0; bad = 1 }
      version = 1; comment = ""; next
    }
    {
      if ($0 !~ /^[A-Z_]+_IMAGE=[^[:space:]@]+:[^[:space:]@]+@sha256:[a-f0-9]+$/) { print "not NAME_IMAGE=repo:tag@sha256:digest: " $0; bad = 1 }
      if (comment !~ /^# renovate: datasource=docker depName=[^[:space:]]+$/) { print "no renovate comment above: " $0; bad = 1 }
      comment = ""
    }
    END { if (version) { print "a NAME_VERSION line without its NAME_COMMIT"; bad = 1 }; exit bad }
  ' "${1:-tools.env}"
}
expect_pass "tool pins: every tools.env entry is tag@digest with a renovate comment" tools_env_shape
# The OpenShift runner pulls anonymously, from one address, for about 136
# jobs a day: Docker Hub refused yq with 429 Too Many Requests in 35 of them,
# before anything was tested (run 52459539570, SA-11043). yq comes from GHCR,
# where its project publishes the same images.
yq_not_docker_hub() { ! grep -qE '^YQ_IMAGE=(docker\.io/|[a-z0-9-]+/[a-z0-9-]+:)' tools.env; }
expect_pass "tool pins: yq, which every OpenShift job pulls, is not from Docker Hub (SA-11043)" yq_not_docker_hub
# Each name once: a second line for the same pin silently overrides the first
# (two pull requests added NETBIRD_MANAGEMENT_IMAGE, 2026-12-23).
tools_env_unique() { # [file]: fails naming each variable set twice
  local d
  d=$(grep -oE '^[A-Z0-9_]+=' "${1:-tools.env}" | sort | uniq -d)
  [ -z "$d" ] || { echo "set twice in ${1:-tools.env}: $(tr '\n' ' ' <<<"$d")"; return 1; }
}
expect_pass "tool pins: tools.env sets each name once" tools_env_unique
printf 'A_IMAGE=x@sha256:00\nB_IMAGE=y@sha256:11\nA_IMAGE=x@sha256:00\n' >"$TMP/tools-dup.env"
expect_fail "tool pins: a name set twice fails, naming it" "A_IMAGE" tools_env_unique "$TMP/tools-dup.env"
# A test-fixture pin only one image's or stack's tests use lives with it, in
# images/<name>/test-pins.env or stacks/<name>/test-pins.env (story DX.6,
# check 3), so an admission does not edit tools.env. The same shape as
# tools.env; Renovate keeps both current.
test_pins_shape() {
  local f rc=0
  for f in $(test_pins_files); do tools_env_shape "$f" || { echo "in $f"; rc=1; }; done
  return $rc
}
expect_pass "tool pins: every test-pins.env entry is tag@digest with a renovate comment" test_pins_shape
# pins_once [root]: a name is set once in each file; never in both tools.env
# and a test-pins.env (which one would win?); and two images that pin the same
# name pin it at the same digest, or the pin belongs in tools.env.
pins_once() {
  local root=${1:-.} f d rc=0 shared name vals
  for f in "$root/tools.env" $(test_pins_files "$root"); do
    d=$(grep -oE '^[A-Z0-9_]+=' "$f" | sort | uniq -d | tr -d =)
    [ -z "$d" ] || { echo "set twice in ${f#"$root"/}: $(tr '\n' ' ' <<<"$d")"; rc=1; }
  done
  for f in $(test_pins_files "$root"); do
    shared=$(grep -oE '^[A-Z0-9_]+=' "$f" | grep -xF -f <(grep -oE '^[A-Z0-9_]+=' "$root/tools.env") || true)
    [ -z "$shared" ] || { echo "set in both tools.env and ${f#"$root"/}: $(tr -d = <<<"$shared" | tr '\n' ' ')"; rc=1; }
  done
  # shellcheck disable=SC2046 # one path per test-pins.env
  for name in $(cat /dev/null $(test_pins_files "$root") | grep -oE '^[A-Z0-9_]+=' | sort | uniq -d | tr -d =); do
    # shellcheck disable=SC2046
    vals=$(grep -h "^$name=" /dev/null $(test_pins_files "$root") | sort -u | wc -l | tr -d ' ')
    [ "$vals" = 1 ] || { echo "$name is pinned at different digests in two images' test-pins.env: pin it once, in tools.env"; rc=1; }
  done
  return $rc
}
expect_pass "tool pins: each name is set once, in tools.env or test-pins.env files at one digest" pins_once
PO="$TMP/pins-once"
po_case() { # <case> <tools.env line> <images/a line> <images/b line>
  rm -rf "${PO:?}/$1" && mkdir -p "$PO/$1/images/a" "$PO/$1/images/b"
  printf '%s\n' "$2" >"$PO/$1/tools.env"
  [ -z "$3" ] || printf '%s\n' "$3" >"$PO/$1/images/a/test-pins.env"
  [ -z "$4" ] || printf '%s\n' "$4" >"$PO/$1/images/b/test-pins.env"
  echo "$PO/$1"
}
expect_pass "tool pins: one name in two images' test-pins.env at the same digest passes" \
  pins_once "$(po_case same 'T_IMAGE=t:1@sha256:00' 'FOO_IMAGE=f:1@sha256:11' 'FOO_IMAGE=f:1@sha256:11')"
expect_fail "tool pins: a name in both tools.env and a test-pins.env fails, naming both" "both tools.env and images/a/test-pins.env: FOO_IMAGE" \
  pins_once "$(po_case both 'FOO_IMAGE=f:1@sha256:11' 'FOO_IMAGE=f:1@sha256:11' '')"
expect_fail "tool pins: one name pinned at two digests in two images' files fails" "FOO_IMAGE is pinned at different digests" \
  pins_once "$(po_case two-digests 'T_IMAGE=t:1@sha256:00' 'FOO_IMAGE=f:1@sha256:11' 'FOO_IMAGE=f:2@sha256:22')"
expect_fail "tool pins: a name set twice in one test-pins.env fails" "set twice in images/a/test-pins.env: FOO_IMAGE" \
  pins_once "$(po_case twice 'T_IMAGE=t:1@sha256:00' "$(printf 'FOO_IMAGE=f:1@sha256:11\nFOO_IMAGE=f:1@sha256:11')" '')"
# load_image_pins <dir> (scripts/lib.sh) exports a test-pins.env the way
# tools.env is loaded: a variable already set wins; no file, nothing.
mkdir -p "$TMP/lip/images/x"
printf '# renovate: datasource=docker depName=example.com/foo\nFOO_IMAGE=example.com/foo:1@sha256:11\n' >"$TMP/lip/images/x/test-pins.env"
# shellcheck disable=SC2016 # expanded by the bash it runs in
LIP='. scripts/lib.sh && load_image_pins "$1" && bash -c "echo \"\${FOO_IMAGE:-}\""'
lip() { # <preset FOO_IMAGE or empty> <dir>: FOO_IMAGE as a child process of the caller sees it
  if [ -n "$1" ]; then FOO_IMAGE=$1 bash -c "$LIP" _ "$2"; else env -u FOO_IMAGE bash -c "$LIP" _ "$2"; fi
}
lip_export() { [ "$(lip "" "$TMP/lip/images/x")" = example.com/foo:1@sha256:11 ]; }
expect_pass "load_image_pins: exports each pin of the image's test-pins.env" lip_export
lip_preset() { [ "$(lip example.com/foo:0@sha256:00 "$TMP/lip/images/x")" = example.com/foo:0@sha256:00 ]; }
expect_pass "load_image_pins: a variable already set wins" lip_preset
lip_none() { [ -z "$(lip "" "$TMP/lip/images")" ]; }
expect_pass "load_image_pins: a directory with no test-pins.env loads nothing, and passes" lip_none
# Every script that runs one image's or one stack's tests loads its pins.
runs_tests_load_pins() {
  local s rc=0
  for s in smoke-test smoke-kind smoke-openshift retest-image chart-test chart-deploy xpkg-smoke stack-test; do
    grep -q 'load_image_pins "' "scripts/$s.sh" || { echo "scripts/$s.sh does not call load_image_pins"; rc=1; }
  done
  return $rc
}
expect_pass "load_image_pins: every script that runs one image's or stack's tests calls it" runs_tests_load_pins
# Renovate reads test-pins.env with the same manager as tools.env.
renovate_reads_test_pins() {
  local pats p f ok
  pats=$(jq -r '.customManagers[] | select(.description | startswith("Tool images in tools.env")) | .managerFilePatterns[]' renovate.json)
  for f in tools.env images/x/test-pins.env stacks/x/test-pins.env; do
    ok=0
    while IFS= read -r p; do
      p=${p#/} p=${p%/}
      printf '%s\n' "$f" | grep -qE "$p" && ok=1
    done <<<"$pats"
    [ "$ok" = 1 ] || { echo "renovate's tool-pin manager does not read $f"; return 1; }
  done
  ! printf 'images/x/tools.env\n' | grep -qE "$(sed 's#^/##; s#/$##' <<<"$pats" | paste -sd'|' -)" || { echo "it reads images/x/tools.env"; return 1; }
}
expect_pass "renovate: the tool-pin manager reads tools.env and every test-pins.env" renovate_reads_test_pins
# A factory release is tagged <upstream-version>-<release> (ADR-014). Renovate's
# default docker versioning reads -<release> as a variant and offers only a tag
# with the same suffix (9.2.1-2 was offered 9.2.2-2, not 9.2.2-4). Every factory
# image pinned here, and every image the consumer preset covers, is versioned
# with one regex: the release number as the build part (story R.3).
release_versioning() { # <config> <package pattern>...: a docker rule for each pattern, with the release regex
  local cfg=$1 pkg want re ere
  shift
  want='regex:^v?(?<major>\d+)\.(?<minor>\d+)(?:\.(?<patch>\d+))?-(?<build>\d+)$'
  for pkg in "$@"; do
    re=$(jq -r --arg p "$pkg" '[.packageRules[] | select((.matchDatasources // []) == ["docker"] and ((.matchPackageNames // []) | index($p)) and .matchCurrentValue == null) | .versioning] | last // ""' "$cfg")
    [ "$re" = "$want" ] || { echo "$cfg: $pkg is versioned '${re:-docker}', not $want"; return 1; }
  done
  # The regex, as an ERE: the counter is the last group, and nothing else parses.
  ere=$(sed -E 's/^regex://; s/\(\?<[a-z]+>/(/g; s/\(\?:/(/g; s/\\d/[0-9]/g; s/\\\./[.]/g' <<<"$want")
  for t in v0.84.0-16:16 9.2.2-4:4 4.57-5:5 0.64.0-1:1 v3.16.0-10:10; do
    [[ "${t%:*}" =~ $ere ]] && [ "${BASH_REMATCH[${#BASH_REMATCH[@]}-1]}" = "${t#*:}" ] || { echo "$want does not read ${t%:*} with release ${t#*:}"; return 1; }
  done
  for t in sha256-726ccb6023ac06bf02942e63db748cf4332ff4b66b2bdddecc4a6fbe77174b28 sha256-726ccb6023ac.sig latest 9.2.2 v1.2.3-r2 v1.4.0_git20261215.1a27121-1; do
    ! [[ "$t" =~ $ere ]] || { echo "$want reads $t as a release"; return 1; }
  done
}
expect_pass "renovate: the factory's own images and tools are versioned as <upstream-version>-<release> (ADR-014)" \
  release_versioning renovate.json 'ghcr.io/stakater/ubi/**' 'ghcr.io/stakater/tools/**' 'ghcr.io/stakater/hardened/images/**'
expect_pass "renovate: the consumer preset versions the same way (ADR-014)" \
  release_versioning renovate-presets/hardened-artifacts.json 'ghcr.io/stakater/ubi/**' 'ghcr.io/stakater/hardened/images/**' 'registry.stakater.io/**'
printf '{"packageRules":[{"matchDatasources":["docker"],"matchPackageNames":["ghcr.io/stakater/ubi/**"]}]}\n' >"$TMP/renovate-docker.json"
expect_fail "renovate: a factory image left on docker versioning fails" "" release_versioning "$TMP/renovate-docker.json" 'ghcr.io/stakater/ubi/**'
# The RPM lock generator (story U.1) is pinned here like every tool: the image
# it runs in by digest, the tool by tag and commit.
generator_pinned() {
  grep -qE '^UBI_IMAGE=registry\.access\.redhat\.com/ubi9/ubi:[^@]+@sha256:[a-f0-9]{64}$' tools.env &&
    grep -qE '^RPM_LOCKFILE_VERSION=v[0-9]' tools.env && grep -qE '^RPM_LOCKFILE_COMMIT=[a-f0-9]{40}$' tools.env
}
expect_pass "tool pins: the RPM lock generator is pinned in tools.env (UBI image by digest, tool by tag and commit)" generator_pinned
printf '# renovate: datasource=github-tags depName=example/tool\nTOOL_VERSION=v1.0.0\nTOOL_COMMIT=f00029d\n' >"$TMP/tools-short.env"
expect_fail "tool pins: a tool pinned by tag with a short commit fails" "40 hex" tools_env_shape "$TMP/tools-short.env"
printf '# renovate: datasource=github-tags depName=example/tool\nTOOL_VERSION=v1.0.0\n' >"$TMP/tools-nocommit.env"
expect_fail "tool pins: a tool pinned by tag alone fails" "without its NAME_COMMIT" tools_env_shape "$TMP/tools-nocommit.env"
# The Maven lockfile generator (story L.3, ADR-003 decision 18 c): it records
# what one build of the image downloaded. Maven notes per directory which
# repository each file came from, and none for a file it built itself.
ML="$TMP/ml-m2"
mkdir -p "$ML/org/x/lib/1.0" "$ML/org/y/plug/2.redhat-1" "$ML/org/own/mod/3"
printf 'jar' >"$ML/org/x/lib/1.0/lib-1.0.jar" && printf 'pom' >"$ML/org/x/lib/1.0/lib-1.0.pom" && printf 'idx' >"$ML/org/x/lib/1.0/lib-1.0-jar.idx"
printf '#NOTE: internal\n#Wed Dec 16\nlib-1.0.jar>central=\nlib-1.0.pom>central=\n' >"$ML/org/x/lib/1.0/_remote.repositories"
printf 'plug' >"$ML/org/y/plug/2.redhat-1/plug-2.redhat-1.jar" && printf 'plug-2.redhat-1.jar>redhat-ga=\n' >"$ML/org/y/plug/2.redhat-1/_remote.repositories"
printf 'own' >"$ML/org/own/mod/3/mod-3.jar" && printf 'mod-3.jar>=\n' >"$ML/org/own/mod/3/_remote.repositories"
mkdir -p "$TMP/ml-rec"
expect_pass "maven-lockfile record: writes a lockfile" bash -c "scripts/maven-lockfile.sh record '$ML' x 1.0 >'$TMP/ml-rec/lockfile.json'"
expect_pass "maven-lockfile record: names every downloaded file at its repository, and none built here or made by a plugin" \
  test "$(jq -r '[.dependencies[].resolved] | join(" ")' "$TMP/ml-rec/lockfile.json")" = "https://maven-central.storage-download.googleapis.com/maven2/org/x/lib/1.0/lib-1.0.jar https://maven-central.storage-download.googleapis.com/maven2/org/x/lib/1.0/lib-1.0.pom https://maven.repository.redhat.com/ga/org/y/plug/2.redhat-1/plug-2.redhat-1.jar"
expect_pass "maven-lockfile record: coordinates and sha256 of each" \
  test "$(jq -r '.dependencies[0] | [.groupId, .artifactId, .version, .checksumAlgorithm, .checksum] | join(" ")' "$TMP/ml-rec/lockfile.json")" = "org.x lib 1.0 SHA-256 $(printf jar | { sha256sum 2>/dev/null || shasum -a 256; } | cut -d' ' -f1)"
cp -R "$ML" "$TMP/ml-m2-other" && printf 'plug-2.redhat-1.jar>evil=\n' >"$TMP/ml-m2-other/org/y/plug/2.redhat-1/_remote.repositories"
expect_fail "maven-lockfile record: a file from a repository it does not know fails" "evil" scripts/maven-lockfile.sh record "$TMP/ml-m2-other" x 1.0
cp -R "$ML" "$TMP/ml-m2-gone" && rm "$TMP/ml-m2-gone/org/x/lib/1.0/lib-1.0.pom"
expect_fail "maven-lockfile record: a noted file that is missing fails" "" scripts/maven-lockfile.sh record "$TMP/ml-m2-gone" x 1.0
mkdir -p "$TMP/ml-m2-empty"
expect_fail "maven-lockfile record: a repository with no download fails" "nothing" scripts/maven-lockfile.sh record "$TMP/ml-m2-empty" x 1.0
# check and unpack (prefetch.sh, after fetching the lockfile image by digest):
# only lockfile.json and PROVENANCE.json, every artifact with a URL and a
# checksum. unpack prints the directory Hermeto reads.
expect_pass "maven-lockfile check: a lockfile with every URL and checksum passes" scripts/maven-lockfile.sh check "$TMP/ml-rec"
for f in resolved checksum; do
  mkdir -p "$TMP/ml-no-$f" && jq --arg f "$f" '.dependencies[0][$f] = ""' "$TMP/ml-rec/lockfile.json" >"$TMP/ml-no-$f/lockfile.json"
  expect_fail "maven-lockfile check: an empty $f fails" "org.x:lib:1.0" scripts/maven-lockfile.sh check "$TMP/ml-no-$f"
done
expect_fail "maven-lockfile check: no lockfile at all fails" "no lockfile.json" scripts/maven-lockfile.sh check "$TMP/ml-m2-empty"
echo '{}' >"$TMP/ml-rec/PROVENANCE.json" && echo 'echo pwned' >"$TMP/ml-rec/build.sh"
(cd "$TMP/ml-rec" && tar -cf "$TMP/ml-ok.tar" lockfile.json PROVENANCE.json && tar -cf "$TMP/ml-extra.tar" lockfile.json build.sh && ln -s /etc/passwd PROVENANCE.lnk && rm PROVENANCE.json && mv PROVENANCE.lnk PROVENANCE.json && tar -cf "$TMP/ml-link.tar" lockfile.json PROVENANCE.json)
(cd "$TMP/ml-no-checksum" && tar -cf "$TMP/ml-nosum.tar" lockfile.json)
mkdir -p "$TMP/ml-src" "$TMP/ml-src2"
expect_pass "maven-lockfile unpack: prints the directory it made" test "$(scripts/maven-lockfile.sh unpack "$TMP/ml-ok.tar" "$TMP/ml-src")" = .hermeto-maven
expect_pass "maven-lockfile unpack: the lockfile is in it" test -s "$TMP/ml-src/.hermeto-maven/lockfile.json"
expect_fail "maven-lockfile unpack: a source that already has the directory fails" "already" scripts/maven-lockfile.sh unpack "$TMP/ml-ok.tar" "$TMP/ml-src"
expect_fail "maven-lockfile unpack: any other file fails" "build.sh" scripts/maven-lockfile.sh unpack "$TMP/ml-extra.tar" "$TMP/ml-src2"
expect_fail "maven-lockfile unpack: a link fails" "plain files" scripts/maven-lockfile.sh unpack "$TMP/ml-link.tar" "$TMP/ml-src2"
expect_fail "maven-lockfile unpack: a lockfile without a checksum fails" "org.x:lib:1.0" scripts/maven-lockfile.sh unpack "$TMP/ml-nosum.tar" "$TMP/ml-src2"

# -------------------------------------------------------------- secrets
# No Red Hat secret (ADR-002 rev 27, story DS.5): nothing goes to Red Hat,
# so no workflow or script reads the Partner Connect API key.
no_pyxis_token() {
  ! grep -rn 'RH_PYXIS_TOKEN' .github/workflows scripts
}
expect_pass "secrets: no workflow or script reads RH_PYXIS_TOKEN (ADR-002 rev 27)" no_pyxis_token
# No repository secret is named per image, and none is read by a computed
# name: that hands the job every secret (zizmor overprovisioned-secrets).
no_per_image_secrets() {
  ! grep -rnE 'RH_REGISTRY_(USER|PASSWORD)_|secretSuffix|secrets\[format' \
    .github/workflows scripts images README.md CLAUDE.md docs/setup.md .claude/skills
}
expect_pass "secrets: no secret is named per image" no_per_image_secrets

# ---------------------------------------------------------------- linters
# Each linter target must reject its broken fixture. A linter that cannot fail
# is not a check.
expect_fail "hadolint rejects a bad Containerfile" "DL[0-9]+" \
  make -s lint-containerfiles CONTAINERFILES="$FIX/bad/Containerfile"
expect_fail "shellcheck rejects a bad script" "SC[0-9]+" \
  make -s lint-shell SHELL_SCRIPTS="$FIX/bad/bad.sh"
expect_fail "actionlint rejects a bad workflow" "bad.yaml" \
  make -s lint-workflows WORKFLOWS="$FIX/bad/workflows/bad.yaml"
# zizmor (Hardened Actions, SA-9820): the fixture checks out a pull request's
# code under pull_request_target, puts its title into a script, and uses an
# action by tag.
expect_fail "zizmor rejects an insecure workflow" "dangerous-triggers|template-injection|unpinned-uses" \
  make -s lint-workflows-security WORKFLOWS="$FIX/bad/workflows/insecure.yaml"
expect_fail "renovate validator rejects a bad config" "" \
  make -s check-renovate RENOVATE_CONFIG="$FIX/bad/renovate.json"
# Renovate cannot derive the name of an untagged commit, so the rule that
# turns it off must match every form (ADR-002 rev 16, 18, 20, 25), and not a
# release.
untagged_rule() { # <version>: the disabled rule matches it
  jq -r '.packageRules[] | select(.enabled == false and .matchCurrentValue != null) | .matchCurrentValue' renovate.json |
    sed -E 's#^/(.*)/$#\1#' | while IFS= read -r re; do printf '%s\n' "$1" | grep -Eq -- "$re" && echo hit; done | grep -q hit
}
for v in v0.0.0-20261215000003-1a27121a9a93 v0.1.42-g0123456 v6.5-gb8617ca v1.4.0_git20261215.1a27121 v0.0.0_git20261215_2.1a27121; do
  expect_pass "renovate: leaves the untagged name $v alone" untagged_rule "$v"
done
expect_fail "renovate: does not leave a release alone" "" untagged_rule v1.4.0
# One image per release line: a rule holds each image's upstream to its own
# line (SA-10541, SA-10543, SA-10728, SA-10787). line_rule <dir> <depName>
# <allowed> <refused>: a rule for that depName and images/<dir>/** has an
# allowedVersions regex that takes the first version and refuses the second.
line_rule() {
  local re
  re=$(jq -r --arg d "$2" --arg f "images/$1/**" \
    '[.packageRules[] | select((.matchPackageNames // []) | index($d)) | select((.matchFileNames // []) | index($f)) | .allowedVersions // empty] | last // empty' renovate.json)
  [ -n "$re" ] || { echo "no allowedVersions rule for $2 in images/$1"; return 1; }
  re=${re#/} re=${re%/}
  printf '%s\n' "$3" | grep -Eq -- "$re" || { echo "images/$1: /$re/ refuses $3"; return 1; }
  ! printf '%s\n' "$4" | grep -Eq -- "$re" || { echo "images/$1: /$re/ allows $4"; return 1; }
}
expect_pass "renovate: redis-8-4 stays on 8.4" line_rule redis-8-4 redis/redis 8.4.3 8.12.0
expect_pass "renovate: redis-7-2 stays on 7.2" line_rule redis-7-2 redis/redis 7.2.12 7.4.0
expect_pass "renovate: redis-8-12 stays on 8.12 (SA-10728)" line_rule redis-8-12 redis/redis 8.12.3 8.14.0
expect_pass "renovate: redis-8-12 refuses an 8.12 release candidate" line_rule redis-8-12 redis/redis 8.12.3 8.12-rc1
expect_pass "renovate: nodejs-26 stays on 26 (SA-10787)" line_rule nodejs-26 nodejs/node v26.16.0 v27.0.0
expect_pass "renovate: nodejs-26 refuses a 26 release candidate" line_rule nodejs-26 nodejs/node v26.16.0 v26.0.0-rc.1
expect_fail "renovate: an image with no line rule fails" "no allowedVersions rule for redis/redis in images/none" \
  line_rule none redis/redis 8.12.3 8.14.0
# openjdk/jdk25u tags each GA build jdk-<version>-ga, besides the build tags
# jdk-<version>+<n> (SA-10807). jdk_tag <tag> <version or empty>: the
# extractVersion of the java-jdk and java-jre rule reads <tag> as <version>,
# or not at all.
jdk_tag() {
  local d r re got
  for d in java-jdk java-jre; do
    r=$(jq -c --arg f "images/$d/**" '[.packageRules[] | select((.matchPackageNames // []) | index("openjdk/jdk25u")) | select((.matchFileNames // []) | index($f))] | last // empty' renovate.json)
    [ -n "$r" ] || { echo "no openjdk/jdk25u rule for images/$d"; return 1; }
    [ "$(jq -r '.versioning // ""' <<<"$r")" = loose ] || { echo "images/$d: versioning is not loose (25.0.5.1 has four parts)"; return 1; }
    re=$(jq -r '.extractVersion // ""' <<<"$r")
    [ -n "$re" ] || { echo "images/$d: no extractVersion"; return 1; }
    got=$(RE=$re perl -ne 'print $+{version} if /$ENV{RE}/' <<<"$1")
    [ "$got" = "$2" ] || { echo "images/$d: $1 reads as '$got', not '$2'"; return 1; }
  done
}
expect_pass "renovate: jdk-25.0.6-ga is 25.0.6 (SA-10807)" jdk_tag jdk-25.0.6-ga 25.0.6
expect_pass "renovate: jdk-25.0.5.1-ga is 25.0.5.1" jdk_tag jdk-25.0.5.1-ga 25.0.5.1
expect_pass "renovate: a build tag jdk-25.0.6+7 is not a release" jdk_tag jdk-25.0.6+7 ""
# A quoted upstream.version (version: "25.0.5.1", as YAML needs for 4.60 or
# 17.10) is read without its quotes and written back with them; an unquoted
# one by the other manager. yaml_manager <version line>: exactly one image.yaml
# manager matches, its currentValue has no quotes, and its template keeps the
# line's quoting.
yaml_manager() {
  local text n=0 i re cv tpl
  text=$(printf '  # renovate: datasource=github-tags depName=example/x\n%s\n  commit: %040d\n' "$1" 0)
  for i in $(jq -r '.customManagers | to_entries[] | select(.value.managerFilePatterns | index("/^images/[^/]+/image\\.yaml$/")) | .key' renovate.json); do
    re=$(jq -r ".customManagers[$i].matchStrings[0]" renovate.json)
    cv=$(RE=$re perl -0777 -ne 'print $+{currentValue} if /$ENV{RE}/' <<<"$text")
    [ -n "$cv" ] || continue
    n=$((n + 1))
    case $cv in *'"'*) echo "currentValue keeps the quotes: $cv"; return 1 ;; esac
    tpl=$(jq -r ".customManagers[$i].autoReplaceStringTemplate" renovate.json)
    case $1 in
      *'"'*) grep -qF 'version: "{{{newValue}}}"' <<<"$tpl" || { echo "the template drops the quotes"; return 1; } ;;
      *) grep -qF 'version: {{{newValue}}}' <<<"$tpl" || { echo "the template adds quotes"; return 1; } ;;
    esac
  done
  [ "$n" = 1 ] || { echo "$n image.yaml managers match '$1'"; return 1; }
}
expect_pass "renovate: an unquoted upstream.version is read by one manager" yaml_manager '  version: v1.2.3'
expect_pass "renovate: a quoted upstream.version is read without quotes and kept quoted (SA-10807)" yaml_manager '  version: "25.0.5.1"'
# A name pinned in more than one test-pins.env must hold one digest
# (pins_once), so Renovate must move every copy in one pull request
# (SA-10777). pins_grouped [root] [renovate.json]: every such name has one
# depName, and a rule that sets a groupName covers each of its files, naming
# the same group for all of them.
pins_grouped() {
  local root=${1:-.} cfg=${2:-renovate.json} name f dn deps groups g rc=0
  # shellcheck disable=SC2046 # one path per test-pins.env
  for name in $(cat /dev/null $(test_pins_files "$root") | grep -oE '^[A-Z0-9_]+=' | sort | uniq -d | tr -d =); do
    deps='' groups=''
    for f in $(test_pins_files "$root"); do
      grep -q "^$name=" "$f" || continue
      dn=$(grep -B1 "^$name=" "$f" | sed -n 's/^# renovate: .*depName=\([^[:space:]]*\).*/\1/p' | head -1)
      deps="$deps$dn"$'\n'
      g=$(jq -r --arg f "${f#"$root"/}" --arg d "$dn" '
        def glob: gsub("\\."; "\\.") | gsub("\\*\\*"; "@GLOBSTAR@") | gsub("\\*"; "[^/]*") | gsub("@GLOBSTAR@"; ".*") | "^" + . + "$";
        [.packageRules[] | select(.groupName != null)
          | select((.matchFileNames // null) == null or any(.matchFileNames[]; . as $p | $f | test($p | glob)))
          | select(((.matchDepNames // []) + (.matchPackageNames // [])) as $n | ($n | length) == 0 or ($n | index($d)))
          | .groupName | gsub("\\{\\{\\{?depName\\}?\\}\\}"; $d)] | last // ""' "$cfg")
      [ -n "$g" ] || { echo "$name in ${f#"$root"/} is in no Renovate group"; rc=1; }
      groups="$groups$g"$'\n'
    done
    [ "$(printf '%s' "$deps" | sort -u | wc -l | tr -d ' ')" = 1 ] || { echo "$name has more than one depName"; rc=1; }
    [ "$(printf '%s' "$groups" | sort -u | wc -l | tr -d ' ')" = 1 ] || { echo "$name is in more than one Renovate group"; rc=1; }
  done
  return $rc
}
expect_pass "renovate: every name pinned in two test-pins.env moves in one pull request" pins_grouped
mariadb_grouped() { # the case SA-10777 found, by name
  local root="$TMP/pg-mariadb"
  rm -rf "$root" && mkdir -p "$root/images" && cp -R images/mariadb-operator images/mysqld-exporter "$root/images/"
  grep -q '^MARIADB_IMAGE=' "$root/images/mariadb-operator/test-pins.env" &&
    grep -q '^MARIADB_IMAGE=' "$root/images/mysqld-exporter/test-pins.env" &&
    pins_grouped "$root"
}
expect_pass "renovate: MARIADB_IMAGE of mariadb-operator and mysqld-exporter is one group (SA-10777)" mariadb_grouped
PG="$TMP/pins-grouped"
pg_case() { # <case> <depName a> <depName b> <renovate.json>: two images pin FOO_IMAGE
  rm -rf "${PG:?}/$1" && mkdir -p "$PG/$1/images/a" "$PG/$1/images/b"
  printf '# renovate: datasource=docker depName=%s\nFOO_IMAGE=f:1@sha256:11\n' "$2" >"$PG/$1/images/a/test-pins.env"
  printf '# renovate: datasource=docker depName=%s\nFOO_IMAGE=f:1@sha256:11\n' "$3" >"$PG/$1/images/b/test-pins.env"
  printf '%s\n' "$4" >"$PG/$1/renovate.json"
  echo "$PG/$1 $PG/$1/renovate.json"
}
# shellcheck disable=SC2046 # two arguments
expect_fail "renovate: a name in two test-pins.env with no group fails, naming it" "FOO_IMAGE in images/a/test-pins.env is in no Renovate group" \
  pins_grouped $(pg_case none example.com/f example.com/f '{"packageRules":[{"matchPackageNames":["example.com/f"],"automerge":false}]}')
# shellcheck disable=SC2046
expect_fail "renovate: a group that covers only one of the files fails" "FOO_IMAGE in images/b/test-pins.env is in no Renovate group" \
  pins_grouped $(pg_case one-file example.com/f example.com/f '{"packageRules":[{"matchFileNames":["images/a/**"],"groupName":"f"}]}')
# shellcheck disable=SC2046
expect_fail "renovate: one name with two depNames fails" "FOO_IMAGE has more than one depName" \
  pins_grouped $(pg_case two-deps example.com/f example.com/g '{"packageRules":[{"matchFileNames":["images/*/test-pins.env"],"groupName":"pin {{{depName}}}"}]}')
# shellcheck disable=SC2046
expect_pass "renovate: a group by depName over every test-pins.env passes" \
  pins_grouped $(pg_case by-dep example.com/f example.com/f '{"packageRules":[{"matchFileNames":["images/*/test-pins.env"],"groupName":"pin {{{depName}}}"}]}')
# tests/e2e (ADR-010 decision 10): gofmt and go vet. The fixture is badly
# formatted and passes a string to %d.
expect_fail "gofmt rejects a badly formatted Go file" "bad.go" \
  make -s lint-go GO_DIR="$FIX/bad/go"
expect_fail "go vet rejects a wrong format verb" "format %d" \
  make -s lint-go GO_DIR="$FIX/bad/go" GOFMT=0

# --------------------------------------------------------- check-image.sh
expect_pass "check-image: good fixture passes" scripts/check-image.sh "$FIX/image-good"


# name | file | sed expression | rule the error must name
while IFS='|' read -r name file expr rule; do
  [ -z "$name" ] && continue
  dir=$(mutate "$name" "$file" "$expr")
  expect_fail "check-image: $name fails rule $rule" "rule $rule:" scripts/check-image.sh "$dir"
done <<'CASES'
kind-bundle|image.yaml|s/^kind: container/kind: bundle/|1
name-mismatch|image.yaml|s/^name: image-good/name: other/|2
repo-not-https|image.yaml|s#repo: https://#repo: git://#|3
version-empty|image.yaml|s/version: v1.2.3/version: ""/|3
commit-short|image.yaml|s/commit: 0123456789abcdef0123456789abcdef01234567/commit: 0123456/|3
license-todo|image.yaml|s/license: Apache-2.0/license: TODO/|4
renovate-comment-missing|image.yaml|/# renovate:/d|5
prefetch-not-json|image.yaml|s/prefetch: .*/prefetch: 'not json'/|6
prefetch-generic|image.yaml|s/"type": "gomod"/"type": "generic"/|6
version-drift|Containerfile|s/^ARG UPSTREAM_VERSION=v1.2.3/ARG UPSTREAM_VERSION=v1.2.2/|8
commit-drift|Containerfile|s/^ARG UPSTREAM_COMMIT=0123/ARG UPSTREAM_COMMIT=ffff/|8
base-arg-missing|Containerfile|/^ARG BASE_IMAGE=/d|9
base-unpinned|Containerfile|s/^ARG BASE_TAG=latest@sha256:.*/ARG BASE_TAG=latest/|10
toolchain-unpinned|Containerfile|s/^ARG GO_TAG=1.27.3@sha256:.*/ARG GO_TAG=1.27.3/|10
from-literal-unpinned|Containerfile|s#^FROM docker.io/library/golang:.* AS build#FROM docker.io/library/golang:1.27.3 AS build#|10
test-command-missing|image.yaml|/^  command:/d|11
test-command-empty|image.yaml|s/^  command: .*/  command: []/|11
smoke-port-not-a-number|image.yaml|s/^  port: 8080/  port: http/|14
smoke-port-out-of-range|image.yaml|s/^  port: 8080/  port: 70000/|14
smoke-path-relative|image.yaml|s#^  path: /healthz#  path: healthz#|14
smoke-missing|image.yaml|/^smoke:/,/^      mode: test/d|14
smoke-file-relative-path|image.yaml|s#^    /etc/example/config.yaml:#    etc/example/config.yaml:#|14
tags-missing|image.yaml|/^tags:/d|15
visibility-unknown|image.yaml|s/^consumers: \[\]/staging: {visibility: internal}/|16
tags-not-slugs|image.yaml|s/^tags: .*/tags: ["Not A Slug"]/|15
label-missing-in-containerfile|Containerfile|/org.opencontainers.image.base.digest/d|15
base-registry-not-red-hat|Containerfile|s#^ARG BASE_REGISTRY=.*#ARG BASE_REGISTRY=docker.io#|26
base-not-ubi|Containerfile|s#^ARG BASE_IMAGE=.*#ARG BASE_IMAGE=library/alpine#|26
base-hardened-image-of-another-product|Containerfile|s#^ARG BASE_IMAGE=.*#ARG BASE_IMAGE=hi/nginx#|26
base-hardened-image-unpinned|Containerfile|s#^ARG BASE_IMAGE=.*#ARG BASE_IMAGE=hi/image-good#; s#^ARG BASE_TAG=.*#ARG BASE_TAG=9.2.1#|10
upstream-image-missing|image.yaml|/^  image: /d|35
upstream-image-fixed-version|image.yaml|s/^  image: .*/  image: example.com\/example:1.2.3/|35
upstream-image-by-digest|image.yaml|s/^  image: .*/&@sha256:0000000000000000000000000000000000000000000000000000000000000000/|35
parity-unknown-difference|image.yaml|s/^  - difference: entrypoint/  - difference: entrypoints/|35
parity-no-reason|image.yaml|/^    reason: ours runs the binary/d|35
licence-not-in-policy|image.yaml|s/license: Apache-2.0/license: WTFPL/|37
licence-never|image.yaml|s/license: Apache-2.0/license: BUSL-1.1/|37
licence-ask-first-no-signoff|image.yaml|s/license: Apache-2.0/license: AGPL-3.0-only/|37
CASES
# -------------------------------------- check-image.sh: licences (rule 37)
# rule 37 (story Q.1, gate 6): the licence policy is data, docs/licences.yaml.
# An ask-first licence passes only with the owner's sign-off for this image,
# in the image's own file docs/licences/images/<name>.yaml (story DX.6: one
# file per image, so two admissions never edit the same file).
# LICENCE_SIGNOFFS=<dir> reads the sign-offs from another directory (tests).
lic_policy() { # <case-name> [extra lines]: a policy file
  local f="$TMP/$1.licences.yaml"
  { printf 'licences:\n  Apache-2.0: allowed\n  AGPL-3.0-only: ask-first\n  BUSL-1.1: never\n'
    [ -z "${2:-}" ] || printf '%s\n' "$2"; } >"$f"
  echo "$f"
}
lic_signoffs() { # <case-name> <sign-off lines for image-good, or empty>: a sign-off directory
  local d="$TMP/$1.signoffs"
  mkdir -p "$d"
  [ -z "$2" ] || printf 'signoff:\n%s\n' "$2" >"$d/image-good.yaml"
  echo "$d"
}
SIGNOFF='  license: AGPL-3.0-only
  by: Rasheed Amir (owner)
  date: 2026-11-28
  version: v1.2.3'
SIGNED="$(lic_signoffs signed "$SIGNOFF")"
dir=$(mutate licence-ask-first-signed image.yaml 's/license: Apache-2.0/license: AGPL-3.0-only/')
expect_pass "check-image: an ask-first licence with the owner's sign-off passes rule 37" \
  env LICENCE_POLICY="$(lic_policy signed)" LICENCE_SIGNOFFS="$SIGNED" scripts/check-image.sh "$dir"
expect_fail "check-image: an ask-first licence with no sign-off file fails rule 37, naming the file" \
  "rule 37:.*docs/licences/images/image-good.yaml" \
  env LICENCE_POLICY="$(lic_policy unsigned)" LICENCE_SIGNOFFS="$(lic_signoffs unsigned "")" scripts/check-image.sh "$dir"
mkdir -p "$TMP/notes-only.signoffs"
printf 'notes: |\n  compiled in: nothing\n' >"$TMP/notes-only.signoffs/image-good.yaml"
expect_fail "check-image: a licence file with notes but no signoff fails rule 37" "rule 37:.*sign-off" \
  env LICENCE_POLICY="$(lic_policy notes-only)" LICENCE_SIGNOFFS="$TMP/notes-only.signoffs" scripts/check-image.sh "$dir"
expect_fail "check-image: a sign-off for another licence fails rule 37" "rule 37:.*MPL-2.0" \
  env LICENCE_POLICY="$(lic_policy other-licence)" LICENCE_SIGNOFFS="$(lic_signoffs other-licence "${SIGNOFF/AGPL-3.0-only/MPL-2.0}")" scripts/check-image.sh "$dir"
expect_fail "check-image: a sign-off without a date fails rule 37" "rule 37:.*date" \
  env LICENCE_POLICY="$(lic_policy no-date)" LICENCE_SIGNOFFS="$(lic_signoffs no-date "$(grep -v date <<<"$SIGNOFF")")" scripts/check-image.sh "$dir"
expect_fail "check-image: a sign-off left in docs/licences.yaml (signoffs) fails and says where it moved" \
  "signoffs.*docs/licences/images/" \
  env LICENCE_POLICY="$(lic_policy old-place "signoffs:
  image-good:
  ${SIGNOFF//$'\n'/$'\n'  }")" LICENCE_SIGNOFFS="$SIGNED" scripts/check-image.sh "$FIX/image-good"
expect_fail "check-image: a policy it cannot read fails, never passes" "licences" \
  env LICENCE_POLICY="$TMP/no-such-licences.yaml" scripts/check-image.sh "$FIX/image-good"
expect_pass "licences.yaml: holds only the policy, no sign-offs (they are in docs/licences/images/)" \
  bash -c "! grep -qE '^signoffs:' docs/licences.yaml"
licence_files_match() { # every docs/licences/images/<name>.yaml names an image, holds only known keys, and a sign-off with that image's licence
  local rc=0 f name lic keys yq
  yq=$(grep '^YQ_IMAGE=' tools.env | cut -d= -f2-)
  for f in docs/licences/images/*.yaml; do
    [ -f "$f" ] || { echo "no files in docs/licences/images"; return 1; }
    name=$(basename "$f" .yaml)
    [ -f "images/$name/image.yaml" ] || { echo "$f: no images/$name"; rc=1; continue; }
    keys=$("${ENGINE:-docker}" run --rm -i "$yq" -r 'keys | .[]' <"$f") || { echo "$f: not YAML"; rc=1; continue; }
    while IFS= read -r k; do
      case "$k" in signoff | compiledIn | notes | packages) ;; *) echo "$f: unknown key $k (signoff, compiledIn, notes, packages)"; rc=1 ;; esac
    done <<<"$keys"
    grep -qx signoff <<<"$keys" || continue
    lic=$("${ENGINE:-docker}" run --rm -i "$yq" -r '.signoff.license' <"$f")
    grep -qE "^  license: $lic\$" "images/$name/image.yaml" || { echo "$f: the sign-off is for $lic, not the image's licence"; rc=1; }
  done
  return $rc
}
expect_pass "licences: every docs/licences/images file names an image of this repository, with that licence" licence_files_match

# check-source-licence.sh (story Q.1, gate 6): the upstream source's licence
# scan finds upstream.license and nothing in 'never'. Fixture reports stand in
# for trivy's.
SL="$TMP/source-licence"
mkdir -p "$SL"
sl_report() { # <name> <licence:file>...: a trivy-shaped licence report
  local n=$1 lic f items=""
  shift
  for x in "$@"; do
    lic=${x%%:*} f=${x#*:}
    items="$items{\"Name\":\"$lic\",\"FilePath\":\"$f\"},"
  done
  printf '{"Results":[{"Class":"license-file","Licenses":[%s]}]}\n' "${items%,}" >"$SL/$n.json"
  echo "$SL/$n.json"
}
sl() { SOURCE_LICENCE_SCAN="$1" scripts/check-source-licence.sh "$2" "$SL/no-source" "$SL/ev-$(basename "$1" .json)"; }
expect_pass "source licence: the declared licence found, nothing never, passes" \
  sl "$(sl_report ok Apache-2.0:LICENSE MIT:ui/LICENSE)" "$FIX/image-good"
expect_fail "source licence: the declared licence not found fails, naming what was" "does not find it.*MIT" \
  sl "$(sl_report missing MIT:LICENSE)" "$FIX/image-good"
expect_fail "source licence: a 'never' licence anywhere in the source fails, with its file" "never.*BUSL-1.1: vendor/x/LICENSE" \
  sl "$(sl_report busl Apache-2.0:LICENSE BUSL-1.1:vendor/x/LICENSE)" "$FIX/image-good"
expect_fail "source licence: a 'never' licence inside an expression fails" "never.*SSPL-1.0" \
  sl "$(sl_report expr Apache-2.0:LICENSE '(SSPL-1.0 OR AGPL-3.0):redis/LICENSE')" "$FIX/image-good"
expect_pass "source licence: BSL-1.0 (Boost) is not BUSL-1.1" \
  sl "$(sl_report boost Apache-2.0:LICENSE BSL-1.0:third_party/boost/LICENSE)" "$FIX/image-good"
dir=$(mutate source-agpl image.yaml 's/license: Apache-2.0/license: AGPL-3.0-only/')
expect_pass "source licence: trivy's AGPL-3.0 matches upstream.license AGPL-3.0-only" \
  sl "$(sl_report agpl AGPL-3.0:LICENSE)" "$dir"
printf 'not json\n' >"$SL/garbage.json"
expect_fail "source licence: a report that is not trivy's fails, never passes" "not a trivy report" \
  sl "$SL/garbage.json" "$FIX/image-good"
expect_fail "source licence: no source to scan fails" "no source" \
  scripts/check-source-licence.sh "$FIX/image-good" "$SL/no-source"
expect_pass "source licence: the evidence lists each licence and its file" \
  grep -qx "$(printf 'MIT\tui/LICENSE')" "$SL/ev-ok/source-licences.txt"

# The scan itself (SA-10867): trivy's default --timeout is 5m, and the JDK's
# source (70,000 files) ran out of it on busy runners ("semaphore acquire:
# context deadline exceeded", exactly 5m after trivy started). The script
# passes an explicit, longer one, SOURCE_LICENCE_TIMEOUT; a scan that still
# runs out fails, saying so. A wrapper engine stands in for trivy and hands
# every other container (yq) to the real engine.
mkdir -p "$SL/src"
cat >"$SL/engine" <<'STUB'
#!/usr/bin/env bash
for a in "$@"; do
  [ "$a" = "$STUB_TRIVY" ] || continue
  printf '%s\n' "$*" >"$STUB_ARGS"
  case "$STUB_MODE" in
  ok) cat "$STUB_REPORT" ;;
  deadline)
    echo "2026-12-26T17:26:20Z	FATAL	Fatal error	run error: fs scan error: scan error: scan failed: failed analysis: analyze with traversal: walk dir error: unknown error with /src/a.java: failed to analyze file: analyze file (a.java): semaphore acquire: context deadline exceeded" >&2
    exit 1
    ;;
  esac
  exit 0
done
exec "$REAL_ENGINE" "$@"
STUB
chmod +x "$SL/engine"
sl_scan() { # <mode> [VAR=value...]: the script's own scan, with the stub trivy
  local mode=$1
  shift
  rm -f "$SL/trivy-args"
  env ENGINE="$SL/engine" REAL_ENGINE="${ENGINE:-docker}" STUB_TRIVY=stub.invalid/trivy:test TRIVY_IMAGE=stub.invalid/trivy:test \
    STUB_ARGS="$SL/trivy-args" STUB_MODE="$mode" STUB_REPORT="$SL/ok.json" "$@" \
    scripts/check-source-licence.sh "$FIX/image-good" "$SL/src"
}
sl_timeout() { # <expected duration> [VAR=value...]: the scan passes and trivy was given --timeout <duration>
  local want=$1
  shift
  sl_scan ok "$@" || return 1
  grep -q -- "--timeout $want " "$SL/trivy-args" || {
    echo "trivy was run with: $(cat "$SL/trivy-args" 2>/dev/null)"
    return 1
  }
}
expect_pass "source licence: the scan gets an explicit timeout, 30m by default, not trivy's 5m (SA-10867)" \
  sl_timeout 30m
expect_pass "source licence: SOURCE_LICENCE_TIMEOUT sets the scan's timeout" \
  sl_timeout 45m SOURCE_LICENCE_TIMEOUT=45m
expect_fail "source licence: a scan that runs out of time fails, naming the timeout and how to raise it" \
  "did not finish within 30m.*SOURCE_LICENCE_TIMEOUT" sl_scan deadline
expect_fail "source licence: a scan that runs out of time shows trivy's own error" \
  "context deadline exceeded" sl_scan deadline
expect_fail "source licence: a timeout that is not a duration fails before scanning" \
  "SOURCE_LICENCE_TIMEOUT.*not a duration" sl_scan ok SOURCE_LICENCE_TIMEOUT=soon

# Story Q.2 (SA-10506): upstream offers a choice of licences and we take one.
# upstream.licenseChoice lists what upstream offers (offers) and the file that
# says so (statedIn). check-image rule 38 checks its shape; rule 37 still
# applies to the licence taken. The source gate sets aside a 'never' finding
# only if it is one of the offers and found in statedIn; every other 'never'
# finding still fails. Redis 8 is the case: LICENSE.txt offers RSALv2, SSPLv1
# or AGPLv3, and trivy 0.76.2 reports AGPL-3.0 and SSPL-1.0 in it.
CHOICE_POLICY="$TMP/choice.licences.yaml"
printf '%s\n' 'licences:' '  Apache-2.0: allowed' '  BSD-3-Clause: allowed' '  AGPL-3.0-only: ask-first' \
  '  BUSL-1.1: never' '  SSPL-1.0: never' '  LicenseRef-RSALv2: never' >"$CHOICE_POLICY"
choice_dir() { # <case> <license> <licenseChoice lines, two-space indented under upstream>: an image directory
  local dir
  dir=$(mutate "$1" image.yaml "s/license: Apache-2.0/license: $2/")
  ADD="$3" awk '{ print } /^  license: / && ENVIRON["ADD"] != "" { print ENVIRON["ADD"] }' "$dir/image.yaml" >"$dir/image.yaml.new"
  mv "$dir/image.yaml.new" "$dir/image.yaml"
  echo "$dir"
}
REDIS_CHOICE='  licenseChoice:
    offers: [LicenseRef-RSALv2, SSPL-1.0, AGPL-3.0-only]
    statedIn: LICENSE.txt'
choice=$(choice_dir choice-ok AGPL-3.0-only "$REDIS_CHOICE")
expect_pass "check-image: a licence choice that takes one of the offers passes rules 37 and 38" \
  env LICENCE_POLICY="$CHOICE_POLICY" LICENCE_SIGNOFFS="$SIGNED" scripts/check-image.sh "$choice"
dir=$(choice_dir choice-not-taken AGPL-3.0-only "${REDIS_CHOICE/, AGPL-3.0-only/}")
expect_fail "check-image: upstream.license not among the offers fails rule 38" "rule 38:.*AGPL-3.0-only.*offers" \
  env LICENCE_POLICY="$CHOICE_POLICY" LICENCE_SIGNOFFS="$SIGNED" scripts/check-image.sh "$dir"
dir=$(choice_dir choice-unknown-offer AGPL-3.0-only "${REDIS_CHOICE/SSPL-1.0/WTFPL}")
expect_fail "check-image: an offer docs/licences.yaml does not list fails rule 38" "rule 38:.*WTFPL" \
  env LICENCE_POLICY="$CHOICE_POLICY" LICENCE_SIGNOFFS="$SIGNED" scripts/check-image.sh "$dir"
dir=$(choice_dir choice-one-offer AGPL-3.0-only '  licenseChoice:
    offers: [AGPL-3.0-only]
    statedIn: LICENSE.txt')
expect_fail "check-image: a choice of one licence fails rule 38" "rule 38:.*at least two" \
  env LICENCE_POLICY="$CHOICE_POLICY" LICENCE_SIGNOFFS="$SIGNED" scripts/check-image.sh "$dir"
dir=$(choice_dir choice-no-file AGPL-3.0-only "$(grep -v statedIn <<<"$REDIS_CHOICE")")
expect_fail "check-image: a choice that does not name the file stating it fails rule 38" "rule 38:.*statedIn" \
  env LICENCE_POLICY="$CHOICE_POLICY" LICENCE_SIGNOFFS="$SIGNED" scripts/check-image.sh "$dir"
dir=$(choice_dir choice-file-outside AGPL-3.0-only "${REDIS_CHOICE/statedIn: LICENSE.txt/statedIn: ../LICENSE.txt}")
expect_fail "check-image: statedIn outside the source fails rule 38" "rule 38:.*statedIn" \
  env LICENCE_POLICY="$CHOICE_POLICY" LICENCE_SIGNOFFS="$SIGNED" scripts/check-image.sh "$dir"
expect_fail "check-image: the licence taken from a choice still needs its sign-off (rule 37)" "rule 37:.*sign-off" \
  env LICENCE_POLICY="$(lic_policy choice-unsigned)" LICENCE_SIGNOFFS="$(lic_signoffs choice-unsigned "")" scripts/check-image.sh "$choice"
dir=$(mutate licence-boost image.yaml 's/license: Apache-2.0/license: BSL-1.0/')
expect_pass "check-image: BSL-1.0 (Boost) is allowed in docs/licences.yaml (SA-10507)" scripts/check-image.sh "$dir"
expect_pass "licences.yaml: RSALv2, an offer of Redis 8, is classified 'never'" \
  bash -c "grep -qxF '  LicenseRef-RSALv2: never' docs/licences.yaml"

slc() { LICENCE_POLICY="$CHOICE_POLICY" sl "$@"; }
expect_pass "source licence: a 'never' licence among the offers, in the file stating the choice, is set aside" \
  slc "$(sl_report choice-redis AGPL-3.0:LICENSE.txt SSPL-1.0:LICENSE.txt BSL-1.0:deps/fpconv/LICENSE.txt BSD-3-Clause:deps/x/COPYING)" "$choice"
expect_pass "source licence: what a choice set aside is named in the output" \
  bash -c "LICENCE_POLICY='$CHOICE_POLICY' SOURCE_LICENCE_SCAN='$SL/choice-redis.json' scripts/check-source-licence.sh '$choice' '$SL/no-source' 2>&1 | grep -q 'set aside.*SSPL-1.0.*LICENSE.txt'"
expect_fail "source licence: an offered 'never' licence in another file still fails" "never.*SSPL-1.0: vendor/LICENSE" \
  slc "$(sl_report choice-elsewhere AGPL-3.0:LICENSE.txt SSPL-1.0:LICENSE.txt SSPL-1.0:vendor/LICENSE)" "$choice"
expect_fail "source licence: a 'never' licence not among the offers still fails, even in the file stating the choice" "never.*BUSL-1.1: LICENSE.txt" \
  slc "$(sl_report choice-busl AGPL-3.0:LICENSE.txt SSPL-1.0:LICENSE.txt BUSL-1.1:LICENSE.txt)" "$choice"
expect_fail "source licence: the file stating the choice must carry the licence taken" "LICENSE.txt.*does not find AGPL-3.0-only" \
  slc "$(sl_report choice-not-stated SSPL-1.0:LICENSE.txt AGPL-3.0:other/LICENSE)" "$choice"
dir=$(choice_dir choice-gate-not-taken AGPL-3.0-only "${REDIS_CHOICE/, AGPL-3.0-only/}")
expect_fail "source licence: upstream.license not among the offers fails" "not among.*offers" \
  slc "$SL/choice-redis.json" "$dir"
expect_fail "source licence: without a declared choice, SSPL-1.0 in LICENSE.txt still fails" "never.*SSPL-1.0: LICENSE.txt" \
  sl "$(sl_report no-choice AGPL-3.0:LICENSE.txt SSPL-1.0:LICENSE.txt)" "$(mutate no-choice-agpl image.yaml 's/license: Apache-2.0/license: AGPL-3.0-only/')"
expect_pass "build-image.sh checks the source's licences after the fetch, before the build" \
  bash -c "grep -n 'fetch-source.sh\|check-source-licence.sh\|prefetch.sh' scripts/build-image.sh | cut -d: -f2 | tr '\n' ' ' | grep -q 'fetch-source.sh.*check-source-licence.sh.*prefetch.sh'"
# ADR-003 decision 20 (story L.4): a signed source archive is checked after the
# prefetch (which fetches it) and before the sources list and the build, and the
# licence gate scans the unpacked archive too.
# shellcheck disable=SC2016 # fixed strings of the script, not expansions
expect_pass "build-image.sh checks a signed source archive after the prefetch, then its licences, before the sources list and the build" \
  in_order "$(cat scripts/build-image.sh)" 'scripts/prefetch.sh"' 'scripts/check-source-dist.sh"' 'check-source-licence.sh" "$DIR" "$ARCHIVE"' 'scripts/sources-sbom.sh"' 'build --network=none'

dir=$(mutate upstream-no-image image.yaml 's/^  image: .*/  noImage: upstream publishes binaries only/')
expect_pass "check-image: no upstream image, with the reason, passes rule 35" scripts/check-image.sh "$dir"

# ----------------------------- check-image.sh: rules 26, 2, 12, 39, 21, 36
# rule 26 (ADR-004 rev 4): a Red Hat hardened image is a runtime base only for
# the image that is that product (hi/<name>), from Red Hat's registry, by digest.
dir=$(mutate base-hardened-image-of-this-product Containerfile 's#^ARG BASE_IMAGE=.*#ARG BASE_IMAGE=hi/image-good#')
expect_pass "check-image: hi/<the image's name> from registry.access.redhat.com, by digest, passes rule 26" scripts/check-image.sh "$dir"
dir=$(mutate base-ubi-application-image Containerfile 's#^ARG BASE_IMAGE=.*#ARG BASE_IMAGE=ubi9/nginx-126#')
expect_pass "check-image: a UBI application image (ubi9/nginx-126) still passes rule 26" scripts/check-image.sh "$dir"

dir=$(mutate from-stage-alias Containerfile 's#^COPY --from=build /out /out#COPY --from=build /out /out#')
printf 'FROM build AS again\nFROM scratch\nCOPY --from=again /out /out\n' >>"$dir/Containerfile"
expect_pass "check-image: FROM <earlier stage> and FROM scratch need no digest" scripts/check-image.sh "$dir"

# rule 2 also restricts the name: it ends up in image references, secret names
# and a CI matrix, so it must be a plain lowercase slug.
bad="$TMP/badname/Bad_Name"
mkdir -p "$bad" && cp "$FIX/image-good/Containerfile" "$bad/" && cp -R "$FIX/image-good/functional" "$bad/" &&
  sed -e 's/^name: image-good/name: Bad_Name/' "$FIX/image-good/image.yaml" >"$bad/image.yaml"
expect_fail "check-image: a name that is not a lowercase slug fails rule 2" "rule 2:.*lowercase" scripts/check-image.sh "$bad"

# rule 12: patches and image.yaml deviations must list each other
dir=$(mutate patch-unlisted image.yaml 's/^consumers: \[\]/consumers: []/')
mkdir -p "$dir/patches" && : >"$dir/patches/0001-x.patch"
expect_fail "check-image: a patch not listed in deviations fails rule 12" "rule 12:.*0001-x.patch" scripts/check-image.sh "$dir"
dir=$(mutate patch-listed image.yaml 's/^consumers: \[\]/consumers: []/')
mkdir -p "$dir/patches" && : >"$dir/patches/0001-x.patch"
printf 'deviations:\n  - patch: patches/0001-x.patch\n    reason: fixes a HIGH vulnerability upstream has not fixed\n    fixes: [CVE-0000-00001]\n    upstreamPR: none yet\n' >>"$dir/image.yaml"
expect_pass "check-image: a listed patch with reason and fixes passes" scripts/check-image.sh "$dir"
dir=$(mutate patch-missing image.yaml 's/^consumers: \[\]/consumers: []/')
printf 'deviations:\n  - patch: patches/0009-gone.patch\n    reason: x\n    fixes: [CVE-0000-00001]\n' >>"$dir/image.yaml"
expect_fail "check-image: a deviation whose patch file is missing fails rule 12" "rule 12:.*0009-gone.patch" scripts/check-image.sh "$dir"
dir=$(mutate patch-no-fixes image.yaml 's/^consumers: \[\]/consumers: []/')
mkdir -p "$dir/patches" && : >"$dir/patches/0001-x.patch"
printf 'deviations:\n  - patch: patches/0001-x.patch\n    reason: because\n' >>"$dir/image.yaml"
expect_fail "check-image: a deviation that names no vulnerability fails rule 12" "rule 12:.*fixes" scripts/check-image.sh "$dir"

# rule 41 (story B.1, SA-10810, ADR-002 rev 26, ADR-003 rev 18): a kind:
# script deviation changes the behaviour of an upstream file that is not
# compiled. It names the owner who decided, the date, the exact files, how a
# person offers it upstream, and its patch carries a DEP-3 header.
script_patch() { # <file the diff touches> <header, or none>: a patch to stdout
  [ "$2" = none ] || printf '%s\n' "$2" ''
  printf 'diff --git a/%s b/%s\n--- a/%s\n+++ b/%s\n@@ -1 +1 @@\n-s3cmd put\n+rclone copyto\n' "$1" "$1" "$1" "$1"
}
SCRIPT_HEADER='Description: upload with rclone, not s3cmd
Author: Example Person <person@example.com>
Forwarded: no
Bug-Stakater: SA-10810
Last-Update: 2026-12-25'
SCRIPT_DEV='deviations:
  - patch: patches/0001-script.patch
    kind: script
    reason: the owner chose rclone over s3cmd, which is unmaintained
    files: [kubernetes/run.sh]
    owner: Example Owner
    decided: 2026-12-25
    offer:
      by: a person (an agent writes nothing for this upstream)
      where: https://github.com/example/example/issues
      aiPolicy: forbidden'
with_script_dev() { # <case> <deviation yaml> [file the patch touches] [header]
  local dir
  dir=$(mutate "$1" image.yaml 's/^consumers: \[\]/consumers: []/')
  mkdir -p "$dir/patches"
  script_patch "${3:-kubernetes/run.sh}" "${4:-$SCRIPT_HEADER}" >"$dir/patches/0001-script.patch"
  printf '%s\n' "$2" >>"$dir/image.yaml"
  echo "$dir"
}
expect_pass "check-image: a kind: script deviation with its owner, files, offer and DEP-3 header passes" \
  scripts/check-image.sh "$(with_script_dev script-ok "$SCRIPT_DEV")"
expect_fail "check-image: a script deviation without the owner fails rule 41" "rule 41:.*owner" \
  scripts/check-image.sh "$(with_script_dev script-no-owner "$(printf '%s\n' "$SCRIPT_DEV" | grep -v '    owner:')")"
expect_fail "check-image: a script deviation without the decision date fails rule 41" "rule 41:.*decided" \
  scripts/check-image.sh "$(with_script_dev script-no-date "$(printf '%s\n' "$SCRIPT_DEV" | grep -v 'decided:')")"
expect_fail "check-image: a script deviation decided in the future fails rule 41" "rule 41:.*decided" \
  scripts/check-image.sh "$(with_script_dev script-future "$(printf '%s\n' "$SCRIPT_DEV" | sed 's/decided: .*/decided: 2999-01-01/')")"
expect_fail "check-image: a script deviation naming a .go file fails rule 41" "rule 41:.*main.go.*compiled" \
  scripts/check-image.sh "$(with_script_dev script-go "$(printf '%s\n' "$SCRIPT_DEV" | sed 's|kubernetes/run.sh|cmd/main.go|')" cmd/main.go)"
expect_fail "check-image: a script deviation naming a Makefile fails rule 41" "rule 41:.*Makefile" \
  scripts/check-image.sh "$(with_script_dev script-make "$(printf '%s\n' "$SCRIPT_DEV" | sed 's|kubernetes/run.sh|Makefile|')" Makefile)"
expect_fail "check-image: a script deviation whose patch touches a file it does not name fails rule 41" "rule 41:.*kubernetes/other.sh" \
  scripts/check-image.sh "$(with_script_dev script-other "$SCRIPT_DEV" kubernetes/other.sh)"
expect_fail "check-image: a script deviation without an upstream offer fails rule 41" "rule 41:.*offer" \
  scripts/check-image.sh "$(with_script_dev script-no-offer "$(printf '%s\n' "$SCRIPT_DEV" | sed '/offer:/,$d')")"
expect_fail "check-image: a script deviation with an unknown aiPolicy fails rule 41" "rule 41:.*aiPolicy" \
  scripts/check-image.sh "$(with_script_dev script-ai "$(printf '%s\n' "$SCRIPT_DEV" | sed 's/aiPolicy: forbidden/aiPolicy: maybe/')")"
expect_fail "check-image: a script patch without a DEP-3 header fails rule 41" "rule 41:.*DEP-3" \
  scripts/check-image.sh "$(with_script_dev script-no-header "$SCRIPT_DEV" kubernetes/run.sh none)"
expect_fail "check-image: a script patch marked Forwarded: not-needed fails rule 41" "rule 41:.*Forwarded" \
  scripts/check-image.sh "$(with_script_dev script-not-needed "$SCRIPT_DEV" kubernetes/run.sh 'Description: x
Author: Example Person <person@example.com>
Forwarded: not-needed
Bug-Stakater: SA-10810')"
expect_fail "check-image: a script deviation needs no CVE, but still a reason (rule 12)" "rule 12:.*reason" \
  scripts/check-image.sh "$(with_script_dev script-no-reason "$(printf '%s\n' "$SCRIPT_DEV" | grep -v 'reason:')")"

expect_fail "check-image: missing directory fails" "" scripts/check-image.sh "$TMP/does-not-exist"

# rule 39 (SA-10730, DX.6): notes is free text about the image, never a
# label; any string passes, anything else fails.
with_notes() { # <case-name> <notes lines>: the good fixture with them appended
  local dir
  dir=$(mutate "$1" image.yaml 's/^consumers: \[\]/consumers: []/')
  printf '%s\n' "$2" >>"$dir/image.yaml"
  echo "$dir"
}
expect_pass "check-image: notes on one line pass" scripts/check-image.sh "$(with_notes notes-line 'notes: Tested against our own b.')"
expect_pass "check-image: notes as a folded block pass" scripts/check-image.sh "$(with_notes notes-block 'notes: >-
  Tested against our own b;
  not for Red Hat.')"
expect_fail "check-image: notes as a list fail rule 39" "rule 39:.*notes" scripts/check-image.sh "$(with_notes notes-list 'notes:
  - one')"
expect_fail "check-image: empty notes fail rule 39" "rule 39:.*notes" scripts/check-image.sh "$(with_notes notes-empty 'notes:')"

# rule 21 (ADR-010, story T.1): no image without a functional test. An image
# that has none yet says so with a waiver that names a reason and runs out
# within 30 days. "Today" is 2026-12-01 here.
# RULE_NOW (the prelude's) is that day.
no_test() { # <case-name> <yaml to append>: the good fixture without its functional test
  local dir
  dir=$(mutate "$1" image.yaml 's/^consumers: \[\]/consumers: []/')
  rm -rf "$dir/functional"
  printf '%b' "$2" >>"$dir/image.yaml"
  echo "$dir"
}
dir=$(no_test func-none '')
expect_fail "check-image: an image with no functional test fails rule 21" "rule 21:.*functional" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
waived() { # <case-name> <reason> <until>: no functional test, a waiver with those (empty leaves the line out)
  local dir
  dir=$(no_test "$1" '')
  awk -v reason="$2" -v until="$3" '{ print } /^  command: \["--help"\]/ {
    print "  functionalWaiver:"
    if (reason != "") print "    reason: " reason
    if (until != "") print "    until: " until }' "$dir/image.yaml" >"$dir/image.yaml.new" && mv "$dir/image.yaml.new" "$dir/image.yaml"
  echo "$dir"
}
dir=$(waived func-waived 'needs a second peer to talk to' 2026-12-20)
expect_pass "check-image: a waiver with a reason and a date within 30 days passes rule 21" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(waived func-no-reason '' 2026-12-20)
expect_fail "check-image: a waiver without a reason fails rule 21" "rule 21:.*reason" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(waived func-no-date later '')
expect_fail "check-image: a waiver without a date fails rule 21" "rule 21:.*until" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(waived func-expired later 2026-11-20)
expect_fail "check-image: a waiver whose date has passed fails rule 21" "rule 21:.*expired" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(waived func-too-far later 2027-03-01)
expect_fail "check-image: a waiver more than 30 days ahead fails rule 21" "rule 21:.*30 days" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(waived func-both later 2026-12-20) && cp -R "$FIX/image-good/functional" "$dir/"
expect_fail "check-image: a waiver next to a functional test fails rule 21" "rule 21:.*waiver" env NOW=$RULE_NOW scripts/check-image.sh "$dir"

# rule 36 (story T.3): every image declares the Helm charts that deploy it,
# pinned, with how each is told to use the image under test; or, until it
# does, a waiver with a reason and a date at most 30 days ahead. "Today" is
# 2026-12-01 here (RULE_NOW).
no_charts() { # <case-name> <yaml to append>: the good fixture without its charts
  local dir
  dir=$(mutate "$1" image.yaml 's/^consumers: \[\]/consumers: []/')
  awk '/^charts:/ { skip = 1; next } skip && /^[^ ]/ { skip = 0 } !skip' "$dir/image.yaml" >"$dir/image.yaml.new" && mv "$dir/image.yaml.new" "$dir/image.yaml"
  printf '%b' "$2" >>"$dir/image.yaml"
  echo "$dir"
}
dir=$(no_charts charts-none '')
expect_fail "check-image: an image that declares no chart and no waiver fails rule 36" "rule 36:.*charts" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(no_charts charts-waived 'chartsWaiver:\n  reason: declares its charts in its own pull request\n  until: 2026-12-20\n')
expect_pass "check-image: a charts waiver with a reason and a date within 30 days passes rule 36" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(no_charts charts-waiver-no-reason 'chartsWaiver:\n  until: 2026-12-20\n')
expect_fail "check-image: a charts waiver without a reason fails rule 36" "rule 36:.*reason" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(no_charts charts-waiver-expired 'chartsWaiver:\n  reason: later\n  until: 2026-11-20\n')
expect_fail "check-image: a charts waiver whose date has passed fails rule 36" "rule 36:.*expired" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(no_charts charts-waiver-far 'chartsWaiver:\n  reason: later\n  until: 2027-03-01\n')
expect_fail "check-image: a charts waiver more than 30 days ahead fails rule 36" "rule 36:.*30 days" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(mutate charts-and-waiver image.yaml 's/^consumers: \[\]/consumers: []/') && printf 'chartsWaiver:\n  reason: later\n  until: 2026-12-20\n' >>"$dir/image.yaml"
expect_fail "check-image: charts and a charts waiver together fail rule 36" "rule 36:.*waiver" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
while IFS='|' read -r name expr pattern; do
  [ -z "$name" ] && continue
  dir=$(mutate "$name" image.yaml "$expr")
  expect_fail "check-image: $name fails rule 36" "rule 36:.*$pattern" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
done <<'CASES'
chart-unpinned-version|/^    version: 1.2.3$/d|version
chart-remote-without-digest|/^    digest: sha256:/d|digest
chart-digest-not-a-digest|s/^    digest: sha256:.*/    digest: latest/|digest
chart-no-image-values|/^      repository: image.repository/d|image
chart-no-source|/^    chart: oci/d|exactly one
chart-name-not-a-slug|s/^  - name: example/  - name: Not A Slug/|name
chart-values-file-missing|s/^    helmTest: true/    values: charts\/nothing.values.yaml/|values
chart-helm-test-not-boolean|s/^    helmTest: true/    helmTest: sometimes/|helmTest
chart-upgrade-unpinned|s/^    helmTest: true/    upgradeFrom: 1.2.2/|upgradeFromDigest
chart-registry-not-a-path|s/^      tag: image.tag/      registry: "not a path"/|image.registry
CASES
dir=$(mutate chart-from-source image.yaml 's#^    chart: oci://example.com/charts/example#    source: deploy/helm/example#; /^    digest: sha256:/d')
expect_pass "check-image: a chart from the pinned source needs no digest (rule 36)" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(mutate chart-source-escapes image.yaml 's#^    chart: oci://example.com/charts/example#    source: ../outside#; /^    digest: sha256:/d')
expect_fail "check-image: a chart source outside the upstream source fails rule 36" "rule 36:.*source" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(mutate chart-values-file image.yaml 's/^    helmTest: true/    values: charts\/example.values.yaml/') && mkdir -p "$dir/charts" && printf 'replicas: 1\n' >"$dir/charts/example.values.yaml"
expect_pass "check-image: a chart with its values file in the image's directory passes rule 36" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(mutate chart-duplicate image.yaml 's/^consumers: \[\]/consumers: []/') && printf '  - name: example\n    source: deploy/helm/other\n    version: 1.0.0\n    image:\n      reference: image\n' >>"$dir/image.yaml"
expect_fail "check-image: two charts with one name fail rule 36" "rule 36:.*twice" env NOW=$RULE_NOW scripts/check-image.sh "$dir"

# rule 36, the local form (SA-10572, ADR-012 revision 4 rule 23): a chart this
# repository itself builds, under charts/<name>/chart. Without it the harness
# cannot install a factory-published chart until it is published, so the first
# publish of every chart would be the one it never tested. A local chart has no
# published archive, so it takes no digest; its shape is checked here and its
# existence by scripts/chart-deploy.sh, exactly as source: is.
dir=$(mutate chart-local image.yaml 's#^    chart: oci://example.com/charts/example#    local: charts/example/chart#; /^    digest: sha256:/d')
expect_pass "check-image: a chart this repository builds needs no digest (rule 36, local)" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
while IFS='|' read -r name expr pattern; do
  [ -z "$name" ] && continue
  dir=$(mutate "$name" image.yaml "$expr")
  expect_fail "check-image: $name fails rule 36" "rule 36:.*$pattern" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
done <<'CASES'
chart-local-and-chart|s#^    chart: oci://example.com/charts/example#    chart: oci://example.com/charts/example\n    local: charts/example/chart#|exactly one
chart-local-and-source|s#^    chart: oci://example.com/charts/example#    source: deploy/helm/example\n    local: charts/example/chart#|exactly one
chart-local-escapes|s#^    chart: oci://example.com/charts/example#    local: ../outside/chart#|local
chart-local-absolute|s#^    chart: oci://example.com/charts/example#    local: /etc/chart#|local
chart-local-with-digest|s#^    chart: oci://example.com/charts/example#    local: charts/example/chart#|digest
CASES

# rule 36, upgradeFrom for a chart the factory writes and publishes (story
# C.4 case 5): a local chart upgrades from its own earlier published version,
# named by its OCI address under ghcr.io/stakater/hardened/charts and its
# digest, which must be on approved/charts.yaml (APPROVED_CHARTS here).
# upgradeData: a script in the image's directory, run with write after the
# earlier version is installed and with check after the upgrade.
UPA="sha256:$(printf 'a%.0s' $(seq 64))"
UPC="$TMP/upgrade-approved-charts.yaml"
printf 'charts:\n  - name: example\n    purpose: test\n    source: factory\n    repository: ghcr.io/stakater/hardened/charts/example\n    dmap:\n      "%s": ["0.1.0"]\n' "$UPA" >"$UPC"
up_local() { # <case> <upgrade lines>: the local chart, with them
  no_charts "$1" "charts:\n  - name: example\n    local: charts/example/chart\n    version: 0.1.1\n    image:\n      repository: image.repository\n$2"
}
up_ok="    upgradeFrom: 0.1.0\n    upgradeFromChart: oci://ghcr.io/stakater/hardened/charts/example\n    upgradeFromDigest: $UPA\n"
up_check() { APPROVED_CHARTS="$UPC" NOW=$RULE_NOW scripts/check-image.sh "$1"; }
dir=$(up_local up-local "$up_ok    upgradeData: charts/data.sh\n") && mkdir -p "$dir/charts" && printf '#!/bin/sh\n' >"$dir/charts/data.sh" && chmod +x "$dir/charts/data.sh"
expect_pass "check-image: a local chart upgrades from its approved published version, with an upgradeData script (rule 36)" up_check "$dir"
dir=$(up_local up-local-no-chart "    upgradeFrom: 0.1.0\n    upgradeFromDigest: $UPA\n")
expect_fail "check-image: a local chart's upgradeFrom without upgradeFromChart fails rule 36" "rule 36:.*upgradeFromChart" up_check "$dir"
dir=$(up_local up-local-elsewhere "    upgradeFrom: 0.1.0\n    upgradeFromChart: oci://example.com/charts/example\n    upgradeFromDigest: $UPA\n")
expect_fail "check-image: a local chart upgrading from a chart the factory did not publish fails rule 36" "rule 36:.*ghcr.io/stakater/hardened/charts" up_check "$dir"
dir=$(up_local up-local-no-digest "    upgradeFrom: 0.1.0\n    upgradeFromChart: oci://ghcr.io/stakater/hardened/charts/example\n")
expect_fail "check-image: a local chart's upgradeFrom without upgradeFromDigest fails rule 36" "rule 36:.*upgradeFromDigest" up_check "$dir"
dir=$(up_local up-local-unapproved "    upgradeFrom: 0.1.0\n    upgradeFromChart: oci://ghcr.io/stakater/hardened/charts/example\n    upgradeFromDigest: sha256:$(printf 'b%.0s' $(seq 64))\n")
expect_fail "check-image: a local chart upgrading from a digest not on approved/charts.yaml fails rule 36" "rule 36:.*not on approved/charts.yaml" up_check "$dir"
dir=$(no_charts up-remote-chart "charts:\n  - name: example\n    chart: oci://example.com/charts/example\n    version: 1.2.3\n    digest: $UPA\n    upgradeFrom: 1.2.2\n    upgradeFromChart: oci://ghcr.io/stakater/hardened/charts/example\n    upgradeFromDigest: $UPA\n    image:\n      repository: image.repository\n")
expect_fail "check-image: upgradeFromChart on a remote chart fails rule 36 (it upgrades from its own address)" "rule 36:.*upgradeFromChart" up_check "$dir"
dir=$(up_local up-data-alone "    upgradeData: charts/data.sh\n") && mkdir -p "$dir/charts" && printf '#!/bin/sh\n' >"$dir/charts/data.sh" && chmod +x "$dir/charts/data.sh"
expect_fail "check-image: upgradeData without upgradeFrom fails rule 36" "rule 36:.*upgradeData" up_check "$dir"
dir=$(up_local up-data-missing "$up_ok    upgradeData: charts/nothing.sh\n")
expect_fail "check-image: an upgradeData script that is not in the image directory fails rule 36" "rule 36:.*upgradeData" up_check "$dir"
dir=$(up_local up-data-not-executable "$up_ok    upgradeData: charts/data.sh\n") && mkdir -p "$dir/charts" && printf '#!/bin/sh\n' >"$dir/charts/data.sh" && chmod -x "$dir/charts/data.sh"
expect_fail "check-image: an upgradeData script that is not executable fails rule 36" "rule 36:.*upgradeData script.*executable" up_check "$dir"

# rule 36, preInstall: a script run before the install, for what a chart's own
# defaults need to exist first (charts/valkey's users secret). It exists so a
# test can install the chart's real defaults instead of weakening them, so it
# must be a file in the image directory, and executable.
dir=$(mutate chart-preinstall image.yaml 's/^    helmTest: true/    preInstall: charts\/pre.sh/') && mkdir -p "$dir/charts" && printf '#!/bin/sh\n' >"$dir/charts/pre.sh" && chmod +x "$dir/charts/pre.sh"
expect_pass "check-image: a chart with an executable preInstall script passes rule 36" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(mutate chart-preinstall-missing image.yaml 's/^    helmTest: true/    preInstall: charts\/nothing.sh/')
expect_fail "check-image: a preInstall script that is not in the image directory fails rule 36" "rule 36:.*preInstall" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(mutate chart-preinstall-not-executable image.yaml 's/^    helmTest: true/    preInstall: charts\/pre.sh/') && mkdir -p "$dir/charts" && printf '#!/bin/sh\n' >"$dir/charts/pre.sh" && chmod -x "$dir/charts/pre.sh"
expect_fail "check-image: a preInstall script that is not executable fails rule 36" "rule 36:.*executable" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
# rule 36, openshiftValues (story C.4): a values file added only on OpenShift;
# a file, not a script.
dir=$(mutate chart-openshift-values image.yaml 's/^    helmTest: true/    openshiftValues: charts\/os.yaml/') && mkdir -p "$dir/charts" && : >"$dir/charts/os.yaml"
expect_pass "check-image: a chart with its openshiftValues file (not executable) passes rule 36" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(mutate chart-openshift-values-missing image.yaml 's/^    helmTest: true/    openshiftValues: charts\/nothing.yaml/')
expect_fail "check-image: an openshiftValues file that is not in the image directory fails rule 36" "rule 36:.*openshiftValues" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
# rule 36, cleanup: a script run after the uninstall, for what a preInstall
# made outside the namespace (C.4 step 4: the operators harbor-config needs).
dir=$(mutate chart-cleanup image.yaml 's/^    helmTest: true/    cleanup: charts\/clean.sh/') && mkdir -p "$dir/charts" && printf '#!/bin/sh\n' >"$dir/charts/clean.sh" && chmod +x "$dir/charts/clean.sh"
expect_pass "check-image: a chart with an executable cleanup script passes rule 36" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(mutate chart-cleanup-missing image.yaml 's/^    helmTest: true/    cleanup: charts\/nothing.sh/')
expect_fail "check-image: a cleanup script that is not in the image directory fails rule 36" "rule 36:.*cleanup" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(mutate chart-cleanup-not-executable image.yaml 's/^    helmTest: true/    cleanup: charts\/clean.sh/') && mkdir -p "$dir/charts" && printf '#!/bin/sh\n' >"$dir/charts/clean.sh" && chmod -x "$dir/charts/clean.sh"
expect_fail "check-image: a cleanup script that is not executable fails rule 36" "rule 36:.*cleanup script.*executable" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(mutate chart-preinstall-escapes image.yaml 's/^    helmTest: true/    preInstall: ..\/..\/pre.sh/')
expect_fail "check-image: a preInstall script outside the image directory fails rule 36" "rule 36:.*preInstall" env NOW=$RULE_NOW scripts/check-image.sh "$dir"

# --------------------- check-image.sh: rule 25 (OpenShift) and the re-test
# rule 25 (ADR-007 rev 5): an image whose test needs rights the shared
# OpenShift cluster does not give says so with test.openshiftWaiver, a reason
# and a date at most 30 days ahead. The daily OpenShift re-test then does not
# run it, records no pass, and opens no issue for it.
os_waived() { # <case-name> <reason> <until>
  local dir
  dir=$(mutate "$1" image.yaml 's/^consumers: \[\]/consumers: []/')
  awk -v reason="$2" -v until="$3" '{ print } /^  command: \["--help"\]/ {
    print "  openshiftWaiver:"
    if (reason != "") print "    reason: " reason
    if (until != "") print "    until: " until }' "$dir/image.yaml" >"$dir/image.yaml.new" && mv "$dir/image.yaml.new" "$dir/image.yaml"
  echo "$dir"
}
dir=$(os_waived os-waived 'needs escalate and bind' 2026-12-20)
expect_pass "check-image: an OpenShift waiver with a reason and a date within 30 days passes rule 25" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
os_retest() { # <image dir>: the OpenShift re-test's output must be the waiver's reason, alone
  local got
  got=$(RETEST_PLATFORM=openshift scripts/retest-image.sh "$1" "$TMP/os-retest-out")
  [ "$got" = "waived=needs escalate and bind" ] || {
    echo "got: $got"
    return 1
  }
}
expect_pass "retest-image: an OpenShift waiver is not run on OpenShift, and says why" os_retest "$dir"
# P.2f: one job per image on OpenShift (scripts/retest-openshift.sh). A waived
# image is a green job that says why it was not run.
os_job_waived() {
  local got
  got=$(GITHUB_STEP_SUMMARY="$TMP/os-job-summary" scripts/retest-openshift.sh "$1" "$TMP/os-job-out" "$TMP/os-job-records") || return 1
  grep -q 'not run on OpenShift: needs escalate and bind' <<<"$got" &&
    grep -q 'needs escalate and bind' "$TMP/os-job-summary" && [ ! -d "$TMP/os-job-records" ]
}
expect_pass "retest-openshift: a waived image is not run, says why in the log and the job summary, records nothing" os_job_waived "$dir"

# P.2f: a re-test that hangs fails at its time limit, and says so, instead of
# holding every image after it. run_with_limit (scripts/lib.sh) is the portable
# timeout: macOS has no timeout(1). Each case is itself bounded by the shell's
# own clock, so a red case fails instead of hanging.
rwl() { RUN_LIMIT_GRACE=1 bash -c '. scripts/lib.sh && run_with_limit "$@"' rwl "$@"; }
rwl_stops() {
  local start rc=0 out
  start=$(date +%s)
  out=$(rwl 1 sleep 37 2>&1) || rc=$?
  [ "$rc" = 124 ] || { echo "exit $rc, not 124"; return 1; }
  # 20 s, not 6: still far short of the 37 s it was asked to sleep, and a
  # loaded machine does not fail it (SA-10122).
  [ $(($(date +%s) - start)) -le 20 ] || { echo "took $(($(date +%s) - start)) s"; return 1; }
  grep -q 'did not finish within 1 s' <<<"$out" || { echo "no message: $out"; return 1; }
  ! pgrep -f 'sleep 37' >/dev/null || { echo "left: $(pgrep -fl 'sleep 37')"; return 1; }
}
expect_pass "run_with_limit: a command past its limit is stopped, exits 124, says so" rwl_stops
rwl_quick() {
  local start
  start=$(date +%s)
  rwl 47 true || return 1
  [ $(($(date +%s) - start)) -le 3 ] || { echo "waited for the limit"; return 1; }
  ! pgrep -f 'sleep 47' >/dev/null || { echo "the watcher was left running"; return 1; }
}
expect_pass "run_with_limit: a command within its limit exits with its own status and leaves no watcher" rwl_quick
expect_fail "run_with_limit: a failing command's status is kept" "" rwl 30 false
# A stand-in smoke test that hangs (RETEST_SMOKE), on a release given by
# reference (RETEST_REF): no registry, no cluster.
RT="$TMP/retest-hang"
mkdir -p "$RT"
printf '#!/usr/bin/env bash\necho "ok   - started"\nsleep 41\n' >"$RT/hang.sh"
printf '#!/usr/bin/env bash\necho "FAIL - functional: stores a row"\nexit 1\n' >"$RT/fail.sh"
chmod +x "$RT/hang.sh" "$RT/fail.sh"
RT_REF=ghcr.io/stakater/ubi/image-good:1.0.0-1@sha256:aa
rt_hang() {
  local got
  got=$(rwl 30 env RETEST_REF="$RT_REF" RETEST_SMOKE="$RT/hang.sh" RETEST_TIMEOUT=2 \
    scripts/retest-image.sh "$FIX/image-good" "$RT/out" 2>"$RT/stderr") || { echo "exit $?: $got"; return 1; }
  grep -qx 'result=failed' <<<"$got" || { echo "got: $got"; return 1; }
  grep -q 'did not finish within 2 s' "$RT/out/test.log" || { echo "test.log: $(cat "$RT/out/test.log")"; return 1; }
  grep -q 'did not finish within 2 s' "$RT/stderr" || { echo "the job log does not show it: $(cat "$RT/stderr")"; return 1; }
}
expect_pass "retest-image: a smoke test that hangs fails at RETEST_TIMEOUT, and the log says so" rt_hang
# Issues #964 and #1037: redis-8-12 and valkey run three and four chart
# scenarios after the smoke test (story T.3), each its own deploy and
# functional test, and on OpenShift they outran the 1200 s budget with every
# step passing. RETEST_CHART_TIMEOUT is added once per chart the image
# declares (image-good declares one).
printf '#!/usr/bin/env bash\nsleep 4\necho "ok   - slow but done"\n' >"$RT/slow.sh"
chmod +x "$RT/slow.sh"
rt_chart_budget() {
  local got
  got=$(rwl 30 env RETEST_REF="$RT_REF" RETEST_SMOKE="$RT/slow.sh" RETEST_TIMEOUT=2 RETEST_CHART_TIMEOUT=8 \
    scripts/retest-image.sh "$FIX/image-good" "$RT/out-charts" 2>/dev/null) || { echo "exit $?: $got"; return 1; }
  grep -qx 'result=passed' <<<"$got" || { echo "got: $got; test.log: $(cat "$RT/out-charts/test.log")"; return 1; }
}
expect_pass "retest-image: each chart the image declares adds RETEST_CHART_TIMEOUT to the time limit (#964, #1037)" rt_chart_budget
# The OpenShift job's own limit (timeout-minutes) must outlast the test's:
# 120 minutes for the cluster lock, RETEST_TIMEOUT plus RETEST_CHART_TIMEOUT
# for the image with the most charts, and 2 for the stopped test's cleanup.
# Otherwise GitHub kills the job first, with no failure dump and no cleanup.
os_job_limit() { # <workflow> <images dir>
  local minutes base per most
  minutes=$(awk '/^  openshift:/ { o = 1 } o && /^    timeout-minutes:/ { print $2; exit }' "$1")
  base=$(awk '/^  openshift:/ { o = 1 } o && /RETEST_TIMEOUT:/ { gsub(/"/, "", $2); print $2; exit }' "$1")
  per=$(awk '/^  openshift:/ { o = 1 } o && /RETEST_CHART_TIMEOUT:/ { gsub(/"/, "", $2); print $2; exit }' "$1")
  most=$(for f in "$2"/*/image.yaml; do sed -n '/^charts:/,/^[a-zA-Z]/p' "$f" | grep -c '^  - name:'; done | sort -n | tail -1)
  [ -n "$minutes" ] && [ -n "$base" ] && [ -n "$per" ] || { echo "could not read the openshift job's limits: '$minutes' '$base' '$per'"; return 1; }
  [ $((120 + (base + most * per) / 60 + 2)) -le "$minutes" ] ||
    { echo "timeout-minutes $minutes < 120 + ($base + $most x $per) / 60 + 2"; return 1; }
}
expect_pass "retest.yaml: the OpenShift job's time limit outlasts the test's, for the image with the most charts" os_job_limit .github/workflows/retest.yaml images
printf 'jobs:\n  openshift:\n    timeout-minutes: 150\n    env:\n      RETEST_TIMEOUT: "1200"\n      RETEST_CHART_TIMEOUT: "900"\n' >"$RT/short-job.yaml"
expect_fail "retest.yaml: a job limit shorter than the test's is refused" "timeout-minutes 150" os_job_limit "$RT/short-job.yaml" images
# A failing image's job is red and still writes its record.
rt_os_fail() {
  rwl 30 env RETEST_REF="$RT_REF" RETEST_SMOKE="$RT/fail.sh" RUN_URL=https://example.test/run RUN_ID=1-1-openshift \
    GITHUB_SHA=0000000 scripts/retest-openshift.sh "$FIX/image-good" "$RT/os" "$RT/records"
}
expect_fail "retest-openshift: a failing image fails its job" "image-good: failed on OpenShift" rt_os_fail
# SA-10522: on 2026-12-20 Red Hat's signature server answered 500, the
# OpenShift test cluster could not pull the test's own UBI init image, and
# the daily re-test reported ~30 published images as failing. An outside
# outage (a registry's 5xx, a signature fetch, rate limiting, a timeout) is
# "infrastructure": tried once more, then reported as that, never as the
# image failing.
RTI="$TMP/retest-infra"
mkdir -p "$RTI"
SIG500='Warning   Failed   pod/smoke   Failed to pull image "registry.access.redhat.com/ubi9/ubi-minimal:latest@sha256:969c": unable to pull image or OCI artifact: pull image err: copying system image from manifest list: reading signatures: reading signature from https://access.redhat.com/webassets/docker/content/sigstore/ubi9/ubi-minimal@sha256=24c2/signature-17: received unexpected HTTP status: 500 Internal Server Error'
printf 'ok   - pod admitted\nFAIL - the pod did not become Ready within 120s\n%s\n' "$SIG500" >"$RTI/sig500.log"
printf 'FAIL - x\nFailed to pull image "docker.io/library/busybox:1": toomanyrequests: You have reached your pull rate limit\n' >"$RTI/ratelimit.log"
printf 'FAIL - x\nFailed to pull image "ghcr.io/stakater/ubi/x@sha256:aa": rpc error: manifest unknown\n' >"$RTI/unknown.log"
printf 'FAIL - functional: stores a row\n' >"$RTI/real.log"
expect_pass "test-infra-cause: a signature server's 500 on a pull is infrastructure, and says which image" \
  bash -c "scripts/test-infra-cause.sh '$RTI/sig500.log' | grep -q 'ubi9/ubi-minimal.*HTTP status: 500'"
expect_pass "test-infra-cause: a registry's rate limit is infrastructure" \
  bash -c "scripts/test-infra-cause.sh '$RTI/ratelimit.log' | grep -q toomanyrequests"
expect_pass "test-infra-cause: an image that does not exist is not infrastructure" \
  bash -c "[ -z \"\$(scripts/test-infra-cause.sh '$RTI/unknown.log')\" ]"
expect_pass "test-infra-cause: a functional failure is not infrastructure" \
  bash -c "[ -z \"\$(scripts/test-infra-cause.sh '$RTI/real.log')\" ]"
# A stand-in smoke test that hits the outage on its first run, then passes.
# shellcheck disable=SC2016 # the stand-in's own variables
printf '#!/usr/bin/env bash\nn=$(cat "%s/count" 2>/dev/null || echo 0); echo $((n + 1)) >"%s/count"\n[ "$n" -ge 1 ] && { echo "ok   - passed"; exit 0; }\ncat "%s/sig500.log"; exit 1\n' "$RTI" "$RTI" "$RTI" >"$RTI/flaky.sh"
# shellcheck disable=SC2016 # the stand-in's own variables
printf '#!/usr/bin/env bash\ncat "%s/sig500.log"; exit 1\n' "$RTI" >"$RTI/outage.sh"
chmod +x "$RTI/flaky.sh" "$RTI/outage.sh"
rt_infra() { # <stand-in>: retest-image.sh's key=value lines
  rm -f "$RTI/count"
  rwl 60 env RETEST_REF="$RT_REF" RETEST_SMOKE="$RTI/$1" RETEST_INFRA_WAIT=0 \
    scripts/retest-image.sh "$FIX/image-good" "$RTI/out-$1" 2>/dev/null
}
expect_pass "retest-image: an outside outage is tried once more, and a pass then is a pass" \
  bash -c "$(declare -f rt_infra rwl); RTI='$RTI' RT_REF='$RT_REF' FIX='$FIX'; rt_infra flaky.sh | grep -qx 'result=passed'"
expect_pass "retest-image: an outage on both tries is infrastructure, with its cause, not a failure" \
  bash -c "$(declare -f rt_infra rwl); RTI='$RTI' RT_REF='$RT_REF' FIX='$FIX'; out=\$(rt_infra outage.sh); grep -qx 'result=infrastructure' <<<\"\$out\" && grep -q '^cause=.*HTTP status: 500' <<<\"\$out\""
expect_pass "retest-image: a real failure is not tried again, and stays failed" \
  bash -c "$(declare -f rwl); out=\$(rwl 30 env RETEST_REF='$RT_REF' RETEST_SMOKE='$RT/fail.sh' RETEST_INFRA_WAIT=0 scripts/retest-image.sh '$FIX/image-good' '$RTI/out-real' 2>/dev/null); grep -qx 'result=failed' <<<\"\$out\""
# A pull request's re-test (DX.4): the image checks too (RETEST_IMAGE_CHECKS,
# with the tag's release), and the upgrade from the release before
# (RETEST_UPGRADE, SMOKE_PREVIOUS_IMAGE); both off for the daily re-test.
RTP="$TMP/retest-pr"
mkdir -p "$RTP"
# shellcheck disable=SC2016 # the stand-ins' own variables
printf '#!/usr/bin/env bash\necho "release=$RELEASE ref=$1" >"%s/checks.txt"\necho "vcs=[${EXPECT_VCS_REF-unset}]" >>"%s/checks.txt"\n' "$RTP" "$RTP" >"$RTP/checks-ok.sh"
printf '#!/usr/bin/env bash\necho "FAIL - label release"; exit 1\n' >"$RTP/checks-fail.sh"
# shellcheck disable=SC2016 # the stand-ins' own variables
printf '#!/usr/bin/env bash\necho "previous=[${SMOKE_PREVIOUS_IMAGE:-}]" >"%s/smoke.txt"\necho "ok   - served"\n' "$RTP" >"$RTP/smoke.sh"
chmod +x "$RTP/checks-ok.sh" "$RTP/checks-fail.sh" "$RTP/smoke.sh"
rtp() { rwl 30 env RETEST_REF="$RT_REF" RETEST_SMOKE="$RTP/smoke.sh" "$@" scripts/retest-image.sh "$FIX/image-good" "$RTP/out" 2>/dev/null; }
rtp_checks() {
  rm -f "$RTP/checks.txt"
  rtp RETEST_IMAGE_CHECKS=1 RETEST_CHECKS="$RTP/checks-ok.sh" | grep -qx result=passed &&
    grep -qx "release=1 ref=${RT_REF%@*}" "$RTP/checks.txt"
}
expect_pass "retest-image: RETEST_IMAGE_CHECKS runs the image checks on the published release, with its tag's release" rtp_checks
# A published release was built at an earlier commit than the pull request
# that re-tests it, so its revision label never equals this checkout's HEAD
# (SA-10992: every re-test of PR #922 and #933 failed on it). The image
# checks get an empty EXPECT_VCS_REF: the label must still be a full commit,
# equal to vcs-ref, but not this checkout's.
rtp_checks_vcs() {
  rm -f "$RTP/checks.txt"
  rtp RETEST_IMAGE_CHECKS=1 RETEST_CHECKS="$RTP/checks-ok.sh" | grep -qx result=passed || return 1
  if ! grep -qx 'vcs=\[\]' "$RTP/checks.txt"; then
    cat "$RTP/checks.txt"
    return 1
  fi
}
expect_pass "retest-image: the image checks do not compare the release's revision label with this checkout (SA-10992)" rtp_checks_vcs
# test-image.sh up to its label check: a stub engine gives image.yaml as JSON
# and the image's labels (tests/fixtures/labels/good.json, revision 89abcdef...),
# then refuses to create a container, which ends the script.
TIV="$TMP/test-image-vcs"
mkdir -p "$TIV"
jq -n --slurpfile l tests/fixtures/labels/good.json '[{Config: {Labels: $l[0]}, Architecture: "amd64"}]' >"$TIV/inspect.json"
cat >"$TIV/engine" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  run) cat >/dev/null; printf '{"name":"image-good"}\n' ;;
  image) cat "$TIV_INSPECT" ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$TIV/engine"
tiv() { # [VAR=value...]: test-image.sh's output up to the label check
  env ENGINE="$TIV/engine" TIV_INSPECT="$TIV/inspect.json" "$@" scripts/test-image.sh registry.example/img@sha256:abc "$FIX/image-good" 2>&1 || true
}
tiv_compares() { tiv | grep -q 'org.opencontainers.image.revision: expected'; }
expect_pass "test-image: the revision label is compared with this checkout's commit (a build)" tiv_compares
tiv_given_empty() {
  local out
  out=$(tiv EXPECT_VCS_REF=)
  # The label check ran (it reports other labels of the fixture), and left the revision out.
  if ! grep -q 'label version' <<<"$out" || grep -q 'org.opencontainers.image.revision: expected' <<<"$out"; then
    echo "$out" | head -20
    return 1
  fi
}
expect_pass "test-image: EXPECT_VCS_REF set empty (a re-test of a published release) leaves that comparison out (SA-10992)" tiv_given_empty
expect_pass "retest-image: ... and a failing check fails the re-test, before the smoke test" \
  bash -c "$(declare -f rtp rwl); RTP='$RTP' RT_REF='$RT_REF' FIX='$FIX'; rm -f '$RTP/smoke.txt'; rtp RETEST_IMAGE_CHECKS=1 RETEST_CHECKS='$RTP/checks-fail.sh' | grep -qx result=failed && [ ! -e '$RTP/smoke.txt' ]"
expect_pass "retest-image: RETEST_UPGRADE hands the smoke test the release before" \
  bash -c "$(declare -f rtp rwl); RTP='$RTP' RT_REF='$RT_REF' FIX='$FIX'; rtp RETEST_UPGRADE=1 RETEST_PREVIOUS=ghcr.io/stakater/ubi/image-good:0.9.0-1 | grep -qx result=passed && grep -qx 'previous=\[ghcr.io/stakater/ubi/image-good:0.9.0-1\]' '$RTP/smoke.txt'"
expect_pass "retest-image: without RETEST_UPGRADE the smoke test gets no previous release (the daily re-test is unchanged)" \
  bash -c "$(declare -f rtp rwl); RTP='$RTP' RT_REF='$RT_REF' FIX='$FIX'; rtp | grep -qx result=passed && grep -qx 'previous=\[\]' '$RTP/smoke.txt'"
# The publish run's OpenShift job has no build of its own, like the daily
# re-test: it must fetch the pinned source (deploy scripts install upstream's
# chart or CRDs from it) and pull the image (the Crossplane package test saves
# it) before the test, and hand the source on. Seen 2026-12-10: crossplane,
# etcd-druid, group-sync-operator, stunner-gateway-operator and the seven
# Crossplane packages failed level 2 in publish run 48340974688 for want of
# them, so none reached Red Hat.
# shellcheck disable=SC2016 # literal $IMAGE_DIR, $REF and $RUNNER_TEMP in the workflow text
publish_os_prepares() {
  local job
  job=$(awk '/^  openshift:/ { on = 1; next } on && /^  [a-z]/ { exit } on' .github/workflows/build-certify.yaml)
  grep -q 'scripts/fetch-source.sh "$IMAGE_DIR" "$RUNNER_TEMP/openshift/src"' <<<"$job" &&
    grep -q 'docker pull .*"$REF"' <<<"$job" &&
    grep -q 'SMOKE_SOURCE="$RUNNER_TEMP/openshift/src"' <<<"$job"
}
expect_pass "build-certify: the publish OpenShift job fetches the source and pulls the image before the test" publish_os_prepares
# The publish passes the pipeline the one secret it needs by name, and no
# Red Hat key (ADR-002 rev 27, story DS.5).
publish_secrets() {
  ! grep -q 'secrets: inherit' .github/workflows/publish.yaml &&
    grep -qE '^      SLACK_WEBHOOK_URL: \$\{\{ secrets\.SLACK_WEBHOOK_URL \}\}$' .github/workflows/publish.yaml &&
    ! grep -q 'RH_PYXIS_TOKEN' .github/workflows/publish.yaml
}
expect_pass "publish: the pipeline gets its one secret by name, and no Red Hat key" publish_secrets
rt_os_record() { ls "$RT/records/image-good/"*/finished.json >/dev/null 2>&1 && grep -qx 'result=failed' "$RT/os/image-good.env"; }
expect_pass "retest-openshift: a failing image still writes its record and its result" rt_os_record
# SA-10986: the packages are private (story DS.3), and on the OpenShift runner
# every private image's daily re-test failed at its first step: crane ls
# answered "UNAUTHORIZED: authentication required" (run 52065001836, 53 of 56
# failures). The retest kind job logged in; the openshift job did not. It may
# read packages and logs in to GHCR before it reads a tag or pulls, with its
# Docker config under the runner's temporary directory: the engine there is a
# sidecar that shares the work directory, not the runner's home, and crane
# (scripts/lib.sh) bind-mounts the login file into its own container.
os_logs_in() { # <workflow> <job> <the step that reads GHCR>
  local b
  b=$(job_block ".github/workflows/$1" "$2")
  grep -qE '^      packages: read( |$)' <<<"$b" || { echo "$1 $2: no packages: read"; return 1; }
  # shellcheck disable=SC2016 # the workflow's own text, not expanded here
  # crane's container runs as its own user (65532); docker login writes a new
  # config.json readable by the runner's user only, and keeps the mode of one
  # that exists. So the file is made readable first (run 52459539570: 101 jobs
  # failed on "open /auth/config.json: permission denied").
  in_order "$b" 'DOCKER_CONFIG=$RUNNER_TEMP/docker-config' \
    'chmod 0644 "$RUNNER_TEMP/docker-config/config.json"' 'name: Log in to GHCR' 'uses: stakater/actions/docker-login@' \
    'registry: ghcr.io' 'password: ${{ secrets.GITHUB_TOKEN }}' "$3"
}
# SA-11007: kubectl exec through WebSocket broke in five images' tests on the
# OpenShift runner (re-test 52603624170): "unexpected EOF", an empty answer,
# or a hang. The OpenShift re-test runs exec through SPDY.
# A here-string, not job_block | grep -q: under pipefail grep's exit at its
# match kills job_block's write (SIGPIPE) and fails the case at random (PR
# #968's verify, twice, 2026-12-31; SA-10862, #426).
os_exec_spdy() { grep -qE '^      KUBECTL_REMOTE_COMMAND_WEBSOCKETS: "false"$' <<<"$(job_block .github/workflows/retest.yaml openshift)"; }
expect_pass "retest-openshift: kubectl exec goes through SPDY, not WebSocket, on the OpenShift runner (SA-11007)" os_exec_spdy
expect_pass "tests: no workflow job block is piped into grep -q (SIGPIPE under pipefail)" no_job_block_pipe_to_grep_q
expect_pass "retest-openshift: the OpenShift re-test logs in to GHCR, readable by the engine, before it reads tags" \
  os_logs_in retest.yaml openshift 'scripts/retest-openshift.sh'
# shellcheck disable=SC2016 # the workflow's own text, not expanded here
expect_pass "build-certify: the publish run's OpenShift job logs in to GHCR the same way before it pulls the staged digest (SA-10986)" \
  os_logs_in build-certify.yaml openshift 'docker pull --platform linux/amd64 "$REF"'
# A stack built in a pull request runs pinned factory images beside its own
# (Harbor's Valkey): since every package went private, the job logs in first.
stack_logs_in() {
  local b
  b=$(job_block .github/workflows/images.yaml stack)
  grep -qE '^      packages: read( |$)' <<<"$b" || { echo "no packages: read"; return 1; }
  # shellcheck disable=SC2016 # the workflow's own text, not expanded here
  in_order "$b" 'name: Log in to GHCR' 'uses: stakater/actions/docker-login@' 'registry: ghcr.io' \
    'password: ${{ secrets.GITHUB_TOKEN }}' 'make stack STACK_DIR='
}
expect_pass "images.yaml: the stack build job logs in to GHCR before it runs the stack (private packages)" stack_logs_in
# The login reaches crane on the OpenShift path: retest-openshift.sh runs
# ENGINE=docker, and a stand-in docker answers crane ls only when the login
# file in DOCKER_CONFIG is mounted (as GHCR does for a private package), then
# refuses the pull, so the run stops there. Without a login, it stops at the tags.
OSL="$TMP/os-login"
mkdir -p "$OSL/bin" "$OSL/cfg"
printf '{"auths":{"ghcr.io":{"auth":"eDp5"}}}\n' >"$OSL/cfg/config.json"
cat >"$OSL/bin/docker" <<STUB
#!/usr/bin/env bash
echo "\$*" >>"$OSL/log"
case " \$* " in
  *" ls ghcr.io/stakater/ubi/image-good "*)
    if [[ " \$* " == *" -v $OSL/cfg/config.json:/auth/config.json:ro "* ]]; then echo v1.2.3-1; exit 0; fi
    echo "UNAUTHORIZED: authentication required" >&2; exit 1 ;;
esac
[ "\$1" != pull ] || exit 1
# Everything else (yq) on the real engine, with this machine's own login.
env -u DOCKER_CONFIG "$(command -v "${ENGINE:-docker}")" "\$@"
STUB
chmod +x "$OSL/bin/docker"
os_login_run() { # <DOCKER_CONFIG>: retest-openshift.sh's message
  rm -f "$OSL/log"
  ! rwl 60 env PATH="$OSL/bin:$PATH" DOCKER_CONFIG="$1" scripts/retest-openshift.sh "$FIX/image-good" "$OSL/out" "$OSL/records" 2>&1
}
os_login_tags() {
  local got
  got=$(os_login_run "$OSL/cfg") || { echo "it passed"; return 1; }
  grep -q 'could not pull ghcr.io/stakater/ubi/image-good:v1.2.3-1' <<<"$got" || { echo "got: $got"; return 1; }
  grep -q '^pull ' "$OSL/log"
}
expect_pass "retest-openshift: with a GHCR login in DOCKER_CONFIG, crane reads the tags and the pull is next" os_login_tags
os_login_none() { os_login_run "$OSL/none"; }
expect_pass "retest-openshift: without a login, a private package's tags cannot be read, and it says so" \
  bash -c "$(declare -f os_login_run rwl os_login_none); OSL='$OSL' FIX='$FIX'; os_login_none | grep -q 'could not list tags of ghcr.io/stakater/ubi/image-good'"
dir=$(os_waived os-no-reason '' 2026-12-20)
expect_fail "check-image: an OpenShift waiver without a reason fails rule 25" "rule 25:.*reason" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(os_waived os-expired later 2026-11-20)
expect_fail "check-image: an OpenShift waiver whose date has passed fails rule 25" "rule 25:.*expired" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(os_waived os-too-far later 2027-03-01)
expect_fail "check-image: an OpenShift waiver more than 30 days ahead fails rule 25" "rule 25:.*30 days" env NOW=$RULE_NOW scripts/check-image.sh "$dir"

# ------------------------- check-image.sh: rules 28, 22, 23, 19, 25 (Rust)
# rule 28 (ADR-002 rev 16): an upstream with no release in the last 6 months
# is admitted only by an exception in image.yaml (reason, owner, decided, and
# a review date at most 6 months ahead). An upstream with no release at all is
# pinned at a commit, with a Go pseudo-version as upstream.version, and needs
# the exception. "Today" is 2026-12-01 here.
PSEUDO=v0.0.0-20261130120000-0123456789ab
admitted() { # <case-name> <version> <exception lines, or empty for none>
  local dir
  dir=$(mutate "$1" image.yaml "s/version: v1.2.3/version: $2/")
  sed -i.bak "s/^ARG UPSTREAM_VERSION=v1.2.3/ARG UPSTREAM_VERSION=$2/" "$dir/Containerfile" && rm -f "$dir/Containerfile.bak"
  [ -z "$3" ] || printf 'admission:\n  exception:\n%b' "$3" >>"$dir/image.yaml"
  echo "$dir"
}
EXC='    reason: we use it regularly; upstream has not released since 2024\n    owner: Example Owner\n    decided: 2026-11-30\n'
dir=$(admitted exc-pseudo-none "$PSEUDO" '')
expect_fail "check-image: an untagged upstream (pseudo-version) with no exception fails rule 28" "rule 28:.*exception" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(admitted exc-pseudo-ok "$PSEUDO" "${EXC}    review: 2027-05-30\n")
expect_pass "check-image: an untagged upstream with a complete exception passes rule 28" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(admitted exc-tagged-ok v1.2.3 "${EXC}    review: 2027-05-30\n")
expect_pass "check-image: a tagged upstream with an old release and a complete exception passes rule 28" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(admitted exc-pseudo-other-commit v0.0.0-20261130120000-ffffffffffff "${EXC}    review: 2027-05-30\n")
expect_fail "check-image: a pseudo-version that names another commit fails rule 28" "rule 28:.*ffffffffffff.*0123456789ab" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(admitted exc-pseudo-bad-date v0.0.0-20261340120000-0123456789ab "${EXC}    review: 2027-05-30\n")
expect_fail "check-image: a pseudo-version whose timestamp is not a time fails rule 28" "rule 28:.*timestamp" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
# Upstream's own build version, v<major>.<minor>.<commits>-g<short commit>
# (ADR-002 rev 18): accepted like a pseudo-version, with the same exception.
BUILDV=v0.1.42-g0123456
dir=$(admitted exc-buildv-ok "$BUILDV" "${EXC}    review: 2027-05-30\n")
expect_pass "check-image: an untagged upstream named by its own build version, with an exception, passes rule 28" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(admitted exc-buildv-none "$BUILDV" '')
expect_fail "check-image: an upstream build version with no exception fails rule 28" "rule 28:.*exception" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(admitted exc-buildv-other v0.1.42-gfffffff "${EXC}    review: 2027-05-30\n")
expect_fail "check-image: an upstream build version that names another commit fails rule 28" "rule 28:.*fffffff.*0123456" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
# A snapshot name (ADR-002 rev 25, story R.2): v<base>_git<YYYYMMDD>[_<n>].<first
# 7 of the commit>. Untagged like a pseudo-version, so it needs the exception;
# fetch-source.sh checks the base, the date and the count against the source.
SNAP=v1.4.0_git20261130.0123456
dir=$(admitted exc-snap-ok "$SNAP" "${EXC}    review: 2027-05-30\n")
expect_pass "check-image: an untagged upstream named by its snapshot name, with an exception, passes rule 28" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(admitted exc-snap-seq v0.0.0_git20261130_2.0123456 "${EXC}    review: 2027-05-30\n")
expect_pass "check-image: a snapshot with no base and a same-day count passes rule 28" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(admitted exc-snap-none "$SNAP" '')
expect_fail "check-image: a snapshot name with no exception fails rule 28" "rule 28:.*exception" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(admitted exc-snap-other v1.4.0_git20261130.fffffff "${EXC}    review: 2027-05-30\n")
expect_fail "check-image: a snapshot name that names another commit fails rule 28" "rule 28:.*fffffff.*0123456" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(admitted exc-snap-bad-date v1.4.0_git20261340.0123456 "${EXC}    review: 2027-05-30\n")
expect_fail "check-image: a snapshot name whose date is not a date fails rule 28" "rule 28:.*date" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(admitted exc-snap-zero-seq v1.4.0_git20261130_0.0123456 "${EXC}    review: 2027-05-30\n")
expect_fail "check-image: a snapshot name with a same-day count of 0 fails rule 28" "rule 28:.*_0" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(admitted exc-snap-bare-zero v0_git20261130.0123456 "${EXC}    review: 2027-05-30\n")
expect_fail "check-image: a snapshot with no base written 0, not 0.0.0, fails rule 28" "rule 28:.*0\\.0\\.0" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
# The version of what upstream packages, read from a file of its source at the
# pinned commit (upstream.versionFrom, ADR-002 rev 20): v<appVersion>-g<short commit>.
from_chart() { # <case-name> <version> <versionFrom> <exception lines>
  local dir
  dir=$(admitted "$1" "$2" "$4")
  awk -v v="$3" '{ print } /^  commit: / && !d { print "  versionFrom: " v; d = 1 }' "$dir/image.yaml" >"$dir/i" && mv "$dir/i" "$dir/image.yaml"
  echo "$dir"
}
dir=$(from_chart exc-chart-ok v6.5-g0123456 charts/x/Chart.yaml "${EXC}    review: 2027-05-30\n")
expect_pass "check-image: an untagged commit named by its chart's appVersion, with an exception, passes rule 28" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(from_chart exc-chart-none v6.5-g0123456 charts/x/Chart.yaml '')
expect_fail "check-image: a version from a chart with no exception fails rule 28" "rule 28:.*exception" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(from_chart exc-chart-other v6.5-gfffffff charts/x/Chart.yaml "${EXC}    review: 2027-05-30\n")
expect_fail "check-image: a version from a chart that names another commit fails rule 28" "rule 28:.*fffffff.*0123456" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(from_chart exc-chart-nohash v6.5 charts/x/Chart.yaml "${EXC}    review: 2027-05-30\n")
expect_fail "check-image: a version from a chart without the commit fails rule 28" "rule 28:.*versionFrom" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(from_chart exc-chart-path v6.5-g0123456 ../Chart.yaml "${EXC}    review: 2027-05-30\n")
expect_fail "check-image: versionFrom outside the source fails rule 28" "rule 28:.*versionFrom" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(admitted exc-no-reason "$PSEUDO" '    owner: Example Owner\n    decided: 2026-11-30\n    review: 2027-05-30\n')
expect_fail "check-image: an exception without a reason fails rule 28" "rule 28:.*reason" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(admitted exc-no-owner "$PSEUDO" '    reason: needed\n    decided: 2026-11-30\n    review: 2027-05-30\n')
expect_fail "check-image: an exception without an owner fails rule 28" "rule 28:.*owner" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(admitted exc-no-decided "$PSEUDO" '    reason: needed\n    owner: Example Owner\n    review: 2027-05-30\n')
expect_fail "check-image: an exception without the date it was decided fails rule 28" "rule 28:.*decided" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(admitted exc-expired "$PSEUDO" "${EXC}    review: 2026-11-20\n")
expect_fail "check-image: an exception whose review date has passed fails rule 28" "rule 28:.*review.*passed" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(admitted exc-too-far "$PSEUDO" "${EXC}    review: 2027-07-01\n")
expect_fail "check-image: an exception reviewed more than 6 months ahead fails rule 28" "rule 28:.*6 months" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(admitted exc-no-review "$PSEUDO" "$EXC")
expect_fail "check-image: an exception without a review date fails rule 28" "rule 28:.*review" env NOW=$RULE_NOW scripts/check-image.sh "$dir"

# rule 22 (ADR-010 layer 4, copied from Hummingbird's "versions" test): the
# image says how its binary reports its version, so the build can check it is
# the pinned one; or says why it reports none.
ver() { # <case-name> <lines that replace the fixture's version block>
  local dir
  dir=$(mutate "$1" image.yaml 's/^consumers: \[\]/consumers: []/')
  awk -v block="$2" '
    /^  version:$/ { skip = 1; if (block != "") printf "%s", block; next }
    skip && /^    / { next }
    { skip = 0; print }' "$dir/image.yaml" >"$dir/image.yaml.new" && mv "$dir/image.yaml.new" "$dir/image.yaml"
  echo "$dir"
}
dir=$(ver version-none-reason '  version:\n    none: the binary has no version flag and prints none at start-up\n')
expect_pass "check-image: an image may say why its binary reports no version" scripts/check-image.sh "$dir"
dir=$(ver version-entrypoint '  version:\n    entrypoint: /usr/local/bin/app\n    command: ["version"]\n')
expect_pass "check-image: the version command may name another entrypoint" scripts/check-image.sh "$dir"
dir=$(ver version-missing '')
expect_fail "check-image: an image that does not say how it reports its version fails rule 22" "rule 22:.*test.version" scripts/check-image.sh "$dir"
dir=$(ver version-empty-command '  version:\n    command: []\n')
expect_fail "check-image: an empty version command fails rule 22" "rule 22:" scripts/check-image.sh "$dir"
dir=$(ver version-both '  version:\n    command: ["--version"]\n    none: because\n')
expect_fail "check-image: a version command next to a reason for none fails rule 22" "rule 22:.*both" scripts/check-image.sh "$dir"
dir=$(ver version-none-empty '  version:\n    none: ""\n')
expect_fail "check-image: no version without a reason fails rule 22" "rule 22:" scripts/check-image.sh "$dir"
# A tag with a suffix (Keycloak's 26.6.9-redhat2): the binary reports the
# version without it, which the tag must start with.
dir=$(ver version-expect '  version:\n    command: ["--version"]\n    expect: v1.2.3\n')
expect_pass "check-image: a version expected as the start of upstream's tag passes rule 22" scripts/check-image.sh "$dir"
dir=$(ver version-expect-other '  version:\n    command: ["--version"]\n    expect: v9.9.9\n')
expect_fail "check-image: a version expected that upstream's tag does not start with fails rule 22" "rule 22:.*expect" scripts/check-image.sh "$dir"

# rule 23 (ADR-010 layer 4; Hummingbird's "exit-on-invalid-kubeconfig"): an
# image may say how it is given a bad configuration and what it must say. The
# build then fails unless it exits non-zero with that message. Optional; when
# present it must be complete.
bad_config() { # <case-name> <lines to add under test:>
  local dir
  dir=$(mutate "$1" image.yaml 's/^consumers: \[\]/consumers: []/')
  awk -v block="$2" '{ print } /^  command: \["--help"\]/ { printf "%s", block }' "$dir/image.yaml" >"$dir/image.yaml.new" && mv "$dir/image.yaml.new" "$dir/image.yaml"
  echo "$dir"
}
dir=$(bad_config badconfig-good '  badConfig:\n    command: ["--config=/no/such/file"]\n    message: "no such file"\n')
expect_pass "check-image: a bad-configuration check with a command and a message passes" scripts/check-image.sh "$dir"
dir=$(bad_config badconfig-no-message '  badConfig:\n    command: ["--config=/no/such/file"]\n')
expect_fail "check-image: a bad-configuration check without a message fails rule 23" "rule 23:.*message" scripts/check-image.sh "$dir"
dir=$(bad_config badconfig-no-command '  badConfig:\n    message: "no such file"\n')
expect_fail "check-image: a bad-configuration check without a command fails rule 23" "rule 23:.*command" scripts/check-image.sh "$dir"

# rule 19 (story X.1, ADR-005): a Crossplane package is kind xpkg, says whether
# it is a provider or a function, and carries /package.yaml. It needs no
# smoke.port: scripts/xpkg-smoke.sh installs it into a real Crossplane.
xpkg() { # <case-name>: the good fixture turned into a good xpkg
  local dir
  dir=$(mutate "$1" image.yaml 's/^kind: container/kind: xpkg/')
  sed -i.bak -e '/^smoke:/,/^consumers:/{/^consumers:/!d;}' "$dir/image.yaml" && rm -f "$dir/image.yaml.bak"
  printf 'package:\n  type: provider\n' >>"$dir/image.yaml"
  printf 'COPY --from=build /out/package.yaml /package.yaml\n' >>"$dir/Containerfile"
  echo "$dir"
}
dir=$(xpkg xpkg-good)
expect_pass "check-image: an xpkg with package.type and /package.yaml passes, without smoke.port" scripts/check-image.sh "$dir"
dir=$(xpkg xpkg-no-type) && sed -i.bak -e '/^package:/,$d' "$dir/image.yaml" && rm -f "$dir/image.yaml.bak"
expect_fail "check-image: an xpkg without package.type fails rule 19" "rule 19:.*package.type" scripts/check-image.sh "$dir"
dir=$(xpkg xpkg-bad-type) && sed -i.bak -e 's/^  type: provider/  type: configuration/' "$dir/image.yaml" && rm -f "$dir/image.yaml.bak"
expect_fail "check-image: an xpkg of an unknown type fails rule 19" "rule 19:.*package.type" scripts/check-image.sh "$dir"
dir=$(xpkg xpkg-no-file) && sed -i.bak -e '/package.yaml/d' "$dir/Containerfile" && rm -f "$dir/Containerfile.bak"
expect_fail "check-image: an xpkg whose Containerfile writes no /package.yaml fails rule 19" "rule 19:.*/package.yaml" scripts/check-image.sh "$dir"
# smoke.writable (story X.1): paths a package's pod gets as empty writable
# directories, since its root filesystem is read-only. provider-helm keeps
# Helm's cache under /tmp.
dir=$(xpkg xpkg-writable) && printf 'smoke:\n  writable: ["/tmp"]\n' >>"$dir/image.yaml"
expect_pass "check-image: an xpkg may name writable paths for its smoke test" scripts/check-image.sh "$dir"
dir=$(xpkg xpkg-writable-relative) && printf 'smoke:\n  writable: ["tmp"]\n' >>"$dir/image.yaml"
expect_fail "check-image: a writable path that is not absolute fails rule 14" "rule 14:.*smoke.writable" scripts/check-image.sh "$dir"
dir=$(xpkg xpkg-writable-string) && printf 'smoke:\n  writable: /tmp\n' >>"$dir/image.yaml"
expect_fail "check-image: smoke.writable that is not a list fails rule 14" "rule 14:.*smoke.writable" scripts/check-image.sh "$dir"
dir=$(mutate container-with-package image.yaml 's/^consumers: \[\]/consumers: []/') && printf 'package:\n  type: provider\n' >>"$dir/image.yaml"
expect_fail "check-image: a container with a package block fails rule 19" "rule 19:.*kind: xpkg" scripts/check-image.sh "$dir"

# rule 36, coveredBy (the owner, 2027-01-02: "yes change rule 36"): a
# Crossplane package's chart test is another image's chart entry whose
# scenario installs it: coveredBy: images/<image>#<entry>. COV is a
# repository root (CHECK_IMAGE_ROOT) with images/host, whose entry scenario's
# preInstall execs a script that names the package (image-good); and entry
# other, whose preInstall names nothing.
COV="$TMP/coveredby-root"
mkdir -p "$COV/images/host/charts" "$COV/scripts"
printf 'kind: container\nname: host\ncharts:\n  - name: scenario\n    preInstall: charts/pre.sh\n  - name: other\n    preInstall: charts/other.sh\n' >"$COV/images/host/image.yaml"
# shellcheck disable=SC2016 # the generated script's own text, expanded when it runs
printf '#!/usr/bin/env bash\nexec "$(dirname "$0")/../../../scripts/install.sh"\n' >"$COV/images/host/charts/pre.sh"
printf '#!/usr/bin/env bash\necho installs image-good with xpkg-smoke\n' >"$COV/scripts/install.sh"
printf '#!/usr/bin/env bash\necho installs nothing\n' >"$COV/images/host/charts/other.sh"
covered() { # <case> <coveredBy value> [container]: the good xpkg (or container) whose one chart entry is coveredBy
  local dir
  if [ -n "${3:-}" ]; then dir=$(mutate "$1" image.yaml 's/^consumers: \[\]/consumers: []/'); else dir=$(xpkg "$1"); fi
  awk '/^charts:/ { skip = 1; next } skip && /^[^ ]/ { skip = 0 } !skip' "$dir/image.yaml" >"$dir/image.yaml.new" && mv "$dir/image.yaml.new" "$dir/image.yaml"
  printf 'charts:\n  - name: via-host\n    coveredBy: %s\n' "$2" >>"$dir/image.yaml"
  echo "$dir"
}
dir=$(covered cov-good 'images/host#scenario')
expect_pass "check-image: a package's chart entry covered by another image's scenario that installs it passes rule 36" env CHECK_IMAGE_ROOT="$COV" scripts/check-image.sh "$dir"
dir=$(covered cov-container 'images/host#scenario' container)
expect_fail "check-image: coveredBy on a container image fails rule 36" "rule 36:.*coveredBy is for a Crossplane package" env CHECK_IMAGE_ROOT="$COV" scripts/check-image.sh "$dir"
dir=$(covered cov-no-image 'images/nowhere#scenario')
expect_fail "check-image: coveredBy naming an image that is not there fails rule 36" "rule 36:.*images/nowhere, which has no image.yaml" env CHECK_IMAGE_ROOT="$COV" scripts/check-image.sh "$dir"
dir=$(covered cov-no-entry 'images/host#missing')
expect_fail "check-image: coveredBy naming an entry the image does not declare fails rule 36" "rule 36:.*does not declare" env CHECK_IMAGE_ROOT="$COV" scripts/check-image.sh "$dir"
dir=$(covered cov-not-installed 'images/host#other')
expect_fail "check-image: coveredBy naming an entry whose scenario does not install the package fails rule 36" "rule 36:.*does not install image-good" env CHECK_IMAGE_ROOT="$COV" scripts/check-image.sh "$dir"
dir=$(covered cov-bad-form 'host/scenario')
expect_fail "check-image: coveredBy not of the form images/<image>#<entry> fails rule 36" "rule 36:.*must be images/<image>#<chart entry>" env CHECK_IMAGE_ROOT="$COV" scripts/check-image.sh "$dir"

# rule 25 (story L.1, ADR-003 decision 13): Rust as an image's main language.
# cargo is a main-language prefetch like gomod. The CVE gate sees no crate in a
# Rust binary unless the image tells it: grype reads only what cargo-auditable
# records in the binary, and trivy also reads a shipped Cargo.lock. So a Rust
# image does both.
rust() { # <case-name>: the good fixture turned into a good Rust image
  local dir
  dir=$(mutate "$1" image.yaml 's/"type": "gomod"/"type": "cargo"/')
  printf 'RUN cargo auditable build --release --locked --offline\n' >>"$dir/Containerfile"
  printf 'COPY --from=build /src/Cargo.lock /usr/share/image-good/Cargo.lock\n' >>"$dir/Containerfile"
  echo "$dir"
}
dir=$(rust rust-good)
expect_pass "check-image: a Rust image (cargo prefetch of the main source) with cargo-auditable and a shipped Cargo.lock passes" scripts/check-image.sh "$dir"
dir=$(rust rust-no-lock) && sed -i.bak -e '/Cargo.lock/d' "$dir/Containerfile" && rm -f "$dir/Containerfile.bak"
expect_fail "check-image: a Rust image that ships no Cargo.lock fails rule 25" "rule 25:.*Cargo.lock" scripts/check-image.sh "$dir"
dir=$(rust rust-lock-elsewhere) && sed -i.bak -e 's#/usr/share/image-good/Cargo.lock#/Cargo.lock#' "$dir/Containerfile" && rm -f "$dir/Containerfile.bak"
expect_fail "check-image: a Rust image that ships its Cargo.lock elsewhere fails rule 25" "rule 25:.*/usr/share/image-good/Cargo.lock" scripts/check-image.sh "$dir"
dir=$(rust rust-not-auditable) && sed -i.bak -e 's/cargo auditable build/cargo build/' "$dir/Containerfile" && rm -f "$dir/Containerfile.bak"
expect_fail "check-image: a Rust image built without cargo-auditable fails rule 25" "rule 25:.*cargo auditable" scripts/check-image.sh "$dir"
dir=$(mutate rust-second-source image.yaml 's#^  prefetch: .*#  prefetch: '"'"'[{"type": "gomod", "path": "."}, {"type": "cargo", "path": "_sources/engine"}]'"'"'#')
expect_pass "check-image: Rust in a second source only (function-kcl) is not a Rust image for rule 25" scripts/check-image.sh "$dir"

# ------------------------------------- check-image.sh: rules 27 to 32, 42
# rule 27 (story U.1, ADR-003 decision 15): UBI packages from a lockfile,
# installed from the prefetched repositories only, with signature checks on.
# The lock records the base it was resolved against; it must be this base.
dir=$(rpm_image rpm-good)
expect_pass "check-image: an image with a UBI lock, its input and an install from the prefetched repositories passes rule 27" scripts/check-image.sh "$dir"
dir=$(rpm_image rpm-no-input) && rm "$dir/rpms.in.yaml"
expect_fail "check-image: a lock without rpms.in.yaml fails rule 27" "rule 27:.*rpms.in.yaml" scripts/check-image.sh "$dir"
dir=$(rpm_image rpm-no-lock) && rm "$dir/rpms.lock.yaml"
expect_fail "check-image: rpms.in.yaml without a lock fails rule 27" "rule 27:.*rpms.lock.yaml" scripts/check-image.sh "$dir"
dir=$(rpm_image rpm-install-no-lock) && rm "$dir/rpms.lock.yaml" "$dir/rpms.in.yaml"
expect_fail "check-image: an RPM install without a lock fails rule 27" "rule 27:.*install" scripts/check-image.sh "$dir"
dir=$(rpm_image rpm-dnf-no-lock) && rm "$dir/rpms.lock.yaml" "$dir/rpms.in.yaml" && rpm_sed "$dir/Containerfile" 's#microdnf install -y --nodocs --setopt=reposdir=[^ ]* jq#dnf -y install jq#'
expect_fail "check-image: a dnf install without a lock fails rule 27" "rule 27:.*install" scripts/check-image.sh "$dir"
dir=$(rpm_image rpm-no-reposdir) && rpm_sed "$dir/Containerfile" 's# --setopt=reposdir=[^ ]*##'
expect_fail "check-image: an install that does not name the prefetched repositories fails rule 27" "rule 27:.*reposdir" scripts/check-image.sh "$dir"
dir=$(rpm_image rpm-nogpgcheck) && rpm_sed "$dir/Containerfile" 's#microdnf install -y#microdnf install -y --nogpgcheck#'
expect_fail "check-image: an install with --nogpgcheck fails rule 27" "rule 27:.*signature" scripts/check-image.sh "$dir"
dir=$(rpm_image rpm-gpgcheck-0) && rpm_sed "$dir/Containerfile" 's#microdnf install -y#microdnf install -y --setopt=gpgcheck=0#'
expect_fail "check-image: an install with gpgcheck=0 fails rule 27" "rule 27:.*signature" scripts/check-image.sh "$dir"
dir=$(rpm_image rpm-enablerepo) && rpm_sed "$dir/Containerfile" 's#microdnf install -y#microdnf install -y --enablerepo=ubi-9-baseos-rpms#'
expect_fail "check-image: an install that enables another repository fails rule 27" "rule 27:.*enablerepo" scripts/check-image.sh "$dir"
dir=$(rpm_image rpm-not-ubi) && rpm_sed "$dir/rpms.lock.yaml" 's#https://cdn-ubi.redhat.com/content/public/ubi/dist/ubi9/9/x86_64/baseos#https://mirror.example.org/centos/9/BaseOS#'
expect_fail "check-image: a locked package from outside UBI's repositories fails rule 27" "rule 27:.*mirror.example.org" scripts/check-image.sh "$dir"
dir=$(rpm_image rpm-ubi8-on-ubi9) && rpm_sed "$dir/rpms.lock.yaml" 's#/ubi/dist/ubi9/9/x86_64/baseos#/ubi/dist/ubi8/8/x86_64/baseos#'
expect_fail "check-image: a UBI 8 package on a UBI 9 base fails rule 27" "rule 27:.*ubi8" scripts/check-image.sh "$dir"
dir=$(rpm_image rpm-md5) && rpm_sed "$dir/rpms.lock.yaml" 's#checksum: sha256:bbf3a251[a-f0-9]*#checksum: md5:0123456789abcdef0123456789abcdef#'
expect_fail "check-image: a locked package without a sha256 checksum fails rule 27" "rule 27:.*sha256" scripts/check-image.sh "$dir"
dir=$(rpm_image rpm-no-size) && rpm_sed "$dir/rpms.lock.yaml" '/size: 197415/d'
expect_fail "check-image: a locked package without its size fails rule 27" "rule 27:.*size" scripts/check-image.sh "$dir"
dir=$(rpm_image rpm-aarch64) && rpm_sed "$dir/rpms.lock.yaml" 's#arch: x86_64#arch: aarch64#'
expect_fail "check-image: a lock for another architecture fails rule 27" "rule 27:.*x86_64" scripts/check-image.sh "$dir"
dir=$(rpm_image rpm-empty) && rpm_sed "$dir/rpms.lock.yaml" "/^  packages:\$/,\$d" && printf '  packages: []\n' >>"$dir/rpms.lock.yaml"
expect_fail "check-image: a lock with no package fails rule 27" "rule 27:.*no package" scripts/check-image.sh "$dir"
dir=$(rpm_image rpm-stale-base) && rpm_sed "$dir/Containerfile" 's#^ARG BASE_TAG=.*#ARG BASE_TAG=latest@sha256:9999999999999999999999999999999999999999999999999999999999999999#'
expect_fail "check-image: a lock resolved against another base digest fails rule 27" "rule 27:.*rpm-lock.sh" scripts/check-image.sh "$dir"
dir=$(rpm_image rpm-no-header) && rpm_sed "$dir/rpms.lock.yaml" '/^# base:/d'
expect_fail "check-image: a lock that does not record its base fails rule 27" "rule 27:.*base" scripts/check-image.sh "$dir"
dir=$(rpm_image rpm-hardened-base) && rpm_sed "$dir/Containerfile" 's#^ARG BASE_IMAGE=.*#ARG BASE_IMAGE=hi/image-good#'
expect_fail "check-image: a lock on a base that is not UBI fails rule 27" "rule 27:.*UBI" scripts/check-image.sh "$dir"

# rule 31 (story G.1, ADR-010 revision 5): an image that cannot run under
# restricted pod security declares the profile it is tested under: root, the
# capabilities it names, the reason and the owner's date; nothing wider.
profile_image() { # <case> <profile as JSON> [no-deploy]
  local dir
  dir=$(mutate "$1" image.yaml "s|^test:|test:\\
  securityProfile: $2|")
  if [ -z "${3:-}" ]; then
    mkdir -p "$dir/smoke" && printf '#!/bin/sh\n' >"$dir/smoke/deploy.sh" && chmod +x "$dir/smoke/deploy.sh"
  fi
  echo "$dir"
}
dir=$(profile_image profile-good "$PROFILE_OK")
expect_pass "check-image: a declared security profile passes rule 31" scripts/check-image.sh "$dir"
while IFS='~' read -r name profile pattern; do
  [ -n "$name" ] || continue
  dir=$(profile_image "profile-$name" "$profile")
  expect_fail "check-image: a security profile $name fails rule 31" "rule 31:.*$pattern" scripts/check-image.sh "$dir"
done <<'CASES'
without-a-reason~{"runAsUser": 0, "capabilities": ["CHOWN"], "decided": "2026-12-15"}~reason
without-the-date-decided~{"runAsUser": 0, "capabilities": ["CHOWN"], "reason": "r"}~decided
with-SYS_ADMIN~{"runAsUser": 0, "capabilities": ["CHOWN", "SYS_ADMIN"], "reason": "r", "decided": "2026-12-15"}~SYS_ADMIN
with-every-capability~{"runAsUser": 0, "capabilities": ["ALL"], "reason": "r", "decided": "2026-12-15"}~ALL
with-no-capability~{"runAsUser": 0, "capabilities": [], "reason": "r", "decided": "2026-12-15"}~capabilities
that-is-privileged~{"runAsUser": 0, "capabilities": ["CHOWN"], "privileged": true, "reason": "r", "decided": "2026-12-15"}~privileged
for-another-user-than-root~{"runAsUser": 1000, "capabilities": ["CHOWN"], "reason": "r", "decided": "2026-12-15"}~runAsUser
CASES
dir=$(profile_image profile-no-deploy "$PROFILE_OK" no-deploy)
expect_fail "check-image: a security profile without smoke/deploy.sh fails rule 31" "rule 31:.*deploy.sh" scripts/check-image.sh "$dir"

# rule 32: a consumer is a product under one name; "sco" next to
# "stakater-cloud-orchestrator" counted as a second product (owner, 2026-12-15).
dir=$(mutate consumer-known image.yaml 's/^consumers: \[\]/consumers: [stakater-cloud-orchestrator, multi-tenant-operator]/')
expect_pass "check-image: known products as consumers pass rule 32" scripts/check-image.sh "$dir"
dir=$(mutate consumer-unknown image.yaml 's/^consumers: \[\]/consumers: [sco]/')
expect_fail "check-image: a consumer under another name fails rule 32" "rule 32:.*sco" scripts/check-image.sh "$dir"
# The catalogue site shows no product an image is used by (owner, 2026-12-18):
# its data does not carry them, and its pages do not show them.
no_used_by_on_site() {
  ! grep -n 'consumers' scripts/site-data.sh site/*.js site/*.html &&
    ! grep -n 'Used by' site/*.js site/*.html
}
expect_pass "site: no 'used by' in the site's data or pages" no_used_by_on_site

# rule 30 (story G.1, ADR-003 revision 14 (a)): a source used for the headers
# of a UBI library (headersFor: <package>) is at the version the lock installs,
# so the program is compiled against the headers of the library it runs with.
headers_image() { # <case> <version> [package, default jq]
  local dir
  dir=$(rpm_image "$1")
  awk -v v="$2" -v p="${3:-jq}" '{ print } /^  prefetch:/ {
    print "  extraSources:"; print "    - path: _sources/jq"
    print "      repo: https://github.com/jqlang/jq"
    print "      commit: 0123456789abcdef0123456789abcdef01234567"
    print "      version: " v; print "      headersFor: " p }' "$dir/image.yaml" >"$dir/image.yaml.new" &&
    mv "$dir/image.yaml.new" "$dir/image.yaml"
  echo "$dir"
}
dir=$(headers_image headers-good jq-1.6)
expect_pass "check-image: headers at the locked package's version pass rule 30" scripts/check-image.sh "$dir"
dir=$(headers_image headers-newer jq-1.7.1)
expect_fail "check-image: headers at another version than the locked package fail rule 30" "rule 30:.*1\.6" scripts/check-image.sh "$dir"
dir=$(headers_image headers-unlocked v1.0 libfoo)
expect_fail "check-image: headers for a package the lock does not install fail rule 30" "rule 30:.*libfoo" scripts/check-image.sh "$dir"
# A package the base already has is not in the lock: the build checks it.
dir=$(headers_image headers-in-base v2.4.0 libacl) && printf "RUN [ \"\$(rpm -q --qf '%%{VERSION}' libacl)\" = 2.4.0 ]\n" >>"$dir/Containerfile"
expect_pass "check-image: headers of a package the base has pass rule 30 when the build checks its version" scripts/check-image.sh "$dir"
dir=$(headers_image headers-in-base-other v2.4.0 libacl) && printf "RUN [ \"\$(rpm -q --qf '%%{VERSION}' libacl)\" = 2.3.1 ]\n" >>"$dir/Containerfile"
expect_fail "check-image: headers of a package the base has fail rule 30 when the build checks another version" "rule 30:.*libacl" scripts/check-image.sh "$dir"
dir=$(headers_image headers-epoch jq-1.6) && rpm_sed "$dir/rpms.lock.yaml" 's#evr: 1.6-21.el9_9#evr: 1:1.6-21.el9_9#'
expect_pass "check-image: a locked package's epoch is not part of its version for rule 30" scripts/check-image.sh "$dir"
dir=$(headers_image headers-no-lock jq-1.6) && rm "$dir/rpms.lock.yaml" "$dir/rpms.in.yaml" &&
  rpm_sed "$dir/Containerfile" '/microdnf install/d'
expect_fail "check-image: headers with no rpms.lock.yaml fail rule 30" "rule 30:.*rpms.lock.yaml" scripts/check-image.sh "$dir"
dir=$(headers_image headers-untagged jq-1.6) && rpm_sed "$dir/image.yaml" 's#      version: jq-1.6#      untagged: no tag#'
expect_fail "check-image: headers from an untagged source fail rule 30" "rule 30:.*version" scripts/check-image.sh "$dir"

# rule 29 (story D.2, ADR-003 decision 16): a build tool that no typed
# fetcher, no UBI repository and no git source can supply (PostgreSQL's Bison
# and Flex) comes from its signed release tarball: declared in
# build.buildTools, fetched by Hermeto's generic fetcher from
# artifacts.lock.yaml (sha256), its signature checked in the build with gpgv
# against a committed key, in a stage the shipped image copies nothing from.
gen_image() { # <case-name>: the good fixture with one such build tool
  local dir
  # shellcheck disable=SC2016 # the Containerfile's own ${...}, not the shell's
  dir=$(mutate "$1" Containerfile 's#^FROM docker.io/library/golang:#FROM ${BASE_REGISTRY}/${BASE_IMAGE}:${BASE_TAG} AS tools\
COPY hermeto-output/deps/generic/ /tmp/generic/\
COPY keys/ /tmp/keys/\
RUN gpg --dearmor </tmp/keys/tool.asc >/tmp/keys.gpg \&\& gpgv --keyring /tmp/keys.gpg /tmp/generic/tool-1.0.tar.gz.sig /tmp/generic/tool-1.0.tar.gz \&\& mkdir /opt/tools\
\
FROM docker.io/library/golang:#')
  sed -i.bak -e '/^  prefetch: /r '"$FIX/generic/build-tools.yaml" "$dir/image.yaml" && rm -f "$dir/image.yaml.bak"
  cp "$FIX/generic/artifacts.lock.yaml" "$dir/" && cp -R "$FIX/generic/keys" "$dir/"
  echo "$dir"
}
gen_sed() { sed -i.bak -e "$2" "$1" && rm -f "$1.bak"; } # <file> <sed expression>
dir=$(gen_image gen-good)
expect_pass "check-image: a declared build tool from its signed tarball, checked with gpgv in a stage nothing is shipped from, passes rule 29" scripts/check-image.sh "$dir"
dir=$(gen_image gen-undeclared) && gen_sed "$dir/image.yaml" '/^  buildTools:/,/^      reason:/d'
expect_fail "check-image: artifacts.lock.yaml without build.buildTools fails rule 29" "rule 29:.*buildTools" scripts/check-image.sh "$dir"
dir=$(gen_image gen-extra) && printf '  - download_url: https://example.org/other.tar.gz\n    checksum: sha256:%s\n    filename: other.tar.gz\n' "$(printf '0%.0s' $(seq 64))" >>"$dir/artifacts.lock.yaml"
expect_fail "check-image: a generic artifact that is not a declared build tool or its signature fails rule 29" "rule 29:.*other.tar.gz" scripts/check-image.sh "$dir"
# shellcheck disable=SC2016 # a sed address, not a shell expression
dir=$(gen_image gen-no-sig) && gen_sed "$dir/artifacts.lock.yaml" '/tool-1.0.tar.gz.sig$/,$d'
expect_fail "check-image: a build tool without its signature in the lock fails rule 29" "rule 29:.*tool-1.0.tar.gz.sig" scripts/check-image.sh "$dir"
dir=$(gen_image gen-md5) && gen_sed "$dir/artifacts.lock.yaml" 's#checksum: sha256:0123[a-f0-9]*#checksum: md5:0123456789abcdef0123456789abcdef#'
expect_fail "check-image: a generic artifact without a sha256 checksum fails rule 29" "rule 29:.*sha256" scripts/check-image.sh "$dir"
dir=$(gen_image gen-http) && gen_sed "$dir/artifacts.lock.yaml" 's#https://example.org/tool/tool-1.0.tar.gz$#http://example.org/tool/tool-1.0.tar.gz#'
expect_fail "check-image: a generic artifact not fetched over https fails rule 29" "rule 29:.*https" scripts/check-image.sh "$dir"
dir=$(gen_image gen-no-key) && rm -r "$dir/keys"
expect_fail "check-image: a build tool whose key is not committed fails rule 29" "rule 29:.*keys/tool.asc" scripts/check-image.sh "$dir"
dir=$(gen_image gen-no-fingerprint) && gen_sed "$dir/image.yaml" '/fingerprint:/d'
expect_fail "check-image: a build tool without its key's fingerprint fails rule 29" "rule 29:.*fingerprint" scripts/check-image.sh "$dir"
dir=$(gen_image gen-no-reason) && gen_sed "$dir/image.yaml" '/      reason:/d'
expect_fail "check-image: a build tool without a reason fails rule 29" "rule 29:.*reason" scripts/check-image.sh "$dir"
dir=$(gen_image gen-no-gpgv) && gen_sed "$dir/Containerfile" 's#gpgv --keyring /tmp/keys.gpg /tmp/generic/tool-1.0.tar.gz.sig /tmp/generic/tool-1.0.tar.gz#true#'
expect_fail "check-image: a build tool whose signature the build does not check fails rule 29" "rule 29:.*gpgv" scripts/check-image.sh "$dir"
dir=$(gen_image gen-shipped) && gen_sed "$dir/Containerfile" 's#^COPY --from=build /out /out#COPY --from=tools /opt/tools /opt/tools#'
expect_fail "check-image: the shipped image copying from the stage that unpacks a build tool fails rule 29" "rule 29:.*ship" scripts/check-image.sh "$dir"
dir=$(gen_image gen-runtime-generic) && printf 'COPY hermeto-output/deps/generic/ /opt/\n' >>"$dir/Containerfile"
expect_fail "check-image: the shipped stage reading the generic artifacts fails rule 29" "rule 29:.*ship" scripts/check-image.sh "$dir"
dir=$(gen_image gen-tools-no-lock) && rm "$dir/artifacts.lock.yaml"
expect_fail "check-image: build.buildTools without artifacts.lock.yaml fails rule 29" "rule 29:.*artifacts.lock.yaml" scripts/check-image.sh "$dir"

# rule 42 (story L.4, ADR-003 decision 20): an upstream's signed source
# archive as the main source. upstream.sourceDist names it (the release asset
# of upstream.version), the committed key and fingerprint, the lock inside it
# and the paths it may add or change; artifacts.lock.yaml holds it and its
# .asc; build.prefetch is '[]'; the build checks the signature with gpgv; and
# rule 29 lets the shipped stage copy from the stage that unpacks it.
sdist_image() { # <case-name>: the good fixture built from a signed source archive
  local dir
  # shellcheck disable=SC2016 # the Containerfile's own ${...}, not the shell's
  dir=$(mutate "$1" Containerfile 's#^FROM docker.io/library/golang:#FROM ${BASE_REGISTRY}/${BASE_IMAGE}:${BASE_TAG} AS unpack\
COPY hermeto-output/deps/generic/demo-v1.2.3.tar.xz hermeto-output/deps/generic/demo-v1.2.3.tar.xz.asc /tmp/generic/\
COPY keys/ /tmp/keys/\
RUN gpg --dearmor </tmp/keys/demo.asc >/tmp/keys.gpg \&\& gpgv --keyring /tmp/keys.gpg /tmp/generic/demo-v1.2.3.tar.xz.asc /tmp/generic/demo-v1.2.3.tar.xz \&\& mkdir /opt/demo \&\& tar -xJf /tmp/generic/demo-v1.2.3.tar.xz -C /opt/demo\
\
FROM docker.io/library/golang:#')
  sed -i.bak -e "s/^  prefetch: .*/  prefetch: '[]'/" -e '/^  license: /r '"$FIX/source-dist/rule42.yaml" "$dir/image.yaml" && rm -f "$dir/image.yaml.bak"
  printf 'COPY --from=unpack /opt/demo /opt/demo\n' >>"$dir/Containerfile"
  mkdir -p "$dir/keys" && cp "$FIX/generic/keys/tool.asc" "$dir/keys/demo.asc"
  printf 'metadata:\n  version: "1.0"\nartifacts:\n' >"$dir/artifacts.lock.yaml"
  for f in demo-v1.2.3.tar.xz demo-v1.2.3.tar.xz.asc; do
    printf '  - download_url: https://example.org/demo/releases/download/v1.2.3/%s\n    checksum: sha256:%s\n    filename: %s\n' "$f" "$(printf '0%.0s' $(seq 64))" "$f" >>"$dir/artifacts.lock.yaml"
  done
  echo "$dir"
}
dir=$(sdist_image sdist-good)
expect_pass "check-image: a signed source archive, declared, locked and checked with gpgv, whose unpacking stage the shipped image copies from, passes rules 29 and 42" scripts/check-image.sh "$dir"
for f in file key fingerprint lock; do
  dir=$(sdist_image "sdist-no-$f") && gen_sed "$dir/image.yaml" "/^    $f: /d"
  expect_fail "check-image: upstream.sourceDist without $f fails rule 42" "rule 42:.*needs $f" scripts/check-image.sh "$dir"
done
dir=$(sdist_image sdist-other-version) && gen_sed "$dir/image.yaml" 's/^    file: demo-v1.2.3.tar.xz/    file: demo-v1.2.2.tar.xz/'
expect_fail "check-image: an archive that is not upstream.version's release asset fails rule 42" "rule 42:.*not the release asset of upstream.version" scripts/check-image.sh "$dir"
dir=$(sdist_image sdist-short-fpr) && gen_sed "$dir/image.yaml" 's/^    fingerprint: .*/    fingerprint: 0123ABCD/'
expect_fail "check-image: a fingerprint that is not 40 hex digits fails rule 42" "rule 42:.*40 hex digits" scripts/check-image.sh "$dir"
dir=$(sdist_image sdist-no-key) && rm -r "$dir/keys"
expect_fail "check-image: a source archive whose key is not committed fails rule 42" "rule 42:.*keys/demo.asc is not committed" scripts/check-image.sh "$dir"
dir=$(sdist_image sdist-no-reason) && gen_sed "$dir/image.yaml" 's/^      - {path: lock.mk, reason: .*}/      - {path: lock.mk}/'
expect_fail "check-image: a generated path without a reason fails rule 42" "rule 42:.*generated 'lock.mk' needs a reason" scripts/check-image.sh "$dir"
dir=$(sdist_image sdist-generated-deps) && gen_sed "$dir/image.yaml" 's#^      - {path: lock.mk, reason: .*}#&\
      - {path: deps/ranch/Makefile, reason: no}#'
expect_fail "check-image: a generated path under deps/ fails rule 42 (the lock's directories are checked against their origin)" "rule 42:.*outside deps/" scripts/check-image.sh "$dir"
dir=$(sdist_image sdist-prefetch) && gen_sed "$dir/image.yaml" "s/^  prefetch: .*/  prefetch: '{\"type\": \"gomod\", \"path\": \".\"}'/"
expect_fail "check-image: a source archive with a prefetch other than '[]' fails rule 42" "rule 42:.*prefetch '\[\]'" scripts/check-image.sh "$dir"
dir=$(sdist_image sdist-no-asc) && gen_sed "$dir/artifacts.lock.yaml" '/demo-v1.2.3.tar.xz.asc$/d'
expect_fail "check-image: a source archive without its signature in the lock fails rule 42" "rule 42:.*demo-v1.2.3.tar.xz.asc once" scripts/check-image.sh "$dir"
dir=$(sdist_image sdist-no-gpgv) && gen_sed "$dir/Containerfile" 's#gpgv --keyring /tmp/keys.gpg /tmp/generic/demo-v1.2.3.tar.xz.asc /tmp/generic/demo-v1.2.3.tar.xz#true#'
expect_fail "check-image: a source archive whose signature the build does not check fails rule 42" "rule 42:.*gpgv" scripts/check-image.sh "$dir"
dir=$(sdist_image sdist-ships-archive) && printf 'COPY hermeto-output/deps/generic/demo-v1.2.3.tar.xz /opt/\n' >>"$dir/Containerfile"
expect_fail "check-image: the shipped stage reading the archive itself fails rule 29" "rule 29:.*ship" scripts/check-image.sh "$dir"
dir=$(sdist_image sdist-and-tool) && sed -i.bak -e '/^  prefetch: /r '"$FIX/generic/build-tools.yaml" "$dir/image.yaml" && rm -f "$dir/image.yaml.bak" &&
  cat "$FIX/generic/artifacts.lock.yaml" | sed -n '/^  - /,$p' >>"$dir/artifacts.lock.yaml" && cp "$FIX/generic/keys/tool.asc" "$dir/keys/" &&
  gen_sed "$dir/Containerfile" 's#^COPY keys/ /tmp/keys/#COPY hermeto-output/deps/generic/ /tmp/all/\
RUN gpg --dearmor </tmp/keys/tool.asc >/tmp/tool.gpg \&\& gpgv --keyring /tmp/tool.gpg /tmp/all/tool-1.0.tar.gz.sig /tmp/all/tool-1.0.tar.gz\
COPY keys/ /tmp/keys/#'
expect_fail "check-image: the stage that unpacks the archive also reading a build tool's tarball cannot be shipped from (rule 29)" "rule 29:.*ship" scripts/check-image.sh "$dir"
dir=$(sdist_image sdist-purl) && gen_sed "$dir/image.yaml" 's#^  license: Apache-2.0#  license: Apache-2.0\
  purl: pkg:github/example/example@v1.2.3\
  cpe: "cpe:2.3:a:example:example:1.2.3:*:*:*:*:*:*:*"#'
expect_pass "check-image: upstream.purl and upstream.cpe at upstream.version pass rule 42" scripts/check-image.sh "$dir"
dir=$(sdist_image sdist-stale-cpe) && gen_sed "$dir/image.yaml" 's#^  license: Apache-2.0#  license: Apache-2.0\
  cpe: "cpe:2.3:a:example:example:1.2.2:*:*:*:*:*:*:*"#'
expect_fail "check-image: an upstream.cpe not at upstream.version fails rule 42" "rule 42:.*upstream.cpe .* is not at upstream.version" scripts/check-image.sh "$dir"
dir=$(mutate sdist-vendorinfo-bad image.yaml 's#^  prefetch: \(.*\)#  prefetch: \1\
  sourcesSbom:\
    vendorInfo: [../etc/vendor.info]#')
expect_fail "check-image: a build.sourcesSbom.vendorInfo path outside the source fails rule 42" "rule 42:.*vendorInfo '../etc/vendor.info'" scripts/check-image.sh "$dir"
dir=$(mutate sdist-vendorinfo-ok image.yaml 's#^  prefetch: \(.*\)#  prefetch: \1\
  sourcesSbom:\
    vendorInfo: [erts/emulator/pcre/vendor.info]#')
expect_pass "check-image: build.sourcesSbom.vendorInfo listing vendor.info files in the source passes rule 42" scripts/check-image.sh "$dir"

# ------------------------------------- check-image.sh: Crossplane packages
# check-package.sh: what Crossplane's own specification asks of package.yaml
# (story X.1). A package Crossplane would refuse must not get as far as a push.
PKG="$TMP/pkg" && mkdir -p "$PKG"
pkg_meta() { printf 'apiVersion: meta.pkg.crossplane.io/%s\nkind: %s\nmetadata:\n  name: example\n' "$1" "$2"; }
pkg_crd() { printf -- '---\napiVersion: apiextensions.k8s.io/v1\nkind: CustomResourceDefinition\nmetadata:\n  name: %s\n' "$1"; }
{ pkg_meta v1 Provider && pkg_crd things.example.org; } >"$PKG/provider.yaml"
{ pkg_meta v1beta1 Function && pkg_crd inputs.fn.example.org; } >"$PKG/function.yaml"
pkg_meta v1 Function >"$PKG/function-no-input.yaml"
pkg_crd things.example.org >"$PKG/no-meta.yaml"
{ pkg_meta v1 Provider && printf -- '---\n' && pkg_meta v1 Provider && pkg_crd things.example.org; } >"$PKG/two-meta.yaml"
pkg_meta v1 Provider >"$PKG/provider-no-crd.yaml"
{ pkg_meta v1 Provider && pkg_crd things.example.org && printf -- '---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: stray\n'; } >"$PKG/stray.yaml"
{ pkg_meta v1 Provider && printf 'spec:\n  dependsOn:\n    - provider: xpkg.upbound.io/upbound/provider-family-aws\n      version: ">=v1.0.0"\n' && pkg_crd things.example.org; } >"$PKG/upstream-dep.yaml"
{ pkg_meta v1 Provider && printf 'spec:\n  dependsOn:\n    - provider: ghcr.io/stakater/ubi/provider-family-aws\n      version: ">=v1.0.0"\n' && pkg_crd things.example.org; } >"$PKG/our-dep.yaml"
expect_pass "check-package: a provider with a CRD passes" scripts/check-package.sh "$PKG/provider.yaml" provider
expect_pass "check-package: a function with an input type passes" scripts/check-package.sh "$PKG/function.yaml" function
expect_pass "check-package: a function with no input type passes" scripts/check-package.sh "$PKG/function-no-input.yaml" function
expect_pass "check-package: a dependency on one of our packages passes" scripts/check-package.sh "$PKG/our-dep.yaml" provider
expect_fail "check-package: no meta object fails" "exactly one" scripts/check-package.sh "$PKG/no-meta.yaml" provider
expect_fail "check-package: two meta objects fail" "exactly one" scripts/check-package.sh "$PKG/two-meta.yaml" provider
expect_fail "check-package: a provider checked as a function fails" "Function" scripts/check-package.sh "$PKG/provider.yaml" function
expect_fail "check-package: a provider with no CRD fails" "CustomResourceDefinition" scripts/check-package.sh "$PKG/provider-no-crd.yaml" provider
expect_fail "check-package: an object that is not a CRD fails" "ConfigMap" scripts/check-package.sh "$PKG/stray.yaml" provider
expect_fail "check-package: a dependency on an upstream package fails" "xpkg.upbound.io" scripts/check-package.sh "$PKG/upstream-dep.yaml" provider
expect_fail "check-package: a missing file fails" "" scripts/check-package.sh "$PKG/does-not-exist.yaml" provider
expect_fail "check-package: an unknown type fails" "provider or function" scripts/check-package.sh "$PKG/provider.yaml" configuration

# xpkg-deps.sh (story X.2): a package's dependencies, each with the pin in
# tools.env that xpkg-smoke.sh installs first. Ours only (ADR-005 rule 3); a
# dependency with no pin fails, naming it.
x2_pin=$(sed -n 's/^PROVIDER_FAMILY_AWS_IMAGE=//p' tools.env)
{ pkg_meta v1 Provider && printf 'spec:\n  dependsOn:\n    - provider: ghcr.io/stakater/ubi/provider-nothing-here\n      version: ">=v1.0.0"\n' && pkg_crd things.example.org; } >"$PKG/dep-no-pin.yaml"
{ pkg_meta v1 Provider && printf 'spec:\n  dependsOn:\n    - provider: xpkg.crossplane.io/crossplane-contrib/provider-family-aws\n      version: ">=v1.0.0"\n' && pkg_crd things.example.org; } >"$PKG/dep-upstream.yaml"
{ pkg_meta v1 Provider && printf 'spec:\n  dependsOn:\n    - provider: ghcr.io/stakater/ubi/provider-family-aws\n      version: ">=v1.0.0"\n    - function: ghcr.io/stakater/ubi/function-kcl\n      version: ">=v0.0.0"\n' && pkg_crd things.example.org; } >"$PKG/dep-two.yaml"
xd_none() { local out; out=$(scripts/xpkg-deps.sh "$PKG/provider.yaml") && [ -z "$out" ]; }
expect_pass "xpkg-deps: a package with no dependsOn prints nothing" xd_none
xd_one() {
  local out
  out=$(scripts/xpkg-deps.sh "$PKG/our-dep.yaml") || return 1
  [ -n "$x2_pin" ] && [ "$out" = "ghcr.io/stakater/ubi/provider-family-aws $x2_pin provider" ] || {
    echo "got: $out"
    return 1
  }
}
expect_pass "xpkg-deps: a dependency of ours prints its name, the pin in tools.env, and its kind" xd_one
expect_fail "xpkg-deps: a dependency with no pin in tools.env fails, naming it" "provider-nothing-here.*PROVIDER_NOTHING_HERE_IMAGE" \
  scripts/xpkg-deps.sh "$PKG/dep-no-pin.yaml"
expect_fail "xpkg-deps: a dependency on upstream's package fails, citing ADR-005 rule 3" "xpkg.crossplane.io/crossplane-contrib/provider-family-aws.*ADR-005 rule 3" \
  scripts/xpkg-deps.sh "$PKG/dep-upstream.yaml"
xd_two() {
  local out
  out=$(scripts/xpkg-deps.sh "$PKG/dep-two.yaml") || return 1
  if [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 2 ] &&
    grep -qx "ghcr.io/stakater/ubi/provider-family-aws $x2_pin provider" <<<"$out" &&
    grep -qE '^ghcr.io/stakater/ubi/function-kcl ghcr.io/stakater/ubi/function-kcl:[^ ]+@sha256:[a-f0-9]{64} function$' <<<"$out"; then
    return 0
  fi
  echo "got: $out"
  return 1
}
expect_pass "xpkg-deps: two dependencies print two lines" xd_two
expect_fail "xpkg-deps: a missing file fails" "" scripts/xpkg-deps.sh "$PKG/does-not-exist.yaml"

# xpkg-smoke.sh's manifests, rendered without a cluster (XPKG_SMOKE_RENDER=1):
# a dependency is mirrored the customer's way (ADR-005 rule 4), installed by
# the test under its own name, and runs as restricted as the package under
# test. No kubectl, helm or kind is called.
XR="$TMP/xr" && mkdir -p "$XR/bin"
for t in kubectl helm kind; do
  # shellcheck disable=SC2016 # the stub's own variables
  printf '#!/usr/bin/env bash\necho "%s $*" >>"%s/called"\nexit 1\n' "$t" "$XR" >"$XR/bin/$t"
  chmod +x "$XR/bin/$t"
done
xr() { # <package.yaml> [VAR=value...]: what xpkg-smoke.sh would apply, as one JSON array
  local p=$1
  shift
  : >"$XR/called"
  env PATH="$XR/bin:$PATH" XPKG_SMOKE_RENDER=1 XPKG_SMOKE_PACKAGE_YAML="$p" XPKG_SMOKE_REGISTRY_IP=10.96.0.10 \
    TEST_NAMESPACE=smoke-x TEST_IMAGE=localhost/provider-aws-s3:test TEST_NAME=provider-aws-s3 TEST_PACKAGE_TYPE=provider \
    TEST_PACKAGE_VERSION=v2.10.0 TEST_RUN_AS_USER=1000650000 "$@" scripts/xpkg-smoke.sh >"$XR/out.json" || return 1
  [ ! -s "$XR/called" ] || {
    echo "called a cluster tool in render mode:"
    cat "$XR/called"
    return 1
  }
  jq -s '[.[].items[]]' "$XR/out.json"
}
xr_no_deps() {
  xr "$PKG/provider.yaml" | jq -e 'map(.kind) == ["DeploymentRuntimeConfig", "Provider"] and .[1].metadata.name == "provider-aws-s3"
    and .[1].spec.package == "10.96.0.10:5000/stakater/provider-aws-s3:v2.10.0"' >/dev/null
}
expect_pass "xpkg-smoke render: a package with no dependencies gets only its own runtime config and Provider, as before" xr_no_deps
xr_mirror() {
  xr "$PKG/our-dep.yaml" | jq -e '[.[] | select(.kind == "ImageConfig")] | length == 1 and (.[0] | .apiVersion == "pkg.crossplane.io/v1beta1"
    and .metadata.name == "xpkg-smoke-mirror" and .spec.matchImages == [{ type: "Prefix", prefix: "ghcr.io/stakater/ubi/" }]
    and .spec.rewriteImage.prefix == "10.96.0.10:5000/stakater/ubi/")' >/dev/null
}
expect_pass "xpkg-smoke render: one ImageConfig rewrites ghcr.io/stakater/ubi/ to the test's registry" xr_mirror
# shellcheck disable=SC2016 # jq source, not shell
XR_DEP='(map(select(.kind == "Provider" and .metadata.name == "provider-family-aws")) | first) as $p
  | (map(select(.kind == "DeploymentRuntimeConfig" and .metadata.name == "xpkg-smoke-dep-provider-family-aws")) | first) as $d
  | ($d.spec.deploymentTemplate.spec.template) as $t
  | $p.spec.package == "ghcr.io/stakater/ubi/provider-family-aws:v2.10.0-1"
    and $p.spec.runtimeConfigRef.name == "xpkg-smoke-dep-provider-family-aws"
    and $p.metadata.labels["stakater.com/xpkg-smoke"] == "dependency" and $d.metadata.labels["stakater.com/xpkg-smoke"] == "dependency"
    and $t.metadata.labels["stakater.com/no-internet"] == "true"
    and $t.spec.securityContext == { runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" }, runAsUser: 1000650000, runAsGroup: 0, fsGroup: 0 }
    and $t.spec.containers[0].name == "package-runtime"
    and $t.spec.containers[0].securityContext == { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } }
    and $t.spec.containers[0].image == $image'
xr_dep() {
  xr "$PKG/our-dep.yaml" | jq -e --arg image "$x2_pin" "$XR_DEP" >/dev/null
}
expect_pass "xpkg-smoke render: the dependency is a Provider under its own name, restricted, no route to the internet, its pod on the pinned digest" xr_dep
xr_dep_kind() {
  xr "$PKG/our-dep.yaml" SMOKE_KIND_CLUSTER=c | jq -e --arg image "ghcr.io/stakater/ubi/provider-family-aws:v2.10.0-1" "$XR_DEP" >/dev/null
}
expect_pass "xpkg-smoke render: on kind the dependency's pod runs the pinned image as loaded onto the node" xr_dep_kind
xr_dep_first() {
  xr "$PKG/our-dep.yaml" | jq -e '(map(.metadata.name) | index("provider-family-aws")) < (map(.metadata.name) | index("provider-aws-s3"))' >/dev/null
}
expect_pass "xpkg-smoke render: the dependency comes before the package under test" xr_dep_first
# Crossplane's RBAC manager lets a member of a provider family use the
# family's kinds (its ProviderConfig) only when both packages are named in the
# same registry and org (roles.OrgDiffer, v2.5.0). Named by the registry's IP,
# the member was refused them, and never reconciled a resource (SA-10741). So
# with a dependency the package under test is named under ghcr.io/stakater/ubi/
# too, and reached through the same ImageConfig.
xr_same_org() {
  xr "$PKG/our-dep.yaml" | jq -e '(map(select(.kind == "Provider" and .metadata.name == "provider-aws-s3")) | first)
    .spec.package == "ghcr.io/stakater/ubi/provider-aws-s3:v2.10.0"' >/dev/null
}
expect_pass "xpkg-smoke render: with a dependency, the package under test is named in the dependency's registry and org (family RBAC)" xr_same_org
expect_fail "xpkg-smoke render: a dependency with no pin fails before anything is applied" "PROVIDER_NOTHING_HERE_IMAGE" xr "$PKG/dep-no-pin.yaml"

# -------------------------------------------------------- test-scope.sh
# Story P.2l, ADR-007 rev 8 rules 5 and 7: whether an image's test can collide
# with another on the OpenShift test cluster, derived from its files, and the
# locks it takes; image.yaml may be more careful (check-image rule 44).
scoped_fixture() { # <name> <sed on image.yaml> [<file under the image> <content>]
  local dir
  dir=$(mutate "scope-$1" image.yaml "$2")
  if [ -n "${3:-}" ]; then
    mkdir -p "$dir/$(dirname "$3")"
    printf '%s\n' "$4" >"$dir/$3"
  fi
  echo "$dir"
}
# shellcheck disable=SC2016 # a sed address: drop charts: to the end of image.yaml
NO_CHARTS='/^charts:/,$d'
scope_is() { # <want> <dir>
  local got
  got=$(scripts/test-scope.sh "$2") || return 1
  [ "$got" = "$1" ] || { echo "got $got, want $1"; return 1; }
}
expect_pass "test-scope: a test that deploys nothing outside its project is namespaced" \
  scope_is namespaced "$(scoped_fixture plain "$NO_CHARTS")"
expect_pass "test-scope: a test that deploys a chart is scoped" \
  scope_is scoped "$(scoped_fixture chart 's/^x-none$//')"
expect_pass "test-scope: a test that declares CRD groups is scoped" \
  scope_is scoped "$(scoped_fixture groups "$NO_CHARTS" smoke/crd-groups.txt 'example.com  # its CRDs')"
expect_pass "test-scope: a smoke fixture that is a ClusterRole makes it scoped" \
  scope_is scoped "$(scoped_fixture crole "$NO_CHARTS" smoke/rbac.yaml 'kind: ClusterRole')"
expect_pass "test-scope: a declared serial is kept" \
  scope_is serial "$(scoped_fixture serial 's/^test:$/test:\n  cluster: serial\n  clusterReason: it restarts a node/')"
expect_fail "test-scope: a declared namespaced for a test that installs CRDs is refused" "less careful" \
  scripts/test-scope.sh "$(scoped_fixture less 's/^test:$/test:\n  cluster: namespaced/' smoke/crd-groups.txt 'example.com')"
scope_locks() { # the real images: a subgroup shares the lock of the shortest declared group
  [ "$(scripts/test-scope.sh --locks images/provider-aws-ec2)" = "--shared --group upbound.io --group crossplane.io" ] &&
    [ "$(scripts/test-scope.sh --locks images/kubectl)" = "--shared" ]
}
expect_pass "test-scope: --locks gives --shared, and one --group per declared group reduced to the shortest any image declares" scope_locks
scope_no_locks() { [ -z "$(scripts/test-scope.sh --locks "$1")" ]; }
expect_pass "test-scope: --locks of a serial test is nothing: the whole cluster, alone" \
  scope_no_locks "$TMP/scope-serial/image-good"
expect_fail "check-image: rule 44 refuses an unknown test.cluster" "rule 44:.*namespaced, scoped or serial" \
  scripts/check-image.sh "$(scoped_fixture bogus 's/^test:$/test:\n  cluster: parallel/')"
expect_fail "check-image: rule 44 refuses serial without a reason" "rule 44:.*clusterReason" \
  scripts/check-image.sh "$(scoped_fixture noreason 's/^test:$/test:\n  cluster: serial/')"
expect_fail "check-image: rule 44 refuses a test.cluster less careful than the test" "rule 44:.*less careful" \
  scripts/check-image.sh "$TMP/scope-less/image-good"
expect_pass "check-image: rule 44 accepts serial with a reason" scripts/check-image.sh "$TMP/scope-serial/image-good"

# rule 45 (ADR-002 rev 29): a public image names the shipped product that
# pulls it without credentials, why, when and by whom the owner decided, and
# its licence is 'allowed' in docs/licences.yaml. A record without public fails.
public_fixture() { # <name> <staging yaml appended> [<sed on image.yaml>]
  local dir
  dir=$(mutate "public-$1" image.yaml "s/^consumers: \[\]/consumers: [multi-tenant-operator]/${3:+; $3}")
  printf '%b' "$2" >>"$dir/image.yaml"
  echo "$dir"
}
PUB_REC='staging:\n  visibility: public\n  public:\n    product: multi-tenant-operator\n    reason: its tenant enforcement pulls it with no registry credentials\n    decided: 2027-01-02\n    by: Rasheed Amir\n'
expect_pass "check-image: rule 45 accepts a public image with its record" \
  scripts/check-image.sh "$(public_fixture ok "$PUB_REC")"
expect_fail "check-image: rule 45 refuses public without a record" "rule 45:.*staging.public" \
  scripts/check-image.sh "$(public_fixture bare 'staging:\n  visibility: public\n')"
expect_fail "check-image: rule 45 refuses a record without who decided" "rule 45:.*by" \
  scripts/check-image.sh "$(public_fixture noby "${PUB_REC%    by: Rasheed Amir\\n}")"
expect_fail "check-image: rule 45 refuses a record without a date" "rule 45:.*decided" \
  scripts/check-image.sh "$(public_fixture nodate "${PUB_REC/2027-01-02/soon}")"
expect_fail "check-image: rule 45 refuses a product that is not a consumer" "rule 45:.*consumers" \
  scripts/check-image.sh "$(public_fixture notconsumer "${PUB_REC/product: multi-tenant-operator/product: stakater-cloud-orchestrator}")"
expect_fail "check-image: rule 45 refuses public with a licence not 'allowed'" "rule 45:.*MPL-2.0" \
  scripts/check-image.sh "$(public_fixture mpl "$PUB_REC" 's/license: Apache-2.0/license: MPL-2.0/')"
expect_fail "check-image: rule 45 refuses a record on an image that is not public" "rule 45:.*not public" \
  scripts/check-image.sh "$(public_fixture private "${PUB_REC/visibility: public/visibility: private}")"

# ---------------------------------------------------------- check-tool.sh
# A patched pipeline tool (ADR-003 decision 12): its base is pinned by digest,
# and every patch says where upstream has it and which issue drops it.
expect_pass "check-tool: tools/hermeto passes" scripts/check-tool.sh tools/hermeto

# mutate_tool <case-name> <file under tools/hermeto> <sed-expression>
mutate_tool() {
  local dir="$TMP/tool-$1/hermeto"
  mkdir -p "$TMP/tool-$1" && cp -R tools/hermeto "$dir"
  sed -i.bak -e "$3" "$dir/$2" && rm -f "$dir/$2.bak"
  echo "$dir"
}
while IFS='|' read -r name file expr pattern; do
  [ -z "$name" ] && continue
  expect_fail "check-tool: $name" "$pattern" scripts/check-tool.sh "$(mutate_tool "$name" "$file" "$expr")"
done <<'CASES'
base not pinned by digest|Containerfile|s#^FROM \([^@]*\)@sha256:.*#FROM \1#|FROM .* not pinned by digest
patch not offered upstream|patches/0001-cargo-inherited-workspace-version.patch|/^Forwarded:/d|Forwarded
patch marked not forwarded|patches/0001-cargo-inherited-workspace-version.patch|s#^Forwarded: .*#Forwarded: no#|Forwarded
patch without a tracking issue|patches/0001-cargo-inherited-workspace-version.patch|/^Bug-Stakater:/d|Bug-Stakater
CASES
dir=$(mutate_tool no-patches Containerfile 's/^/&/')
rm -rf "$dir/patches"
expect_fail "check-tool: a tool directory without patches" "no patches" scripts/check-tool.sh "$dir"
# An assembled tool (the build runner, story DX.5): no patches/, ARG
# TOOL_VERSION, and what it downloads is checked by checksum.
expect_pass "check-tool: tools/build-runner (assembled, no patches) passes" scripts/check-tool.sh tools/build-runner
mkdir -p "$TMP/tool-asm" && cp -R tools/build-runner "$TMP/tool-asm/" && sed -i.bak '/sha256sum -c/d' "$TMP/tool-asm/build-runner/Containerfile" && rm -f "$TMP/tool-asm/build-runner/Containerfile.bak"
expect_fail "check-tool: an assembled tool that downloads without a checksum" "checks no checksum" scripts/check-tool.sh "$TMP/tool-asm/build-runner"
mkdir -p "$TMP/tool-asm2" && cp -R tools/build-runner "$TMP/tool-asm2/" && sed -i.bak '/^ARG TOOL_VERSION=/d' "$TMP/tool-asm2/build-runner/Containerfile" && rm -f "$TMP/tool-asm2/build-runner/Containerfile.bak"
expect_fail "check-tool: a tool with neither patches nor TOOL_VERSION" "no patches" scripts/check-tool.sh "$TMP/tool-asm2/build-runner"
mkdir -p "$TMP/tool-asm3" && cp -R tools/build-runner "$TMP/tool-asm3/" && sed -i.bak 's#^FROM \(ghcr.io/actions/actions-runner:[^@]*\)@sha256:[a-f0-9]*#FROM \1#' "$TMP/tool-asm3/build-runner/Containerfile" && rm -f "$TMP/tool-asm3/build-runner/Containerfile.bak"
expect_fail "check-tool: an assembled tool's base not pinned by digest" "not pinned by digest" scripts/check-tool.sh "$TMP/tool-asm3/build-runner"

# ----------------------------------------------------------- new-image.sh
# Runs in a copy of the repo with a stub git, so it never touches the network.
make_sandbox
new_image() { (cd "$SANDBOX" && PATH="$SANDBOX/bin:$PATH" scripts/new-image.sh "$@"); }

expect_pass "new-image: scaffolds an annotated tag" new_image annotated example/annotated v1.0.0
expect_pass "new-image: annotated tag pins the dereferenced commit" \
  has images/annotated/image.yaml "commit: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
expect_pass "new-image: Containerfile carries the same commit" \
  has images/annotated/Containerfile "^ARG UPSTREAM_COMMIT=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
expect_pass "new-image: no template placeholder is left behind" \
  bash -c "! grep -rn '__[A-Z]*__' '$SANDBOX/images/annotated'"
expect_pass "new-image: the scaffolded Containerfile passes hadolint" \
  make -s lint-containerfiles CONTAINERFILES="${SANDBOX#"$ROOT"/}/images/annotated/Containerfile"
expect_pass "new-image: scaffolds a lightweight tag" new_image light example/light v2.0.0
expect_pass "new-image: lightweight tag pins the tag's own commit" \
  has images/light/image.yaml "commit: bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
expect_fail "new-image: refuses an existing directory" "exists" new_image annotated example/annotated v1.0.0
expect_fail "new-image: fails on an unknown tag" "not found" new_image ghost example/ghost v9.9.9
expect_fail "new-image: missing arguments fail" "" new_image only-a-name
expect_fail "new-image: refuses a name that is not a lowercase slug" "lowercase" new_image Bad_Name example/annotated v1.0.0
# A Rust upstream (story L.1): the rust template, with cargo prefetches,
# cargo-auditable as a pinned second source, and a shipped Cargo.lock.
expect_pass "new-image: scaffolds a Rust upstream from the rust template" new_image rusty example/annotated v1.0.0 rust
expect_pass "new-image: a Rust scaffold prefetches the main source with cargo" \
  has images/rusty/image.yaml '"type": "cargo", "path": "."'
expect_pass "new-image: a Rust scaffold builds with cargo-auditable" \
  has images/rusty/Containerfile "cargo auditable build"
expect_pass "new-image: the Rust scaffold's Containerfile passes hadolint" \
  make -s lint-containerfiles CONTAINERFILES="${SANDBOX#"$ROOT"/}/images/rusty/Containerfile"
expect_fail "new-image: refuses a language it has no template for" "no template" new_image cobol example/annotated v1.0.0 cobol
# A Python application (story Y.1, ADR-003 decision 19): the python
# template, build.python with its venv, the lockfile deviation for pip/, and
# the build stage's Python pinned by digest for pip-lock.sh and rule 40.
expect_pass "new-image: scaffolds a Python upstream from the python template" new_image pyapp example/annotated v1.0.0 python
expect_pass "new-image: a Python scaffold has build.python with its venv at /opt/<name>/venv" \
  has images/pyapp/image.yaml "venv: /opt/pyapp/venv"
expect_pass "new-image: a Python scaffold records pip/ as a kind: lockfile deviation" \
  has images/pyapp/image.yaml "files: \[pip/requirements.txt, pip/requirements-build.txt\]"
expect_pass "new-image: a Python scaffold pins the build stage's Python by digest" \
  has images/pyapp/Containerfile "^ARG PYTHON_TAG=.*@sha256:[a-f0-9]\{64\}$"
expect_pass "new-image: a Python scaffold installs from sdists only, with hashes, offline" \
  has images/pyapp/Containerfile "--no-index --require-hashes --no-binary :all:\|--require-hashes --no-binary :all:"
expect_pass "new-image: no placeholder is left in the Python scaffold" \
  bash -c "! grep -rn '__[A-Z]*__' '$SANDBOX/images/pyapp'"
expect_pass "new-image: the Python scaffold's Containerfile passes hadolint" \
  make -s lint-containerfiles CONTAINERFILES="${SANDBOX#"$ROOT"/}/images/pyapp/Containerfile"

# The scaffold is deliberately incomplete: the licence is TODO, the start-up
# test command is empty, the smoke test has no port and there are no tags.
# check-image must flag exactly those, and upstream's image.
# The Rust scaffold the same: it must already meet rule 25.
for scaffold in annotated rusty; do
  scaffold_out=$(cd "$SANDBOX" && scripts/check-image.sh "images/$scaffold" 2>&1)
  scaffold_rules=$(printf '%s\n' "$scaffold_out" | grep -Eo ': rule [0-9]+:' | sort -u | tr -d ':\n')
  if [ "$scaffold_rules" = " rule 11 rule 14 rule 15 rule 21 rule 22 rule 35 rule 36 rule 4" ]; then
    ok "new-image: scaffold ($scaffold) fails only rule 4 (licence), 11 (test command), 14 (smoke test), 15 (tags), 21 (functional test), 22 (version), 35 (upstream's image) and 36 (charts)"
  else
    ko "new-image: scaffold ($scaffold) fails only rules 4, 11, 14, 15, 21, 22, 35 and 36" "got: '$scaffold_rules'
$scaffold_out"
  fi
done

# ------------------------------------- admissions in parallel (DX.6 check 4)
# Two admissions made from the same commit merge into each other, in either
# order, with no conflict: each writes only its own images/<name>/ (the
# scaffold, a test-fixture pin in its test-pins.env) and, for an ask-first
# licence, its docs/licences/images/<name>.yaml (story DX.6 step 5,
# SA-10697). A throwaway repository holds the files admissions used to edit
# (README.md, tools.env, the licence pages and policy), so a scaffold that
# wrote one again would be seen. new-image.sh runs with the stub git of the
# sandbox above (only ls-remote); the merges run with the real git.
make_sandbox
ADM="$TMP/admissions"
mkdir -p "$ADM/scripts" "$ADM/images" "$ADM/docs/licences/images"
cp scripts/new-image.sh "$ADM/scripts/"
cp -R scripts/templates "$ADM/scripts/"
cp README.md tools.env "$ADM/"
cp docs/licences.yaml docs/licences.md docs/licences-tldr.md "$ADM/docs/"
touch "$ADM/images/.keep" "$ADM/docs/licences/images/.keep"
adm_git() { git -C "$ADM" -c user.email=test@example.com -c user.name=test "$@"; }
adm_git init -q -b main . && adm_git add -A && adm_git commit -q -m base
# adm_scaffold <name>: new-image.sh on a clean tree; every path it changed or
# added must be under images/<name>/ or docs/licences/images/.
adm_scaffold() {
  local name=$1 stray
  (cd "$ADM" && PATH="$SANDBOX/bin:$PATH" scripts/new-image.sh "$name" "example/$name" v1.0.0) >/dev/null || return 1
  stray=$(adm_git status --porcelain --untracked-files=all |
    cut -c4- | grep -Ev "^(images/$name/|docs/licences/images/)" || true)
  [ -z "$stray" ] || { echo "new-image.sh changed files outside images/$name/ and docs/licences/images/: $(printf '%s\n' "$stray" | tr '\n' ' ')"; return 1; }
}
# adm_pin <name> <VAR>: a test-fixture pin, the way /add-image says (its own
# test-pins.env, the format of tools.env).
adm_pin() {
  printf '# renovate: datasource=docker depName=example.com/%s\n%s=example.com/%s:1.0@sha256:%064d\n' \
    "$1" "$2" "$1" 0 >"$ADM/images/$1/test-pins.env"
}
# adm_signoff <name>: an ask-first sign-off, from scripts/templates/licence.yaml.
adm_signoff() {
  sed -e 's/license: TODO/license: MPL-2.0/' -e 's/by: TODO (owner)/by: Owner (owner)/' \
    -e 's/date: TODO /date: 2026-12-25 /' -e 's/version: TODO/version: v1.0.0/' \
    -e 's/ticket: TODO/ticket: SA-0000/' scripts/templates/licence.yaml >"$ADM/docs/licences/images/$1.yaml"
}
# adm_branch <branch> <name> <VAR> [signoff]: one admission on its own branch
# from main, committed.
adm_branch() {
  adm_git checkout -q -b "$1" main &&
    adm_scaffold "$2" && adm_pin "$2" "$3" &&
    { [ -z "${4:-}" ] || adm_signoff "$2"; } &&
    adm_git add -A && adm_git commit -q -m "admit $2"
}
# adm_merges <a> <b>: <b> merges into <a>, and <a> into <b>, each with git
# merge exit status 0, from throwaway branches (the two stay as they were).
adm_merges() {
  local into from
  for into in "$1" "$2"; do
    from=$1; [ "$into" = "$1" ] && from=$2
    adm_git checkout -q -B "try-$into" "$into" || return 1
    adm_git merge -q --no-edit "$from" || { echo "merging $from into $into conflicted"; adm_git merge --abort; return 1; }
  done
}
expect_pass "admissions: new-image.sh writes only images/<name>/ (first admission)" adm_branch adm-a alpha ALPHA_FIXTURE_IMAGE
expect_pass "admissions: a second admission from the same commit, with an ask-first sign-off" adm_branch adm-b bravo BRAVO_FIXTURE_IMAGE signoff
expect_pass "admissions: the two merge into each other in both orders with no conflict" adm_merges adm-a adm-b
expect_pass "admissions: the merge holds both images, both pins and the sign-off" \
  bash -c "cd '$ADM' && git checkout -q try-adm-a && [ -f images/alpha/image.yaml ] && [ -f images/bravo/image.yaml ] &&
    grep -q ALPHA_FIXTURE_IMAGE images/alpha/test-pins.env && grep -q BRAVO_FIXTURE_IMAGE images/bravo/test-pins.env &&
    grep -q 'license: MPL-2.0' docs/licences/images/bravo.yaml"
# The controls: the check sees a conflict and a stray file. Two admissions
# that each add a pin at the end of tools.env (as before DX.6) conflict, and
# a scaffold that adds a README row is refused.
adm_shared_pin() {
  adm_git checkout -q -b "$1" main && printf '%s=example.com/x:1.0@sha256:%064d\n' "$2" 0 >>"$ADM/tools.env" &&
    adm_git commit -q -am "pin $2 in tools.env"
}
expect_pass "admissions (control): a pin in tools.env on one branch" adm_shared_pin adm-c CHARLIE_FIXTURE_IMAGE
expect_pass "admissions (control): a pin in tools.env on another" adm_shared_pin adm-d DELTA_FIXTURE_IMAGE
expect_fail "admissions (control): two admissions that both pin in tools.env conflict" "conflicted" adm_merges adm-c adm-d
adm_git checkout -q -f main
cat >>"$ADM/scripts/new-image.sh" <<'STRAY'
echo "| $1 |" >>README.md
STRAY
adm_git commit -q -am "a scaffold that writes the README"
expect_fail "admissions (control): a scaffold that edits README.md is refused, naming it" "outside images/echo/.*README.md" \
  adm_scaffold echo
adm_git checkout -q -f main && adm_git clean -qfd

# -------------------------------------------------------- fetch-source.sh
# A throwaway local repository plays the upstream, so no network is needed.
UP="$TMP/upstream"
mkdir -p "$UP"
(
  cd "$UP" || exit 1
  git init -q -b main .
  git config user.email test@example.com
  git config user.name test
  git config uploadpack.allowAnySHA1InWant true
  printf 'module example.com/up\n\ngo 1.27\n' >go.mod
  printf 'package main\n\nfunc main() {}\n' >main.go
  git add . && git commit -q -m one
  git tag -a v1.0.0 -m v1.0.0
  printf '// two\n' >>main.go
  git commit -q -am two
  git tag v1.1.0
) >/dev/null 2>&1
SHA1=$(git -C "$UP" rev-parse 'v1.0.0^{commit}')
SHA2=$(git -C "$UP" rev-parse 'v1.1.0^{commit}')

# fs_image <case> <version> <commit>: an image dir whose upstream is $UP
fs_image() {
  local dir="$TMP/fs/$1/img"
  mkdir -p "$dir"
  cat >"$dir/image.yaml" <<YAML
kind: container
name: img
upstream:
  repo: file://$UP
  version: $2
  commit: $3
YAML
  echo "$dir"
}
src_has() { grep -q -- "$2" "$1"; }

d=$(fs_image ok-annotated v1.0.0 "$SHA1")
expect_pass "fetch-source: annotated tag at the pinned commit" scripts/fetch-source.sh "$d" "$TMP/fs/ok-annotated/src"
expect_pass "fetch-source: checked-out tree is the pinned commit, not the branch tip" \
  bash -c "! grep -q two '$TMP/fs/ok-annotated/src/main.go'"
# Hermeto refuses a source directory that is not a git repository, so .git
# stays until prefetch.sh has run.
expect_pass "fetch-source: .git is kept for the prefetch" \
  bash -c "[ -d '$TMP/fs/ok-annotated/src/.git' ]"
d=$(fs_image ok-light v1.1.0 "$SHA2")
expect_pass "fetch-source: lightweight tag at the pinned commit" scripts/fetch-source.sh "$d" "$TMP/fs/ok-light/src"
d=$(fs_image moved v1.0.0 "$SHA2")
expect_fail "fetch-source: tag pointing at another commit fails" "tag v1.0.0 .* not .*$SHA2" \
  scripts/fetch-source.sh "$d" "$TMP/fs/moved/src"
d=$(fs_image no-tag v9.9.9 "$SHA1")
expect_fail "fetch-source: unknown tag fails" "tag v9.9.9 not found" scripts/fetch-source.sh "$d" "$TMP/fs/no-tag/src"
# upstream.tag (story D.2): a tag that is not the version (PostgreSQL's
# REL_18_7 for 18.7) is checked instead of the version.
d=$(fs_image tag-differs 1.0 "$SHA1") && printf '  tag: v1.0.0\n' >>"$d/image.yaml"
expect_pass "fetch-source: upstream.tag, when set, is the tag that must point at the pinned commit" \
  scripts/fetch-source.sh "$d" "$TMP/fs/tag-differs/src"
d=$(fs_image tag-differs-moved 1.1 "$SHA2") && printf '  tag: v1.0.0\n' >>"$d/image.yaml"
expect_fail "fetch-source: upstream.tag pointing at another commit fails" "tag v1.0.0 .* not .*$SHA2" \
  scripts/fetch-source.sh "$d" "$TMP/fs/tag-differs-moved/src"
d=$(fs_image no-commit v1.0.0 ffffffffffffffffffffffffffffffffffffffff)
expect_fail "fetch-source: unknown commit fails" "" scripts/fetch-source.sh "$d" "$TMP/fs/no-commit/src"
d=$(fs_image exists v1.0.0 "$SHA1")
mkdir -p "$TMP/fs/exists/src" && touch "$TMP/fs/exists/src/x"
expect_fail "fetch-source: refuses a non-empty output directory" "not empty" scripts/fetch-source.sh "$d" "$TMP/fs/exists/src"

# A source server that does not answer is asked again (SA-10395). A stand-in
# git on the PATH fails the first SHIM_FAILS calls of SHIM_VERB (ls-remote or
# fetch) with SHIM_ERR, then hands over to the real git; SHIM_COUNT counts the calls.
SHIM="$TMP/fs/git-shim"
mkdir -p "$SHIM"
cat >"$SHIM/git" <<'SH'
#!/usr/bin/env bash
for a in "$@"; do
  if [ "$a" = "$SHIM_VERB" ]; then
    n=$(cat "$SHIM_COUNT" 2>/dev/null || echo 0)
    echo $((n + 1)) >"$SHIM_COUNT"
    if [ "$n" -lt "$SHIM_FAILS" ]; then
      echo "$SHIM_ERR" >&2
      exit 128
    fi
    break
  fi
done
exec "$REAL_GIT" "$@"
SH
chmod +x "$SHIM/git"
# fs_flaky <case> <verb> <fails> <error>: fetch-source with that stand-in
fs_flaky() {
  local d
  d=$(fs_image "$1" v1.0.0 "$SHA1")
  env PATH="$SHIM:$PATH" REAL_GIT="$(command -v git)" SHIM_VERB="$2" SHIM_FAILS="$3" SHIM_ERR="$4" \
    SHIM_COUNT="$TMP/fs/$1/count" FETCH_RETRY_SECONDS=0 scripts/fetch-source.sh "$d" "$TMP/fs/$1/src"
}
E500="fatal: unable to access 'https://git.example.org/x.git/': The requested URL returned error: 500"
ETIMEOUT="fatal: unable to access 'https://git.example.org/x.git/': Failed to connect to git.example.org port 443 after 135000 ms: Connection timed out"
expect_pass "fetch-source: a tag listing that got HTTP 500 twice is retried, and passes" \
  fs_flaky retry-ls ls-remote 2 "$E500"
expect_pass "fetch-source: and the retried fetch checked out the pinned commit" \
  bash -c "[ \"\$(git -C '$TMP/fs/retry-ls/src' rev-parse HEAD)\" = '$SHA1' ]"
expect_pass "fetch-source: a commit fetch that timed out is retried, and passes" \
  fs_flaky retry-fetch fetch 1 "$ETIMEOUT"
expect_fail "fetch-source: a server that never answers fails after the last attempt, and says so" \
  "after 4 attempts.*re-run" fs_flaky retry-never ls-remote 99 "$E500"
expect_pass "fetch-source: it asked exactly 4 times" bash -c "[ \"\$(cat '$TMP/fs/retry-never/count')\" = 4 ]"
expect_fail "fetch-source: an error that is not the network's is not retried" \
  "not retried" fs_flaky retry-notfound ls-remote 99 "remote: Repository not found."
expect_pass "fetch-source: it asked once" bash -c "[ \"\$(cat '$TMP/fs/retry-notfound/count')\" = 1 ]"
# Every call to an upstream server goes through the retry: no bare git ls-remote or fetch is left.
no_bare_network_git() { ! grep -vE '^[[:space:]]*#' scripts/fetch-source.sh | grep -nE '(^|[^_])git( -C [^ ]+)? (ls-remote|fetch)'; }
expect_pass "fetch-source: no git ls-remote or fetch outside net_git" no_bare_network_git

# make_patch <file> <line to append>: a patch against the v1.0.0 tree
make_patch() {
  local w="$TMP/fs/patchwork"
  rm -rf "$w" && git clone -q "$UP" "$w" 2>/dev/null && git -C "$w" checkout -q "$SHA1" 2>/dev/null
  printf '%s\n' "$2" >>"$w/$1"
  git -C "$w" diff
}
d=$(fs_image patch-dep v1.0.0 "$SHA1")
mkdir -p "$d/patches" && make_patch go.mod 'require example.com/dep v1.2.3' >"$d/patches/0001-bump-dep.patch"
expect_pass "fetch-source: a dependency-only patch applies" scripts/fetch-source.sh "$d" "$TMP/fs/patch-dep/src"
expect_pass "fetch-source: the patch changed go.mod" src_has "$TMP/fs/patch-dep/src/go.mod" "example.com/dep v1.2.3"
d=$(fs_image patch-code v1.0.0 "$SHA1")
mkdir -p "$d/patches" && make_patch main.go '// patched' >"$d/patches/0001-code.patch"
expect_fail "fetch-source: a patch touching source code fails" "main.go.*ADR-003" \
  scripts/fetch-source.sh "$d" "$TMP/fs/patch-code/src"
d=$(fs_image patch-stale v1.0.0 "$SHA1")
mkdir -p "$d/patches" && make_patch go.mod 'x' | sed 's/go 1.27/go 9.99/' >"$d/patches/0001-stale.patch"
expect_fail "fetch-source: a patch that does not apply fails" "" scripts/fetch-source.sh "$d" "$TMP/fs/patch-stale/src"
# A Maven lockfile of our own (story L.3): maven-lockfile writes lockfile.json
# per module, and the patch adds it as a new file.
d=$(fs_image patch-maven-lock v1.0.0 "$SHA1")
mkdir -p "$d/patches" && make_patch lockfile.json '{}' >/dev/null &&
  git -C "$TMP/fs/patchwork" add -N lockfile.json && git -C "$TMP/fs/patchwork" diff >"$d/patches/0001-maven-lock.patch"
expect_pass "fetch-source: a patch adding a Maven lockfile.json applies" scripts/fetch-source.sh "$d" "$TMP/fs/patch-maven-lock/src"

# A kind: script deviation (story B.1, SA-10810, ADR-003 rev 18 §6): a patch
# to an upstream file that is not compiled applies only when the deviation
# names exactly the files the patch touches, each an existing script.
UPS="$TMP/upstream-script"
mkdir -p "$UPS"
(
  cd "$UPS" || exit 1
  git init -q -b main .
  git config user.email test@example.com
  git config user.name test
  git config uploadpack.allowAnySHA1InWant true
  mkdir -p kubernetes
  printf "#!/bin/sh\ns3cmd put file s3://bucket/\n" >kubernetes/run.sh
  printf '#!/bin/sh\necho other\n' >kubernetes/other.sh
  printf 'package main\n\nfunc main() {}\n' >main.go
  git add . && git commit -q -m one
  git tag v1.0.0
) >/dev/null 2>&1
SHAS=$(git -C "$UPS" rev-parse 'v1.0.0^{commit}')
# fs_script <case> <files named, as a YAML list> <patch: files to change, or +new>
fs_script() {
  local dir="$TMP/fs/$1/img" w="$TMP/fs/$1/work" f
  mkdir -p "$dir/patches"
  rm -rf "$w" && git clone -q "$UPS" "$w" 2>/dev/null
  for f in $3; do
    case "$f" in
      +*) printf 'new\n' >"$w/${f#+}" && git -C "$w" add -N "${f#+}" ;;
      *) printf '# patched\n' >>"$w/$f" ;;
    esac
  done
  { printf '%s\n' 'Description: upload with rclone' 'Author: Example Person <person@example.com>' 'Forwarded: no' 'Bug-Stakater: SA-10810' ''
    git -C "$w" diff; } >"$dir/patches/0001-script.patch"
  cat >"$dir/image.yaml" <<YAML
kind: container
name: img
upstream:
  repo: file://$UPS
  version: v1.0.0
  commit: $SHAS
deviations:
  - patch: patches/0001-script.patch
    kind: ${KIND:-script}
    reason: test
    files: $2
YAML
  echo "$dir"
}
d=$(KIND=lockfile fs_script script-undeclared '[kubernetes/run.sh]' kubernetes/run.sh)
expect_fail "fetch-source: a patch to a script without a kind: script deviation fails" "kubernetes/run.sh.*ADR-003" \
  scripts/fetch-source.sh "$d" "$TMP/fs/script-undeclared/src"
d=$(fs_script script-declared '[kubernetes/run.sh]' kubernetes/run.sh)
expect_pass "fetch-source: a patch to the script its kind: script deviation names applies" \
  scripts/fetch-source.sh "$d" "$TMP/fs/script-declared/src"
expect_pass "fetch-source: the script patch changed the script" src_has "$TMP/fs/script-declared/src/kubernetes/run.sh" "# patched"
d=$(fs_script script-go '[main.go]' main.go)
expect_fail "fetch-source: a kind: script patch touching a .go file fails" "main.go.*compiled" \
  scripts/fetch-source.sh "$d" "$TMP/fs/script-go/src"
d=$(fs_script script-unnamed '[kubernetes/run.sh]' 'kubernetes/run.sh kubernetes/other.sh')
expect_fail "fetch-source: a kind: script patch touching a file the deviation does not name fails" "kubernetes/other.sh" \
  scripts/fetch-source.sh "$d" "$TMP/fs/script-unnamed/src"
d=$(fs_script script-unused '[kubernetes/run.sh, kubernetes/other.sh]' kubernetes/run.sh)
expect_fail "fetch-source: a kind: script deviation naming a file its patch does not touch fails" "kubernetes/other.sh" \
  scripts/fetch-source.sh "$d" "$TMP/fs/script-unused/src"
d=$(fs_script script-new '[kubernetes/new.sh]' +kubernetes/new.sh)
expect_fail "fetch-source: a kind: script patch that adds a file fails" "new.sh.*(adds|exist)" \
  scripts/fetch-source.sh "$d" "$TMP/fs/script-new/src"
d=$(fs_script script-dep '[go.mod]' +go.mod)
expect_fail "fetch-source: a kind: script patch may not touch a dependency manifest" "go.mod" \
  scripts/fetch-source.sh "$d" "$TMP/fs/script-dep/src"

# pom.xml (ADR-003 decision 18, story L.3): version-only changes (SA-10100),
# or an alignment to Red Hat's builds that scripts/maven-align.sh writes from
# Red Hat's published POM. A file:// directory plays Red Hat's repository.
UPM="$TMP/upstream-maven"
RHM="$TMP/rh-maven"
mkdir -p "$UPM" "$RHM/org/example/example-parent/1.0.redhat-00001"
# shellcheck disable=SC2016 # ${quarkus.version} is Maven's, written as is
pom_fixture() { # <version> <quarkus.version> <foo.version> <build name> <bom groupId> [added dependency block]
  printf '<project>\n    <groupId>org.example</groupId>\n    <artifactId>example-parent</artifactId>\n    <version>%s</version>\n    <properties>\n        <quarkus.version>%s</quarkus.version>\n        <foo.version>%s</foo.version>\n        <build.name>%s</build.name>\n    </properties>\n    <dependencyManagement>\n        <dependencies>\n%s            <dependency>\n                <groupId>%s</groupId>\n                <artifactId>quarkus-bom</artifactId>\n                <version>${quarkus.version}</version>\n                <type>pom</type>\n                <scope>import</scope>\n            </dependency>\n        </dependencies>\n    </dependencyManagement>\n</project>\n' \
    "$1" "$2" "$3" "$4" "${6:-}" "$5"
}
(
  cd "$UPM" || exit 1
  git init -q -b main . && git config user.email test@example.com && git config user.name test
  git config uploadpack.allowAnySHA1InWant true
  pom_fixture 1.0 3.0.0 1.0 Example io.quarkus.platform >pom.xml
  git add . && git commit -q -m one && git tag m1.0.0
) >/dev/null 2>&1
SHAM=$(git -C "$UPM" rev-parse 'm1.0.0^{commit}')
pom_fixture 1.0.redhat-00001 3.0.0.SP1-redhat-00001 1.0.redhat-00002 'Red Hat build' com.redhat.quarkus.platform \
  $'            <dependency>\n                <groupId>io.netty</groupId>\n                <artifactId>netty-all</artifactId>\n                <version>4.1.0.redhat-00001</version>\n                <type>jar</type>\n            </dependency>\n' \
  >"$RHM/org/example/example-parent/1.0.redhat-00001/example-parent-1.0.redhat-00001.pom"
pom_image() { # <case> <deviation lines>: an image dir whose upstream is $UPM
  local dir="$TMP/fs/$1/img"
  mkdir -p "$dir/patches"
  printf 'kind: container\nname: img\nupstream:\n  repo: file://%s\n  version: m1.0.0\n  commit: %s\ndeviations:\n%s' "$UPM" "$SHAM" "$2" >"$dir/image.yaml"
  echo "$dir"
}
ALIGN_DEV='  - patch: patches/0001-align.patch
    kind: alignment
    alignedTo: org.example:example-parent:1.0.redhat-00001
    reason: aligned to Red Hat builds
'
d=$(pom_image pom-align "$ALIGN_DEV")
expect_pass "maven-align: writes the alignment from Red Hat's POM, and it passes fetch-source" env RH_MAVEN_REPO="file://$RHM" scripts/maven-align.sh "$d"
ALIGNED="$d/patches/0001-align.patch"
aligned_has() { grep -qxF -- "$1" "$ALIGNED"; }
expect_pass "maven-align: takes a Red Hat *.version property" aligned_has '+        <foo.version>1.0.redhat-00002</foo.version>'
expect_pass "maven-align: takes Red Hat's quarkus.version" aligned_has '+        <quarkus.version>3.0.0.SP1-redhat-00001</quarkus.version>'
expect_pass "maven-align: moves the Quarkus BOM to Red Hat's groupId" aligned_has '+                <groupId>com.redhat.quarkus.platform</groupId>'
expect_pass "maven-align: adds the managed dependency Red Hat added" aligned_has '+                <artifactId>netty-all</artifactId>'
expect_fail "maven-align: leaves the project's own version alone" "" aligned_has '+    <version>1.0.redhat-00001</version>'
expect_fail "maven-align: leaves Red Hat's names alone" "" grep -qF 'Red Hat build' "$ALIGNED"
# The same patch under a kind that is not alignment, edited, or wider.
d=$(pom_image pom-align-cve '  - patch: patches/0001-align.patch
    reason: x
    fixes: [CVE-0000-00001]
')
cp "$ALIGNED" "$d/patches/"
expect_fail "fetch-source: a Quarkus BOM move outside a kind: alignment deviation fails" "only a kind: alignment" scripts/fetch-source.sh "$d" "$TMP/fs/pom-align-cve/src"
d=$(pom_image pom-align-extra "$ALIGN_DEV")
sed 's/netty-all/netty-other/' "$ALIGNED" >"$d/patches/0001-align.patch"
expect_fail "fetch-source: an added managed dependency Red Hat's POM does not have fails" "io.netty:netty-other:4.1.0.redhat-00001" env RH_MAVEN_REPO="file://$RHM" scripts/fetch-source.sh "$d" "$TMP/fs/pom-align-extra/src"
d=$(pom_image pom-align-qv "$ALIGN_DEV")
sed 's/3.0.0.SP1-redhat-00001/3.0.0.SP9-redhat-00009/' "$ALIGNED" >"$d/patches/0001-align.patch"
expect_fail "fetch-source: a Quarkus BOM move with a quarkus.version that is not Red Hat's fails" "quarkus.version" env RH_MAVEN_REPO="file://$RHM" scripts/fetch-source.sh "$d" "$TMP/fs/pom-align-qv/src"
d=$(pom_image pom-align-group "$ALIGN_DEV")
sed 's/com.redhat.quarkus.platform/com.example.platform/' "$ALIGNED" >"$d/patches/0001-align.patch"
expect_fail "fetch-source: moving the Quarkus BOM to any other groupId fails" "com.example.platform:quarkus-bom" env RH_MAVEN_REPO="file://$RHM" scripts/fetch-source.sh "$d" "$TMP/fs/pom-align-group/src"
pom_patch() { # <case> <awk program on pom.xml>: a patch of upstream's pom.xml
  local w="$TMP/fs/pomwork-$1"
  rm -rf "$w" && git clone -q "$UPM" "$w" 2>/dev/null && git -C "$w" checkout -q "$SHAM" 2>/dev/null
  awk "$2" "$w/pom.xml" >"$w/pom.new" && mv "$w/pom.new" "$w/pom.xml"
  git -C "$w" diff
}
d=$(pom_image pom-version '  - patch: patches/0001-bump.patch
    reason: x
    fixes: [CVE-0000-00001]
')
pom_patch version '{ sub(/<foo.version>1.0</, "<foo.version>1.1<") } 1' >"$d/patches/0001-bump.patch"
expect_pass "fetch-source: a version-only pom.xml patch applies (SA-10100)" scripts/fetch-source.sh "$d" "$TMP/fs/pom-version/src"
d=$(pom_image pom-name '  - patch: patches/0001-name.patch
    reason: x
    fixes: [CVE-0000-00001]
')
pom_patch name '{ sub(/<build.name>Example</, "<build.name>Other<") } 1' >"$d/patches/0001-name.patch"
expect_fail "fetch-source: a pom.xml patch changing a property that is not a version fails" "not a version-only change" scripts/fetch-source.sh "$d" "$TMP/fs/pom-name/src"
d=$(pom_image pom-module '  - patch: patches/0001-module.patch
    reason: x
    fixes: [CVE-0000-00001]
')
pom_patch module '1; /<\/properties>/ { print "    <modules><module>evil</module></modules>" }' >"$d/patches/0001-module.patch"
expect_fail "fetch-source: a pom.xml patch adding anything but a managed dependency fails" "not a managed dependency" scripts/fetch-source.sh "$d" "$TMP/fs/pom-module/src"

# build.dropVendor (ADR-003 §7): an upstream that commits vendor/ has it
# removed before the prefetch. v1.2.0 of the throwaway upstream vendors.
(
  cd "$UP" || exit 1
  mkdir -p vendor/example.com/dep
  printf '# example.com/dep v1.0.0\n' >vendor/modules.txt
  printf 'package dep\n' >vendor/example.com/dep/dep.go
  git add . && git commit -q -m vendored
  git tag v1.2.0
) >/dev/null 2>&1
SHA3=$(git -C "$UP" rev-parse 'v1.2.0^{commit}')
d=$(fs_image vendor-kept v1.2.0 "$SHA3")
expect_pass "fetch-source: vendor/ is kept when the image does not ask to drop it" \
  bash -c "scripts/fetch-source.sh '$d' '$TMP/fs/vendor-kept/src' && [ -f '$TMP/fs/vendor-kept/src/vendor/modules.txt' ]"
d=$(fs_image vendor-dropped v1.2.0 "$SHA3") && printf 'build:\n  dropVendor: true\n' >>"$d/image.yaml"
expect_pass "fetch-source: build.dropVendor removes upstream's vendor/" \
  bash -c "scripts/fetch-source.sh '$d' '$TMP/fs/vendor-dropped/src' && [ ! -e '$TMP/fs/vendor-dropped/src/vendor' ]"
expect_pass "fetch-source: and leaves the rest of the source alone" \
  bash -c "[ -f '$TMP/fs/vendor-dropped/src/go.mod' ] && [ -f '$TMP/fs/vendor-dropped/src/main.go' ]"
d=$(fs_image vendor-nothing v1.0.0 "$SHA1") && printf 'build:\n  dropVendor: true\n' >>"$d/image.yaml"
expect_fail "fetch-source: build.dropVendor with no vendor/ to drop fails" "vendor" \
  scripts/fetch-source.sh "$d" "$TMP/fs/vendor-nothing/src"

# An upstream with no release (ADR-002 rev 16): upstream.version is a Go
# pseudo-version, v0.0.0-<commit time, UTC>-<first 12 of the commit>. There is
# no tag to check, so the commit is checked the way the go command checks a
# pseudo-version: the time must be the commit's, and the commit must be on
# upstream's default branch (not a pull request's or a fork's commit).
(
  cd "$UP" || exit 1
  git checkout -q -b side
  printf '// side\n' >>main.go
  git commit -q -am side
  git checkout -q main
) >/dev/null 2>&1
SIDE=$(git -C "$UP" rev-parse side)
pseudo() { printf 'v0.0.0-%s-%s' "$(TZ=UTC git -C "$UP" log -1 --date=format-local:%Y%m%d%H%M%S --format=%cd "$1")" "$(printf '%s' "$1" | cut -c1-12)"; }
d=$(fs_image pseudo-ok "$(pseudo "$SHA2")" "$SHA2")
expect_pass "fetch-source: an untagged upstream is fetched at its commit, from its pseudo-version" \
  bash -c "scripts/fetch-source.sh '$d' '$TMP/fs/pseudo-ok/src' && grep -q two '$TMP/fs/pseudo-ok/src/main.go' && [ \"\$(git -C '$TMP/fs/pseudo-ok/src' rev-parse HEAD)\" = '$SHA2' ]"
d=$(fs_image pseudo-time "v0.0.0-20000101000000-$(printf '%s' "$SHA2" | cut -c1-12)" "$SHA2")
expect_fail "fetch-source: a pseudo-version whose time is not the commit's fails" "timestamp" \
  scripts/fetch-source.sh "$d" "$TMP/fs/pseudo-time/src"
d=$(fs_image pseudo-other "$(pseudo "$SHA1")" "$SHA2")
expect_fail "fetch-source: a pseudo-version that names another commit fails" "names commit" \
  scripts/fetch-source.sh "$d" "$TMP/fs/pseudo-other/src"
# Upstream's own build version: v<major>.<minor>.<commits since the root>-g<short
# commit>, the formula of upstream's Makefile; the count and hash are checked.
buildv() { printf 'v0.1.%s-g%s' "$(( $(git -C "$UP" rev-list --count "$1") - 1 ))" "$(printf '%s' "$1" | cut -c1-7)"; }
d=$(fs_image buildv-ok "$(buildv "$SHA2")" "$SHA2")
expect_pass "fetch-source: an untagged upstream is fetched from its own build version" \
  bash -c "scripts/fetch-source.sh '$d' '$TMP/fs/buildv-ok/src' && [ \"\$(git -C '$TMP/fs/buildv-ok/src' rev-parse HEAD)\" = '$SHA2' ]"
d=$(fs_image buildv-count "v0.1.999-g$(printf '%s' "$SHA2" | cut -c1-7)" "$SHA2")
expect_fail "fetch-source: a build version with the wrong commit count fails" "commit count" \
  scripts/fetch-source.sh "$d" "$TMP/fs/buildv-count/src"
d=$(fs_image buildv-other "$(buildv "$SHA1")" "$SHA2")
expect_fail "fetch-source: a build version that names another commit fails" "names commit" \
  scripts/fetch-source.sh "$d" "$TMP/fs/buildv-other/src"
# The version of what upstream packages, from its chart at the pinned commit
# (upstream.versionFrom, ADR-002 rev 20): v<appVersion>-g<short commit>.
(
  cd "$UP" || exit 1
  git checkout -q -b chart main
  mkdir -p charts/x && printf 'apiVersion: v1\nappVersion: 6.5\nversion: 1.8.0\n' >charts/x/Chart.yaml
  git add . && git commit -q -m chart
  git checkout -q main && git merge -q --ff-only chart
) >/dev/null 2>&1
CHART=$(git -C "$UP" rev-parse main)
chart_image() { # <case> <version> <versionFrom>
  local d
  d=$(fs_image "$1" "$2" "$CHART")
  awk -v v="$3" '{ print } /^  commit: / && !d { print "  versionFrom: " v; d = 1 }' "$d/image.yaml" >"$d/i" && mv "$d/i" "$d/image.yaml"
  echo "$d"
}
short=$(printf '%s' "$CHART" | cut -c1-7)
d=$(chart_image chart-ok "v6.5-g$short" charts/x/Chart.yaml)
expect_pass "fetch-source: an untagged upstream is fetched when its chart's appVersion is the version" \
  bash -c "scripts/fetch-source.sh '$d' '$TMP/fs/chart-ok/src' && [ \"\$(git -C '$TMP/fs/chart-ok/src' rev-parse HEAD)\" = '$CHART' ]"
d=$(chart_image chart-wrong "v6.6-g$short" charts/x/Chart.yaml)
expect_fail "fetch-source: a version that is not the chart's appVersion fails" "appVersion.*6\.5" \
  scripts/fetch-source.sh "$d" "$TMP/fs/chart-wrong/src"
d=$(chart_image chart-other v6.5-gfffffff charts/x/Chart.yaml)
expect_fail "fetch-source: a version from a chart that names another commit fails" "names commit" \
  scripts/fetch-source.sh "$d" "$TMP/fs/chart-other/src"
d=$(chart_image chart-missing "v6.5-g$short" charts/y/Chart.yaml)
expect_fail "fetch-source: a versionFrom file the source does not have fails" "charts/y/Chart.yaml" \
  scripts/fetch-source.sh "$d" "$TMP/fs/chart-missing/src"
d=$(fs_image pseudo-side "$(pseudo "$SIDE")" "$SIDE")
expect_fail "fetch-source: a pseudo-version of a commit that is not on the default branch fails" "default branch" \
  scripts/fetch-source.sh "$d" "$TMP/fs/pseudo-side/src"

# A snapshot of an upstream that does not release (ADR-002 rev 25, story R.2):
# v<base>_git<YYYYMMDD>.<first 7 of the commit>, or, for a later pin from the
# same UTC day, v<base>_git<YYYYMMDD>_<n>.<hash>. <base> is the newest release
# tag that is an ancestor of the commit (0.0.0 when none is), the date is the
# commit's committer date in UTC, and n is the number of that day's commits
# among the commit's ancestors (itself included). Each part is checked.
# $UP: v1.0.0 (SHA1), v1.1.0 (SHA2), v1.2.0 (SHA3), then the chart commit on
# main ($CHART), and a tag v9.0.0 on the side branch, not an ancestor of $CHART.
git -C "$UP" tag v9.0.0 "$SIDE"
cday=$(TZ=UTC git -C "$UP" log -1 --date=format-local:%Y%m%d --format=%cd "$CHART")
d=$(fs_image snap-ok "v1.2.0_git$cday.$short" "$CHART")
expect_pass "fetch-source: an untagged upstream is fetched from its snapshot name, v<newest ancestor release>_git<UTC date>.<hash>" \
  bash -c "scripts/fetch-source.sh '$d' '$TMP/fs/snap-ok/src' && [ \"\$(git -C '$TMP/fs/snap-ok/src' rev-parse HEAD)\" = '$CHART' ]"
expect_pass "fetch-source: the tags fetched to find the base are not left in the source (the prefetch sees what it saw before)" \
  bash -c "[ -z \"\$(git -C '$TMP/fs/snap-ok/src' tag)\" ]"
d=$(fs_image snap-date "v1.2.0_git20000101.$short" "$CHART")
expect_fail "fetch-source: a snapshot whose date is not the commit's UTC date fails" "date 20000101 .*$cday" \
  scripts/fetch-source.sh "$d" "$TMP/fs/snap-date/src"
d=$(fs_image snap-other "v1.2.0_git$cday.$(printf '%s' "$SHA2" | cut -c1-7)" "$CHART")
expect_fail "fetch-source: a snapshot that names another commit fails" "names commit" \
  scripts/fetch-source.sh "$d" "$TMP/fs/snap-other/src"
d=$(fs_image snap-old-base "v1.1.0_git$cday.$short" "$CHART")
expect_fail "fetch-source: a snapshot based on an older release, when a newer one is an ancestor, fails" "base 1\.1\.0 .*1\.2\.0" \
  scripts/fetch-source.sh "$d" "$TMP/fs/snap-old-base/src"
d=$(fs_image snap-not-ancestor "v9.0.0_git$cday.$short" "$CHART")
expect_fail "fetch-source: a snapshot based on a release that is not an ancestor fails" "base 9\.0\.0 .*1\.2\.0" \
  scripts/fetch-source.sh "$d" "$TMP/fs/snap-not-ancestor/src"
d=$(fs_image snap-no-base "v0.0.0_git$cday.$short" "$CHART")
expect_fail "fetch-source: a snapshot with no base when a release is an ancestor fails" "base 0\.0\.0 .*1\.2\.0" \
  scripts/fetch-source.sh "$d" "$TMP/fs/snap-no-base/src"
sday=$(TZ=UTC git -C "$UP" log -1 --date=format-local:%Y%m%d --format=%cd "$SIDE")
d=$(fs_image snap-side "v1.2.0_git$sday.$(printf '%s' "$SIDE" | cut -c1-7)" "$SIDE")
expect_fail "fetch-source: a snapshot of a commit that is not on the default branch fails" "default branch" \
  scripts/fetch-source.sh "$d" "$TMP/fs/snap-side/src"
# An upstream that never released, with three commits whose dates are set:
# two on 2026-12-15 (UTC), and one at 00:30 on 2026-12-16 in UTC+2, which is
# still 2026-12-15 in UTC.
UP4="$TMP/upstream-snap"
mkdir -p "$UP4"
(
  cd "$UP4" || exit 1
  git init -q -b main .
  git config user.email test@example.com
  git config user.name test
  git config uploadpack.allowAnySHA1InWant true
  printf 'package main\n\nfunc main() {}\n' >main.go
  git add . && GIT_COMMITTER_DATE='2026-12-15T10:00:00Z' git commit -q -m one
  printf '// two\n' >>main.go
  GIT_COMMITTER_DATE='2026-12-15T12:00:00Z' git commit -q -am two
  printf '// three\n' >>main.go
  GIT_COMMITTER_DATE='2026-12-16T00:30:00+02:00' git commit -q -am three
) >/dev/null 2>&1
S1=$(git -C "$UP4" rev-parse HEAD~2)
S2=$(git -C "$UP4" rev-parse HEAD~1)
S3=$(git -C "$UP4" rev-parse HEAD)
snap_image() { # <case> <version> <commit>
  local d
  d=$(fs_image "$1" "$2" "$3")
  sed -i.bak "s#file://$UP\$#file://$UP4#" "$d/image.yaml" && rm -f "$d/image.yaml.bak"
  echo "$d"
}
d=$(snap_image snap0-ok "v0.0.0_git20261215.$(printf '%s' "$S1" | cut -c1-7)" "$S1")
expect_pass "fetch-source: an upstream with no release at all is v0.0.0_git<date>.<hash>" scripts/fetch-source.sh "$d" "$TMP/fs/snap0-ok/src"
d=$(snap_image snap0-seq "v0.0.0_git20261215_2.$(printf '%s' "$S2" | cut -c1-7)" "$S2")
expect_pass "fetch-source: a later pin from the same UTC day carries the day's commit count (_2)" scripts/fetch-source.sh "$d" "$TMP/fs/snap0-seq/src"
d=$(snap_image snap0-utc "v0.0.0_git20261215_3.$(printf '%s' "$S3" | cut -c1-7)" "$S3")
expect_pass "fetch-source: the date is the UTC date (00:30 on the 16th at UTC+2 is the 15th)" scripts/fetch-source.sh "$d" "$TMP/fs/snap0-utc/src"
d=$(snap_image snap0-local "v0.0.0_git20261216.$(printf '%s' "$S3" | cut -c1-7)" "$S3")
expect_fail "fetch-source: a snapshot dated by the committer's local date fails" "date 20261216 .*20261215" \
  scripts/fetch-source.sh "$d" "$TMP/fs/snap0-local/src"
d=$(snap_image snap0-badseq "v0.0.0_git20261215_2.$(printf '%s' "$S3" | cut -c1-7)" "$S3")
expect_fail "fetch-source: a same-day number that is not the day's commit count fails" "_2 .*_3" \
  scripts/fetch-source.sh "$d" "$TMP/fs/snap0-badseq/src"
d=$(snap_image snap0-base "v0_git20261215.$(printf '%s' "$S1" | cut -c1-7)" "$S1")
expect_fail "fetch-source: no base is written 0.0.0, not 0 (v0_git sorts after v0.1.0)" "base 0 .*0\.0\.0" \
  scripts/fetch-source.sh "$d" "$TMP/fs/snap0-base/src"
# snapshot-version.sh computes the name new-image.sh and /add-image write.
git clone -q "$UP4" "$TMP/snap-clone" >/dev/null 2>&1
expect_pass "snapshot-version: prints v<base>_git<UTC date>.<hash> for a commit" \
  bash -c "[ \"\$(scripts/snapshot-version.sh '$TMP/snap-clone' '$S3')\" = 'v0.0.0_git20261215.$(printf '%s' "$S3" | cut -c1-7)' ]"
expect_pass "snapshot-version: --seq adds the day's commit count" \
  bash -c "[ \"\$(scripts/snapshot-version.sh --seq '$TMP/snap-clone' '$S3')\" = 'v0.0.0_git20261215_3.$(printf '%s' "$S3" | cut -c1-7)' ]"
git clone -q "$UP" "$TMP/snap-clone-up" >/dev/null 2>&1
expect_pass "snapshot-version: the base is the newest release tag that is an ancestor" \
  bash -c "[ \"\$(scripts/snapshot-version.sh '$TMP/snap-clone-up' '$CHART')\" = 'v1.2.0_git$cday.$short' ]"
git clone -q --depth 1 "file://$UP4" "$TMP/snap-shallow" >/dev/null 2>&1
expect_fail "snapshot-version: a shallow clone cannot show the ancestors, so it fails" "shallow" \
  scripts/snapshot-version.sh "$TMP/snap-shallow" "$S3"
# new-image.sh given a commit instead of a tag scaffolds the commit's snapshot
# name (the /add-image skill's untagged path), with real git on a local upstream.
make_sandbox
cp scripts/snapshot-version.sh "$SANDBOX/scripts/"
s3short=$(printf '%s' "$S3" | cut -c1-7)
expect_pass "new-image: a commit is scaffolded under its snapshot name" \
  bash -c "cd '$SANDBOX' && UPSTREAM_GIT_URL='file://$UP4' scripts/new-image.sh snappy example/snappy '$S3'"
expect_pass "new-image: the snapshot name and the commit are in image.yaml" \
  bash -c "grep -q 'version: v0.0.0_git20261215.$s3short\$' '$SANDBOX/images/snappy/image.yaml' && grep -q 'commit: $S3' '$SANDBOX/images/snappy/image.yaml'"
expect_pass "new-image: the Containerfile carries the snapshot name" \
  has images/snappy/Containerfile "^ARG UPSTREAM_VERSION=v0.0.0_git20261215.$s3short\$"
expect_pass "new-image: a snapshot's renovate comment is git-refs (Renovate leaves it alone)" \
  has images/snappy/image.yaml "# renovate: datasource=git-refs depName=https://github.com/example/snappy"
expect_fail "new-image: a commit upstream does not have fails" "" \
  bash -c "cd '$SANDBOX' && UPSTREAM_GIT_URL='file://$UP4' scripts/new-image.sh ghost2 example/ghost2 ffffffffffffffffffffffffffffffffffffffff"

# build.extraSources (ADR-003 decision 10, story K.1): a second pinned source,
# fetched into the first one's tree. A throwaway second repository plays it.
UP2="$TMP/upstream2"
mkdir -p "$UP2"
(
  cd "$UP2" || exit 1
  git init -q -b main .
  git config user.email test@example.com
  git config user.name test
  git config uploadpack.allowAnySHA1InWant true
  printf '[package]\nname = "engine"\nversion = "0.1.0"\n' >Cargo.toml
  printf 'pub fn run() {}\n' >lib.rs
  git add . && git commit -q -m one
  git tag v0.1.0
  printf '// two\n' >>lib.rs
  git commit -q -am two
) >/dev/null 2>&1
ENG1=$(git -C "$UP2" rev-parse 'v0.1.0^{commit}')
ENG2=$(git -C "$UP2" rev-parse HEAD)
# fs_extra <case> <path> <commit> <last line of the entry>
fs_extra() {
  local d
  d=$(fs_image "$1" v1.0.0 "$SHA1")
  printf 'build:\n  extraSources:\n    - path: %s\n      repo: file://%s\n      commit: %s\n%s' "$2" "$UP2" "$3" "$4" >>"$d/image.yaml"
  echo "$d"
}
d=$(fs_extra extra-untagged _sources/engine "$ENG2" '      untagged: no tag for this version; the commit that bumps it
')
expect_pass "fetch-source: an extra source without a tag is fetched at its commit, when it says why" \
  bash -c "scripts/fetch-source.sh '$d' '$TMP/fs/extra-untagged/src' && grep -q two '$TMP/fs/extra-untagged/src/_sources/engine/lib.rs'"
expect_pass "fetch-source: the main source is still there, and the extra one carries no git history" \
  bash -c "[ -f '$TMP/fs/extra-untagged/src/go.mod' ] && [ ! -e '$TMP/fs/extra-untagged/src/_sources/engine/.git' ]"
d=$(fs_extra extra-tagged _sources/engine "$ENG1" '      version: v0.1.0
')
expect_pass "fetch-source: an extra source with a tag at the pinned commit" \
  bash -c "scripts/fetch-source.sh '$d' '$TMP/fs/extra-tagged/src' && [ -f '$TMP/fs/extra-tagged/src/_sources/engine/Cargo.toml' ] && ! grep -q two '$TMP/fs/extra-tagged/src/_sources/engine/lib.rs'"
d=$(fs_extra extra-moved _sources/engine "$ENG2" '      version: v0.1.0
')
expect_fail "fetch-source: an extra source whose tag points at another commit fails" "v0.1.0 .* not .*$ENG2" \
  scripts/fetch-source.sh "$d" "$TMP/fs/extra-moved/src"
d=$(fs_extra extra-silent _sources/engine "$ENG2" '')
expect_fail "fetch-source: an extra source with neither a tag nor a reason for none fails" "untagged" \
  scripts/fetch-source.sh "$d" "$TMP/fs/extra-silent/src"
d=$(fs_extra extra-escape ../outside "$ENG2" '      untagged: because
')
expect_fail "fetch-source: an extra source may not be put outside the source directory" "path" \
  scripts/fetch-source.sh "$d" "$TMP/fs/extra-escape/src"
d=$(fs_extra extra-lock _sources/engine "$ENG2" '      untagged: because
')
mkdir -p "$d/patches" && printf '%s\n' 'diff --git a/_sources/engine/Cargo.lock b/_sources/engine/Cargo.lock' 'new file mode 100644' '--- /dev/null' '+++ b/_sources/engine/Cargo.lock' '@@ -0,0 +1 @@' '+version = 4' >"$d/patches/0001-add-lock.patch"
expect_pass "fetch-source: a patch may add Cargo.lock to an extra source" \
  bash -c "scripts/fetch-source.sh '$d' '$TMP/fs/extra-lock/src' && grep -q 'version = 4' '$TMP/fs/extra-lock/src/_sources/engine/Cargo.lock'"
d=$(fs_extra extra-code _sources/engine "$ENG2" '      untagged: because
')
mkdir -p "$d/patches" && printf '%s\n' 'diff --git a/_sources/engine/evil.rs b/_sources/engine/evil.rs' 'new file mode 100644' '--- /dev/null' '+++ b/_sources/engine/evil.rs' '@@ -0,0 +1 @@' '+fn evil() {}' >"$d/patches/0001-code.patch"
expect_fail "fetch-source: a patch may not add source code to an extra source" "evil.rs.*ADR-003" \
  scripts/fetch-source.sh "$d" "$TMP/fs/extra-code/src"

# submoduleOf (story L.2): an extra source that is a git submodule of an
# earlier one lands on the empty directory its parent's checkout leaves, and
# must be pinned at the commit the parent records there. A third throwaway
# repository plays the parent (gRPC); its gitlink third_party/engine points
# at the engine repository's v0.1.0.
UP3="$TMP/upstream3"
mkdir -p "$UP3"
(
  cd "$UP3" || exit 1
  git init -q -b main .
  git config user.email test@example.com
  git config user.name test
  git config uploadpack.allowAnySHA1InWant true
  printf 'parent\n' >README
  git add README
  git update-index --add --cacheinfo "160000,$ENG1,third_party/engine"
  git commit -q -m one
  git tag v2.0.0
) >/dev/null 2>&1
PAR=$(git -C "$UP3" rev-parse 'v2.0.0^{commit}')
# fs_sub <case> <submodule path> <commit> <submoduleOf> [parent listed after: 1]
fs_sub() {
  local d parent sub
  d=$(fs_image "$1" v1.0.0 "$SHA1")
  parent=$(printf '    - path: _sources/parent\n      repo: file://%s\n      commit: %s\n      version: v2.0.0\n' "$UP3" "$PAR")
  sub=$(printf '    - path: %s\n      repo: file://%s\n      commit: %s\n      untagged: test\n      submoduleOf: %s\n' "$2" "$UP2" "$3" "$4")
  if [ -n "${5:-}" ]; then
    printf 'build:\n  extraSources:\n%s\n%s\n' "$sub" "$parent" >>"$d/image.yaml"
  else
    printf 'build:\n  extraSources:\n%s\n%s\n' "$parent" "$sub" >>"$d/image.yaml"
  fi
  echo "$d"
}
d=$(fs_sub sub-ok _sources/parent/third_party/engine "$ENG1" _sources/parent)
expect_pass "fetch-source: a submodule at its parent's gitlink commit is fetched into the parent" \
  bash -c "scripts/fetch-source.sh '$d' '$TMP/fs/sub-ok/src' && [ -f '$TMP/fs/sub-ok/src/_sources/parent/third_party/engine/Cargo.toml' ] && [ ! -e '$TMP/fs/sub-ok/src/_sources/parent/third_party/engine/.git' ]"
d=$(fs_sub sub-moved _sources/parent/third_party/engine "$ENG2" _sources/parent)
expect_fail "fetch-source: a submodule at another commit than its parent records fails" "submodule .*third_party/engine of _sources/parent is pinned at $ENG1, image.yaml says $ENG2. Do not build" \
  scripts/fetch-source.sh "$d" "$TMP/fs/sub-moved/src"
d=$(fs_sub sub-not-gitlink _sources/parent/third_party/other "$ENG1" _sources/parent)
expect_fail "fetch-source: a submodule on a path that is not a gitlink of its parent fails" "not a git submodule" \
  scripts/fetch-source.sh "$d" "$TMP/fs/sub-not-gitlink/src"
d=$(fs_sub sub-first _sources/parent/third_party/engine "$ENG1" _sources/parent 1)
expect_fail "fetch-source: a submodule listed before its parent fails" "submoduleOf.*_sources/parent" \
  scripts/fetch-source.sh "$d" "$TMP/fs/sub-first/src"
d=$(fs_image sub-undeclared v1.0.0 "$SHA1")
printf 'build:\n  extraSources:\n    - path: _sources/parent\n      repo: file://%s\n      commit: %s\n      version: v2.0.0\n    - path: _sources/parent/third_party/engine\n      repo: file://%s\n      commit: %s\n      untagged: test\n' "$UP3" "$PAR" "$UP2" "$ENG1" >>"$d/image.yaml"
expect_fail "fetch-source: without submoduleOf, an extra source on an existing path still fails" "already exists" \
  scripts/fetch-source.sh "$d" "$TMP/fs/sub-undeclared/src"

# prefetch.sh keeps the checkout's git metadata beside the source, at
# src.git, tagged with the release tag fetch-source.sh checked, and tells git
# to leave out what the pipeline put there (an extra source): a Go build that
# copies it to /src/.git stamps v<release> as its main module's version
# (story V.4, SA-10720; scripts/test-gate.sh builds and scans one). A stub
# engine answers prefetch.sh's image.yaml read: prefetch '[]', no Maven
# lockfile, no Gradle lockfile or builds (story L.5), one extra source.
PV="$TMP/prefetch-vcs"
mkdir -p "$PV/bin"
cat >"$PV/bin/engine" <<'STUB'
#!/usr/bin/env bash
printf '[]\n\n\n\n_sources/extra\n'
STUB
chmod +x "$PV/bin/engine"
pv_prefetch() { ENGINE="$PV/bin/engine" scripts/prefetch.sh "$1" "$2"; }
d=$(fs_image vcs-tagged v1.0.0 "$SHA1")
scripts/fetch-source.sh "$d" "$PV/tagged/src" >/dev/null 2>&1
mkdir -p "$PV/tagged/src/_sources/extra" && echo x >"$PV/tagged/src/_sources/extra/f"
expect_pass "prefetch: the checkout's git metadata moves out of the source, to src.git" \
  bash -c "ENGINE='$PV/bin/engine' scripts/prefetch.sh '$d' '$PV/tagged' && [ ! -e '$PV/tagged/src/.git' ] && [ -d '$PV/tagged/src.git' ]"
expect_pass "prefetch: src.git holds the release tag at the pinned commit, and nothing else of fetch-source's" \
  bash -c "[ \"\$(git --git-dir='$PV/tagged/src.git' describe --tags --exact-match HEAD)\" = v1.0.0 ] &&
    [ \"\$(git --git-dir='$PV/tagged/src.git' rev-parse HEAD)\" = '$SHA1' ] && [ ! -e '$PV/tagged/src.git/stakater-release-tag' ]"
expect_pass "prefetch: an extra source is not a change to upstream's tree (git status is clean, so Go stamps v1.0.0, not +dirty)" \
  bash -c "st=\$(git --git-dir='$PV/tagged/src.git' --work-tree='$PV/tagged/src' status --porcelain) && [ -z \"\$st\" ]"
printf '// patched\n' >>"$PV/tagged/src/go.mod"
expect_pass "prefetch: a changed file of upstream's still shows (Go stamps v1.0.0+dirty)" \
  bash -c "git --git-dir='$PV/tagged/src.git' --work-tree='$PV/tagged/src' status --porcelain | grep -q 'go.mod'"
d=$(fs_image vcs-moved v1.0.0 "$SHA1")
scripts/fetch-source.sh "$d" "$PV/moved/src" >/dev/null 2>&1
git -C "$PV/moved/src" tag v1.0.0 "$(git -C "$PV/moved/src" -c user.name=t -c user.email=t@t commit-tree 'HEAD^{tree}' -m other)"
expect_fail "prefetch: a release tag in the checkout at another commit fails" "tag v1.0.0 is .*, not the pinned commit" \
  pv_prefetch "$d" "$PV/moved"
mkdir -p "$PV/untagged/src" && git -C "$PV/untagged/src" init -q
expect_pass "prefetch: a checkout without a release tag (an untagged pin) gets none" \
  bash -c "ENGINE='$PV/bin/engine' scripts/prefetch.sh '$d' '$PV/untagged' && tags=\$(git --git-dir='$PV/untagged/src.git' tag) && [ -z \"\$tags\" ]"

# ------------------ fetch-source.sh: prefetch.sh, and image.yaml's sources
# prefetch.sh with '[]' (story L.2): nothing for Hermeto to fetch, so it does
# not run. It writes an empty dependency SBOM and environment, so the steps
# after it find theirs, and still moves .git out of the source. A stub engine answers the
# image.yaml read with '[]' and records every call.
PF="$TMP/prefetch-empty"
mkdir -p "$PF/bin" "$PF/ctx/src" "$PF/img"
git -C "$PF/ctx/src" init -q
printf 'build:\n  prefetch: "[]"\n' >"$PF/img/image.yaml"
cat >"$PF/bin/engine" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$PF_LOG"
printf '[]\n'
STUB
chmod +x "$PF/bin/engine"
expect_pass "prefetch: '[]' writes an empty SPDX dependency SBOM and hermeto.env, and moves .git out of the source" \
  bash -c "PF_LOG='$PF/log' ENGINE='$PF/bin/engine' scripts/prefetch.sh '$PF/img' '$PF/ctx' &&
    jq -e '.spdxVersion == \"SPDX-2.3\" and (.packages | length) == 0' '$PF/ctx/hermeto-output/bom.json' >/dev/null &&
    [ -f '$PF/ctx/hermeto.env' ] && [ ! -e '$PF/ctx/src/.git' ]"
expect_pass "prefetch: '[]' never runs Hermeto" bash -c "[ \"\$(wc -l <'$PF/log')\" -eq 1 ] && ! grep -q hermeto '$PF/log'"

# go version -m piped into a reader that can stop early (awk's exit, head,
# grep -q): go is killed by SIGPIPE, and under pipefail the build fails at
# random, more often for a binary with a long dependency list (story V.4).
# There is one "mod" line, so a reader that reads to the end costs nothing.
# shellcheck disable=SC2016 # the $ belongs to the Containerfile, not this shell
printf 'RUN v=$(go version -m /b | awk '"'"'$1 == "mod" { print $3; exit }'"'"')\nRUN go version -m /b | head -n1\nRUN go version -m /b | grep -q mod\n' >"$TMP/early-exit.Containerfile"
expect_pass "go version -m: a pipe into awk's exit, head or grep -q is found" \
  bash -c "[ \"\$(grep -nE 'go version -m[^|]*\\|.*(\\bexit\\b|\\bhead\\b|grep -q)' '$TMP/early-exit.Containerfile' | wc -l | tr -d ' ')\" = 3 ]"
expect_pass "go version -m: no Containerfile, template or gate test pipes it into a reader that stops early" \
  bash -c "! grep -nE 'go version -m[^|]*\\|.*(\\bexit\\b|\\bhead\\b|grep -q)' images/*/Containerfile scripts/templates/*/Containerfile scripts/test-gate.sh"

# prefetch.sh with artifacts.lock.yaml (story D.2, ADR-003 decision 16): the
# lock goes into the source as .hermeto-generic/, and Hermeto runs with a
# generic entry for it, even when build.prefetch is '[]'.
PG="$TMP/prefetch-generic"
mkdir -p "$PG/bin" "$PG/ctx/src" "$PG/img"
git -C "$PG/ctx/src" init -q
printf 'build:\n  prefetch: "[]"\n' >"$PG/img/image.yaml"
cp "$FIX/generic/artifacts.lock.yaml" "$PG/img/"
cat >"$PG/bin/engine" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$PF_LOG"
case "$*" in
  *fetch-deps*) mkdir -p "$PF_CTX/hermeto-output" && echo '{"spdxVersion":"SPDX-2.3"}' >"$PF_CTX/hermeto-output/bom.json" ;;
  *.build.prefetch*) printf '[]\n' ;;
esac
STUB
chmod +x "$PG/bin/engine"
expect_pass "prefetch: artifacts.lock.yaml is placed in the source and fetched with Hermeto's generic fetcher" \
  bash -c "PF_LOG='$PG/log' PF_CTX='$PG/ctx' ENGINE='$PG/bin/engine' scripts/prefetch.sh '$PG/img' '$PG/ctx' &&
    cmp -s '$PG/img/artifacts.lock.yaml' '$PG/ctx/src/.hermeto-generic/artifacts.lock.yaml' &&
    grep 'fetch-deps' '$PG/log' | grep -qF '{\"type\":\"generic\",\"path\":\".hermeto-generic\"}'"

# rule 20: the shape of build.extraSources, and rule 12's one exception: a
# deviation that only adds a lockfile fixes no vulnerability.
extra_yaml() { # <case> <commit> <last line>
  local dir
  dir=$(mutate "$1" image.yaml 's/^consumers: \[\]/consumers: []/')
  awk -v commit="$2" -v last="$3" '{ print } /^  prefetch:/ {
    print "  extraSources:"; print "    - path: _sources/engine"
    print "      repo: https://github.com/example/engine"; print "      commit: " commit; print last }' \
    "$dir/image.yaml" >"$dir/image.yaml.new" && mv "$dir/image.yaml.new" "$dir/image.yaml"
  echo "$dir"
}
dir=$(extra_yaml extra-rule-good 0123456789abcdef0123456789abcdef01234567 '      untagged: no tag for this version')
expect_pass "check-image: a well-formed extra source passes rule 20" scripts/check-image.sh "$dir"
dir=$(extra_yaml extra-rule-commit abc123 '      untagged: no tag for this version')
expect_fail "check-image: an extra source without a full commit fails rule 20" "rule 20:.*commit" scripts/check-image.sh "$dir"
dir=$(extra_yaml extra-rule-silent 0123456789abcdef0123456789abcdef01234567 '      note: nothing')
expect_fail "check-image: an extra source with neither version nor untagged fails rule 20" "rule 20:.*untagged" scripts/check-image.sh "$dir"
# Story L.2: compiledIn says whether a source ends up in the shipped artifact
# (for the compiled-in sources SBOM); submoduleOf says the entry is a git
# submodule of an earlier entry (or of the main source, "."), inside it.
compiled_yaml() { # <case> <compiledIn value>; a second pass, because macOS awk -v takes no newline
  local dir
  dir=$(extra_yaml "$1" 0123456789abcdef0123456789abcdef01234567 '      untagged: no tag')
  awk -v v="$2" '{ print } /^      untagged: no tag$/ { print "      compiledIn: " v }' "$dir/image.yaml" >"$dir/image.yaml.new" &&
    mv "$dir/image.yaml.new" "$dir/image.yaml"
  echo "$dir"
}
dir=$(compiled_yaml extra-rule-compiled true)
expect_pass "check-image: compiledIn true passes rule 20" bash -c "grep -q 'compiledIn: true' '$dir/image.yaml' && scripts/check-image.sh '$dir'"
dir=$(compiled_yaml extra-rule-compiled-str '"yes"')
expect_fail "check-image: compiledIn that is not a boolean fails rule 20" "rule 20:.*compiledIn" scripts/check-image.sh "$dir"
sub_yaml() { # <case> <submoduleOf> <submodule path>: the engine entry, then a submodule entry
  local dir
  dir=$(extra_yaml "$1" 0123456789abcdef0123456789abcdef01234567 '      untagged: no tag')
  awk -v of="$2" -v path="$3" '{ print } /^      untagged: no tag$/ && !done { done = 1
    print "    - path: " path; print "      repo: https://github.com/example/zlib"
    print "      commit: 89abcdef0123456789abcdef0123456789abcdef"; print "      version: v1.3"
    print "      submoduleOf: " of }' "$dir/image.yaml" >"$dir/image.yaml.new" && mv "$dir/image.yaml.new" "$dir/image.yaml"
  echo "$dir"
}
dir=$(sub_yaml sub-rule-good _sources/engine _sources/engine/third_party/zlib)
expect_pass "check-image: a submodule of an earlier entry, inside it, passes rule 20" scripts/check-image.sh "$dir"
dir=$(sub_yaml sub-rule-main . third_party/zlib)
expect_pass "check-image: a submodule of the main source (.) passes rule 20" scripts/check-image.sh "$dir"
dir=$(sub_yaml sub-rule-unknown _sources/other _sources/other/zlib)
expect_fail "check-image: submoduleOf naming no earlier entry fails rule 20" "rule 20:.*submoduleOf" scripts/check-image.sh "$dir"
dir=$(sub_yaml sub-rule-outside _sources/engine _sources/zlib)
expect_fail "check-image: a submodule outside its parent fails rule 20" "rule 20:.*inside" scripts/check-image.sh "$dir"
# Story G.1, ADR-003 revision 14 (b): git:// only for a host that serves no
# https, and only with the reason, as noHttps. The commit is the pin either way.
transport_yaml() { # <case> <repo> [noHttps reason]
  local dir
  dir=$(extra_yaml "$1" 0123456789abcdef0123456789abcdef01234567 '      untagged: no tag')
  sed -i.bak -e "s#repo: https://github.com/example/engine#repo: $2#" "$dir/image.yaml" && rm -f "$dir/image.yaml.bak"
  if [ -n "${3:-}" ]; then
    awk -v r="$3" '{ print } /^      untagged: no tag$/ { print "      noHttps: " r }' "$dir/image.yaml" >"$dir/image.yaml.new" &&
      mv "$dir/image.yaml.new" "$dir/image.yaml"
  fi
  echo "$dir"
}
dir=$(transport_yaml git-no-reason git://git.example.org/engine.git)
expect_fail "check-image: a git:// source without noHttps fails rule 20" "rule 20:.*noHttps" scripts/check-image.sh "$dir"
dir=$(transport_yaml git-reason git://git.example.org/engine.git 'the host serves git:// only; https returns 403')
expect_pass "check-image: a git:// source with noHttps passes rule 20" scripts/check-image.sh "$dir"
dir=$(transport_yaml http-reason http://git.example.org/engine.git 'the host serves no https')
expect_fail "check-image: an http:// source fails rule 20, even with noHttps" "rule 20:.*https://" scripts/check-image.sh "$dir"
dir=$(transport_yaml https-reason https://github.com/example/engine 'no reason to be here')
expect_fail "check-image: noHttps on an https:// source fails rule 20" "rule 20:.*noHttps" scripts/check-image.sh "$dir"

# Story L.2, ADR-008 rev 4: a compiled-in source names the purl and CPE the
# vulnerability databases know it by, at the version the entry pins. A stale
# one would scan a version that is not built, so it must agree with version.
purl_yaml() { # <case> <version line> <lines after it, |-separated>
  local dir
  dir=$(extra_yaml "$1" 0123456789abcdef0123456789abcdef01234567 "$2")
  awk -v more="$3" -v at="$2" '{ print } $0 == at { n = split(more, l, "|"); for (i = 1; i <= n; i++) print l[i] }' \
    "$dir/image.yaml" >"$dir/image.yaml.new" && mv "$dir/image.yaml.new" "$dir/image.yaml"
  echo "$dir"
}
ZPURL='      purl: pkg:conan/zlib@1.3'
ZCPE='      cpe: "cpe:2.3:a:zlib:zlib:1.3:*:*:*:*:*:*:*"'
dir=$(purl_yaml purl-good '      version: v1.3' "      compiledIn: true|$ZPURL|$ZCPE")
expect_pass "check-image: a compiled-in source with a purl and CPE at its version passes rule 20" scripts/check-image.sh "$dir"
dir=$(purl_yaml purl-not-compiled '      version: v1.3' "$ZPURL")
expect_fail "check-image: a purl on a source that is not compiled in fails rule 20" "rule 20:.*purl.*compiledIn" scripts/check-image.sh "$dir"
dir=$(purl_yaml purl-shape '      version: v1.3' "      compiledIn: true|      purl: conan/zlib@1.3")
expect_fail "check-image: a purl that is not pkg:<type>/... fails rule 20" "rule 20:.*purl" scripts/check-image.sh "$dir"
dir=$(purl_yaml purl-stale '      version: v1.3' "      compiledIn: true|      purl: pkg:conan/zlib@1.2.13")
expect_fail "check-image: a purl at another version than the entry's fails rule 20" "rule 20:.*purl.*version" scripts/check-image.sh "$dir"
dir=$(purl_yaml cpe-stale '      version: v1.3' "      compiledIn: true|      cpe: \"cpe:2.3:a:zlib:zlib:1.2.13:*:*:*:*:*:*:*\"")
expect_fail "check-image: a CPE at another version than the entry's fails rule 20" "rule 20:.*cpe.*version" scripts/check-image.sh "$dir"
dir=$(purl_yaml cpe-shape '      version: v1.3' "      compiledIn: true|      cpe: zlib:zlib:1.3")
expect_fail "check-image: a CPE that is not cpe:2.3:a: fails rule 20" "rule 20:.*cpe" scripts/check-image.sh "$dir"
# NVD files some projects under more than one vendor (c-ares and
# c-ares_project): cpe may be a list, every one at the entry's version.
dir=$(purl_yaml cpe-list '      version: v1.3' "      compiledIn: true|      cpe:|        - \"cpe:2.3:a:zlib:zlib:1.3:*:*:*:*:*:*:*\"|        - \"cpe:2.3:a:gnu:zlib:1.3:*:*:*:*:*:*:*\"")
expect_pass "check-image: a list of CPEs at the entry's version passes rule 20" scripts/check-image.sh "$dir"
dir=$(purl_yaml cpe-list-stale '      version: v1.3' "      compiledIn: true|      cpe:|        - \"cpe:2.3:a:zlib:zlib:1.3:*:*:*:*:*:*:*\"|        - \"cpe:2.3:a:gnu:zlib:1.2.13:*:*:*:*:*:*:*\"")
expect_fail "check-image: one stale CPE in a list fails rule 20" "rule 20:.*gnu:zlib:1.2.13.*version" scripts/check-image.sh "$dir"
dir=$(purl_yaml purl-untagged '      untagged: no tag' "      compiledIn: true|$ZPURL")
expect_fail "check-image: a purl on an untagged source fails rule 20 (no version a database knows)" "rule 20:.*purl.*untagged" scripts/check-image.sh "$dir"

# sources-sbom.sh (story L.2, ADR-008 rev 4): the list of compiled-in sources
# an image carries, for both scanners. One SPDX package per compiledIn entry,
# none for a build tool; a declared purl and CPE as external references; a
# source with no purl a database knows gets its GitHub purl at its commit.
SS="$TMP/sources-sbom"
mkdir -p "$SS/img" "$SS/plain"
cat >"$SS/img/image.yaml" <<'YAML'
name: srcs
upstream:
  version: v2.0.0
build:
  prefetch: '[]'
  extraSources:
    - path: _sources/cmake
      repo: https://github.com/Kitware/CMake
      version: v3.31.12
      commit: 6acf7153156bb45038be62e79a32ed5a6ea2d00e
    - path: _sources/zlib
      repo: https://github.com/madler/zlib
      version: v1.3
      commit: 09155eaa2f9270dc4ed1fa13e2b4b2613e6e4851
      compiledIn: true
      purl: pkg:conan/zlib@1.3
      cpe:
        - "cpe:2.3:a:zlib:zlib:1.3:*:*:*:*:*:*:*"
        - "cpe:2.3:a:gnu:zlib:1.3:*:*:*:*:*:*:*"
    - path: _sources/highwayhash
      repo: https://github.com/google/highwayhash
      commit: f8381f3331d9c56a9792f9b4a35f61c41108c39e
      untagged: branch head
      compiledIn: true
YAML
cp "$FIX/image-good/image.yaml" "$SS/plain/image.yaml"
expect_pass "sources-sbom: one SPDX package per compiled-in source, none for a build tool" \
  bash -c "scripts/sources-sbom.sh '$SS/img' '$SS/out.json' >/dev/null &&
    jq -e '.spdxVersion == \"SPDX-2.3\" and ([.packages[].name] | sort) == [\"highwayhash\", \"zlib\"]' '$SS/out.json' >/dev/null"
expect_pass "sources-sbom: a declared purl and CPE are written as external references, with the version" \
  jq -e '.packages[] | select(.name == "zlib") | .versionInfo == "v1.3"
    and ([.externalRefs[] | select(.referenceType == "purl") | .referenceLocator] == ["pkg:conan/zlib@1.3"])
    and ([.externalRefs[] | select(.referenceType == "cpe23Type") | .referenceLocator] == ["cpe:2.3:a:zlib:zlib:1.3:*:*:*:*:*:*:*", "cpe:2.3:a:gnu:zlib:1.3:*:*:*:*:*:*:*"])' "$SS/out.json"
expect_pass "sources-sbom: a source without a declared purl gets its GitHub purl at its commit, and no CPE" \
  jq -e '.packages[] | select(.name == "highwayhash") | .versionInfo == "f8381f3331d9c56a9792f9b4a35f61c41108c39e"
    and ([.externalRefs[].referenceLocator] == ["pkg:github/google/highwayhash@f8381f3331d9c56a9792f9b4a35f61c41108c39e"])' "$SS/out.json"
expect_pass "sources-sbom: an image with no compiled-in source writes no file" \
  bash -c "scripts/sources-sbom.sh '$SS/plain' '$SS/none.json' >/dev/null && [ ! -e '$SS/none.json' ]"

# ADR-008 rev 6 (story L.4): three more inputs, read from the pinned source.
# The main source's own purl and CPE; each vendor.info the image lists, with
# its version and purl at that version; and each entry of a signed source
# archive's lock, Hex as pkg:hex, git as pkg:github at its commit, hex_core
# (erlang.mk's own Hex client, not in the archive) left out.
mkdir -p "$SS/otp" "$SS/rmq" "$SS/rmq-archive"
cat >"$SS/otp/image.yaml" <<'YAML'
name: otp
upstream:
  repo: https://github.com/erlang/otp
  version: 29.2.1
  commit: 6c3c93a67d57d665c2fe204fcf587cb22eaf328f
  license: Apache-2.0
  purl: pkg:github/erlang/otp@OTP-29.2.1
  cpe: "cpe:2.3:a:erlang:erlang\\/otp:29.2.1:*:*:*:*:*:*:*"
build:
  prefetch: '[]'
  sourcesSbom:
    vendorInfo: [erts/emulator/pcre/vendor.info]
YAML
expect_pass "sources-sbom: the main source's purl and CPE, and a listed vendor.info at its version, are entries" \
  bash -c "scripts/sources-sbom.sh '$SS/otp' '$SS/otp.json' '$FIX/source-dist/vendor' >/dev/null &&
    jq -e '([.packages[].name] == [\"otp\", \"pcre2\"])
      and (.packages[0].versionInfo == \"29.2.1\") and (.packages[0].licenseDeclared == \"Apache-2.0\")
      and (.packages[0].externalRefs[0].referenceLocator == \"pkg:github/erlang/otp@OTP-29.2.1\")
      and (.packages[0].externalRefs[1] | .referenceType == \"cpe23Type\" and (.referenceLocator | startswith(\"cpe:2.3:a:erlang:erlang\") and endswith(\"otp:29.2.1:*:*:*:*:*:*:*\")))
      and ([.packages[1].externalRefs[].referenceLocator] == [\"pkg:github/PCRE2Project/pcre2@10.48\"])
      and (.packages[1].versionInfo == \"10.48\") and (.packages[1].licenseDeclared == \"BSD-3-Clause\")' '$SS/otp.json' >/dev/null"
expect_fail "sources-sbom: a listed vendor.info the source lacks fails" "lists erts/emulator/zstd/vendor.info, which is not in the source" \
  bash -c "sed 's#erts/emulator/pcre/vendor.info#erts/emulator/zstd/vendor.info#' '$SS/otp/image.yaml' >'$SS/otp/i2' && mkdir -p '$SS/otp2' && mv '$SS/otp/i2' '$SS/otp2/image.yaml' &&
    scripts/sources-sbom.sh '$SS/otp2' '$SS/otp2.json' '$FIX/source-dist/vendor'"
expect_fail "sources-sbom: vendorInfo with no source directory given fails" "needs the source directory" \
  scripts/sources-sbom.sh "$SS/otp" "$SS/otp3.json"
cat >"$SS/rmq/image.yaml" <<'YAML'
name: rmq
upstream:
  repo: https://github.com/rabbitmq/rabbitmq-server
  version: 4.4.2
  commit: 9ece0b3d054e805f36f769de1b0412b94cdc7244
  sourceDist:
    lock: lock.mk
build:
  prefetch: '[]'
YAML
sed 's/@PKGA_SHA@/0000000000000000000000000000000000000000000000000000000000000000/' "$FIX/source-dist/archive/lock.mk" >"$SS/rmq-archive/lock.mk"
expect_pass "sources-sbom: a source archive's lock gives one pkg:hex entry per Hex line and one pkg:github per git line, without hex_core" \
  bash -c "scripts/sources-sbom.sh '$SS/rmq' '$SS/rmq.json' '' '$SS/rmq-archive' >/dev/null &&
    jq -e '[.packages[].externalRefs[0].referenceLocator] == [\"pkg:hex/pkga@1.0.0\", \"pkg:github/example/gitdep@0123456789abcdef0123456789abcdef01234567\"]' '$SS/rmq.json' >/dev/null"
expect_fail "sources-sbom: a source archive's lock with no unpacked archive given fails" "no unpacked archive" \
  scripts/sources-sbom.sh "$SS/rmq" "$SS/rmq2.json"

# rule 6 (story L.2): an image whose every input is a pinned source has
# nothing for Hermeto to prefetch. '[]' says so, and only with extraSources.
dir=$(extra_yaml prefetch-empty-ok 0123456789abcdef0123456789abcdef01234567 '      untagged: no tag')
sed -i.bak -e "s/^  prefetch: .*/  prefetch: '[]'/" "$dir/image.yaml" && rm -f "$dir/image.yaml.bak"
expect_pass "check-image: prefetch '[]' with extraSources passes rule 6" scripts/check-image.sh "$dir"
dir=$(mutate prefetch-empty-alone image.yaml "s/^  prefetch: .*/  prefetch: '[]'/")
expect_fail "check-image: prefetch '[]' without extraSources fails rule 6" "rule 6:.*extraSources" scripts/check-image.sh "$dir"
# A C program that vendors its libraries in its own tree (Redis's deps/,
# SA-10461) has no extra source, only UBI packages for its build: the lock
# is its pinned input (ADR-003 decision 15), which prefetch.sh hands Hermeto.
dir=$(rpm_image prefetch-empty-rpm-lock)
rpm_sed "$dir/image.yaml" "s/^  prefetch: .*/  prefetch: '[]'/"
expect_pass "check-image: prefetch '[]' with an rpms.lock.yaml and no extraSources passes rule 6" scripts/check-image.sh "$dir"
dir=$(mutate lockfile-deviation image.yaml 's/^consumers: \[\]/consumers: []/')
mkdir -p "$dir/patches" && : >"$dir/patches/0001-lock.patch"
printf 'deviations:\n  - patch: patches/0001-lock.patch\n    kind: lockfile\n    reason: upstream commits no lockfile\n' >>"$dir/image.yaml"
expect_pass "check-image: a lockfile deviation needs a reason but no fixes" scripts/check-image.sh "$dir"
dir=$(mutate lockfile-no-reason image.yaml 's/^consumers: \[\]/consumers: []/')
mkdir -p "$dir/patches" && : >"$dir/patches/0001-lock.patch"
printf 'deviations:\n  - patch: patches/0001-lock.patch\n    kind: lockfile\n' >>"$dir/image.yaml"
expect_fail "check-image: a lockfile deviation without a reason fails rule 12" "rule 12:.*reason" scripts/check-image.sh "$dir"
# kind: alignment (ADR-003 decision 18): dependencies aligned to Red Hat's
# builds. It fixes nothing, but must name the Red Hat POM it copies.
align_yaml() { # <case> <alignedTo line or empty>
  local dir
  dir=$(mutate "$1" image.yaml 's/^consumers: \[\]/consumers: []/')
  mkdir -p "$dir/patches" && : >"$dir/patches/0001-align.patch"
  printf 'deviations:\n  - patch: patches/0001-align.patch\n    kind: alignment\n%s    reason: dependencies aligned to Red Hat builds\n' "$2" >>"$dir/image.yaml"
  echo "$dir"
}
dir=$(align_yaml align-good '    alignedTo: org.keycloak:keycloak-parent:26.6.9.redhat-00002
')
expect_pass "check-image: an alignment deviation naming Red Hat's POM passes rule 12 without fixes" scripts/check-image.sh "$dir"
dir=$(align_yaml align-none '')
expect_fail "check-image: an alignment deviation without alignedTo fails rule 12" "rule 12:.*alignedTo" scripts/check-image.sh "$dir"
dir=$(align_yaml align-not-redhat '    alignedTo: org.keycloak:keycloak-parent:26.6.9
')
expect_fail "check-image: an alignment deviation whose alignedTo is not a Red Hat build fails rule 12" "rule 12:.*alignedTo" scripts/check-image.sh "$dir"

# rule 33 (ADR-003 decision 18 f): a download the build needs, only by
# recorded exception. Hermeto's generic fetcher takes it from a lock of our
# own, by the sha256 image.yaml records, with a reason, who decided, when, and
# a review date at most 6 months later; after that date the rule fails. The
# Containerfile checks the file again. (NOW is RULE_NOW, 2026-12-01.)
DL_URL=https://example.com/tool/v1/tool.zip
DL_SHA=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
dl_yaml() { # <case> <downloads entry lines> [lock url] [lock sha] [Containerfile line]
  local dir
  dir=$(mutate "$1" image.yaml "s#\"type\": \"gomod\", \"path\": \".\"}#\"type\": \"gomod\", \"path\": \".\"}, {\"type\": \"generic\", \"path\": \"_tools/dl\"}]#; s#prefetch: '{#prefetch: '[{#")
  mkdir -p "$dir/patches"
  printf '+++ b/_tools/dl/artifacts.lock.yaml\n+  - download_url: "%s"\n+    checksum: "sha256:%s"\n' "${3:-$DL_URL}" "${4:-$DL_SHA}" >"$dir/patches/0001-dl.patch"
  printf 'deviations:\n  - patch: patches/0001-dl.patch\n    kind: lockfile\n    reason: the lock of a recorded download\n' >>"$dir/image.yaml"
  printf '%s\n' "$2" >"$dir/downloads.yaml"
  sed -e "/^  prefetch:/r $dir/downloads.yaml" "$dir/image.yaml" >"$dir/y" && mv "$dir/y" "$dir/image.yaml" && rm -f "$dir/downloads.yaml"
  printf '%s\n' "${5-RUN echo \"$DL_SHA  /tmp/hermeto-output/deps/generic/tool.zip\" | sha256sum -c -}" >>"$dir/Containerfile"
  echo "$dir"
}
DL_GOOD="  downloads:
    - url: $DL_URL
      sha256: $DL_SHA
      reason: upstream's build downloads this tool by version
      decidedBy: owner
      decided: 2026-11-20
      review: 2027-05-01
"
dir=$(dl_yaml dl-good "$DL_GOOD")
expect_pass "check-image: a generic download recorded in build.downloads, locked and checked, passes rule 33" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(dl_yaml dl-none "")
expect_fail "check-image: a generic download not recorded in build.downloads fails" "rule (6|28):.*downloads" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(dl_yaml dl-far "$(printf '%s' "$DL_GOOD" | sed 's/review: 2027-05-01/review: 2027-07-01/')")
expect_fail "check-image: a review date more than 6 months after the decision fails rule 33" "rule 33:.*review" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(dl_yaml dl-past "$(printf '%s' "$DL_GOOD" | sed 's/decided: 2026-11-20/decided: 2026-05-20/; s/review: 2027-05-01/review: 2026-11-19/')")
expect_fail "check-image: a download past its review date fails rule 33" "rule 33:.*review" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(dl_yaml dl-noreason "$(printf '%s' "$DL_GOOD" | sed '/reason:/d')")
expect_fail "check-image: a download without a reason fails rule 33" "rule 33:.*reason" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(dl_yaml dl-othersum "$DL_GOOD" "$DL_URL" fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210)
expect_fail "check-image: a lock whose checksum is not the recorded one fails rule 33" "rule 33:.*sha256" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(dl_yaml dl-otherurl "$DL_GOOD" https://example.com/other.zip)
expect_fail "check-image: a lock naming a URL not recorded fails rule 33" "rule 33:.*other.zip" env NOW=$RULE_NOW scripts/check-image.sh "$dir"
dir=$(dl_yaml dl-unchecked "$DL_GOOD" "" "" "# no check")
expect_fail "check-image: a download the Containerfile never checks fails rule 33" "rule 33:.*Containerfile" env NOW=$RULE_NOW scripts/check-image.sh "$dir"

# rule 34 (ADR-003 decision 18 c): a Maven image's lockfiles are one OCI image
# pinned by digest (build.maven.lockfiles), which prefetch.sh turns into the
# x-maven entries; nobody writes those by hand, and the build never runs
# Maven's wrapper (it downloads Maven).
mvn_yaml() { # <case> <build.maven lines> [prefetch sed] [Containerfile line]
  local dir
  dir=$(mutate "$1" image.yaml "${3:-s/^consumers: \[\]/consumers: []/}")
  printf '%s\n' "$2" >"$dir/maven.yaml"
  sed -e "/^  prefetch:/r $dir/maven.yaml" "$dir/image.yaml" >"$dir/y" && mv "$dir/y" "$dir/image.yaml" && rm -f "$dir/maven.yaml"
  [ -z "${4:-}" ] || printf '%s\n' "$4" >>"$dir/Containerfile"
  echo "$dir"
}
MVN_OK='  maven:
    args: ["-pl", "server", "-am"]
    lockfiles: ghcr.io/stakater/lockfiles/img@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef'
dir=$(mvn_yaml mvn-good "$MVN_OK")
expect_pass "check-image: Maven lockfiles pinned by digest pass rule 34" scripts/check-image.sh "$dir"
dir=$(mvn_yaml mvn-tag "$(printf '%s' "$MVN_OK" | sed 's/@sha256:.*/:26.6.9-1/')")
expect_fail "check-image: Maven lockfiles by tag fail rule 34" "rule 34:.*digest" scripts/check-image.sh "$dir"
dir=$(mvn_yaml mvn-byhand "$MVN_OK" 's/"type": "gomod", "path": "."}/"type": "x-maven", "path": "server"}/')
expect_fail "check-image: an x-maven entry written by hand fails rule 34" "rule 34:.*x-maven" scripts/check-image.sh "$dir"
dir=$(mvn_yaml mvn-wrapper "$MVN_OK" "" 'RUN ./mvnw -B install')
expect_fail "check-image: a Containerfile running ./mvnw fails rule 34" "rule 34:.*mvnw" scripts/check-image.sh "$dir"

# rule 24 (ADR-003 decision 11): a lockfile of our own for a build tool that
# upstream fetches at build time. It must say where upstream pins the tool's
# checksum, and the Containerfile must check the tool against it.
tool_yaml() { # <case> <deviation lines after "kind: lockfile"> [Containerfile line]
  local dir
  dir=$(mutate "$1" image.yaml 's/^consumers: \[\]/consumers: []/')
  mkdir -p "$dir/patches" && : >"$dir/patches/0001-tool.patch"
  printf 'deviations:\n  - patch: patches/0001-tool.patch\n    kind: lockfile\n    reason: upstream fetches its package manager at build time\n%s' "$2" >>"$dir/image.yaml"
  [ -z "${3:-}" ] || printf '%s\n' "$3" >>"$dir/Containerfile"
  echo "$dir"
}
CHECK_LINE='RUN sha512sum -c sum _tools/yarn/node_modules/@yarnpkg/cli-dist/bin/yarn.js'
dir=$(tool_yaml tool-good '    tool: "@yarnpkg/cli-dist@4.18.1"
    checksum: webui/package.json packageManager
' "$CHECK_LINE")
expect_pass "check-image: a tool lockfile with upstream's checksum, checked in the Containerfile, passes rule 24" scripts/check-image.sh "$dir"
dir=$(tool_yaml tool-no-checksum '    tool: "@yarnpkg/cli-dist@4.18.1"
' "$CHECK_LINE")
expect_fail "check-image: a tool lockfile that does not say where upstream pins its checksum fails rule 24" "rule 24:.*checksum" scripts/check-image.sh "$dir"
dir=$(tool_yaml tool-unchecked '    tool: "@yarnpkg/cli-dist@4.18.1"
    checksum: webui/package.json packageManager
' '# sha512sum node_modules/@yarnpkg/cli-dist/bin/yarn.js, only a comment')
expect_fail "check-image: a tool lockfile the Containerfile never checks fails rule 24" "rule 24:.*Containerfile" scripts/check-image.sh "$dir"
dir=$(tool_yaml tool-no-version '    tool: "@yarnpkg/cli-dist"
    checksum: webui/package.json packageManager
' "$CHECK_LINE")
expect_fail "check-image: a tool without an exact version fails rule 24" "rule 24:.*version" scripts/check-image.sh "$dir"
# pnpm's packageManager hash is the sha512 of the npm tarball, so the build
# checks the tarball Hermeto prefetched (story L.3, Keycloak).
# shellcheck disable=SC2016 # a Containerfile line, expanded by its shell
dir=$(tool_yaml tool-tarball '    tool: "pnpm@10.14.0"
    checksum: js/package.json packageManager
' 'RUN echo "$sum  /tmp/hermeto-output/deps/npm/pnpm-${ver}.tgz" | sha512sum -c -')
expect_pass "check-image: a tool checked by the sha512 of its prefetched npm tarball passes rule 24" scripts/check-image.sh "$dir"
dir=$(tool_yaml tool-other-tarball '    tool: "pnpm@10.14.0"
    checksum: js/package.json packageManager
' 'RUN sha512sum -c sum /tmp/hermeto-output/deps/npm/yarn-1.0.0.tgz')
expect_fail "check-image: a sha512sum of another package's tarball fails rule 24" "rule 24:.*Containerfile" scripts/check-image.sh "$dir"
# The temporary exception (ADR-003 rev 10): upstream names the tool by exact
# version only. Our lockfile must pin it with the npm registry's integrity and
# the build must compare the installed version with packageManager. A link to
# an upstream pull request that adds the checksum is optional (owner's
# decision, 2026-12-05): upstreamPR may be absent, a link, or "none" with a reason.
VCHECK_LINE='RUN node check-version.js node_modules/pnpm/package.json /src/ui/package.json packageManager'
LOCK_LINE='+      "resolved": "https://registry.npmjs.org/pnpm/-/pnpm-10.34.4.tgz",
+      "integrity": "sha512-h2i+VSAK4/Iia2Un/Momh+FLxOXxLXchoPJdo99HkVF3BYZI20F3uvNIEg+guidS2NjZP2vq8f5krhjajelhrw==",'
dir=$(tool_yaml tool-registry-good '    tool: "pnpm@10.34.4"
    checksum: npm-registry-integrity
    upstreamPR: https://github.com/example/example/pull/1
' "$VCHECK_LINE")
printf '%s\n' "$LOCK_LINE" >"$dir/patches/0001-tool.patch"
expect_pass "check-image: a version-only tool, registry integrity in our lockfile, version checked, upstream PR linked, passes rule 24" scripts/check-image.sh "$dir"
dir=$(tool_yaml tool-registry-no-pr '    tool: "pnpm@10.34.4"
    checksum: npm-registry-integrity
' "$VCHECK_LINE")
printf '%s\n' "$LOCK_LINE" >"$dir/patches/0001-tool.patch"
expect_pass "check-image: a version-only tool with registry integrity and a version check passes rule 24 without an upstream pull request" scripts/check-image.sh "$dir"
dir=$(tool_yaml tool-registry-pr-none '    tool: "pnpm@10.34.4"
    checksum: npm-registry-integrity
    upstreamPR: none; the registry integrity in our lockfile is the pin
' "$VCHECK_LINE")
printf '%s\n' "$LOCK_LINE" >"$dir/patches/0001-tool.patch"
expect_pass "check-image: a version-only tool with upstreamPR none and a reason passes rule 24" scripts/check-image.sh "$dir"
dir=$(tool_yaml tool-registry-pr-junk '    tool: "pnpm@10.34.4"
    checksum: npm-registry-integrity
    upstreamPR: TODO-link-to-pull-request
' "$VCHECK_LINE")
printf '%s\n' "$LOCK_LINE" >"$dir/patches/0001-tool.patch"
expect_fail "check-image: a version-only tool whose upstreamPR is neither a link nor none fails rule 24" "rule 24:.*upstreamPR" scripts/check-image.sh "$dir"
dir=$(tool_yaml tool-registry-no-integrity '    tool: "pnpm@10.34.4"
    checksum: npm-registry-integrity
' "$VCHECK_LINE")
expect_fail "check-image: a version-only tool without an upstream PR whose lockfile has no registry integrity fails rule 24" "rule 24:.*integrity" scripts/check-image.sh "$dir"
dir=$(tool_yaml tool-registry-no-vcheck '    tool: "pnpm@10.34.4"
    checksum: npm-registry-integrity
' '# node_modules/pnpm/package.json packageManager, only a comment')
printf '%s\n' "$LOCK_LINE" >"$dir/patches/0001-tool.patch"
expect_fail "check-image: a version-only tool whose version the Containerfile never checks fails rule 24" "rule 24:.*packageManager" scripts/check-image.sh "$dir"
dir=$(mutate tool-on-cve-patch image.yaml 's/^consumers: \[\]/consumers: []/')
mkdir -p "$dir/patches" && : >"$dir/patches/0001-x.patch"
printf 'deviations:\n  - patch: patches/0001-x.patch\n    reason: bump\n    fixes: [CVE-2026-1]\n    tool: "x@1.0.0"\n' >>"$dir/image.yaml"
expect_fail "check-image: only a lockfile deviation may name a tool (rule 24)" "rule 24:.*lockfile" scripts/check-image.sh "$dir"

# ---------------------------------------------------- check-source-dist.sh
# ADR-003 decision 20 (story L.4): an upstream's signed source archive is
# checked against the pinned commit and each bundled dependency against its
# origin. The fixture (tests/fixtures/source-dist) is signed here with a
# throwaway key made for this run; the Hex package comes from a file:// repo
# and erlang.mk's own fetch is stood in for by the fixture's regen/
# (SOURCE_DIST_DEPS), so every case runs offline. The real fetch runs in each
# RabbitMQ build (CI).
SD="$TMP/source-dist"
SDFIX="$FIX/source-dist"
SD_UBI=$(grep '^UBI_IMAGE=' tools.env | cut -d= -f2-)
mkdir -p "$SD/key"
# One key for the run (gpg in the pinned UBI image): its public half and
# fingerprint, and its secret half for signing, both in this run's TMP only.
# shellcheck disable=SC2016 # the container shell's own variables
"${ENGINE:-docker}" run --rm -v "$SD/key:/out" "$SD_UBI" sh -c \
  'export GNUPGHOME=/tmp/g && mkdir -m 700 $GNUPGHOME &&
   gpg --batch --quiet --passphrase "" --quick-generate-key "source-dist test <test@example.org>" ed25519 sign never &&
   gpg --batch --armor --export >/out/test.asc && gpg --batch --armor --export-secret-keys >/out/secret.asc &&
   gpg --batch --with-colons --list-keys | awk -F: "\$1 == \"fpr\" { print \$10; exit }" >/out/fpr' >/dev/null 2>&1 ||
  ko "check-source-dist: could make no throwaway signing key with gpg in $SD_UBI"
SD_FPR=$(cat "$SD/key/fpr" 2>/dev/null || true)
# sd_sign <file>: a detached armoured signature, <file>.asc, by the run's key.
sd_sign() {
  local d f
  d=$(cd "$(dirname "$1")" && pwd) f=$(basename "$1")
  rm -f "$1.asc"
  # shellcheck disable=SC2016 # the container shell's own variables
  "${ENGINE:-docker}" run --rm -v "$SD/key:/key:ro" -v "$d:/a" "$SD_UBI" sh -c \
    'export GNUPGHOME=/tmp/g && mkdir -m 700 $GNUPGHOME && gpg --batch --quiet --import /key/secret.asc &&
     gpg --batch --quiet --pinentry-mode loopback --passphrase "" --armor --detach-sign -o "/a/$1.asc" "/a/$1"' sh "$f" >/dev/null 2>&1
}
sd_sha() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
# sd_case <case> [<shell code before the archive is made> [<shell code after it is signed>]]
# Makes $c: checkout/, tree/demo-1.0/ (the archive's content), gen/ (the
# signed archive), hex/tarballs/, regen/ and img/ (image.yaml, its key and
# artifacts.lock.yaml). The code runs with $c set, before and after.
sd_case() {
  c="$SD/$1"
  rm -rf "$c" && mkdir -p "$c/tree" "$c/gen" "$c/hex/tarballs" "$c/img/keys"
  cp -R "$SDFIX/checkout" "$c/checkout" && cp -R "$SDFIX/archive" "$c/tree/demo-1.0" && cp -R "$SDFIX/regen" "$c/regen"
  (cd "$SDFIX/hex/pkga" && tar -cf "$c/hex/tarballs/pkga-1.0.0.tar" VERSION)
  sed -i.bak "s/@PKGA_SHA@/$(sd_sha "$c/hex/tarballs/pkga-1.0.0.tar")/" "$c/tree/demo-1.0/lock.mk" && rm -f "$c/tree/demo-1.0/lock.mk.bak"
  sed "s/@FPR@/$SD_FPR/" "$SDFIX/image.yaml" >"$c/img/image.yaml"
  cp "$SD/key/test.asc" "$c/img/keys/test.asc"
  eval "${2:-:}"
  (cd "$c/tree" && tar -cJf "$c/gen/demo-1.0.tar.xz" -- *)
  sd_sign "$c/gen/demo-1.0.tar.xz"
  sd_relock
  eval "${3:-:}"
}
sd_relock() { # artifacts.lock.yaml with the sha256 of $c/gen's archive and signature as they are
  printf 'metadata:\n  version: "1.0"\nartifacts:\n' >"$c/img/artifacts.lock.yaml"
  for f in demo-1.0.tar.xz demo-1.0.tar.xz.asc; do
    printf '  - download_url: https://example.org/demo/%s\n    checksum: sha256:%s\n    filename: %s\n' "$f" "$(sd_sha "$c/gen/$f")" "$f" >>"$c/img/artifacts.lock.yaml"
  done
}
sd_run() { # runs check-source-dist.sh on $c, offline
  HEX_REPO="file://$c/hex" SOURCE_DIST_DEPS="$c/regen" scripts/check-source-dist.sh "$c/img" "$c/checkout" "$c/gen" "$c/work" "$c/evidence"
}
sd_case good
expect_pass "check-source-dist: a signed archive equal to its commit outside its generated paths, with every dependency equal to its origin, passes" sd_run
expect_pass "check-source-dist: it writes what it compared to the evidence, and leaves the archive unpacked for the licence gate" \
  bash -c "grep -q 'deps/pkga equals' '$c/evidence/check-source-dist.txt' && [ -f '$c/work/archive/deps/pkga/src/pkga.app.src' ]"
# shellcheck disable=SC2016 # sd_case evals this code later, with $c set
sd_case bad-signature '' 'printf x >>"$c/gen/demo-1.0.tar.xz" && sd_relock'
expect_fail "check-source-dist: an archive its signature does not match fails" "does not verify" sd_run
# shellcheck disable=SC2016 # sd_case evals this code later, with $c set
sd_case other-signer '' 'sed -i.bak "s/fingerprint: .*/fingerprint: 0123456789ABCDEF0123456789ABCDEF01234567/" "$c/img/image.yaml"'
expect_fail "check-source-dist: a good signature by a key that is not the declared fingerprint fails" "not by the declared 0123456789ABCDEF" sd_run
# shellcheck disable=SC2016 # sd_case evals this code later, with $c set
sd_case lock-sha '' 'perl -0pi -e "s/sha256:[a-f0-9]{64}/sha256:$(printf "0%.0s" $(seq 64))/" "$c/img/artifacts.lock.yaml"'
expect_fail "check-source-dist: an archive whose sha256 is not artifacts.lock.yaml's fails" "artifacts.lock.yaml pins" sd_run
# shellcheck disable=SC2016 # sd_case evals this code later, with $c set
sd_case changed-file 'printf -- "-module(demo). %% changed\n" >"$c/checkout/src/demo.erl"'
expect_fail "check-source-dist: a file that differs from the commit's tree fails" "src/demo.erl differs from the commit's tree" sd_run
# shellcheck disable=SC2016 # sd_case evals this code later, with $c set
sd_case added-file 'printf x >"$c/tree/demo-1.0/src/extra.erl"'
expect_fail "check-source-dist: a file the commit's tree does not have fails" "src/extra.erl is in the archive, not in the commit's tree" sd_run
# shellcheck disable=SC2016 # sd_case evals this code later, with $c set
sd_case stale-generated 'printf "      - {path: plugins.mk, reason: not in this archive}\n" >>"$c/img/image.yaml"'
expect_fail "check-source-dist: a declared generated path the archive lacks fails" "generated path 'plugins.mk' matches no file" sd_run
# shellcheck disable=SC2016 # sd_case evals this code later, with $c set
sd_case stray-dep 'rm -r "$c/checkout/deps/own"'
expect_fail "check-source-dist: a deps/ directory in neither the tree nor the lock fails" "deps/own is neither in the commit's tree nor in lock.mk" sd_run
# shellcheck disable=SC2016 # sd_case evals this code later, with $c set
sd_case lock-no-dir 'rm -r "$c/tree/demo-1.0/deps/gitdep"'
expect_fail "check-source-dist: a lock entry with no directory fails (hex_core aside)" "lists gitdep, but the archive has no deps/gitdep" sd_run
# shellcheck disable=SC2016 # sd_case evals this code later, with $c set
sd_case hex-sha 'sed -i.bak "s/^dep_pkga_checksum := .*/dep_pkga_checksum := $(printf "a%.0s" $(seq 64))/" "$c/tree/demo-1.0/lock.mk"'
expect_fail "check-source-dist: a Hex package whose sha256 is not the lock's fails" "pkga-1.0.0 has sha256 .* but lock.mk says" sd_run
# shellcheck disable=SC2016 # sd_case evals this code later, with $c set
sd_case hex-missing '' 'rm "$c/hex/tarballs/pkga-1.0.0.tar"'
expect_fail "check-source-dist: a Hex package it cannot download fails (a check that cannot run fails)" "could not download the Hex package pkga-1.0.0" sd_run
# shellcheck disable=SC2016 # sd_case evals this code later, with $c set
sd_case hex-differs 'printf "{application,pkga,[{vsn,\"6.6.6\"}]}.\n" >"$c/tree/demo-1.0/deps/pkga/src/pkga.app.src"'
expect_fail "check-source-dist: a Hex dependency that differs from what erlang.mk makes of its package fails" "deps/pkga/src/pkga.app.src differs from what erlang.mk makes of pkga" sd_run
# shellcheck disable=SC2016 # sd_case evals this code later, with $c set
sd_case hex-extra 'printf x >"$c/tree/demo-1.0/deps/pkga/src/backdoor.erl"'
expect_fail "check-source-dist: a file in a Hex dependency that its package does not have fails" "deps/pkga/src/backdoor.erl is in the archive, but not in what erlang.mk makes" sd_run
# shellcheck disable=SC2016 # sd_case evals this code later, with $c set
sd_case hex-dropped 'printf x >"$c/regen/pkga/src/needed.erl"'
expect_fail "check-source-dist: a file of the package the archive leaves out, other than what source-dist excludes, fails" "deps/pkga/src/needed.erl is missing from the archive" sd_run
# shellcheck disable=SC2016 # sd_case evals this code later, with $c set
sd_case git-differs 'printf -- "-module(gitdep). %% patched\n" >"$c/tree/demo-1.0/deps/gitdep/src/gitdep.erl"'
expect_fail "check-source-dist: a git dependency that differs from its commit fails" "deps/gitdep/src/gitdep.erl differs from what erlang.mk makes of gitdep" sd_run
# shellcheck disable=SC2016 # sd_case evals this code later, with $c set
sd_case traversal 'mkdir -p "$c/tree/x" && printf x >"$c/tree/x/y"'
expect_fail "check-source-dist: an archive that is not one top directory fails" "exactly one top directory" sd_run

# ------------------------------------------------------- check-hygiene.sh
# Checks applied to every image (ADR-010 layer 4, story T.1 step 3), copied
# from Docker Official Images, Hummingbird and dockle. They work on what
# test-image.sh extracts from the built image, so they are tested on fixtures.
HY="$TMP/hygiene"
hygiene() { # <case> <command that edits the copy, run inside it>
  local dir="$HY/$1"
  rm -rf "$dir" && mkdir -p "$dir" && cp "$FIX/hygiene/good/"* "$dir/"
  (cd "$dir" && eval "$2")
  echo "$dir"
}
expect_pass "check-hygiene: a clean image passes" scripts/check-hygiene.sh "$FIX/hygiene/good"
while IFS='|' read -r name edit pattern; do
  [ -z "$name" ] && continue
  dir=$(hygiene "$name" "$edit")
  expect_fail "check-hygiene: $name fails" "$pattern" scripts/check-hygiene.sh "$dir"
done <<'CASES'
a user given by name|sed -i.bak 's/"User": "1001"/"User": "app"/' config.json|numeric
no user at all|sed -i.bak 's/"User": "1001"/"User": ""/' config.json|numeric
neither an entrypoint nor a command|sed -i.bak 's#"Entrypoint": \["/usr/local/bin/app"\]#"Entrypoint": null#' config.json|entrypoint
a PATH with the current directory in it|sed -i.bak 's#PATH=/usr/local/sbin#PATH=.:/usr/local/sbin#' config.json|PATH
a PATH with an empty entry|sed -i.bak 's#PATH=/usr/local/sbin:#PATH=/usr/local/sbin::#' config.json|PATH
a PATH with a relative entry|sed -i.bak 's#PATH=/usr/local/sbin#PATH=bin:/usr/local/sbin#' config.json|PATH
a password hash in /etc/shadow|printf 'app:$6$salt$hash:19000:0:99999:7:::\n' >>shadow|password
an empty root password|sed -i.bak 's/^root:\*:/root::/' shadow|password
a password hash in /etc/passwd|printf 'app:$1$salt$hash:1001:0::/:/bin/sh\n' >>passwd|password
a setuid file the base image does not have|printf -- '-rwsr-xr-x 0/0 100 2026-11-01 00:00 usr/local/bin/helper\n' >>files.txt|setuid.*usr/local/bin/helper
a setgid file the base image does not have|printf -- '-rwxr-sr-x 0/0 100 2026-11-01 00:00 usr/local/bin/helper\n' >>files.txt|setuid.*usr/local/bin/helper
a git directory left in the image|printf -- '-rw-r--r-- 0/0 100 2026-11-01 00:00 src/.git/config\n' >>files.txt|left behind.*\.git
build leftovers in /tmp|printf -- '-rw-r--r-- 0/0 100 2026-11-01 00:00 tmp/hermeto.env\n' >>files.txt|left behind.*tmp/hermeto.env
a missing file listing|rm files.txt|files.txt
CASES
dir=$(hygiene command-only "sed -i.bak 's|\"Entrypoint\": \\[\"/usr/local/bin/app\"\\]|\"Entrypoint\": null, \"Cmd\": [\"app\", \"serve\"]|' config.json")
expect_pass "check-hygiene: a command without an entrypoint passes" scripts/check-hygiene.sh "$dir"
dir=$(hygiene shadow-absent 'rm shadow')
expect_pass "check-hygiene: an image with no /etc/shadow passes" scripts/check-hygiene.sh "$dir"
dir=$(hygiene base-setuid 'printf "%s\n" "-rwsr-xr-x 0/0 100 2026-11-01 00:00 usr/bin/mount" >>files.txt; printf "usr/bin/mount\n" >>base-setuid.txt')
expect_pass "check-hygiene: a setuid file that comes with the base image passes" scripts/check-hygiene.sh "$dir"

# -------------------------------------------------------- check-parity.sh
# Ours against upstream's published image (story T.2, SA-10157): a chart
# written for upstream's image calls its entrypoint and its paths (SA-10156:
# openbao-helm runs /usr/local/bin/docker-entrypoint.sh). The fixture: upstream
# Alpine-like (BSD tar listing, user by name), ours UBI-like (GNU tar listing,
# /bin a link to usr/bin), the entrypoint and user differences recorded.
# Ours runs as 1002 there: 1001, the factory's user, needs no record.
PA="$TMP/parity"
parity() { # <case> <command that edits the copy, run inside it>
  local dir="$PA/$1"
  rm -rf "$dir" && mkdir -p "$dir" && cp -R "$FIX/parity/good/." "$dir/"
  (cd "$dir" && eval "$2")
  echo "$dir"
}
# It also shows what is not compared: distribution tools (busybox, scanelf)
# and a link not named like the project's binaries (vault), which ours lacks,
# and a configuration file named in the command.
expect_pass "check-parity: ours with every difference recorded passes" scripts/check-parity.sh --compare "$FIX/parity/good"
while IFS='|' read -r name edit pattern; do
  [ -z "$name" ] && continue
  dir=$(parity "$name" "$edit")
  expect_fail "check-parity: $name fails" "$pattern" scripts/check-parity.sh --compare "$dir"
done <<'CASES'
ours lacks upstream's entrypoint script (SA-10156)|sed -i.bak '/docker-entrypoint.sh/d' ours/files.txt|/usr/local/bin/docker-entrypoint.sh differs
ours lacks the project's binary at /bin (no /bin link)|sed -i.bak '/ bin -> usr.bin/d' ours/files.txt|/bin/app differs
ours lacks an executable at the top of the filesystem|sed -i.bak '/app-helper/d' ours/files.txt|/app-helper differs
an unrecorded difference in the command|sed -i.bak 's#"Cmd": \["server"#"Cmd": ["serve"#' ours/config.json|cmd differs
an unrecorded difference in the entrypoint|jq 'del(.parity[0])' image.json >x && mv x image.json|entrypoint differs
an unrecorded difference in the user|jq 'del(.parity[1])' image.json >x && mv x image.json|user differs
a record of a difference that is not there|jq '.parity += [{"difference": "cmd", "reason": "r"}]' image.json >x && mv x image.json|cmd. is recorded.*remove the record
a record without a reason|jq '.parity[0].reason = " "' image.json >x && mv x image.json|has no reason
a user name that is not in /etc/passwd|sed -i.bak 's/^app:/other:/' upstream/passwd|cannot tell the user
a missing listing|rm ours/files.txt|files.txt is missing
ours lacks upstream's entrypoint, listed with a leading slash as in a ko image|printf -- '-r-xr-xr-x 0/0 100 1970-01-01 00:00 /ko-app/app\n' >>upstream/files.txt; jq '.Entrypoint = ["/ko-app/app"]' upstream/config.json >x && mv x upstream/config.json|/ko-app/app differs
CASES
dir=$(parity same-program 'printf "{\"User\": \"1002\", \"Entrypoint\": [\"/opt/app/docker-entrypoint.sh\"], \"Cmd\": [\"server\", \"/etc/app/config.yaml\"]}" >ours/config.json; jq "del(.parity[0])" image.json >x && mv x image.json')
expect_pass "check-parity: the same program at another path is the same entrypoint" scripts/check-parity.sh --compare "$dir"
dir=$(parity factory-user 'sed -i.bak "s/\"User\": \"1002\"/\"User\": \"1001\"/" ours/config.json; jq "del(.parity[1])" image.json >x && mv x image.json')
expect_pass "check-parity: our user 1001 needs no record" scripts/check-parity.sh --compare "$dir"
dir=$(parity same-user 'sed -i.bak "s/\"User\": \"1002\"/\"User\": \"100:0\"/" ours/config.json; jq "del(.parity[1])" image.json >x && mv x image.json')
expect_pass "check-parity: the same user, by name upstream and by number in ours, passes" scripts/check-parity.sh --compare "$dir"
# Without an upstream image to compare with, image.yaml must say why.
pimage() { # <case> <sed expression on image.yaml>
  local dir
  dir=$(mutate "parity-$1" image.yaml "$2")
  echo "$dir"
}
# Reading an image: an export that breaks off fails, with the reason, after
# one more try; it is never compared as if the image were small.
cat >"$PA/engine" <<'ENGINE'
#!/usr/bin/env bash
# A stand-in engine: no local images; crane answers a digest and a config,
# and every export breaks off. Anything else (yq) goes to the real engine.
case " $* " in
  *" image inspect "*) exit 1 ;;
  *" digest "*) echo "sha256:$(printf '0%.0s' $(seq 64))" ;;
  *" config "*) echo '{"config": {"User": "1001"}}' ;;
  *" export "*) printf 'not a whole tar'; exit 1 ;;
  *) exec "${REAL_ENGINE:-docker}" "$@" ;;
esac
ENGINE
chmod +x "$PA/engine"
dir=$(pimage export-breaks 's/^  image: .*/  image: example.com\/example:{version}/')
expect_fail "check-parity: an image whose download breaks off fails, and says so" "could not read the image" env REAL_ENGINE="${ENGINE:-docker}" ENGINE="$PA/engine" scripts/check-parity.sh example/ref:1 "$dir"
dir=$(pimage no-image '/^  image: /d')
expect_fail "check-parity: no upstream image and no reason fails" "names no upstream image" scripts/check-parity.sh example/ref:1 "$dir"
dir=$(pimage no-image-why 's/^  image: .*/  noImage: upstream publishes binaries only/')
expect_pass "check-parity: no upstream image, with the reason, passes" scripts/check-parity.sh example/ref:1 "$dir"
# Upstream's image of our exact version is not published yet (SA-10738:
# haproxy 3.4.11 was released a day before Docker Hub had its image). Only the
# registry saying the tag is unknown lets the check compare with upstream's
# newest earlier patch of the same major.minor line, and it says so with a
# WARN line; any other failure to read, or no image of that line, fails.
mkdir -p "$PA/root" && printf 'x' >"$PA/root/app" && chmod +x "$PA/root/app"
cat >"$PA/engine-tags" <<'ENGINE'
#!/usr/bin/env bash
# A stand-in engine: no local images; crane knows the tags in STUB_TAGS (one
# per line), answers MANIFEST_UNKNOWN for any other tag, or a network error
# for everything with STUB_NET=digest (or for listing only, STUB_NET=ls).
# Both images are the same small one. Anything else (yq) goes to the real engine.
args=" $* "
case "$args" in
  *" image inspect "*) exit 1 ;;
  *" digest "*)
    [ "${STUB_NET:-}" != digest ] || { echo 'Get "https://example.com/v2/": dial tcp: lookup example.com: no such host' >&2; exit 1; }
    tag=${args##*:}; tag=${tag% }
    if printf '%s\n' "$STUB_TAGS" | grep -qxF -- "$tag"; then echo "sha256:$(printf '1%.0s' $(seq 64))"; exit 0; fi
    echo "MANIFEST_UNKNOWN: manifest unknown; unknown tag=$tag" >&2; exit 1 ;;
  *" ls "*)
    [ "${STUB_NET:-}" != ls ] || { echo 'Get "https://example.com/v2/": dial tcp: i/o timeout' >&2; exit 1; }
    printf '%s\n' "$STUB_TAGS" ;;
  *" config "*) echo '{"config": {"User": "1001", "Entrypoint": ["/app"]}}' ;;
  *" export "*) tar -cf - -C "$STUB_ROOT" . ;;
  *) exec "${REAL_ENGINE:-docker}" "$@" ;;
esac
ENGINE
chmod +x "$PA/engine-tags"
dir=$(pimage lags 's/^  image: .*/  image: example.com\/example:{version}/; /^parity:/,/^    reason:/d')
parity_lag() { # <tags> [<STUB_NET>]: check-parity on v1.2.3 against them
  env REAL_ENGINE="${ENGINE:-docker}" ENGINE="$PA/engine-tags" STUB_ROOT="$PA/root" STUB_TAGS="$1" STUB_NET="${2:-}" \
    scripts/check-parity.sh example/ref:1 "$dir"
}
parity_lag_says() { # <pattern> <tags>: passes, and says <pattern>
  local out
  out=$(parity_lag "$2" 2>&1) || { printf '%s\n' "$out"; return 1; }
  grep -Eq -- "$1" <<<"$out" || { printf 'no /%s/ in:\n%s\n' "$1" "$out"; return 1; }
}
expect_pass "check-parity: upstream's exact version published is compared with as before" \
  parity_lag_says '^--- parity with upstream.s image example.com/example:1\.2\.3,' "$(printf '1.2.2\n1.2.3\n')"
expect_pass "check-parity: the exact version not published yet, the newest earlier patch of its line is compared with, and it says so" \
  parity_lag_says "^WARN - parity: compared with upstream's example.com/example:1\.2\.2, not 1\.2\.3: upstream has not published 1\.2\.3 yet" \
  "$(printf '1.1.9\n1.2.1\n1.2.2\n1.2.2-alpine\n1.2.10-rc1\n1.3.0\nlatest\n')"
expect_pass "check-parity: a later patch than ours is never compared with" \
  parity_lag_says "compared with upstream's example.com/example:1\.2\.1, not 1\.2\.3" "$(printf '1.2.1\n1.2.4\n')"
expect_fail "check-parity: the exact version not published, and only other minor lines, fails" \
  "could not read upstream's image example.com/example:1\.2\.3.*no earlier image of the 1\.2 line" parity_lag "$(printf '1.1.9\n1.3.0\n1.2.3-alpine\n')"
expect_fail "check-parity: a registry that cannot be reached fails, with no fallback" \
  "could not read upstream's image example.com/example:1\.2\.3" parity_lag "$(printf '1.2.2\n')" digest
expect_fail "check-parity: upstream's tags that cannot be listed fail, with no fallback" \
  "could not list upstream's tags" parity_lag "$(printf '1.2.2\n')" ls
# Upstream's image read from our mirror (SA-10785, story T.4). public.ecr.aws
# limits anonymous downloads per source IP, and GitHub's shared runners use
# that allowance up ("TOOMANYREQUESTS: Data limit exceeded"). A copy of
# upstream's exact digest in our registry is read instead: the digest is
# asked of upstream (no image data), the image is read from the copy, by that
# digest, and the check says which it read. A copy whose digest differs is
# refused; no copy, upstream is read as before. The stand-in crane logs every
# read of a config or a file listing to STUB_LOG.
cat >"$PA/engine-mirror" <<'ENGINE'
#!/usr/bin/env bash
# A stand-in engine: no local images. Upstream is example.com/example, its tag
# 1.2.3 at digest 1...1. The mirror (mirror.example/m) answers for that digest
# with STUB_MIRROR: same (the same digest), other (another digest) or none
# (MANIFEST_UNKNOWN). copy is logged and succeeds. Anything else (yq) goes to
# the real engine.
args=" $* "
d1="sha256:$(printf '1%.0s' $(seq 64))"
d2="sha256:$(printf '2%.0s' $(seq 64))"
case "$args" in
  *" image inspect "*) exit 1 ;;
  *" digest mirror.example/"*)
    case "${STUB_MIRROR:-none}" in
      same) echo "$d1" ;;
      other) echo "$d2" ;;
      *) echo "MANIFEST_UNKNOWN: manifest unknown" >&2; exit 1 ;;
    esac ;;
  *" digest example.com/example:1.2.3 "*) echo "$d1" ;;
  *" digest "*) echo "MANIFEST_UNKNOWN: manifest unknown" >&2; exit 1 ;;
  *" copy "*) echo "copy ${args#* copy }" >>"$STUB_LOG" ;;
  *" config "*) echo "config ${args##* }" >>"$STUB_LOG"; echo '{"config": {"User": "1001", "Entrypoint": ["/app"]}}' ;;
  *" export "*) echo "export ${args#* export }" >>"$STUB_LOG"; tar -cf - -C "$STUB_ROOT" . ;;
  *) exec "${REAL_ENGINE:-docker}" "$@" ;;
esac
ENGINE
chmod +x "$PA/engine-mirror"
D1="sha256:$(printf '1%.0s' $(seq 64))"
parity_mirror() { # <STUB_MIRROR> <pattern the output must match> <pattern the log must not match, or "">
  local out log="$PA/mirror-$1.log"
  : >"$log"
  out=$(env REAL_ENGINE="${ENGINE:-docker}" ENGINE="$PA/engine-mirror" STUB_ROOT="$PA/root" STUB_MIRROR="$1" \
    STUB_LOG="$log" UPSTREAM_MIRROR=mirror.example/m scripts/check-parity.sh example/ref:1 "$dir" 2>&1) || {
    printf '%s\n' "$out"
    return 1
  }
  grep -Eq -- "$2" <<<"$out" || { printf 'no /%s/ in:\n%s\n' "$2" "$out"; return 1; }
  [ -z "$3" ] || ! grep -Eq -- "$3" "$log" || { printf 'the log matches /%s/:\n' "$3"; cat "$log"; return 1; }
  grep -q . "$log" || { echo "nothing was read"; return 1; }
}
expect_pass "check-parity: a mirror copy of upstream's exact digest is read, upstream's image is not, and it says so" \
  parity_mirror same "^--- parity: upstream's image read from our mirror mirror\.example/m/example@$D1, the same digest as upstream's example\.com/example:1\.2\.3" ' example\.com/example'
expect_fail "check-parity: a mirror copy whose digest differs from upstream's is refused, and the check fails" \
  "FAIL - parity: our mirror's copy mirror\.example/m/example@$D1 has digest sha256:2+, not upstream's" parity_mirror other '' ''
expect_pass "check-parity: with no mirror copy, upstream's image is read, and it says so" \
  parity_mirror none "^--- parity: upstream's image read from upstream, example\.com/example@$D1: no copy in our mirror" ''
# mirror-upstream.sh fills the mirror: by digest only, never by a tag alone.
mirror_copy() { # <argument>: mirror-upstream.sh on it, with the stand-in crane
  local log="$PA/mirror-copy.log"
  : >"$log"
  env REAL_ENGINE="${ENGINE:-docker}" ENGINE="$PA/engine-mirror" STUB_MIRROR=same STUB_LOG="$log" \
    UPSTREAM_MIRROR=mirror.example/m scripts/mirror-upstream.sh "$1" || return 1
  grep -qxF -- "copy example.com/example@$D1 mirror.example/m/example@$D1 " "$log" || {
    echo "not copied by digest:"
    cat "$log"
    return 1
  }
}
expect_pass "mirror-upstream: an image directory's upstream image is copied by its digest, to the same digest" mirror_copy "$dir"
expect_pass "mirror-upstream: a reference by digest is copied to the same digest" mirror_copy "example.com/example@$D1"
expect_fail "mirror-upstream: a reference without a digest is refused" "by digest" mirror_copy "example.com/example:1.2.3"
# A tool pin of tools.env (SA-11043): the OpenShift runner's anonymous Docker
# Hub pulls are refused with 429, so its Docker Hub tools (helm, bats) are
# taken from our mirror. The pin's digest is mirrored, its tag dropped.
printf 'EXAMPLE_IMAGE=example.com/example:1.2.3@%s\n' "$D1" >"$PA/tools-mirror.env"
expect_pass "mirror-upstream: a tools.env pin's name mirrors its digest, its tag dropped (SA-11043)" \
  env MIRROR_TOOLS_ENV="$PA/tools-mirror.env" bash -c "$(declare -f mirror_copy); PA='$PA' D1='$D1'; mirror_copy EXAMPLE_IMAGE"
expect_fail "mirror-upstream: a tools.env name that is not pinned there is refused" "not pinned" \
  env MIRROR_TOOLS_ENV="$PA/tools-mirror.env" scripts/mirror-upstream.sh NOT_THERE_IMAGE
# tool_ref (scripts/lib.sh): on the OpenShift runner (TOOLS_FROM_MIRROR=1),
# a Docker Hub tool comes from our mirror's copy of the same digest, when the
# mirror has it; otherwise, and everywhere else, from the pin itself.
cat >"$PA/engine-toolref" <<'ENGINE'
#!/usr/bin/env bash
echo "$*" >>"$STUB_LOG"
case "$* " in
  "pull -q mirror.example/m/helm@"*) [ "${STUB_HAS:-}" = 1 ] || { echo "manifest unknown" >&2; exit 1; } ;;
  *) exit 1 ;;
esac
ENGINE
chmod +x "$PA/engine-toolref"
toolref() { # [VAR=value...] <ref>: tool_ref's answer, and the engine calls in $PA/toolref.log
  local ref=${*: -1}
  : >"$PA/toolref.log"
  # shellcheck disable=SC2016 # expanded by the inner bash, not here
  env ENGINE="$PA/engine-toolref" STUB_LOG="$PA/toolref.log" UPSTREAM_MIRROR=mirror.example/m "${@:1:$#-1}" \
    bash -c '. scripts/lib.sh; tool_ref "$0"' "$ref" 2>"$PA/toolref.err"
}
HELM_REF="docker.io/alpine/helm:3.22.1@$D1"
tr_mirror() { [ "$(toolref TOOLS_FROM_MIRROR=1 STUB_HAS=1 "$HELM_REF")" = "mirror.example/m/helm@$D1" ]; }
expect_pass "tool_ref: on the OpenShift runner a Docker Hub tool comes from the mirror's copy of its digest (SA-11043)" tr_mirror
tr_fallback() {
  [ "$(toolref TOOLS_FROM_MIRROR=1 "$HELM_REF")" = "$HELM_REF" ] && grep -q 'not in our mirror' "$PA/toolref.err"
}
expect_pass "tool_ref: ... not yet in the mirror, the pin itself, and it says so" tr_fallback
tr_elsewhere() { [ "$(toolref "$HELM_REF")" = "$HELM_REF" ] && [ ! -s "$PA/toolref.log" ]; }
expect_pass "tool_ref: anywhere else the pin itself, with nothing pulled" tr_elsewhere
tr_not_hub() { [ "$(toolref TOOLS_FROM_MIRROR=1 "registry.k8s.io/kubectl:v1@$D1")" = "registry.k8s.io/kubectl:v1@$D1" ] && [ ! -s "$PA/toolref.log" ]; }
expect_pass "tool_ref: a tool from another registry is taken from it, the mirror not asked" tr_not_hub
# A here-string, not job_block | grep -q: under pipefail grep's early exit
# at its match would kill job_block (SIGPIPE) and fail the case (SA-10862).
os_tools_mirror() { local b; b=$(job_block ".github/workflows/$1" openshift); grep -qE '^      TOOLS_FROM_MIRROR: "1"$' <<<"$b"; }
expect_pass "retest: the OpenShift re-test takes Docker Hub tools from our mirror (SA-11043)" os_tools_mirror retest.yaml
expect_pass "build-certify: the publish run's OpenShift job does too (SA-11043)" os_tools_mirror build-certify.yaml
# A registry that rate-limits anonymous reads (SA-10785: public.ecr.aws
# answered "TOOMANYREQUESTS: Data limit exceeded" to every image job of the
# PRs that rebuilt all images). Only a rate-limit answer is waited out, with
# a growing pause (PARITY_BACKOFF, seconds; zeros here so the tests are fast);
# after the last wait it fails and says so. Any other error is not waited on.
cat >"$PA/engine-busy" <<'ENGINE'
#!/usr/bin/env bash
# A stand-in engine: no local images; crane's STUB_ON subcommand (config or
# digest) on upstream's image (example.com/...) answers STUB_ERR for its first
# STUB_FAILS calls (all, with STUB_FAILS=always), then as the registry would;
# ours (example/ref:1) always reads. Each failing-side call is counted,
# a line in STUB_COUNT. Our mirror (mirror.example/m, story T.4) has no copy,
# so upstream's registry is read. Anything else (yq) goes to the real engine.
args=" $* "
case "$args" in
  *" image inspect "*) exit 1 ;;
  *" digest mirror.example/"*) echo "MANIFEST_UNKNOWN: manifest unknown" >&2; exit 1 ;;
  *" $STUB_ON "*"example.com/"*)
    echo x >>"$STUB_COUNT"
    n=$(wc -l <"$STUB_COUNT")
    if [ "$STUB_FAILS" = always ] || [ "$n" -le "$STUB_FAILS" ]; then echo "$STUB_ERR" >&2; exit 1; fi ;;
esac
case "$args" in
  *" digest "*) echo "sha256:$(printf '1%.0s' $(seq 64))" ;;
  *" config "*) echo '{"config": {"User": "1001", "Entrypoint": ["/app"]}}' ;;
  *" export "*) tar -cf - -C "$STUB_ROOT" . ;;
  *) exec "${REAL_ENGINE:-docker}" "$@" ;;
esac
ENGINE
chmod +x "$PA/engine-busy"
TOOMANY='GET https://example.com/v2/example/manifests/sha256:1111: TOOMANYREQUESTS: Data limit exceeded'
HTTP429='GET https://example.com/v2/example/manifests/sha256:1111: unexpected status code 429 Too Many Requests: Too Many Requests'
parity_busy() { # <on> <fails> <error> <backoff> <attempts>: check-parity against engine-busy; then exactly <attempts> calls of <on>
  local count="$PA/busy.count" rc=0 n
  rm -f "$count"
  env REAL_ENGINE="${ENGINE:-docker}" ENGINE="$PA/engine-busy" STUB_ROOT="$PA/root" STUB_ON="$1" STUB_FAILS="$2" \
    UPSTREAM_MIRROR=mirror.example/m STUB_ERR="$3" STUB_COUNT="$count" PARITY_BACKOFF="$4" scripts/check-parity.sh example/ref:1 "$dir" || rc=$?
  n=$(wc -l <"$count" | tr -d ' ')
  [ "$n" = "$5" ] || { echo "parity_busy: $n calls of $1, not $5"; return 1; }
  return "$rc"
}
parity_busy_says() { # <pattern> <args of parity_busy...>: passes, and says <pattern>
  local pattern=$1 out
  shift
  out=$(parity_busy "$@" 2>&1) || { printf '%s\n' "$out"; return 1; }
  grep -Eq -- "$pattern" <<<"$out" || { printf 'no /%s/ in:\n%s\n' "$pattern" "$out"; return 1; }
}
expect_pass "check-parity: a registry that answers TOOMANYREQUESTS three times is waited out, and each wait is said" \
  parity_busy_says 'parity: .*rate-limited.*waiting 0s' config 3 "$TOOMANY" "0 0 0 0" 4
expect_pass "check-parity: a registry that answers HTTP 429 is waited out" \
  parity_busy config 2 "$HTTP429" "0 0 0 0" 3
expect_pass "check-parity: Docker Hub's pull rate limit (lower case) is waited out" \
  parity_busy config 2 'toomanyrequests: You have reached your pull rate limit. You may increase the limit by authenticating and upgrading' "0 0" 3
expect_pass "check-parity: a rate-limited digest is waited out" \
  parity_busy digest 2 "$TOOMANY" "0 0 0 0" 3
expect_fail "check-parity: a registry that rate-limits every try fails, says so and how long it waited" \
  "FAIL - parity: could not read the image .*\(upstream\): the registry rate-limited every try, after waiting 1s in all" \
  parity_busy config always "$TOOMANY" "0 1" 3
expect_fail "check-parity: a rate-limited digest on every try fails, and says so" \
  "FAIL - parity: could not read upstream's image .*: the registry rate-limited every try, after waiting 0s in all" \
  parity_busy digest always "$TOOMANY" "0 0" 3
# Any other error is no rate limit: no wait, however long PARITY_BACKOFF is
# (one call more would mean a wait); a read keeps its one quick try more.
expect_fail "check-parity: MANIFEST_UNKNOWN reading the image is not waited on" "could not read the image .*\(upstream\), twice" \
  parity_busy config always 'MANIFEST_UNKNOWN: manifest unknown' "600 600" 2
expect_fail "check-parity: a 404 for the digest is not waited on" "could not read upstream's image example.com/example:1\.2\.3$" \
  parity_busy digest always 'GET https://example.com/v2/example/manifests/1.2.3: unexpected status code 404 Not Found' "600 600" 1

# ------------------------------------------------------- chart-test.sh
# Story T.3: the image in each Helm chart it declares, through smoke-test.sh.
# No cluster here: a stand-in smoke test, helm and kubectl show what reaches
# them; the cluster runs are the images' own (smoke-kind.sh, smoke-openshift.sh).
CHT="$TMP/chart-test"
mkdir -p "$CHT/bin"
# The post-renderer: every pod template gets the no-internet label and init
# container, and on kind the arbitrary UID in group 0; nothing else changes.
ct_manifest='apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: x
spec:
  template:
    spec:
      containers:
      - name: c
        image: i
---
apiVersion: v1
kind: Service
metadata:
  name: s'
ct_render() { printf '%s\n' "$ct_manifest" | TEST_NO_INTERNET_INIT='{"name":"wait-for-no-internet","image":"ubi"}' TEST_RUN_AS_USER="$1" scripts/chart-postrender.sh; }
ct_has() { # <uid> <yq expression that must print true>
  [ "$(ct_render "$1" | "${ENGINE:-docker}" run --rm -i "$(grep '^YQ_IMAGE=' tools.env | cut -d= -f2-)" ea "$2")" = true ]
}
expect_pass "chart-postrender: a pod template gets the no-internet label" ct_has 1000680000 '[select(.kind == "StatefulSet") | .spec.template.metadata.labels."stakater.com/no-internet"] | .[0] == "true"'
expect_pass "chart-postrender: and the no-internet init container, first" ct_has 1000680000 '[select(.kind == "StatefulSet") | .spec.template.spec.initContainers[0].name] | .[0] == "wait-for-no-internet"'
expect_pass "chart-postrender: and the arbitrary UID in group 0 on kind" ct_has 1000680000 '[select(.kind == "StatefulSet") | .spec.template.spec.securityContext | ((.runAsUser == 1000680000) and (.runAsGroup == 0))] | .[0]'
# fsGroup as well, and for the same reason OpenShift assigns one: a secret
# volume is owned by root and charts mount it 0400, so without fsGroup the
# kubelet never adds group read and a non-root pod cannot read its own
# credentials. It starts, fails, and the install times out saying nothing.
expect_pass "chart-postrender: and the fsGroup on kind, so a 0400 secret volume is readable" ct_has 1000680000 '[select(.kind == "StatefulSet") | .spec.template.spec.securityContext.fsGroup == 1000680000] | .[0]'
expect_pass "chart-postrender: on OpenShift (no UID given) no fsGroup is set either" ct_has '' '[select(.kind == "StatefulSet") | .spec.template.spec.securityContext.fsGroup == null] | .[0]'
expect_pass "chart-postrender: on OpenShift (no UID given) the cluster's UID is left to it" ct_has '' '[select(.kind == "StatefulSet") | .spec.template.spec.securityContext.runAsUser == null] | .[0]'
expect_pass "chart-postrender: a Service is left alone" ct_has 1000680000 '[select(.kind == "Service") | .metadata.labels == null] | .[0]'

# chart-test.sh: what reaches the smoke test, per chart.
ct_image() { # <case> <yaml appended after the good fixture without its charts>
  local dir
  dir=$(mutate "ct-$1" image.yaml 's/^consumers: \[\]/consumers: []/')
  awk '/^charts:/ { skip = 1; next } skip && /^[^ ]/ { skip = 0 } !skip' "$dir/image.yaml" >"$dir/image.yaml.new" && mv "$dir/image.yaml.new" "$dir/image.yaml"
  printf '%b' "$2" >>"$dir/image.yaml"
  echo "$dir"
}
cat >"$CHT/smoke" <<'STUB'
#!/usr/bin/env bash
echo "smoke $1 deploy=$(basename "$SMOKE_DEPLOY") cleanup=$(basename "$SMOKE_CLEANUP") chart=$CHART_NAME pod=$SMOKE_TEST_POD"
STUB
chmod +x "$CHT/smoke"
ct() { SMOKE_TEST="$CHT/smoke" HELM=/bin/echo scripts/chart-test.sh "$@"; }
ct_says() { # <image dir> <pattern the output must have>
  local out
  out=$(ct example/ref:1 "$1") && grep -q -- "$2" <<<"$out"
}
dir=$(ct_image waived 'chartsWaiver:\n  reason: declares its charts later\n  until: 2026-12-20\n')
expect_pass "chart-test: an image with a charts waiver says so and passes" ct_says "$dir" '^skip - chart test: image-good declares no chart yet'
# coveredBy (rule 36): another image's entry runs the scenario; this one says so and is not run.
dir=$(ct_image covered 'charts:\n  - name: via-host\n    coveredBy: images/host#scenario\n')
expect_pass "chart-test: a chart entry covered by another image's scenario says so and is not run" ct_says "$dir" '^skip - chart test: via-host is covered by images/host#scenario'
dir=$(ct_image bare '')
expect_fail "chart-test: an image with no chart and no waiver fails" "declares no chart and has no chartsWaiver" ct example/ref:1 "$dir"
dir=$(ct_image two 'charts:\n  - name: one\n    source: deploy/helm/one\n    version: 1.0.0\n    image:\n      repository: image.repository\n    testPod: "{release}-0"\n  - name: two\n    source: deploy/helm/two\n    version: 2.0.0\n    image:\n      reference: image\n')
expect_pass "chart-test: each chart runs the smoke test with the chart deploy step" ct_says "$dir" 'smoke example/ref:1 deploy=chart-deploy.sh cleanup=chart-cleanup.sh chart=one pod=ct-one-0'
expect_pass "chart-test: ... the second chart too" ct_says "$dir" 'chart=two pod=$'
expect_fail "chart-test: an unknown chart name is refused" "no chart named three" ct example/ref:1 "$dir" three
dir=$(ct_image local-says 'charts:\n  - name: one\n    local: charts/one/chart\n    version: 0.1.0\n    image:\n      reference: image\n')
expect_pass "chart-test: a local chart says it comes from this repository, not from the upstream source" ct_says "$dir" 'chart 0.1.0 from this repository, charts/one/chart'

# chart-deploy.sh: the chart is the pinned one, or nothing is installed.
cat >"$CHT/bin/helm" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  pull)
    d=""
    while [ $# -gt 0 ]; do [ "$1" = --destination ] && d=$2; shift; done
    printf 'chart archive' >"$d/example-1.2.3.tgz"
    # What helm pull of an OCI chart prints: the manifest's digest.
    [ -z "${CHT_PULL_DIGEST:-}" ] || echo "Digest: $CHT_PULL_DIGEST"
    ;;
  install | upgrade)
    printf '%s\n' "$@" >"${CT_HELM_ARGS:?}"
    printf '%s\n' "$@" >"$CT_HELM_ARGS.$1"
    [ -z "${CT_HELM_LOG:-}" ] || echo "$1 $3" >>"$CT_HELM_LOG"
    ;;
  test) exit 0 ;;
esac
STUB
cat >"$CHT/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
case "$*" in *' wait pod '*) [ -z "${CHT_NOT_READY:-}${CHT_TERMINATING:-}" ] || exit 1; exit 0 ;; esac
case "$*" in 'get --raw /apis/route.openshift.io/v1') [ -n "${CHT_OPENSHIFT:-}" ] || exit 1; echo '{}'; exit 0 ;; esac
ready=True
[ -z "${CHT_NOT_READY:-}" ] || ready=False
cond="\"status\":{\"conditions\":[{\"type\":\"Ready\",\"status\":\"$ready\"}]}"
also=""
[ -z "${CHT_ALSO:-}" ] || also=",{\"metadata\":{},\"spec\":{\"containers\":[{\"image\":\"$CHT_ALSO\"}]},$cond}"
# CHT_TERMINATING: an old ReplicaSet's pod, being deleted, never Ready.
[ -z "${CHT_TERMINATING:-}" ] || also="$also,{\"metadata\":{\"deletionTimestamp\":\"2027-01-02T00:00:00Z\"},\"spec\":{\"containers\":[{\"image\":\"old:1\"}]},\"status\":{\"conditions\":[{\"type\":\"Ready\",\"status\":\"False\"}]}}"
# The pod runs what the chart renders: registry/repository:tag, as a chart
# like openbao-helm does, when helm was given them; else the image under test.
image=$TEST_IMAGE
a() { sed -n "s/^server\.image\.$1=//p" "${CT_HELM_ARGS:?}" 2>/dev/null; }
[ -z "$(a registry)" ] || image="$(a registry)/$(a repository):$(a tag)"
printf '{"items":[{"metadata":{},"spec":{"containers":[{"image":"%s"}]},%s}%s]}\n' "$image" "$cond" "$also"
STUB
chmod +x "$CHT/bin/helm" "$CHT/bin/kubectl"
ct_deploy() { # <image dir> <chart name>
  PATH="$CHT/bin:$PATH" HELM="$CHT/bin/helm" CT_HELM_ARGS="$CHT/args" TEST_NAMESPACE=ns TEST_IMAGE=registry.example.com/team/app:1.2.3@sha256:abc \
    CHART_IMAGE_DIR="$1" CHART_NAME="$2" TEST_SOURCE="$CHT/src" scripts/chart-deploy.sh
}
ct_deploy_upstream() { CHT_ALSO=example.com/example:1.2.3 ct_deploy "$@"; }
ct_deploy_not_ready() { CHT_NOT_READY=1 TEST_TIMEOUT=2 ct_deploy "$@"; }
ct_deploy_terminating() { CHT_TERMINATING=1 ct_deploy "$@"; }
good_digest="sha256:$(printf 'chart archive' | if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi | cut -d' ' -f1)"
dir=$(ct_image oci "charts:\n  - name: app\n    chart: oci://registry.example.com/charts/app\n    version: 1.2.3\n    digest: $good_digest\n    image:\n      registry: server.image.registry\n      repository: server.image.repository\n      tag: server.image.tag\n")
expect_pass "chart-deploy: a chart whose archive matches its pinned digest installs, and a pod runs the image under test" ct_deploy "$dir" app
expect_pass "chart-deploy: the image is split into the chart's registry, repository and tag (with the digest)" sh -c "grep -qx 'server.image.registry=registry.example.com' $CHT/args && grep -qx 'server.image.repository=team/app' $CHT/args && grep -qx 'server.image.tag=1.2.3@sha256:abc' $CHT/args"
expect_pass "chart-deploy: through the post-renderer" grep -qx -- '--post-renderer' "$CHT/args"
# openshiftValues (story C.4): a second values file, only on OpenShift.
dir=$(ct_image oci-ov "charts:\n  - name: app\n    chart: oci://registry.example.com/charts/app\n    version: 1.2.3\n    digest: $good_digest\n    openshiftValues: os.yaml\n    image:\n      registry: server.image.registry\n      repository: server.image.repository\n      tag: server.image.tag\n")
: >"$dir/os.yaml"
expect_pass "chart-deploy: openshiftValues is added where the Route API is served" \
  bash -c "$(declare -f ct_deploy); CHT='$CHT'; CHT_OPENSHIFT=1 ct_deploy '$dir' app >/dev/null && grep -qx '$dir/os.yaml' '$CHT/args'"
expect_pass "chart-deploy: ... and left out, saying so, where it is not (kind)" \
  bash -c "$(declare -f ct_deploy); CHT='$CHT'; out=\$(ct_deploy '$dir' app) && ! grep -qx '$dir/os.yaml' '$CHT/args' && grep -q 'serves no Route API' <<<\"\$out\""
# PR #1070's run: after an upgrade a pod of the old ReplicaSet, being
# deleted and never Ready, failed the readiness wait with every live pod Ready.
expect_pass "chart-deploy: a pod being deleted (an upgrade's old ReplicaSet) does not fail the readiness wait" ct_deploy_terminating "$dir" app
# Issue #542: on OpenShift the published image is tested by digest alone. The
# chart renders <name>:<tag>@<digest>, so that exact string is the image under
# test: chart-test.sh hands it to the smoke test, which looks for it in the pods
# and swaps it for the stand-in.
ct_deploy_ref() { # <ref> <image dir> <chart name>
  local ref=$1
  shift
  PATH="$CHT/bin:$PATH" HELM="$CHT/bin/helm" CT_HELM_ARGS="$CHT/args" TEST_NAMESPACE=ns TEST_IMAGE="$ref" \
    CHART_IMAGE_DIR="$1" CHART_NAME="$2" TEST_SOURCE="$CHT/src" scripts/chart-deploy.sh
}
expect_fail "chart-deploy: a digest-only reference is not what the chart's pods run (name:latest@digest)" "no pod runs the image under test" ct_deploy_ref registry.example.com/team/app@sha256:abc "$dir" app
expect_pass "chart-deploy: the tagged reference chart-test.sh hands it is what the pods run" ct_deploy_ref registry.example.com/team/app:latest@sha256:abc "$dir" app
expect_pass "chart-deploy: ... and a digest-only reference gets the tag latest in the chart" grep -qx 'server.image.tag=latest@sha256:abc' "$CHT/args"
ct_ref_says() { # <ref> <image dir> <pattern>
  local out
  out=$(ct "$1" "$2") && grep -q -- "$3" <<<"$out"
}
expect_pass "chart-test: a chart that takes a tag gets the digest-only reference with the tag latest (issue #542)" ct_ref_says ghcr.io/stakater/ubi/app@sha256:abc "$dir" '^smoke ghcr.io/stakater/ubi/app:latest@sha256:abc deploy=chart-deploy.sh'
expect_pass "chart-test: ... a tagged reference is left as it is" ct_ref_says ghcr.io/stakater/ubi/app:1.2.3@sha256:abc "$dir" '^smoke ghcr.io/stakater/ubi/app:1.2.3@sha256:abc deploy='
expect_pass "chart-test: ... a registry port is not a tag" ct_ref_says localhost:5000/app@sha256:abc "$dir" '^smoke localhost:5000/app:latest@sha256:abc deploy='
refdir=$(ct_image ref-only 'charts:\n  - name: two\n    source: deploy/helm/two\n    version: 2.0.0\n    image:\n      reference: image\n')
expect_pass "chart-test: ... a chart that takes the whole reference gets it as it is" ct_ref_says ghcr.io/stakater/ubi/app@sha256:abc "$refdir" '^smoke ghcr.io/stakater/ubi/app@sha256:abc deploy='
expect_fail "chart-deploy: a chart whose pods never become Ready fails (helm --wait skips OnDelete StatefulSets)" "not Ready" ct_deploy_not_ready "$dir" app
expect_fail "chart-deploy: a pod of the chart on upstream's own image fails" "runs upstream's image \\(example.com/example:1.2.3\\)" ct_deploy_upstream "$dir" app
dir=$(ct_image oci-moved "charts:\n  - name: app\n    chart: oci://registry.example.com/charts/app\n    version: 1.2.3\n    digest: sha256:$(printf '0%.0s' $(seq 64))\n    image:\n      repository: image.repository\n")
expect_fail "chart-deploy: a chart whose archive does not match its pinned digest is refused" "image.yaml pins" ct_deploy "$dir" app
mkdir -p "$CHT/src/deploy/helm/app" && printf 'apiVersion: v2\nname: app\nversion: 9.9.9\n' >"$CHT/src/deploy/helm/app/Chart.yaml"
dir=$(ct_image source-version "charts:\n  - name: app\n    source: deploy/helm/app\n    version: 1.0.0\n    image:\n      repository: image.repository\n")
expect_fail "chart-deploy: a chart in the source at another version than declared is refused" "is version 9.9.9, image.yaml declares 1.0.0" ct_deploy "$dir" app
dir=$(ct_image upgrade "charts:\n  - name: app\n    chart: oci://registry.example.com/charts/app\n    version: 1.2.3\n    digest: $good_digest\n    upgradeFrom: 1.2.2\n    upgradeFromDigest: $good_digest\n    image:\n      repository: image.repository\n")
expect_fail "chart-deploy: upgradeFrom without the previous release fails, and says why" "needs the previous published release" ct_deploy "$dir" app

# chart-deploy.sh, the local form (SA-10572): a chart this repository builds.
# There is no published archive to pin, so what must be verified is every
# dependency it vendors, against the ledger beside the chart (ADR-012 rule 21).
# CHART_LOCAL_ROOT points at a chart tree here, as TEST_SOURCE does for source:.
ct_local() { # <case> <chart Chart.yaml body> <ledger body>
  local d="$CHT/local-$1/charts/app"
  mkdir -p "$d/chart"
  printf '%b' "$2" >"$d/chart/Chart.yaml"
  [ -z "$3" ] || printf '%b' "$3" >"$d/chart.yaml"
  echo "$CHT/local-$1"
}
ct_deploy_local() { # <image dir> <chart name> <local root>
  CHART_LOCAL_ROOT="$3" ct_deploy "$1" "$2"
}
dep_chart='apiVersion: v2\nname: app\nversion: 0.1.0\ndependencies:\n  - name: example\n    version: 1.2.3\n    repository: https://charts.example.com/\n'
ledger_ok="kind: chart\nname: app\nupstream:\n  chart: example\n  version: \"1.2.3\"\n  sha256: \"${good_digest#sha256:}\"\n"
dir=$(ct_image local "charts:\n  - name: app\n    local: charts/app/chart\n    version: 0.1.0\n    image:\n      repository: image.repository\n")
root=$(ct_local ok "$dep_chart" "$ledger_ok")
expect_pass "chart-deploy: a local chart installs, with its dependency verified against the ledger" ct_deploy_local "$dir" app "$root"
# fetch() returns the chart's path on stdout, so anything else printed there is
# captured with it and handed to helm as part of the chart argument. CI caught
# this and this case did not, because the stub helm accepts any argument: assert
# on what actually reached it ("invalid chart URL format", 2026-12-21).
ct_chart_arg_clean() {
  ! grep -q "dependency valkey\|ok   - dependency" "$CHT/args" &&
    grep -qE '^/.*/new/chart$' "$CHT/args"
}
expect_pass "chart-deploy: helm gets the local chart's path alone, with no progress line mixed into it" ct_chart_arg_clean
root=$(ct_local badsha "$dep_chart" "kind: chart\nname: app\nupstream:\n  chart: example\n  version: \"1.2.3\"\n  sha256: \"$(printf '0%.0s' $(seq 64))\"\n")
expect_fail "chart-deploy: a local chart whose dependency does not match the ledger's pin is refused" "the ledger pins" ct_deploy_local "$dir" app "$root"
root=$(ct_local unpinned "$dep_chart" "kind: chart\nname: app\nupstream:\n  chart: other\n  sha256: \"${good_digest#sha256:}\"\n")
expect_fail "chart-deploy: a local chart with a dependency the ledger does not pin is refused" "the ledger does not pin" ct_deploy_local "$dir" app "$root"
root=$(ct_local noledger "$dep_chart" '')
expect_fail "chart-deploy: a local chart with dependencies and no ledger is refused" "no ledger" ct_deploy_local "$dir" app "$root"
root=$(ct_local version 'apiVersion: v2\nname: app\nversion: 9.9.9\n' "$ledger_ok")
expect_fail "chart-deploy: a local chart at another version than declared is refused" "is version 9.9.9, image.yaml declares 0.1.0" ct_deploy_local "$dir" app "$root"
root=$(ct_local nodeps 'apiVersion: v2\nname: app\nversion: 0.1.0\n' '')
expect_pass "chart-deploy: a local chart with no dependencies needs no ledger" ct_deploy_local "$dir" app "$root"

# upgradeFrom for a chart the factory writes and publishes (story C.4 case
# 5): the earlier version from its OCI address, the digest helm pull reports
# checked against the pin, installed with the image under test (no previous
# release needed), upgradeData write, the upgrade to the local chart, then
# upgradeData check.
UPD="sha256:$(printf 'a%.0s' $(seq 64))"
dir=$(ct_image own-upgrade "charts:\n  - name: app\n    local: charts/app/chart\n    version: 0.1.1\n    upgradeFrom: 0.1.0\n    upgradeFromChart: oci://ghcr.io/stakater/hardened/charts/app\n    upgradeFromDigest: $UPD\n    upgradeData: charts/data.sh\n    image:\n      repository: image.repository\n")
# shellcheck disable=SC2016 # expanded by the upgradeData script, not here
mkdir -p "$dir/charts" && printf '#!/usr/bin/env bash\necho "data $1 $CHART_RELEASE $TEST_NAMESPACE" >>"${CT_HELM_LOG:?}"\n[ "$1" != "${CHT_DATA_FAIL:-}" ]\n' >"$dir/charts/data.sh" && chmod +x "$dir/charts/data.sh"
root=$(ct_local own-upgrade 'apiVersion: v2\nname: app\nversion: 0.1.1\n' '')
ct_own_upgrade() { # <pull digest>: the steps, in order, in $CHT/steps
  rm -f "$CHT/steps"
  CT_HELM_LOG="$CHT/steps" CHT_PULL_DIGEST="$1" ct_deploy_local "$dir" app "$root"
}
ct_own_upgrade_order() {
  ct_own_upgrade "$UPD" >/dev/null || return 1
  sed -e 's#/.*/old/[^ ]*#OLD#; s#/.*/new/chart#NEW#' "$CHT/steps" | tr '\n' ';' | grep -qx 'install OLD;data write ct-app ns;upgrade NEW;data check ct-app ns;'
}
expect_pass "chart-deploy: a local chart upgrades from its published version: install it with the image under test, write, upgrade, check" ct_own_upgrade_order
expect_pass "chart-deploy: ... the earlier version is installed with the image under test (no previous release needed)" grep -qx 'image.repository=registry.example.com/team/app' "$CHT/args.install"
expect_fail "chart-deploy: a published chart whose registry digest is not the pin is refused" "the registry serves" ct_own_upgrade "sha256:$(printf 'b%.0s' $(seq 64))"
expect_fail "chart-deploy: a published chart whose digest helm does not report is refused" "the registry serves" ct_own_upgrade ""
ct_own_upgrade_lost() { CHT_DATA_FAIL=check ct_own_upgrade "$UPD"; }
expect_fail "chart-deploy: data the upgrade lost (upgradeData check fails) fails the deploy, and says which script" "upgradeData script charts/data.sh check failed" ct_own_upgrade_lost

# preInstall: what a chart's own defaults need before it installs.
dir=$(ct_image preinstall "charts:\n  - name: app\n    local: charts/app/chart\n    version: 0.1.0\n    preInstall: charts/pre.sh\n    image:\n      repository: image.repository\n")
# shellcheck disable=SC2016 # expanded by the preInstall script, not here
mkdir -p "$dir/charts" && printf '#!/usr/bin/env bash\necho "made $CHART_RELEASE in $TEST_NAMESPACE" >"${CHT_PRE_RAN:?}"\n' >"$dir/charts/pre.sh" && chmod +x "$dir/charts/pre.sh"
root=$(ct_local nodeps2 'apiVersion: v2\nname: app\nversion: 0.1.0\n' '')
ct_pre_ran() { # <image dir> <local root>: preInstall ran, and knew the release and namespace
  rm -f "$CHT/pre.ran"
  CHT_PRE_RAN="$CHT/pre.ran" ct_deploy_local "$1" app "$2" >/dev/null &&
    grep -qx 'made ct-app in ns' "$CHT/pre.ran"
}
expect_pass "chart-deploy: preInstall runs before the install, with the release and namespace" ct_pre_ran "$dir" "$root"
mkdir -p "$dir/charts" && printf '#!/usr/bin/env bash\nexit 3\n' >"$dir/charts/pre.sh" && chmod +x "$dir/charts/pre.sh"
expect_fail "chart-deploy: a preInstall that fails stops the install, and says which script" "preInstall script charts/pre.sh failed" ct_deploy_local "$dir" app "$root"

# cleanup: chart-cleanup.sh runs it after the uninstall, with the namespace
# and the release (C.4 step 4).
dir=$(ct_image cleanup "charts:\n  - name: app\n    local: charts/app/chart\n    version: 0.1.0\n    cleanup: charts/clean.sh\n    image:\n      repository: image.repository\n")
# shellcheck disable=SC2016 # expanded by the cleanup script, not here
mkdir -p "$dir/charts" && printf '#!/usr/bin/env bash\necho "cleaned $CHART_RELEASE in $TEST_NAMESPACE" >"${CHT_CLEAN_RAN:?}"\n' >"$dir/charts/clean.sh" && chmod +x "$dir/charts/clean.sh"
ct_clean_ran() { # <image dir>
  rm -f "$CHT/clean.ran"
  CHT_CLEAN_RAN="$CHT/clean.ran" HELM=true TEST_NAMESPACE=ns CHART_NAME=app CHART_IMAGE_DIR="$1" scripts/chart-cleanup.sh &&
    grep -qx 'cleaned ct-app in ns' "$CHT/clean.ran"
}
expect_pass "chart-cleanup: the entry's cleanup runs after the uninstall, with the release and namespace" ct_clean_ran "$dir"

# charts/redis's cluster tests (story C.3), static: the cluster runs (the
# nightly e2e-redis job, the chart test) are their proof.
# SA-10995: a partition's policy applies only once the network plugin has
# programmed it, and replicas that connected again before that kept
# replicating through it (run 52289513189). Partition() closes the master's
# connections until it has no replica and no client but the writer, and
# that moment is the fault's time.
redis_partition_holds() {
  local f=tests/e2e/internal/redis/redis.go
  grep -q '^func Peers(info, clients, writerIP string) \[\]string' "$f" &&
    grep -q 'func (rel \*Release) Partition(ctx context.Context, master string) (time.Time, error)' "$f" &&
    grep -q 'did not take effect within a minute' "$f" &&
    grep -q 'at, err := rel.Partition(ctx, old)' tests/e2e/redis_partition_test.go
}
expect_pass "redis e2e: the partition takes effect before its fault time is taken (SA-10995)" redis_partition_holds
# SA-11063: Sentinel refuses a requested failover while one is in progress
# or with no replica to promote; a hand-over case waits until it can.
redis_handover_ready() {
  local f=charts/redis/tests/functional/sentinel.bats
  # shellcheck disable=SC2016 # the test file's own text, not expanded here
  grep -q '^can_fail_over() {' "$f" &&
    [ "$(grep -c 'ready_to_hand_over \$((TIMEOUT \* 2)) || fail' "$f")" = 2 ]
}
expect_pass "redis chart test: the hand-over cases wait until the set can fail over (SA-11063)" redis_handover_ready
# A replica Sentinel can promote is one whose link to the master is up, not
# only one that is not down: after a failover both replicas resync, and
# Sentinel took the preStop hook's FAILOVER 27 s after the delete, past the
# grace period (PR #927, redis-8-12, 2026-12-30, SA-11063). promotable reads
# SENTINEL REPLICAS as redis-cli prints it (a key line, then its value).
RPF="$TMP/redis-promotable"
mkdir -p "$RPF"
printf '%s\n' name r1 flags slave role-reported slave master-link-status err name r2 flags slave role-reported slave master-link-status ok name r3 flags slave,s_down role-reported slave master-link-status ok >"$RPF/mixed.txt"
printf '%s\n' name r1 flags slave role-reported slave master-link-status err name r2 flags slave,disconnected role-reported slave master-link-status ok >"$RPF/none.txt"
redis_promotable() { # <fixture> <expected count>
  local f=charts/redis/tests/functional/sentinel.bats got
  eval "$(sed -n '/^promotable() {/,/^}/p' "$f")"
  command -v promotable >/dev/null || { echo "no promotable() in $f"; return 1; }
  got=$(promotable <"$RPF/$1")
  [ "$got" = "$2" ] || { echo "promotable on $1: $got, want $2"; return 1; }
}
expect_pass "redis chart test: a replica still resyncing (master-link-status err) is not one Sentinel can promote (SA-11063)" redis_promotable mixed.txt 1
expect_pass "redis chart test: ... and with none synced and up, there is none" redis_promotable none.txt 0
# A Sentinel that still has the replica as reporting master (role-reported:
# it asks a replica for INFO only every 10 s) turns it back into a replica as
# soon as it is promoted, if it saw "master" for more than 8 s: the old
# master of the pause case, converted 10 s before the preStop case promoted
# it (PR #997's run 52961025599, 2026-12-31, SA-11063). The leader then waits
# for a promotion that never comes until failover-timeout, past the grace
# period. Such a replica is not one Sentinel can promote now.
printf '%s\n' name r1 flags slave role-reported master master-link-status ok name r2 flags slave role-reported slave master-link-status ok >"$RPF/stale.txt"
expect_pass "redis chart test: a replica a Sentinel still sees reporting master (role-reported) is not promotable (SA-11063)" redis_promotable stale.txt 1
# And none may be one a Sentinel still sees as reporting master, even with
# another replica it could promote: the leader may choose that one, and the
# Sentinel that sees it as master demotes it at once (PR #997's run
# 52985420541, 2026-12-31: Sentinel 2 had converted pod 1 at 15:05:12.9, the
# hand-over chose pod 1 at 15:05:22.5, Sentinel 2 demoted it at 15:05:22.9).
redis_reporting_master() { # <fixture> <expected count>
  local f=charts/redis/tests/functional/sentinel.bats got
  eval "$(sed -n '/^reporting_master() {/,/^}/p' "$f")"
  command -v reporting_master >/dev/null || { echo "no reporting_master() in $f"; return 1; }
  got=$(reporting_master <"$RPF/$1")
  [ "$got" = "$2" ] || { echo "reporting_master on $1: $got, want $2"; return 1; }
}
expect_pass "redis chart test: a replica a Sentinel still sees reporting master is counted, beside a promotable one (SA-11063)" redis_reporting_master stale.txt 1
expect_pass "redis chart test: ... and none when every replica reports slave" redis_reporting_master mixed.txt 0
redis_can_fail_over_waits_for_stale() { sed -n '/^can_fail_over() {/,/^}/p' charts/redis/tests/functional/sentinel.bats | grep -q '| reporting_master)'; }
expect_pass "redis chart test: can_fail_over waits while a Sentinel sees a replica reporting master (SA-11063)" redis_can_fail_over_waits_for_stale
redis_can_fail_over_uses_promotable() { sed -n '/^can_fail_over() {/,/^}/p' charts/redis/tests/functional/sentinel.bats | grep -q '| promotable)'; }
expect_pass "redis chart test: can_fail_over counts only promotable replicas (SA-11063)" redis_can_fail_over_uses_promotable

# ------------------------------------------------------- check-chart.sh
# ADR-012 revision 6 (rules 36 to 42), story C.3 step 2: the static rules of a
# chart the factory writes. The fixture is the smallest chart that passes
# every rule; each case breaks one thing in a copy of it, and must fail
# naming it. helm, helm-unittest and kubeconform run from their pinned
# images, so these need the container engine, as make verify does.
CC="$TMP/check-chart"
mkdir -p "$CC"
cc_copy() { # <name>: a fresh copy of the good fixture; prints its path
  rm -rf "${CC:?}/$1" && cp -R "$FIX/charts/good" "$CC/$1" && echo "$CC/$1"
}
# cc_sed <sed program> <file>: edit a fixture copy in place, leaving no backup
# file behind (helm lint refuses a stray templates/*.bak).
cc_sed() { sed "$1" "$2" >"$2.new" && mv "$2.new" "$2"; }
cc() { APPROVED_LIST="$FIX/approved/images.yaml" scripts/check-chart.sh "$@"; }
expect_pass "check-chart: the fixture of a chart the factory writes passes" cc "$FIX/charts/good"
d=$(cc_copy no-source) && cc_sed '/^source: stakater$/d' "$d/chart.yaml"
expect_fail "check-chart: a ledger with neither source: stakater nor an upstream pin fails" "neither" cc "$d"
d=$(cc_copy both) && printf 'upstream:\n  chart: example\n  version: "1.0.0"\n' >>"$d/chart.yaml"
expect_fail "check-chart: a ledger with both source: stakater and an upstream pin fails" "both" cc "$d"
# A wrapper (rule 21), since SA-10550: the same image list and the same pod
# rules as a chart we write, on a render with its pinned upstream vendored in.
# What differs is what is upstream's to own. These fixtures leave upstream.url
# out, so the fetch fails at once and no case here touches the network; the
# fetch and its checksum are proven by scripts/chart-upstream.sh's own cases
# below and by charts/valkey in make verify.
cc_wrapper() { # <name> [extra ledger lines]: the fixture as a wrapper
  local d
  d=$(cc_copy "$1") && cc_sed '/^source: stakater$/d' "$d/chart.yaml"
  printf 'upstream:\n  chart: example\n  version: "1.0.0"\n  license: Apache-2.0\n  sha256: "%064d"\n%b' 0 "${2:-}" >>"$d/chart.yaml"
  echo "$d"
}
cc_dep() { # <file> <dependency lines>: give the chart a dependency
  printf 'dependencies:\n%b' "$2" >>"$1"
}
d=$(cc_wrapper no-dep)
expect_fail "check-chart: a wrapper with no dependency fails: it must wrap upstream's chart" "exactly one dependency" cc "$d"
d=$(cc_wrapper dep-name) && cc_dep "$d/chart/Chart.yaml" '  - name: other\n    version: "1.0.0"\n    repository: https://example.com/charts\n'
expect_fail "check-chart: a wrapper whose dependency is not the chart the ledger pins fails" "the ledger pins example" cc "$d"
d=$(cc_wrapper dep-version) && cc_dep "$d/chart/Chart.yaml" '  - name: example\n    version: "9.9.9"\n    repository: https://example.com/charts\n'
expect_fail "check-chart: a wrapper whose dependency is at another version than the pin fails" "the ledger pins 1.0.0" cc "$d"
d=$(cc_wrapper dep-alias) && cc_dep "$d/chart/Chart.yaml" '  - name: example\n    version: "1.0.0"\n    alias: upstream\n    repository: https://example.com/charts\n'
expect_fail "check-chart: a wrapper whose dependency has an alias fails: an alias renames every object (rule 2)" "alias" cc "$d"
d=$(cc_copy wrapper-no-licence) && cc_sed '/^source: stakater$/d' "$d/chart.yaml" && printf 'upstream:\n  chart: example\n  version: "1.0.0"\n  sha256: "%064d"\n' 0 >>"$d/chart.yaml"
expect_fail "check-chart: a wrapper whose ledger records no upstream licence fails" "upstream.license" cc "$d"

# publish: (story DS.6): a person's decision that a chart we write may be
# published, with the trademark reading of rule 43, in full; and then the
# chart's name must be its directory's, the repository Helm pushes to.
CC_PUBLISH='publish:\n  decided: 2027-01-05\n  by: A Person\n  trademark:\n    policy: https://example.com/trademark\n    read: 2027-01-05\n    finding: the name may be used for a chart that deploys it\n'
d=$(cc_copy example) && printf '%b' "$CC_PUBLISH" >>"$d/chart.yaml"
expect_pass "check-chart: a complete publish: block on a chart named as its directory passes" cc "$d"
d=$(cc_copy publish-name) && printf '%b' "$CC_PUBLISH" >>"$d/chart.yaml"
expect_fail "check-chart: publish: on a chart whose Chart.yaml name is not its directory's fails (ADR-013)" "not the directory's 'publish-name'" cc "$d"
d=$(cc_copy example) && printf 'publish:\n  decided: soon\n  trademark:\n    policy: http://example.com/tm\n' >>"$d/chart.yaml"
cc_publish_half() {
  local out
  out=$(cc "$1" 2>&1) && { echo "passed"; return 1; }
  for want in "decided must be a date" "by must name who decided" "policy's https:// address" "trademark.read must be a date" "trademark.finding must say"; do
    grep -qF -- "$want" <<<"$out" || { echo "no '$want' in: $out"; return 1; }
  done
}
expect_pass "check-chart: a publish: block missing a field, or with a date or an address that is not one, fails naming each" cc_publish_half "$d"
d=$(cc_wrapper publish-wrapper "$CC_PUBLISH")
expect_fail "check-chart: publish: on a wrapper fails: only a chart we write is published" "a wrapper is not published yet" cc "$d"

# scripts/chart-upstream.sh: the one networked step, and the checksum that makes
# it safe (rule 5). Every case here fails before curl runs, so none needs the
# network; the fetch itself and a wrong pin were both exercised by hand against
# charts/valkey on 2026-12-30, and run in make verify on every pull request.
cu() { scripts/chart-upstream.sh "$@"; }
cu_led() { # <name> <upstream block>: a bare directory with only a ledger
  local d="$CC/up-$1"
  rm -rf "$d" && mkdir -p "$d"
  printf 'kind: chart\nname: up\n%b' "$2" >"$d/chart.yaml"
  echo "$d"
}
d=$(cu_led nosha 'upstream:\n  chart: example\n  version: "1.0.0"\n  url: https://example.com/example-1.0.0.tgz\n')
expect_fail "chart-upstream: an upstream with no sha256 is refused before anything is fetched" "upstream.sha256 must be 64 hex" cu "$d" "$CC/up-nosha-out"
d=$(cu_led shortsha 'upstream:\n  chart: example\n  version: "1.0.0"\n  sha256: "abc"\n  url: https://example.com/example-1.0.0.tgz\n')
expect_fail "chart-upstream: a sha256 that is not 64 hex characters is refused" "64 hex" cu "$d" "$CC/up-shortsha-out"
d=$(cu_led nourl "upstream:\n  chart: example\n  version: \"1.0.0\"\n  sha256: \"$(printf '0%.0s' $(seq 64))\"\n")
expect_fail "chart-upstream: an upstream with no url is refused" "no upstream.url" cu "$d" "$CC/up-nourl-out"
d=$(cu_led plainhttp "upstream:\n  chart: example\n  version: \"1.0.0\"\n  sha256: \"$(printf '0%.0s' $(seq 64))\"\n  url: http://example.com/example-1.0.0.tgz\n")
expect_fail "chart-upstream: a url that is not https is refused" "must be https" cu "$d" "$CC/up-plainhttp-out"
d=$(cu_led noversion "upstream:\n  chart: example\n  sha256: \"$(printf '0%.0s' $(seq 64))\"\n  url: https://example.com/example-1.0.0.tgz\n")
expect_fail "chart-upstream: an upstream with no version is refused" "no upstream.version" cu "$d" "$CC/up-noversion-out"
d=$(cc_copy not-listed) && cc_sed 's/^      containers:$/      initContainers:\n        - name: extra\n          image: ghcr.io\/stakater\/ubi\/pushgateway@sha256:3333333333333333333333333333333333333333333333333333333333333333\n          securityContext:\n            allowPrivilegeEscalation: false\n            readOnlyRootFilesystem: true\n            capabilities:\n              drop: [ALL]\n      containers:/' "$d/chart/templates/deployment.yaml"
expect_fail "check-chart: an image in the render that helm.sh/images does not list fails" "3333 is rendered but not in helm.sh/images" cc "$d"
# A chart that starts no image (harbor-config, made of a provider's
# resources, story C.4): helm.sh/images is there and empty, and passes; with
# the annotation gone it still fails.
cc_no_images() { # <name>: the fixture with its Deployment a ConfigMap, and no image listed
  local d
  d=$(cc_copy "$1") || return 1
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: {{ .Release.Name }}\ndata: {}\n' >"$d/chart/templates/deployment.yaml"
  rm -f "$d/tests/unit/deployment_test.yaml"
  printf 'suite: config\ntemplates: [templates/deployment.yaml]\ntests:\n  - it: a ConfigMap\n    asserts:\n      - isKind: { of: ConfigMap }\n' >"$d/tests/unit/config_test.yaml"
  awk '/^  helm.sh\/images: \|/ { print "  helm.sh/images: \"[]\""; skip = 1; next } skip && /^    / { next } { skip = 0; print }' "$d/chart/Chart.yaml" >"$d/chart/Chart.yaml.new" && mv "$d/chart/Chart.yaml.new" "$d/chart/Chart.yaml"
  awk '/^images:/ { print "images: []"; skip = 1; next } skip && /^  / { next } { skip = 0; print }' "$d/chart.yaml" >"$d/chart.yaml.new" && mv "$d/chart.yaml.new" "$d/chart.yaml"
  echo "$d"
}
d=$(cc_no_images no-images)
expect_pass "check-chart: a chart that starts no image passes with helm.sh/images: [] (C.4, harbor-config on a provider)" cc "$d"
d=$(cc_no_images no-images-annotation) && cc_sed '/helm.sh\/images/d' "$d/chart/Chart.yaml"
expect_fail "check-chart: ... and without the annotation it fails" "no helm.sh/images annotation" cc "$d"
d=$(cc_copy not-rendered) && printf '    - name: other\n      image: ghcr.io/stakater/ubi/pushgateway@sha256:3333333333333333333333333333333333333333333333333333333333333333\n' >>"$d/chart/Chart.yaml" &&
  printf '  - name: other\n    image: ghcr.io/stakater/ubi/pushgateway@sha256:3333333333333333333333333333333333333333333333333333333333333333\n' >>"$d/chart.yaml"
expect_fail "check-chart: a helm.sh/images entry the default render does not use fails" "3333 is listed in helm.sh/images but not rendered" cc "$d"
# An image only a named scenario renders (C.4 step 3a: charts/redis on the
# Valkey image, image.flavor): listed in both lists, the ledger saying
# scenario: <name>, and checked both ways against that scenario's render.
cc_variant() { # <name> <scenario file contents>: the fixture with a variant image 3333
  local d
  d=$(cc_copy "$1")
  printf '    - name: variant\n      image: ghcr.io/stakater/ubi/pushgateway@sha256:3333333333333333333333333333333333333333333333333333333333333333\n' >>"$d/chart/Chart.yaml"
  printf '  - name: variant\n    image: ghcr.io/stakater/ubi/pushgateway@sha256:3333333333333333333333333333333333333333333333333333333333333333\n    scenario: variant\n' >>"$d/chart.yaml"
  [ -z "$2" ] || printf '%b' "$2" >"$d/chart/ci/variant-values.yaml"
  echo "$d"
}
d=$(cc_variant variant 'image: ghcr.io/stakater/ubi/pushgateway@sha256:3333333333333333333333333333333333333333333333333333333333333333\n')
expect_pass "check-chart: an image only its named scenario renders passes (scenario: <name>)" cc "$d"
d=$(cc_variant variant-unrendered '{}\n')
expect_fail "check-chart: an image whose named scenario does not render it fails" "3333 is listed for scenario variant, which does not render it" cc "$d"
d=$(cc_variant variant-no-scenario '')
expect_fail "check-chart: an image named for a scenario that does not exist fails" "no scenario ci/variant-values.yaml to render it" cc "$d"
# A CloudNativePG Cluster's imageName is an image the chart runs (C.4 step 4,
# charts/harbor-config): rule 7 holds for it as for a pod's, both ways.
cc_cluster() { # <name> <digest digit>: the fixture plus a Cluster on pushgateway@<digit x 64>
  local d
  d=$(cc_copy "$1")
  printf 'apiVersion: postgresql.cnpg.io/v1\nkind: Cluster\nmetadata:\n  name: db\nspec:\n  instances: 1\n  imageName: ghcr.io/stakater/ubi/pushgateway:v1@sha256:%s\n  storage:\n    size: 1Gi\n' \
    "$(printf "$2%.0s" $(seq 64))" >"$d/chart/templates/cluster.yaml"
  echo "$d"
}
d=$(cc_cluster cluster-unlisted 3)
expect_fail "check-chart: a CloudNativePG Cluster's image that helm.sh/images does not list fails" "3333 is rendered but not in helm.sh/images" cc "$d"
d=$(cc_cluster cluster-listed 3) &&
  printf '    - name: db\n      image: ghcr.io/stakater/ubi/pushgateway@sha256:%s\n' "$(printf '3%.0s' $(seq 64))" >>"$d/chart/Chart.yaml" &&
  printf '  - name: db\n    image: ghcr.io/stakater/ubi/pushgateway@sha256:%s\n' "$(printf '3%.0s' $(seq 64))" >>"$d/chart.yaml"
expect_pass "check-chart: a CloudNativePG Cluster's image, listed and approved, passes (and its schema is found)" cc "$d"
# Custom resources are validated strictly too: cert-manager's and
# CloudNativePG's from the pinned CRDs-catalog, the OpenShift 4.19 Route from
# scripts/chart-schemas/ (its externalCertificate is newer than the catalogue).
cc_route() { # <name> <tls lines>
  local d
  d=$(cc_copy "$1")
  printf 'apiVersion: route.openshift.io/v1\nkind: Route\nmetadata:\n  name: r\nspec:\n  host: r.example.com\n  to:\n    kind: Service\n    name: s\n  tls:\n%b' "$2" >"$d/chart/templates/route.yaml"
  echo "$d"
}
d=$(cc_route route-ok '    termination: edge\n    externalCertificate:\n      name: tls\n')
expect_pass "check-chart: an OpenShift Route with externalCertificate passes kubeconform" cc "$d"
d=$(cc_route route-typo '    terminaton: edge\n')
expect_fail "check-chart: a Route with a field OpenShift does not know fails kubeconform" "kubeconform.*terminaton|terminaton.*kubeconform|kubeconform.*additional" cc "$d"
d=$(cc_copy crd-typo) && printf 'apiVersion: cert-manager.io/v1\nkind: Certificate\nmetadata:\n  name: c\nspec:\n  secretName: tls\n  dnsName: [a.example.com]\n  issuerRef:\n    name: ca\n' >"$d/chart/templates/certificate.yaml"
expect_fail "check-chart: a cert-manager Certificate with a field it does not know fails kubeconform" "kubeconform" cc "$d"
d=$(cc_copy ledger-differs) && cc_sed 's/2222222222222222222222222222222222222222222222222222222222222222$/3333333333333333333333333333333333333333333333333333333333333333/' "$d/chart.yaml"
expect_fail "check-chart: a ledger image list that differs from helm.sh/images fails" "ledger.*helm.sh/images.*differ" cc "$d"
d=$(cc_copy tag-only) && for f in chart/Chart.yaml chart.yaml chart/values.yaml; do cc_sed 's#pushgateway@sha256:2\{64\}#pushgateway:v1.11.4-1#' "$d/$f"; done &&
  cc_sed 's/"pattern": "@sha256:\[a-f0-9\]{64}\$"/"pattern": ":"/' "$d/chart/values.schema.json"
expect_fail "check-chart: a tag-only image fails" "pushgateway:v1.11.4-1, which is not by digest" cc "$d"
d=$(cc_copy unapproved) && for f in chart/Chart.yaml chart.yaml chart/values.yaml; do cc_sed 's/2\{64\}/5555555555555555555555555555555555555555555555555555555555555555/' "$d/$f"; done
expect_fail "check-chart: an image that is not on the approved list fails" "not approved.*5555" cc "$d"
d=$(cc_copy no-licence) && rm "$d/chart/LICENSE"
expect_fail "check-chart: a chart without its LICENSE fails" "LICENSE" cc "$d"
d=$(cc_copy licence-ignored) && printf 'LICENSE\n' >"$d/chart/.helmignore"
expect_fail "check-chart: a LICENSE the package leaves out fails" "package.*LICENSE" cc "$d"
d=$(cc_copy not-apache) && printf 'MIT License\n' >"$d/chart/LICENSE"
expect_fail "check-chart: a LICENSE that is not Apache-2.0 fails" "Apache" cc "$d"
d=$(cc_copy dependency) && printf 'dependencies:\n  - name: other\n    version: 1.0.0\n    repository: https://example.com/charts\n' >>"$d/chart/Chart.yaml"
expect_fail "check-chart: a dependency fails (rule 37: a chart we write has none)" "dependenc" cc "$d"
d=$(cc_copy fixed-uid) && cc_sed 's/^        runAsNonRoot: true$/        runAsNonRoot: true\n        runAsUser: 1000/' "$d/chart/templates/deployment.yaml"
expect_fail "check-chart: a fixed runAsUser in the default render fails" "runAsUser" cc "$d"
d=$(cc_copy writable-root) && cc_sed 's/readOnlyRootFilesystem: true/readOnlyRootFilesystem: false/' "$d/chart/templates/deployment.yaml"
expect_fail "check-chart: a container with a writable root filesystem fails" "readOnlyRootFilesystem" cc "$d"
d=$(cc_copy token) && cc_sed 's/automountServiceAccountToken: false/automountServiceAccountToken: true/' "$d/chart/templates/deployment.yaml"
expect_fail "check-chart: a pod that mounts a service-account token fails" "automountServiceAccountToken" cc "$d"
d=$(cc_copy invalid) && cc_sed 's/^  replicas: 1$/  replicas: one/' "$d/chart/templates/deployment.yaml"
expect_fail "check-chart: a render Kubernetes would refuse fails (kubeconform)" "kubeconform.*replicas|replicas.*kubeconform" cc "$d"
d=$(cc_copy no-unit) && rm -r "$d/tests/unit"
expect_fail "check-chart: a chart with no unit tests fails (rule 42)" "unit tests" cc "$d"
d=$(cc_copy unit-fails) && cc_sed 's/pattern: "@sha256:"/pattern: ":latest$"/' "$d/tests/unit/deployment_test.yaml"
expect_fail "check-chart: a failing unit test fails" "helm-unittest" cc "$d"
d=$(cc_copy lint) && cc_sed '/^version: 0.1.0$/d' "$d/chart/Chart.yaml"
expect_fail "check-chart: a Chart.yaml without a version fails" "version" cc "$d"
d=$(cc_copy no-ci) && rm -r "$d/chart/ci"
expect_fail "check-chart: a chart with no ci/default-values.yaml fails" "ci/default-values.yaml" cc "$d"
# shellcheck disable=SC2016 # the bats file's own variables
d=$(cc_copy script-test-fails) && mkdir -p "$d/chart/files" "$d/tests/scripts" &&
  printf '#!/bin/sh\necho hello\n' >"$d/chart/files/hello.sh" &&
  printf '#!/usr/bin/env bats\n@test "says goodbye" {\n  run sh "$BATS_TEST_DIRNAME/../../chart/files/hello.sh"\n  [ "$output" = goodbye ]\n}\n' >"$d/tests/scripts/hello.bats"
expect_fail "check-chart: a failing script test fails" "script tests" cc "$d"
d=$(cc_copy script-untested) && mkdir -p "$d/chart/files" && printf '#!/bin/sh\necho hello\n' >"$d/chart/files/hello.sh"
expect_fail "check-chart: a script in files/ with no script tests fails" "no script tests" cc "$d"
expect_fail "check-chart: no such chart fails" "no ledger" cc "$CC/nothing-here"

# ------------------------------------------------------------ check-vex.sh
# VEX_NOW (the prelude's) pins "today", and vex_image makes the fixture.
UI='"vulnerability":{"name":"CVE-0000-00002"},"status":"under_investigation","x-stakater-owner":"a@stakater.com"'
OTHER='"products":[{"@id":"pkg:oci/image-good?tag=v1.2.2-4"}]'

expect_pass "check-vex: no VEX file passes" \
  env NOW=$VEX_NOW scripts/check-vex.sh "$(vex_image none '')"
# Built in variables first: bash 3.2 (macOS) brace-expands "{a,b}" when it is
# quoted inside a command substitution.
stmt_na="{$NA,$THIS}"
stmt_ui="{$UI,$THIS,\"x-stakater-expires\":\"2026-12-20T00:00:00Z\"}"
expect_pass "check-vex: not_affected for the current upstream version passes" \
  env NOW=$VEX_NOW scripts/check-vex.sh "$(vex_image na-ok "$stmt_na")"
expect_pass "check-vex: under_investigation with a future expiry passes" \
  env NOW=$VEX_NOW scripts/check-vex.sh "$(vex_image ui-ok "$stmt_ui")"
# "temporary" lists the unexpired temporary exceptions, one CVE per line, for
# the gate to set aside: neither scanner honours an affected or
# under_investigation statement by itself (seen 2026-12-10 with grype
# v0.122.1: the gate still failed). A not_affected statement is not listed:
# the scanners apply those.
vex_temp() { env NOW=$VEX_NOW scripts/check-vex.sh "$1" temporary; }
expect_pass "check-vex: temporary lists an unexpired under_investigation statement, and only that" \
  bash -c "$(declare -f vex_temp); VEX_NOW=$VEX_NOW; [ \"\$(vex_temp '$(vex_image temp-both "$stmt_na,$stmt_ui")')\" = 'CVE-0000-00002 2026-12-20T00:00:00Z' ]"
expect_pass "check-vex: temporary prints nothing when there is no VEX file" \
  bash -c "$(declare -f vex_temp); VEX_NOW=$VEX_NOW; [ -z \"\$(vex_temp '$(vex_image temp-none '')')\" ]"
expect_fail "check-vex: temporary fails on an expired statement, it does not list it" "expired" \
  vex_temp "$(vex_image temp-expired "{$UI,$THIS,\"x-stakater-expires\":\"2026-11-30T00:00:00Z\"}")"
# The gate sets those aside for both scanners, and says so.
# shellcheck disable=SC2016 # literal $DIR in the script text
gate_uses_temporary() {
  grep -q 'check-vex.sh" "$DIR" temporary' scripts/scan-image.sh &&
    grep -q -- '--ignorefile /ev/vex-temporary.trivyignore' scripts/scan-image.sh &&
    grep -q -- '-c /ev/vex-temporary.grype.yaml' scripts/scan-image.sh &&
    grep -q 'set aside until' scripts/scan-image.sh
}
expect_pass "scan-image: unexpired temporary exceptions are set aside for trivy and grype, and named in the log" gate_uses_temporary

while IFS='|' read -r name stmt pattern; do
  [ -z "$name" ] && continue
  expect_fail "check-vex: $name fails" "$pattern" \
    env NOW=$VEX_NOW scripts/check-vex.sh "$(vex_image "$name" "$stmt")"
done <<CASES
not_affected for another upstream version|{$NA,$OTHER}|CVE-0000-00001.*v1.2.3
not_affected without a justification|{"vulnerability":{"name":"CVE-0000-00001"},"status":"not_affected","x-stakater-owner":"a@stakater.com",$THIS}|justification
statement without an owner|{"vulnerability":{"name":"CVE-0000-00001"},"status":"not_affected","justification":"x","impact_statement":"y",$THIS}|owner
under_investigation without an expiry|{$UI,$THIS}|CVE-0000-00002.*expires
under_investigation past its expiry|{$UI,$THIS,"x-stakater-expires":"2026-11-30T00:00:00Z"}|CVE-0000-00002.*expired
expiry more than 30 days after the document timestamp|{$UI,$THIS,"x-stakater-expires":"2027-02-01T00:00:00Z"}|30 days
accepted-risk affected statement without an expiry|{"vulnerability":{"name":"CVE-0000-00003"},"status":"affected","action_statement":"accepted","x-stakater-owner":"a@stakater.com",$THIS}|CVE-0000-00003.*expires
unknown status|{"vulnerability":{"name":"CVE-0000-00004"},"status":"ignored","x-stakater-owner":"a@stakater.com",$THIS}|status
CASES

d=$(vex_image broken-json '')
echo '{ not json' >"$d/vex.openvex.json"
expect_fail "check-vex: a file that is not JSON fails" "" env NOW=$VEX_NOW scripts/check-vex.sh "$d"
expect_pass "check-vex: the documented example is valid in shape" \
  bash -c "d=\$(mktemp -d '$TMP/vexex.XXXX')/EXAMPLE && mkdir -p \$d && sed -e 's/^name: image-good/name: EXAMPLE/' '$FIX/image-good/image.yaml' >\$d/image.yaml && cp docs/vex-example.openvex.json \$d/vex.openvex.json && NOW=$VEX_NOW scripts/check-vex.sh \$d"

# ---------------------------------------------------------- next-release.sh
# next_release <version> <expected> <tags...>
next_release() {
  local version=$1 expected=$2 got
  shift 2
  got=$(printf '%s\n' "$@" | scripts/next-release.sh "$version") || return 1
  [ "$got" = "$expected" ] || {
    echo "expected $expected, got $got"
    return 1
  }
}
expect_pass "next-release: no tags gives 1" next_release v1.2.3 1 ""
expect_pass "next-release: after -1 and -2 comes 3" next_release v1.2.3 3 v1.2.3-1 v1.2.3-2
expect_pass "next-release: numeric, not alphabetic (10 after 9)" next_release v1.2.3 11 v1.2.3-9 v1.2.3-10
expect_pass "next-release: other versions are ignored" next_release v1.2.3 2 v1.2.2-7 v1.2.3-1 v1.2.4-5
expect_pass "next-release: a longer version with the same prefix is ignored" next_release v1.2 1 v1.2.3-4 v1.20-9
expect_pass "next-release: signature and non-numeric tags are ignored" \
  next_release v1.2.3 2 v1.2.3-1 v1.2.3 latest v1.2.3-rc1 sha256-abc.sig v1.2.3-1.att
expect_fail "next-release: a version is required" "" bash -c 'echo | scripts/next-release.sh'
expect_pass "next-release: a snapshot name counts its own releases, not its base release's" \
  next_release v1.4.0_git20261215.ea27121 3 v1.4.0-7 v1.4.0_git20261215.ea27121-1 v1.4.0_git20261215.ea27121-2 v1.4.0_git20261215_2.0abc123-5
expect_pass "next-release: a base release does not count a snapshot's releases" \
  next_release v1.4.0 2 v1.4.0-1 v1.4.0_git20261215.ea27121-9

# -------------------------------------------------------- notify-slack.sh
# Stub: curl answers with STUB_BODY and STUB_CODE and records its arguments.
RH="$TMP/rh"
mkdir -p "$RH/bin"
cat >"$RH/bin/curl" <<'STUB'
#!/usr/bin/env bash
cat >/dev/null # the request config, with the webhook, arrives on stdin
printf '%s\n' "$*" >>"$RH_LOG/curl.args"
out=""
while [ $# -gt 0 ]; do
  case "$1" in -o) out=$2; shift ;; esac
  shift
done
[ -n "$out" ] && printf '%s' "$STUB_BODY" >"$out"
printf '%s' "$STUB_CODE"
STUB
chmod +x "$RH/bin/curl"
rh() { # runs a script with the stubs first on PATH and a fresh log dir
  rm -rf "$RH/log" && mkdir -p "$RH/log"
  RH_LOG="$RH/log" ENGINE=docker PATH="$RH/bin:$PATH" "$@"
}

# notify-slack.sh: tells a Slack channel an image was published (story N.1).
# The webhook address is a secret: whoever has it can post to the channel.
HOOK=https://hooks.slack.com/services/T000/B000/HOOKSECRETPART
REF_=ghcr.io/stakater/ubi/example@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
notify() { rh env SLACK_WEBHOOK_URL="$1" STUB_CODE="$2" STUB_BODY=ok scripts/notify-slack.sh example v1.2.3-4 "$REF_"; }
expect_pass "notify-slack: posts when Slack answers 200" notify "$HOOK" 200
expect_pass "notify-slack: the webhook address is not passed on curl's command line" \
  bash -c "$(declare -f rh notify); RH='$RH' REF_='$REF_'; notify '$HOOK' 200 >/dev/null 2>&1; ! grep -q HOOKSECRETPART '$RH/log/curl.args'"
expect_pass "notify-slack: never prints the webhook address" \
  bash -c "$(declare -f rh notify); RH='$RH' REF_='$REF_'; ! notify '$HOOK' 200 2>&1 | grep -q HOOKSECRETPART"
expect_fail "notify-slack: an answer other than 200 fails" "HTTP 404" notify "$HOOK" 404
expect_fail "notify-slack: an address that is not a Slack webhook is refused" "not a Slack" notify "https://example.com/hook" 200
expect_pass "notify-slack: and it is not printed when refused" \
  bash -c "$(declare -f rh notify); RH='$RH' REF_='$REF_'; ! notify 'https://example.com/REFUSEDSECRET' 200 2>&1 | grep -q REFUSEDSECRET"
notify_rc() { local rc=0; notify "$1" 200 >/dev/null 2>&1 || rc=$?; [ "$rc" = "$2" ]; }
expect_pass "notify-slack: no webhook configured exits 3 (not sent, not a failure)" notify_rc "" 3
expect_pass "notify-slack: and says a person must add the secret" \
  bash -c "$(declare -f rh notify); RH='$RH' REF_='$REF_'; notify '' 200 2>&1 | grep -q SLACK_WEBHOOK_URL"
payload() { scripts/notify-slack.sh --print example v1.2.3-4 "$REF_"; }
expect_pass "notify-slack: the message names the image, the release and the digest reference" \
  bash -c "$(declare -f payload); REF_='$REF_'; payload | jq -e '.text | (contains(\"example\") and contains(\"v1.2.3-4\") and contains(\"$REF_\"))' >/dev/null"
expect_pass "notify-slack: the message links the image's page on the catalogue site" \
  bash -c "$(declare -f payload); REF_='$REF_'; payload | jq -e '.text | contains(\"https://stakater.github.io/hardened-images/image.html?name=example\")' >/dev/null"
expect_fail "notify-slack: a reference that is not by digest is refused" "digest" scripts/notify-slack.sh --print example v1.2.3-4 ghcr.io/stakater/ubi/example:v1.2.3-4

# ------------------------------------------------------------ previous-release.sh
# The upgrade test's previous release is read from a private package: both
# crane calls (the tags, then the digest) must carry the engine's login. A
# stand-in docker answers ls and digest only when the login file is mounted.
PRL="$TMP/prev-login"
mkdir -p "$PRL/bin" "$PRL/cfg"
printf '{"auths":{"ghcr.io":{"auth":"eDp5"}}}\n' >"$PRL/cfg/config.json"
cat >"$PRL/bin/docker" <<STUB
#!/usr/bin/env bash
case " \$* " in
  *" ls ghcr.io/stakater/ubi/image-good "* | *" digest ghcr.io/stakater/ubi/image-good:"*)
    [[ " \$* " == *" -v $PRL/cfg/config.json:/auth/config.json:ro "* ]] || { echo "UNAUTHORIZED: authentication required" >&2; exit 1; }
    case " \$* " in *" ls "*) echo v1.2.3-1 ;; *) echo sha256:$(printf 'a%.0s' {1..64}) ;; esac
    exit 0 ;;
esac
env -u DOCKER_CONFIG "$(command -v "${ENGINE:-docker}")" "\$@"
STUB
chmod +x "$PRL/bin/docker"
prev_login() {
  local got
  got=$(env ENGINE=docker PATH="$PRL/bin:$PATH" DOCKER_CONFIG="$PRL/cfg" scripts/previous-release.sh "$FIX/image-good" 2>&1) || { echo "got: $got"; return 1; }
  [ "$(tail -n 1 <<<"$got")" = "ghcr.io/stakater/ubi/image-good@sha256:$(printf 'a%.0s' {1..64})" ] || { echo "got: $got"; return 1; }
}
expect_pass "previous-release: a private package's digest is read with the engine's login" prev_login

# ------------------------------------------------------------ list-tags.sh
# The stub engine of the prelude stands in for crane. Getting this wrong
# reuses a release number, so only an explicit "this repository does not
# exist" may count as "no tags".
# list_tags <rc> <engine output>: runs list-tags.sh against the stub
list_tags() {
  STUB_RC=$1 STUB_OUT=$2 ENGINE="$STUB_ENGINE" REGISTRY_AUTH_FILE=/nonexistent \
    scripts/list-tags.sh registry.example/repo
}
tags_are() { # <expected lines, space separated> <rc> <engine output>
  local got
  got=$(list_tags "$2" "$3" 2>/dev/null | tr '\n' ' ') || return 1
  [ "$got" = "$1" ] || {
    echo "expected '$1', got '$got'"
    return 1
  }
}
expect_pass "list-tags: prints the tags the registry returns" \
  tags_are "v1.2.3-1 v1.2.3-2 " 0 "v1.2.3-1
v1.2.3-2"
expect_pass "list-tags: an existing repository with no tags is empty" tags_are "" 0 ""
expect_pass "list-tags: a repository the registry does not know is empty" \
  tags_are "" 1 'Error: reading tags for registry.example/repo: GET https://registry.example/v2/repo/tags/list: NAME_UNKNOWN: repository name not known to registry'
while IFS='|' read -r name out; do
  [ -z "$name" ] && continue
  expect_fail "list-tags: $name is an error, not 'no tags'" "could not list tags" list_tags 1 "$out"
done <<'CASES'
connection refused|level=fatal msg="pinging container registry: dial tcp 10.0.0.1:5000: connect: connection refused"
DNS failure|level=fatal msg="dial tcp: lookup registry.example: no such host"
unauthorized|level=fatal msg="fetching tags list: unauthorized: access to the requested resource is not authorized"
a tool image that could not be pulled|docker: Error response from daemon: manifest for gcr.io/x@sha256:abc not found: manifest unknown: manifest unknown
a timeout|level=fatal msg="fetching tags list: context deadline exceeded"
an empty error|
CASES
# The engine prints progress on stderr the first time it pulls the tool image.
# That must not be mistaken for tags, nor make a good answer look bad.
NOISY_ENGINE="$TMP/noisy-engine"
cat >"$NOISY_ENGINE" <<'STUB'
#!/usr/bin/env bash
echo "Unable to find image 'gcr.io/go-containerregistry/crane:v0' locally" >&2
echo "v0: Pulling from go-containerregistry/crane" >&2
printf 'v1.2.3-1\nv1.2.3-2\n'
STUB
chmod +x "$NOISY_ENGINE"
noisy_tags() {
  local got
  got=$(ENGINE="$NOISY_ENGINE" REGISTRY_AUTH_FILE=/nonexistent scripts/list-tags.sh registry.example/repo 2>/dev/null | tr '\n' ' ') || return 1
  [ "$got" = "v1.2.3-1 v1.2.3-2 " ] || {
    echo "got '$got'"
    return 1
  }
}
expect_pass "list-tags: the engine's pull messages on stderr are not treated as output" noisy_tags
# A pipe hides the left side's failure unless the shell has pipefail, and
# GitHub's default shell does not. A failed listing then reads as "no tags".
no_piped_listing() {
  ! grep -nE 'list-tags\.sh[^|#]*\|' .github/workflows/*.yaml
}
expect_pass "workflows: list-tags.sh is never piped, so its failure cannot be swallowed" no_piped_listing
every_workflow_job_uses_pipefail() {
  local f
  for f in .github/workflows/*.yaml; do
    grep -q 'run:' "$f" || continue
    grep -qE '^ +shell: bash$' "$f" || {
      echo "$f has run steps but no 'defaults: run: shell: bash' (which enables pipefail)"
      return 1
    }
  done
}
expect_pass "workflows: every workflow with run steps sets shell: bash (pipefail)" every_workflow_job_uses_pipefail

# Hardened Actions (Jira SA-9816, docs/hardened-actions.md). Each rule runs on
# the real workflows and on a broken one, so it is shown to fail. Arguments:
# workflow files.
# SA-9819: a read-only token unless a job asks for more. A reusable workflow
# (only workflow_call) leaves it out: its caller's grant is the ceiling.
workflows_declare_permissions() {
  local f triggers bad=0
  for f in "$@"; do
    if grep -nE '^[[:space:]]*permissions:[[:space:]]*write-all' "$f"; then
      echo "$f: write-all"
      bad=1
    fi
    grep -qE '^permissions:' "$f" && continue
    triggers=$(awk '/^on:/ { on = 1; next } on && /^[^ #]/ { exit } on && /^  [a-z_]+:/ { sub(/:.*/, ""); sub(/^ +/, ""); print }' "$f")
    [ "$triggers" = workflow_call ] && continue
    echo "$f: no top-level permissions"
    bad=1
  done
  return $bad
}
expect_pass "workflows: every workflow declares top-level permissions, none write-all" \
  workflows_declare_permissions "${WORKFLOW_FILES[@]}"
expect_fail "workflows: a workflow with write-all is rejected" "write-all" \
  workflows_declare_permissions "$FIX/bad/workflows/insecure.yaml"
sed '/^permissions:/d' "$FIX/bad/workflows/insecure.yaml" >"$TMP/no-permissions.yaml"
expect_fail "workflows: a workflow without top-level permissions is rejected" "no top-level permissions" \
  workflows_declare_permissions "$TMP/no-permissions.yaml"

# SA-9821: harden-runner is the first step of every job, so it sees all egress.
# One exemption, by label: a job on the self-hosted OpenShift runner
# (openshift-smoke). harden-runner's action monitors a GitHub-hosted VM; on a
# runner pod in a cluster it does nothing without StepSecurity's own agent
# installed there, so the step would claim monitoring that does not happen
# (docs/hardened-actions.md). Any other runner still needs it.
# One exemption by name (owner, 2026-12-05, SA-9969/SA-9977): the job
# "analysis" in scorecard.yaml, because the Scorecard API accepts published
# results only from a job of its allow-listed actions, and a stakater/actions
# harden-runner is not on it.
jobs_start_with_harden_runner() {
  awk '
    /^  [A-Za-z0-9_-]+:/ { exempt = 0; job = $1; sub(/:$/, "", job) }
    /^ +steps:$/ && job == "analysis" && FILENAME ~ /(^|\/)scorecard\.yaml$/ { exempt = 1 }
    /^    runs-on:.*openshift-smoke/ { exempt = 1 }
    /^    runs-on:[[:space:]]*hardened-images-build[[:space:]]*$/ { exempt = 1 }
    /^ +steps:$/ { want = 1; next }
    want && /^ *(#.*)?$/ { next }
    want {
      if (!exempt && $0 !~ /^ +- uses: stakater\/actions\/harden-runner@/) { print FILENAME ":" FNR ": first step is not harden-runner: " $0; bad = 1 }
      want = 0
    }
    END { exit bad }
  ' "$@"
}
expect_pass "workflows: every job's first step is harden-runner" \
  jobs_start_with_harden_runner "${WORKFLOW_FILES[@]}"
expect_fail "workflows: a job that does not start with harden-runner is rejected" "first step is not harden-runner" \
  jobs_start_with_harden_runner "$FIX/bad/workflows/insecure.yaml"
expect_pass "workflows: a job on the OpenShift runner (openshift-smoke) is exempt from harden-runner" \
  jobs_start_with_harden_runner "$FIX/bad/workflows/self-hosted.yaml"
sed 's/openshift-smoke/some-other-runner/' "$FIX/bad/workflows/self-hosted.yaml" >"$TMP/other-self-hosted.yaml"
expect_fail "workflows: any other self-hosted runner still needs harden-runner first" "first step is not harden-runner" \
  jobs_start_with_harden_runner "$TMP/other-self-hosted.yaml"
# The build runners (ADR-007 rev 7) are runner pods too: exempt, by their label.
printf 'jobs:\n  a:\n    runs-on: hardened-images-build\n    steps:\n      - uses: stakater/actions/checkout@x\n' >"$TMP/build-runner-hr.yaml"
expect_pass "workflows: a job on the build runners (hardened-images-build) is exempt from harden-runner" \
  jobs_start_with_harden_runner "$TMP/build-runner-hr.yaml"
sed 's/hardened-images-build/hardened-images-builder/' "$TMP/build-runner-hr.yaml" >"$TMP/build-runner-hr2.yaml"
expect_fail "workflows: a label that only starts like the build runners' still needs harden-runner first" "first step is not harden-runner" \
  jobs_start_with_harden_runner "$TMP/build-runner-hr2.yaml"
mkdir -p "$TMP/sc"
printf 'jobs:\n  analysis:\n    runs-on: ubuntu-latest\n    steps:\n      - uses: ossf/scorecard-action@x\n' >"$TMP/sc/scorecard.yaml"
expect_pass "workflows: the Scorecard job (scorecard.yaml, analysis) is exempt from harden-runner" \
  jobs_start_with_harden_runner "$TMP/sc/scorecard.yaml"
cp "$TMP/sc/scorecard.yaml" "$TMP/sc/other.yaml"
expect_fail "workflows: a job named analysis in another workflow still needs harden-runner first" "first step is not harden-runner" \
  jobs_start_with_harden_runner "$TMP/sc/other.yaml"
mkdir -p "$TMP/sc2"
sed 's/  analysis:/  upload:/' "$TMP/sc/scorecard.yaml" >"$TMP/sc2/scorecard.yaml"
expect_fail "workflows: any other job in scorecard.yaml still needs harden-runner first" "first step is not harden-runner" \
  jobs_start_with_harden_runner "$TMP/sc2/scorecard.yaml"
sed 's|stakater/actions/harden-runner|step-security/harden-runner|' .github/workflows/verify.yaml >"$TMP/sc/upstream-hr.yaml"
expect_fail "workflows: step-security/harden-runner no longer counts" "first step is not harden-runner" \
  jobs_start_with_harden_runner "$TMP/sc/upstream-hr.yaml"

# SA-9818: every action by a full commit SHA, with the version in a comment,
# which Renovate keeps current. This repository's own reusable workflows (./)
# are this commit.
actions_pinned_by_sha() {
  ! grep -nE '^[[:space:]]*(- )?uses:' "$@" |
    grep -vE 'uses: \./' |
    grep -vE 'uses: [^ @]+@[0-9a-f]{40} # v[0-9][^ ]*( |$)'
}
expect_pass "workflows: every action is pinned by commit SHA with a version comment" \
  actions_pinned_by_sha "${WORKFLOW_FILES[@]}"
expect_fail "workflows: an action used by tag is rejected" "actions/checkout@v6" \
  actions_pinned_by_sha "$FIX/bad/workflows/insecure.yaml"

# SA-9969 (ADR-002 of stakater/actions): a workflow uses only
# stakater/actions/<name>@<sha> # vX.Y.Z, a reusable workflow of
# stakater/.github pinned the same way, or this repository's own (./).
# One exception, by name (owner's "minimal exception", 2026-12-05, SA-9977):
# the job "analysis" in scorecard.yaml may use ossf/scorecard-action and
# actions/upload-artifact, pinned, because the Scorecard API accepts published
# results only from a job of its allow-listed actions
# (docs/hardened-actions.md). Nothing else, anywhere.
SCORECARD_JOB_EXCEPTIONS='ossf/scorecard-action|actions/upload-artifact'
actions_only_stakater() {
  awk -v sc="^($SCORECARD_JOB_EXCEPTIONS)@" '
    function pinned(u, sha) {
      if (u !~ /@[0-9a-f]+ # v[0-9]+\.[0-9]+\.[0-9]+$/) return 0
      sha = u; sub(/^[^@]*@/, "", sha); sub(/ .*/, "", sha)
      return length(sha) == 40
    }
    /^  [A-Za-z0-9_-]+:/ { job = $1; sub(/:$/, "", job) }
    /^[[:space:]]*(- )?uses:/ {
      u = $0; sub(/^[[:space:]]*(- )?uses:[[:space:]]*/, "", u)
      if (u ~ /^\.\//) ok = 1
      else if (u ~ /^stakater\/actions\/[a-z0-9-]+@/) ok = pinned(u)
      else if (u ~ /^stakater\/\.github\/\.github\/workflows\/[A-Za-z0-9_.-]+\.ya?ml@/) ok = pinned(u)
      else if (u ~ sc && job == "analysis" && FILENAME ~ /(^|\/)scorecard\.yaml$/) ok = pinned(u)
      else ok = 0
      if (!ok) { print FILENAME ":" FNR ": not a pinned stakater/actions action: " u; bad = 1 }
    }
    END { exit bad }
  ' "$@"
}
expect_pass "workflows: every action comes from stakater/actions (or stakater/.github), pinned" \
  actions_only_stakater "${WORKFLOW_FILES[@]}"
expect_fail "workflows: a third-party action is rejected" "not a pinned stakater/actions action: actions/checkout@v6" \
  actions_only_stakater "$FIX/bad/workflows/insecure.yaml"
mkdir -p "$TMP/own"
cat >"$TMP/own/owners.yaml" <<'EOF'
jobs:
  build:
    steps:
      - uses: stakater/actions/checkout@1e3052583b9ecd99901fe4b8281a1ac8a6adff5b # v0.3.0
      - uses: stakater/.github/.github/workflows/x.yaml@1e3052583b9ecd99901fe4b8281a1ac8a6adff5b # v1.0.0
EOF
expect_pass "workflows: stakater/actions and stakater/.github, pinned, are accepted" \
  actions_only_stakater "$TMP/own/owners.yaml"
sed 's|stakater/actions/checkout@|step-security/harden-runner@|' "$TMP/own/owners.yaml" >"$TMP/own/other-owner.yaml"
expect_fail "workflows: a third-party action pinned by SHA is still rejected" "step-security/harden-runner" \
  actions_only_stakater "$TMP/own/other-owner.yaml"
sed 's|checkout@1e3052583b9ecd99901fe4b8281a1ac8a6adff5b # v0.3.0|checkout@v0.3.0|' "$TMP/own/owners.yaml" >"$TMP/own/stakater-tag.yaml"
expect_fail "workflows: a stakater/actions action used by tag is rejected" "stakater/actions/checkout@v0.3.0" \
  actions_only_stakater "$TMP/own/stakater-tag.yaml"
printf 'jobs:\n  analysis:\n    steps:\n      - uses: ossf/scorecard-action@23f22cd43608bae7a1f1fa2603d7314dee9538a5 # v2.6.0\n      - uses: actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9 # v7.0.2\n' >"$TMP/own/scorecard.yaml"
expect_pass "workflows: the Scorecard job keeps scorecard-action and upload-artifact" \
  actions_only_stakater "$TMP/own/scorecard.yaml"
mkdir -p "$TMP/own/sc-checkout" "$TMP/own/sc-tag"
sed 's|ossf/scorecard-action@|actions/checkout@|' "$TMP/own/scorecard.yaml" >"$TMP/own/sc-checkout/scorecard.yaml"
expect_fail "workflows: the Scorecard job may not add another third-party action" "actions/checkout@" \
  actions_only_stakater "$TMP/own/sc-checkout/scorecard.yaml"
mkdir -p "$TMP/own/sc-job"
sed 's/  analysis:/  upload:/' "$TMP/own/scorecard.yaml" >"$TMP/own/sc-job/scorecard.yaml"
expect_fail "workflows: another job in scorecard.yaml may not use them" "ossf/scorecard-action@" \
  actions_only_stakater "$TMP/own/sc-job/scorecard.yaml"
cp "$TMP/own/scorecard.yaml" "$TMP/own/other.yaml"
expect_fail "workflows: a job named analysis in another workflow may not use them" "actions/upload-artifact@" \
  actions_only_stakater "$TMP/own/other.yaml"
sed 's|scorecard-action@23f22cd43608bae7a1f1fa2603d7314dee9538a5 # v2.6.0|scorecard-action@v2.6.0|' "$TMP/own/scorecard.yaml" >"$TMP/own/sc-tag/scorecard.yaml"
expect_fail "workflows: the Scorecard job's actions must still be pinned by SHA" "ossf/scorecard-action@v2.6.0" \
  actions_only_stakater "$TMP/own/sc-tag/scorecard.yaml"
# ADR-007 rev 4: the self-hosted OpenShift runner only runs an already
# published digest on its cluster. A self-hosted runner must never run a pull
# request's code, so a job on it lives in no workflow a pull request triggers,
# and its own if: refuses pull-request events too: build-certify.yaml is called
# by images.yaml on pull requests, and a called workflow sees the caller's
# event. It holds no secret and only a read token, and every such job shares
# one concurrency group, because they share one cluster. The group queues
# (queue: max): with GitHub's default of one pending job per group, a third
# job waiting for the cluster cancels the one already waiting, so a daily
# re-test of one job per image, or a publish of several images, would lose
# runs (story P.2f). The read token may read packages too, and the job may
# log in to GHCR with it (secrets.GITHUB_TOKEN, the job's own token): the
# packages are private (story DS.3, SA-10986). Any other secret still fails.
self_hosted_rules() {
  local f bad=0 triggers job runs cond perm sec grp queue
  for f in "$@"; do
    triggers=$(awk '/^on:/ { on = 1; next } on && /^[^ #]/ { exit } on && /^  [a-z_]+:/ { sub(/:.*/, ""); sub(/^ +/, ""); print }' "$f")
    while IFS='|' read -r job runs cond perm sec grp queue; do
      [[ "$runs" == *self-hosted* ]] || continue
      if grep -qxE 'pull_request|pull_request_target' <<<"$triggers"; then
        echo "$f: job $job runs on a self-hosted runner in a workflow that pull requests trigger"
        bad=1
      fi
      if [[ "$cond" != *"github.event_name != 'pull_request'"* || "$cond" != *"github.event_name != 'pull_request_target'"* ]]; then
        echo "$f: job $job runs on a self-hosted runner without refusing pull-request events in its if:"
        bad=1
      fi
      if [ "$sec" = yes ] && job_block "$f" "$job" | grep -oE 'secrets\.[A-Za-z0-9_]+' | grep -vqx 'secrets\.GITHUB_TOKEN'; then
        echo "$f: job $job runs on a self-hosted runner and uses a secret"
        bad=1
      fi
      if [ "$perm" != "permissions: contents:read" ] && [ "$perm" != "permissions: contents:read packages:read" ]; then
        echo "$f: job $job runs on a self-hosted runner and must ask for contents: read (and packages: read) and nothing else (has: ${perm:-none})"
        bad=1
      fi
      # A parallel job (story P.2l) waits on the cluster lock's session and
      # group Leases instead, which scripts/test-scope.sh names for its image.
      if [ -z "$grp" ] && grep -q 'scripts/test-scope.sh --locks' <<<"$(job_block "$f" "$job")"; then
        continue
      fi
      if [ "$grp" != openshift-smoke ]; then
        echo "$f: job $job runs on a self-hosted runner outside the one concurrency group openshift-smoke"
        bad=1
      fi
      if [ "$queue" != max ]; then
        echo "$f: job $job runs on a self-hosted runner without queue: max, so a job waiting for the cluster can be cancelled by the next"
        bad=1
      fi
    done < <(workflow_jobs "$f")
  done
  return $bad
}
expect_pass "workflows: self-hosted jobs are unreachable from pull requests, hold no secret, read only, one queued concurrency group" \
  self_hosted_rules "${WORKFLOW_FILES[@]}"
self_hosted_count() {
  local got
  got=$(grep -lE '^    runs-on:.*self-hosted' .github/workflows/*.yaml | paste -sd' ' -)
  [ "$got" = '.github/workflows/build-certify.yaml .github/workflows/cluster-hygiene.yaml .github/workflows/openshift-janitor.yaml .github/workflows/retest.yaml' ] || {
    echo "self-hosted jobs in: $got"
    return 1
  }
}
expect_pass "workflows: the self-hosted runner is used by build-certify (level 2), retest, the janitor and cluster hygiene only" self_hosted_count
expect_fail "workflows: a self-hosted job in a workflow pull requests trigger is rejected" "workflow that pull requests trigger" \
  self_hosted_rules "$FIX/bad/workflows/self-hosted.yaml"
expect_fail "workflows: a self-hosted job without the pull-request guard in its if: is rejected" "without refusing pull-request events" \
  self_hosted_rules "$FIX/bad/workflows/self-hosted.yaml"
expect_fail "workflows: a self-hosted job whose concurrency group does not queue is rejected" "without queue: max" \
  self_hosted_rules "$FIX/bad/workflows/self-hosted.yaml"
expect_fail "workflows: a self-hosted job that uses a secret is rejected" "uses a secret" \
  self_hosted_rules "$FIX/bad/workflows/self-hosted.yaml"
expect_fail "workflows: a self-hosted job with more than a read token is rejected" "contents: read \(and packages: read\) and nothing else" \
  self_hosted_rules "$FIX/bad/workflows/self-hosted.yaml"
# SA-10986: a read token that reads packages, and a GHCR login with the job's
# own token, pass; packages: write, or any other secret beside it, does not.
sh_job() { # <name> <permission lines> <password expression>
  # shellcheck disable=SC2016 # a workflow's own expressions, not expanded here
  printf 'name: x\non:\n  workflow_dispatch:\npermissions:\n  contents: read\njobs:\n  cluster:\n    if: ${{ github.event_name != %s && github.event_name != %s }}\n    runs-on: [self-hosted, openshift-smoke]\n    concurrency:\n      group: openshift-smoke\n      queue: max\n    permissions:\n%b\n    steps:\n      - uses: stakater/actions/docker-login@x\n        with:\n          password: ${{ %s }}\n' \
    "'pull_request'" "'pull_request_target'" "$2" "$3" >"$TMP/sh-$1.yaml"
  echo "$TMP/sh-$1.yaml"
}
expect_pass "workflows: a self-hosted job may read packages and log in to GHCR with its own token" \
  self_hosted_rules "$(sh_job read '      contents: read\n      packages: read' secrets.GITHUB_TOKEN)"
expect_fail "workflows: a self-hosted job with packages: write is rejected" "contents: read \(and packages: read\) and nothing else" \
  self_hosted_rules "$(sh_job write '      contents: read\n      packages: write' secrets.GITHUB_TOKEN)"
expect_fail "workflows: a self-hosted job that logs in with another secret is rejected" "uses a secret" \
  self_hosted_rules "$(sh_job other '      contents: read\n      packages: read' secrets.GHCR_PAT)"
expect_fail "workflows: a self-hosted job outside the cluster's concurrency group is rejected" "one concurrency group" \
  self_hosted_rules "$FIX/bad/workflows/self-hosted.yaml"
# The guard alone, in a called workflow: a workflow_call workflow is reached
# from whatever calls it, so the if: must hold even with no pull_request here.
sed -e 's/^  pull_request:$/  workflow_call:/' "$FIX/bad/workflows/self-hosted.yaml" >"$TMP/called-self-hosted.yaml"
expect_fail "workflows: a called workflow's self-hosted job still needs the pull-request guard" "without refusing pull-request events" \
  self_hosted_rules "$TMP/called-self-hosted.yaml"
# SA-9932: a site deploy on main is never cancelled by the next one. With
# cancel-in-progress: true, merges in quick succession cancelled every deploy
# and the site stayed stale. Only pull-request runs may cancel each other;
# on main GitHub keeps the running deploy and the newest pending one.
site_deploys_queue() {
  grep -A6 '^concurrency:' .github/workflows/site.yaml |
    grep -qxF "  cancel-in-progress: \${{ github.event_name == 'pull_request' }}"
}
expect_pass "workflows: the site's deploys on main queue, only pull-request runs cancel each other" site_deploys_queue
openshift_result_waits() {
  grep -A3 '^  openshift-result:$' .github/workflows/build-certify.yaml | grep -q 'needs: \[build, release, openshift\]'
}
expect_pass "workflows: the OpenShift result is attested only after the openshift job" openshift_result_waits
expect_fail "list-tags: success with output that is not a list of tags is an error" "could not list tags" \
  list_tags 0 'Error: something went wrong'

tag_free() { # <tag> <engine output>
  STUB_RC=0 STUB_OUT=$2 ENGINE="$STUB_ENGINE" REGISTRY_AUTH_FILE=/nonexistent \
    scripts/assert-tag-free.sh registry.example/repo "$1"
}
expect_pass "assert-tag-free: a tag that does not exist is free" tag_free v1.2.3-2 'v1.2.3-1'
expect_fail "assert-tag-free: an existing tag is refused" "already exists" tag_free v1.2.3-1 'v1.2.3-1'
expect_pass "assert-tag-free: a tag that only shares a prefix is free" tag_free v1.2.3-1 'v1.2.3-10'
expect_fail "assert-tag-free: if the tags cannot be listed, it refuses" "could not list tags" \
  env STUB_RC=1 STUB_OUT="connection refused" ENGINE="$STUB_ENGINE" REGISTRY_AUTH_FILE=/nonexistent \
  scripts/assert-tag-free.sh registry.example/repo v1.2.3-1

# ---------------------------------------------------------- publish-plan.sh
# What a publish does with an image (ADR-002 rev 27): where it is staged,
# its version, its visibility, and whether it runs on OpenShift. Nothing about
# Red Hat.
plan_image() { # <case>: the good fixture
  local dir="$TMP/plan/$1/image-good"
  mkdir -p "$dir"
  cp "$FIX/image-good/image.yaml" "$dir/image.yaml"
  echo "$dir"
}
plan_has() { # capture first: see hook_runs for why not to pipe into grep -q
  local out
  out=$(scripts/publish-plan.sh "$1") || return 1
  grep -qx -- "$2" <<<"$out"
}
d=$(plan_image good)
expect_pass "publish-plan: version comes from image.yaml" plan_has "$d" "version=v1.2.3"
expect_pass "publish-plan: the staging repository is on GHCR" plan_has "$d" "staging_repository=ghcr.io/stakater/ubi/image-good"
# An image in staging has passed our checks; nothing is certified.
staging_not_called_certified() {
  local out
  out=$(scripts/publish-plan.sh "$d") || return 1
  ! printf '%s\n' "$out" | grep '^staging_repository=' | grep -qi certified
}
expect_pass "publish-plan: the staging path does not say 'certified'" staging_not_called_certified
no_red_hat_in_plan() { # <dir>
  local out
  out=$(scripts/publish-plan.sh "$1") || return 1
  ! grep -nE '^(publishable|reason|component_id|repository|registry_username)=|redhat' <<<"$out"
}
expect_pass "publish-plan: prints nothing about Red Hat (ADR-002 rev 27)" no_red_hat_in_plan "$d"
ds=$(plan_image stale)
printf 'redhat:\n  componentId: "0123456789abcdef01234567"\n' >>"$ds/image.yaml"
expect_pass "publish-plan: a stale redhat: block changes nothing" no_red_hat_in_plan "$ds"
expect_pass "publish-plan: an image runs on OpenShift when it is published" plan_has "$d" "openshift=true"
dw=$(plan_image waived)
sed -i.bak 's/^test:/test:\
  openshiftWaiver:\
    reason: "vanilla Kubernetes only"\
    until: 2027-01-20/' "$dw/image.yaml" && rm -f "$dw/image.yaml.bak"
expect_pass "publish-plan: an image with test.openshiftWaiver does not (as the daily re-test)" plan_has "$dw" "openshift=false"
expect_pass "publish-plan: staging is private unless image.yaml says otherwise" plan_has "$d" "staging_visibility=private"
printf 'staging:\n  visibility: public\n' >>"$d/image.yaml"
expect_pass "publish-plan: a declared public image is reported as public" plan_has "$d" "staging_visibility=public"

# ------------------------------------------------------ assert-visibility.sh
# A staging package's real visibility must not be more open than image.yaml
# declares (ADR-002 rev 6). A stub curl stands in for the registry:
# STUB_TOKEN_BODY is the token endpoint's answer, STUB_CODE the HTTP status of
# the anonymous tags request.
STUB_BIN="$TMP/stub-bin"
mkdir -p "$STUB_BIN"
cat >"$STUB_BIN/curl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"/token?"*) printf '%s' "$STUB_TOKEN_BODY" ;;
  *) printf '%s' "$STUB_CODE" ;;
esac
exit "${STUB_CURL_RC:-0}"
STUB
chmod +x "$STUB_BIN/curl"
visibility() { # <declared> <token body> <http code> [curl rc]
  STUB_TOKEN_BODY=$2 STUB_CODE=$3 STUB_CURL_RC=${4:-0} PATH="$STUB_BIN:$PATH" \
    scripts/assert-visibility.sh ghcr.io/stakater/ubi/example "$1"
}
TOK='{"token":"t"}'
# declared | http code | pass or the text the failure must contain
while IFS='|' read -r declared code want; do
  [ -z "$declared" ] && continue
  if [ "$want" = "pass" ]; then
    expect_pass "assert-visibility: declared $declared, registry answers $code: passes" visibility "$declared" "$TOK" "$code"
  else
    expect_fail "assert-visibility: declared $declared, registry answers $code: fails" "$want" visibility "$declared" "$TOK" "$code"
  fi
done <<'CASES'
private|401|pass
private|403|pass
private|404|pass
private|200|PUBLIC
private|500|could not tell
public|200|pass
public|404|pass
public|401|pass
public|500|could not tell
CASES
expect_pass "assert-visibility: declared public but actually private is allowed, with a warning" \
  bash -c "STUB_TOKEN_BODY='$TOK' STUB_CODE=401 PATH='$STUB_BIN':\$PATH scripts/assert-visibility.sh ghcr.io/stakater/ubi/example public 2>&1 | grep -qi 'declared public'"
expect_fail "assert-visibility: a network failure fails, it is never assumed private" "could not tell" visibility private '' 000 7
expect_fail "assert-visibility: an unknown declaration is refused" "public or private" visibility internal "$TOK" 401
expect_fail "assert-visibility: a repository outside ghcr.io is refused" "ghcr.io" \
  env PATH="$STUB_BIN:$PATH" scripts/assert-visibility.sh quay.io/x/y private

# ------------------------------------------------------------ copy-image.sh
# The stub prints STUB_OUT for every call; copy-image reads the destination
# digest from it after the copy. D1/D2 (the prelude's) are two different digests.
copy_image() { # <rc> <engine output> <src-ref>
  STUB_RC=$1 STUB_OUT=$2 ENGINE="$STUB_ENGINE" REGISTRY_AUTH_FILE=/nonexistent \
    scripts/copy-image.sh "$3" dst.example/repo v1.2.3-1
}
copy_prints() {
  local out
  out=$(copy_image "$@" 2>/dev/null) || return 1
  [ "$out" = "dst.example/repo@$D1" ] || {
    echo "got '$out'"
    return 1
  }
}
expect_pass "copy-image: an unchanged digest prints the destination reference" \
  copy_prints 0 "$D1" "src.example/repo@$D1"
expect_fail "copy-image: a digest that changed in transit fails" "digest" copy_image 0 "$D2" "src.example/repo@$D1"
expect_fail "copy-image: a failed copy fails" "" copy_image 1 "connection refused" "src.example/repo@$D1"
expect_fail "copy-image: a source without a digest is refused" "digest" copy_image 0 "$D1" "src.example/repo:v1.2.3-1"

# --------------------------------------------------------- promote-image.sh
# Promotion to Red Hat can be resumed (run 48767719087, 2026-12-11: the copy
# succeeded, Sigstore then did not answer, and the re-run was refused because
# the tag existed). A tag that already holds the staged digest is that same
# promotion; a tag holding anything else is never overwritten (ADR-002 rule 3).
# The stub answers crane by subcommand and records every copy.
PROMOTE_ENGINE="$TMP/promote-engine"
cat >"$PROMOTE_ENGINE" <<'STUB'
#!/usr/bin/env bash
case " $* " in
  *" ls "*)
    printf '%s\n' "$STUB_TAGS"
    exit "${STUB_LS_RC:-0}"
    ;;
  *" copy "*) echo copy >>"$STUB_LOG" ;;
  *" digest "*)
    printf '%s\n' "$STUB_DIGEST"
    exit "${STUB_DIGEST_RC:-0}"
    ;;
esac
STUB
chmod +x "$PROMOTE_ENGINE"
promote() { # <tags at the destination> <digest the destination tag holds> [VAR=value...]
  local tags=$1 digest=$2
  shift 2
  rm -f "$TMP/promote.log"
  env STUB_TAGS="$tags" STUB_DIGEST="$digest" STUB_LOG="$TMP/promote.log" ENGINE="$PROMOTE_ENGINE" \
    REGISTRY_AUTH_FILE=/nonexistent "$@" scripts/promote-image.sh "src.example/repo@$D1" dst.example/repo v1.2.3-1
}
promote_prints() { # <copies expected> <tags> <digest>
  local want=$1 out copies=0
  shift
  out=$(promote "$@" 2>/dev/null) || return 1
  [ -f "$TMP/promote.log" ] && copies=$(grep -c . "$TMP/promote.log")
  [ "$out" = "dst.example/repo@$D1" ] && [ "$copies" = "$want" ] || {
    echo "printed '$out' after $copies copies, expected dst.example/repo@$D1 after $want"
    return 1
  }
}
promote_refuses() { # <pattern> <promote arguments...>: fails with the pattern, and copies nothing
  local pattern=$1 out
  shift
  if out=$(promote "$@" 2>&1); then
    echo "expected failure, but it passed"
    return 1
  fi
  grep -Eq -- "$pattern" <<<"$out" || {
    echo "failed, but not with /$pattern/: $out"
    return 1
  }
  [ ! -s "$TMP/promote.log" ] || {
    echo "it copied over the destination"
    return 1
  }
}
expect_pass "promote-image: a free tag is copied to, and the destination reference printed" \
  promote_prints 1 'v1.2.3-10' "$D1"
expect_pass "promote-image: a tag that already holds the staged digest is resumed, with no second copy" \
  promote_prints 0 'v1.2.3-1' "$D1"
promote_says_resuming() { promote 'v1.2.3-1' "$D1" 2>&1 >/dev/null | grep -q 'already promoted: resuming'; }
expect_pass "promote-image: and says it is resuming" promote_says_resuming
expect_pass "promote-image: a tag that holds another digest is refused, and never overwritten" \
  promote_refuses 'Refusing to overwrite' 'v1.2.3-1' "$D2"
expect_pass "promote-image: if the tags cannot be listed it fails, and the tag is never treated as free" \
  promote_refuses 'could not list tags' 'connection refused' "$D1" STUB_LS_RC=1
expect_pass "promote-image: an existing tag whose digest cannot be read is refused" \
  promote_refuses 'could not read the digest' 'v1.2.3-1' 'connection refused' STUB_DIGEST_RC=1
expect_pass "promote-image: an existing tag whose digest is not a digest is refused" \
  promote_refuses 'Refusing to overwrite' 'v1.2.3-1' ''
# shellcheck disable=SC2016 # literal text of the workflows

# ------------------------------------------------ no tag before the signature
# ADR-002 rev 17 (story P.2k): publish run 48767719087 (2026-12-11) pushed
# release tags, then Sigstore did not answer, and the tags stayed on unsigned
# images for good. Now: push by digest in build, sign and attest in release,
# tag last; nothing after needs less than the tag.
# shellcheck disable=SC2016 # literal text of the workflows
build_pushes_by_digest() {
  local job
  job=$(job_block .github/workflows/build-certify.yaml build)
  grep -qF 'ref=$(scripts/push-image.sh "localhost/stakater/$(basename "$IMAGE_DIR"):build" "$STAGING")' <<<"$job" &&
    in_order "$job" 'scripts/assert-tag-free.sh "$STAGING" "$TAG"' 'scripts/push-image.sh' &&
    ! grep -nE 'cosign|sign-image|promote-image|copy-image|stakater/actions/attest@' <<<"$job"
}
expect_pass "build-certify: the build job pushes by digest with no tag, and signs and tags nothing" build_pushes_by_digest
# shellcheck disable=SC2016 # literal text of the workflows
release_tags_last() {
  local job
  job=$(job_block .github/workflows/build-certify.yaml release)
  grep -qx '    needs: build' <<<"$job" &&
    in_order "$job" 'scripts/sign-image.sh "$REF" "$evidence"' 'stakater/actions/attest@' \
      'scripts/promote-image.sh "$REF" "$STAGING" "$TAG"' 'scripts/test-record.sh' 'scripts/notify-slack.sh' 'published/$name'
}
expect_pass "build-certify: the release job signs and attests, then tags, then announces" release_tags_last
later_jobs_need_the_tag() {
  local f=.github/workflows/build-certify.yaml
  # Captured first: under pipefail, grep -q exits at its match and awk then
  # dies of SIGPIPE, which failed this case at random (SA-10320).
  local os res
  os=$(job_block "$f" openshift) && res=$(job_block "$f" openshift-result) &&
    grep -qx '    needs: \[build, release\]' <<<"$os" &&
    grep -qx '    needs: \[build, release, openshift\]' <<<"$res"
}
expect_pass "build-certify: the OpenShift run and its attested result need the tagged release" later_jobs_need_the_tag
# SA-10320: a job block longer than a pipe's buffer, matched near its top, must
# still pass: piping it into grep -q killed awk with SIGPIPE under pipefail.
jb_big() {
  local d f
  d=$(mktemp -d) && f="$d/w.yaml"
  { echo "jobs:"; echo "  openshift:"; echo "    needs: [build, release]"
    for i in $(seq 1 20000); do echo "      - run: echo line $i padding padding"; done
    echo "  redhat:"; echo "    needs: [build, release, openshift]"; } >"$f"
  local os rh
  os=$(job_block "$f" openshift) && rh=$(job_block "$f" redhat) &&
    grep -qx '    needs: \[build, release\]' <<<"$os" &&
    grep -qx '    needs: \[build, release, openshift\]' <<<"$rh"
}
expect_pass "build-certify: a long job block is matched without SIGPIPE (SA-10320)" jb_big
# shellcheck disable=SC2016 # literal text of the workflows
tools_tags_last() {
  local job
  job=$(job_block .github/workflows/tools.yaml publish)
  in_order "$job" 'scripts/assert-tag-free.sh "$REPO" "$tag"' 'ref=$(scripts/push-image.sh "$LOCAL_REF" "$REPO")' \
    'scripts/cosign-retry.sh sign --yes "$REF"' 'scripts/promote-image.sh "$REF" "$REPO" "$TAG"'
}
expect_pass "tools: the patched Hermeto is pushed by digest, signed, then tagged" tools_tags_last
# Two publishes of one image must not both take release N: the first one's tag
# now comes in a later job than its build, so one image's whole call queues.
# shellcheck disable=SC2016 # literal text of the workflow
publish_one_at_a_time() {
  job_block .github/workflows/publish.yaml publish | grep -A3 '^    concurrency:$' >"$TMP/pub-conc"
  grep -qF 'group: publish-call-${{ matrix.dir }}' "$TMP/pub-conc" &&
    grep -qx '      cancel-in-progress: false' "$TMP/pub-conc" && grep -qx '      queue: max' "$TMP/pub-conc"
}
expect_pass "publish: one image's publishes run one at a time, queued" publish_one_at_a_time
# The call's group must not be the build job's own group: a job that waits
# for its caller's group waits for itself, and GitHub fails it at once, with
# no runner and no log (every publish from 2026-12-14 to 2026-12-15).
# shellcheck disable=SC2016 # literal text of the workflows
publish_groups_differ() {
  local call build
  call=$(job_block .github/workflows/publish.yaml publish | sed -n 's/^      group: //p' | head -n 1)
  build=$(sed -n 's/^      group: //p' .github/workflows/build-certify.yaml | head -n 1)
  [ -n "$call" ] && [ -n "$build" ] || return 1
  # The build job's group as it is when publishing: inputs.publish is true.
  build=${build/\$\{\{ inputs.publish \&\& \'publish\' || github.ref \}\}/publish}
  build=${build/\$\{\{ inputs.image-dir \}\}/\$\{\{ matrix.dir \}\}}
  [ "$call" != "$build" ] || { echo "publish.yaml's group '$call' is build-certify's group when publishing"; return 1; }
}
expect_pass "publish: the call's concurrency group is not its build job's group (no deadlock)" publish_groups_differ

# push-image.sh: saves the image, reads its digest from the archive and
# pushes by that digest with crane. The engine never tags or pushes.
PUSH_ENGINE="$TMP/push-engine"
cat >"$PUSH_ENGINE" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$STUB_LOG"
case "$1" in
  save) [ "${STUB_SAVE_RC:-0}" = 0 ] && : >"$3"; exit "${STUB_SAVE_RC:-0}" ;;
  tag | push) exit 0 ;;
esac
# crane runs as a non-root user (65532): the mounted archive must be readable
# by others, or crane cannot open it (images run 49151479629, 2026-12-13).
for a in "$@"; do
  case "$a" in *:/work:ro)
    d=${a%:/work:ro}
    find "$d" -maxdepth 0 -perm -005 | grep -q . && find "$d/image.tar" -perm -004 | grep -q . || {
      echo "crane (non-root) cannot read $d" >&2
      exit 1
    }
    ;;
  esac
done
case " $* " in
  *" digest --tarball "*) printf '%s\n' "$STUB_DIGEST" ;;
  *" push "*) exit "${STUB_PUSH_RC:-0}" ;;
esac
STUB
chmod +x "$PUSH_ENGINE"
# shellcheck disable=SC2120 # callers pass VAR=value or nothing
push_image() { # [VAR=value...]
  rm -f "$TMP/push.log"
  env STUB_DIGEST="$D1" STUB_LOG="$TMP/push.log" ENGINE="$PUSH_ENGINE" REGISTRY_AUTH_FILE=/nonexistent "$@" \
    scripts/push-image.sh localhost/stakater/x:build dst.example/repo
}
push_by_digest() {
  local out
  # shellcheck disable=SC2119 # no VAR=value here
  out=$(push_image 2>/dev/null) || return 1
  if [ "$out" != "dst.example/repo@$D1" ] || ! grep -qE " push /work/image.tar dst.example/repo@$D1\$" "$TMP/push.log" ||
    grep -nE '^(tag|push) ' "$TMP/push.log"; then
    echo "printed '$out'; calls:"
    cat "$TMP/push.log"
    return 1
  fi
}
expect_pass "push-image: pushes by the archive's digest with crane (which can read it), prints it, and the engine tags nothing" push_by_digest
expect_fail "push-image: a failed save fails" "" push_image STUB_SAVE_RC=1
expect_fail "push-image: an answer that is not a digest fails, and nothing is pushed" "digest" push_image STUB_DIGEST=oops
expect_fail "push-image: a failed push fails" "" push_image STUB_PUSH_RC=1
expect_fail "push-image: a tag argument is refused" "usage" \
  env ENGINE="$PUSH_ENGINE" STUB_LOG=/dev/null scripts/push-image.sh localhost/stakater/x:build dst.example/repo v1.2.3-1

# copy-image.sh with no tag copies to the digest itself.
COPY_ENGINE="$TMP/copy-engine"
cat >"$COPY_ENGINE" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$STUB_LOG"
printf '%s\n' "$STUB_OUT"
STUB
chmod +x "$COPY_ENGINE"
copy_no_tag() {
  local out
  rm -f "$TMP/copy.log"
  out=$(STUB_OUT=$D1 STUB_LOG="$TMP/copy.log" ENGINE="$COPY_ENGINE" REGISTRY_AUTH_FILE=/nonexistent \
    scripts/copy-image.sh "src.example/repo@$D1" dst.example/repo 2>/dev/null) || return 1
  if [ "$out" != "dst.example/repo@$D1" ] || ! grep -qE " copy src.example/repo@$D1 dst.example/repo@$D1\$" "$TMP/copy.log"; then
    echo "printed '$out'; calls:"
    cat "$TMP/copy.log"
    return 1
  fi
}
expect_pass "copy-image: with no tag it copies to the digest, and writes no tag" copy_no_tag
# GHCR answered a read of the tag it had just written with 404
# MANIFEST_UNKNOWN for a moment (publish run 52250133188, grafana-operator,
# SA-11004): the read-back is tried again for that answer, and only for it.
# The stub engine: every copy succeeds; a digest read fails with STUB_ERR the
# first STUB_MISSES times (counted in STUB_N), then prints D1.
LAG_ENGINE="$TMP/lag-engine"
cat >"$LAG_ENGINE" <<'STUB'
#!/usr/bin/env bash
case "$*" in *' digest '*)
  n=$(($(cat "$STUB_N" 2>/dev/null || echo 0) + 1))
  echo "$n" >"$STUB_N"
  if [ "$n" -le "$STUB_MISSES" ]; then echo "$STUB_ERR" >&2; exit 1; fi ;;
esac
printf '%s\n' "$STUB_OUT"
STUB
chmod +x "$LAG_ENGINE"
copy_lag() { # <misses> <error>: copy-image's output, then how many reads it made
  local rc=0
  rm -f "$TMP/lag.n"
  STUB_OUT=$D1 STUB_N="$TMP/lag.n" STUB_MISSES=$1 STUB_ERR=$2 ENGINE="$LAG_ENGINE" REGISTRY_AUTH_FILE=/nonexistent COPY_READBACK_SECONDS=0 \
    scripts/copy-image.sh "src.example/repo@$D1" dst.example/repo v1.2.3-1 || rc=$?
  echo "reads: $(cat "$TMP/lag.n")"
  return "$rc"
}
MU='Error: GET https://ghcr.io/v2/stakater/ubi/x/manifests/v1.2.3-1: MANIFEST_UNKNOWN: manifest unknown'
copy_lag_ok() {
  local out
  out=$(copy_lag 2 "$MU" 2>/dev/null) || return 1
  [ "$out" = "dst.example/repo@$D1
reads: 3" ] || {
    echo "got '$out'"
    return 1
  }
}
expect_pass "copy-image: a tag GHCR does not serve yet right after the copy is read again until it does (SA-11004)" copy_lag_ok
expect_fail "copy-image: a tag that never appears still fails, after a bounded number of reads" \
  "reads: [2-9]$" copy_lag 99 "$MU"
expect_fail "copy-image: any other read-back error fails at once, with no second read" \
  "reads: 1$" copy_lag 99 'UNAUTHORIZED: authentication required'

# sign-image.sh: the signature, then every attestation, all on the digest.
SIGN_BIN="$TMP/sign-bin"
mkdir -p "$SIGN_BIN" "$TMP/sign-ev"
cat >"$SIGN_BIN/cosign" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$STUB_LOG"
exit "${STUB_RC:-0}"
STUB
chmod +x "$SIGN_BIN/cosign"
sign_image() { # <ref> [extra predicates...]
  rm -f "$TMP/sign.log"
  STUB_LOG="$TMP/sign.log" COSIGN_RETRY_SECONDS=0 PATH="$SIGN_BIN:$PATH" scripts/sign-image.sh "$1" "$TMP/sign-ev" "${@:2}"
}
sign_order() {
  local want
  sign_image "dst.example/repo@$D1" "$TMP/os.json" >/dev/null 2>&1 || return 1
  want="sign --yes dst.example/repo@$D1
attest --yes --type spdxjson --predicate $TMP/sign-ev/sbom.image.spdx.json dst.example/repo@$D1
attest --yes --type spdxjson --predicate $TMP/sign-ev/sbom.deps.spdx.json dst.example/repo@$D1
attest --yes --type https://in-toto.io/attestation/test-result/v0.1 --predicate $TMP/sign-ev/test-result.json dst.example/repo@$D1
attest --yes --type https://in-toto.io/attestation/test-result/v0.1 --predicate $TMP/os.json dst.example/repo@$D1"
  [ "$(cat "$TMP/sign.log")" = "$want" ] || {
    echo "calls:"
    cat "$TMP/sign.log"
    return 1
  }
}
expect_pass "sign-image: signs, then attests both SBOMs, the test result and each extra result, all by digest" sign_order
sign_refuses_tag() { ! sign_image dst.example/repo:v1.2.3-1 >/dev/null 2>&1 && [ ! -s "$TMP/sign.log" ]; }
expect_pass "sign-image: a reference that is not a digest is refused, and nothing is signed" sign_refuses_tag
expect_fail "sign-image: a failing cosign fails it" "" env STUB_RC=1 bash -c "$(declare -f sign_image); TMP='$TMP' SIGN_BIN='$SIGN_BIN' sign_image dst.example/repo@$D1"

# ---------------------------------------------------------- cosign-retry.sh
# Sigstore not answering is retried; a refusal is not. The stub cosign fails
# STUB_FAILS times with STUB_ERR, then succeeds, and counts its calls.
COSIGN_BIN="$TMP/cosign-bin"
mkdir -p "$COSIGN_BIN"
cat >"$COSIGN_BIN/cosign" <<'STUB'
#!/usr/bin/env bash
n=$(cat "$STUB_COUNT" 2>/dev/null || echo 0)
n=$((n + 1))
echo "$n" >"$STUB_COUNT"
echo "$*" >"$STUB_COUNT.args"
[ "$n" -gt "$STUB_FAILS" ] && exit 0
echo "$STUB_ERR" >&2
exit 1
STUB
chmod +x "$COSIGN_BIN/cosign"
REKOR_DOWN='Error: signing dst.example/repo@sha256:11: creating bundle: signing bundle: error signing bundle: Post "https://rekor.sigstore.dev/api/v1/log/entries": context deadline exceeded'
cosign_retry() { # <failures before success> <error text>
  rm -f "$TMP/cosign.count" "$TMP/cosign.count.args"
  STUB_FAILS=$1 STUB_ERR=$2 STUB_COUNT="$TMP/cosign.count" COSIGN_RETRY_SECONDS=0 PATH="$COSIGN_BIN:$PATH" \
    scripts/cosign-retry.sh sign --yes "dst.example/repo@$D1"
}
cosign_calls() { # <calls expected> <expected exit: 0 or 1> <failures> <error text>
  local want=$1 want_rc=$2 rc=0 got
  shift 2
  cosign_retry "$@" >/dev/null 2>&1 || rc=1
  got=$(cat "$TMP/cosign.count" 2>/dev/null || echo 0)
  [ "$rc" = "$want_rc" ] && [ "$got" = "$want" ] || {
    echo "exit $rc after $got calls, expected exit $want_rc after $want"
    return 1
  }
}
expect_pass "cosign-retry: a first success is one call" cosign_calls 1 0 0 ""
cosign_args() { cosign_retry 0 "" >/dev/null 2>&1 && [ "$(cat "$TMP/cosign.count.args")" = "sign --yes dst.example/repo@$D1" ]; }
expect_pass "cosign-retry: cosign gets exactly the arguments" cosign_args
expect_pass "cosign-retry: Rekor not answering twice, then answering, passes on the third call" \
  cosign_calls 3 0 2 "$REKOR_DOWN"
expect_pass "cosign-retry: Rekor never answering fails after four calls" cosign_calls 4 1 99 "$REKOR_DOWN"
expect_fail "cosign-retry: and says how often it tried" 'after 4 attempts' cosign_retry 99 "$REKOR_DOWN"
expect_fail "cosign-retry: cosign's own error is shown" 'rekor.sigstore.dev' cosign_retry 99 "$REKOR_DOWN"
while IFS='|' read -r name err; do
  expect_pass "cosign-retry: $name is retried" cosign_calls 2 0 1 "$err"
done <<'CASES'
a 503 from Fulcio|Error: signing x: getting signer: getting key from Fulcio: retrieving cert: POST https://fulcio.sigstore.dev/api/v2/signingCert returned 503 Service Unavailable
a 502 from the registry|Error: signing x: PUT https://quay.io/v2/x/manifests/sha256-11.sig: unexpected status code 502 Bad Gateway
a reset connection|Error: signing x: read tcp 10.1.0.4:44321->104.16.1.1:443: read: connection reset by peer
a timeout|Error: signing x: net/http: TLS handshake timeout
CASES
while IFS='|' read -r name err; do
  expect_pass "cosign-retry: $name fails at once, with one call" cosign_calls 1 1 99 "$err"
done <<'CASES'
a registry that refuses the push|Error: signing x: PUT https://quay.io/v2/x/manifests/sha256-11.sig: UNAUTHORIZED: access to the requested resource is not authorized
a job without an identity token|Error: signing x: getting signer: getting key from Fulcio: retrieving cert: POST https://fulcio.sigstore.dev/api/v2/signingCert returned 401 Unauthorized
a predicate file that is missing|Error: predicate: open .ctx/x/evidence/sbom.image.spdx.json: no such file or directory
an error nobody has seen before|Error: something else entirely
CASES
expect_fail "cosign-retry: no cosign on the PATH is an error, not a skip" "cosign" \
  env PATH=/usr/bin:/bin scripts/cosign-retry.sh sign --yes "dst.example/repo@$D1"
cosign_in_workflows() { # every signature and attestation a workflow makes goes through the retry
  ! grep -nE '(^|[^/a-z-])cosign (sign|attest)' .github/workflows/*.yaml &&
    [ "$(grep -c 'scripts/cosign-retry.sh ' .github/workflows/build-certify.yaml)" = 1 ] &&
    [ "$(grep -c 'scripts/sign-image.sh ' .github/workflows/build-certify.yaml)" = 1 ] &&
    ! grep -nE '(^|[^/a-z-])cosign ' scripts/sign-image.sh &&
    grep -q 'scripts/cosign-retry.sh sign' .github/workflows/tools.yaml
}
expect_pass "workflows: every cosign sign and attest goes through cosign-retry.sh" cosign_in_workflows

# rule 13 (ADR-002 rev 27, story DS.5): no image goes to Red Hat, so an
# image.yaml has no redhat: block, with a component ID, the placeholder or
# redhat.none. The good fixture has none, and passes.
rh_block() { # <case> <yaml of the block>
  local dir
  dir=$(mutate "$1" image.yaml 's/^consumers:/consumers:/')
  printf '%b' "$2" >>"$dir/image.yaml"
  echo "$dir"
}
expect_pass "check-image: an image with no redhat: block passes rule 13" scripts/check-image.sh "$(mutate no-redhat image.yaml 's/^consumers:/consumers:/')"
expect_fail "check-image: a redhat: block with a component ID fails rule 13" "rule 13:.*redhat" \
  scripts/check-image.sh "$(rh_block rh-real 'redhat:\n  componentId: "0123456789abcdef01234567"\n')"
expect_fail "check-image: a redhat: block with the placeholder fails rule 13" "rule 13:.*redhat" \
  scripts/check-image.sh "$(rh_block rh-todo 'redhat:\n  componentId: "TODO-PARTNER-CONNECT-COMPONENT-ID"\n')"
expect_fail "check-image: redhat.none fails rule 13 too" "rule 13:.*redhat" \
  scripts/check-image.sh "$(rh_block rh-none 'redhat:\n  none: "vanilla Kubernetes only"\n')"
expect_fail "check-image: an empty redhat: block fails rule 13" "rule 13:.*redhat" \
  scripts/check-image.sh "$(rh_block rh-empty 'redhat: {}\n')"

# fix-go-deps.sh bumps the Go module the image builds, which build.prefetch
# names: cert-manager builds cmd/<name>, its own module, and a bump of the
# root go.mod broke its build ("go: updates to go.mod needed", PR #398).
gomod_dir() { # gomod_dir <case> <prefetch JSON> <expected dir>
  local d
  d=$(mutate "gomod-dir-$1" image.yaml "s#^  prefetch: .*#  prefetch: '$2'#") &&
    [ "$(scripts/fix-go-deps.sh --module-dir "$d")" = "$3" ]
}
expect_pass "fix-go-deps: the module at the root" gomod_dir root '{"type": "gomod", "path": "."}' .
expect_pass "fix-go-deps: the module under cmd/, as cert-manager's" gomod_dir cmd '{"type": "gomod", "path": "cmd/controller"}' cmd/controller
expect_pass "fix-go-deps: the gomod entry of a list" gomod_dir list '[{"type": "gomod", "path": "cmd/webhook"}, {"type": "npm", "path": "ui"}]' cmd/webhook
d=$(mutate gomod-dir-two image.yaml "s#^  prefetch: .*#  prefetch: '[{\"type\": \"gomod\", \"path\": \"a\"}, {\"type\": \"gomod\", \"path\": \"b\"}]'#")
expect_fail "fix-go-deps: two Go modules is an error, not a guess" "Go module" scripts/fix-go-deps.sh --module-dir "$d"
d=$(mutate gomod-dir-none image.yaml "s#^  prefetch: .*#  prefetch: '[]'#")
expect_fail "fix-go-deps: no Go module is an error" "Go module" scripts/fix-go-deps.sh --module-dir "$d"

# -------------------------------------------------------- changed-images.sh
CH="$TMP/changed"
mkdir -p "$CH/scripts" "$CH/images/a" "$CH/images/b" "$CH/docs"
cp scripts/changed-images.sh scripts/change-kind-lib.sh scripts/freshness-lib.sh "$CH/scripts/" 2>/dev/null
(
  cd "$CH" || exit 1
  git init -q -b main .
  git config user.email test@example.com
  git config user.name test
  echo a >images/a/image.yaml && echo b >images/b/image.yaml && echo d >docs/x.md
  git add . && git commit -q -m base
  echo a2 >images/a/Containerfile && git add . && git commit -q -m "change a"
  echo d2 >docs/x.md && git add . && git commit -q -m "docs only"
  git rm -q -r images/b && git commit -q -m "remove b"
  mkdir -p images/c && echo c >images/c/image.yaml && echo x >images/a/image.yaml
  git add . && git commit -q -m "add c, change a"
) >/dev/null 2>&1
rev() { git -C "$CH" rev-parse "$1"; }
changed() { # <before> <after> <expected-json>
  local got
  got=$(cd "$CH" && scripts/changed-images.sh "$1" "$2") || return 1
  [ "$got" = "$3" ] || {
    echo "expected $3, got $got"
    return 1
  }
}
expect_pass "changed-images: a change inside one image lists that image" \
  changed "$(rev HEAD~4)" "$(rev HEAD~3)" '["images/a"]'
expect_pass "changed-images: a docs-only change lists nothing" \
  changed "$(rev HEAD~3)" "$(rev HEAD~2)" '[]'
expect_pass "changed-images: a deleted image is not listed" \
  changed "$(rev HEAD~2)" "$(rev HEAD~1)" '[]'
expect_pass "changed-images: several changed images are listed, sorted" \
  changed "$(rev HEAD~1)" "$(rev HEAD)" '["images/a","images/c"]'
expect_pass "changed-images: an all-zero before lists every image" \
  changed 0000000000000000000000000000000000000000 "$(rev HEAD)" '["images/a","images/c"]'

# A change to an image's tests only (functional/, smoke/) does not republish
# it: the pull request ran the new test on a fresh build, and the daily
# re-test runs it on the published release (T.2, owner's decision 2026-12-03).
CT="$TMP/changed-tests"
mkdir -p "$CT/scripts" "$CT/images/a/functional" "$CT/images/a/smoke"
cp scripts/changed-images.sh scripts/change-kind-lib.sh scripts/freshness-lib.sh "$CT/scripts/" 2>/dev/null
(
  cd "$CT" || exit 1
  git init -q -b main .
  git config user.email test@example.com
  git config user.name test
  echo a >images/a/image.yaml && echo t >images/a/functional/test.sh && echo s >images/a/smoke/x.yaml
  git add . && git commit -q -m base
  echo t2 >images/a/functional/test.sh && echo t >images/a/functional/test.bats && echo s2 >images/a/smoke/x.yaml
  git add . && git commit -q -m "tests only"
  echo t3 >images/a/functional/test.bats && echo a2 >images/a/image.yaml
  git add . && git commit -q -m "tests and the image"
  echo 'FOO_IMAGE=f:1@sha256:11' >images/a/test-pins.env
  git add . && git commit -q -m "a test pin"
  mkdir -p images/a/charts && echo 'image: {}' >images/a/charts/default-values.yaml && echo 'exit 0' >images/a/charts/pre-install.sh
  git add . && git commit -q -m "chart test inputs"
) >/dev/null 2>&1
ctested() { # <before> <after> <expected-json>
  local got
  got=$(cd "$CT" && scripts/changed-images.sh "$1" "$2") || return 1
  [ "$got" = "$3" ] || {
    echo "expected $3, got $got"
    return 1
  }
}
expect_pass "changed-images: a change to an image's tests only (functional/, smoke/) lists nothing" \
  ctested "$(git -C "$CT" rev-parse HEAD~4)" "$(git -C "$CT" rev-parse HEAD~3)" '[]'
expect_pass "changed-images: a change to the tests and the image lists the image" \
  ctested "$(git -C "$CT" rev-parse HEAD~3)" "$(git -C "$CT" rev-parse HEAD~2)" '["images/a"]'
expect_pass "changed-images: a change to an image's test pins only (test-pins.env, DX.6) lists nothing" \
  ctested "$(git -C "$CT" rev-parse HEAD~2)" "$(git -C "$CT" rev-parse HEAD~1)" '[]'
# The chart test's inputs (images/<name>/charts/: a chart's values and its
# preInstall script, rule 36) are tests too: C.4 step 3a's valkey scenarios.
expect_pass "changed-images: a change to an image's chart-test inputs only (charts/) lists nothing" \
  ctested "$(git -C "$CT" rev-parse HEAD~1)" "$(git -C "$CT" rev-parse HEAD)" '[]'

# Nor does adding or renewing a waiver (test.functionalWaiver,
# test.openshiftWaiver): it changes what is tested, not the image (owner,
# 2026-12-04, ADR-007 rev 5). Any other change to image.yaml still does.
CW="$TMP/changed-waivers"
mkdir -p "$CW/scripts" "$CW/images/a"
cp scripts/changed-images.sh scripts/change-kind-lib.sh scripts/freshness-lib.sh scripts/lib.sh "$CW/scripts/" 2>/dev/null && cp tools.env "$CW/"
(
  cd "$CW" || exit 1
  git init -q -b main .
  git config user.email test@example.com
  git config user.name test
  printf 'name: a\ntest:\n  command: ["--help"]\n' >images/a/image.yaml
  git add . && git commit -q -m base
  printf 'name: a\ntest:\n  # why\n  openshiftWaiver:\n    reason: "needs bind"\n    until: 2027-01-03\n  command: ["--help"]\n' >images/a/image.yaml
  git add . && git commit -q -m "add a waiver"
  sed -i.bak 's/2027-01-03/2027-02-01/' images/a/image.yaml && rm images/a/image.yaml.bak
  git add . && git commit -q -m "renew it"
  sed -i.bak 's/--help/--version/' images/a/image.yaml && rm images/a/image.yaml.bak
  git add . && git commit -q -m "change the start-up test"
  sed -i.bak 's/2027-02-01/2027-02-20/' images/a/image.yaml && rm images/a/image.yaml.bak && echo x >images/a/Containerfile
  git add . && git commit -q -m "renew, and change the Containerfile"
  printf 'consumers:\n  - sco   # a product\n' >>images/a/image.yaml
  git add . && git commit -q -m "name a consumer"
  sed -i.bak 's/- sco/- stakater-cloud-orchestrator/' images/a/image.yaml && rm images/a/image.yaml.bak
  git add . && git commit -q -m "rename it"
  printf 'summary: x\n' >>images/a/image.yaml
  git add . && git commit -q -m "a field after consumers"
) >/dev/null 2>&1
CW_HEAD=$(git -C "$CW" rev-parse HEAD~3)
cwaived() { # <before> <after> <expected-json>
  local got
  got=$(cd "$CW" && scripts/changed-images.sh "$1" "$2") || return 1
  [ "$got" = "$3" ] || {
    echo "expected $3, got $got"
    return 1
  }
}
expect_pass "changed-images: adding a waiver to image.yaml lists nothing" \
  cwaived "$(git -C "$CW" rev-parse "$CW_HEAD~4")" "$(git -C "$CW" rev-parse "$CW_HEAD~3")" '[]'
expect_pass "changed-images: renewing a waiver lists nothing" \
  cwaived "$(git -C "$CW" rev-parse "$CW_HEAD~3")" "$(git -C "$CW" rev-parse "$CW_HEAD~2")" '[]'
expect_pass "changed-images: any other image.yaml change lists the image" \
  cwaived "$(git -C "$CW" rev-parse "$CW_HEAD~2")" "$(git -C "$CW" rev-parse "$CW_HEAD~1")" '["images/a"]'
expect_pass "changed-images: a waiver and another file changed lists the image" \
  cwaived "$(git -C "$CW" rev-parse "$CW_HEAD~1")" "$CW_HEAD" '["images/a"]'
# Who uses an image is not the image either (owner's catalogue, 2026-12-15).
expect_pass "changed-images: naming or renaming a consumer lists nothing" \
  cwaived "$CW_HEAD" "$(git -C "$CW" rev-parse HEAD~1)" '[]'
expect_pass "changed-images: a field after the consumers lists the image" \
  cwaived "$(git -C "$CW" rev-parse HEAD~1)" "$(git -C "$CW" rev-parse HEAD)" '["images/a"]'
# Nor is what check-parity.sh compares the image with (SA-10157).
parity_change() { # <image.yaml before> <after> <expected-json>
  local dir got
  dir=$(mktemp -d "$TMP/changed-parity.XXXXXX")
  mkdir -p "$dir/scripts" "$dir/images/a" && cp scripts/changed-images.sh scripts/change-kind-lib.sh scripts/freshness-lib.sh scripts/lib.sh "$dir/scripts/" && cp tools.env "$dir/"
  (
    cd "$dir" || exit 1
    git init -q -b main . && git config user.email test@example.com && git config user.name test
    printf "%b" "$1" >images/a/image.yaml && git add . && git commit -q -m before
    printf "%b" "$2" >images/a/image.yaml && git add . && git commit -q -m after
  ) >/dev/null 2>&1
  got=$(cd "$dir" && scripts/changed-images.sh "$(git rev-parse HEAD~1)" "$(git rev-parse HEAD)") || return 1
  [ "$got" = "$3" ] || {
    echo "expected $3, got $got"
    return 1
  }
}
UPY='upstream:\n  version: v1\n  license: MIT\n'
UPI='upstream:\n  version: v1\n  image: r/a:{version}\n  license: MIT\n'
PAR='parity:\n  - difference: cmd\n    reason: >-\n      why\n'
expect_pass "changed-images: naming upstream's image and recording a difference lists nothing" parity_change "$UPY" "$UPI$PAR" '[]'
expect_pass "changed-images: a version bump next to them lists the image" parity_change "$UPI$PAR" "${UPI/v1/v2}$PAR" '["images/a"]'
expect_pass "changed-images: a field after the parity records lists the image" parity_change "$UPI$PAR" "$UPI${PAR}summary: x\n" '["images/a"]'
# Nor are the charts the chart test installs, or their waiver (story T.3).
CHW='chartsWaiver:\n  reason: >-\n    later\n  until: 2027-01-18\n'
CHS='charts:\n  - name: a\n    source: deploy/helm/a\n    version: 1.0.0\n    image:\n      repository: image.repository\n'
expect_pass "changed-images: adding a charts waiver lists nothing" parity_change "$UPI" "$UPI$CHW" '[]'
expect_pass "changed-images: replacing the waiver with declared charts lists nothing" parity_change "$UPI$CHW" "$UPI$CHS" '[]'
expect_pass "changed-images: a field after the charts lists the image" parity_change "$UPI$CHS" "$UPI${CHS}summary: x\n" '["images/a"]'
# Nor is notes: free text about the image, never a label (SA-10730, DX.6).
# Compared parsed, with notes deleted on both sides.
NOTE='notes: >-\n  Tested against our own b.\n  Not for Red Hat.\n'
expect_pass "changed-images: adding notes lists nothing" parity_change "$UPI" "$NOTE$UPI" '[]'
expect_pass "changed-images: changing notes lists nothing" parity_change "$UPI${NOTE}summary: x\n" "${UPI}notes: one line now\nsummary: x\n" '[]'
# Nor is removing the redhat: block (ADR-002 rev 27, story DS.5): it never
# reached the image, and removing it from every image.yaml must not publish
# a release of each.
RHB='redhat:\n  # Partner Connect component\n  componentId: "0123456789abcdef01234567"\n'
expect_pass "changed-images: removing the redhat: block lists nothing" parity_change "$UPI$RHB" "$UPI" '[]'
expect_pass "changed-images: removing it with a version bump lists the image" parity_change "$UPI$RHB" "${UPI/v1/v2}" '["images/a"]'
# Nor are staging.visibility and staging.public (ADR-002 rev 29): they decide
# who may pull the package, never what is built. Only those two paths: a
# staging field that picks the package still publishes (story DS.6).
STG='staging:\n  visibility: public\n'
STP='staging:\n  visibility: public\n  public:\n    product: p\n    reason: >-\n      r\n    decided: 2027-01-02\n    by: o\n'
expect_pass "changed-images: removing staging.visibility public lists nothing" parity_change "$UPI$STG" "$UPI" '[]'
expect_pass "changed-images: adding a staging.public record lists nothing" parity_change "$UPI$STG" "$UPI$STP" '[]'
expect_pass "changed-images: removing staging.visibility with a version bump lists the image" parity_change "$UPI$STG" "${UPI/v1/v2}" '["images/a"]'
expect_pass "changed-images: another staging field lists the image" parity_change "$UPI$STG" "$UPI${STG}  repository: x\n" '["images/a"]'
expect_pass "changed-images: notes and a waiver together list nothing" parity_change "$UPI" "$UPI$NOTE$CHW" '[]'
expect_pass "changed-images: notes and a version bump list the image" parity_change "$UPI" "${UPI/v1/v2}$NOTE" '["images/a"]'
expect_pass "changed-images: notes when yq cannot run list the image" no_engine parity_change "$UPI" "$NOTE$UPI" '["images/a"]'
# A value of upstream.noImage (or upstream.image) over several lines, as
# ratelimit's: compared parsed, with the key deleted by its path, not its
# lines stripped (SA-10767: the stripped text was not YAML, so a notes-only
# change republished ratelimit).
UPN='upstream:\n  version: v1\n  noImage: >-\n    upstream tags its image by\n    commit: not a {version}\n  license: MIT\n'
expect_pass "changed-images: notes next to a noImage over several lines list nothing" parity_change "$UPN" "$UPN$NOTE" '[]'
expect_pass "changed-images: changing a noImage over several lines lists nothing" parity_change "$UPN" "${UPN/commit:/the commit:}" '[]'
expect_pass "changed-images: a version bump next to a noImage over several lines lists the image" parity_change "$UPN$NOTE" "${UPN/v1/v2}$NOTE" '["images/a"]'
expect_pass "changed-images: a noImage over several lines when yq cannot run lists the image" no_engine parity_change "$UPN" "$UPN$NOTE" '["images/a"]'

# --------------------------------------------------- freshness-lib.sh
# A decision from a stale checkout is not CI's (story Q.1, gate 4): on
# 2026-12-18 an old copy of changed-images.sh listed 60 images to publish
# where CI's listed none. A clone behind its origin's main refuses to decide.
FR="$TMP/freshness"
rm -rf "$FR" && mkdir -p "$FR"
(
  git init -q --bare -b main "$FR/origin.git"
  git clone -q "$FR/origin.git" "$FR/up" 2>/dev/null
  cd "$FR/up" || exit 1
  git config user.email t@example.com && git config user.name t
  mkdir -p scripts images/a && cp "$ROOT/scripts/changed-images.sh" "$ROOT/scripts/change-kind-lib.sh" "$ROOT/scripts/freshness-lib.sh" scripts/
  printf 'name: a\n' >images/a/image.yaml && git add . && git commit -q -m one && git push -q origin main
  git clone -q "$FR/origin.git" "$FR/stale" 2>/dev/null
  printf 'name: a\nkind: container\n' >images/a/image.yaml && git commit -qam two && git push -q origin main
  git clone -q "$FR/origin.git" "$FR/current" 2>/dev/null
) >/dev/null 2>&1
fresh_run() { # <clone> [env...]: changed-images.sh on its last commit, guard on
  local dir=$1
  shift
  (cd "$FR/$dir" && env -u CI -u ALLOW_STALE "$@" scripts/changed-images.sh HEAD~0 HEAD 2>&1)
}
expect_fail "freshness: a checkout behind origin/main refuses to decide what to publish" "behind origin/main" fresh_run stale
expect_pass "freshness: ALLOW_STALE=1 runs anyway, and says so" bash -c "out=\$(cd '$FR/stale' && env -u CI ALLOW_STALE=1 scripts/changed-images.sh HEAD HEAD 2>&1) && printf '%s' \"\$out\" | grep -q 'ALLOW_STALE=1: not checked'"
expect_pass "freshness: a current checkout decides, and names the commit" bash -c "out=\$(cd '$FR/current' && env -u CI -u ALLOW_STALE scripts/changed-images.sh HEAD HEAD 2>&1) && printf '%s' \"\$out\" | grep -q 'current with origin/main'"
expect_pass "freshness: in CI it only names the commit" bash -c "out=\$(cd '$FR/stale' && env -u ALLOW_STALE CI=true scripts/changed-images.sh HEAD HEAD 2>&1) && printf '%s' \"\$out\" | grep -q '(CI)'"
expect_pass "freshness: the decision itself still goes to standard output, as JSON" bash -c "cd '$FR/current' && env -u CI -u ALLOW_STALE scripts/changed-images.sh HEAD HEAD 2>/dev/null | jq -e 'type == \"array\"' >/dev/null"

# -------------------------------------------------------------- ci-base.sh
# The base images.yaml compares against (story DX.5): a branch started by hand
# or by the re-scan compares against where it leaves main, never all zeros.
CB="$TMP/ci-base"
mkdir -p "$CB"
(
  cd "$CB" || exit 1
  git init -q -b main up && cd up && git config user.email t@e && git config user.name t
  echo a >a && git add . && git commit -qm one && echo b >b && git add . && git commit -qm two && cd ..
  git clone -q up work && cd work && git config user.email t@e && git config user.name t
  git checkout -q -b auto/fix-x && echo c >c && git add . && git commit -qm fix
  git -C ../up commit -q --allow-empty -m "main moves on"
  git fetch -q origin
) >/dev/null 2>&1
CB_FORK=$(git -C "$CB/work" rev-parse 'HEAD^1')
expect_pass "ci-base: a branch started by hand compares against where it leaves main, not all zeros" \
  bash -c "[ \"\$(cd '$CB/work' && '$ROOT/scripts/ci-base.sh' workflow_dispatch auto/fix-x false)\" = '$CB_FORK' ]"
expect_pass "ci-base: a pull request compares against its merge commit's first parent" \
  bash -c "[ \"\$(cd '$CB/work' && '$ROOT/scripts/ci-base.sh' pull_request auto/fix-x false)\" = '$CB_FORK' ]"
expect_pass "ci-base: on main a manual start is everything" \
  bash -c "[ \"\$(cd '$CB/work' && '$ROOT/scripts/ci-base.sh' workflow_dispatch main false)\" = 0000000000000000000000000000000000000000 ]"
expect_pass "ci-base: all=true is everything, on any branch" \
  bash -c "[ \"\$(cd '$CB/work' && '$ROOT/scripts/ci-base.sh' workflow_dispatch auto/fix-x true)\" = 0000000000000000000000000000000000000000 ]"
expect_fail "ci-base: without origin/main it fails, it does not guess" "origin/main" \
  bash -c "cd '$CB/up' && '$ROOT/scripts/ci-base.sh' workflow_dispatch some-branch false"

# Every matrix in a workflow runs at most 6 jobs at once: the organisation's
# runners are shared, and on 2026-12-22 this repository took all of them for
# hours (story DX.5).
matrix_caps() { # <workflow>...: fails naming each matrix with no cap, or a cap over 6
  awk '
    FNR == 1 { strat = 0 }
    /^[[:space:]]*strategy:[[:space:]]*$/ { strat = FNR; cap = ""; next }
    strat && /^[[:space:]]*max-parallel:/ { cap = $2 }
    strat && /^[[:space:]]*matrix:/ {
      if (cap == "" || cap + 0 > 6) { printf "%s:%d: a matrix with max-parallel %s (at most 6)\n", FILENAME, FNR, (cap == "" ? "unset" : cap); bad = 1 }
      strat = 0
    }
    END { exit bad }' "$@"
}
expect_pass "workflows: every matrix runs at most 6 jobs at once" matrix_caps .github/workflows/*.yaml
printf 'jobs:\n  a:\n    strategy:\n      fail-fast: false\n      matrix:\n        x: [1]\n' >"$TMP/uncapped.yaml"
expect_fail "workflows: a matrix with no cap is refused" "max-parallel unset" matrix_caps "$TMP/uncapped.yaml"
printf 'jobs:\n  a:\n    strategy:\n      max-parallel: 20\n      matrix:\n        x: [1]\n' >"$TMP/overcap.yaml"
expect_fail "workflows: a cap over 6 is refused" "max-parallel 20" matrix_caps "$TMP/overcap.yaml"

# image_job_timeout <workflow>: the image job's default time limit (the value
# after the last "||" of its timeout-minutes) is at least 60 minutes. At 45, a
# provider-upjet-aws build with its functional test run twice and the stand-in
# check was cancelled on a busy runner (#793, 2026-12-24; SA-10621).
image_job_timeout() {
  local line default
  line=$(grep -E '^[[:space:]]*timeout-minutes:.*image-dir' "$1" | head -1)
  default=$(printf '%s' "$line" | sed -E 's/.*\|\|[[:space:]]*([0-9]+)[[:space:]]*\}\}.*/\1/')
  case "$default" in '' | *[!0-9]*) echo "$1: no default timeout-minutes for the image job" && return 1 ;; esac
  [ "$default" -ge 60 ] || { echo "$1: the image job's default timeout-minutes is $default (at least 60)"; return 1; }
}
expect_pass "workflows: the image job may run at least 60 minutes" image_job_timeout .github/workflows/build-certify.yaml
cat >"$TMP/timeout45.yaml" <<'YAML'
    timeout-minutes: ${{ inputs.image-dir == 'images/x' && 240 || 45 }}
YAML
expect_fail "workflows: a 45-minute image job is refused" "timeout-minutes is 45" image_job_timeout "$TMP/timeout45.yaml"
# image_job_long <workflow> <image-dir>: that image is named for the 240-minute
# limit. Node.js 26 from source was cancelled at 60 minutes (#843, SA-10809).
image_job_long() {
  grep -E '^[[:space:]]*timeout-minutes:.*image-dir' "$1" | head -1 | grep -qE "inputs\.image-dir == '$2'[^&]*&& 240" ||
    { echo "$1: $2 is not given the 240-minute image job"; return 1; }
}
expect_pass "workflows: nodejs-26 gets the 240-minute image job" image_job_long .github/workflows/build-certify.yaml images/nodejs-26
expect_fail "workflows: an image not named keeps the default" "is not given the 240-minute" image_job_long "$TMP/timeout45.yaml" images/nodejs-26

# ------------------------------------------------------------- re-scan fixes
# The re-scan pushes a fix branch only when its fix changed, and puts every
# base-only fix on one rolling branch, auto/fix-base (story DX.5, step 2).
RF="$TMP/rescan-fix"
mkdir -p "$RF"
(
  cd "$RF" || exit 1
  git init -q -b main up && cd up && git config user.email t@e && git config user.name t
  for i in a b; do mkdir -p images/$i && printf 'FROM base@sha256:00\n' >images/$i/Containerfile && printf -- '- url: https://x/old.rpm\n' >images/$i/rpms.lock.yaml && echo "name: $i" >images/$i/image.yaml; done
  printf 'UBI_MINIMAL_IMAGE=registry/ubi-minimal:latest@sha256:00\nOTHER_IMAGE=x@sha256:ab\n' >tools.env
  mkdir -p scripts/templates/go && printf 'ARG BASE_TAG=latest@sha256:00\n' >scripts/templates/go/Containerfile
  git add . && git commit -qm base && cd ..
  git clone -q up work && cd work && git config user.email t@e && git config user.name t
) >/dev/null 2>&1
rf() { (cd "$RF/work" && git checkout -q -f main && git clean -qfd && "$@"); }
fk() { # <case>: edit the tree, then print fix-kind's word for images/a
  (cd "$RF/work" && git checkout -q -f main && git clean -qfd &&
    case "$1" in
      none) : ;;
      base) sed -i.bak 's/00/11/' images/a/Containerfile && rm -f images/a/Containerfile.bak ;;
      base-rpms) sed -i.bak 's/00/11/' images/a/Containerfile && rm -f images/a/Containerfile.bak && printf -- '- url: https://x/new.rpm\n' >images/a/rpms.lock.yaml ;;
      other) sed -i.bak 's/00/11/' images/a/Containerfile && rm -f images/a/Containerfile.bak && echo "deviations: []" >>images/a/image.yaml ;;
      patch) mkdir -p images/a/patches && echo p >images/a/patches/0001.patch ;;
      empty-lock) sed -i.bak 's/00/11/' images/a/Containerfile && rm -f images/a/Containerfile.bak && printf 'lockfileVersion: 1\narches:\n- arch: x86_64\n' >images/a/rpms.lock.yaml ;;
    esac && "$ROOT/scripts/fix-kind.sh" images/a)
}
fk_is() { [ "$(fk "$1")" = "$2" ]; }
# empty-lock: the new base already has every package the image upgraded, so
# the re-lock is empty; check-image rule 27 refuses that, and a person removes
# the lock and the install (2026-12-22: keycloak, netbird-dashboard, operaton).
for c in none:none base:base base-rpms:base other:other patch:other empty-lock:empty-lock; do
  expect_pass "fix-kind: ${c%%:*} is ${c##*:}" fk_is "${c%%:*}" "${c##*:}"
done
# fix-unchanged: the fix branch holds a's base bump; main then moves on.
(
  cd "$RF/work" && git checkout -q -f main && git checkout -q -b auto/fix-a &&
    sed -i.bak 's/00/11/' images/a/Containerfile && rm -f images/a/Containerfile.bak && git commit -qam fix &&
    git push -q origin auto/fix-a && git checkout -q main &&
    git -C ../up commit -q --allow-empty -m "main moves on" && git pull -q
) >/dev/null 2>&1
fu() { # <change>: commit it on main's tip, then ask fix-unchanged
  (cd "$RF/work" && git checkout -q -f main && git clean -qfd && git checkout -q -B try &&
    sed -i.bak "s/00/$1/" images/a/Containerfile && rm -f images/a/Containerfile.bak && git commit -qam try &&
    "$ROOT/scripts/fix-unchanged.sh" "$2" images/a)
}
expect_pass "fix-unchanged: the same fix on a newer main is unchanged: no push, no checks" fu 11 auto/fix-a
expect_fail "fix-unchanged: a different fix is a change" "" fu 22 auto/fix-a
expect_fail "fix-unchanged: a branch that does not exist yet is a change" "" fu 11 auto/fix-none
# base-fix-pr: every image's base bump, one commit on auto/fix-base.
RFP="$TMP/rescan-fix-patches"
mkdir -p "$RFP"
(
  cd "$RF/work" && git checkout -q -f main &&
    for i in a b; do
      sed -i.bak 's/00/33/' images/$i/Containerfile && rm -f images/$i/Containerfile.bak
      git diff -- images/$i >"$RFP/$i.patch" && echo "os: base bumped for $i" >"$RFP/$i.txt"
      git checkout -q -- images/$i
    done
) >/dev/null 2>&1
bf() { (cd "$RF/work" && git checkout -q -f main && git clean -qfd && "$ROOT/scripts/base-fix-pr.sh" "$@"); }
bf_says() { # <patch dir> <line>...: base-fix-pr prints every line
  local out l
  out=$(bf "$1" 2>&1) || { echo "$out"; return 1; }
  shift
  for l in "$@"; do grep -qx -- "$l" <<<"$out" || { echo "no '$l' in: $out"; return 1; }; done
}
bf_one_commit() { [ "$(git -C "$RF/work" diff --name-only 'HEAD^' HEAD | tr '\n' ' ')" = 'images/a/Containerfile images/b/Containerfile scripts/templates/go/Containerfile tools.env ' ]; }
expect_pass "base-fix-pr: every image's base bump in one commit, and it says changed" \
  bf_says "$RFP" changed=true 'images=a b'
expect_pass "base-fix-pr: ... both images' Containerfiles, tools.env and the templates, in that one commit" bf_one_commit
# The same digest moves in tools.env (UBI_MINIMAL_IMAGE: the CVE gate's
# self-test, the smoke test's stand-in) and the new-image templates, so no
# follow-up pull request is needed after each base bump (#759, SA-10632).
bf_pins() {
  grep -qx 'UBI_MINIMAL_IMAGE=registry/ubi-minimal:latest@sha256:33' "$RF/work/tools.env" &&
    grep -qx 'OTHER_IMAGE=x@sha256:ab' "$RF/work/tools.env" &&
    grep -qx 'ARG BASE_TAG=latest@sha256:33' "$RF/work/scripts/templates/go/Containerfile"
}
expect_pass "base-fix-pr: ... the old digest moves in tools.env and the templates; other pins stay" bf_pins
(cd "$RF/work" && git push -q -f origin auto/fix-base && git -C ../up commit -q --allow-empty -m "main again" && git checkout -q main && git pull -q) >/dev/null 2>&1
expect_pass "base-fix-pr: the same bumps the next day are unchanged: no push" bf_says "$RFP" changed=false
mkdir -p "$TMP/rescan-fix-empty"
expect_pass "base-fix-pr: no base bump today is nothing to push" bf_says "$TMP/rescan-fix-empty" changed=false
printf 'not a patch\n' >"$TMP/rescan-fix-bad.patch" && mkdir -p "$TMP/rescan-fix-bad" && mv "$TMP/rescan-fix-bad.patch" "$TMP/rescan-fix-bad/c.patch"
expect_fail "base-fix-pr: a patch that does not apply fails, it is not skipped" "c.patch" bf "$TMP/rescan-fix-bad"

# --------------------------------------------------------- retest-resolve.sh
# Re-test only what is published (DX.4): an image with no release of its
# current version, and a stack with one such image, are built instead. A
# lookup that fails fails the run; it is never "nothing published".
RR="$TMP/retest-resolve"
mkdir -p "$RR"
cat >"$RR/lookup" <<'SH'
#!/usr/bin/env bash
case "$1" in
  images/published | images/p2) echo "ghcr.io/stakater/ubi/${1#images/}:v1-1" ;;
  images/unpublished) : ;;
  *) echo "registry did not answer" >&2; exit 1 ;;
esac
SH
chmod +x "$RR/lookup"
mkdir -p "$RR/stacks/s1" "$RR/stacks/s2"
printf 'published\np2\n' >"$RR/stacks/s1/images"
printf 'published\nunpublished\n' >"$RR/stacks/s2/images"
rr() { (cd "$RR" && RETEST_RESOLVE_LOOKUP="$RR/lookup" "$ROOT/scripts/retest-resolve.sh" <<<"$1"); }
rr_is() { local got; got=$(rr "$1") || return 1; [ "$got" = "$2" ] || { echo "expected $2, got $got"; return 1; }; }
expect_pass "retest-resolve: a published image stays re-tested" \
  rr_is '{"dirs":[],"stacks":[],"retest":["images/published"],"retestStacks":[]}' \
  '{"dirs":[],"stacks":[],"retest":["images/published"],"retestStacks":[]}'
expect_pass "retest-resolve: an image with no release of its version is built instead" \
  rr_is '{"dirs":["images/b"],"stacks":[],"retest":["images/published","images/unpublished"],"retestStacks":[]}' \
  '{"dirs":["images/b","images/unpublished"],"stacks":[],"retest":["images/published"],"retestStacks":[]}'
expect_pass "retest-resolve: a stack whose images are all published stays re-tested; one with an unpublished image is built" \
  rr_is '{"dirs":[],"stacks":[],"retest":[],"retestStacks":["stacks/s1","stacks/s2"]}' \
  '{"dirs":[],"stacks":["stacks/s2"],"retest":[],"retestStacks":["stacks/s1"]}'
expect_fail "retest-resolve: a lookup that fails fails the run" "images/broken" \
  rr '{"dirs":[],"stacks":[],"retest":["images/broken"],"retestStacks":[]}'
expect_fail "retest-resolve: input without the retest lists is refused" "no retest lists" rr '{"dirs":[],"stacks":[]}'

# ------------------------------------------------------------ pr-images.sh
# What a pull request builds and tests (story DX.3): only what it can affect.
# Fixture: stack s runs a and b; c's smoke test reads images/a/ (a checkout
# dependency); d's test uses tools.env's pin of our e and f names our published
# e: those run a pinned published build, so a change to e's source does not
# change what they test, and they are not listed. g names our ee.
PR="$TMP/pr-images"
mkdir -p "$PR/scripts" "$PR/docs" "$PR/stacks/s"
for i in a b c d e ee f g; do mkdir -p "$PR/images/$i/functional"; done
cp scripts/pr-images.sh scripts/changed-images.sh scripts/change-kind-lib.sh scripts/freshness-lib.sh scripts/lib.sh "$PR/scripts/" 2>/dev/null
(
  cd "$PR" || exit 1
  git init -q -b main .
  git config user.email test@example.com
  git config user.name test
  for i in a b c d e ee f g; do echo "$i" >"images/$i/image.yaml"; done
  printf '# the stack\na\nb\n' >stacks/s/images && echo t >stacks/s/test.sh
  mkdir -p images/c/smoke && echo "cat \"\$ROOT/images/a/image.yaml\"" >images/c/smoke/deploy.sh
  printf '# renovate: depName=ghcr.io/stakater/ubi/e\nE_IMAGE=ghcr.io/stakater/ubi/e:v1-1@sha256:00\n' >tools.env
  echo "run \"\$E_IMAGE\"" >images/d/functional/test.sh
  echo 'image: ghcr.io/stakater/ubi/e:v1-1' >images/f/functional/test.sh
  echo 'image: ghcr.io/stakater/ubi/ee:v1-1' >images/g/functional/test.sh
  echo s >scripts/x.sh && echo d >docs/x.md && echo '{}' >renovate.json
  git add . && git commit -q -m base && git tag base
  echo x >images/b/Containerfile && git add . && git commit -qm b && git tag b
  echo x >images/a/functional/test.sh && git add . && git commit -qm a && git tag a
  echo x >images/e/image.yaml && git commit -qam e && git tag e
  echo x >>stacks/s/test.sh && git commit -qam stack && git tag stack
  echo x >>docs/x.md && echo x >>README.md && git add . && git commit -qm docs && git tag docs
  echo x >>scripts/x.sh && git commit -qam script && git tag script
  echo x >>tools.env && git commit -qam tools && git tag tools
  echo '{"x":1}' >renovate.json && git commit -qam other && git tag other
  git rm -q -r images/g && git commit -qm "remove g" && git tag rm-g
  # What a shared file can reach. U: no test names it; S: a pipeline script does.
  mkdir -p tests/e2e .github/workflows && echo x >tests/run.sh && echo x >tests/e2e/a_test.go && echo x >scripts/check-image.sh
  echo x >.github/workflows/retest.yaml && echo x >scripts/site-data.sh && echo '{"x":2}' >renovate.json
  git add . && git commit -qm "nothing a built image holds" && git tag static
  printf 'U_IMAGE=u:1\nS_IMAGE=s:1\n' >>tools.env && echo "run \$S_IMAGE" >>scripts/x.sh && git commit -qam pins && git tag pins
  sed -i.bak 's/^E_IMAGE=.*/E_IMAGE=ghcr.io\/stakater\/ubi\/e:v1-2@sha256:11/' tools.env && rm -f tools.env.bak && git commit -qam "bump e" && git tag bump-e
  sed -i.bak 's/^U_IMAGE=.*/U_IMAGE=u:2/' tools.env && rm -f tools.env.bak && git commit -qam "bump u" && git tag bump-u
  sed -i.bak 's/^S_IMAGE=.*/S_IMAGE=s:2/' tools.env && rm -f tools.env.bak && git commit -qam "bump s" && git tag bump-s
  echo '. scripts/functional-lib.sh' >>images/f/functional/test.sh && echo "# uses \$E_IMAGE" >scripts/functional-lib.sh && git add . && git commit -qm "f uses the library" && git tag lib
  echo x >>scripts/functional-lib.sh && git commit -qam "library" && git tag lib2
  sed -i.bak 's/^E_IMAGE=.*/E_IMAGE=ghcr.io\/stakater\/ubi\/e:v1-3@sha256:22/' tools.env && rm -f tools.env.bak && git commit -qam "bump e again" && git tag bump-e2
  echo x >.github/workflows/images.yaml && git add . && git commit -qm "the workflow itself" && git tag workflow
  mkdir -p tools/t/patches && echo x >tools/t/Containerfile && echo x >tools/t/patches/1.patch && git add . && git commit -qm "a pipeline tool's source" && git tag tool-src
  # The pull-request gates' own scripts: only their workflows run them. And
  # the CVE gate's self-test, which runs in its own job on every image pull
  # request, and builds only its own fixture (SA-10710).
  for s in check-regression-test check-sweep advisory-review test-gate; do echo x >"scripts/$s.sh"; done
  git add . && git commit -qm "the gates' scripts" && git tag gates
  # h deploys a chart the factory builds (charts/hc); i waives the chart test.
  mkdir -p images/h images/i charts/hc/chart
  printf 'charts:\n  - name: hc\n    local: charts/hc/chart\n' >images/h/image.yaml
  printf 'chartsWaiver:\n  reason: none yet\n' >images/i/image.yaml
  echo x >charts/hc/chart/values.yaml && echo x >scripts/chart-test.sh && echo x >scripts/chart-deploy.sh
  git add . && git commit -qm "an image with a chart" && git tag charts-img
  for s in chart-test chart-deploy chart-postrender chart-cleanup; do echo y >>"scripts/$s.sh"; done
  git add . && git commit -qm "the chart test's scripts" && git tag chart-scripts
  echo y >>charts/hc/chart/values.yaml && git commit -qam "the chart" && git tag chart-dir
  # DX.4: c's test waiver (a test-only image.yaml change); a test script; a test script and an image.
  printf 'test:\n  functionalWaiver:\n    reason: one\n' >images/c/image.yaml && git commit -qam "c waives" && git tag waiver-base
  sed -i.bak 's/one/two/' images/c/image.yaml && rm -f images/c/image.yaml.bak && git commit -qam "c renews" && git tag waiver
  echo x >scripts/smoke-test.sh && git add . && git commit -qm "the smoke test" && git tag test-script
  echo y >>scripts/smoke-test.sh && echo y >>images/b/Containerfile && git commit -qam "the smoke test and b" && git tag test-and-image
  echo 'FOO_IMAGE=f:1@sha256:11' >images/d/test-pins.env && git add . && git commit -qm "d's test pin" && git tag test-pins
  echo 'BAR_IMAGE=b:1@sha256:22' >stacks/s/test-pins.env && git add . && git commit -qm "the stack's test pin" && git tag stack-pins
  mkdir -p deploy/openshift-runner && echo x >deploy/openshift-runner/rbac.yaml && echo x >scripts/leftovers-allowed.txt && echo x >scripts/smoke-sweep.sh && echo x >scripts/cluster-lock.sh && echo x >scripts/timed.sh
  echo x >.github/actionlint.yaml && echo x >.github/build-runners.yaml && echo x >.github/openshift-runners.yaml
  git add . && git commit -qm "what the cluster's owners apply, the leftovers list, the pilot's timer" && git tag deploy
  # notes: free text about the image, never a label (SA-10730, DX.6).
  mkdir -p images/n && printf 'name: n\nupstream:\n  version: v1\n' >images/n/image.yaml
  git add . && git commit -qm "an image n" && git tag n
  printf 'name: n\nnotes: >-\n  Tested against\n  our own a.\nupstream:\n  version: v1\n' >images/n/image.yaml
  git commit -qam "notes for n" && git tag notes
  printf 'name: n\nnotes: Tested against our own a.\nupstream:\n  version: v2\n' >images/n/image.yaml
  git commit -qam "notes and a version for n" && git tag notes-more
  # x is a Crossplane package (kind: xpkg): only a package runs the xpkg smoke
  # scripts (smoke-test.sh hands it to xpkg-smoke.sh). SA-10771.
  mkdir -p images/x && printf 'kind: xpkg\nname: x\n' >images/x/image.yaml
  for s in xpkg-smoke xpkg-smoke-cleanup xpkg-deps; do echo x >"scripts/$s.sh"; done
  git add . && git commit -qm "a Crossplane package" && git tag xpkg-img
  for s in xpkg-smoke xpkg-smoke-cleanup xpkg-deps; do echo y >>"scripts/$s.sh"; done
  git commit -qam "the xpkg smoke scripts" && git tag xpkg-scripts
  # The Makefile holds the image jobs' targets; verify.mk the rest, which no
  # image job reads (SA-10773). L: a pin only verify.mk names; M: one the
  # Makefile names.
  printf 'include tools.env\nexport M_IMAGE\n' >Makefile && printf "lint:\n\t\$(L_IMAGE)\n" >verify.mk
  printf 'L_IMAGE=l:1\nM_IMAGE=m:1\n' >>tools.env && git add . && git commit -qm "make" && git tag make
  echo '# a lint target' >>verify.mk && git commit -qam "verify.mk" && git tag verify-mk
  sed -i.bak 's/^L_IMAGE=.*/L_IMAGE=l:2/' tools.env && rm -f tools.env.bak && git commit -qam "bump l" && git tag bump-l
  sed -i.bak 's/^M_IMAGE=.*/M_IMAGE=m:2/' tools.env && rm -f tools.env.bak && git commit -qam "bump m" && git tag bump-m
  echo '# an image target' >>Makefile && git commit -qam "Makefile" && git tag makefile
  # The network and smoke self-tests: their own fixtures, in their own jobs
  # (SA-10836). smoke-kind.sh, which test-smoke.sh calls, every image job runs.
  for s in test-hermetic test-smoke smoke-kind; do echo x >"scripts/$s.sh"; done
  git add . && git commit -qm "the self-tests' scripts" && git tag selftests-img
  for s in test-hermetic test-smoke; do echo y >>"scripts/$s.sh"; done
  git commit -qam "the self-tests" && git tag selftests
  echo y >>scripts/smoke-kind.sh && git commit -qam "the smoke test" && git tag smoke-kind
  # The checks the sweep runs over published releases, which every image job
  # also runs on the image it builds (SA-10782).
  echo x >scripts/check-labels.sh && echo x >scripts/check-parity.sh && git add . && git commit -qm "the swept checks" && git tag swept
  # A Renovate preset for consumers to extend (story R.3, ADR-014): no build or test reads it.
  mkdir -p renovate-presets && echo '{}' >renovate-presets/p.json && git add . && git commit -qm "a consumer preset" && git tag presets
  # The stack test runs images and changes none: every stack, re-tested.
  echo x >scripts/stack-test.sh && git add . && git commit -qm "the stack test" && git tag stack-test
  # staging.visibility and staging.public decide who may pull, never what is
  # built (ADR-002 rev 29); any other staging field still builds.
  printf 'name: n\nupstream:\n  version: v2\nstaging:\n  visibility: public\n' >images/n/image.yaml
  git commit -qam "n public" && git tag staging-pub
  printf 'name: n\nupstream:\n  version: v2\nstaging:\n  visibility: public\n  public:\n    product: p\n    reason: r\n    decided: 2027-01-02\n    by: o\n' >images/n/image.yaml
  git commit -qam "n public, recorded" && git tag staging-rec
  printf 'name: n\nupstream:\n  version: v2\nstaging:\n  visibility: public\n  repository: x\n' >images/n/image.yaml
  git commit -qam "n staged elsewhere" && git tag staging-repo
) >/dev/null 2>&1
pr_images() { # <before-tag> <after-tag> <expected-json>
  local got
  got=$(cd "$PR" && scripts/pr-images.sh "$(git rev-parse "$1" 2>/dev/null || echo "$1")" "$(git rev-parse "$2")") || return 1
  [ "$got" = "$3" ] || {
    echo "expected $3, got $got"
    return 1
  }
}
PR_ALL='{"dirs":["images/a","images/b","images/c","images/d","images/e","images/ee","images/f","images/g"],"stacks":["stacks/s"],"retest":[],"retestStacks":[]}'
expect_pass "pr-images: one image changed lists it and the stacks that run it" \
  pr_images base b '{"dirs":["images/b"],"stacks":["stacks/s"],"retest":[],"retestStacks":[]}'
expect_pass "pr-images: an image's test changed re-tests it, the images whose tests read its directory and its stacks (DX.4)" \
  pr_images b a '{"dirs":[],"stacks":[],"retest":["images/a","images/c"],"retestStacks":["stacks/s"]}'
expect_pass "pr-images: an image changed does not list the images that only use our published, pinned build of it" \
  pr_images a e '{"dirs":["images/e"],"stacks":[],"retest":[],"retestStacks":[]}'
expect_pass "pr-images: a stack-only change lists the stack and its images" \
  pr_images e stack '{"dirs":["images/a","images/b"],"stacks":["stacks/s"],"retest":[],"retestStacks":[]}'
expect_pass "pr-images: a docs-only change lists nothing" \
  pr_images stack docs '{"dirs":[],"stacks":[],"retest":[],"retestStacks":[]}'
expect_pass "pr-images: a script change lists every image and stack" \
  pr_images docs script "$PR_ALL"
expect_pass "pr-images: a tools.env line that is no pin lists every image and stack" \
  pr_images script tools "$PR_ALL"
expect_pass "pr-images: renovate.json lists nothing" pr_images tools other '{"dirs":[],"stacks":[],"retest":[],"retestStacks":[]}'
expect_pass "pr-images: a removed image is not listed" \
  pr_images other rm-g '{"dirs":[],"stacks":[],"retest":[],"retestStacks":[]}'
PR_ALL2=$(jq -c '.dirs -= ["images/g"]' <<<"$PR_ALL")
expect_pass "pr-images: the rules, their tests, the Go tests and other workflows list nothing" \
  pr_images rm-g static '{"dirs":[],"stacks":[],"retest":[],"retestStacks":[]}'
expect_pass "pr-images: a pin in tools.env lists what names it" pr_images pins bump-e '{"dirs":["images/d"],"stacks":[],"retest":[],"retestStacks":[]}'
expect_pass "pr-images: a pin no image, stack or shared script names lists nothing" pr_images bump-e bump-u '{"dirs":[],"stacks":[],"retest":[],"retestStacks":[]}'
expect_pass "pr-images: a pin a pipeline script names lists every image and stack" pr_images bump-u bump-s "$PR_ALL2"
expect_pass "pr-images: an image's test-pins.env re-tests that image only (DX.6, DX.4)" \
  pr_images test-and-image test-pins '{"dirs":[],"stacks":[],"retest":["images/d"],"retestStacks":[]}'
expect_pass "pr-images: a stack's test-pins.env lists that stack and its images (DX.6)" \
  pr_images test-pins stack-pins '{"dirs":["images/a","images/b"],"stacks":["stacks/s"],"retest":[],"retestStacks":[]}'
expect_pass "pr-images: the test library re-tests the images whose tests use it (DX.4)" pr_images lib lib2 '{"dirs":[],"stacks":[],"retest":["images/f"],"retestStacks":[]}'
expect_pass "pr-images: a pin the test library names lists those images too" pr_images lib2 bump-e2 '{"dirs":["images/d","images/f"],"stacks":[],"retest":[],"retestStacks":[]}'
expect_pass "pr-images: the images workflow lists every image and stack" pr_images bump-e2 workflow "$PR_ALL2"
expect_pass "pr-images: a pipeline tool's source lists nothing: images use the build tools.env pins" \
  pr_images workflow tool-src '{"dirs":[],"stacks":[],"retest":[],"retestStacks":[]}'
expect_pass "pr-images: the pull-request gates' own scripts list nothing" \
  pr_images tool-src gates '{"dirs":[],"stacks":[],"retest":[],"retestStacks":[]}'
expect_pass "pr-images: the chart test's scripts re-test only the images that declare charts (DX.4)" \
  pr_images charts-img chart-scripts '{"dirs":[],"stacks":[],"retest":["images/h"],"retestStacks":[]}'
expect_pass "pr-images: a chart the factory builds re-tests the images that deploy it (DX.4)" \
  pr_images chart-scripts chart-dir '{"dirs":[],"stacks":[],"retest":["images/h"],"retestStacks":[]}'
# ... and the image workflow starts for it: without charts/** in its paths a
# chart change merged with no chart test (#968; owner, 2026-12-31).
images_workflow_on_charts() {
  sed -n '/^  pull_request:/,/^[a-z]/p' .github/workflows/images.yaml | grep -qx '      - charts/\*\*'
}
expect_pass "images.yaml: a pull request that changes a chart under charts/ starts the image jobs (its chart test)" images_workflow_on_charts
expect_pass "pr-images: deploy/, scripts/leftovers-allowed.txt, scripts/smoke-sweep.sh, scripts/cluster-lock.sh, the pilot's timer, actionlint's config and the build runners' label file list nothing" \
  pr_images stack-pins deploy '{"dirs":[],"stacks":[],"retest":[],"retestStacks":[]}'
expect_pass "pr-images: the xpkg smoke scripts re-test only the Crossplane packages (kind: xpkg, DX.4)" \
  pr_images xpkg-img xpkg-scripts '{"dirs":[],"stacks":[],"retest":["images/x"],"retestStacks":[]}'
PR_ALL3=$(jq -c '.dirs = (.dirs + ["images/h","images/i","images/n","images/x"] | sort)' <<<"$PR_ALL2")
# A script that only tests an image (TEST_SCRIPTS, DX.4): every image and stack, re-tested.
PR_RT3=$(jq -c '{dirs: [], stacks: [], retest: .dirs, retestStacks: .stacks}' <<<"$PR_ALL3")
expect_pass "pr-images: verify.mk, which no image job reads, lists nothing (SA-10773)" \
  pr_images make verify-mk '{"dirs":[],"stacks":[],"retest":[],"retestStacks":[]}'
expect_pass "pr-images: a pin only verify.mk names lists nothing (SA-10773)" \
  pr_images verify-mk bump-l '{"dirs":[],"stacks":[],"retest":[],"retestStacks":[]}'
expect_pass "pr-images: a pin the Makefile names lists every image and stack" pr_images bump-l bump-m "$PR_ALL3"
expect_pass "pr-images: the Makefile, which holds the image jobs' targets, lists every image and stack" \
  pr_images bump-m makefile "$PR_ALL3"
expect_pass "pr-images: the network and smoke self-tests list nothing (SA-10836)" \
  pr_images selftests-img selftests '{"dirs":[],"stacks":[],"retest":[],"retestStacks":[]}'
expect_pass "pr-images: smoke-kind.sh, which the smoke self-test and every image job run, re-tests every image and stack (DX.4)" \
  pr_images selftests smoke-kind "$PR_RT3"
expect_pass "pr-images: the stack test re-tests every stack, and builds nothing" \
  pr_images presets stack-test '{"dirs":[],"stacks":[],"retest":[],"retestStacks":["stacks/s"]}'
# The sweep fails only on a finding the new version lost, on published
# releases, and does not sweep how check-parity reads an image: the re-test
# runs these checks (test-image.sh) on every published release (DX.4).
expect_pass "pr-images: a check the sweep runs, check-labels or check-parity, re-tests every image and stack (SA-10782, DX.4)" \
  pr_images smoke-kind swept "$PR_RT3"
# The image and stack jobs call only the Makefile's IMAGE_GOALS, and for those
# make does not read verify.mk: a change to it cannot reach them (SA-10773).
image_goals_skip_verify_mk() {
  local goals called g d
  goals=$(sed -n 's/^IMAGE_GOALS := //p' Makefile)
  [ -n "$goals" ] || { echo "no IMAGE_GOALS in the Makefile"; return 1; }
  called=$(grep -hoE 'run: make [a-z][a-z-]*' .github/workflows/images.yaml .github/workflows/build-certify.yaml | awk '{print $3}' | sort -u)
  [ -n "$called" ] || { echo "no make goal found in the image workflows"; return 1; }
  for g in $called; do
    grep -qw -- "$g" <<<"$goals" || { echo "the image workflows call make $g, which is not in IMAGE_GOALS"; return 1; }
  done
  d="$TMP/image-goals" && rm -rf "$d" && mkdir -p "$d" && cp Makefile tools.env "$d/"
  echo "\$(error verify.mk was read)" >"$d/verify.mk"
  # shellcheck disable=SC2086 # one word per goal
  make -s -n -C "$d" $goals >/dev/null || { echo "an image goal read verify.mk"; return 1; }
  ! make -s -n -C "$d" verify >/dev/null 2>&1 || { echo "control: make verify did not read verify.mk"; return 1; }
  ! make -s -n -C "$d" >/dev/null 2>&1 || { echo "control: make with no goal did not read verify.mk"; return 1; }
}
expect_pass "pr-images: the image jobs call only the Makefile's image goals, and those never read verify.mk" image_goals_skip_verify_mk
# The fixture's tools.env has no yq pin; the repository's is the one CI uses.
PR_YQ=$(sed -n 's/^YQ_IMAGE=//p' tools.env)
with_yq() { YQ_IMAGE="$PR_YQ" "$@"; }
# One definition (change-kind-lib.sh): over every pair of fixture commits, an
# image a merge would publish (changed-images.sh) is built (pr-images.sh dirs),
# never only re-tested (DX.4).
publish_is_built() {
  local tags prev t pub out
  tags=$(git -C "$PR" tag --sort=creatordate)
  prev=''
  for t in $tags; do
    if [ -n "$prev" ]; then
      pub=$(cd "$PR" && scripts/changed-images.sh "$(git rev-parse "$prev")" "$(git rev-parse "$t")" 2>/dev/null | jq -r '.[]')
      out=$(cd "$PR" && scripts/pr-images.sh "$(git rev-parse "$prev")" "$(git rev-parse "$t")" 2>/dev/null)
      for d in $pub; do
        jq -e --arg d "$d" '(.dirs | index($d)) and ((.retest | index($d)) | not)' <<<"$out" >/dev/null ||
          { echo "$prev..$t: $d is published by a merge but not built: $out"; return 1; }
      done
    fi
    prev=$t
  done
}
expect_pass "pr-images: an image a merge would publish is always built, never only re-tested (DX.4)" with_yq publish_is_built
PR_RT='"images/a","images/b","images/c","images/d","images/e","images/ee","images/f","images/h","images/i"'
expect_pass "pr-images: a test waiver renewed re-tests the image, as a merge does not publish it (DX.4)" \
  with_yq pr_images waiver-base waiver '{"dirs":[],"stacks":[],"retest":["images/c"],"retestStacks":[]}'
expect_pass "pr-images: a test script re-tests every image and stack, and builds none (DX.4)" \
  pr_images waiver test-script "{\"dirs\":[],\"stacks\":[],\"retest\":[$PR_RT],\"retestStacks\":[\"stacks/s\"]}"
expect_pass "pr-images: a test script and an image: that image and its stacks built, every other image re-tested (DX.4)" \
  pr_images test-script test-and-image "{\"dirs\":[\"images/b\"],\"stacks\":[\"stacks/s\"],\"retest\":[${PR_RT/\"images\/b\",/}],\"retestStacks\":[]}"
expect_pass "pr-images: the xpkg smoke scripts re-test only the Crossplane packages (kind: xpkg; SA-10771, DX.4)" \
  pr_images xpkg-img xpkg-scripts '{"dirs":[],"stacks":[],"retest":["images/x"],"retestStacks":[]}'
expect_pass "pr-images: a Renovate preset for consumers (renovate-presets/) lists nothing" pr_images swept presets '{"dirs":[],"stacks":[],"retest":[],"retestStacks":[]}'
expect_pass "pr-images: a change to an image's notes only lists nothing" with_yq pr_images n notes '{"dirs":[],"stacks":[],"retest":[],"retestStacks":[]}'
expect_pass "pr-images: notes and another field changed list the image" with_yq pr_images notes notes-more '{"dirs":["images/n"],"stacks":[],"retest":[],"retestStacks":[]}'
expect_pass "pr-images: notes only, when yq cannot run, list the image" with_yq no_engine pr_images n notes '{"dirs":["images/n"],"stacks":[],"retest":[],"retestStacks":[]}'
expect_pass "pr-images: declaring staging.visibility public lists nothing (ADR-002 rev 29)" with_yq pr_images stack-test staging-pub '{"dirs":[],"stacks":[],"retest":[],"retestStacks":[]}'
expect_pass "pr-images: adding or removing a staging.public record lists nothing" with_yq pr_images staging-pub staging-rec '{"dirs":[],"stacks":[],"retest":[],"retestStacks":[]}'
expect_pass "pr-images: removing staging.visibility and its record lists nothing" with_yq pr_images staging-rec stack-test '{"dirs":[],"stacks":[],"retest":[],"retestStacks":[]}'
expect_pass "pr-images: another staging field lists the image" with_yq pr_images staging-pub staging-repo '{"dirs":["images/n"],"stacks":[],"retest":[],"retestStacks":[]}'
# The list of scripts that cannot change an image must stay true: nothing the
# image and stack jobs run may call one (check-image.sh and pr-images.sh aside:
# the script says why).
static_scripts_stay_static() {
  local names f hit bad=0
  names=$(sed -n "s/^STATIC_SCRIPTS='\(.*\)'$/\1/p" scripts/pr-images.sh)
  [ -n "$names" ] || return 1
  for f in .github/workflows/images.yaml .github/workflows/build-certify.yaml $(git ls-files scripts images stacks); do
    case "$f" in scripts/*.sh) [[ "$(basename "$f" .sh)" =~ ^($names)$ ]] && continue ;; *.patch | *.md | *image.yaml | */rpms.lock.yaml) continue ;; esac
    hit=$(grep -vE '^[[:space:]]*#' "$f" | grep -oE "scripts/($names)\.sh|\\\$\(dirname \"\\\$0\"\)/($names)\.sh" | grep -vE '(check-image|pr-images|change-kind-lib|ci-base)\.sh' | sort -u | paste -sd' ' -)
    [ -z "$hit" ] || { echo "$f runs $hit"; bad=1; }
  done
  return "$bad"
}
expect_pass "pr-images: nothing the image and stack jobs run calls a script listed as unable to change an image" static_scripts_stay_static
# DX.4: a change to a TEST_SCRIPTS script re-tests the published releases
# instead of building, which is only right if no build can run one. Nothing
# make build runs (build-image.sh and every script it calls, transitively)
# may call a TEST_SCRIPTS script.
build_reaches() { # <repo root>: the scripts make build runs, one per line
  local root=$1 todo seen s calls
  todo=$(sed -n '/^build:/,/^[^[:space:]]/p' "$root/Makefile" | grep -oE 'scripts/[a-z0-9-]+\.sh' | sort -u)
  seen=''
  while [ -n "$todo" ]; do
    s=$(head -n1 <<<"$todo")
    todo=$(sed 1d <<<"$todo")
    case " $seen " in *" $s "*) continue ;; esac
    seen+=" $s"
    echo "$s"
    [ -f "$root/$s" ] || continue
    # shellcheck disable=SC2016 # literal text for a generated stand-in
    calls=$(grep -vE '^[[:space:]]*#' "$root/$s" | grep -oE '(scripts/|\$\(dirname "\$0"\)/)[a-z0-9-]+\.sh' | sed -E 's#^.*/#scripts/#' | sort -u)
    todo=$(printf '%s\n%s\n' "$todo" "$calls" | sed '/^$/d')
  done
}
test_scripts_stay_out_of_the_build() { # <repo root>
  local names hits
  names=$(sed -n "s/^TEST_SCRIPTS='\(.*\)'$/\1/p" "$1/scripts/pr-images.sh")
  [ -n "$names" ] || { echo "no TEST_SCRIPTS in pr-images.sh"; return 1; }
  hits=$(build_reaches "$1" | grep -E "^scripts/($names)\.sh$" || true)
  [ -z "$hits" ] || { echo "make build runs a test-only script: $hits"; return 1; }
}
expect_pass "pr-images: nothing make build runs calls a script listed as only testing an image (DX.4)" \
  test_scripts_stay_out_of_the_build "$ROOT"
TB="$TMP/test-out-of-build"
mkdir -p "$TB/scripts"
printf 'build:\n\tscripts/build-image.sh x\n' >"$TB/Makefile"
# shellcheck disable=SC2016 # literal text for a generated stand-in
printf '#!/usr/bin/env bash\n"$(dirname "$0")/prefetch.sh"\n' >"$TB/scripts/build-image.sh"
printf '#!/usr/bin/env bash\nscripts/smoke-test.sh\n' >"$TB/scripts/prefetch.sh"
grep "^TEST_SCRIPTS=" scripts/pr-images.sh >"$TB/scripts/pr-images.sh"
expect_fail "pr-images: ... a build that reaches one, two calls deep, is refused" "smoke-test.sh" \
  test_scripts_stay_out_of_the_build "$TB"
# The same for tools/<name>/: those jobs may use a tool only as the published
# image tools.env pins, never from its source here.
tool_sources_stay_out() {
  local names dirs f hit bad=0
  names=$(sed -n "s/^STATIC_SCRIPTS='\(.*\)'$/\1/p" scripts/pr-images.sh)
  dirs=$(git ls-files tools | cut -d/ -f2 | sort -u | paste -sd'|' -)
  [ -n "$names" ] && [ -n "$dirs" ] || return 1
  for f in .github/workflows/images.yaml .github/workflows/build-certify.yaml $(git ls-files scripts images stacks); do
    [[ "$f" =~ ^scripts/($names)\.sh$ ]] && continue
    hit=$(grep -vE '^[[:space:]]*#' "$f" | sed 's#ghcr\.io/stakater/tools/##g' | grep -oE "(^|[^_[:alnum:]])tools/($dirs)([^-[:alnum:]]|$)" | sort -u | paste -sd' ' -)
    [ -z "$hit" ] || { echo "$f reads $hit"; bad=1; }
  done
  return "$bad"
}
expect_pass "pr-images: nothing the image and stack jobs run reads a pipeline tool's source" tool_sources_stay_out
expect_pass "pr-images: an all-zero before lists every image and stack" \
  pr_images 0000000000000000000000000000000000000000 base "$PR_ALL"
expect_fail "pr-images: an unknown commit fails" "" \
  pr_images base deadbeef '{"dirs":[],"stacks":[]}'

# ----------------------------------------------------------- check-labels.sh
# ADR-009. Pure: labels as JSON, image.yaml as JSON, no container engine.
LBL="$TMP/labels"
mkdir -p "$LBL"
scripts/yaml-to-json.sh "$FIX/image-good/image.yaml" >"$LBL/image.json"
labels_ok() { scripts/check-labels.sh "$1" "$LBL/image.json"; }
expect_pass "check-labels: a correctly labelled image passes" \
  env EXPECT_RELEASE=3 EXPECT_VCS_REF=89abcdef0123456789abcdef0123456789abcdef \
  EXPECT_BASE_DIGEST=sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef \
  scripts/check-labels.sh "$FIX/labels/good.json" "$LBL/image.json"

# name | jq mutation of the good labels | text the failure must contain
# (the table is split on "|", so a mutation must not use jq's pipe)
while IFS='|' read -r name mutation pattern; do
  [ -z "$name" ] && continue
  jq "$mutation" "$FIX/labels/good.json" >"$LBL/case.json" || ko "check-labels: bad test mutation for '$name'"
  expect_fail "check-labels: $name fails" "$pattern" labels_ok "$LBL/case.json"
done <<'CASES'
a missing required label|del(.summary)|summary
a wrong image name|.name = "stakater/other"|name
a Red Hat trademark in the vendor|.vendor = "Red Hat Stakater"|trademark
a version that is not upstream's|.version = "v9.9.9"|version
the OCI source pointing at upstream|.["org.opencontainers.image.source"] = "https://github.com/example/example"|org.opencontainers.image.source
a revision that is not a commit|. + {"org.opencontainers.image.revision": "main", "vcs-ref": "main"}|org.opencontainers.image.revision: must be the commit
revision and vcs-ref disagreeing|.["vcs-ref"] = "0000000000000000000000000000000000000000"|vcs-ref
vcs-ref inherited from the base (differs from revision)|.["vcs-ref"] = "8a43e4168bacb15fdb64420d59822ce86c32934d"|vcs-ref
a build date that is not RFC 3339|. + {"build-date": "yesterday", "org.opencontainers.image.created": "yesterday"}|created: must be an RFC 3339
build-date and created disagreeing|.["build-date"] = "2026-11-20T18:10:41Z"|build-date
the url inherited from Red Hat|.url = "https://catalog.redhat.com/en/search?searchType=containers"|url
io.openshift.tags inherited from UBI|.["io.openshift.tags"] = "minimal rhel9"|io.openshift.tags
a missing upstream commit label|del(.["com.stakater.upstream.commit"])|com.stakater.upstream.commit
an upstream commit that is not the pinned one|.["com.stakater.upstream.commit"] = "ffffffffffffffffffffffffffffffffffffffff"|com.stakater.upstream.commit
a licence that differs from image.yaml|.["org.opencontainers.image.licenses"] = "MIT"|licenses
a missing base digest|del(.["org.opencontainers.image.base.digest"])|base.digest
a base digest that is not a digest|.["org.opencontainers.image.base.digest"] = "latest"|base.digest
a missing base name|del(.["org.opencontainers.image.base.name"])|base.name
a description that differs from image.yaml|.description = "something else"|description
a title that does not say whose build it is|.["org.opencontainers.image.title"] = "Example"|title
CASES
expect_fail "check-labels: a release that is not the one this build was given fails" "release" \
  env EXPECT_RELEASE=4 scripts/check-labels.sh "$FIX/labels/good.json" "$LBL/image.json"
expect_fail "check-labels: a build commit that is not this checkout fails" "revision" \
  env EXPECT_VCS_REF=1111111111111111111111111111111111111111 scripts/check-labels.sh "$FIX/labels/good.json" "$LBL/image.json"
expect_fail "check-labels: a base digest that is not the pinned one fails" "base.digest" \
  env EXPECT_BASE_DIGEST=sha256:ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff \
  scripts/check-labels.sh "$FIX/labels/good.json" "$LBL/image.json"

# ------------------------------------------------------------ smoke-test.sh
# The pod the smoke test runs, rendered without a cluster. Each line is a
# setting OpenShift's restricted security context imposes or that we add.
RENDERED=$(scripts/smoke-test.sh --render registry.example/img@sha256:abc "$FIX/image-good" 2>&1) || RENDERED="RENDER FAILED: $RENDERED"
rendered_has() { grep -qE -- "$1" <<<"$RENDERED"; }
while IFS='|' read -r name pattern; do
  [ -z "$name" ] && continue
  expect_pass "smoke-test: the pod $name" rendered_has "$pattern"
done <<'CASES'
runs the image under test|image: "?registry.example/img@sha256:abc
must run as non-root|runAsNonRoot: true
runs as an arbitrary high UID|runAsUser: 1000680000
runs in group 0, as on OpenShift|runAsGroup: 0
uses the default seccomp profile|type: RuntimeDefault
forbids privilege escalation|allowPrivilegeEscalation: false
drops every capability|^ +- ALL$
has a read-only root filesystem|readOnlyRootFilesystem: true
does not mount an API token by default|automountServiceAccountToken: false
probes the declared port|port: 8080
probes the declared path|path: "?/healthz
passes the declared environment|name: "?LOG_LEVEL
passes the declared arguments|^ +- serve$
never restarts on its own, so a crash is visible|restartPolicy: Never
is told its namespace, for $(POD_NAMESPACE) in arguments|fieldPath: metadata.namespace
is marked as having no route to the internet|stakater.com/no-internet: "?true
is given 30 seconds to stop when asked|terminationGracePeriodSeconds: 30
CASES
# No route to the internet (ADR-010 layer 4, ours: nobody else tests it). The
# policy lets the pod reach the cluster and nothing else.
POLICY=$(scripts/smoke-test.sh --render-policy 192.0.2.10 2>&1) || POLICY="RENDER FAILED: $POLICY"
policy_has() { grep -qE -- "$1" <<<"$POLICY"; }
while IFS='|' read -r name pattern; do
  [ -z "$name" ] && continue
  expect_pass "smoke-test: the network policy $name" policy_has "$pattern"
done <<'CASES'
is a NetworkPolicy|kind: NetworkPolicy
selects the pods marked for it|stakater.com/no-internet: "?true
restricts outgoing traffic|- Egress
allows every namespace of the cluster|namespaceSelector: \{\}
allows the Kubernetes API server it was given|cidr: "?192.0.2.10/32
CASES
expect_fail "smoke-test: the network policy names no address outside the cluster" "" policy_has '0\.0\.0\.0/0'
# smoke.writable: paths the image must be able to write to get an empty
# volume each, because the root filesystem is read-only. OpenCost priced every
# node at zero without one at /var/configs (found 2026-11-29).
while IFS='|' read -r name pattern; do
  [ -z "$name" ] && continue
  expect_pass "smoke-test: declared writable paths $name" rendered_has "$pattern"
done <<'CASES'
are mounted|mountPath: "?/var/lib/example
are empty volumes|emptyDir: \{\}
CASES
dir=$(mutate writable-relative image.yaml 's|writable: \["/var/lib/example"\]|writable: ["var/lib/example"]|')
expect_fail "check-image: a relative writable path fails rule 14 for a container too" "rule 14:.*smoke.writable" scripts/check-image.sh "$dir"
# smoke.files: an image that needs a config file to start gets it mounted.
while IFS='|' read -r name pattern; do
  [ -z "$name" ] && continue
  expect_pass "smoke-test: declared files $name" rendered_has "$pattern"
done <<'CASES'
are carried in a ConfigMap|kind: ConfigMap
keep their content|mode: test
are mounted at the declared path|mountPath: /etc/example/config.yaml
are mounted read-only|readOnly: true
CASES
rendered_omits_uid() {
  local out
  out=$(SMOKE_RUN_AS_USER="" scripts/smoke-test.sh --render registry.example/img@sha256:abc "$FIX/image-good") || return 1
  ! grep -q 'runAsUser' <<<"$out"
}
expect_pass "smoke-test: on OpenShift the UID is left for the cluster to assign" rendered_omits_uid

# ---------------------------------- smoke-test.sh on a long-lived cluster
# Level 2 runs on an OpenShift cluster that outlives every run (story P.2b,
# shared with other workloads, ADR-007 rev 5). By default each run gets a
# fresh namespace, made with a ProjectRequest so the runner is admin of that
# project only; SMOKE_NAMESPACE keeps #70's fixed-namespace mode. A stub
# kubectl logs every call and plays a cluster where the pod is admitted, Ready
# and serving. STUB_CANI answers "kubectl auth can-i create" (yes or no); the
# identity may list every kind (STUB_CANLIST, can-i --list); STUB_BEFORE and
# STUB_AFTER are the cluster-scoped objects listed before the run and every
# time after; STUB_SWEEP is what carries a run label from earlier runs, and
# STUB_NAMESPACES the cluster's namespaces.
FN="$TMP/fixed-ns"
mkdir -p "$FN/bin" "$FN/image-good"
# The image without its functional test: these cases are about the namespace,
# not the mutation check.
cp "$FIX/image-good/image.yaml" "$FIX/image-good/Containerfile" "$FN/image-good/"
cat >"$FN/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$KLOG"
case "$*" in
  # The project's smoke-tester (a namespaced run, kubectl --as).
  '--as='*' auth can-i create '*)
    echo "${STUB_TESTER_CANI:-no}"
    [ "${STUB_TESTER_CANI:-no}" = yes ]
    exit
    ;;
  'auth can-i create '*)
    echo "${STUB_CANI:-no}"
    [ "${STUB_CANI:-no}" = yes ]
    exit
    ;;
  'auth can-i --list'*) printf '%b\n' "${STUB_CANLIST:-Resources   Non-Resource URLs   Resource Names   Verbs\n*.*   []   []   [*]}" ;;
  # Who the runner is, and the RBAC that binds it (its own, never a leftover).
  'auth whoami'*)
    [ -z "${STUB_WHOAMI_FAIL:-}" ] || exit 1
    printf '%s' "${STUB_WHOAMI:-system:serviceaccount:runners:runner}"
    ;;
  'get clusterrolebindings.rbac.authorization.k8s.io -o json'*) if [ -n "${STUB_CRBS:-}" ]; then printf '%s' "$STUB_CRBS"; else echo '{"items":[]}'; fi ;;
  # OpenShift's projectrequests says it may be listed; the answer is a Status.
  # Its authorization.openshift.io kinds and its projects only mirror RBAC and
  # namespaces.
  'api-resources --namespaced=false'*) printf 'namespaces\nclusterroles.rbac.authorization.k8s.io\nnodes\nnodes.metrics.k8s.io\nprojectrequests.project.openshift.io\nclusterroles.authorization.openshift.io\nclusterrolebindings.authorization.openshift.io\nprojects.project.openshift.io\n' ;;
  'api-resources --api-group=project.openshift.io'*) [ -z "${STUB_PROJECTS:-}" ] || echo projects.project.openshift.io ;;
  *' -l stakater.com/smoke-run -o name'*)
    # kubectl warns on stderr when a listed kind is deprecated (ComponentStatus).
    [ -z "${STUB_SWEEP_WARN:-}" ] || echo 'Warning: v1 ComponentStatus is deprecated in v1.19+' >&2
    printf '%s' "${STUB_SWEEP:-}" ;;
  'get namespaces -o name'*) printf '%s' "${STUB_NAMESPACES:-}" ;;
  # One object the sweep deleted: itself if it is still there (STUB_STUCK, a
  # List of what is stuck deleting), nothing if it is gone; STUB_KIND_GONE: an
  # object whose kind went with its CRD.
  'get '*' --ignore-not-found -o json')
    case "$2" in "${STUB_KIND_GONE:-none}"/*)
      echo "error: the server doesn't have a resource type \"${2%%/*}\"" >&2
      exit 1
      ;;
    esac
    [ -z "${STUB_STUCK:-}" ] || jq --arg n "${2#*/}" '.items[] | select(.metadata.name == $n)' <<<"$STUB_STUCK"
    ;;
  # The custom resources of one CRD (STUB_CRS: {"<crd>": {"items": [...]}}).
  'get '*' -A -o json') if [ -n "${STUB_CRS:-}" ]; then jq --arg c "$2" '.[$c] // {items: []}' <<<"$STUB_CRS"; else echo '{"items":[]}'; fi ;;
  'get validatingwebhookconfigurations,mutatingwebhookconfigurations -o json') if [ -n "${STUB_WEBHOOKS:-}" ]; then printf '%s' "$STUB_WEBHOOKS"; else echo '{"items":[]}'; fi ;;
  'get namespaces,'*' -o json')
    # The first listing is before the run, every later one after it. One
    # object per line: its kubectl name, then its labels as key=value, and
    # "@deleting" for one that is being deleted and held by a finalizer. Its
    # resourceVersion and status differ on every listing, as on a cluster.
    if [ -e "$KLOG.listed" ]; then objs=${STUB_AFTER:-}; else objs=${STUB_BEFORE:-}; fi
    touch "$KLOG.listed"
    printf '%s\n' "$objs" | jq -R 'select(. != "") | split(" ") as $f | ($f[0] | split("/")) as [$k, $n] | ($k | index(".")) as $i
      | { apiVersion: (if $i then $k[$i + 1:] + "/v1" else "v1" end), kind: (if $i then $k[:$i] else $k end),
          metadata: ({ name: $n, uid: "uid-\($f[0])", resourceVersion: "\(now)" }
            + (if ($f | index("@deleting")) then { deletionTimestamp: "2026-12-10T17:26:00Z", finalizers: ["customresourcecleanup.apiextensions.k8s.io"] } else {} end)
            + (($f[1:] | map(select(. != "@deleting"))) as $l | if ($l | length) > 0 then { labels: ($l | map(split("=") | { key: .[0], value: .[1] }) | from_entries) } else {} end)),
          status: { observed: now } }' | jq -s '{ apiVersion: "v1", kind: "List", items: . }'
    ;;
  *' -l stakater.com/smoke-run='*' -o name'*) printf '%s' "${STUB_RUN_OBJS:-}" ;;
  *'get configmap crossplane-smoke-owner'*) exit 1 ;;
  *'type=="Ready"'*) printf True ;;
  *'.status.phase'*) printf Running ;;
  *restartCount*) printf 0 ;;
  *'get pods -o json'*)
    if [ -n "${STUB_PODS:-}" ]; then
      # @made: the name of the SCC the run made.
      made=$(sed -n 's/^ *"name": "\(smoke-image-good-[0-9]*\)".*/\1/p' "$KLOG" | head -n 1)
      printf '%s' "${STUB_PODS/@made/$made}"
    else
      printf '{"items":[{"metadata":{"name":"smoke","annotations":{"openshift.io/scc":"%s"}}}]}' "${STUB_SCC:-}"
    fi
    ;;
  *endpointslices*) echo 192.0.2.10 ;;
  *'get configmaps'*) printf 'configmap/kube-root-ca.crt\nconfigmap/openshift-service-ca.crt\nconfigmap/left-over\n' ;;
  *'apply -f -'* | *'create -f -'*) cat >>"$KLOG" ;;
  *' apply -f /'*) cat "${@: -1}"* >>"$KLOG" ;; # the extra manifests, a directory
esac
exit 0
STUB
# Never a real helm: a cleanup under test must not reach a real cluster.
# shellcheck disable=SC2016 # the stub's own variables
printf '#!/usr/bin/env bash\necho "helm $*" >>"$KLOG"\n' >"$FN/bin/helm"
chmod +x "$FN/bin/kubectl" "$FN/bin/helm"
# fixed_smoke <log> [VAR=value...]: run the smoke test against the stub
fixed_smoke() {
  local log=$1
  shift
  : >"$log"
  rm -f "$log.listed"
  env PATH="$FN/bin:$PATH" KLOG="$log" SMOKE_LEFTOVER_TIMEOUT=0 "$@" scripts/smoke-test.sh registry.example/img@sha256:abc "$FN/image-good"
}
fixed_ns_untouched() {
  fixed_smoke "$FN/untouched.log" SMOKE_NAMESPACE=fixed >/dev/null 2>&1 || return 1
  if grep -nE '^(create|label|delete) namespace|ProjectRequest|delete projects' "$FN/untouched.log"; then return 1; fi
  grep -q -- '-n fixed apply -f -' "$FN/untouched.log"
}
expect_pass "smoke-test: in a fixed namespace, no namespace is created, labelled or deleted, and the pod goes there" fixed_ns_untouched
fixed_ns_emptied() {
  fixed_smoke "$FN/emptied.log" SMOKE_NAMESPACE=fixed >/dev/null 2>&1 || return 1
  [ "$(grep -c -- '-n fixed delete all --all' "$FN/emptied.log")" -ge 2 ] || return 1
  grep -q -- '-n fixed delete configmap/left-over' "$FN/emptied.log" || return 1
  ! grep -qE 'delete .*configmap/(kube-root-ca.crt|openshift-service-ca.crt)' "$FN/emptied.log"
}
expect_pass "smoke-test: a fixed namespace is emptied before and after, sparing the cluster's own ConfigMaps" fixed_ns_emptied
expect_fail "smoke-test: a pod admitted under another SCC than required fails" "anyuid.*restricted-v2|restricted-v2.*anyuid" \
  fixed_smoke "$FN/scc-bad.log" SMOKE_NAMESPACE=fixed STUB_SCC=anyuid SMOKE_REQUIRE_SCC=restricted-v2
expect_pass "smoke-test: a pod admitted under the required SCC passes" \
  fixed_smoke "$FN/scc-good.log" SMOKE_NAMESPACE=fixed STUB_SCC=restricted-v2 SMOKE_REQUIRE_SCC=restricted-v2
# A declared security profile (story G.1, ADR-010 revision 5). The namespace
# admits more, so the smoke test reads every pod back: the image under test may
# have what its profile names and nothing else, every other pod nothing.
over_profile() { # <jq edit of a good pair of pods>
  jq -n '{ items: [
    { metadata: { name: "nfs" }, spec: { volumes: [ { name: "d", emptyDir: {} } ], containers: [ { name: "nfs", image: "img",
      securityContext: { runAsUser: 0, allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"], add: ["CHOWN"] } } } ] } },
    { metadata: { name: "client" }, spec: { securityContext: { runAsUser: 1000 }, containers: [ { name: "c", image: "other",
      securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } } ] } } ] } | '"$1" |
    scripts/smoke-test.sh --check-profile '{"runAsUser":0,"capabilities":["CHOWN","SETUID"]}' img
}
expect_pass "smoke-test: pods within the declared profile pass" over_profile .
while IFS='~' read -r name edit pattern; do
  [ -n "$name" ] || continue
  expect_fail "smoke-test: beyond the declared profile, $name fails" "$pattern" over_profile "$edit"
done <<'CASES'
a capability it does not name~.items[0].spec.containers[0].securityContext.capabilities.add += ["SYS_ADMIN"]~nfs/nfs.*SYS_ADMIN
a capability on another image's container~.items[1].spec.containers[0].securityContext.capabilities.add = ["CHOWN"]~client/c.*CHOWN
root on another image's container~.items[1].spec.securityContext.runAsUser = 0~client/c.*root
a privileged container~.items[0].spec.containers[0].securityContext.privileged = true~nfs/nfs.*privileged
privilege escalation left on~del(.items[0].spec.containers[0].securityContext.allowPrivilegeEscalation)~nfs/nfs.*escalation
the default capabilities kept~del(.items[0].spec.containers[0].securityContext.capabilities.drop)~nfs/nfs.*drop
a writable root filesystem~.items[0].spec.containers[0].securityContext.readOnlyRootFilesystem = false~nfs/nfs.*root filesystem
the node's network~.items[0].spec.hostNetwork = true~nfs.*node
a hostPath volume~.items[0].spec.volumes += [{name: "h", hostPath: {path: "/"}}]~nfs.*hostPath
an init container of it~.items[0].spec.initContainers = [{name: "i", image: "img", securityContext: {privileged: true}}]~nfs/i.*privileged
no pod that runs the image~.items[0].spec.containers[0].image = "other"~no container runs
CASES
PF="$TMP/profile"
mkdir -p "$PF/image-good/smoke"
cp "$FN/image-good/Containerfile" "$PF/image-good/"
sed -e "s|^test:|test:\\
  securityProfile: $PROFILE_OK|" "$FN/image-good/image.yaml" >"$PF/image-good/image.yaml"
# shellcheck disable=SC2016 # the deploy script's own variable
printf '#!/usr/bin/env bash\necho "deploy got $TEST_SECURITY_PROFILE as $TEST_RUN_AS_USER" >>"$KLOG"\n' >"$PF/image-good/smoke/deploy.sh"
chmod +x "$PF/image-good/smoke/deploy.sh"
pod_under() { # <SCC of the pod>: what the cluster lists: one pod of the image, within the profile
  jq -cn --arg scc "$1" '{ items: [ { metadata: { name: "nfs", annotations: { "openshift.io/scc": $scc } }, spec: { containers: [
    { name: "nfs", image: "registry.example/img@sha256:abc", securityContext: { runAsUser: 0, allowPrivilegeEscalation: false,
      readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"], add: ["CHOWN"] } } } ] } } ] }'
}
profile_smoke() { # <log> [VAR=value...]
  local log=$1
  shift
  : >"$log"
  rm -f "$log.listed"
  env PATH="$FN/bin:$PATH" KLOG="$log" SMOKE_LEFTOVER_TIMEOUT=0 "$@" scripts/smoke-test.sh registry.example/img@sha256:abc "$PF/image-good"
}
profile_on_kind() {
  local out
  out=$(profile_smoke "$PF/kind.log" STUB_PODS="$(pod_under "")" 2>&1) || { printf '%s\n' "$out"; return 1; }
  grep -qE '^label namespace .*pod-security.kubernetes.io/enforce=privileged' "$PF/kind.log" &&
    grep -q 'deploy got {.*"CHOWN","DAC_READ_SEARCH".*} as 1000680000' "$PF/kind.log" &&
    grep -q '^ok   - .*declared security profile (root, CHOWN, DAC_READ_SEARCH)' <<<"$out" &&
    ! grep -qi 'restricted' <<<"$out" && ! grep -q SecurityContextConstraints "$PF/kind.log"
}
expect_pass "smoke-test: with a profile, the namespace admits it, the deploy script gets it, and no line says restricted" profile_on_kind
profile_on_openshift() { # <SCC the pod gets: ours or another>
  local scc=$1
  # The run's SCC is named after the run, so the stub answers with what was made.
  [ "$scc" != ours ] || scc=@made
  profile_smoke "$PF/ocp.log" SMOKE_REQUIRE_SCC=restricted-v2 SMOKE_RUN_AS_USER= STUB_PODS="$(pod_under "$scc")" || return 1
  grep -q '"kind": "SecurityContextConstraints"' "$PF/ocp.log" &&
    grep -qE '"system:serviceaccounts:smoke-image-good-[0-9]+"' "$PF/ocp.log" &&
    grep -qE '^delete securitycontextconstraints.security.openshift.io smoke-image-good-[0-9]+' "$PF/ocp.log"
}
expect_pass "smoke-test: on OpenShift a profile gets an SCC of the run's own, for that namespace only, deleted after" profile_on_openshift ours
# A pod's init container may run as an ordinary user (the one that waits for the
# network policy does): an SCC of root only refused that pod, and OpenShift
# admitted it under privileged instead (2026-12-17, SA-10414).
scc_any_user() { sed -n '/"kind": "SecurityContextConstraints"/,/^}/p' "$PF/ocp.log" | tr -d ' \n' | grep -q '"runAsUser":{"type":"RunAsAny"}'; }
expect_pass "smoke-test: the run's own SCC also admits a container of its pod that is not root" scc_any_user
expect_fail "smoke-test: on OpenShift, the image admitted under another SCC than the run's own fails" "nfs under privileged" profile_on_openshift privileged

# An extra manifest (a stub dependency) runs as the test's UID, never a fixed
# one: OpenShift's restricted-v2 rejects a UID outside the namespace's range,
# so there the line is dropped and the cluster assigns it.
mkdir -p "$FN/image-extras/smoke"
cp "$FN/image-good/image.yaml" "$FN/image-good/Containerfile" "$FN/image-extras/"
printf 'kind: ConfigMap\nmetadata:\n  namespace: __NAMESPACE__\nrunAsUser: __RUN_AS_USER__\nrunAsGroup: 0\n' >"$FN/image-extras/smoke/stub.yaml"
extras_smoke() { # <log> [VAR=value...]
  local log=$1
  shift
  : >"$log"
  rm -f "$log.listed"
  env PATH="$FN/bin:$PATH" KLOG="$log" SMOKE_LEFTOVER_TIMEOUT=0 SMOKE_NAMESPACE=fixed "$@" \
    scripts/smoke-test.sh registry.example/img@sha256:abc "$FN/image-extras" >/dev/null 2>&1
}
extras_uid() {
  extras_smoke "$FN/extras-uid.log" SMOKE_RUN_AS_USER=1000680000 || return 1
  grep -qx 'runAsUser: 1000680000' "$FN/extras-uid.log" && grep -qx '  namespace: fixed' "$FN/extras-uid.log"
}
expect_pass "smoke-test: __RUN_AS_USER__ in an extra manifest is the test's UID" extras_uid
extras_no_uid() {
  extras_smoke "$FN/extras-nouid.log" SMOKE_RUN_AS_USER= || return 1
  grep -qx 'runAsGroup: 0' "$FN/extras-nouid.log" && ! grep -q 'runAsUser' "$FN/extras-nouid.log"
}
expect_pass "smoke-test: where the cluster assigns the UID, the extra manifest's runAsUser line is dropped" extras_no_uid
# Fresh namespace, the default: made, labelled with the run and for
# restricted pod security, and deleted. On OpenShift (SMOKE_PROJECT_REQUEST=1)
# through the project API, so the runner needs no right over other namespaces.
fresh_namespace() { # <log> <made pattern> <deleted pattern> [VAR=value...]
  local log=$1 made=$2 gone=$3
  shift 3
  fixed_smoke "$log" "$@" >/dev/null 2>&1 || return 1
  grep -qE "$made" "$log" &&
    grep -qE '^label namespace smoke-image-good-[0-9]+ --overwrite stakater.com/smoke-run=smoke-image-good-[0-9]+ stakater.com/test-owner=hardened-images .*pod-security.kubernetes.io/enforce=restricted' "$log" &&
    grep -qE "$gone" "$log"
}
expect_pass "smoke-test: by default each run makes its own namespace, labelled with the run, and deletes it" \
  fresh_namespace "$FN/fresh.log" '^create namespace smoke-image-good-' '^delete namespace smoke-image-good-'
expect_pass "smoke-test: on OpenShift the namespace is a ProjectRequest, deleted as a project" \
  fresh_namespace "$FN/project.log" '"kind": ?"ProjectRequest"' '^delete projects.project.openshift.io smoke-image-good-' SMOKE_PROJECT_REQUEST=1
# Cluster-scoped leftovers: the cluster outlives the run, so what a run
# created outside its namespace must be gone after it.
leftover_says() { # <log> <pattern> [VAR=value...]: the run passes and prints a line matching <pattern>
  local log=$1 pattern=$2 out
  shift 2
  out=$(fixed_smoke "$log" "$@" 2>&1) || {
    printf '%s\n' "$out"
    return 1
  }
  grep -qE -- "$pattern" <<<"$out"
}
expect_pass "smoke-test: an identity that can create no cluster-scoped object cannot leave one, and says so" \
  leftover_says "$FN/cani-no.log" '^ok   - this identity can create no cluster-scoped object' SMOKE_NAMESPACE=fixed STUB_CANI=no
# Any new cluster-scoped object, whoever made it (the test, a chart, the
# software under test), fails the run, by name.
expect_fail "smoke-test: a new ClusterRole left after the run fails it, by name" "still there.*clusterrole.rbac.authorization.k8s.io/smoke-x" \
  fixed_smoke "$FN/left.log" STUB_CANI=yes STUB_AFTER='clusterrole.rbac.authorization.k8s.io/smoke-x'
expect_pass "smoke-test: with nothing left behind, the run says the cluster is as it found it" \
  leftover_says "$FN/clean.log" '^ok   - every cluster-scoped object this run created is gone' STUB_CANI=yes
expect_pass "smoke-test: new objects that scripts/leftovers-allowed.txt lets stay (a node joined) do not fail the run" \
  leftover_says "$FN/allowed.log" '^ok   - every cluster-scoped object this run created is gone' STUB_CANI=yes STUB_AFTER='node/worker-9'
expect_pass "smoke-test: on a throwaway cluster (SMOKE_LEFTOVERS=report) a leftover is reported, not failed" \
  leftover_says "$FN/report.log" '^note - .*clusterrole.rbac.authorization.k8s.io/x' STUB_CANI=yes SMOKE_LEFTOVERS=report STUB_AFTER='clusterrole.rbac.authorization.k8s.io/x'
expect_fail "smoke-test: an identity that may create cluster-scoped objects but list none fails, it is not skipped" "list none" \
  fixed_smoke "$FN/nolist.log" STUB_CANI=yes STUB_CANLIST='Resources   Non-Resource URLs   Resource Names   Verbs\npods   []   []   [list]'
# The sweep: what earlier runs left goes first, before this run lists the cluster.
sweeps_first() {
  fixed_smoke "$FN/sweep.log" STUB_CANI=yes STUB_SWEEP='clusterrole.rbac.authorization.k8s.io/smoke-old' \
    STUB_NAMESPACES="$(printf 'namespace/default\nnamespace/smoke-opencost-1\n')" >/dev/null 2>&1 || return 1
  grep -q '^delete clusterrole.rbac.authorization.k8s.io/smoke-old' "$FN/sweep.log" &&
    grep -q '^delete namespace/smoke-opencost-1' "$FN/sweep.log" &&
    ! grep -q '^delete namespace/default' "$FN/sweep.log"
}
expect_pass "smoke-test: on a long-lived cluster, what earlier runs left (run label, smoke- namespaces) is swept first" sweeps_first
no_sweep_when_throwaway() {
  fixed_smoke "$FN/nosweep.log" STUB_CANI=yes SMOKE_LEFTOVERS=report STUB_SWEEP='clusterrole.rbac.authorization.k8s.io/smoke-old' >/dev/null 2>&1 || return 1
  ! grep -q '^delete clusterrole' "$FN/nosweep.log"
}
expect_pass "smoke-test: on a throwaway cluster (report) nothing is swept" no_sweep_when_throwaway
# Story P.2l, ADR-007 rev 8 rule 6. SMOKE_SCOPE=namespaced: the deploy, the
# pod and the tests run as the project's smoke-tester (impersonated), which
# must be unable to write outside the project; only what carries the run label
# is checked, and no whole-cluster listing is taken (other tests run beside).
scope_namespaced() {
  fixed_smoke "$FN/ns-scope.log" STUB_CANI=yes SMOKE_SCOPE=namespaced >/dev/null 2>&1 || return 1
  grep -q -- '-n smoke-image-good-[0-9]* create serviceaccount smoke-tester' "$FN/ns-scope.log" &&
    grep -q -- '--clusterrole=admin --serviceaccount=smoke-image-good-[0-9]*:smoke-tester' "$FN/ns-scope.log" &&
    grep -q -- '^--as=system:serviceaccount:smoke-image-good-[0-9]*:smoke-tester .* -n smoke-image-good-[0-9]* apply -f -' "$FN/ns-scope.log" &&
    ! grep -q '^get namespaces,.* -o json$' "$FN/ns-scope.log"
}
expect_pass "smoke-test: a namespaced run applies the pod as the project's smoke-tester, and lists no whole cluster" scope_namespaced
expect_fail "smoke-test: a namespaced run fails if its tester may create a cluster-scoped object" "may create clusterroles" \
  fixed_smoke "$FN/ns-cani.log" STUB_CANI=yes STUB_TESTER_CANI=yes SMOKE_SCOPE=namespaced
expect_fail "smoke-test: a namespaced run fails on an object left with its run label" "carrying this run's label are still there" \
  fixed_smoke "$FN/ns-left.log" STUB_CANI=yes SMOKE_SCOPE=namespaced STUB_RUN_OBJS='clusterrole.rbac.authorization.k8s.io/left'
# SMOKE_SCOPE=scoped: only what is attributable to the run is checked, so a
# new object of another test beside it does not fail this one; one of its
# own declared groups does.
mkdir -p "$FN/image-scoped/smoke"
cp "$FN/image-good/image.yaml" "$FN/image-good/Containerfile" "$FN/image-scoped/"
echo 'example.com  # its CRDs' >"$FN/image-scoped/smoke/crd-groups.txt"
scoped_smoke() { # <log> [VAR=value...]
  local log=$1
  shift
  : >"$log"
  rm -f "$log.listed"
  env PATH="$FN/bin:$PATH" KLOG="$log" SMOKE_LEFTOVER_TIMEOUT=0 STUB_CANI=yes "$@" scripts/smoke-test.sh registry.example/img@sha256:abc "$FN/image-scoped"
}
expect_pass "smoke-test: a scoped run is not failed by a new object no mark ties to it" \
  scoped_smoke "$FN/sc-other.log" SMOKE_SCOPE=scoped STUB_AFTER='clusterrole.rbac.authorization.k8s.io/beside'
expect_fail "smoke-test: ... which a serial run fails on" "still there after its cleanup: clusterrole.rbac.authorization.k8s.io/beside" \
  scoped_smoke "$FN/sc-serial.log" STUB_AFTER='clusterrole.rbac.authorization.k8s.io/beside'
expect_fail "smoke-test: a scoped run fails on a CRD of its own groups left after it" "still there after its cleanup: customresourcedefinition.apiextensions.k8s.io/widgets.example.com" \
  scoped_smoke "$FN/sc-own.log" SMOKE_SCOPE=scoped STUB_AFTER='customresourcedefinition.apiextensions.k8s.io/widgets.example.com'
expect_fail "smoke-test: an unknown SMOKE_SCOPE is refused" "SMOKE_SCOPE must be" fixed_smoke "$FN/sc-bad.log" SMOKE_SCOPE=parallel
sweep_projects() {
  : >"$FN/sweep-p.log"
  env PATH="$FN/bin:$PATH" KLOG="$FN/sweep-p.log" STUB_PROJECTS=1 STUB_NAMESPACES='namespace/smoke-x-1' scripts/smoke-sweep.sh >/dev/null 2>&1 || return 1
  grep -q '^delete projects.project.openshift.io/smoke-x-1' "$FN/sweep-p.log"
}
expect_pass "smoke-sweep: on OpenShift a namespace is swept as a project" sweep_projects
# 2026-12-07: with cluster-admin the sweep lists ComponentStatus too, kubectl
# warns on stderr, and the warning's words were read as objects to delete:
# every image's OpenShift run failed at the sweep (retest run 47837629991).
sweep_ignores_warnings() {
  : >"$FN/sweep-warn.log"
  env PATH="$FN/bin:$PATH" KLOG="$FN/sweep-warn.log" STUB_SWEEP_WARN=1 \
    STUB_SWEEP='clusterrole.rbac.authorization.k8s.io/smoke-old' scripts/smoke-sweep.sh >/dev/null 2>&1 || return 1
  grep -q '^delete clusterrole.rbac.authorization.k8s.io/smoke-old' "$FN/sweep-warn.log" &&
    ! grep -qE '^delete (Warning|v1|ComponentStatus|is|deprecated)' "$FN/sweep-warn.log"
}
expect_pass "smoke-sweep: a kubectl warning on stderr is not read as objects to delete" sweep_ignores_warnings
# 2026-12-20: with nothing to sweep, the ERR trap of Q.1 gate 3 printed
# "smoke-sweep.sh: failed at line 66: sort -u" in every OpenShift run: an
# empty list read as a failure. Nothing to sweep is not a failure.
sweep_nothing_quiet() {
  local out
  out=$(env PATH="$FN/bin:$PATH" KLOG="$FN/sweep-none.log" scripts/smoke-sweep.sh 2>&1) || return 1
  ! grep -q 'failed at line' <<<"$out" && grep -q '0 object(s) left by earlier runs removed' <<<"$out"
}
expect_pass "smoke-sweep: nothing to sweep prints no failure" sweep_nothing_quiet
# 2026-12-10: a CRD and two namespaces held by a finalizer whose controller was
# gone were printed as "swept" by every run for a day (retest run 48482747226,
# janitor run 48706173524) and never went. The sweep waits for its deletes
# (SMOKE_SWEEP_TIMEOUT) and says what is still there, with its finalizers.
HELM_CRD=customresourcedefinition.apiextensions.k8s.io/providerconfigs.helm.m.crossplane.io
STUCK_CRD='{"apiVersion":"apiextensions.k8s.io/v1","kind":"CustomResourceDefinition","metadata":{"name":"providerconfigs.helm.m.crossplane.io","deletionTimestamp":"2026-12-10T17:26:00Z","finalizers":["customresourcecleanup.apiextensions.k8s.io"]},"status":{"conditions":[{"type":"Terminating","status":"True","message":"could not confirm zero CustomResources remaining: timed out waiting for the condition"}]}}'
STUCK_NS='{"apiVersion":"v1","kind":"Namespace","metadata":{"name":"smoke-provider-helm-1","deletionTimestamp":"2026-12-10T17:26:00Z"},"spec":{"finalizers":["kubernetes"]},"status":{"conditions":[{"type":"NamespaceFinalizersRemaining","status":"True","message":"Some content in the namespace has finalizers remaining: in-use.crossplane.io in 1 resource instances"},{"type":"NamespaceDeletionDiscoveryFailure","status":"False","message":"All resources successfully discovered"}]}}'
sweep_stuck() {
  local out
  : >"$FN/sweep-stuck.log"
  out=$(env PATH="$FN/bin:$PATH" KLOG="$FN/sweep-stuck.log" SMOKE_SWEEP_TIMEOUT=0 \
    STUB_SWEEP="$(printf '%s\nclusterrole.rbac.authorization.k8s.io/smoke-old' "$HELM_CRD")" STUB_NAMESPACES='namespace/smoke-provider-helm-1' \
    STUB_STUCK="{\"apiVersion\":\"v1\",\"kind\":\"List\",\"items\":[$STUCK_CRD,$STUCK_NS]}" scripts/smoke-sweep.sh 2>&1) || {
    printf '%s\n' "$out"
    return 1
  }
  printf '%s\n' "$out" # shown only if the case fails
  grep -qF "still terminating - $HELM_CRD (finalizers: customresourcecleanup.apiextensions.k8s.io; could not confirm zero CustomResources remaining" <<<"$out" &&
    grep -qF 'still terminating - namespace/smoke-provider-helm-1 (finalizers: kubernetes; Some content in the namespace has finalizers remaining: in-use.crossplane.io in 1 resource instances)' <<<"$out" &&
    grep -qxF 'swept - clusterrole.rbac.authorization.k8s.io/smoke-old' <<<"$out" &&
    ! grep -qE '^swept - .*(providerconfigs|smoke-provider-helm)' <<<"$out" &&
    grep -qxF 'smoke-sweep: 1 object(s) left by earlier runs removed, 2 still terminating (a finalizer holds each: a person must clear them)' <<<"$out"
}
expect_pass "smoke-sweep: an object still there after its delete is 'still terminating', with its finalizers, not 'swept'" sweep_stuck
sweep_kind_gone() { # a labelled custom resource whose CRD the same sweep removed
  local out
  out=$(env PATH="$FN/bin:$PATH" KLOG="$FN/sweep-kind.log" SMOKE_SWEEP_TIMEOUT=0 STUB_KIND_GONE=provider.pkg.crossplane.io \
    STUB_SWEEP='provider.pkg.crossplane.io/provider-helm' scripts/smoke-sweep.sh 2>&1) || return 1
  grep -qxF 'swept - provider.pkg.crossplane.io/provider-helm' <<<"$out"
}
expect_pass "smoke-sweep: an object whose kind went with its CRD is gone, not an error" sweep_kind_gone
# 2026-12-31: four CRDs and two namespaces of ours stayed terminating for
# days behind custom resources whose controller had gone with its test; the
# sweep said "a person must clear them" and the CRD guard failed every image
# of those groups (janitor run 53081953678, re-test 53047215371). ADR-007 rev 8
# rule 4: the sweep clears the finalizers of ours, where no pod is left.
LOCKS_CRD='{"metadata":{"name":"locks.pkg.crossplane.io","labels":{"stakater.com/smoke-run":"smoke-crossplane-1"},"deletionTimestamp":"2026-12-31T01:00:00Z","finalizers":["customresourcecleanup.apiextensions.k8s.io"]},"spec":{"scope":"Cluster"},"status":{"conditions":[{"type":"Terminating","status":"True","message":"CustomResource deletion is in progress"}]}}'
GD_CRD='{"metadata":{"name":"grafanadashboards.grafana.integreatly.org"},"spec":{"scope":"Namespaced"}}'
WIDGET_CRD='{"metadata":{"name":"widgets.example.com"},"spec":{"scope":"Cluster"}}'
GD_NS='{"metadata":{"name":"smoke-grafana-operator-1","deletionTimestamp":"2026-12-31T01:00:00Z"},"spec":{"finalizers":["kubernetes"]},"status":{"conditions":[{"type":"NamespaceContentRemaining","status":"True","message":"Some resources are remaining: grafanadashboards.grafana.integreatly.org has 2 resource instances, widgets.example.com has 1 resource instances, pods. has 1 resource instances"}]}}'
SWEEP_CRS='{"locks.pkg.crossplane.io":{"items":[{"metadata":{"name":"lock","finalizers":["lock.pkg.crossplane.io"]}},{"metadata":{"name":"unheld"}}]},
 "grafanadashboards.grafana.integreatly.org":{"items":[{"metadata":{"name":"dash","namespace":"smoke-grafana-operator-1","finalizers":["operator.grafana.com/finalizer"]}},
   {"metadata":{"name":"theirs","namespace":"smoke-grafana-operator-1","labels":{"stakater.com/test-owner":"other-repo"},"finalizers":["operator.grafana.com/finalizer"]}},
   {"metadata":{"name":"team","namespace":"team-a","finalizers":["operator.grafana.com/finalizer"]}}]},
 "widgets.example.com":{"items":[{"metadata":{"name":"w","finalizers":["example.com/f"]}}]}}'
sweep_clears() { # <log> [VAR=value...]: the sweep over the stuck objects above
  local log=$1
  shift
  : >"$log"
  env PATH="$FN/bin:$PATH" KLOG="$log" SMOKE_SWEEP_TIMEOUT=0 \
    STUB_SWEEP='customresourcedefinition.apiextensions.k8s.io/locks.pkg.crossplane.io' STUB_NAMESPACES='namespace/smoke-grafana-operator-1' \
    STUB_STUCK="{\"items\":[$LOCKS_CRD,$GD_CRD,$WIDGET_CRD,$GD_NS]}" STUB_CRS="$SWEEP_CRS" "$@" scripts/smoke-sweep.sh 2>&1
}
sweep_clears_ours() {
  local out log="$FN/sweep-clear.log"
  out=$(sweep_clears "$log") || {
    printf '%s\n' "$out"
    return 1
  }
  printf '%s\n' "$out" # shown only if the case fails
  grep -qxF 'patch locks.pkg.crossplane.io/lock --type=merge -p {"metadata":{"finalizers":null}}' "$log" &&
    grep -qxF -- '-n smoke-grafana-operator-1 patch grafanadashboards.grafana.integreatly.org/dash --type=merge -p {"metadata":{"finalizers":null}}' "$log" &&
    [ "$(grep -c ' patch \|^patch ' "$log")" = 2 ] &&
    grep -qxF 'cleared - locks.pkg.crossplane.io/lock (finalizers: lock.pkg.crossplane.io): cluster-scoped, of a CRD run smoke-crossplane-1 made, no pod left in smoke-crossplane-1 to release it' <<<"$out" &&
    grep -qxF 'cleared - grafanadashboards.grafana.integreatly.org/dash in smoke-grafana-operator-1 (finalizers: operator.grafana.com/finalizer): in smoke-grafana-operator-1, a project of ours, no pod left in smoke-grafana-operator-1 to release it' <<<"$out" &&
    grep -qF 'kept  - grafanadashboards.grafana.integreatly.org/theirs in smoke-grafana-operator-1 (finalizers: operator.grafana.com/finalizer): its test owner is other-repo' <<<"$out" &&
    grep -qF ', 2 custom resource(s) whose controller was gone cleared of their finalizers, ' <<<"$out"
}
expect_pass "smoke-sweep: a stuck CRD or smoke- namespace of ours is freed: the finalizers of our custom resources with no pod left are cleared, said, and none other (rule 4)" sweep_clears_ours
sweep_never_builtin() {
  sweep_clears "$FN/sweep-bi.log" >/dev/null || return 1
  ! grep -qE 'patch (namespace|customresourcedefinition|pods)' "$FN/sweep-bi.log"
}
expect_pass "smoke-sweep: never a patch of a namespace, a CRD or a built-in kind" sweep_never_builtin
sweep_pod_left() {
  local out
  out=$(sweep_clears "$FN/sweep-pod.log" STUB_PODS='{"items":[{"metadata":{"name":"ctl"},"status":{"phase":"Running"}}]}') || return 1
  ! grep -q 'patch' "$FN/sweep-pod.log" && grep -qF 'pod(s) still running in smoke-grafana-operator-1 could release it' <<<"$out"
}
expect_pass "smoke-sweep: with a pod still running that could release it, nothing is cleared" sweep_pod_left
# Kyverno registers webhook configurations at run time that carry no run
# label; two stayed and failed the next Kyverno images (re-test 53047215371).
SMOKE_WEBHOOKS='{"items":[{"kind":"ValidatingWebhookConfiguration","metadata":{"name":"kyverno-ttl-validating-webhook-cfg"},"webhooks":[{"clientConfig":{"service":{"namespace":"smoke-kyvernopre-1","name":"kyverno-cleanup-controller"}}}]},
 {"kind":"MutatingWebhookConfiguration","metadata":{"name":"theirs"},"webhooks":[{"clientConfig":{"service":{"namespace":"cert-manager","name":"cert-manager-webhook"}}}]},
 {"kind":"ValidatingWebhookConfiguration","metadata":{"name":"by-url"},"webhooks":[{"clientConfig":{"url":"https://example.com"}}]}]}'
sweep_webhooks() {
  : >"$FN/sweep-wh.log"
  env PATH="$FN/bin:$PATH" KLOG="$FN/sweep-wh.log" SMOKE_SWEEP_TIMEOUT=0 STUB_WEBHOOKS="$SMOKE_WEBHOOKS" scripts/smoke-sweep.sh >/dev/null 2>&1 || return 1
  grep -qxF 'delete validatingwebhookconfiguration.admissionregistration.k8s.io/kyverno-ttl-validating-webhook-cfg --wait=false --ignore-not-found' "$FN/sweep-wh.log" &&
    ! grep -qE 'delete .*(theirs|by-url)' "$FN/sweep-wh.log"
}
expect_pass "smoke-sweep: a webhook configuration whose service is in a smoke- namespace is swept, and no other" sweep_webhooks
# A job that joined a live shared session never sweeps: the smoke- projects
# and run labels then include the other members' running tests.
sweep_member_skips() {
  local out
  : >"$FN/sweep-member.log"
  out=$(env PATH="$FN/bin:$PATH" KLOG="$FN/sweep-member.log" CLUSTER_LOCK_MODE=member \
    STUB_SWEEP='clusterrole.rbac.authorization.k8s.io/smoke-old' STUB_NAMESPACES='namespace/smoke-other-1' scripts/smoke-sweep.sh 2>&1) || return 1
  ! grep -q '^delete ' "$FN/sweep-member.log" && grep -q 'skipped: this job joined a live shared session' <<<"$out"
}
expect_pass "smoke-sweep: a job that joined a live shared session deletes nothing" sweep_member_skips
sweep_first_sweeps() {
  : >"$FN/sweep-first.log"
  env PATH="$FN/bin:$PATH" KLOG="$FN/sweep-first.log" CLUSTER_LOCK_MODE=first STUB_NAMESPACES='namespace/smoke-old-1' scripts/smoke-sweep.sh >/dev/null 2>&1 || return 1
  grep -q '^delete namespace/smoke-old-1' "$FN/sweep-first.log"
}
expect_pass "smoke-sweep: the job that starts a session sweeps" sweep_first_sweeps
ky_cleanup_webhooks() {
  local log="$FN/ky-wh.log"
  : >"$log"
  env PATH="$FN/bin:$PATH" KLOG="$log" TEST_NAMESPACE=smoke-kyvernopre-1 TEST_RUN_ID=smoke-kyvernopre-1 STUB_WEBHOOKS="$SMOKE_WEBHOOKS" \
    images/kyverno/smoke/cleanup.sh >/dev/null 2>&1
  grep -qxF 'delete validatingwebhookconfiguration.admissionregistration.k8s.io/kyverno-ttl-validating-webhook-cfg --ignore-not-found --wait=false' "$log" &&
    ! grep -qE 'delete .*(theirs|by-url)' "$log"
}
expect_pass "kyverno cleanup: the webhook configurations Kyverno registered for this namespace go, with or without a run label, and no other" ky_cleanup_webhooks
expect_fail "smoke-sweep: an identity that can list no cluster-scoped kind fails" "can list no" \
  env PATH="$FN/bin:$PATH" KLOG="$FN/sweep-n.log" STUB_CANLIST='Resources   Non-Resource URLs   Resource Names   Verbs\npods   []   []   [list]' scripts/smoke-sweep.sh
# The allow-list: every line says why.
allowed_reasons() { # <file>
  ! sed -e '/^#/d' -e '/^[[:space:]]*$/d' "$1" | grep -vE '^[^[:space:]#]+[[:space:]]+# [^[:space:]].{9,}'
}
expect_pass "leftovers-allowed: every entry has a reason" allowed_reasons scripts/leftovers-allowed.txt
printf '^clusterrole\\.rbac\\.authorization\\.k8s\\.io/\n' >"$TMP/allowed-bad.txt"
expect_fail "leftovers-allowed: an entry without a reason is rejected" "clusterrole" allowed_reasons "$TMP/allowed-bad.txt"
cani_is() { # <rules> <expected kinds>: the kinds a rule list lets this identity list
  local got
  got=$(env PATH="$FN/bin:$PATH" KLOG="$FN/cani.log" STUB_CANLIST="$1" bash -c '. scripts/lib.sh; cluster_listable_kinds' | paste -sd' ' -)
  [ "$got" = "$2" ] || {
    echo "got '$got'"
    return 1
  }
}
expect_pass "cluster_listable_kinds: a wildcard rule lists every kind, but not projectrequests (its list is a Status), nor the kinds that only mirror others (authorization.openshift.io, projects), nor node metrics (a reading, not an object)" \
  cani_is 'R N RN V\n*.*   []   []   [*]' 'namespaces clusterroles.rbac.authorization.k8s.io nodes'
expect_pass "cluster_listable_kinds: exact and group rules, but not a rule limited to named objects or without list" \
  cani_is 'R N RN V\nnamespaces   []   []   [get list]\n*.rbac.authorization.k8s.io   []   []   [list]\nnodes   []   [n1]   [list]\nnodes   []   []   [get]' \
  'namespaces clusterroles.rbac.authorization.k8s.io'
# crossplane_claim / crossplane_remove (lib.sh): a Crossplane test removes
# Crossplane's cluster-scoped objects only if its own Crossplane made them.
XP="$TMP/xp" && mkdir -p "$XP/bin"
cat >"$XP/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "kubectl $*" >>"$XLOG"
case "$*" in
  "get crd providers.pkg.crossplane.io"*) [ "${XP_FORBIDDEN:-}" ] && { echo forbidden; exit 1; }; [ "${XP_CRD:-}" ] && echo customresourcedefinition.apiextensions.k8s.io/providers.pkg.crossplane.io ;;
  *"get configmap"*) [ "${XP_OWNED:-}" ] || exit 1 ;;
  "get crd -o json") [ "${XP_PKG_CRD:-}" ] && printf '%s' '{"items":[{"metadata":{"name":"providerconfigs.helm.m.crossplane.io","ownerReferences":[{"kind":"ProviderRevision","name":"provider-helm-abc"}]}},{"metadata":{"name":"providers.pkg.crossplane.io"}}]}' ;;
  "get providerconfigs.helm.m.crossplane.io -A -o json") printf '%s' '{"items":[{"apiVersion":"helm.m.crossplane.io/v1beta1","kind":"ProviderConfig","metadata":{"name":"in-cluster","namespace":"smoke-1","finalizers":["in-use.crossplane.io"]}}]}' ;;
  "get crd -o name") printf 'customresourcedefinition.apiextensions.k8s.io/providers.pkg.crossplane.io\ncustomresourcedefinition.apiextensions.k8s.io/other.example.com\n' ;;
  "get validatingwebhookconfigurations"*) printf 'validatingwebhookconfiguration.admissionregistration.k8s.io/crossplane-no-usages\nvalidatingwebhookconfiguration.admissionregistration.k8s.io/other\n' ;;
esac
exit 0
STUB
cat >"$XP/bin/helm" <<'STUB'
#!/usr/bin/env bash
echo "helm $*" >>"$XLOG"
STUB
chmod +x "$XP/bin/kubectl" "$XP/bin/helm"
xp() { : >"$XP/log"; env PATH="$XP/bin:$PATH" XLOG="$XP/log" "$@" bash -c '. scripts/lib.sh; crossplane_claim ns && crossplane_remove ns rel 1'; }
xp_removes_own() {
  xp XP_OWNED=1 >/dev/null 2>&1 || return 1
  grep -q 'create configmap crossplane-smoke-owner' "$XP/log" &&
    grep -q 'delete .*providers.pkg.crossplane.io.* --all' "$XP/log" &&
    grep -q 'delete .*customresourcedefinition.*/providers.pkg.crossplane.io' "$XP/log" &&
    grep -q 'delete .*/crossplane-no-usages' "$XP/log" &&
    ! grep -q 'other' "$XP/log"
}
expect_pass "crossplane_remove: removes the packages, then its own CRDs and webhook configuration, nothing else" xp_removes_own
# 2026-12-10 (retest run 48482747226, provider-helm and provider-keycloak): a
# provider's functional test leaves a ProviderConfig, which carries the
# provider's finalizer; by cleanup the provider no longer runs (the mutation
# check replaced it), so the ProviderConfig, its CRD and the namespace stayed
# "Terminating" for good. The packages' custom resources go first, and a
# finalizer nobody is left to release is removed.
xp_custom_resources_first() {
  xp XP_OWNED=1 XP_PKG_CRD=1 >/dev/null 2>&1 || return 1
  local del patch pkgs
  del=$(grep -n 'kubectl delete providerconfigs.helm.m.crossplane.io --all -A' "$XP/log" | cut -d: -f1)
  patch=$(grep -n 'kubectl patch providerconfig.helm.m.crossplane.io/in-cluster -n smoke-1 --type=merge -p {"metadata":{"finalizers":null}}' "$XP/log" | cut -d: -f1)
  pkgs=$(grep -n 'kubectl delete .*providers.pkg.crossplane.io.* --all' "$XP/log" | cut -d: -f1)
  [ -n "$del" ] && [ -n "$patch" ] && [ -n "$pkgs" ] && [ "$del" -lt "$patch" ] && [ "$patch" -lt "$pkgs" ] || {
    cat "$XP/log"
    return 1
  }
}
expect_pass "crossplane_remove: the packages' custom resources are deleted first, and a finalizer nobody is left to release is removed, before the packages go" xp_custom_resources_first
xp_revisions_before_uninstall() {
  xp XP_OWNED=1 >/dev/null 2>&1 || return 1
  local pkgs revs helm
  pkgs=$(grep -n 'kubectl delete .*providers.pkg.crossplane.io.* --all' "$XP/log" | head -n 1 | cut -d: -f1)
  revs=$(grep -n 'kubectl delete providerrevisions.pkg.crossplane.io,functionrevisions.pkg.crossplane.io,configurationrevisions.pkg.crossplane.io --all' "$XP/log" | cut -d: -f1)
  helm=$(grep -n '^helm uninstall' "$XP/log" | cut -d: -f1)
  cat "$XP/log" # shown only if the case fails
  [ -n "$pkgs" ] && [ -n "$revs" ] && [ -n "$helm" ] && [ "$pkgs" -lt "$revs" ] && [ "$revs" -lt "$helm" ]
}
expect_pass "crossplane_remove: the packages' revisions are deleted, and waited for, before Crossplane is uninstalled" xp_revisions_before_uninstall
xp_no_package_crds() { xp XP_OWNED=1 >/dev/null 2>&1 && ! grep -q 'patch' "$XP/log"; }
expect_pass "crossplane_remove: with no package CRDs, nothing is patched" xp_no_package_crds
xp_not_owned() { xp >/dev/null 2>&1; ! grep -q 'delete' "$XP/log" && grep -q 'helm uninstall rel' "$XP/log"; }
expect_pass "crossplane_remove: without the claim, only its release is uninstalled" xp_not_owned
expect_fail "crossplane_claim: refuses a cluster that already has Crossplane" "already installed" xp XP_CRD=1
expect_fail "crossplane_claim: a cluster it cannot ask fails" "could not ask" xp XP_FORBIDDEN=1
# xpkg-smoke-cleanup.sh (story X.2): while Crossplane still runs, the package
# under test goes, then the dependencies the test installed and their runtime
# configs, then the ImageConfig; only if this run's Crossplane is installed.
xc() { : >"$XP/log"; env PATH="$XP/bin:$PATH" XLOG="$XP/log" TEST_NAMESPACE=ns TEST_NAME=provider-aws-s3 TEST_PACKAGE_TYPE=provider TEST_TIMEOUT=1 "$@" scripts/xpkg-smoke-cleanup.sh; }
xc_line() { grep -n -- "$1" "$XP/log" | head -n 1 | cut -d: -f1; }
xc_dependencies() {
  xc XP_OWNED=1 >/dev/null 2>&1 || return 1
  local pkg deps drcs mirror helm
  pkg=$(xc_line '^kubectl delete provider.pkg.crossplane.io provider-aws-s3 ')
  deps=$(xc_line '^kubectl delete providers.pkg.crossplane.io,functions.pkg.crossplane.io -l stakater.com/xpkg-smoke=dependency ')
  drcs=$(xc_line '^kubectl delete deploymentruntimeconfigs.pkg.crossplane.io -l stakater.com/xpkg-smoke=dependency ')
  mirror=$(xc_line '^kubectl delete imageconfigs.pkg.crossplane.io xpkg-smoke-mirror ')
  helm=$(xc_line '^helm uninstall')
  cat "$XP/log" # shown only if the case fails
  [ -n "$pkg" ] && [ -n "$deps" ] && [ -n "$drcs" ] && [ -n "$mirror" ] && [ -n "$helm" ] &&
    [ "$pkg" -lt "$deps" ] && [ "$deps" -lt "$drcs" ] && [ "$drcs" -lt "$mirror" ] && [ "$mirror" -lt "$helm" ]
}
expect_pass "xpkg-smoke-cleanup: the package, then its dependencies and their runtime configs, then the ImageConfig, before Crossplane goes" xc_dependencies
xc_not_owned() { xc >/dev/null 2>&1; ! grep -qE 'xpkg-smoke-mirror|stakater.com/xpkg-smoke=dependency|provider-aws-s3' "$XP/log"; }
expect_pass "xpkg-smoke-cleanup: without the claim, no dependency or ImageConfig is deleted" xc_not_owned
labels_new_objects() {
  # The run itself fails (the new object stays in this stub); the label is
  # what is checked here.
  fixed_smoke "$FN/mark.log" STUB_CANI=yes STUB_BEFORE='clusterrole.rbac.authorization.k8s.io/old' \
    STUB_AFTER="$(printf 'clusterrole.rbac.authorization.k8s.io/old\nclusterrole.rbac.authorization.k8s.io/new')" >/dev/null 2>&1 || true
  grep -qE '^label clusterrole.rbac.authorization.k8s.io/new stakater.com/smoke-run=smoke-image-good-[0-9]+ stakater.com/test-owner=hardened-images ' "$FN/mark.log" &&
    ! grep -q '^label clusterrole.rbac.authorization.k8s.io/old' "$FN/mark.log"
}
expect_pass "smoke-test: cluster-scoped objects that appeared during the run get the run's label and the owner label (P.2i); older ones do not" labels_new_objects
# The runner's own RBAC is never the run's (2026-12-04: the owner applied it
# while a run was in progress, that run labelled it, and the next run's sweep
# deleted the runner's ClusterRole). Found from who the runner is: the
# ClusterRoleBindings whose subjects include it, and the ClusterRoles they
# reference.
RUNNER_SA=system:serviceaccount:stakater-actions-runner-controller:hardened-images-runner
RUNNER_CRBS='{"items":[{"metadata":{"name":"hardened-images-runner"},"roleRef":{"kind":"ClusterRole","name":"hardened-images-runner"},"subjects":[{"kind":"ServiceAccount","name":"hardened-images-runner","namespace":"stakater-actions-runner-controller"}]},{"metadata":{"name":"someone-else"},"roleRef":{"kind":"ClusterRole","name":"smoke-x"},"subjects":[{"kind":"ServiceAccount","name":"x","namespace":"smoke-1"}]}]}'
RUNNER_OBJS="$(printf 'clusterrole.rbac.authorization.k8s.io/hardened-images-runner\nclusterrolebinding.rbac.authorization.k8s.io/hardened-images-runner')"
runner_rbac_mid_run() {
  local out
  out=$(fixed_smoke "$FN/runner-mid.log" STUB_CANI=yes STUB_WHOAMI="$RUNNER_SA" STUB_CRBS="$RUNNER_CRBS" \
    STUB_AFTER="$RUNNER_OBJS" 2>&1) || {
    printf '%s\n' "$out"
    return 1
  }
  ! grep -q '^label .*hardened-images-runner' "$FN/runner-mid.log"
}
expect_pass "smoke-test: the runner's ClusterRole and binding appearing mid-run are neither labelled nor a leftover" runner_rbac_mid_run
expect_fail "smoke-test: next to the runner's own RBAC, a real leftover ClusterRole still fails the run, by name" \
  "still there after its cleanup: clusterrole.rbac.authorization.k8s.io/smoke-x\. " \
  fixed_smoke "$FN/runner-left.log" STUB_CANI=yes STUB_WHOAMI="$RUNNER_SA" STUB_CRBS="$RUNNER_CRBS" \
  STUB_AFTER="$(printf '%s\nclusterrole.rbac.authorization.k8s.io/smoke-x' "$RUNNER_OBJS")"
expect_fail "smoke-test: if it cannot tell who the runner is, the run fails (it could not protect the runner's RBAC)" "who this identity is" \
  fixed_smoke "$FN/runner-who.log" STUB_CANI=yes STUB_WHOAMI_FAIL=1
sweep_spares_runner() {
  : >"$FN/sweep-r.log"
  env PATH="$FN/bin:$PATH" KLOG="$FN/sweep-r.log" STUB_WHOAMI="$RUNNER_SA" STUB_CRBS="$RUNNER_CRBS" \
    STUB_SWEEP="$(printf '%s\nclusterrole.rbac.authorization.k8s.io/smoke-old' "$RUNNER_OBJS")" \
    scripts/smoke-sweep.sh >/dev/null 2>&1 || return 1
  grep -q '^delete clusterrole.rbac.authorization.k8s.io/smoke-old' "$FN/sweep-r.log" &&
    ! grep -q '^delete .*hardened-images-runner' "$FN/sweep-r.log"
}
expect_pass "smoke-sweep: the runner's own ClusterRole and binding are kept, even with a run label; a leftover is swept" sweep_spares_runner
expect_fail "smoke-sweep: if it cannot tell who the runner is, it fails" "who this identity is" \
  env PATH="$FN/bin:$PATH" KLOG="$FN/sweep-w.log" STUB_WHOAMI_FAIL=1 STUB_SWEEP='clusterrole.rbac.authorization.k8s.io/smoke-old' scripts/smoke-sweep.sh
sweep_w_deleted_nothing() { ! grep -q '^delete ' "$FN/sweep-w.log"; }
expect_pass "smoke-sweep: ... and deletes nothing" sweep_w_deleted_nothing

# ADR-007 rev 6: the runner is cluster-admin on the dedicated test cluster, so
# three rules keep a test to its own objects (SA-10054).
# Rule 1: never touch a cluster-scoped object the run did not create. The
# before/after listing also fails a run that changed or deleted an object
# that was there before it; resourceVersion and status are not changes.
expect_fail "rule 1: an object that was there before the run and was changed by it fails the run, by name" \
  "changed or deleted.*changed: clusterrole.rbac.authorization.k8s.io/admin" \
  fixed_smoke "$FN/r1-changed.log" STUB_CANI=yes STUB_BEFORE='clusterrole.rbac.authorization.k8s.io/admin a=1' \
  STUB_AFTER='clusterrole.rbac.authorization.k8s.io/admin a=2'
expect_fail "rule 1: an object that was there before the run and is gone after it fails the run, by name" \
  "deleted: customresourcedefinition.apiextensions.k8s.io/things.example.com" \
  fixed_smoke "$FN/r1-deleted.log" STUB_CANI=yes STUB_BEFORE='customresourcedefinition.apiextensions.k8s.io/things.example.com'
expect_pass "rule 1: an object only re-read (new resourceVersion, new status) is not a change" \
  leftover_says "$FN/r1-same.log" '^ok   - every cluster-scoped object this run created is gone, and none it found was changed or deleted' \
  STUB_CANI=yes STUB_BEFORE='clusterrole.rbac.authorization.k8s.io/admin a=1' STUB_AFTER='clusterrole.rbac.authorization.k8s.io/admin a=1'
expect_pass "rule 1: on a throwaway cluster (report) a changed object is reported, not failed" \
  leftover_says "$FN/r1-report.log" '^note - .*changed: clusterrole.rbac.authorization.k8s.io/admin' STUB_CANI=yes SMOKE_LEFTOVERS=report \
  STUB_BEFORE='clusterrole.rbac.authorization.k8s.io/admin a=1' STUB_AFTER='clusterrole.rbac.authorization.k8s.io/admin a=2'
# An extra manifest (smoke/*.yaml) is applied, and deleted after the run, by
# name: one that names a cluster-scoped object the cluster already has is
# refused before anything is applied.
mkdir -p "$FN/image-extras-cr/smoke"
cp "$FN/image-good/image.yaml" "$FN/image-good/Containerfile" "$FN/image-extras-cr/"
printf 'apiVersion: rbac.authorization.k8s.io/v1\nkind: ClusterRole\nmetadata:\n  name: smoke-x\nrules: []\n' >"$FN/image-extras-cr/smoke/rbac.yaml"
extras_exist() {
  local out
  : >"$FN/r1-extras.log"
  rm -f "$FN/r1-extras.log.listed"
  out=$(env PATH="$FN/bin:$PATH" KLOG="$FN/r1-extras.log" SMOKE_LEFTOVER_TIMEOUT=0 STUB_CANI=yes \
    STUB_BEFORE='clusterrole.rbac.authorization.k8s.io/smoke-x' STUB_AFTER='clusterrole.rbac.authorization.k8s.io/smoke-x' \
    scripts/smoke-test.sh registry.example/img@sha256:abc "$FN/image-extras-cr" 2>&1) && return 1
  grep -q 'already has clusterrole.rbac.authorization.k8s.io/smoke-x' <<<"$out" || {
    printf '%s\n' "$out"
    return 1
  }
  ! grep -qE 'apply -f /|delete -f /' "$FN/r1-extras.log"
}
expect_pass "rule 1: an extra manifest naming a cluster-scoped object the cluster already has is refused, and nothing is applied or deleted" extras_exist
expect_pass "rule 1: ... an extra manifest whose objects are new is applied as before" \
  env PATH="$FN/bin:$PATH" KLOG="$FN/r1-extras-new.log" SMOKE_LEFTOVER_TIMEOUT=0 STUB_CANI=yes \
  scripts/smoke-test.sh registry.example/img@sha256:abc "$FN/image-extras-cr"
# A cleanup deletes only cluster-scoped objects this run created, by name:
# delete_run_objects (lib.sh) reads them from the run's label, which
# smoke-test.sh puts on what appeared during the run (TEST_RUN_ID).
run_objects_deleted() {
  : >"$FN/dro.log"
  env PATH="$FN/bin:$PATH" KLOG="$FN/dro.log" TEST_RUN_ID=smoke-a-1 \
    STUB_RUN_OBJS="$(printf 'customresourcedefinition.apiextensions.k8s.io/certificates.cert-manager.io\nclusterrole.rbac.authorization.k8s.io/other\n')" \
    bash -c '. scripts/lib.sh; delete_run_objects customresourcedefinitions,clusterroles "\.cert-manager\.io$"' || return 1
  grep -q -- 'get customresourcedefinitions,clusterroles -l stakater.com/smoke-run=smoke-a-1 -o name' "$FN/dro.log" &&
    grep -q '^delete customresourcedefinition.apiextensions.k8s.io/certificates.cert-manager.io' "$FN/dro.log" &&
    ! grep -q '^delete clusterrole' "$FN/dro.log"
}
expect_pass "rule 1: delete_run_objects deletes what this run created and matches, by name, nothing else" run_objects_deleted
expect_fail "rule 1: delete_run_objects without the run's ID refuses" "TEST_RUN_ID" \
  env PATH="$FN/bin:$PATH" KLOG="$FN/dro-noid.log" bash -c '. scripts/lib.sh; delete_run_objects clusterroles'
# Every image's cleanup, after a run that created nothing cluster-scoped,
# deletes nothing outside its namespace but what is named after it.
cleanups_only_own() {
  local c ns=smoke-t-1 bad=0
  for c in images/*/smoke/cleanup.sh scripts/xpkg-smoke-cleanup.sh; do
    : >"$FN/co.log"
    env PATH="$FN/bin:$PATH" KLOG="$FN/co.log" TEST_NAMESPACE=$ns TEST_RUN_ID=$ns TEST_SOURCE="$FN/no-source" "$c" >/dev/null 2>&1
    if grep -E '(^| )delete ' "$FN/co.log" | grep -v -- "$ns"; then
      echo "$c deletes what this run did not create"
      bad=1
    fi
  done
  return $bad
}
expect_pass "rule 1: no image's cleanup deletes a cluster-scoped object this run did not create" cleanups_only_own
# Kyverno's cleanup (SA-11086): its controllers register their webhook
# configurations again as soon as they are deleted, so on OpenShift two
# stayed after the run and failed the next four Kyverno images (re-test
# 52603624170). The namespace's Kyverno workloads are stopped, and gone,
# before any webhook configuration is deleted.
ky_cleanup_order() {
  local log="$FN/ky.log" first_wh stop gone
  : >"$log"
  env PATH="$FN/bin:$PATH" KLOG="$log" TEST_NAMESPACE=smoke-ky-1 TEST_RUN_ID=smoke-ky-1 \
    images/kyverno/smoke/cleanup.sh >/dev/null 2>&1
  stop=$(grep -n -- '-n smoke-ky-1 delete deployments -l app.kubernetes.io/part-of=kyverno' "$log" | head -1 | cut -d: -f1)
  gone=$(grep -n -- '-n smoke-ky-1 wait --for=delete pod -l app.kubernetes.io/part-of=kyverno' "$log" | head -1 | cut -d: -f1)
  first_wh=$(grep -n 'get validatingwebhookconfigurations,mutatingwebhookconfigurations' "$log" | head -1 | cut -d: -f1)
  if [ -z "$stop" ] || [ -z "$gone" ] || [ -z "$first_wh" ] || [ "$stop" -gt "$gone" ] || [ "$gone" -gt "$first_wh" ]; then
    cat "$log"
    return 1
  fi
}
expect_pass "kyverno cleanup: Kyverno's workloads are stopped and gone before its webhook configurations are deleted (SA-11086)" ky_cleanup_order
# CloudNativePG as another image's fixture (SA-10879): on a saturated runner
# its startup probe (upstream's 6 x 5 s) was refused once, the kubelet
# restarted it, and the fixture's no-restart check failed the image under
# test. As a fixture (CNPG_AS_FIXTURE=1, set by plugin-barman-cloud's deploy)
# it gets 24 x 5 s to start; its own image's test keeps upstream's probe, and
# the no-restart check is the same for both. A stub kubectl hands the deploy
# upstream's Deployment and keeps what it applies.
CNF="$TMP/cnpg-fixture"
mkdir -p "$CNF/bin" "$CNF/src/pkg/versions" "$CNF/src/releases"
printf '\tVersion = "1.0.0"\n' >"$CNF/src/pkg/versions/versions.go"
printf 'kind: Deployment\n' >"$CNF/src/releases/cnpg-1.0.0.yaml"
cat >"$CNF/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  'create --dry-run=client -o json -f '*)
    printf '{"apiVersion":"apps/v1","kind":"Deployment","metadata":{"name":"cnpg-controller-manager","namespace":"cnpg-system"},"spec":{"template":{"metadata":{"labels":{}},"spec":{"containers":[{"name":"manager","image":"x","env":[{"name":"OPERATOR_IMAGE_NAME","value":"x"}],"startupProbe":{"failureThreshold":6,"periodSeconds":5,"httpGet":{"path":"/readyz","port":9443}}}]}}}}' ;;
  'apply --server-side'*) cat >"$CNF_APPLIED"; exit 1 ;;
esac
exit 0
STUB
chmod +x "$CNF/bin/kubectl"
cnpg_startup() { # [VAR=value...]: the operator's startupProbe failureThreshold the deploy applies
  : >"$CNF/applied.json"
  env PATH="$CNF/bin:$PATH" CNF_APPLIED="$CNF/applied.json" TEST_NAMESPACE=smoke-c-1 TEST_IMAGE=reg.example/cnpg@sha256:abc \
    TEST_SOURCE="$CNF/src" "$@" images/cloudnative-pg/smoke/deploy.sh >/dev/null 2>&1
  jq -r '.items[] | select(.kind == "Deployment") | .spec.template.spec.containers[0].startupProbe.failureThreshold' "$CNF/applied.json"
}
cnpg_fixture_startup() { [ "$(cnpg_startup CNPG_AS_FIXTURE=1)" = 24 ] && [ "$(cnpg_startup)" = 6 ]; }
expect_pass "cloudnative-pg deploy: as a fixture the operator gets 120 s to start, as the image under test upstream's 30 s (SA-10879)" cnpg_fixture_startup
barman_sets_fixture() { grep -q 'CNPG_AS_FIXTURE=1' images/plugin-barman-cloud/smoke/deploy.sh; }
expect_pass "plugin-barman-cloud deploy: CloudNativePG runs as a fixture (SA-10879)" barman_sets_fixture
# rbac-permissions-operator on a cluster that has the SubjectPermission CRD
# already (issue #757: the OpenShift test cluster's, from its cluster
# management). The CRD guard leaves the group to the deploy ("unserved"),
# which never installs over it: it uses it only with the pinned source's
# schema, no SubjectPermission of the cluster's own, and no other operator's
# leader lock; otherwise it fails and says which. A stub kubectl plays the
# cluster and logs every call.
RBO="$TMP/rbac-crd"
mkdir -p "$RBO/bin" "$RBO/src/deploy/crds"
RBO_SCHEMA='{"openAPIV3Schema":{"description":"SubjectPermission","type":"object","properties":{"spec":{"type":"object","properties":{"subjectName":{"type":"string","description":"who"}}}}}}'
jq -n --argjson schema "$RBO_SCHEMA" '{ apiVersion: "apiextensions.k8s.io/v1", kind: "CustomResourceDefinition",
  metadata: { name: "subjectpermissions.managed.openshift.io", annotations: { "controller-gen.kubebuilder.io/version": "v0.16.4" } },
  spec: { group: "managed.openshift.io", scope: "Namespaced",
    names: { kind: "SubjectPermission", listKind: "SubjectPermissionList", plural: "subjectpermissions", singular: "subjectpermission" },
    versions: [ { name: "v1alpha1", served: true, storage: true, subresources: { status: {} }, schema: $schema } ] } }' \
  >"$RBO/src/deploy/crds/managed.openshift.io_subjectpermissions.yaml"
echo '{"apiVersion":"rbac.authorization.k8s.io/v1","kind":"ClusterRole","metadata":{"name":"rbac-permissions-operator"},"rules":[]}' >"$RBO/src/deploy/cluster_role.yaml"
# The cluster's own: other descriptions, fields the API server adds, a
# do-not-delete annotation.
jq '.metadata.annotations["apps.open-cluster-management.io/do-not-delete"] = "true" | .metadata.uid = "u1"
  | .spec.conversion = { strategy: "None" } | .spec.versions[0].schema.openAPIV3Schema.description = "other words"
  | .status = { acceptedNames: .spec.names }' "$RBO/src/deploy/crds/managed.openshift.io_subjectpermissions.yaml" >"$RBO/same.json"
jq '.spec.versions[0].schema.openAPIV3Schema.properties.spec.properties.subjectName.type = "integer"' "$RBO/same.json" >"$RBO/other.json"
echo '{"apiVersion":"v1","kind":"List","items":[]}' >"$RBO/none.json"
echo '{"apiVersion":"v1","kind":"List","items":[{"kind":"SubjectPermission","metadata":{"namespace":"openshift-rbac-permissions","name":"dedicated-admins"}}]}' >"$RBO/sps.json"
echo '{"apiVersion":"v1","kind":"List","items":[{"kind":"ConfigMap","metadata":{"namespace":"openshift-rbac-permissions","name":"rbac-permissions-operator-lock"}}]}' >"$RBO/lock.json"
cat >"$RBO/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "kubectl $*" >>"$RBO_LOG"
case "$*" in
  'get crd subjectpermissions.managed.openshift.io --ignore-not-found -o json') [ -z "$RBO_CRD" ] || cat "$RBO_CRD" ;;
  'create --dry-run=client -o json -f '*) cat "${*: -1}" ;;
  'get subjectpermissions.managed.openshift.io -A -o json') cat "$RBO_SPS" ;;
  'get configmaps -A '*) cat "$RBO_LOCKS" ;;
  'get leases.coordination.k8s.io -A '*) cat "$RBO/none.json" ;;
  *'apply -f -') cat >/dev/null ;;
  *'jsonpath={.status.conditions'*) echo True ;;
  *'jsonpath={.status.phase}') echo Running ;;
  *'restartCount}') echo 0 ;;
esac
exit 0
STUB
chmod +x "$RBO/bin/kubectl"
rbo_deploy() { # <cluster's CRD file, or ""> <its SubjectPermissions> <leader locks>
  : >"$RBO/log"
  env PATH="$RBO/bin:$PATH" RBO="$RBO" RBO_LOG="$RBO/log" RBO_CRD="$1" RBO_SPS="$2" RBO_LOCKS="$3" \
    TEST_NAMESPACE=smoke-rbo-1 TEST_IMAGE=reg.example/rbo@sha256:abc TEST_SOURCE="$RBO/src" TEST_TIMEOUT=1 \
    images/rbac-permissions-operator/smoke/deploy.sh
}
rbo_installs() { # no CRD on the cluster: the pinned source's is installed
  rbo_deploy "" "$RBO/none.json" "$RBO/none.json" >/dev/null 2>&1 || { echo "the deploy failed: $(cat "$RBO/log")"; return 1; }
  grep -q '^kubectl apply --server-side -f .*/deploy/crds$' "$RBO/log" || { echo "the CRD was not installed: $(cat "$RBO/log")"; return 1; }
}
expect_pass "rbac-permissions-operator deploy: a cluster without the CRD gets the pinned source's" rbo_installs
rbo_uses_theirs() { # the same schema, nothing of the cluster's: used, never applied, changed or deleted
  local out
  out=$(rbo_deploy "$RBO/same.json" "$RBO/none.json" "$RBO/none.json" 2>&1) || { echo "the deploy failed: $out"; return 1; }
  ! grep -Eq 'apply --server-side|(patch|label|annotate|delete|replace|edit).*(crd|customresourcedefinition)' "$RBO/log" || { echo "it touched the cluster's CRD: $(cat "$RBO/log")"; return 1; }
  grep -q 'used as it is' <<<"$out" || { echo "it does not say so: $out"; return 1; }
  sed 's/#.*//' images/rbac-permissions-operator/smoke/crd-groups.txt | grep -Eqx '[[:space:]]*managed\.openshift\.io[[:space:]]+unserved[[:space:]]*' ||
    { echo "crd-groups.txt does not leave managed.openshift.io to the deploy (unserved): the CRD guard refuses the cluster's CRD first"; return 1; }
}
expect_pass "rbac-permissions-operator deploy: the cluster's own CRD, with the pinned source's schema, is used as it is (#757)" rbo_uses_theirs
expect_fail "rbac-permissions-operator deploy: the cluster's CRD with another schema is refused" "schema is not the pinned source" \
  rbo_deploy "$RBO/other.json" "$RBO/none.json" "$RBO/none.json"
expect_fail "rbac-permissions-operator deploy: a cluster with SubjectPermissions of its own is refused" "openshift-rbac-permissions/dedicated-admins" \
  rbo_deploy "$RBO/same.json" "$RBO/sps.json" "$RBO/none.json"
expect_fail "rbac-permissions-operator deploy: a cluster running another operator for the CRD is refused" "ConfigMap openshift-rbac-permissions/rbac-permissions-operator-lock" \
  rbo_deploy "$RBO/same.json" "$RBO/none.json" "$RBO/lock.json"
# provider-aws-route53 (SA-11062): its second Moto, moto-open, was Ready
# (its port open in the pod) but not yet answering through its Service, and
# the first control failed. The test waits until it answers there.
route53_waits_for_moto() {
  local f=images/provider-aws-route53/functional/test.bats
  # shellcheck disable=SC2016 # the test's own text, not expanded here
  awk '/^open_moto_start\(\)/,/^}/' "$f" | grep -q 'eventually "$((TIMEOUT \* 2))" open_aws route53 list-hosted-zones'
}
expect_pass "provider-aws-route53: moto-open answers through its Service before any case asks it (SA-11062)" route53_waits_for_moto
# external-secrets' cleanup does not stop at one delete: a CRD of the run's
# that is still there (2026-12-21 on OpenShift, issue #591: one of the
# chart's 25 CRDs stayed, and failed the run) is deleted again until it is
# gone, and one still there at the time limit is named. The stub lists the
# run's CRD STAY more times after its first delete, then no more.
ES_STUB="$TMP/es-cleanup"
mkdir -p "$ES_STUB/bin"
cat >"$ES_STUB/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$KLOG"
case "$*" in
  *' -l stakater.com/smoke-run='*' -o name'*)
    n=$(grep -c '^delete customresourcedefinition' "$KLOG" || true)
    [ "$n" -gt "${STAY:-0}" ] || echo customresourcedefinition.apiextensions.k8s.io/stssessiontokens.generators.external-secrets.io
    ;;
esac
exit 0
STUB
chmod +x "$ES_STUB/bin/kubectl"
# es_cleanup <log> [VAR=value...]
es_cleanup() {
  local log=$1
  shift
  : >"$log"
  env PATH="$ES_STUB/bin:$PATH" KLOG="$log" TEST_NAMESPACE=smoke-es-1 TEST_RUN_ID=smoke-es-1 "$@" \
    images/external-secrets/smoke/cleanup.sh
}
es_redeleted() {
  es_cleanup "$ES_STUB/redelete.log" STAY=2 CLEANUP_TIMEOUT=30 CLEANUP_INTERVAL=0 || return 1
  [ "$(grep -c '^delete customresourcedefinition.apiextensions.k8s.io/stssessiontokens.generators.external-secrets.io' "$ES_STUB/redelete.log")" -ge 3 ]
}
expect_pass "external-secrets cleanup: a CRD of the run still there after its delete is deleted again until it is gone" es_redeleted
es_named() {
  local err
  err=$(es_cleanup "$ES_STUB/stuck.log" STAY=99 CLEANUP_TIMEOUT=0 2>&1 >/dev/null) || return 1
  grep -q 'still there after 0s: customresourcedefinition.apiextensions.k8s.io/stssessiontokens.generators.external-secrets.io' <<<"$err"
}
expect_pass "external-secrets cleanup: ... and one still there at the time limit is named" es_named
# Rule 2: never install a CRD the cluster already has. An image whose test
# installs CRDs says which API groups in smoke/crd-groups.txt; a CRD of one of
# them (or a subgroup) already on the cluster, and not from an earlier run of
# ours (the run label), fails the run before anything is deployed. A group
# marked "unserved" is one the deploy installs only where the cluster serves
# none of it, and checks itself.
mkdir -p "$FN/image-crd/smoke"
cp "$FN/image-good/image.yaml" "$FN/image-good/Containerfile" "$FN/image-crd/"
printf '# CRDs this test installs\ncert-manager.io\ngateway.networking.k8s.io unserved\n' >"$FN/image-crd/smoke/crd-groups.txt"
crd_smoke() { # <log> [VAR=value...]
  local log=$1
  shift
  : >"$log"
  rm -f "$log.listed"
  env PATH="$FN/bin:$PATH" KLOG="$log" SMOKE_LEFTOVER_TIMEOUT=0 STUB_CANI=yes "$@" \
    scripts/smoke-test.sh registry.example/img@sha256:abc "$FN/image-crd"
}
CM_CRD=customresourcedefinition.apiextensions.k8s.io/challenges.acme.cert-manager.io
expect_fail "rule 2: a CRD of a declared group (here a subgroup) already on the cluster fails the run, by name" \
  "already has.*challenges.acme.cert-manager.io.*waived" crd_smoke "$FN/r2-have.log" STUB_BEFORE="$CM_CRD" STUB_AFTER="$CM_CRD"
# 2026-12-14 onwards (issue #429): the guard named subjectpermissions.managed.openshift.io
# and nothing else, so nobody could tell who had made it without cluster
# access. It says what the cluster's own listing says of each one: when it
# was made, its labels, its annotations' keys.
expect_fail "rule 2: the refusal says who made each CRD: its creation time, labels and annotation keys" \
  "already has challenges.acme.cert-manager.io \(created unknown; labels: app.kubernetes.io/managed-by=Helm, team=other; annotations: none\)" \
  crd_smoke "$FN/r2-who.log" STUB_BEFORE="$CM_CRD app.kubernetes.io/managed-by=Helm team=other" STUB_AFTER="$CM_CRD app.kubernetes.io/managed-by=Helm team=other"
r2_nothing_deployed() { ! grep -qE '"?kind"?: *"?Pod' "$FN/r2-have.log"; }
expect_pass "rule 2: ... and nothing is deployed" r2_nothing_deployed
expect_pass "rule 2: a CRD of a declared group from an earlier run of ours (its label) is not refused" \
  crd_smoke "$FN/r2-ours.log" STUB_BEFORE="$CM_CRD stakater.com/smoke-run=smoke-old-1" STUB_AFTER="$CM_CRD stakater.com/smoke-run=smoke-old-1"
# 2026-12-10 (retest run 48482747226, attempt 2): provider-helm's CRD from the
# run before was held by a finalizer; the next provider-helm run was let
# through (the CRD carried our label), Crossplane wrote the CRD again without
# the label, and from then on every Crossplane image failed the guard above.
expect_fail "rule 2: a CRD of a declared group that an earlier run of ours left and that is still being deleted fails the run, with its finalizers" \
  "still being deleted.*challenges.acme.cert-manager.io \(finalizers: customresourcecleanup.apiextensions.k8s.io\).*crd-groups.txt" \
  crd_smoke "$FN/r2-stuck.log" STUB_BEFORE="$CM_CRD stakater.com/smoke-run=smoke-old-1 @deleting" STUB_AFTER="$CM_CRD stakater.com/smoke-run=smoke-old-1 @deleting"
r2_stuck_nothing_deployed() { ! grep -qE '"?kind"?: *"?Pod' "$FN/r2-stuck.log"; }
expect_pass "rule 2: ... and nothing is deployed" r2_stuck_nothing_deployed
expect_pass "rule 2: a group the deploy installs only where unserved is not refused when present" \
  crd_smoke "$FN/r2-unserved.log" STUB_BEFORE='customresourcedefinition.apiextensions.k8s.io/gateways.gateway.networking.k8s.io' \
  STUB_AFTER='customresourcedefinition.apiextensions.k8s.io/gateways.gateway.networking.k8s.io'
expect_pass "rule 2: a CRD of a group not declared is not refused (nothing says this test installs it)" \
  crd_smoke "$FN/r2-other.log" STUB_BEFORE='customresourcedefinition.apiextensions.k8s.io/things.example.com' \
  STUB_AFTER='customresourcedefinition.apiextensions.k8s.io/things.example.com'
# The declaration is kept complete by every run, kind included: a CRD that
# appeared during the run, of a group not declared, fails it.
expect_fail "rule 2: a CRD the run installed whose group is not declared fails the run, even on a throwaway cluster" \
  "not declared.*widgets.example.com" crd_smoke "$FN/r2-undeclared.log" SMOKE_LEFTOVERS=report \
  STUB_AFTER='customresourcedefinition.apiextensions.k8s.io/widgets.example.com'
expect_pass "rule 2: a CRD the run installed of a declared group passes (reported on a throwaway cluster)" \
  crd_smoke "$FN/r2-declared.log" SMOKE_LEFTOVERS=report STUB_AFTER="$CM_CRD"
crd_groups_shape() { # every images/*/smoke/crd-groups.txt: a group per line, optionally "unserved"
  ! sed -e 's/#.*//' -e '/^[[:space:]]*$/d' images/*/smoke/crd-groups.txt |
    grep -vE '^[a-z0-9]([a-z0-9.-]*[a-z0-9])?\.[a-z]+( unserved)?[[:space:]]*$'
}
expect_pass "rule 2: every smoke/crd-groups.txt lists API groups, one per line" crd_groups_shape
# Rule 3: never read a secret outside the test's own project
# (scripts/check-secret-reads.sh, run on every test and smoke script).
SR="$TMP/secret-reads" && mkdir -p "$SR"
cat >"$SR/good.sh" <<'GOOD'
NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
ca=$(kubectl -n "$NS" get secret "$CA" -o jsonpath='{.data.tls\.crt}')
run kubectl get secrets x --namespace="$TEST_NAMESPACE"
kubectl -n "$NS" create secret tls gateway-tls --cert=a --key=b --dry-run=client -o yaml | kubectl -n "$NS" apply -f -
kubectl get pods -A
jq '.valueFrom.secretKeyRef' x.json
GOOD
expect_pass "rule 3: reading secrets only in the test namespace passes" scripts/check-secret-reads.sh "$SR/good.sh"
sr_bad() { # <case> <line>: the line must be refused
  # shellcheck disable=SC2016 # the script under check's own variable
  printf 'NS=${TEST_NAMESPACE:?}\n%s\n' "$2" >"$SR/$1.sh"
  scripts/check-secret-reads.sh "$SR/$1.sh"
}
expect_fail "rule 3: -A is refused" "every namespace" sr_bad all 'kubectl get secrets -A'
expect_fail "rule 3: --all-namespaces is refused" "every namespace" sr_bad all2 'kubectl describe secret --all-namespaces'
# shellcheck disable=SC2016 # lines of a script under check
expect_fail "rule 3: another namespace is refused" "openshift-config" sr_bad other 'x=$(kubectl -n openshift-config get secret pull-secret -o json)'
expect_fail "rule 3: another namespace through oc is refused" "kube-system" sr_bad oc 'oc get secrets/x -n kube-system'
expect_fail "rule 3: no namespace (the runner's own) is refused" "without -n" sr_bad none 'kubectl get sa,secret x | grep y'
# shellcheck disable=SC2016 # lines of a script under check
expect_fail "rule 3: a variable that is not the test namespace is refused" "OTHER" sr_bad var 'kubectl get secret x --namespace "$OTHER"'
expect_fail "rule 3: secrets through the raw API are refused" "raw API" sr_bad raw 'kubectl get --raw /api/v1/secrets'
# shellcheck disable=SC2016 # lines of a script under check
printf 'NS=kube-system\nkubectl -n "$NS" get secret x\n' >"$SR/ns-not-test.sh"
expect_fail "rule 3: \$NS that is not set from TEST_NAMESPACE is refused" "NS" scripts/check-secret-reads.sh "$SR/ns-not-test.sh"
secret_read_files() {
  find images/*/functional images/*/smoke stacks -type f \( -path '*/functional/*' -o -name '*.sh' \) 2>/dev/null
  ls scripts/smoke-*.sh scripts/xpkg-smoke*.sh scripts/functional-*.sh scripts/stack-test.sh
}
secret_reads_repo() {
  local files
  files=$(secret_read_files | sort -u)
  [ -n "$files" ] || return 1
  # shellcheck disable=SC2086 # one argument per file; no spaces in paths
  scripts/check-secret-reads.sh $files
}
expect_pass "rule 3: no test or smoke script reads a secret outside the test's own namespace" secret_reads_repo

# A script that runs on the OpenShift runner never bind-mounts a file into a
# container: the runner's container engine cannot see the runner's files, so
# a missing source path is mounted as an empty directory (SA-10174: crane read
# xpkg-smoke's image.tar as an empty OCI layout). Copy with "$ENGINE cp", as
# lib.sh's pinned_binary and bats.sh do.
no_bind_mounts() { # <file>...: fails naming each bind mount
  local hits
  # -v/--volume <host>:/<path>, or --mount with a source: not awk -v or grep -v.
  hits=$(grep -HnE -- '(^|[[:space:]])((-v|--volume)([[:space:]]+|=)"?[^[:space:]]*:/|--mount([[:space:]]+|=)[^[:space:]]*(src|source)=)' "$@") || true
  [ -z "$hits" ] || {
    printf 'bind mount on the OpenShift runner (copy with the engine'"'"'s cp instead):\n%s\n' "$hits"
    return 1
  }
}
runner_side_files() {
  find images/*/functional images/*/smoke -type f 2>/dev/null
  ls scripts/smoke-test.sh scripts/smoke-openshift.sh scripts/smoke-sweep.sh scripts/xpkg-smoke*.sh \
    scripts/functional-*.sh scripts/bats.sh scripts/retest-image.sh scripts/retest-openshift.sh
}
# shellcheck disable=SC2016 # a line of a script under check
printf '"$ENGINE" run --rm -v "$work/image.tar:/image.tar:ro" img push /image.tar\n' >"$TMP/bind-mount.sh"
expect_fail "runner: a bind mount in a script on the OpenShift runner is refused" "bind-mount.sh:1" \
  no_bind_mounts "$TMP/bind-mount.sh"
# shellcheck disable=SC2046 # one argument per file; no spaces in paths
expect_pass "runner: no script on the OpenShift runner bind-mounts a file into a container" \
  no_bind_mounts $(runner_side_files | sort -u)

# ----------------------------------------------------- cluster-hygiene.sh
# Story P.2i (SA-10168): what earlier runs of ours left on the dedicated
# OpenShift test cluster, and what is dead there, listed with a reason each;
# removed only with --apply, by name. A stub kubectl plays the cluster in
# tests/fixtures/cluster-hygiene: one file per "kubectl get <kind> -o json",
# <name>.fail for a list that fails, labelled.json for the label selectors,
# services.json and namespaces. Deletes are logged; a name in $HY/stuck stays.
HY="$TMP/cluster-hygiene"
mkdir -p "$HY/bin"
cat >"$HY/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$HY/log"
F=tests/fixtures/cluster-hygiene
case "$*" in
  'auth can-i --list'*) printf 'Resources   Non-Resource URLs   Resource Names   Verbs\n*.*   []   []   [*]\n' ;;
  'api-resources --namespaced=false'*) printf 'namespaces\nnodes\ncustomresourcedefinitions.apiextensions.k8s.io\nclusterroles.rbac.authorization.k8s.io\nclusterrolebindings.rbac.authorization.k8s.io\nvalidatingwebhookconfigurations.admissionregistration.k8s.io\nmutatingwebhookconfigurations.admissionregistration.k8s.io\n' ;;
  'api-resources '*) ;;
  'auth whoami'*) printf 'system:serviceaccount:stakater-actions-runner-controller:hardened-images-runner' ;;
  *' -l stakater.com/smoke-run -o json'*) cat "$F/labelled.json" ;;
  *' -l stakater.com/test-owner -o json'*) jq '.items |= map(select(.metadata.labels["stakater.com/test-owner"]))' "$F/labelled.json" ;;
  'get namespaces -o name'*) cat "$F/namespaces" ;;
  'get services -A -o json'*) cat "$F/services.json" ;;
  'get '*' --ignore-not-found -o name'*)
    if grep -qxF -- "$2" "$HY/stuck" 2>/dev/null || ! grep -qxF -- "$2" "$HY/deleted" 2>/dev/null; then echo "$2"; fi
    ;;
  'get '*' -o json'*)
    [ ! -e "$F/$2.fail" ] || {
      echo "Error from server: conversion webhook failed" >&2
      exit 1
    }
    if [ -f "$F/$2.json" ]; then cat "$F/$2.json"; else echo '{"items":[]}'; fi
    ;;
  'delete '*) echo "$2" >>"$HY/deleted" ;;
  *)
    echo "stub kubectl: unexpected: $*" >&2
    exit 1
    ;;
esac
STUB
chmod +x "$HY/bin/kubectl"
hy_run() { # [args...]: runs against the stub; output in $HY/out, calls in $HY/log
  : >"$HY/log"
  : >"$HY/deleted"
  env PATH="$HY/bin:$PATH" HY="$HY" scripts/cluster-hygiene.sh "$@" >"$HY/out" 2>&1
}
hy_line() { # <status> <object>: the output has that object with that status
  grep -qE "^$1 +- $2: " "$HY/out" || {
    echo "no '$1' line for $2 in:"
    cat "$HY/out"
    return 1
  }
}
hy_absent() { # <object>: never listed
  ! grep -qF -- "$1" "$HY/out" || {
    grep -F -- "$1" "$HY/out"
    return 1
  }
}
CRD_=customresourcedefinition.apiextensions.k8s.io
MWC_=mutatingwebhookconfiguration.admissionregistration.k8s.io
VWC_=validatingwebhookconfiguration.admissionregistration.k8s.io
CR_=clusterrole.rbac.authorization.k8s.io
CRB_=clusterrolebinding.rbac.authorization.k8s.io
expect_pass "cluster-hygiene: a dry run lists and exits 0" hy_run
hy_dry_deletes_nothing() { hy_run && ! grep -q '^delete ' "$HY/log"; }
expect_pass "cluster-hygiene: a dry run deletes nothing" hy_dry_deletes_nothing
# 2026-12-10 (cluster-hygiene run 48642401235): a CRD of a group our tests
# install that something manages was left out of the list without a word,
# while it failed every Crossplane image's CRD guard. It is never removable,
# but it is listed, for a person, with who manages it.
hy_olm() { hy_run && hy_line person "$CRD_/certificates.cert-manager.io" && grep -q 'certificates.cert-manager.io: .*managed by OLM: not removed' "$HY/out"; }
expect_pass "cluster-hygiene: a cert-manager CRD managed by OLM is never removable: listed for a person, with the reason" hy_olm
hy_other_managers() {
  hy_run && hy_line person "$CRD_/providers.pkg.crossplane.io" && grep -q 'providers.pkg.crossplane.io: .*owned by ClusterServiceVersion crossplane.v2: not removed' "$HY/out" &&
    hy_line person "$CRD_/compositions.apiextensions.crossplane.io" && grep -q 'compositions.apiextensions.crossplane.io: .*Helm release crossplane in namespace crossplane-system' "$HY/out"
}
expect_pass "cluster-hygiene: a CRD with an owner, or of a Helm release whose namespace exists, is never removable: listed for a person, with the reason" hy_other_managers
hy_stuck_deleting() {
  hy_run && hy_line person "$CRD_/providerconfigs.helm.m.crossplane.io" &&
    grep -q 'providerconfigs.helm.m.crossplane.io: .*owned by ProviderRevision provider-helm-abc: not removed.*stuck deleting since 2026-12-10T17:26:00Z (finalizers: customresourcecleanup.apiextensions.k8s.io; could not confirm zero CustomResources remaining' "$HY/out" &&
    grep -q 'namespace/smoke-x-1: .*stuck deleting since 2026-12-10T17:26:00Z (finalizers: kubernetes; Some content in the namespace has finalizers remaining: in-use.crossplane.io in 1 resource instances)' "$HY/out"
}
expect_pass "cluster-hygiene: an object that is being deleted and still there says since when, and which finalizers hold it" hy_stuck_deleting
hy_not_ours() {
  hy_run && hy_absent "$CRD_/widgets.example.com" && hy_absent "$CRD_/groups.user.openshift.io" &&
    hy_absent "$CRD_/clusterversions.config.openshift.io" && hy_absent "$CR_/cluster-admin" &&
    hy_absent "$CR_/system:crossplane-thing" && hy_absent "$CRB_/team-binding"
}
expect_pass "cluster-hygiene: CRDs of groups no test installs (or only where unserved), OpenShift's own and others' RBAC are not listed" hy_not_ours
hy_leftover_crd() { hy_run && hy_line remove "$CRD_/issuers.cert-manager.io" && grep -q "issuers.cert-manager.io: .*no custom resources" "$HY/out"; }
expect_pass "cluster-hygiene: an unmarked leftover CRD of a group our tests install, with no custom resources, is removable" hy_leftover_crd
hy_gone_release() { hy_run && hy_line remove "$CRD_/functions.pkg.crossplane.io" && grep -q 'functions.pkg.crossplane.io: .*1 custom resource.*smoke-x-1' "$HY/out"; }
expect_pass "cluster-hygiene: a CRD of a Helm release whose namespace is gone, its resources only in smoke-* namespaces, is removable" hy_gone_release
hy_in_use() { hy_run && hy_line person "$CRD_/orders.acme.cert-manager.io" && grep -q 'orders.acme.cert-manager.io: in use: .*team-a' "$HY/out"; }
expect_pass "cluster-hygiene: a CRD with custom resources outside smoke-* namespaces is in use: needs a person, with the namespace" hy_in_use
hy_cluster_cr() { hy_run && hy_line person "$CRD_/clusterissuers.cert-manager.io"; }
expect_pass "cluster-hygiene: a CRD with a cluster-scoped resource needs a person" hy_cluster_cr
hy_cannot_list() { hy_run && hy_line person "$CRD_/challenges.acme.cert-manager.io" && grep -q 'challenges.acme.cert-manager.io: .*could not list' "$HY/out"; }
expect_pass "cluster-hygiene: a CRD whose resources cannot be listed needs a person" hy_cannot_list
hy_live_webhook_group() { hy_run && hy_line person "$CRD_/clusters.postgresql.cnpg.io"; }
expect_pass "cluster-hygiene: a CRD whose group a live webhook serves needs a person" hy_live_webhook_group
hy_dead() {
  hy_run && hy_line remove "$MWC_/some-dead" && grep -q 'some-dead: .*gone/x.*does not exist' "$HY/out" &&
    grep -q 'some-dead: .*not one of ours' "$HY/out" &&
    hy_line remove "$MWC_/crossplane" && grep -q "$MWC_/crossplane: .*smoke-old-1/crossplane-webhooks.*matches ours" "$HY/out"
}
expect_pass "cluster-hygiene: a webhook configuration whose service is missing is removable, names the service and says whether it is ours" hy_dead
hy_live() { hy_run && hy_absent "$VWC_/live-thing"; }
expect_pass "cluster-hygiene: a webhook configuration whose service exists is not listed" hy_live
hy_half_dead() { hy_run && hy_line person "$MWC_/half-dead" && hy_line person "$MWC_/olm-dead"; }
expect_pass "cluster-hygiene: a partly dead, or OLM-managed dead, webhook configuration needs a person" hy_half_dead
hy_ours_live() { hy_run && hy_line person "$VWC_/cert-manager-webhook"; }
expect_pass "cluster-hygiene: a webhook configuration named as ours whose service lives outside smoke-* needs a person" hy_ours_live
hy_labelled() {
  hy_run && hy_line remove "$CR_/smoke-old" && hy_line remove "namespace/smoke-x-1" &&
    hy_absent "$CR_/other-team" && hy_absent "node/worker-1"
}
expect_pass "cluster-hygiene: what carries our test labels is removable; another owner's, or what leftovers-allowed.txt names, is not listed" hy_labelled
hy_rbac() {
  hy_run && hy_line remove "$CR_/crossplane-rbac-manager" && hy_line remove "$CRB_/kcp-operator-smoke-old-1" &&
    hy_line person "$CRB_/cnpg-manager-rolebinding" && hy_line person "$CR_/cnpg-manager"
}
expect_pass "cluster-hygiene: RBAC named as ours is removable, unless it binds a live namespace's service account or such a binding uses it" hy_rbac
hy_runner() { hy_run && hy_absent hardened-images-runner; }
expect_pass "cluster-hygiene: the runner's own ClusterRole and binding are never listed, even with a run label" hy_runner
HY_REMOVE="$(printf '%s\n' "$MWC_/crossplane" "$MWC_/some-dead" "$CRD_/functions.pkg.crossplane.io" "$CRD_/issuers.cert-manager.io" \
  "$CR_/crossplane-rbac-manager" "$CR_/smoke-old" "$CRB_/kcp-operator-smoke-old-1" namespace/smoke-x-1 | LC_ALL=C sort)"
hy_apply() {
  hy_run --apply || {
    cat "$HY/out"
    return 1
  }
  [ "$(LC_ALL=C sort "$HY/deleted")" = "$HY_REMOVE" ] || {
    echo "deleted:"
    cat "$HY/deleted"
    return 1
  }
  # Webhooks first (a dead one blocks the rest), then CRDs, then RBAC.
  awk -v mwc="$MWC_" -v crd="$CRD_" -v cr="$CR_" '
    index($0, mwc) == 1 { if (seen > 1) bad = 1; seen = 1 }
    index($0, crd) == 1 { if (seen > 2) bad = 1; seen = 2 }
    index($0, cr) == 1 { seen = 3 }
    END { exit bad }' "$HY/deleted"
}
expect_pass "cluster-hygiene: --apply deletes exactly the removable objects, webhooks first, then CRDs, then RBAC" hy_apply
hy_stuck() {
  local rc=0
  echo "$CRD_/issuers.cert-manager.io" >"$HY/stuck"
  hy_run --apply || rc=$?
  : >"$HY/stuck"
  [ "$rc" -ne 0 ] && grep -q "still there.*issuers.cert-manager.io" "$HY/out"
}
expect_pass "cluster-hygiene: --apply fails, by name, when a listed object is still there afterwards" hy_stuck
expect_fail "cluster-hygiene: an unknown argument fails" "usage" env PATH="$HY/bin:$PATH" HY="$HY" scripts/cluster-hygiene.sh --force
hy_ours_reasons() { # <file>
  [ -s "$1" ] && ! grep -vE '^(#.*)?$|^[^#]*[^[:space:]#][^#]*  # .+' "$1"
}
expect_pass "cluster-hygiene: every pattern in hygiene-ours.txt has a reason" hy_ours_reasons scripts/hygiene-ours.txt
printf '# a comment\n^clusterrole/x-\n' >"$HY/ours-bad.txt"
expect_fail "cluster-hygiene: a hygiene-ours.txt pattern without a reason is rejected" "x-" hy_ours_reasons "$HY/ours-bad.txt"
hy_workflow() {
  local f=.github/workflows/cluster-hygiene.yaml triggers
  triggers=$(awk '/^on:/ { on = 1; next } on && /^[^ #]/ { exit } on && /^  [a-z_]+:/ { print $1 }' "$f")
  [ "$triggers" = 'workflow_dispatch:' ] &&
    grep -qE '^        type: boolean' "$f" && grep -qE '^        default: false' "$f" &&
    grep -q 'scripts/cluster-hygiene.sh' "$f" && grep -q 'GITHUB_STEP_SUMMARY' "$f"
}
expect_pass "cluster-hygiene: its workflow is dispatched by hand only, a dry run unless apply is chosen, the list in the job summary" hy_workflow

# ------------------------------------------------------ smoke-openshift.sh
# Level 2's wrapper: kubectl from the pinned image, then smoke-test.sh with a
# fresh project (or SMOKE_NAMESPACE), the UID left to the cluster,
# restricted-v2 required and leftovers failing the run; then the platform,
# which must be OpenShift. A stub engine stands in for docker; a stub smoke
# test and a stub platform-info record what they get.
SO="$TMP/smoke-openshift"
mkdir -p "$SO"
cat >"$SO/engine" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$SO_LOG"
case "$1" in
  create) echo stub-container ;;
  cp) printf '#!/bin/sh\necho stub kubectl\n' >"$3" ;;
esac
exit 0
STUB
cat >"$SO/smoke-test" <<'STUB'
#!/usr/bin/env bash
{
  echo "args=$*"
  echo "SMOKE_NAMESPACE=[${SMOKE_NAMESPACE:-}]"
  echo "SMOKE_PROJECT_REQUEST=[${SMOKE_PROJECT_REQUEST:-}]"
  echo "SMOKE_RUN_AS_USER=[${SMOKE_RUN_AS_USER-unset}]"
  echo "SMOKE_REQUIRE_SCC=$SMOKE_REQUIRE_SCC"
  echo "SMOKE_LEFTOVERS=$SMOKE_LEFTOVERS"
  echo "kubectl=$(command -v kubectl)"
  echo "KUBECONFIG=[${KUBECONFIG:-}]"
  [ -z "${KUBECONFIG:-}" ] || [ ! -f "$KUBECONFIG" ] || sed 's/^/kc: /' "$KUBECONFIG"
} >>"$SO_LOG"
exit "${STUB_SMOKE_EXIT:-0}"
STUB
cat >"$SO/platform-info" <<'STUB'
#!/usr/bin/env bash
echo "platform-info $*" >>"$SO_LOG"
printf '{"platform":"%s","kubernetes-version":"v1.33.5","openshift-version":"4.20.3"}\n' "${STUB_PLATFORM:-openshift}"
STUB
# The chart test (story T.3): after the smoke test, with the same restrictions.
cat >"$SO/chart-test" <<'STUB'
#!/usr/bin/env bash
echo "chart-test $* scc=$SMOKE_REQUIRE_SCC leftovers=$SMOKE_LEFTOVERS uid=[${SMOKE_RUN_AS_USER-unset}] project=[${SMOKE_PROJECT_REQUEST:-}] smoke=$SMOKE_TEST" >>"$SO_LOG"
exit "${STUB_CHART_EXIT:-0}"
STUB
chmod +x "$SO/engine" "$SO/smoke-test" "$SO/platform-info" "$SO/chart-test"
so_run() { # <log> [VAR=value...]
  local log=$1
  shift
  : >"$log"
  env SO_LOG="$log" ENGINE="$SO/engine" SMOKE_TEST="$SO/smoke-test" CHART_TEST="$SO/chart-test" PLATFORM_INFO="$SO/platform-info" "$@" \
    scripts/smoke-openshift.sh registry.example/img@sha256:abc "$FIX/image-good"
}
smoke_openshift_contract() {
  local log="$SO/run.log"
  so_run "$log" >/dev/null 2>&1 || return 1
  grep -q "^create $KUBECTL_IMAGE" "$log" &&
    grep -q "^create $HELM_IMAGE" "$log" &&
    grep -q '^args=registry.example/img@sha256:abc tests/fixtures/image-good$' "$log" &&
    grep -q '^SMOKE_NAMESPACE=\[\]$' "$log" &&
    grep -q '^SMOKE_PROJECT_REQUEST=\[1\]$' "$log" &&
    grep -q '^SMOKE_RUN_AS_USER=\[\]$' "$log" &&
    grep -q '^SMOKE_REQUIRE_SCC=restricted-v2$' "$log" &&
    grep -q '^SMOKE_LEFTOVERS=fail$' "$log" &&
    ! grep -q "^kubectl=$" "$log"
}
KUBECTL_IMAGE=$(grep '^KUBECTL_IMAGE=' tools.env | cut -d= -f2-)
HELM_IMAGE=$(grep '^HELM_IMAGE=' tools.env | cut -d= -f2-)
expect_pass "smoke-openshift: kubectl and helm from the pinned images,a fresh project, UID from the cluster, restricted-v2 required, leftovers fail" smoke_openshift_contract
smoke_openshift_charts() {
  so_run "$SO/charts.log" >/dev/null 2>&1 || return 1
  grep -qx "chart-test registry.example/img@sha256:abc tests/fixtures/image-good scc=restricted-v2 leftovers=fail uid=\[\] project=\[1\] smoke=$SO/smoke-test" "$SO/charts.log"
}
expect_pass "smoke-openshift: then the chart test, under the same restrictions (T.3)" smoke_openshift_charts
expect_fail "smoke-openshift: a failing chart test fails the run" "" so_run "$SO/charts-fail.log" STUB_CHART_EXIT=1
smoke_openshift_fixed() {
  so_run "$SO/fixed.log" SMOKE_NAMESPACE=certified-images-smoke >/dev/null 2>&1 || return 1
  grep -q '^SMOKE_NAMESPACE=\[certified-images-smoke\]$' "$SO/fixed.log" &&
    grep -q '^SMOKE_PROJECT_REQUEST=\[\]$' "$SO/fixed.log"
}
expect_pass "smoke-openshift: SMOKE_NAMESPACE keeps the fixed-namespace mode, with no project made" smoke_openshift_fixed
smoke_openshift_platform() {
  so_run "$SO/platform.log" SMOKE_PLATFORM_OUT="$SO/platform.json" >/dev/null 2>&1 || return 1
  jq -e '.platform == "openshift" and ."openshift-version" == "4.20.3"' "$SO/platform.json" >/dev/null
}
expect_pass "smoke-openshift: writes the platform, OpenShift with its version, for the record and the signed result" smoke_openshift_platform
# kubectl turns its in-cluster credentials off as soon as a request flag such
# as --request-timeout is given, and then asks localhost:8080 (cloudnative-pg's
# Pooler test on the in-cluster runner, runs 52234604623 and 52250133188,
# SA-11006). So on that runner, with no kubeconfig of its own, the run gets
# one that names the service account's files: the paths, never the token.
mkdir -p "$SO/sa" "$SO/home"
printf 'not-a-real-token-SO\n' >"$SO/sa/token"
: >"$SO/sa/ca.crt"
printf 'runner-ns' >"$SO/sa/namespace"
so_in_cluster() { # [VAR=value...]: an in-cluster runner with no kubeconfig
  so_run "$SO/incluster.log" KUBECONFIG= HOME="$SO/home" KUBERNETES_SERVICE_HOST=10.0.0.1 KUBERNETES_SERVICE_PORT=443 \
    SMOKE_SERVICE_ACCOUNT_DIR="$SO/sa" "$@" >/dev/null 2>&1
}
so_kubeconfig_written() {
  local l="$SO/incluster.log"
  so_in_cluster || return 1
  if ! { grep -q '^KUBECONFIG=\[/' "$l" &&
    grep -qx 'kc:     server: https://10.0.0.1:443' "$l" &&
    grep -qx "kc:     certificate-authority: $SO/sa/ca.crt" "$l" &&
    grep -qx "kc:     tokenFile: $SO/sa/token" "$l" &&
    grep -qx 'kc:     namespace: runner-ns' "$l" &&
    ! grep -q 'not-a-real-token-SO' "$l"; }; then
    cat "$l"
    return 1
  fi
}
expect_pass "smoke-openshift: on the in-cluster runner, kubectl gets a kubeconfig naming the service account's files, so a request flag keeps the credentials (SA-11006)" so_kubeconfig_written
so_kubeconfig_kept() {
  so_in_cluster KUBECONFIG="$SO/given-kubeconfig" || return 1
  grep -qx "KUBECONFIG=\[$SO/given-kubeconfig\]" "$SO/incluster.log"
}
expect_pass "smoke-openshift: a kubeconfig the machine has is used as it is" so_kubeconfig_kept
so_kubeconfig_none() {
  so_run "$SO/outside.log" KUBECONFIG= HOME="$SO/home" KUBERNETES_SERVICE_HOST= >/dev/null 2>&1 || return 1
  grep -qx 'KUBECONFIG=\[\]' "$SO/outside.log"
}
expect_pass "smoke-openshift: outside a cluster, no kubeconfig is made" so_kubeconfig_none
# Stopped from outside (run_with_limit: SIGTERM to the whole process group),
# the smoke test cleans the cluster up with the pinned kubectl this wrapper
# put in its temporary directory. The wrapper used to remove that directory
# at once, so the cleanup found no kubectl, did nothing and said so into a
# file it then deleted: cloudnative-pg's CRDs stayed on the shared cluster
# (run 50738201685) and refused the next run (rule 2). No race against a
# clock: the stub marks when it runs, and only then is the group stopped.
cat >"$SO/smoke-test-hang" <<'STUB'
#!/usr/bin/env bash
trap 'sleep 1; echo "cleanup: $(kubectl 2>&1)" >>"$SO_LOG"' EXIT
trap 'exit 143' TERM
: >"$SO_LOG.started"
sleep 60 &
wait $!
STUB
chmod +x "$SO/smoke-test-hang"
smoke_openshift_stopped() {
  local log="$SO/stopped.log" pid i=0
  : >"$log" && rm -f "$log.started"
  set -m
  env SO_LOG="$log" ENGINE="$SO/engine" SMOKE_TEST="$SO/smoke-test-hang" CHART_TEST="$SO/chart-test" \
    PLATFORM_INFO="$SO/platform-info" scripts/smoke-openshift.sh registry.example/img@sha256:abc "$FIX/image-good" >/dev/null 2>&1 &
  pid=$!
  set +m
  while [ ! -e "$log.started" ] && kill -0 "$pid" 2>/dev/null && [ "$i" -lt 600 ]; do sleep 1; i=$((i + 1)); done
  [ -e "$log.started" ] || { kill -KILL -- "-$pid" 2>/dev/null; echo "the smoke test never started"; return 1; }
  kill -TERM -- "-$pid" 2>/dev/null
  i=0
  while kill -0 -- "-$pid" 2>/dev/null && [ "$i" -lt 30 ]; do sleep 1; i=$((i + 1)); done
  kill -KILL -- "-$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  grep -qx 'cleanup: stub kubectl' "$log" || { echo "the cleanup had no kubectl: $(cat "$log")"; return 1; }
  ! grep -q '^chart-test' "$log" || { echo "a stopped run went on to the chart test"; return 1; }
}
expect_pass "smoke-openshift: stopped from outside, the smoke test still cleans up with the pinned kubectl, and nothing runs after it" smoke_openshift_stopped
expect_fail "smoke-openshift: a cluster that is not OpenShift is not level 2" "not OpenShift" \
  so_run "$SO/not-openshift.log" SMOKE_PLATFORM_OUT="$SO/p2.json" STUB_PLATFORM=kubernetes
smoke_openshift_failed_still_records() {
  if so_run "$SO/failed.log" SMOKE_PLATFORM_OUT="$SO/p3.json" STUB_SMOKE_EXIT=1 >/dev/null 2>&1; then return 1; fi
  jq -e '.platform == "openshift"' "$SO/p3.json" >/dev/null
}
expect_pass "smoke-openshift: a failed test fails, and the platform is still written for its record" smoke_openshift_failed_still_records
# ------------------------------------------------------- cluster-lock.sh
# One lock on the OpenShift test cluster for every repository that tests on
# it (story P.2h, SA-10148), by the contract in
# docs/planning/p2h-openshift-cluster-lock.md: Lease openshift-test-cluster in
# namespace openshift-test-lock (made if absent), taken by create or by a
# replace that carries the observed resourceVersion once expired, renewed
# while the command runs, released by a delete with a resourceVersion
# precondition, only by its holder. The stub kubectl keeps the Lease in a
# file and answers like the API server: AlreadyExists on a create of a name
# that exists, Conflict on a stale resourceVersion.
CL="$TMP/cluster-lock"
mkdir -p "$CL/bin"
cat >"$CL/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
# stub kubectl for cluster-lock.sh
d=$CL_STATE
echo "$*" >>"$d/calls"
[ -z "${STUB_KFAIL:-}" ] || {
  echo "The connection to the server was refused" >&2
  exit 1
}
while ! mkdir "$d/mutex" 2>/dev/null; do sleep 0.05; done
trap 'rmdir "$d/mutex"' EXIT
now=$(date -u +%Y-%m-%dT%H:%M:%S.000000Z)
# One file per Lease: the whole-cluster lock's lease.json, a group's lease-<name>.json.
lease_file() { if [ "$1" = openshift-test-cluster ]; then echo "$d/lease.json"; else echo "$d/lease-$1.json"; fi; }
f=$d/lease.json
conflict() {
  echo "Error from server (Conflict): Operation cannot be fulfilled on leases.coordination.k8s.io \"openshift-test-cluster\": $1" >&2
  exit 1
}
race() { # another taker gets there first, once
  [ -n "${STUB_RACE:-}" ] && [ ! -f "$d/raced" ] || return 0
  touch "$d/raced"
  if [ -f "$f" ]; then
    jq --arg h "$STUB_RACE" --arg t "$now" '.metadata.resourceVersion |= (tonumber + 1 | tostring)
      | .spec.holderIdentity = $h | .spec.renewTime = $t | .spec.acquireTime = $t' "$f" >"$f.new" && mv "$f.new" "$f"
  else
    jq -n --arg h "$STUB_RACE" --arg t "$now" '{apiVersion: "coordination.k8s.io/v1", kind: "Lease",
      metadata: {name: "openshift-test-cluster", namespace: "openshift-test-lock", resourceVersion: "1"},
      spec: {holderIdentity: $h, acquireTime: $t, renewTime: $t, leaseDurationSeconds: 600}}' >"$f"
  fi
}
case "$*" in
  "get namespace openshift-test-lock --ignore-not-found -o name")
    [ ! -f "$d/ns" ] || echo namespace/openshift-test-lock
    ;;
  "create namespace openshift-test-lock")
    [ ! -f "$d/ns" ] || {
      echo 'Error from server (AlreadyExists): namespaces "openshift-test-lock" already exists' >&2
      exit 1
    }
    touch "$d/ns"
    ;;
  "-n openshift-test-lock get lease "*" --ignore-not-found -o json")
    f=$(lease_file "$5")
    [ ! -f "$f" ] || cat "$f"
    ;;
  "-n openshift-test-lock create -f -")
    body=$(cat)
    f=$(lease_file "$(jq -r .metadata.name <<<"$body")")
    race
    [ ! -f "$f" ] || {
      echo 'Error from server (AlreadyExists): leases.coordination.k8s.io "openshift-test-cluster" already exists' >&2
      exit 1
    }
    jq '.metadata.resourceVersion = "1"' <<<"$body" >"$f"
    ;;
  "-n openshift-test-lock replace -f -")
    body=$(cat)
    f=$(lease_file "$(jq -r .metadata.name <<<"$body")")
    race
    [ -f "$f" ] || {
      echo 'Error from server (NotFound): leases.coordination.k8s.io "openshift-test-cluster" not found' >&2
      exit 1
    }
    cur=$(jq -r .metadata.resourceVersion "$f")
    [ "$cur" = "$(jq -r .metadata.resourceVersion <<<"$body")" ] ||
      conflict "the object has been modified; please apply your changes to the latest version and try again"
    jq --arg rv "$((cur + 1))" '.metadata.resourceVersion = $rv' <<<"$body" >"$f"
    ;;
  "delete --raw /apis/coordination.k8s.io/v1/namespaces/openshift-test-lock/leases/"*" -f -")
    body=$(cat)
    f=$(lease_file "${3##*/}")
    [ -f "$f" ] || exit 1
    want=$(jq -r '.preconditions.resourceVersion // ""' <<<"$body")
    [ -n "$want" ] || {
      echo "stub kubectl: a delete without a resourceVersion precondition" >&2
      exit 1
    }
    [ "$want" = "$(jq -r .metadata.resourceVersion "$f")" ] || conflict "Precondition failed"
    rm -f "$f"
    ;;
  *)
    echo "stub kubectl: unexpected $*" >&2
    exit 1
    ;;
esac
STUB
chmod +x "$CL/bin/kubectl"
CLS="$CL/state"
cl_reset() { rm -rf "$CLS" && mkdir -p "$CLS" && touch "$CLS/ns"; }
# cl <run id> [VAR=value...] <cmd...>: as job <run id> of stakater/test
cl() {
  local id=$1
  shift
  env CL_STATE="$CLS" PATH="$CL/bin:$PATH" CLUSTER_LOCK_POLL=1 CLUSTER_LOCK_DURATION=600 CLUSTER_LOCK_WAIT=30 \
    GITHUB_REPOSITORY=stakater/test GITHUB_RUN_ID="$id" GITHUB_RUN_ATTEMPT=1 GITHUB_JOB=openshift CLUSTER_LOCK_JOB= \
    "$@"
}
CL_ME=stakater/test/1/1/openshift
cl_lease() { # <holder> <seconds since its renewTime>: a Lease of ours already on the cluster
  jq -n --arg h "$1" --argjson ago "$2" '{apiVersion: "coordination.k8s.io/v1", kind: "Lease",
    metadata: {name: "openshift-test-cluster", namespace: "openshift-test-lock", resourceVersion: "5"},
    spec: {holderIdentity: $h, acquireTime: (now - $ago - 60 | floor | todate), renewTime: (now - $ago | floor | todate),
      leaseDurationSeconds: 600, leaseTransitions: 3}}' >"$CLS/lease.json"
}
cl_firstlock_lease() { # <seconds since its acquireTime>: the shape another repository's first lock writes, no renewTime or duration
  jq -n --argjson ago "$1" '{apiVersion: "coordination.k8s.io/v1", kind: "Lease",
    metadata: {name: "openshift-test-cluster", namespace: "openshift-test-lock", resourceVersion: "5"},
    spec: {holderIdentity: "run-9-1", acquireTime: (now - $ago | floor | todate)}}' >"$CLS/lease.json"
}
cl_holder() { jq -r '.spec.holderIdentity // ""' "$CLS/lease.json" 2>/dev/null; }
cl_released() { [ ! -e "$CLS/lease.json" ]; }

cl_free() {
  cl_reset
  cl 1 CLUSTER_LOCK_DURATION=3 scripts/cluster-lock.sh run -- sh -c "jq -r .spec.holderIdentity '$CLS/lease.json' >'$CLS/during'; sleep 4" >/dev/null 2>&1 || return 1
  local calls
  calls=$(wc -l <"$CLS/calls")
  sleep 2
  [ "$(cat "$CLS/during")" = "$CL_ME" ] &&
    grep -q ' create -f -' "$CLS/calls" &&
    [ "$(grep -c ' replace -f -' "$CLS/calls")" -ge 2 ] &&
    grep -q '^delete --raw ' "$CLS/calls" &&
    cl_released &&
    [ "$(wc -l <"$CLS/calls")" -eq "$calls" ]
}
expect_pass "cluster-lock: a free lock is taken, renewed while the command runs, and released (deleted) after; the renewer stops with it" cl_free
cl_lease_shape() {
  cl_reset
  cl 1 scripts/cluster-lock.sh run -- cp "$CLS/lease.json" "$CLS/held.json" >/dev/null 2>&1 || return 1
  jq -e --arg me "$CL_ME" '.apiVersion == "coordination.k8s.io/v1" and .kind == "Lease"
    and .metadata.name == "openshift-test-cluster" and .metadata.namespace == "openshift-test-lock"
    and .spec.holderIdentity == $me and .spec.leaseDurationSeconds == 600
    and (.spec.renewTime | test("^[0-9-]{10}T[0-9:]{8}\\.[0-9]{6}Z$")) and (.spec.acquireTime | test("Z$"))' "$CLS/held.json" >/dev/null
}
expect_pass "cluster-lock: the lock is Lease openshift-test-cluster in openshift-test-lock, holder <repo>/<run>/<attempt>/<job>" cl_lease_shape
cl_matrix_job() {
  cl_reset
  cl 1 CLUSTER_LOCK_JOB=openshift-opencost scripts/cluster-lock.sh run -- cp "$CLS/lease.json" "$CLS/held.json" >/dev/null 2>&1 &&
    jq -e '.spec.holderIdentity == "stakater/test/1/1/openshift-opencost"' "$CLS/held.json" >/dev/null
}
expect_pass "cluster-lock: CLUSTER_LOCK_JOB names a matrix job's entry in the holder" cl_matrix_job
cl_namespace() {
  rm -rf "$CLS" && mkdir -p "$CLS"
  cl 1 scripts/cluster-lock.sh run -- true >/dev/null 2>&1 &&
    grep -qx 'create namespace openshift-test-lock' "$CLS/calls" &&
    cl 2 scripts/cluster-lock.sh run -- true >/dev/null 2>&1 &&
    [ "$(grep -c '^create namespace' "$CLS/calls")" = 1 ]
}
expect_pass "cluster-lock: the namespace openshift-test-lock is made when absent, and only then" cl_namespace
cl_status() {
  local rc=0
  cl_reset
  cl 1 scripts/cluster-lock.sh run -- sh -c 'exit 7' >/dev/null 2>&1 || rc=$?
  [ "$rc" = 7 ] && cl_released
}
expect_pass "cluster-lock: the command's exit status is returned, and the lock released when it fails" cl_status
cl_cancelled() { # a cancelled job: TERM stops the command and releases the lock at once
  cl_reset
  cl 1 sh -c "echo \$\$ >'$CLS/pid'; exec scripts/cluster-lock.sh run -- sleep 30" >/dev/null 2>&1 &
  local pid=$! start
  sleep 2
  start=$(date +%s)
  kill -TERM "$(cat "$CLS/pid")"
  wait "$pid" && return 1
  [ $(($(date +%s) - start)) -lt 10 ] && cl_released
}
expect_pass "cluster-lock: a cancelled job (TERM) stops its command and releases the lock" cl_cancelled
cl_waits() {
  cl_reset
  cl 1 CLUSTER_LOCK_DURATION=4 scripts/cluster-lock.sh run -- sh -c "sleep 7; date +%s >'$CLS/a-end'" >/dev/null 2>&1 &
  local a=$!
  sleep 1
  cl 2 CLUSTER_LOCK_DURATION=4 scripts/cluster-lock.sh run -- sh -c "date +%s >'$CLS/b-start'" >"$CLS/b.out" 2>&1 || return 1
  wait "$a" || return 1
  grep -q "held by $CL_ME" "$CLS/b.out" &&
    [ "$(cat "$CLS/b-start")" -ge "$(cat "$CLS/a-end")" ] &&
    cl_released
}
expect_pass "cluster-lock: a second taker waits while the first holds it past one duration, then takes it after the release" cl_waits
cl_expired() {
  cl_reset
  cl_lease other/repo/9/1/job 3600
  cl 1 scripts/cluster-lock.sh run -- sh -c "jq -r '.spec.holderIdentity, .spec.leaseTransitions' '$CLS/lease.json' >'$CLS/during'" >/dev/null 2>&1 || return 1
  [ "$(paste -sd' ' "$CLS/during")" = "$CL_ME 4" ]
}
expect_pass "cluster-lock: an expired lock of another holder is taken over" cl_expired
cl_held() {
  cl_reset
  cl_lease other/repo/9/1/job 5
  cl 1 CLUSTER_LOCK_WAIT=2 scripts/cluster-lock.sh run -- touch "$CLS/ran"
}
expect_fail "cluster-lock: a lock another holds is waited for, up to the limit, then fails clearly" \
  "did not get the cluster lock within 2 s: held by other/repo/9/1/job since " cl_held
cl_held_untouched() { [ ! -e "$CLS/ran" ] && [ "$(cl_holder)" = other/repo/9/1/job ] && jq -e '.metadata.resourceVersion == "5"' "$CLS/lease.json" >/dev/null; }
expect_pass "cluster-lock: ... and the command never ran, and the other holder's lock is untouched" cl_held_untouched
cl_firstlock_young() {
  cl_reset
  cl_firstlock_lease 3600
  cl 1 CLUSTER_LOCK_WAIT=2 scripts/cluster-lock.sh run -- touch "$CLS/ran"
}
expect_fail "cluster-lock: a lease with no renewTime or duration (another repository's first lock) under 2 h old is held" "held by run-9-1" cl_firstlock_young
cl_firstlock_kept() { [ ! -e "$CLS/ran" ] && [ "$(cl_holder)" = run-9-1 ]; }
expect_pass "cluster-lock: ... and is not taken over" cl_firstlock_kept
cl_firstlock_old() {
  cl_reset
  cl_firstlock_lease 7300
  cl 1 scripts/cluster-lock.sh run -- sh -c "jq -r .spec.holderIdentity '$CLS/lease.json' >'$CLS/during'" >/dev/null 2>&1 &&
    [ "$(cat "$CLS/during")" = "$CL_ME" ]
}
expect_pass "cluster-lock: a lease with no renewTime or duration over 2 h old is expired, and taken over" cl_firstlock_old
cl_create_race() {
  cl_reset
  cl 1 STUB_RACE=other/racer CLUSTER_LOCK_WAIT=2 scripts/cluster-lock.sh run -- touch "$CLS/ran"
}
expect_fail "cluster-lock: a create that loses the race reads the lock again and waits for the winner" "held by other/racer" cl_create_race
cl_race_lost() { [ ! -e "$CLS/ran" ] && [ "$(cl_holder)" = other/racer ]; }
expect_pass "cluster-lock: ... never two holders: the winner keeps it" cl_race_lost
cl_replace_race() {
  cl_reset
  cl_lease other/repo/9/1/job 3600
  cl 1 STUB_RACE=other/racer CLUSTER_LOCK_WAIT=2 scripts/cluster-lock.sh run -- touch "$CLS/ran"
}
expect_fail "cluster-lock: a takeover that conflicts reads the lock again and waits for the winner" "held by other/racer" cl_replace_race
expect_pass "cluster-lock: ... never two holders: the winner keeps it" cl_race_lost
cl_stolen() {
  cl_reset
  cl 1 scripts/cluster-lock.sh run -- sh -c "jq '.metadata.resourceVersion |= (tonumber + 1 | tostring) | .spec.holderIdentity = \"other/thief\"' '$CLS/lease.json' >'$CLS/t' && mv '$CLS/t' '$CLS/lease.json'"
}
expect_fail "cluster-lock: a run whose lock was taken from it fails" "lost the cluster lock.*other/thief" cl_stolen
cl_not_released() { [ "$(cl_holder)" = other/thief ] && ! grep -q '^delete' "$CLS/calls"; }
expect_pass "cluster-lock: ... and does not delete a lock that is no longer its own" cl_not_released
cl_kfail() {
  cl_reset
  cl 1 STUB_KFAIL=1 scripts/cluster-lock.sh run -- touch "$CLS/ran"
}
expect_fail "cluster-lock: a lock that cannot be read fails at once, and the command does not run" "cannot read" cl_kfail
expect_fail "cluster-lock: run without a command is a usage error" "usage" cl 1 scripts/cluster-lock.sh run --
# Story P.2l, ADR-007 rev 8 rule 7: a shared session on the same Lease, and
# one exclusive Lease per group. The whole-cluster contract is unchanged.
cl_members() { jq -r '.metadata.annotations["stakater.com/lock-members"] // "{}" | fromjson | keys | join(" ")' "$CLS/lease.json" 2>/dev/null; }
cl_session() { # <members json> <seconds since acquireTime>: a session already on the cluster
  jq -n --argjson m "$1" --argjson ago "$2" '{apiVersion: "coordination.k8s.io/v1", kind: "Lease",
    metadata: {name: "openshift-test-cluster", namespace: "openshift-test-lock", resourceVersion: "5",
      annotations: {"stakater.com/lock-members": ($m | tojson)}},
    spec: {holderIdentity: "hardened-images/shared", acquireTime: (now - $ago | floor | todate), renewTime: (now | floor | todate),
      leaseDurationSeconds: 600, leaseTransitions: 1}}' >"$CLS/lease.json"
}
cl_two_shared() {
  cl_reset
  cl 1 scripts/cluster-lock.sh run --shared -- sh -c "sleep 3; cp '$CLS/lease.json' '$CLS/both.json'" >/dev/null 2>&1 &
  local a=$!
  sleep 1
  cl 2 scripts/cluster-lock.sh run --shared -- sh -c "date +%s >'$CLS/b-ran'" >/dev/null 2>&1 || return 1
  wait "$a" || return 1
  [ -e "$CLS/b-ran" ] && cl_released &&
    jq -e '.spec.holderIdentity == "hardened-images/shared"' "$CLS/both.json" >/dev/null
}
expect_pass "cluster-lock: two --shared holders run at once, in one session; the last to leave deletes the Lease" cl_two_shared
cl_join() {
  cl_reset
  cl_session "{\"stakater/test/9/1/openshift\": \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}" 60
  cl 1 scripts/cluster-lock.sh run --shared -- sh -c "jq -r '.metadata.annotations[\"stakater.com/lock-members\"] | fromjson | keys | join(\" \")' '$CLS/lease.json' >'$CLS/during'" >/dev/null 2>&1 || return 1
  [ "$(cat "$CLS/during")" = "$CL_ME stakater/test/9/1/openshift" ] &&
    [ "$(cl_holder)" = hardened-images/shared ] && [ "$(cl_members)" = stakater/test/9/1/openshift ]
}
expect_pass "cluster-lock: a --shared taker joins a live session, and leaves it to the other member" cl_join
cl_stale_member() {
  cl_reset
  cl_session '{"stakater/test/9/1/openshift": "2026-01-01T00:00:00Z"}' 60
  cl 1 scripts/cluster-lock.sh run --shared -- sh -c "jq -r '.metadata.annotations[\"stakater.com/lock-members\"] | fromjson | keys | join(\" \")' '$CLS/lease.json' >'$CLS/during'" >/dev/null 2>&1 || return 1
  [ "$(cat "$CLS/during")" = "$CL_ME" ] && cl_released
}
expect_pass "cluster-lock: a member not renewed within the duration is dropped by the next writer" cl_stale_member
cl_session_old() {
  cl_reset
  cl_session "{\"stakater/test/9/1/openshift\": \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}" 3000
  cl 1 CLUSTER_LOCK_WAIT=2 scripts/cluster-lock.sh run --shared -- touch "$CLS/ran"
}
expect_fail "cluster-lock: a session 45 minutes old takes no new member" "no new member" cl_session_old
cl_session_old_untouched() { [ ! -e "$CLS/ran" ] && [ "$(cl_members)" = stakater/test/9/1/openshift ]; }
expect_pass "cluster-lock: ... and the session is untouched" cl_session_old_untouched
cl_exclusive_waits_session() {
  cl_reset
  cl_session "{\"stakater/test/9/1/openshift\": \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}" 60
  cl 1 CLUSTER_LOCK_WAIT=2 scripts/cluster-lock.sh run -- touch "$CLS/ran"
}
expect_fail "cluster-lock: a whole-cluster taker waits for a shared session" "held by hardened-images/shared" cl_exclusive_waits_session
cl_shared_waits_exclusive() {
  cl_reset
  cl_lease other/repo/9/1/job 5
  cl 1 CLUSTER_LOCK_WAIT=2 scripts/cluster-lock.sh run --shared -- touch "$CLS/ran"
}
expect_fail "cluster-lock: a --shared taker waits for a whole-cluster holder" "held by other/repo/9/1/job" cl_shared_waits_exclusive
cl_groups() { # two in the same group take turns; another group runs beside them
  cl_reset
  cl 1 scripts/cluster-lock.sh run --shared --group pkg.crossplane.io -- sh -c "sleep 8; date +%s >'$CLS/a-end'" >/dev/null 2>&1 &
  local a=$!
  sleep 1
  cl 3 scripts/cluster-lock.sh run --shared --group grafana.integreatly.org -- sh -c "date +%s >'$CLS/c-ran'" >/dev/null 2>&1 || return 1
  [ ! -e "$CLS/a-end" ] || return 1 # c ran while a still held its group
  cl 2 scripts/cluster-lock.sh run --shared --group pkg.crossplane.io -- sh -c "date +%s >'$CLS/b-start'" >"$CLS/b.out" 2>&1 || return 1
  wait "$a" || return 1
  grep -q "openshift-test-group-pkg.crossplane.io held by $CL_ME" "$CLS/b.out" &&
    [ "$(cat "$CLS/b-start")" -ge "$(cat "$CLS/a-end")" ] &&
    cl_released && ! ls "$CLS"/lease-*.json >/dev/null 2>&1
}
expect_pass "cluster-lock: the same --group excludes, another group does not; every lease is released" cl_groups
expect_fail "cluster-lock: --group without --shared is a usage error" "usage" cl 1 scripts/cluster-lock.sh run --group x -- true
# The command is told how it holds the lock: only a job that holds the whole
# cluster, or starts a session, may sweep (ADR-007 rev 8, 2027-01-01).
cl_mode() {
  cl_reset
  cl 1 scripts/cluster-lock.sh run -- sh -c "echo \$CLUSTER_LOCK_MODE >'$CLS/m-excl'" >/dev/null 2>&1 &&
    cl 2 scripts/cluster-lock.sh run --shared -- sh -c "echo \$CLUSTER_LOCK_MODE >'$CLS/m-first'; sleep 3" >/dev/null 2>&1 &
  local a=$!
  sleep 1.5
  cl 3 scripts/cluster-lock.sh run --shared -- sh -c "echo \$CLUSTER_LOCK_MODE >'$CLS/m-member'" >/dev/null 2>&1 || return 1
  wait "$a" || return 1
  [ "$(cat "$CLS/m-excl")" = exclusive ] && [ "$(cat "$CLS/m-first")" = first ] && [ "$(cat "$CLS/m-member")" = member ]
}
expect_pass "cluster-lock: CLUSTER_LOCK_MODE is exclusive for the whole cluster, first for the job that starts a session, member for one that joins" cl_mode
# Every job on the OpenShift runner runs its cluster step through the lock,
# so jobs of other repositories on the same cluster wait for it too.
self_hosted_locked() {
  local f bad=0 job
  for f in "$@"; do
    while read -r job; do
      echo "$f: job $job runs on a self-hosted runner but not through scripts/cluster-lock.sh run --"
      bad=1
    done < <(awk '
      /^jobs:/ { injobs = 1; next }
      injobs && /^[^ #]/ { injobs = 0 }
      injobs && /^  [A-Za-z0-9_-]+:/ { if (sh && !lock) print job; job = $1; sub(/:$/, "", job); sh = lock = 0; next }
      injobs && /^    runs-on:.*self-hosted/ { sh = 1 }
      injobs && /scripts\/cluster-lock\.sh run (-- |.* -- )/ { lock = 1 }
      END { if (sh && !lock) print job }
    ' "$f")
  done
  return $bad
}
expect_pass "workflows: every self-hosted job runs its cluster step through the cluster lock" self_hosted_locked "${WORKFLOW_FILES[@]}"
expect_fail "workflows: a self-hosted job without the cluster lock is rejected" "not through scripts/cluster-lock.sh" \
  self_hosted_locked "$FIX/bad/workflows/self-hosted.yaml"
# ------------------------------------------------- re-scan and automatic fix
RS="$FIX/rescan"
RT="$TMP/rescan"
mkdir -p "$RT/bin"

# latest-release.sh: the newest published release of a version
latest() { # <version> <expected> <tags...>
  local version=$1 expected=$2 got
  shift 2
  got=$(printf '%s\n' "$@" | scripts/latest-release.sh "$version") || return 1
  [ "$got" = "$expected" ] || {
    echo "expected '$expected', got '$got'"
    return 1
  }
}
expect_pass "latest-release: the highest release of the version" latest v1.2.3 v1.2.3-10 v1.2.3-2 v1.2.3-10 v1.2.3-9
expect_pass "latest-release: other versions and signature tags are ignored" \
  latest v1.2.3 v1.2.3-2 v1.2.4-7 v1.2.3-2 sha256-abc v1.2.3-rc1 latest
expect_pass "latest-release: nothing published prints nothing" latest v1.2.3 "" v1.2.2-1 ""
# --any: the newest release of any version, the one an upgrade starts from (T.2 step 2)
expect_pass "latest-release --any: the newest version wins, by version order, not text order" \
  latest --any v1.10.0-1 v1.9.0-7 v1.10.0-1 v1.2.0-3 sha256-abc latest
expect_pass "latest-release --any: within a version, the highest release" latest --any v2.0.0-11 v2.0.0-9 v2.0.0-11 v2.0.0-2
expect_pass "latest-release --any: a pre-release version is a version too" latest --any v2.0.0-beta.3-2 v2.0.0-beta.3-2 sha256-x.sig
expect_pass "latest-release --any: nothing published prints nothing" latest --any "" sha256-abc latest
# Snapshot names (ADR-002 rev 25, story R.2) sort after their base release,
# by UTC date, then by the same-day count, and before the next release; a
# snapshot with no base (0.0.0) before any release. Checked with GNU sort 8.32
# and 9.4 and Apple's sort on 2026-12-21; CI runs GNU.
SNAPS="v1.4.1-1 v1.4.0_git20261216.0abc123-1 v1.4.0_git20261215_10.0abc123-1 v1.4.0_git20261215.ea27121-2 v1.4.0-2 v1.4.0_git20261215_2.fabc123-1 v1.4.0-1 v0.0.0_git20200101.abcdef1-1 v1.4.0_git20261215.ea27121-1 v0.1.0-1"
SNAPS_SORTED="v0.0.0_git20200101.abcdef1-1 v0.1.0-1 v1.4.0-1 v1.4.0-2 v1.4.0_git20261215.ea27121-1 v1.4.0_git20261215.ea27121-2 v1.4.0_git20261215_2.fabc123-1 v1.4.0_git20261215_10.0abc123-1 v1.4.0_git20261216.0abc123-1 v1.4.1-1"
# shellcheck disable=SC2086 # SNAPS is a list of tags
expect_pass "latest-release --any: a release after its snapshots wins" latest --any v1.4.1-1 $SNAPS
SNAPS_NO_141="v1.4.0_git20261216.0abc123-1 v1.4.0_git20261215_10.0abc123-1 v1.4.0_git20261215.ea27121-2 v1.4.0-2 v1.4.0_git20261215_2.fabc123-1 v1.4.0-1 v0.0.0_git20200101.abcdef1-1 v1.4.0_git20261215.ea27121-1 v0.1.0-1"
SNAPS_ONE_DAY="v1.4.0_git20261215_10.0abc123-1 v1.4.0_git20261215.ea27121-2 v1.4.0-2 v1.4.0_git20261215_2.fabc123-1 v1.4.0-1 v1.4.0_git20261215.ea27121-1"
# shellcheck disable=SC2086
expect_pass "latest-release --any: a snapshot of the next UTC day beats a same-day count, which beats the day's first pin" \
  latest --any v1.4.0_git20261216.0abc123-1 $SNAPS_NO_141
# shellcheck disable=SC2086
expect_pass "latest-release --any: within one UTC day, the higher count wins (_10 after _2), whatever the hashes" \
  latest --any v1.4.0_git20261215_10.0abc123-1 $SNAPS_ONE_DAY
expect_pass "latest-release --any: a snapshot is newer than its base release" \
  latest --any v1.4.0_git20261215.ea27121-1 v1.4.0-2 v1.4.0_git20261215.ea27121-1
expect_pass "latest-release --any: a snapshot with no base is older than any release" \
  latest --any v0.1.0-1 v0.0.0_git20200101.abcdef1-1 v0.1.0-1
expect_pass "latest-release: a snapshot's releases are its own, not its base release's" \
  latest v1.4.0 v1.4.0-2 v1.4.0-2 v1.4.0_git20261215.ea27121-7
expect_pass "latest-release: the highest release of a snapshot" \
  latest v1.4.0_git20261215.ea27121 v1.4.0_git20261215.ea27121-2 v1.4.0-9 v1.4.0_git20261215.ea27121-2 v1.4.0_git20261215.ea27121-1
# --newest-first: every release tag, newest first (the catalogue site's order)
newest_first() { # <expected, space-separated> <tags...>
  local expected=$1 got
  shift
  got=$(printf '%s\n' "$@" | scripts/latest-release.sh --newest-first | tr '\n' ' ' | sed 's/ $//') || return 1
  [ "$got" = "$expected" ] || {
    echo "expected '$expected', got '$got'"
    return 1
  }
}
# shellcheck disable=SC2086
expect_pass "latest-release --newest-first: releases and snapshots in version order, newest first; other tags left out" \
  newest_first "$(printf '%s\n' $SNAPS_SORTED | awk '{ l[NR] = $0 } END { for (i = NR; i >= 1; i--) printf "%s%s", l[i], (i > 1 ? " " : "") }')" $SNAPS sha256-abc.sig latest
expect_pass "latest-release --newest-first: a version that does not start with a digit is kept (kms-aws-v0.1.1-2)" \
  newest_first "kms-aws-v0.1.1-2 kms-aws-v0.1.1-1" kms-aws-v0.1.1-1 kms-aws-v0.1.1-2

# scan-findings.sh: trivy's report as one line per finding
findings() { scripts/scan-findings.sh "$1"; }
finding_is() { findings "$RS/trivy.json" | jq -ec "select(.id == \"$1\") | $2" >/dev/null; }
expect_pass "scan-findings: every finding becomes a line" \
  bash -c "[ \"\$(scripts/scan-findings.sh '$RS/trivy.json' | wc -l | tr -d ' ')\" = 5 ]"
expect_pass "scan-findings: a UBI package is class os" finding_is CVE-2026-0001 '.class == "os" and .pkg == "openssl-libs" and .severity == "HIGH"'
expect_pass "scan-findings: a Go module is class gomod" finding_is CVE-2026-0002 '.class == "gomod" and .installed == "v0.59.0" and .fixed == "0.60.0"'
expect_pass "scan-findings: Go itself is class stdlib" finding_is CVE-2026-0005 '.class == "stdlib"'
expect_pass "scan-findings: a clean report gives nothing" bash -c "[ -z \"\$(scripts/scan-findings.sh '$RS/trivy-clean.json')\" ]"
expect_fail "scan-findings: a file that is not a trivy report fails" "" bash -c "echo '{}' > '$RT/bad.json'; scripts/scan-findings.sh '$RT/bad.json'"

# fix-targets.sh: which Go modules to bump, and to what
scripts/scan-findings.sh "$RS/trivy.json" >"$RT/findings.jsonl" 2>/dev/null
targets() { scripts/fix-targets.sh "$RT/findings.jsonl" | tr '\n' ' '; }
expect_pass "fix-targets: one line per module, at its highest fixed version" \
  bash -c "[ \"\$(scripts/fix-targets.sh '$RT/findings.jsonl' | tr '\n' ' ')\" = 'github.com/go-jose/go-jose/v4@v4.1.6 golang.org/x/net@v0.62.0 ' ]"
expect_pass "fix-targets: a fix in another major version is not chosen" \
  bash -c "! scripts/fix-targets.sh '$RT/findings.jsonl' | grep -q 'v5\.'"
expect_pass "fix-targets: OS packages and Go itself are not module targets" \
  bash -c "! scripts/fix-targets.sh '$RT/findings.jsonl' | grep -qE 'openssl|stdlib'"

# report-findings.sh: one issue per image, against a stub gh
cat >"$RT/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
# Keep what an issue's text would have been, so a test can read it.
prev=""
for arg in "$@"; do
  [ "$prev" = "--body-file" ] && cp "$arg" "$GH_LOG.body"
  prev=$arg
done
case "$1 $2" in
  "issue list") printf '%s' "$STUB_OPEN_ISSUE" ;;
  "issue create") echo "https://github.com/x/y/issues/7" ;;
  api\ *) [ "${STUB_API_FAIL:-}" = 1 ] && exit 1; printf '%s\n' "${STUB_HAS_PAGES:-}" ;;
esac
exit 0
STUB
chmod +x "$RT/bin/gh"
report() { # <open issue number or empty> <findings file>
  : >"$RT/gh.log"
  GH_LOG="$RT/gh.log" STUB_OPEN_ISSUE=$1 PATH="$RT/bin:$PATH" \
    scripts/report-findings.sh example v1.2.3-4 "$2" >/dev/null 2>&1
}
gh_did() { grep -q -- "$1" "$RT/gh.log"; }
: >"$RT/none.jsonl"
report "" "$RT/findings.jsonl"
expect_pass "report-findings: findings and no open issue: opens one" gh_did "^issue create"
expect_pass "report-findings: the issue is labelled so it can be found again" gh_did "vulnerability"
report 7 "$RT/findings.jsonl"
expect_pass "report-findings: findings and an open issue: updates it" gh_did "^issue edit 7"
expect_pass "report-findings: and does not open a second one" bash -c "! grep -q '^issue create' '$RT/gh.log'"
report 7 "$RT/none.jsonl"
expect_pass "report-findings: no findings and an open issue: closes it" gh_did "^issue close 7"
report "" "$RT/none.jsonl"
expect_pass "report-findings: no findings and no issue: does nothing" \
  bash -c "! grep -qE '^issue (create|edit|close)' '$RT/gh.log'"

# report-test.sh (ADR-010 layer 7, story T.1): one issue per image whose
# published release no longer passes its own tests, against the same stub gh.
retest_report() { # <open issue number or empty> <passed|failed>
  : >"$RT/gh.log"
  printf 'FAIL - the image starts but does not do its job\n' >"$RT/test.log"
  GH_LOG="$RT/gh.log" STUB_OPEN_ISSUE=$1 PATH="$RT/bin:$PATH" \
    scripts/report-test.sh example v1.2.3-4 "$2" "$RT/test.log" >/dev/null 2>&1
}
retest_report "" failed
expect_pass "report-test: a failure and no open issue: opens one" gh_did "^issue create"
expect_pass "report-test: the issue is labelled so it can be found again" gh_did "functional-test"
expect_pass "report-test: the issue carries the test's own output" \
  grep -q "the image starts but does not do its job" "$RT/gh.log.body"
expect_pass "report-test: and names the published tag" grep -q "example:v1.2.3-4" "$RT/gh.log.body"
retest_report 7 failed
expect_pass "report-test: a failure and an open issue: updates it" gh_did "^issue edit 7"
expect_pass "report-test: and does not open a second one" bash -c "! grep -q '^issue create' '$RT/gh.log'"
retest_report 7 passed
expect_pass "report-test: a pass and an open issue: closes it" gh_did "^issue close 7"
retest_report "" passed
expect_pass "report-test: a pass and no issue: does nothing" \
  bash -c "! grep -qE '^issue (create|edit|close)' '$RT/gh.log'"
retest_report 7 infrastructure
expect_pass "report-test: infrastructure (SA-10522): an open issue is left alone, neither updated nor closed" \
  bash -c "! grep -qE '^issue (create|edit|close)' '$RT/gh.log'"
retest_report "" infrastructure
expect_pass "report-test: infrastructure (SA-10522): no issue is opened" \
  bash -c "! grep -qE '^issue (create|edit|close)' '$RT/gh.log'"
expect_pass "retest.yaml: an image the outage kept from being tested is reported apart from one that fails (SA-10522)" \
  bash -c "grep -q 'infrastructure' .github/workflows/retest.yaml"
expect_fail "report-test: a result that is neither passed nor failed is refused" "passed or failed" \
  env GH_LOG="$RT/gh.log" PATH="$RT/bin:$PATH" scripts/report-test.sh example v1.2.3-4 maybe "$RT/test.log"

# check-pages.sh: GitHub Pages was switched off twice (2026-12-04, 2026-12-06)
# and nobody noticed for a day. The daily site run checks it and keeps one
# issue open while it is off (Jira SA-9929), against the same stub gh.
pages() { # <has_pages: true|false|""> <open issue number or empty> [api fails: 1]
  : >"$RT/gh.log"
  GH_LOG="$RT/gh.log" STUB_HAS_PAGES=$1 STUB_OPEN_ISSUE=$2 STUB_API_FAIL=${3:-} PATH="$RT/bin:$PATH" \
    scripts/check-pages.sh stakater/hardened-images >/dev/null 2>&1
}
expect_fail "check-pages: Pages off and no open issue: fails" "" pages false ""
expect_pass "check-pages: and opens one issue" gh_did "^issue create"
expect_pass "check-pages: the issue says how to switch it back on" grep -q "settings/pages" "$RT/gh.log.body"
pages false 7 || true
expect_pass "check-pages: Pages off and an open issue: updates it, no second one" \
  bash -c "grep -q '^issue edit 7' '$RT/gh.log' && ! grep -q '^issue create' '$RT/gh.log'"
expect_pass "check-pages: Pages on: passes" pages true ""
pages true 7
expect_pass "check-pages: Pages back on closes the issue" gh_did "^issue close 7"
expect_fail "check-pages: the setting cannot be read: fails, never passes" "" pages "" "" 1
# Level 2's daily re-test keeps its own issue per image: kind and OpenShift
# can fail apart.
report_openshift() {
  : >"$RT/gh.log"
  GH_LOG="$RT/gh.log" STUB_OPEN_ISSUE="" PATH="$RT/bin:$PATH" \
    scripts/report-test.sh example v1.2.3-4 failed "$RT/test.log" openshift >/dev/null 2>&1 || return 1
  grep -q '^issue create --title Published example fails on OpenShift ' "$RT/gh.log"
}
expect_pass "report-test: an OpenShift failure gets its own issue, titled for OpenShift" report_openshift
expect_fail "report-test: an unknown platform is refused" "platform" \
  env GH_LOG="$RT/gh.log" PATH="$RT/bin:$PATH" scripts/report-test.sh example v1.2.3-4 failed "$RT/test.log" kind

# bats.sh's TAP conversion: a skipped case is shown, and never a pass.
tap_is() { # <tap> <expected lines>
  local got
  got=$(printf '%b' "$1" | FILE=--tap-lines scripts/bats.sh --tap-lines)
  [ "$got" = "$(printf '%b' "$2")" ] || {
    echo "got: $got"
    return 1
  }
}
expect_pass "bats: a passed case is ok, a failed one FAIL" tap_is 'ok 1 a # in 5 ms\nnot ok 2 b\n' 'ok   - a\nFAIL - b'
expect_pass "bats: a skipped case is skip, with its reason, never ok" tap_is 'ok 3 c # skip not OpenShift\n' 'skip - c (not OpenShift)'

# The OpenShift runner's RBAC (deploy/openshift-runner/rbac.yaml), applied by
# the cluster's owners. ADR-007 rev 6: on the dedicated test cluster the
# runner is cluster-admin, and nothing else is: the runner's ServiceAccount
# and one ClusterRoleBinding of it, and only it, to cluster-admin.
runner_rbac() { # <file>
  local f=$1 json bad=0
  json=$("${ENGINE:-docker}" run --rm -i "$(grep '^YQ_IMAGE=' tools.env | cut -d= -f2-)" -o=json -I=0 '.' <"$f" | jq -s 'map(select(. != null))') || {
    echo "$f: not YAML"
    return 1
  }
  if jq -e '[.[] | select(.kind != "ServiceAccount" and .kind != "ClusterRoleBinding")] | length > 0' <<<"$json" >/dev/null; then
    echo "$f: a kind other than the runner's ServiceAccount and its ClusterRoleBinding"
    bad=1
  fi
  if jq -e '[.[] | select(.kind == "ClusterRoleBinding")] | length != 1' <<<"$json" >/dev/null; then
    echo "$f: not exactly one ClusterRoleBinding"
    bad=1
  fi
  # Anyone else bound to cluster-admin (a group, a user, another account)
  # would control the cluster from outside the runner.
  if jq -e '[.[] | select(.kind == "ClusterRoleBinding") | (.subjects // [])[]
      | select(.kind != "ServiceAccount" or .name != "hardened-images-runner" or .namespace != "stakater-actions-runner-controller")] | length > 0' <<<"$json" >/dev/null; then
    echo "$f: binds someone other than the runner's ServiceAccount"
    bad=1
  fi
  if jq -e '[.[] | select(.kind == "ClusterRoleBinding") | select(.roleRef.kind != "ClusterRole" or .roleRef.name != "cluster-admin")] | length > 0' <<<"$json" >/dev/null; then
    echo "$f: a binding to something other than cluster-admin (ADR-007 rev 6)"
    bad=1
  fi
  if ! grep -q 'ADR-007 rev 6' "$f" || ! grep -q 'idle' "$f"; then
    echo "$f: the header must cite ADR-007 rev 6 and say it is applied only when the runner is idle"
    bad=1
  fi
  return $bad
}
expect_pass "openshift-runner RBAC: the runner, and only it, is cluster-admin (ADR-007 rev 6)" runner_rbac deploy/openshift-runner/rbac.yaml
expect_fail "openshift-runner RBAC: a ClusterRole or any other kind is rejected" "a kind other" runner_rbac "$FIX/bad/openshift-runner-rbac.yaml"
expect_fail "openshift-runner RBAC: more than one binding is rejected" "exactly one" runner_rbac "$FIX/bad/openshift-runner-rbac.yaml"
expect_fail "openshift-runner RBAC: binding a group or another account is rejected" "someone other" runner_rbac "$FIX/bad/openshift-runner-rbac.yaml"
expect_fail "openshift-runner RBAC: a binding to another role is rejected" "other than cluster-admin" runner_rbac "$FIX/bad/openshift-runner-rbac.yaml"
expect_fail "openshift-runner RBAC: a header without the decision is rejected" "ADR-007 rev 6" runner_rbac "$FIX/bad/openshift-runner-rbac.yaml"

# test-result.sh (ADR-010 layer 8, story T.1 step 7): what was tested, as an
# in-toto test-result predicate, from the logs the tests leave behind.
TR="$TMP/test-result"
tr_case() { # <case>: an image dir and an evidence dir with passing logs
  local dir="$TR/$1"
  rm -rf "$dir" && mkdir -p "$dir/images/example/functional" "$dir/evidence"
  cp "$FIX/image-good/image.yaml" "$dir/images/example/image.yaml"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$dir/images/example/functional/test.sh"
  printf 'ok   - labels follow ADR-009\nok   - runs as non-root (USER 1001)\n\ntest-image: x passed\n' >"$dir/evidence/test-image.txt"
  printf 'ok   - pod is Ready (UID 1000680000, read-only root filesystem, no capabilities, no route to the internet)\n--- functional test: images/example/functional/test.sh\nok   - control: nothing before\nok   - it does its job\nok   - functional test passed\nok   - asked to stop, it stopped within 15s (2s)\nsmoke-test: example works and does its job\n' >"$dir/evidence/smoke.txt"
  echo "$dir"
}
tr_run() { scripts/test-result.sh "$1/images/example" "$1/evidence" https://example.test/run/1; }
trq() { jq -e "$2" "$1/evidence/test-result.json" >/dev/null; }
d=$(tr_case good)
expect_pass "test-result: writes the predicate" tr_run "$d"
expect_pass "test-result: the result is PASSED" trq "$d" '.result == "PASSED"'
expect_pass "test-result: every passed check is named, from both logs" \
  trq "$d" '(.passedTests | index("test-image: runs as non-root (USER 1001)")) and (.passedTests | index("smoke: it does its job"))'
expect_pass "test-result: nothing failed and nothing is invented" trq "$d" '(.failedTests == []) and (.passedTests | length == 7)'
expect_pass "test-result: it says where the run can be read" trq "$d" '.url == "https://example.test/run/1"'
expect_pass "test-result: it names what the tests were, with checksums" \
  trq "$d" '[.configuration[] | select(.name == "images/example/functional/test.sh") | .digest.sha256 | test("^[a-f0-9]{64}$")] == [true]'
expect_pass "test-result: without a platform file, the platform is unknown" trq "$d" '."x-stakater-platform".platform == "unknown"'
d=$(tr_case bats) && printf '@test "x" { true; }\n' >"$d/images/example/functional/test.bats" &&
  printf '{"platform":"kind","kubernetes-version":"v1.36.4"}' >"$d/evidence/platform.json"
expect_pass "test-result: a bats test's cases file is named with its checksum (T.2)" \
  bash -c "scripts/test-result.sh '$d/images/example' '$d/evidence' >/dev/null && jq -e '[.configuration[].name] | index(\"images/example/functional/test.bats\")' '$d/evidence/test-result.json' >/dev/null"
expect_pass "test-result: it says the platform it ran on (T.2 step 6)" \
  trq "$d" '."x-stakater-platform".platform == "kind" and ."x-stakater-platform"."kubernetes-version" == "v1.36.4"'
d=$(tr_case waived) && rm -rf "$d/images/example/functional" && awk '{ print } /^  command: \["--help"\]/ { print "  functionalWaiver:"; print "    reason: needs two peers"; print "    until: 2026-12-20" }' "$d/images/example/image.yaml" >"$d/x" && mv "$d/x" "$d/images/example/image.yaml"
expect_pass "test-result: an image under a waiver still gets a predicate" tr_run "$d"
expect_pass "test-result: and the result says WARNED, naming the waiver" \
  trq "$d" '(.result == "WARNED") and (.warnedTests | length == 1) and (.warnedTests[0] | test("needs two peers"))'
d=$(tr_case parity-lag) && printf "WARN - parity: compared with upstream's example.com/example:1.2.2, not 1.2.3: upstream has not published 1.2.3 yet\n" >>"$d/evidence/test-image.txt"
expect_pass "test-result: a check that warns (parity with an earlier upstream image, SA-10738) gets a predicate" tr_run "$d"
expect_pass "test-result: and the result says WARNED, naming what it compared with" \
  trq "$d" '(.result == "WARNED") and (.warnedTests == ["test-image: parity: compared with upstream'"'"'s example.com/example:1.2.2, not 1.2.3: upstream has not published 1.2.3 yet"])'
d=$(tr_case failing) && printf 'FAIL - it does not do its job\n' >>"$d/evidence/smoke.txt"
expect_fail "test-result: a log with a failure in it gives no predicate" "failed" tr_run "$d"
d=$(tr_case nolog) && rm "$d/evidence/smoke.txt"
expect_fail "test-result: a missing log gives no predicate" "smoke.txt" tr_run "$d"
d=$(tr_case empty) && : >"$d/evidence/test-image.txt"
expect_fail "test-result: a log with no passed check gives no predicate" "no passed" tr_run "$d"

# bump-base.sh: the UBI base digest, against a stub engine that reports NEW
OLD_D=sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
NEW_D=sha256:9999999999999999999999999999999999999999999999999999999999999999
bump() { # <digest the registry reports>
  local dir="$RT/bump/image-good"
  rm -rf "${RT:?}/bump" && mkdir -p "$dir" && cp "$FIX/image-good/Containerfile" "$dir/"
  STUB_OUT=$1 STUB_RC=0 ENGINE="$STUB_ENGINE" REGISTRY_AUTH_FILE=/nonexistent scripts/bump-base.sh "$dir"
}
expect_pass "bump-base: a newer base digest is written into the Containerfile" \
  bash -c "$(declare -f bump); RT='$RT' FIX='$FIX' STUB_ENGINE='$STUB_ENGINE'; bump '$NEW_D' >/dev/null && grep -q '^ARG BASE_TAG=latest@$NEW_D\$' '$RT/bump/image-good/Containerfile'"
expect_pass "bump-base: it says the base changed" bash -c "$(declare -f bump); RT='$RT' FIX='$FIX' STUB_ENGINE='$STUB_ENGINE'; bump '$NEW_D' | grep -q 'changed=true'"
expect_pass "bump-base: an unchanged digest changes nothing" bash -c "$(declare -f bump); RT='$RT' FIX='$FIX' STUB_ENGINE='$STUB_ENGINE'; bump '$OLD_D' | grep -q 'changed=false'"
expect_fail "bump-base: an answer that is not a digest fails" "digest" bash -c "$(declare -f bump); RT='$RT' FIX='$FIX' STUB_ENGINE='$STUB_ENGINE'; bump 'oops'"

# rpm-lock.sh and bump-base.sh with a lock (story U.1, ADR-003 decision 15).
# A stub engine: a run that mounts /out is the generator, which writes a lock
# there unless GEN_FAIL is set; any other run is crane and prints STUB_OUT.
LOCK_ENGINE="$TMP/lock-engine"
cat >"$LOCK_ENGINE" <<'STUB'
#!/usr/bin/env bash
out=
for a in "$@"; do case "$a" in *:/out) out=${a%:/out} ;; esac; done
if [ -n "$out" ]; then
  [ -n "${GEN_FAIL:-}" ] && exit 1
  printf -- '---\nlockfileVersion: 1\nlockfileVendor: redhat\n# from the stub generator\n' >"$out/rpms.lock.yaml"
  exit 0
fi
printf '%s\n' "$STUB_OUT"
STUB
chmod +x "$LOCK_ENGINE"
lock_dir() { # <case>: the rpm fixture, as an image directory
  local dir="$TMP/rpm-lock/$1/rpm"
  rm -rf "$dir" && mkdir -p "$dir" && cp "$FIX/rpm/Containerfile" "$FIX/rpm/rpms.in.yaml" "$FIX/rpm/rpms.lock.yaml" "$dir/"
  echo "$dir"
}
rpm_lock_writes_header() {
  local dir
  dir=$(lock_dir header)
  ENGINE="$LOCK_ENGINE" scripts/rpm-lock.sh "$dir" >/dev/null || return 1
  grep -qx "# base: registry.access.redhat.com/ubi9/ubi-minimal:latest@$RPM_BASE_D" "$dir/rpms.lock.yaml" &&
    grep -qx "# generator: rpm-lockfile-prototype $(sed -n 's/^RPM_LOCKFILE_VERSION=//p' tools.env)" "$dir/rpms.lock.yaml" &&
    grep -qx '# from the stub generator' "$dir/rpms.lock.yaml"
}
expect_pass "rpm-lock: the lock is the generator's output under a header naming the Containerfile's base and the generator" rpm_lock_writes_header
rpm_lock_gen_fails() { GEN_FAIL=1 ENGINE="$LOCK_ENGINE" scripts/rpm-lock.sh "$(lock_dir genfail)"; }
expect_fail "rpm-lock: a generator that fails writes no lock and fails" "no lockfile|generator" rpm_lock_gen_fails
rpm_lock_keeps_old_on_failure() {
  local dir
  dir=$(lock_dir keep)
  GEN_FAIL=1 ENGINE="$LOCK_ENGINE" scripts/rpm-lock.sh "$dir" >/dev/null 2>&1
  cmp -s "$dir/rpms.lock.yaml" "$FIX/rpm/rpms.lock.yaml"
}
expect_pass "rpm-lock: a failed run leaves the old lock as it was" rpm_lock_keeps_old_on_failure
rpm_lock_no_input() { local dir; dir=$(lock_dir noinput) && rm "$dir/rpms.in.yaml" && ENGINE="$LOCK_ENGINE" scripts/rpm-lock.sh "$dir"; }
expect_fail "rpm-lock: an image without rpms.in.yaml fails" "rpms.in.yaml" rpm_lock_no_input
rpm_lock_unpinned_base() { local dir; dir=$(lock_dir unpinned) && rpm_sed "$dir/Containerfile" 's#^ARG BASE_TAG=.*#ARG BASE_TAG=latest#' && ENGINE="$LOCK_ENGINE" scripts/rpm-lock.sh "$dir"; }
expect_fail "rpm-lock: a base not pinned by digest fails" "digest" rpm_lock_unpinned_base
bump_locked() { # <case> <digest the registry reports> [GEN_FAIL]
  local dir
  dir=$(lock_dir "$1")
  GEN_FAIL=${3:-} STUB_OUT=$2 ENGINE="$LOCK_ENGINE" REGISTRY_AUTH_FILE=/nonexistent scripts/bump-base.sh "$dir"
}
bump_locked_relocks() {
  local out
  out=$(bump_locked moved "$NEW_D") || return 1
  grep -qx 'changed=true' <<<"$out" &&
    grep -qx "# base: registry.access.redhat.com/ubi9/ubi-minimal:latest@$NEW_D" "$TMP/rpm-lock/moved/rpm/rpms.lock.yaml"
}
expect_pass "bump-base: an image with a lock is relocked against the new base, and changed=true" bump_locked_relocks
bump_locked_same_base() {
  local out
  out=$(bump_locked same "$RPM_BASE_D") || return 1
  grep -qx 'changed=true' <<<"$out" && grep -qx '# from the stub generator' "$TMP/rpm-lock/same/rpm/rpms.lock.yaml"
}
expect_pass "bump-base: an image with a lock is relocked even when the base did not move (a fixed RPM comes first)" bump_locked_same_base
bump_locked_gen_fails() { bump_locked genfail "$NEW_D" 1; }
expect_fail "bump-base: a relock that fails fails the bump" "rpm-lock" bump_locked_gen_fails

# lock-guard.sh rpm and the rpm-lock workflow (story U.2, SA-10521): the
# manual workflow that writes an image's lock on a GitHub runner and pushes it
# to the branch. The guards run before anything is pushed with a write token.
RLG="$TMP/rpm-lock-guard"
rlg_repo() { # a throwaway checkout with images/x/rpms.in.yaml and its lock committed
  rm -rf "$RLG" && mkdir -p "$RLG/images/x" &&
    printf 'packages: [git-core]\n' >"$RLG/images/x/rpms.in.yaml" &&
    printf '# lock\n' >"$RLG/images/x/rpms.lock.yaml" && printf 'FROM x\n' >"$RLG/images/x/Containerfile" &&
    git -C "$RLG" init -q && git -C "$RLG" add . &&
    git -C "$RLG" -c user.name=t -c user.email=t@t commit -q -m init
}
rlg_inputs() { rlg_repo && scripts/lock-guard.sh rpm inputs "$1" "$2" "${3:-refs/heads/main}" "$RLG"; }
expect_pass "rpm-lock-guard inputs: an image with rpms.in.yaml and a feature branch, dispatched from main, pass" rlg_inputs x feat/x
expect_fail "rpm-lock-guard inputs: main is refused" "main" rlg_inputs x main
expect_fail "rpm-lock-guard inputs: an auto/* branch is refused" "auto/" rlg_inputs x auto/fix-x
expect_fail "rpm-lock-guard inputs: a branch name with .. is refused" "branch" rlg_inputs x 'feat/../main'
expect_fail "rpm-lock-guard inputs: a branch name starting with - is refused" "branch" rlg_inputs x '-f'
expect_fail "rpm-lock-guard inputs: an image name with capitals or _ is refused" "image" rlg_inputs Bad_Name feat/x
expect_fail "rpm-lock-guard inputs: an image name with a path is refused" "image" rlg_inputs ../x feat/x
expect_fail "rpm-lock-guard inputs: an image with no rpms.in.yaml is refused" "rpms.in.yaml" rlg_inputs y feat/x
expect_fail "rpm-lock-guard inputs: a run dispatched from a branch, not main, is refused" "refs/heads/main" rlg_inputs x feat/x refs/heads/feat/x
rlg_changes() { # <what to do in the checkout>: then run the changes guard
  rlg_repo && (cd "$RLG" && eval "$1") && scripts/lock-guard.sh rpm changes x "$RLG"
}
expect_pass "rpm-lock-guard changes: only the lock changed says changed=true" \
  bash -c "$(declare -f rlg_repo rlg_changes); RLG='$RLG'; rlg_changes 'echo new >>images/x/rpms.lock.yaml' | grep -qx changed=true"
expect_pass "rpm-lock-guard changes: a new, untracked lock says changed=true" \
  bash -c "$(declare -f rlg_repo rlg_changes); RLG='$RLG'; rlg_changes 'git rm -q --cached images/x/rpms.lock.yaml && git -c user.name=t -c user.email=t@t commit -q -m drop' | grep -qx changed=true"
expect_pass "rpm-lock-guard changes: nothing changed says changed=false" \
  bash -c "$(declare -f rlg_repo rlg_changes); RLG='$RLG'; rlg_changes ':' | grep -qx changed=false"
expect_fail "rpm-lock-guard changes: another file changed fails and names it" "images/x/Containerfile" \
  rlg_changes 'echo y >>images/x/rpms.lock.yaml && echo z >>images/x/Containerfile'
expect_fail "rpm-lock-guard changes: an untracked other file fails and names it" "tools.env" rlg_changes 'echo y >tools.env'
expect_fail "rpm-lock-guard changes: a missing lock fails" "no lockfile|rpms.lock.yaml" rlg_changes 'rm images/x/rpms.lock.yaml'
expect_fail "rpm-lock-guard changes: an empty lock fails" "no lockfile|empty" rlg_changes ': >images/x/rpms.lock.yaml'
expect_fail "rpm-lock-guard: an unknown subcommand fails" "usage" scripts/lock-guard.sh rpm push x "$RLG"
# The workflow itself: dispatched by hand only; the job holds exactly
# contents: write and actions: write; it never forces a push; it calls both
# guards and rpm-lock.sh; the step that runs the generator holds no token;
# and it starts verify and images on the branch.
rpm_lock_workflow() { # [workflow file, kind, lock script]: pip-lock.yaml (story Y.1) is the same shape
  local f=${1:-.github/workflows/rpm-lock.yaml} kind=${2:-rpm} script=${3:-rpm-lock.sh} triggers perms want
  [ -f "$f" ] || { echo "$f is missing"; return 1; }
  triggers=$(awk '/^on:/ { on = 1; next } on && /^[^ #]/ { exit } on && /^  [a-z_]+:/ { print $1 }' "$f")
  [ "$triggers" = 'workflow_dispatch:' ] || { echo "triggers: $triggers"; return 1; }
  perms=$(awk '/^jobs:/ { j = 1 } j && /^    permissions:/ { p = 1; next } p && /^      [a-z-]+:/ { print $1, $2; next } p { p = 0 }' "$f" | sort | paste -sd, -)
  [ "$perms" = 'actions: write,contents: write' ] || { echo "job permissions: $perms"; return 1; }
  ! grep -qE -- '--force|-f[[:space:]]+https|\+HEAD:' "$f" || { echo "a forced push"; return 1; }
  for want in "scripts/lock-guard.sh $kind inputs" "scripts/lock-guard.sh $kind changes" "scripts/$script" \
    "gh workflow run verify --ref \"\$BRANCH\"" "gh workflow run images --ref \"\$BRANCH\""; do
    grep -qF -- "$want" "$f" || { echo "it does not run: $want"; return 1; }
  done
  # Steps start at '      - '; the step whose command runs the generator
  # names no token.
  awk -v script="$script" '/^    steps:/ { on = 1; next } !on { next }
       /^      - / { if (gen && s ~ /token|GH_TOKEN|secrets\./) bad = 1; s = ""; gen = 0 }
       $0 ~ ("^ +(run: )?scripts/" script " ") { gen = 1 } { s = s "\n" $0 }
       END { if (gen && s ~ /token|GH_TOKEN|secrets\./) bad = 1; exit bad }' "$f" ||
    { echo "the step that runs $script holds a token"; return 1; }
}
expect_pass "rpm-lock workflow: by hand only, contents and actions write on the job, no forced push, both guards, no token where the generator runs, checks started" rpm_lock_workflow
expect_pass "pip-lock workflow (story Y.1): the same guards as rpm-lock, for pip-lock.sh" rpm_lock_workflow .github/workflows/pip-lock.yaml pip pip-lock.sh
# lock-guard.sh pip (story Y.1): build.python is the input; the two pip/
# files are the only ones that may change.
plg_repo() {
  rm -rf "$RLG" && mkdir -p "$RLG/images/x/pip" &&
    printf 'build:\n  python:\n    requires: [a==1]\n' >"$RLG/images/x/image.yaml" &&
    printf '# lock\n' >"$RLG/images/x/pip/requirements.txt" && printf '# lock\n' >"$RLG/images/x/pip/requirements-build.txt" &&
    git -C "$RLG" init -q && git -C "$RLG" add . && git -C "$RLG" -c user.name=t -c user.email=t@t commit -q -m init
}
plg_inputs() { plg_repo && scripts/lock-guard.sh pip inputs "$1" "$2" "${3:-refs/heads/main}" "$RLG"; }
expect_pass "lock-guard pip inputs: an image with build.python and a feature branch, dispatched from main, pass" plg_inputs x feat/x
expect_fail "lock-guard pip inputs: an image with no build.python is refused" "build.python" plg_inputs y feat/x
expect_fail "lock-guard pip inputs: main is refused" "main" plg_inputs x main
plg_changes() { plg_repo && (cd "$RLG" && eval "$1") && scripts/lock-guard.sh pip changes x "$RLG"; }
expect_pass "lock-guard pip changes: both lock files changed says changed=true" \
  bash -c "$(declare -f plg_repo plg_changes); RLG='$RLG'; plg_changes 'echo a >>images/x/pip/requirements.txt && echo b >>images/x/pip/requirements-build.txt' | grep -qx changed=true"
expect_fail "lock-guard pip changes: image.yaml changed too fails and names it" "images/x/image.yaml" \
  plg_changes 'echo a >>images/x/pip/requirements.txt && echo z >>images/x/image.yaml'
expect_fail "lock-guard pip changes: a missing build lock fails" "requirements-build.txt" plg_changes 'rm images/x/pip/requirements-build.txt'
expect_fail "lock-guard: an unknown kind fails" "usage" scripts/lock-guard.sh npm inputs x feat/x refs/heads/main "$RLG"

# update-deviations.sh: record the regenerated dependency patch in image.yaml
dev_image() {
  local dir="$RT/dev/image-good"
  rm -rf "${RT:?}/dev" && mkdir -p "$dir" && cp "$FIX/image-good/image.yaml" "$dir/"
  [ -z "${1:-}" ] || printf '%s\n' "$1" >>"$dir/image.yaml"
  echo "$dir"
}
dev_json() { scripts/yaml-to-json.sh "$1/image.yaml"; }
d=$(dev_image)
expect_pass "update-deviations: adds a deviation with the fixed IDs and the bumps" bash -c "
  scripts/update-deviations.sh '$d' 'CVE-2026-0002 CVE-2026-0003' 'golang.org/x/net v0.59.0 -> v0.62.0' >/dev/null &&
  scripts/yaml-to-json.sh '$d/image.yaml' | jq -e '.deviations | length == 1 and .[0].patch == \"patches/0001-bump-vulnerable-go-modules.patch\" and (.[0].fixes | sort) == [\"CVE-2026-0002\",\"CVE-2026-0003\"] and .[0].bumps == [\"golang.org/x/net v0.59.0 -> v0.62.0\"] and (.[0].reason | length) > 0' >/dev/null"
expect_pass "update-deviations: the rest of image.yaml is untouched" bash -c "
  scripts/yaml-to-json.sh '$d/image.yaml' | jq -e '.name == \"image-good\" and .upstream.version == \"v1.2.3\" and .smoke.port == 8080' >/dev/null && grep -q '# renovate: datasource=github-tags' '$d/image.yaml'"
expect_pass "update-deviations: the result still passes the image rules (with the patch present)" bash -c "
  cp '$FIX/image-good/Containerfile' '$d/' && cp -R '$FIX/image-good/functional' '$d/' && mkdir -p '$d/patches' && : > '$d/patches/0001-bump-vulnerable-go-modules.patch' && scripts/check-image.sh '$d' >/dev/null"
d=$(dev_image 'deviations:
  - patch: patches/0001-bump-vulnerable-go-modules.patch
    reason: earlier
    fixes: [CVE-2026-0001]
    bumps: ["example.com/old v1 -> v2"]
    upstreamPR: https://example.com/pr/1')
expect_pass "update-deviations: an existing entry keeps its fixed IDs and its upstream PR" bash -c "
  scripts/update-deviations.sh '$d' 'CVE-2026-0002' 'golang.org/x/net v0.59.0 -> v0.62.0' >/dev/null &&
  scripts/yaml-to-json.sh '$d/image.yaml' | jq -e '.deviations | length == 1 and (.[0].fixes | sort) == [\"CVE-2026-0001\",\"CVE-2026-0002\"] and .[0].upstreamPR == \"https://example.com/pr/1\" and .[0].bumps == [\"golang.org/x/net v0.59.0 -> v0.62.0\"]' >/dev/null"

# ------------------------------------------------------------ build runners
# ADR-007 rev 7 (story DX.5 step 3): the build runners are defined in the
# organisation's runner configuration, outside this repository. What this
# repository holds: the runner image (tools/build-runner), the pilot, and
# .github/build-runners.yaml, the label and the one maximum its checks use.
# The build runner image's kubectl is tools.env's (tools/build-runner).
runner_kubectl_pinned() {
  grep -qxF "FROM $(grep '^KUBECTL_IMAGE=' tools.env | cut -d= -f2-) AS kubectl" tools/build-runner/Containerfile
}
expect_pass "build runners: the runner image's kubectl is tools.env's KUBECTL_IMAGE" runner_kubectl_pinned
# .github/openshift-runners.yaml: how many OpenShift jobs run at once (story
# P.2l). Every matrix on the openshift-smoke label runs at most maxParallel.
OS_MAX=$(sed -n 's/^maxParallel:[[:space:]]*\([0-9][0-9]*\)[[:space:]]*$/\1/p' .github/openshift-runners.yaml)
expect_pass "openshift runners: maxParallel is set once, in .github/openshift-runners.yaml" test -n "$OS_MAX"
openshift_caps() { # <workflow>...
  awk -v max="$OS_MAX" '
    function flush() { if (os && matrix && cap + 0 > max + 0) { print FILENAME ": job " job " runs on openshift-smoke with max-parallel " cap " (at most maxParallel, " max ")"; bad = 1 } }
    /^  [A-Za-z0-9_-]+:/ { flush(); job = $1; sub(/:$/, "", job); os = matrix = 0; cap = 1 }
    /^    runs-on:.*openshift-smoke/ { os = 1 }
    /^[[:space:]]*matrix:/ { matrix = 1 }
    /^[[:space:]]*max-parallel:/ { cap = $2 }
    END { flush(); exit bad }' "$@"
}
expect_pass "openshift runners: no OpenShift matrix runs more than maxParallel at once" openshift_caps "${WORKFLOW_FILES[@]}"
printf 'jobs:\n  o:\n    runs-on: [self-hosted, openshift-smoke]\n    strategy:\n      max-parallel: 99\n      matrix:\n        x: [1]\n' >"$TMP/os-overcap.yaml"
expect_fail "openshift runners: ... one wider is refused" "max-parallel 99" openshift_caps "$TMP/os-overcap.yaml"
# The one place maxRunners is set in this repository.
BR_MAX=$(sed -n 's/^maxRunners:[[:space:]]*\([0-9][0-9]*\)[[:space:]]*$/\1/p' .github/build-runners.yaml)

# "No secrets on our runners" (ADR-007 rev 7): a job on hardened-images-build
# runs a pull request's code on our hardware, so it never has an id-token,
# never reads a secrets.* value and never logs in to a registry. The label
# appears only in a runs-on line, so a matrix cannot hide a job there; and
# every matrix there runs at most maxRunners jobs at once.
build_label_jobs() { # <workflow>...
  awk -v max="$BR_MAX" '
    function flush() {
      if (job == "" || !ours) return
      if (idt) { print FILENAME ": job " job " runs on hardened-images-build with id-token: write"; bad = 1 }
      if (sec) { print FILENAME ": job " job " runs on hardened-images-build and reads a secret"; bad = 1 }
      if (login) { print FILENAME ": job " job " runs on hardened-images-build and logs in to a registry"; bad = 1 }
      if (matrix && (cap == "" || cap + 0 > max + 0)) { print FILENAME ": job " job " runs on hardened-images-build with max-parallel " (cap == "" ? "unset" : cap) " (at most maxRunners, " max ")"; bad = 1 }
    }
    FNR == 1 { flush(); job = ""; injobs = 0; toplevel_idt = 0 }
    /^[[:space:]]*#/ { next }
    /^permissions:/ { top = 1; next }
    top && /^[^ ]/ { top = 0 }
    top && /id-token:[[:space:]]*write/ { toplevel_idt = 1 }
    /^jobs:/ { injobs = 1; next }
    injobs && /^  [A-Za-z0-9_-]+:/ {
      flush(); job = $1; sub(/:$/, "", job)
      ours = 0; idt = toplevel_idt; sec = 0; login = 0; matrix = 0; cap = ""; next
    }
    injobs && job != "" {
      if ($0 ~ /hardened-images-build([^-a-z]|$)/) {
        if ($0 ~ /^    runs-on:/) ours = 1
        else { print FILENAME ":" FNR ": the label hardened-images-build outside a runs-on line"; bad = 1 }
      }
      if ($0 ~ /id-token:[[:space:]]*write/) idt = 1
      if ($0 ~ /secrets\./ || $0 ~ /secrets:[[:space:]]*inherit/) sec = 1
      if ($0 ~ /(docker|podman|buildah|skopeo|oras|cosign) login|crane auth login|helm registry login|stakater\/actions\/docker-login@/) login = 1
      if ($0 ~ /^[[:space:]]*max-parallel:/) cap = $2
      if ($0 ~ /^[[:space:]]*matrix:/) matrix = 1
    }
    END { flush(); exit bad }' "$@"
}
expect_pass "build runners: maxRunners is set once, in .github/build-runners.yaml" test -n "$BR_MAX"
expect_pass "build runners: the label in .github/build-runners.yaml is the one the checks look for" grep -qx 'label: hardened-images-build' .github/build-runners.yaml
expect_pass "no secrets on our runners: no job on hardened-images-build has an id-token, a secret or a registry login, and no matrix there is wider than maxRunners" \
  build_label_jobs "${WORKFLOW_FILES[@]}"
expect_pass "no secrets on our runners: the pilot runs jobs on hardened-images-build" \
  grep -qE '^    runs-on: hardened-images-build$' .github/workflows/runner-pilot.yaml
expect_fail "no secrets on our runners: a job there with id-token: write is rejected" "id-token: write" build_label_jobs "$FIX/bad/workflows/build-runner.yaml"
expect_fail "no secrets on our runners: a job there that reads a secret is rejected" "reads a secret" build_label_jobs "$FIX/bad/workflows/build-runner.yaml"
expect_fail "no secrets on our runners: a job there that logs in to a registry is rejected" "logs in to a registry" build_label_jobs "$FIX/bad/workflows/build-runner.yaml"
expect_fail "no secrets on our runners: a matrix there wider than maxRunners is rejected" "max-parallel 9" build_label_jobs "$FIX/bad/workflows/build-runner.yaml"
expect_fail "no secrets on our runners: the label hidden in a matrix is rejected" "outside a runs-on line" build_label_jobs "$FIX/bad/workflows/build-runner.yaml"
printf 'name: x\non:\n  workflow_dispatch:\npermissions:\n  contents: read\n  id-token: write\njobs:\n  a:\n    runs-on: hardened-images-build\n    steps:\n      - run: true\n' >"$TMP/br-top-idt.yaml"
expect_fail "no secrets on our runners: an id-token granted at the top of the workflow is rejected" "id-token: write" build_label_jobs "$TMP/br-top-idt.yaml"
printf 'name: x\non:\n  workflow_dispatch:\npermissions:\n  contents: read\njobs:\n  a:\n    runs-on: ubuntu-24.04\n    permissions:\n      id-token: write\n    steps:\n      - run: echo secrets.X\n' >"$TMP/br-github.yaml"
expect_pass "no secrets on our runners: a job on GitHub's runners may still sign" build_label_jobs "$TMP/br-github.yaml"

# scripts/timed.sh (the pilot's step timings): one table row per step, and
# the step's own exit status.
expect_pass "timed: a passing step is recorded as ok, with its time" \
  bash -c "TIMED_OUT='$TMP/timed.md' scripts/timed.sh build -- true && grep -qE '^\| build \| [0-9]+ s \| ok \|$' '$TMP/timed.md'"
expect_fail "timed: a failing step keeps its exit status" "" env TIMED_OUT="$TMP/timed2.md" scripts/timed.sh scan -- sh -c 'exit 3'
expect_pass "timed: a failing step is recorded with its exit status" \
  bash -c "TIMED_OUT='$TMP/timed3.md' scripts/timed.sh scan -- sh -c 'exit 3'; [ \$? = 3 ] && grep -qF '| scan |' '$TMP/timed3.md' && grep -qF 'failed (exit 3)' '$TMP/timed3.md'"
expect_fail "timed: without -- and a command it refuses" "usage" scripts/timed.sh build true

# ------------------------------------------------- Python images (story Y.1)
# ADR-003 decision 19: a hashed pip lock in images/<name>/pip/, sdists only.
# pip-req-check.sh: the shape of one requirements file (rule 40 and the
# prefetch guard both run it; Hermeto alone would accept an unhashed file).
PIPF="$FIX/pip-rules"
H0=$(printf '%064d' 0)
prq() { # <case> <file content, printf format>: a requirements file
  mkdir -p "$TMP/prq" && printf '%b' "$2" >"$TMP/prq/$1.txt" && echo "$TMP/prq/$1.txt"
}
expect_pass "pip-req-check: the fixture's runtime and build locks pass" \
  bash -c "scripts/pip-req-check.sh '$PIPF/requirements.txt' && scripts/pip-req-check.sh '$PIPF/requirements-build.txt'"
expect_pass "pip-req-check: an https source archive with exactly one hash passes" \
  scripts/pip-req-check.sh "$(prq url "--require-hashes\ncramjam @ https://github.com/milesgranger/cramjam/archive/refs/tags/v2.14.0.tar.gz --hash=sha256:$H0\n")"
expect_pass "pip-req-check: extras and an environment marker pass" \
  scripts/pip-req-check.sh "$(prq marker "--require-hashes\nq[x]==1.0 ; python_version < \"3.13\" \\\\\n    --hash=sha256:$H0\n")"
expect_fail "pip-req-check: no --require-hashes first fails" "require-hashes" \
  scripts/pip-req-check.sh "$(prq nohashes "a==1 --hash=sha256:$H0\n")"
expect_fail "pip-req-check: a requirement with no --hash fails" "no --hash" \
  scripts/pip-req-check.sh "$(prq nohash "--require-hashes\na==1\n")"
expect_fail "pip-req-check: a requirement not pinned == fails" "pinned exactly" \
  scripts/pip-req-check.sh "$(prq range "--require-hashes\na>=1 --hash=sha256:$H0\n")"
expect_fail "pip-req-check: a git+ requirement fails" "VCS" \
  scripts/pip-req-check.sh "$(prq git "--require-hashes\ngit+https://example.com/a.git#egg=a --hash=sha256:$H0\n")"
for opt in '--index-url https://example.com/simple' '--extra-index-url https://example.com/simple' \
  '--trusted-host example.com' '--find-links https://example.com/' '-r other.txt'; do
  expect_fail "pip-req-check: an option line '${opt%% *}' fails" "option line" \
    scripts/pip-req-check.sh "$(prq "opt${opt%% *}" "--require-hashes\n$opt\na==1 --hash=sha256:$H0\n")"
done
expect_fail "pip-req-check: a direct reference with two hashes fails" "exactly one" \
  scripts/pip-req-check.sh "$(prq twourl "--require-hashes\na @ https://example.com/a.tar.gz --hash=sha256:$H0 --hash=sha256:$H0\n")"
expect_fail "pip-req-check: a plain-http direct reference fails" "https" \
  scripts/pip-req-check.sh "$(prq http "--require-hashes\na @ http://example.com/a.tar.gz --hash=sha256:$H0\n")"
expect_fail "pip-req-check: a short or non-sha256 hash fails" "sha256" \
  scripts/pip-req-check.sh "$(prq md5 "--require-hashes\na==1 --hash=md5:0123\n")"

# check-image rule 40, on the good fixture made a Python image: the build
# stage's Python named and pinned, build.python, the two files, and the
# kind: lockfile deviation naming them.
PY_REF='registry.access.redhat.com/ubi9/python-312:latest@sha256:9c7e6a5e42dd72a44fd29b143323507c53384488ec320d6414fefef4deb01b9c'
py_image() { # <case> [extra image.yaml build.python lines]: a Python image directory
  local dir
  dir=$(mutate "$1" Containerfile "1i\\
ARG PYTHON_REGISTRY=registry.access.redhat.com\\
ARG PYTHON_IMAGE=ubi9/python-312\\
ARG PYTHON_TAG=latest@sha256:9c7e6a5e42dd72a44fd29b143323507c53384488ec320d6414fefef4deb01b9c
")
  mkdir -p "$dir/pip" && cp "$PIPF/requirements.txt" "$PIPF/requirements-build.txt" "$dir/pip/"
  EXTRA="${2:-}" awk '{ print } /^  prefetch:/ {
    print "  python:"; print "    venv: /opt/image-good/venv"
    if (ENVIRON["EXTRA"] != "") print ENVIRON["EXTRA"]; else print "    requires: [\"markupsafe==3.0.3\"]" }' "$dir/image.yaml" >"$dir/y" && mv "$dir/y" "$dir/image.yaml"
  printf 'deviations:\n  - kind: lockfile\n    files: [pip/requirements.txt, pip/requirements-build.txt]\n    reason: upstream pins nothing; the lock is ours (scripts/pip-lock.sh)\n' >>"$dir/image.yaml"
  echo "$dir"
}
py_sed() { sed -i.bak -e "$2" "$1" && rm -f "$1.bak"; } # <file> <sed expression>
dir=$(py_image py-good)
expect_pass "check-image: a Python image with both hashed locks, build.python and its lockfile deviation passes rule 40" scripts/check-image.sh "$dir"
dir=$(py_image py-no-build) && rm "$dir/pip/requirements-build.txt"
expect_fail "check-image: pip/requirements.txt without requirements-build.txt fails rule 40" "rule 40:.*requirements-build.txt" scripts/check-image.sh "$dir"
dir=$(py_image py-no-runtime) && rm "$dir/pip/requirements.txt"
expect_fail "check-image: requirements-build.txt without requirements.txt fails rule 40" "rule 40:.*requirements.txt is missing" scripts/check-image.sh "$dir"
dir=$(py_image py-no-require-hashes) && py_sed "$dir/pip/requirements.txt" '/^--require-hashes$/d'
expect_fail "check-image: a lock without --require-hashes fails rule 40" "rule 40:.*require-hashes" scripts/check-image.sh "$dir"
dir=$(py_image py-unhashed) && printf 'extra==1.0\n' >>"$dir/pip/requirements.txt"
expect_fail "check-image: a requirement with no --hash fails rule 40" "rule 40:.*no --hash" scripts/check-image.sh "$dir"
dir=$(py_image py-unpinned) && printf 'extra>=1.0 --hash=sha256:%s\n' "$H0" >>"$dir/pip/requirements.txt"
expect_fail "check-image: a requirement not pinned == fails rule 40" "rule 40:.*pinned exactly" scripts/check-image.sh "$dir"
dir=$(py_image py-git) && printf 'git+https://example.com/x.git --hash=sha256:%s\n' "$H0" >>"$dir/pip/requirements-build.txt"
expect_fail "check-image: a git+ requirement fails rule 40" "rule 40:.*VCS" scripts/check-image.sh "$dir"
dir=$(py_image py-index) && py_sed "$dir/pip/requirements.txt" 's#^--require-hashes$#--require-hashes\n--extra-index-url https://example.com/simple#'
expect_fail "check-image: an index line fails rule 40" "rule 40:.*option line" scripts/check-image.sh "$dir"
dir=$(py_image py-binary) && py_sed "$dir/image.yaml" "s#^  prefetch: .*#  prefetch: '[{\"type\": \"gomod\", \"path\": \".\"}, {\"type\": \"pip\", \"path\": \".\", \"binary\": {\"packages\": \":all:\"}}]'#"
expect_fail "check-image: a pip entry with a binary filter in build.prefetch fails rule 40" "rule 40:.*pip entry" scripts/check-image.sh "$dir"
dir=$(py_image py-pip-entry) && py_sed "$dir/image.yaml" "s#^  prefetch: .*#  prefetch: '{\"type\": \"pip\", \"path\": \".\"}'#"
expect_fail "check-image: any pip entry in build.prefetch fails rule 40 (it comes from pip/ only)" "rule 40:.*pip entry" scripts/check-image.sh "$dir"
dir=$(py_image py-both "    upstreamLock: requirements.txt
    requires: [\"markupsafe==3.0.3\"]")
expect_fail "check-image: upstreamLock and requires both set fails rule 40" "rule 40:.*exclude each other" scripts/check-image.sh "$dir"
dir=$(py_image py-neither "    replace: []")
expect_fail "check-image: neither upstreamLock nor requires fails rule 40" "rule 40:.*upstreamLock .*or requires" scripts/check-image.sh "$dir"
dir=$(py_image py-no-python) && py_sed "$dir/image.yaml" '/^  python:/,/^    requires:/d'
expect_fail "check-image: pip/ without build.python fails rule 40" "rule 40:.*needs build.python" scripts/check-image.sh "$dir"
dir=$(py_image py-no-deviation) && py_sed "$dir/image.yaml" "/^deviations:/,\$d"
expect_fail "check-image: a lock of our own with no kind: lockfile deviation fails rule 40" "rule 40:.*kind: lockfile deviation" scripts/check-image.sh "$dir"
dir=$(py_image py-upstream "    upstreamLock: requirements.txt") && py_sed "$dir/image.yaml" 's#files: \[pip/requirements.txt, pip/requirements-build.txt\]#files: [pip/requirements-build.txt]#'
expect_pass "check-image: upstream's own lock, unchanged, needs a deviation for the build lock only" scripts/check-image.sh "$dir"
dir=$(py_image py-upstream-replaced "    upstreamLock: requirements.txt
    replace:
      - package: cramjam
        requirement: cramjam @ https://github.com/milesgranger/cramjam/archive/refs/tags/v2.14.0.tar.gz --hash=sha256:$H0
        reason: the sdist's Cargo.lock does not match its Cargo.toml") && py_sed "$dir/image.yaml" 's#files: \[pip/requirements.txt, pip/requirements-build.txt\]#files: [pip/requirements-build.txt]#'
expect_fail "check-image: upstream's lock with a replacement is ours too, and needs it listed in the deviation" "rule 40:.*pip/requirements.txt is a lock of our own" scripts/check-image.sh "$dir"
dir=$(py_image py-replaced-still-pinned "    upstreamLock: requirements.txt
    replace:
      - package: cramjam
        requirement: cramjam @ https://github.com/milesgranger/cramjam/archive/refs/tags/v2.14.0.tar.gz --hash=sha256:$H0
        reason: the sdist's Cargo.lock does not match its Cargo.toml") &&
  printf 'Cramjam==2.14.0 --hash=sha256:%s\n' "$H0" >>"$dir/pip/requirements-build.txt"
expect_fail "check-image: a replaced package still pinned by version in the build lock fails rule 40" "rule 40:.*requirements-build.txt pins cramjam by version" scripts/check-image.sh "$dir"
dir=$(py_image py-replace-bad "    upstreamLock: requirements.txt
    replace:
      - package: cramjam
        requirement: cramjam==2.14.0")
expect_fail "check-image: a replacement that is not an https source archive with one hash, or has no reason, fails rule 40" "rule 40:.*replace cramjam" scripts/check-image.sh "$dir"
dir=$(py_image py-replace-no-upstream "    requires: [\"markupsafe==3.0.3\"]
    replace:
      - package: cramjam
        requirement: cramjam @ https://example.com/c.tar.gz --hash=sha256:$H0
        reason: r")
expect_fail "check-image: build.python.replace without upstreamLock fails rule 40" "rule 40:.*needs build.python.upstreamLock" scripts/check-image.sh "$dir"
dir=$(py_image py-requires-range "    requires: [\"markupsafe>=3\"]")
expect_fail "check-image: build.python.requires not name==version fails rule 40" "rule 40:.*requires must be name==version" scripts/check-image.sh "$dir"
dir=$(py_image py-venv) && py_sed "$dir/image.yaml" 's#venv: /opt/image-good/venv#venv: /usr/local#'
expect_fail "check-image: a venv outside /opt/<name>/venv fails rule 40" "rule 40:.*venv" scripts/check-image.sh "$dir"
dir=$(py_image py-stale) && py_sed "$dir/Containerfile" "s#^ARG PYTHON_TAG=.*#ARG PYTHON_TAG=latest@sha256:$(printf '%064d' 2)#"
expect_fail "check-image: a lock resolved in another Python than the build stage's fails rule 40" "rule 40:.*run scripts/pip-lock.sh" scripts/check-image.sh "$dir"
dir=$(py_image py-no-python-arg) && py_sed "$dir/Containerfile" '/^ARG PYTHON_TAG=/d'
expect_fail "check-image: a Python image whose Containerfile does not pin the build stage's Python fails rule 40" "rule 40:.*PYTHON_TAG" scripts/check-image.sh "$dir"
dir=$(py_image py-files-patch) && py_sed "$dir/image.yaml" 's#^  - kind: lockfile#  - kind: other\n    fixes: [CVE-2026-0001]#'
expect_fail "check-image: files: on a deviation that is not kind: lockfile fails rule 12" "rule 12:.*files" scripts/check-image.sh "$dir"
dir=$(py_image py-files-outside) && py_sed "$dir/image.yaml" 's#files: \[pip/requirements.txt, pip/requirements-build.txt\]#files: [pip/requirements.txt, pip/requirements-build.txt, go.sum]#'
expect_fail "check-image: a lockfile deviation's files outside pip/ fail rule 12" "rule 12:.*under pip/" scripts/check-image.sh "$dir"
dir=$(py_image py-empty-prefetch) && py_sed "$dir/image.yaml" "s#^  prefetch: .*#  prefetch: '[]'#"
expect_pass "check-image: prefetch '[]' with a pip/ lock passes rule 6" scripts/check-image.sh "$dir"

# prefetch.sh with pip/ (decision 19): both files copied to .hermeto-pip in
# the source, and one pip entry, with no binary filter, in the one fetch.
# Without pip/ the call is unchanged (no existing image moves).
PP="$TMP/prefetch-pip"
PP_ENGINE="$TMP/pp-engine"
cat >"$PP_ENGINE" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$PF_LOG"
case "$*" in
  *fetch-deps*) mkdir -p "$PF_CTX/hermeto-output" && echo '{"spdxVersion":"SPDX-2.3"}' >"$PF_CTX/hermeto-output/bom.json" ;;
  *.build.prefetch*) printf '%s\n' "${PF_PREFETCH:-[]}" ;;
esac
STUB
chmod +x "$PP_ENGINE"
pp_run() { # <case> [setup command in the image dir]: run prefetch.sh with a stub engine
  rm -rf "${PP:?}/$1" && mkdir -p "$PP/$1/ctx/src" "$PP/$1/img/pip" &&
    git -C "$PP/$1/ctx/src" init -q &&
    printf 'build:\n  prefetch: "[]"\n' >"$PP/$1/img/image.yaml" &&
    cp "$PIPF/requirements.txt" "$PIPF/requirements-build.txt" "$PP/$1/img/pip/" &&
    (cd "$PP/$1/img" && eval "${2:-:}") &&
    PF_LOG="$PP/$1/log" PF_CTX="$PP/$1/ctx" ENGINE="$PP_ENGINE" scripts/prefetch.sh "$PP/$1/img" "$PP/$1/ctx"
}
expect_pass "prefetch: pip/ is copied to .hermeto-pip and fetched with one pip entry, sdists only" \
  bash -c "$(declare -f pp_run); PP='$PP' PIPF='$PIPF' PP_ENGINE='$PP_ENGINE'; pp_run good >/dev/null 2>&1 &&
    cmp -s '$PIPF/requirements.txt' '$PP/good/ctx/src/.hermeto-pip/requirements.txt' &&
    cmp -s '$PIPF/requirements-build.txt' '$PP/good/ctx/src/.hermeto-pip/requirements-build.txt' &&
    grep 'fetch-deps' '$PP/good/log' | grep -qF '[{\"type\":\"pip\",\"path\":\".hermeto-pip\",\"requirements_files\":[\"requirements.txt\"],\"requirements_build_files\":[\"requirements-build.txt\"]}]' &&
    ! grep 'fetch-deps' '$PP/good/log' | grep -q binary"
expect_pass "prefetch: an image without pip/ gets no pip entry (its fetch is unchanged)" \
  bash -c "$(declare -f pp_run); PP='$PP' PIPF='$PIPF' PP_ENGINE='$PP_ENGINE'; PF_PREFETCH='{\"type\":\"gomod\",\"path\":\".\"}' pp_run nopip 'rm -r pip' >/dev/null 2>&1 &&
    grep 'fetch-deps' '$PP/nopip/log' | grep -qF '{\"type\":\"gomod\",\"path\":\".\"}' && ! grep -qF '\"type\":\"pip\"' '$PP/nopip/log'"
expect_fail "prefetch: a source that already has .hermeto-pip fails" "already has .hermeto-pip" \
  bash -c "$(declare -f pp_run); PP='$PP' PIPF='$PIPF' PP_ENGINE='$PP_ENGINE'; mkdir -p '$PP/clash' && pp_run clash 'mkdir -p ../ctx/src/.hermeto-pip'"
expect_fail "prefetch: an unhashed requirement fails before Hermeto runs" "not a hashed lock" \
  bash -c "$(declare -f pp_run); PP='$PP' PIPF='$PIPF' PP_ENGINE='$PP_ENGINE'; pp_run unhashed 'echo extra==1 >>pip/requirements.txt'"
expect_pass "prefetch: the unhashed case never ran Hermeto" bash -c "! grep -q fetch-deps '$PP/unhashed/log' 2>/dev/null"
expect_fail "prefetch: pip/ with only one of the two files fails" "requirements-build.txt" \
  bash -c "$(declare -f pp_run); PP='$PP' PIPF='$PIPF' PP_ENGINE='$PP_ENGINE'; pp_run onefile 'rm pip/requirements-build.txt'"

# pip-upstream-lock.sh: upstream's lock with a recorded replacement, the rest
# byte for byte; a package that is not there once fails.
expect_pass "pip-upstream-lock: no replacement prints upstream's file unchanged" \
  bash -c "scripts/pip-upstream-lock.sh '$PIPF/upstream-requirements.txt' | cmp -s - '$PIPF/upstream-requirements.txt'"
pul_replaced() {
  local out want="cramjam @ https://example.com/c.tar.gz --hash=sha256:$H0"
  out=$(scripts/pip-upstream-lock.sh "$PIPF/upstream-requirements.txt" Cramjam "$want") || return 1
  printf '%s\n' "$out" | grep -qxF "$want" &&
    [ "$(printf '%s\n' "$out" | grep -vxF "$want")" = "$(sed '/^cramjam==/,/[^\\]$/d' "$PIPF/upstream-requirements.txt")" ]
}
expect_pass "pip-upstream-lock: a replacement takes the package's whole requirement (continuations too), names compared as PEP 503 does" pul_replaced
expect_fail "pip-upstream-lock: a package not in upstream's lock fails" "not once" \
  scripts/pip-upstream-lock.sh "$PIPF/upstream-requirements.txt" nothere "nothere @ https://example.com/n.tar.gz --hash=sha256:$H0"

# fetch-source.sh with build.python.upstreamLock: the image's copy must be
# upstream's file at the pinned commit with only build.python.replace.
FSP="$TMP/fs-pip"
fsp_setup() { # a throwaway upstream with the lock committed and tagged v1.0.0; prints its commit
  rm -rf "${FSP:?}" && mkdir -p "$FSP/up/containers" && cp "$PIPF/upstream-requirements.txt" "$FSP/up/containers/req.txt" &&
    git -C "$FSP/up" init -q && git -C "$FSP/up" add . &&
    git -C "$FSP/up" -c user.name=t -c user.email=t@t commit -q -m init && git -C "$FSP/up" tag v1.0.0 &&
    git -C "$FSP/up" rev-parse HEAD
}
fsp_image() { # <case> <commit> <replace lines or ""> <how the copy differs: sed or "">
  local d="$FSP/$1/img"
  mkdir -p "$d/pip" &&
    printf 'upstream:\n  repo: file://%s\n  version: v1.0.0\n  commit: %s\nbuild:\n  prefetch: "[]"\n  python:\n    upstreamLock: containers/req.txt\n%s' "$FSP/up" "$2" "$3" >"$d/image.yaml" &&
    { printf '# header\n--require-hashes\n'; if [ -n "$3" ]; then scripts/pip-upstream-lock.sh "$PIPF/upstream-requirements.txt" cramjam "cramjam @ https://example.com/c.tar.gz --hash=sha256:$H0"; else cat "$PIPF/upstream-requirements.txt"; fi; } >"$d/pip/requirements.txt" &&
    { [ -z "$4" ] || sed -i.bak -e "$4" "$d/pip/requirements.txt"; } && rm -f "$d/pip/requirements.txt.bak"
  echo "$d"
}
FSP_C=$(fsp_setup)
d=$(fsp_image same "$FSP_C" "" "")
expect_pass "fetch-source: upstreamLock whose copy equals upstream's file passes" scripts/fetch-source.sh "$d" "$FSP/same/src"
d=$(fsp_image byte "$FSP_C" "" "s/alpha==1.0/alpha==1.1/")
expect_fail "fetch-source: upstreamLock whose copy differs from upstream's by one character fails" "not upstream's containers/req.txt" scripts/fetch-source.sh "$d" "$FSP/byte/src"
d=$(fsp_image repl "$FSP_C" "    replace:
      - package: cramjam
        requirement: cramjam @ https://example.com/c.tar.gz --hash=sha256:$H0
        reason: r
" "")
expect_pass "fetch-source: upstreamLock with its recorded replacement passes" scripts/fetch-source.sh "$d" "$FSP/repl/src"
d=$(fsp_image unrecorded "$FSP_C" "" "") && scripts/pip-upstream-lock.sh "$PIPF/upstream-requirements.txt" cramjam "cramjam @ https://example.com/c.tar.gz --hash=sha256:$H0" >"$TMP/unrec.txt" &&
  { printf '# header\n--require-hashes\n'; cat "$TMP/unrec.txt"; } >"$d/pip/requirements.txt"
expect_fail "fetch-source: a replacement that build.python.replace does not record fails" "not upstream's" scripts/fetch-source.sh "$d" "$FSP/unrecorded/src"

# pip-lock.sh, with a stub engine: a run that mounts /out is the generator
# (it writes runtime.txt from requirements.in, when there is one, and
# build.txt, unless GEN_FAIL is set); any other run is yq.
PIP_ENGINE="$TMP/pip-engine"
cat >"$PIP_ENGINE" <<'STUB'
#!/usr/bin/env bash
out=
for a in "$@"; do case "$a" in *:/out) out=${a%:/out} ;; esac; done
if [ -n "$out" ]; then
  echo "$*" >>"$PIP_LOG"
  [ -n "${GEN_FAIL:-}" ] && exit 1
  h=$(printf '%064d' 0)
  [ ! -f "$out/requirements.in" ] || printf 'markupsafe==3.0.3 \\\n    --hash=sha256:%s\n' "$h" >"$out/runtime.txt"
  printf 'setuptools==84.2.1 \\\n    --hash=sha256:%s\n' "$h" >"$out/build.txt"
  [ -z "${PIP_STUB_BUILD_CRAMJAM:-}" ] || printf 'cramjam==2.14.0 \\\n    --hash=sha256:%s\n    # via python-snappy\n' "$h" >>"$out/build.txt"
  exit 0
fi
exec docker "$@"
STUB
chmod +x "$PIP_ENGINE"
pl_dir() { # <case> [build.python lines]: a Python image directory for pip-lock.sh
  local d="$TMP/pip-lock/$1/img"
  rm -rf "${TMP:?}/pip-lock/$1" && mkdir -p "$d" &&
    printf 'ARG PYTHON_REGISTRY=registry.access.redhat.com\nARG PYTHON_IMAGE=ubi9/python-312\nARG PYTHON_TAG=latest@sha256:9c7e6a5e42dd72a44fd29b143323507c53384488ec320d6414fefef4deb01b9c\nFROM scratch\n' >"$d/Containerfile" &&
    printf 'upstream:\n  repo: file://%s\n  version: v1.0.0\n  commit: %s\nbuild:\n  prefetch: "[]"\n%s' "$FSP/up" "$FSP_C" "${2-  python:
    requires: [\"markupsafe==3.0.3\"]
}" >"$d/image.yaml"
  echo "$d"
}
pl_requires() {
  local d
  d=$(pl_dir requires) && PIP_LOG="$TMP/pip-lock/requires/log" ENGINE="$PIP_ENGINE" scripts/pip-lock.sh "$d" >/dev/null 2>&1 || return 1
  for f in requirements.txt requirements-build.txt; do
    scripts/pip-req-check.sh "$d/pip/$f" &&
      grep -qx "# python: $PY_REF" "$d/pip/$f" &&
      grep -qx "# generator: pip-tools $(sed -n 's/^pip-tools==\([^ ]*\).*/\1/p' scripts/pip-lock.requirements.txt), pybuild-deps $(sed -n 's/^pybuild-deps==\([^ ]*\).*/\1/p' scripts/pip-lock.requirements.txt), linux/amd64" "$d/pip/$f" &&
      [ "$(grep -v '^#' "$d/pip/$f" | head -n 1)" = --require-hashes ] || { echo "bad $f"; return 1; }
  done
  grep -q '^markupsafe==3.0.3' "$d/pip/requirements.txt" && grep -q '^setuptools==' "$d/pip/requirements-build.txt" &&
    grep -qF "$PY_REF" "$TMP/pip-lock/requires/log" && grep -qF 'pip-lock.requirements.txt:/tools/requirements.txt:ro' "$TMP/pip-lock/requires/log"
}
expect_pass "pip-lock: requires is compiled; both files have the header (Python image, generator versions) and --require-hashes first" pl_requires
pl_upstream() {
  local d
  d=$(pl_dir upstream "  python:
    upstreamLock: containers/req.txt
    replace:
      - package: cramjam
        requirement: cramjam @ https://example.com/c.tar.gz --hash=sha256:$H0
        reason: r
") && PIP_STUB_BUILD_CRAMJAM=1 PIP_LOG="$TMP/pip-lock/upstream/log" ENGINE="$PIP_ENGINE" scripts/pip-lock.sh "$d" >/dev/null 2>&1 || return 1
  grep -qx "cramjam @ https://example.com/c.tar.gz --hash=sha256:$H0" "$d/pip/requirements.txt" &&
    grep -qx "cramjam @ https://example.com/c.tar.gz --hash=sha256:$H0" "$d/pip/requirements-build.txt" &&
    ! grep -q '^cramjam==' "$d/pip/requirements-build.txt" && grep -q '^setuptools==' "$d/pip/requirements-build.txt" &&
    grep -q '^alpha==1.0' "$d/pip/requirements.txt" && ! grep -q '^markupsafe' "$d/pip/requirements.txt" &&
    mkdir -p "$TMP/pip-lock/upstream/fs" && scripts/fetch-source.sh "$d" "$TMP/pip-lock/upstream/fs/src" >/dev/null 2>&1
}
expect_pass "pip-lock: upstreamLock is copied with its replacement, not compiled, the build lock gets the same replacement, and fetch-source.sh accepts the copy" pl_upstream
pl_none() { local d; d=$(pl_dir none "") && ENGINE="$PIP_ENGINE" scripts/pip-lock.sh "$d"; }
expect_fail "pip-lock: an image without build.python is refused" "no build.python" pl_none
pl_genfail() {
  local d
  d=$(pl_dir genfail) && mkdir -p "$d/pip" && echo old >"$d/pip/requirements.txt" &&
    ! GEN_FAIL=1 PIP_LOG=/dev/null ENGINE="$PIP_ENGINE" scripts/pip-lock.sh "$d" >/dev/null 2>&1 &&
    [ "$(cat "$d/pip/requirements.txt")" = old ] && [ ! -e "$d/pip/requirements-build.txt" ]
}
expect_pass "pip-lock: a generator that fails leaves the old lock as it was" pl_genfail
pl_unpinned() { local d; d=$(pl_dir unpinned) && sed -i.bak 's/^ARG PYTHON_TAG=.*/ARG PYTHON_TAG=latest/' "$d/Containerfile" && ENGINE="$PIP_ENGINE" scripts/pip-lock.sh "$d"; }
expect_fail "pip-lock: a build-stage Python not pinned by digest is refused" "digest" pl_unpinned
expect_pass "pip-lock: its tools are a hashed lock, installed with --require-hashes" \
  bash -c "scripts/pip-req-check.sh scripts/pip-lock.requirements.txt && grep -q -- '--require-hashes -r /tools/requirements.txt' scripts/pip-lock.sh"
expect_pass "pip-lock: no build step runs it (a lock is an input, never written in a build)" \
  bash -c "! cat scripts/build-image.sh scripts/prefetch.sh scripts/fetch-source.sh .github/workflows/build-certify.yaml .github/workflows/images.yaml .github/workflows/publish.yaml | grep -v '^[[:space:]]*#' | grep 'pip-lock' | grep -v 'run scripts/pip-lock.sh'"

# check-pip-licence.sh (story Y.1): each shipped Python package's licence,
# from its own sdist's PKG-INFO, against docs/licences.yaml and the image's
# sign-off file. Throwaway sdists: <name>-<version>.tar.gz with a PKG-INFO.
PL="$TMP/pip-licence"
pl_sdist() { # <deps dir> <name> <version> <PKG-INFO licence lines>
  local d="${PL:?}/sd/$2-$3"
  rm -rf "$d" && mkdir -p "$d" "$1" &&
    printf 'Metadata-Version: 2.4\nName: %s\nVersion: %s\n%b\nThe long description.\nLicense: not a field here\n' "$2" "$3" "$4" >"$d/PKG-INFO" &&
    tar -czf "$1/$2-$3.tar.gz" -C "$PL/sd" "$2-$3"
}
pl_case() { # <case> <runtime packages, space-separated>: an image dir with pip/requirements.txt
  local d="$PL/$1/img"
  rm -rf "${PL:?}/$1" && mkdir -p "$d/pip" "$PL/$1/signoffs" &&
    { echo --require-hashes; for p in $2; do echo "$p==1.0 --hash=sha256:$(printf '%064d' 0)"; done; } >"$d/pip/requirements.txt"
  echo "$d"
}
pl_run() { # <case>: run the check on that case's deps
  LICENCE_SIGNOFFS="$PL/$1/signoffs" scripts/check-pip-licence.sh "$PL/$1/img" "$PL/$1/deps" "$PL/$1/ev"
}
d=$(pl_case mit "alpha beta") && pl_sdist "$PL/mit/deps" alpha 1.0 'License-Expression: MIT\n' &&
  pl_sdist "$PL/mit/deps" Beta 1.0 'License: Apache Software License\nClassifier: License :: OSI Approved :: Apache Software License\n'
expect_pass "check-pip-licence: MIT and Apache-2.0 packages pass" pl_run mit
expect_pass "check-pip-licence: the report lists each package, its licence and where it was read" \
  bash -c "grep -qP '^alpha\t1.0\truntime\tMIT\tPKG-INFO License-Expression\tok$' '$PL/mit/ev/pip-licences.txt' 2>/dev/null || grep -q \"\$(printf 'alpha\t1.0\truntime\tMIT\tPKG-INFO License-Expression\tok')\" '$PL/mit/ev/pip-licences.txt'"
d=$(pl_case classifier "gamma") && pl_sdist "$PL/classifier/deps" gamma 1.0 'Classifier: License :: OSI Approved :: MIT License\n'
expect_pass "check-pip-licence: a licence named only by one classifier passes" pl_run classifier
d=$(pl_case gpl "barman") && pl_sdist "$PL/gpl/deps" barman 1.0 'License-Expression: GPL-3.0-only\n'
expect_fail "check-pip-licence: a GPL-3.0 package without a sign-off fails as ask-first" "barman 1.0 is GPL-3.0-only, 'ask-first'" pl_run gpl
printf 'packages:\n  - name: barman\n    version: 1.0\n    license: GPL-3.0-only\n    by: Owner\n    date: 2026-12-25\n' >"$PL/gpl/signoffs/img.yaml"
expect_pass "check-pip-licence: the same package with the owner's sign-off passes" pl_run gpl
printf 'packages:\n  - name: barman\n    version: 1.0\n    license: GPL-2.0-only\n    by: Owner\n    date: 2026-12-25\n' >"$PL/gpl/signoffs/img.yaml"
expect_fail "check-pip-licence: a sign-off for another licence does not count" "ask-first" pl_run gpl
d=$(pl_case agpl "agpl-only") && pl_sdist "$PL/agpl/deps" agpl-only 1.0 'License-Expression: AGPL-3.0-only\n'
expect_fail "check-pip-licence: an AGPL-only package with no sign-off fails" "AGPL-3.0-only, 'ask-first'" pl_run agpl
d=$(pl_case never "busl") && pl_sdist "$PL/never/deps" busl 1.0 'License-Expression: BUSL-1.1\n'
printf 'packages:\n  - name: busl\n    version: 1.0\n    license: BUSL-1.1\n    by: Owner\n    date: 2026-12-25\n' >"$PL/never/signoffs/img.yaml"
expect_fail "check-pip-licence: a 'never' licence fails even with a sign-off" "'never'" pl_run never
d=$(pl_case unknown "mystery") && pl_sdist "$PL/unknown/deps" mystery 1.0 'License: Some Custom Licence v7\n'
expect_fail "check-pip-licence: a licence that cannot be found fails, never passes" "not in docs/licences.yaml or not found" pl_run unknown
printf 'packages:\n  - name: mystery\n    version: 1.0\n    license: MIT\n    read: LICENSE at 1.0, read 2026-12-25\n    by: Agent\n    date: 2026-12-25\n' >"$PL/unknown/signoffs/img.yaml"
expect_pass "check-pip-licence: a licence read by hand and recorded with where it was read passes, as that licence" pl_run unknown
d=$(pl_case or "dual") && pl_sdist "$PL/or/deps" dual 1.0 'License-Expression: GPL-3.0-only OR MIT\n'
expect_pass "check-pip-licence: an OR expression passes when one alternative is allowed" pl_run or
d=$(pl_case build "app") && pl_sdist "$PL/build/deps" app 1.0 'License-Expression: MIT\n' &&
  pl_sdist "$PL/build/deps" gpl-tool 2.0 'License-Expression: GPL-3.0-or-later\n'
expect_pass "check-pip-licence: a build-only package is listed, not checked" \
  bash -c "LICENCE_SIGNOFFS='$PL/build/signoffs' scripts/check-pip-licence.sh '$PL/build/img' '$PL/build/deps' '$PL/build/ev' >/dev/null 2>&1 && grep -q 'gpl-tool.*build.*listed, not checked' '$PL/build/ev/pip-licences.txt'"
expect_fail "check-pip-licence: PIP_LICENCE_BUILD=check checks build-only packages too" "gpl-tool" \
  env PIP_LICENCE_BUILD=check LICENCE_SIGNOFFS="$PL/build/signoffs" scripts/check-pip-licence.sh "$PL/build/img" "$PL/build/deps"
d=$(pl_case missing "alpha ghost") && pl_sdist "$PL/missing/deps" alpha 1.0 'License-Expression: MIT\n'
expect_fail "check-pip-licence: a shipped package with no prefetched sdist fails" "ghost is in pip/requirements.txt but no sdist" pl_run missing
# Regressions found on the barman-cloud sidecar's 41 sdists (2026-12-25): a
# PKG-INFO with CRLF line endings (google-crc32c 1.9.0), a licence name that
# maps to no identifier, and a long PKG-INFO that once broke the pipe.
d=$(pl_case crlf "crlfpkg odd") && mkdir -p "$PL/sd/crlfpkg-1.0" "$PL/crlf/deps" &&
  printf 'Metadata-Version: 2.4\r\nName: crlfpkg\r\nVersion: 1.0\r\nLicense: Apache-2.0\r\n\r\nbody\r\n' >"$PL/sd/crlfpkg-1.0/PKG-INFO" &&
  tar -czf "$PL/crlf/deps/crlfpkg-1.0.tar.gz" -C "$PL/sd" crlfpkg-1.0 &&
  pl_sdist "$PL/crlf/deps" odd 1.0 "License: BSD\nClassifier: License :: OSI Approved :: BSD License\n\n$(awk 'BEGIN { for (i = 0; i < 4000; i++) print "a long description line, after the blank line" }')\n"
expect_fail "check-pip-licence: a CRLF PKG-INFO is read (crlfpkg is Apache-2.0), and a bare 'BSD' is not found, without breaking the run" "odd 1.0: licence \(not found\)" pl_run crlf
expect_pass "check-pip-licence: the CRLF package was read as runtime Apache-2.0" \
  bash -c "grep -q \"\$(printf 'crlfpkg\t1.0\truntime\tApache-2.0')\" '$PL/crlf/ev/pip-licences.txt'"
expect_pass "build-image: the licence pass runs after the prefetch, for an image with pip/" \
  bash -c "grep -n 'prefetch.sh\|check-pip-licence.sh' scripts/build-image.sh | cut -d: -f2 | tr '\n' ' ' | grep -q 'prefetch.sh.*check-pip-licence.sh'"

# ------------------------------------------------- Gradle images (story L.5)
# ADR-003 decision 21: a Gradle build recorded once with the network, every
# file of Gradle's download cache with its URL and sha256, and Gradle's own
# verification metadata, kept as one OCI image and replayed offline through
# Hermeto's x-maven. The recorder names each file's URL by the repositories'
# published checksums; the repositories here are directories, read by curl
# as file:// URLs, as a Maven repository's https URLs are.
glsha1() { if command -v sha1sum >/dev/null; then sha1sum "$1"; else shasum -a 1 "$1"; fi | cut -d' ' -f1; }
glsha256() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }
gl_put() { # <gradle home> <group> <module> <version> <file> <content>: one file in Gradle's download cache
  local t="$TMP/gl-put" d
  printf '%s' "$6" >"$t"
  d="$1/caches/modules-2/files-2.1/$2/$3/$4/$(glsha1 "$t")"
  mkdir -p "$d" && mv "$t" "$d/$5"
}
gl_serve() { # <repository dir> <group> <module> <version> <file> <content> [sha1 to publish | none]
  local d
  d="$1/$(printf '%s' "$2" | tr . /)/$3/$4"
  mkdir -p "$d" && printf '%s' "$6" >"$d/$5"
  case "${7:-}" in
    none) ;;
    "") glsha1 "$d/$5" >"$d/$5.sha1" ;;
    *) printf '%s\n' "$7" >"$d/$5.sha1" ;;
  esac
}
GH="$TMP/gl-home" R1="$TMP/gl-r1" R2="$TMP/gl-r2"
gl_put "$GH" org.x lib 1.0 lib-1.0.jar 'lib jar'
gl_put "$GH" org.x lib 1.0 lib-1.0.module 'lib module'
gl_put "$GH" org.y plug 2.0 plug-2.0.jar 'plug jar'
gl_put "$GH" org.z other 3.0 other-3.0.pom 'other pom'
# lib: in R1 with its .sha1. plug: R1 publishes another .sha1, R2 has it with
# none (matched by sha256). other: only R2, with its .sha1.
gl_serve "$R1" org.x lib 1.0 lib-1.0.jar 'lib jar'
gl_serve "$R1" org.x lib 1.0 lib-1.0.module 'lib module'
gl_serve "$R1" org.y plug 2.0 plug-2.0.jar 'not the same' 0000000000000000000000000000000000000000
gl_serve "$R2" org.y plug 2.0 plug-2.0.jar 'plug jar' none
gl_serve "$R2" org.z other 3.0 other-3.0.pom 'other pom'
mkdir -p "$TMP/gl-rec"
expect_pass "gradle-lockfile record: writes a lockfile" bash -c "scripts/gradle-lockfile.sh record '$GH' x 1.0 'file://$R1' 'file://$R2' >'$TMP/gl-rec/lockfile.json'"
expect_pass "gradle-lockfile record: each file at the first repository whose checksum matches (its .sha1, or the file's sha256 where it publishes none)" \
  test "$(jq -r '[.dependencies[].resolved] | join(" ")' "$TMP/gl-rec/lockfile.json" 2>&1)" = "file://$R1/org/x/lib/1.0/lib-1.0.jar file://$R1/org/x/lib/1.0/lib-1.0.module file://$R2/org/y/plug/2.0/plug-2.0.jar file://$R2/org/z/other/3.0/other-3.0.pom"
expect_pass "gradle-lockfile record: coordinates and sha256 of each" \
  test "$(jq -r '.dependencies[0] | [.groupId, .artifactId, .version, .checksumAlgorithm, .checksum] | join(" ")' "$TMP/gl-rec/lockfile.json" 2>&1)" = "org.x lib 1.0 SHA-256 $(printf 'lib jar' >"$TMP/gl-c" && glsha256 "$TMP/gl-c")"
expect_pass "gradle-lockfile record: the lockfile passes maven-lockfile.sh check (x-maven's format)" scripts/maven-lockfile.sh check "$TMP/gl-rec"
cp -R "$GH" "$TMP/gl-home-unknown" && gl_put "$TMP/gl-home-unknown" org.nodejs node 24.0.0 node-24.0.0-linux-x64.tar.gz 'node'
expect_fail "gradle-lockfile record: a file no listed repository serves fails, naming it" "org.nodejs:node:24.0.0/node-24.0.0-linux-x64.tar.gz" \
  scripts/gradle-lockfile.sh record "$TMP/gl-home-unknown" x 1.0 "file://$R1" "file://$R2"
cp -R "$GH" "$TMP/gl-home-wrong" && gl_serve "$TMP/gl-r3" org.x lib 1.0 lib-1.0.jar 'lib jar' 1111111111111111111111111111111111111111
expect_fail "gradle-lockfile record: a repository whose checksum differs is not where a file came from" "org.x:lib:1.0" \
  scripts/gradle-lockfile.sh record "$TMP/gl-home-wrong" x 1.0 "file://$TMP/gl-r3"
cp -R "$GH" "$TMP/gl-home-snap" && gl_put "$TMP/gl-home-snap" org.s snap 1.0-SNAPSHOT snap-1.0-SNAPSHOT.jar 'snap'
expect_fail "gradle-lockfile record: a SNAPSHOT fails" "SNAPSHOT" scripts/gradle-lockfile.sh record "$TMP/gl-home-snap" x 1.0 "file://$R1"
cp -R "$GH" "$TMP/gl-home-sum" && mkdir -p "$TMP/gl-home-sum/caches/modules-2/files-2.1/org.q/q/1/2222222222222222222222222222222222222222" &&
  printf 'q' >"$TMP/gl-home-sum/caches/modules-2/files-2.1/org.q/q/1/2222222222222222222222222222222222222222/q-1.jar"
expect_fail "gradle-lockfile record: a cache directory that is not its file's SHA-1 fails" "SHA-1" scripts/gradle-lockfile.sh record "$TMP/gl-home-sum" x 1.0 "file://$R1"
cp -R "$GH" "$TMP/gl-home-jdk" && mkdir -p "$TMP/gl-home-jdk/jdks/eclipse_adoptium-21" && : >"$TMP/gl-home-jdk/jdks/eclipse_adoptium-21/release"
expect_fail "gradle-lockfile record: a JDK Gradle provisioned for itself fails" "JDK" scripts/gradle-lockfile.sh record "$TMP/gl-home-jdk" x 1.0 "file://$R1" "file://$R2"
# Gradle names a cache directory by the file's SHA-1 without its leading
# zeros (seen 2026-12-27: gradle-versions-plugin-0.52.0.jar's is 39 digits).
i=0
while :; do printf 'z%s' "$i" >"$TMP/gl-z" && case "$(glsha1 "$TMP/gl-z")" in 0*) break ;; esac; i=$((i + 1)); done
z=$(glsha1 "$TMP/gl-z") && d="$TMP/gl-home-zero/caches/modules-2/files-2.1/org.z/zero/1/${z#"${z%%[!0]*}"}"
mkdir -p "$d" && cp "$TMP/gl-z" "$d/zero-1.jar" && gl_serve "$R1" org.z zero 1 zero-1.jar "z$i"
expect_pass "gradle-lockfile record: a cache directory named by the SHA-1 without its leading zeros passes" \
  scripts/gradle-lockfile.sh record "$TMP/gl-home-zero" x 1.0 "file://$R1"
mkdir -p "$TMP/gl-home-empty"
expect_fail "gradle-lockfile record: a Gradle home with nothing downloaded fails" "nothing" scripts/gradle-lockfile.sh record "$TMP/gl-home-empty" x 1.0 "file://$R1"
expect_fail "gradle-lockfile record: no repository fails" "usage" scripts/gradle-lockfile.sh record "$GH" x 1.0

# unpack (prefetch.sh, after fetching the lockfile image by digest): only the
# lockfile, PROVENANCE.json and one verification file per build, as plain
# files; each verification file goes to its build's gradle/ directory.
G="$TMP/gl-tar"
mkdir -p "$G" && cp "$TMP/gl-rec/lockfile.json" "$G/" && echo '{}' >"$G/PROVENANCE.json" &&
  echo '<verification-metadata/>' >"$G/verification-metadata-0.xml" && echo '<verification-metadata>1</verification-metadata>' >"$G/verification-metadata-1.xml"
(cd "$G" && tar -cf "$TMP/gl-ok.tar" lockfile.json PROVENANCE.json verification-metadata-0.xml verification-metadata-1.xml &&
  tar -cf "$TMP/gl-one.tar" lockfile.json verification-metadata-0.xml &&
  echo 'echo pwned' >build.sh && tar -cf "$TMP/gl-extra.tar" lockfile.json verification-metadata-0.xml build.sh &&
  ln -s /etc/passwd verification-metadata-2.xml && tar -cf "$TMP/gl-link.tar" lockfile.json verification-metadata-2.xml)
mkdir -p "$TMP/gl-nosum" && jq '.dependencies[0].checksum = ""' "$G/lockfile.json" >"$TMP/gl-nosum/lockfile.json" && cp "$G/verification-metadata-0.xml" "$TMP/gl-nosum/" &&
  (cd "$TMP/gl-nosum" && tar -cf "$TMP/gl-nosum.tar" lockfile.json verification-metadata-0.xml)
gl_src() { mkdir -p "$TMP/$1/plugins/p" && echo "$TMP/$1"; } # a source with builds at . and plugins/p
S=$(gl_src gl-src)
expect_pass "gradle-lockfile unpack: prints the directory it made" test "$(scripts/gradle-lockfile.sh unpack "$TMP/gl-ok.tar" "$S" . plugins/p 2>/dev/null)" = .hermeto-gradle
expect_pass "gradle-lockfile unpack: the lockfile is in it" test -s "$S/.hermeto-gradle/lockfile.json"
expect_pass "gradle-lockfile unpack: each build gets its own verification file" \
  bash -c "grep -qx '<verification-metadata/>' '$S/gradle/verification-metadata.xml' && grep -q '>1<' '$S/plugins/p/gradle/verification-metadata.xml'"
expect_fail "gradle-lockfile unpack: a source that already has the directory fails" "already" scripts/gradle-lockfile.sh unpack "$TMP/gl-ok.tar" "$S" . plugins/p
expect_fail "gradle-lockfile unpack: any other file fails" "build.sh" scripts/gradle-lockfile.sh unpack "$TMP/gl-extra.tar" "$(gl_src gl-src2)" .
expect_fail "gradle-lockfile unpack: a link fails" "plain files" scripts/gradle-lockfile.sh unpack "$TMP/gl-link.tar" "$(gl_src gl-src3)" .
expect_fail "gradle-lockfile unpack: a lockfile without a checksum fails" "org.x:lib:1.0" scripts/gradle-lockfile.sh unpack "$TMP/gl-nosum.tar" "$(gl_src gl-src4)" .
expect_fail "gradle-lockfile unpack: a build with no verification file fails" "one verification-metadata" scripts/gradle-lockfile.sh unpack "$TMP/gl-one.tar" "$(gl_src gl-src5)" . plugins/p
expect_fail "gradle-lockfile unpack: a verification file for no build fails" "one verification-metadata" scripts/gradle-lockfile.sh unpack "$TMP/gl-ok.tar" "$(gl_src gl-src6)" .
S=$(gl_src gl-src7) && mkdir -p "$S/gradle" && : >"$S/gradle/verification-metadata.xml"
expect_fail "gradle-lockfile unpack: upstream's own verification file is not replaced" "upstream's" scripts/gradle-lockfile.sh unpack "$TMP/gl-one.tar" "$S" .
expect_fail "gradle-lockfile unpack: a build path the source does not have fails" "no build at" scripts/gradle-lockfile.sh unpack "$TMP/gl-ok.tar" "$(gl_src gl-src8)" . plugins/q

# The init script both the recording and the offline build apply: it removes
# every repository the build declares, in settings, build scripts and
# projects, and adds only the given ones; a local file: repository stays.
gl_init_has() { grep -qF -- "$1" scripts/gradle-init.gradle; }
expect_pass "gradle-init: removes repositories (Gradle's enterprise-repository pattern)" gl_init_has 'handler.remove(repo)'
expect_pass "gradle-init: covers plugin resolution" gl_init_has 'settings.pluginManagement.repositories'
expect_pass "gradle-init: covers settings-level dependency resolution" gl_init_has 'settings.dependencyResolutionManagement.repositories'
expect_pass "gradle-init: covers every build script" gl_init_has 'project.buildscript.repositories'
expect_pass "gradle-init: keeps a local file: repository (mavenLocal)" gl_init_has "repo.url.scheme == 'file'"
expect_pass "gradle-init: fails without the repositories" gl_init_has "throw new GradleException('factory.gradle.repositories is not set"

# rule 43 (ADR-003 decision 21): a Gradle image. Its record pinned by digest,
# its repositories https, its builds each with a path and arguments, Gradle a
# declared build tool (rule 29 checks the rest of that), never ./gradlew, and
# every gradle the Containerfile runs is offline, with the init script and
# the prefetched repository.
GRADLE_RUN='RUN gradle --offline --no-daemon --init-script /tmp/gradle-init.gradle -Dfactory.gradle.repositories=file:///tmp/hermeto-output/deps/maven -p /src build'
gr_image() { # <case> [sed on image.yaml] [the Containerfile's gradle line]
  local dir
  # shellcheck disable=SC2016 # the Containerfile's own ${...}, not the shell's
  dir=$(mutate "$1" Containerfile 's#^FROM docker.io/library/golang:#FROM ${BASE_REGISTRY}/${BASE_IMAGE}:${BASE_TAG} AS gradle-dist\
COPY hermeto-output/deps/generic/ /tmp/generic/\
COPY keys/ /tmp/keys/\
RUN gpg --dearmor </tmp/keys/gradle.asc >/tmp/keys.gpg \&\& gpgv --keyring /tmp/keys.gpg /tmp/generic/gradle-9.2.0-bin.zip.sig /tmp/generic/gradle-9.2.0-bin.zip \&\& mkdir /opt/gradle\
\
FROM docker.io/library/golang:#')
  cat >"$dir/gradle.yaml" <<'YAML'
  gradle:
    lockfiles: ghcr.io/stakater/lockfiles/img@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
    repositories: [https://maven-central.storage-download.googleapis.com/maven2, https://plugins.gradle.org/m2]
    builds:
      - path: .
        args: [":app:build", "-x", "test"]
  buildTools:
    - name: gradle
      version: 9.2.0
      tarball: gradle-9.2.0-bin.zip
      key: keys/gradle.asc
      fingerprint: 1BD97A6A154E7810EE0BC832E2F38302C8075E3D
      reason: Gradle runs the build; its wrapper downloads it (ADR-003 decision 21 c)
YAML
  sed -e "/^  prefetch:/r $dir/gradle.yaml" "$dir/image.yaml" >"$dir/y" && mv "$dir/y" "$dir/image.yaml" && rm -f "$dir/gradle.yaml"
  [ -z "${2:-}" ] || { sed -e "$2" "$dir/image.yaml" >"$dir/y" && mv "$dir/y" "$dir/image.yaml"; }
  sed -e "s#^RUN echo \"\${UPSTREAM_VERSION}.*#${3-$GRADLE_RUN}#" "$dir/Containerfile" >"$dir/c" && mv "$dir/c" "$dir/Containerfile"
  printf 'metadata:\n  version: "1.0"\nartifacts:\n  - download_url: https://services.gradle.org/distributions/gradle-9.2.0-bin.zip\n    checksum: sha256:df67a32e86e3276d011735facb1535f64d0d88df84fa87521e90becc2d735444\n    filename: gradle-9.2.0-bin.zip\n  - download_url: https://services.gradle.org/distributions/gradle-9.2.0-bin.zip.asc\n    checksum: sha256:%s\n    filename: gradle-9.2.0-bin.zip.sig\n' "$(printf '1%.0s' $(seq 64))" >"$dir/artifacts.lock.yaml"
  mkdir -p "$dir/keys" && cp "$FIX/generic/keys/tool.asc" "$dir/keys/gradle.asc"
  echo "$dir"
}
dir=$(gr_image gr-good)
expect_pass "check-image: a Gradle image (record by digest, https repositories, its builds, Gradle as a signed build tool, an offline gradle) passes rule 43" scripts/check-image.sh "$dir"
dir=$(gr_image gr-tag 's#lockfiles/img@sha256:.*#lockfiles/img:9.2.0-1#')
expect_fail "check-image: a Gradle record by tag fails rule 43" "rule 43:.*digest" scripts/check-image.sh "$dir"
dir=$(gr_image gr-http 's#https://plugins.gradle.org/m2#http://plugins.gradle.org/m2#')
expect_fail "check-image: a Gradle repository not over https fails rule 43" "rule 43:.*https" scripts/check-image.sh "$dir"
dir=$(gr_image gr-norepo 's#^    repositories: .*#    repositories: []#')
expect_fail "check-image: a Gradle image with no repository fails rule 43" "rule 43:.*repositor" scripts/check-image.sh "$dir"
dir=$(gr_image gr-nobuild '/^    builds:/,/^        args:/d')
expect_fail "check-image: a Gradle image with no build fails rule 43" "rule 43:.*builds" scripts/check-image.sh "$dir"
dir=$(gr_image gr-noargs 's#^        args: .*#        args: []#')
expect_fail "check-image: a Gradle build with no arguments fails rule 43" "rule 43:.*args" scripts/check-image.sh "$dir"
dir=$(gr_image gr-notool 's#^    - name: gradle#    - name: tool#')
expect_fail "check-image: a Gradle image without Gradle as a build tool fails rule 43" "rule 43:.*build tool" scripts/check-image.sh "$dir"
dir=$(gr_image gr-maven 's#^  gradle:#  maven:\n    lockfiles: ghcr.io/stakater/lockfiles/img@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\n  gradle:#')
expect_fail "check-image: build.maven and build.gradle together fail rule 43" "rule 43:.*both" scripts/check-image.sh "$dir"
dir=$(gr_image gr-wrapper "" 'RUN ./gradlew --offline build')
expect_fail "check-image: a Containerfile running ./gradlew fails rule 43" "rule 43:.*gradlew" scripts/check-image.sh "$dir"
dir=$(gr_image gr-online "" 'RUN gradle --no-daemon --init-script /tmp/gradle-init.gradle -Dfactory.gradle.repositories=file:///tmp/hermeto-output/deps/maven build')
expect_fail "check-image: a gradle run without --offline fails rule 43" "rule 43:.*--offline" scripts/check-image.sh "$dir"
dir=$(gr_image gr-noinit "" 'RUN gradle --offline --no-daemon build')
expect_fail "check-image: a gradle run without the init script fails rule 43" "rule 43:.*init" scripts/check-image.sh "$dir"
dir=$(gr_image gr-nogradle "" 'RUN true')
expect_fail "check-image: a Gradle image whose Containerfile never runs gradle fails rule 43" "rule 43:.*runs no gradle" scripts/check-image.sh "$dir"

# The manual workflow that records the lockfile: like maven-lockfile.yaml, it
# may only be dispatched, reads the repository and writes packages only in
# its one job.
GLW=.github/workflows/gradle-lockfile.yaml
expect_pass "gradle-lockfile.yaml: dispatched by hand only" bash -c "[ -f $GLW ] && awk '/^on:/{f=1;next} f && /^[a-z]/{exit} f' $GLW | grep -qx '  workflow_dispatch:' && [ \"\$(awk '/^on:/{f=1;next} f && /^[a-z]/{exit} f && /^  [a-z_]+:/' $GLW | wc -l | tr -d ' ')\" = 1 ]"
# ds6-path-check.yaml (story DS.6 step 1, ADR-013): manual only; packages:
# write in its one job; one digest copied to ghcr.io/stakater/hardened/images/
# with no tag (copy-image.sh with two arguments), and the package asserted private.
D6W=.github/workflows/ds6-path-check.yaml
ds6_path_check() {
  local b
  [ -f "$D6W" ] || { echo "no $D6W"; return 1; }
  if ! grep -qE '^  workflow_dispatch:' "$D6W" || grep -qE '^  (push|pull_request|pull_request_target|schedule):' "$D6W"; then
    echo "not manual only"
    return 1
  fi
  [ "$(grep -c 'packages: write' "$D6W")" = 1 ] || { echo "packages: write more than once"; return 1; }
  awk '/^permissions:/{f=1;next} f && /^[a-z]/{exit} f' "$D6W" | grep -qx '  contents: read' || { echo "top permissions not contents: read"; return 1; }
  b=$(job_block "$D6W" check)
  # shellcheck disable=SC2016 # the workflow's own text, not expanded here
  in_order "$b" 'dst=ghcr.io/stakater/hardened/images/$IMAGE' 'scripts/copy-image.sh "${ref%:*}@$digest" "$dst")' \
    'scripts/assert-visibility.sh "$dst" private'
}
expect_pass "ds6-path-check.yaml: manual, packages: write in its one job, one digest copied to hardened/images/ untagged, asserted private (DS.6)" ds6_path_check
expect_pass "gradle-lockfile.yaml: contents: read at the top, packages: write only in its job" \
  bash -c "awk '/^permissions:/{f=1;next} f && /^[a-z]/{exit} f' $GLW | grep -qx '  contents: read' && [ \"\$(grep -c 'packages: write' $GLW)\" = 1 ]"
expect_pass "gradle-lockfile.yaml: runs scripts/gradle-lockfile.sh with the push to ghcr.io/stakater/lockfiles/<image>" \
  bash -c "grep -q 'GRADLE_LOCKFILE_PUSH=\"ghcr.io/stakater/lockfiles/\$IMAGE\"' $GLW && grep -q 'scripts/gradle-lockfile.sh \"images/\$IMAGE\"' $GLW"

# ---------------------------------------------------------- functional tests
# A stub kubectl plays a cluster where the pod is admitted, Ready and serving,
# so what is tested here is only whether the image's own functional test is
# run, what it is given, and that its failure fails the smoke test.
FT="$TMP/functional"
mkdir -p "$FT/bin"
cat >"$FT/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
[ -z "${STUB_KLOG:-}" ] || echo "$*" >>"$STUB_KLOG"
case "$*" in
  # A Crossplane package's CRD, and (STUB_PKG_HELD) a custom resource of it
  # that is still there after its delete.
  'get crd -o json') [ -z "${STUB_PKG_CRD:-}" ] || printf '{"items":[{"metadata":{"name":"providerconfigs.helm.m.crossplane.io","ownerReferences":[{"kind":"ProviderRevision","name":"provider-helm-abc"}]}}]}' ;;
  'get providerconfigs.helm.m.crossplane.io -A -o json')
    if [ -n "${STUB_XDUMP:-}" ]; then
      printf '{"items":[{"apiVersion":"helm.m.crossplane.io/v1beta1","kind":"Release","metadata":{"name":"r1","namespace":"smoke-1","uid":"u-1"},"status":{"conditions":[{"type":"Synced","status":"False","reason":"ReconcileError","message":"cannot get ProviderConfig"}]}}]}'
    elif [ -n "${STUB_PKG_HELD:-}" ]; then
      printf '{"items":[{"apiVersion":"helm.m.crossplane.io/v1beta1","kind":"ProviderConfig","metadata":{"name":"in-cluster","namespace":"smoke-1"}}]}'
    fi ;;
  # A failed Crossplane package's dump (SA-10769), with STUB_XDUMP: its
  # revisions, an event of its resource, its ClusterRoles and its log.
  'get providerrevisions.pkg.crossplane.io,functionrevisions.pkg.crossplane.io -o json')
    [ -z "${STUB_XDUMP:-}" ] || printf '{"items":[{"kind":"ProviderRevision","metadata":{"name":"image-good-abc","labels":{"pkg.crossplane.io/provider-family":"family-x"}},"spec":{"package":"ghcr.io/stakater/ubi/image-good:v1","desiredState":"Active"},"status":{"conditions":[{"type":"Healthy","status":"False","reason":"UnhealthyPackageRevision","message":"pod not ready"}]}}]}' ;;
  'get events -A -o json')
    [ -z "${STUB_XDUMP:-}" ] || printf '{"items":[{"involvedObject":{"uid":"u-1","kind":"Release","name":"r1"},"type":"Warning","reason":"CannotConnectToProvider","message":"no credentials","lastTimestamp":"2026-12-25T00:00:00Z"},{"involvedObject":{"uid":"other","kind":"Pod","name":"p"},"type":"Normal","reason":"Unrelated","message":"not ours"}]}' ;;
  'get clusterroles -o json')
    [ -z "${STUB_XDUMP:-}" ] || printf '{"items":[{"metadata":{"name":"crossplane:provider:image-good-abc:system"},"rules":[{},{}]},{"metadata":{"name":"admin"},"rules":[{}]}]}' ;;
  *' logs -l pkg.crossplane.io/provider=image-good '*) [ -z "${STUB_XDUMP:-}" ] || echo 'provider log: reconcile failed' ;;
  'auth can-i create '*)
    echo no
    exit 1
    ;;
  *'type=="Ready"'*) printf True ;;
  *endpointslices*) printf '192.0.2.10\n' ;;
  *initContainerStatuses*) printf 0 ;;
  *'.status.phase'*) printf Running ;;
  *restartCount*) printf 0 ;;
  *'apply -f -'*) cat >/dev/null ;;
  *'replace -f -'*)
    cat >"${STUB_REPLACED:-/dev/null}"
    # As the API server does: a pod that finished terminating is not there to replace.
    if jq -e '.items[] | select(.metadata.deletionTimestamp != null)' "${STUB_REPLACED:-/dev/null}" >/dev/null 2>&1; then
      echo 'Error from server (NotFound): error when replacing "STDIN": pods "management-1" not found' >&2
      exit 1
    fi ;;
  *'get pods,deployments,statefulsets,daemonsets -o json'*)
    if [ -n "${STUB_NOTHING_TO_REPLACE:-}" ]; then printf '{"items":[]}'
    elif [ -n "${STUB_TERMINATING:-}" ]; then
      # A Deployment on the image, and a bare pod on it that an earlier test deleted without waiting (SA-11005).
      printf '{"items":[{"apiVersion":"apps/v1","kind":"Deployment","metadata":{"name":"op"},"spec":{"strategy":{"type":"RollingUpdate"},"template":{"spec":{"containers":[{"name":"m","image":"registry.example/img@sha256:abc"}]}}}},{"apiVersion":"v1","kind":"Pod","metadata":{"name":"management-1","deletionTimestamp":"2026-12-28T09:00:00Z"},"spec":{"containers":[{"name":"m","image":"registry.example/img@sha256:abc"}]}}]}'
    elif [ -n "${STUB_STS:-}" ]; then
      printf '{"items":[{"apiVersion":"apps/v1","kind":"StatefulSet","metadata":{"name":"db","resourceVersion":"41"},"spec":{"replicas":3,"updateStrategy":{"type":"RollingUpdate"},"template":{"spec":{"containers":[{"name":"m","image":"registry.example/img@sha256:abc"}]}}}}]}'
    else
      printf '{"items":[{"apiVersion":"apps/v1","kind":"Deployment","metadata":{"name":"op"},"spec":{"strategy":{"type":"RollingUpdate","rollingUpdate":{}},"template":{"spec":{"containers":[{"name":"m","image":"registry.example/img@sha256:abc"}]}}}}]}'
    fi ;;
  *'get pods -o json'*)
    # STUB_STS: a pod of StatefulSet db on the image (no status: not counted as running).
    if [ -n "${STUB_STS:-}" ]; then
      printf '{"items":[{"metadata":{"name":"db-0","ownerReferences":[{"kind":"StatefulSet","name":"db"}]},"spec":{"containers":[{"name":"m","image":"registry.example/img@sha256:abc"}]}}]}'
    else printf '{"items":[]}'; fi ;;
  *'get deployments -o json'*) printf '{"items":[]}' ;;
  *'get statefulsets -o json'*) printf '{"items":[]}' ;;
  *'get deploymentruntimeconfig.pkg.crossplane.io'*)
    if [ -n "${STUB_NOTHING_TO_REPLACE:-}" ]; then exit 1; fi
    printf '{"apiVersion":"pkg.crossplane.io/v1beta1","kind":"DeploymentRuntimeConfig","metadata":{"name":"x"},"spec":{"deploymentTemplate":{"spec":{"selector":{},"template":{"spec":{"containers":[{"name":"package-runtime","image":"registry.example/img@sha256:abc"}]}}}}}}' ;;
  *'delete pod smoke'*)
    [ -z "${STUB_DELETE_MARK:-}" ] || : >"$STUB_DELETE_MARK"
    sleep "${STUB_DELETE_SECONDS:-0}" ;;
esac
exit 0
STUB
# Never a real helm: the cleanup of a Crossplane package uninstalls a release.
printf '#!/usr/bin/env bash\nexit 0\n' >"$FT/bin/helm"
chmod +x "$FT/bin/kubectl" "$FT/bin/helm"
# ft_image <case> [test.sh body]: the good fixture, optionally with a functional test
ft_image() {
  local dir="$FT/$1/image-good"
  mkdir -p "$dir"
  cp "$FIX/image-good/image.yaml" "$dir/"
  if [ -n "${2:-}" ]; then
    mkdir -p "$dir/functional"
    printf '#!/usr/bin/env bash\n%s\n' "$2" >"$dir/functional/test.sh"
    chmod +x "$dir/functional/test.sh"
  fi
  echo "$dir"
}
smoke() { PATH="$FT/bin:$PATH" scripts/smoke-test.sh registry.example/img@sha256:abc "$1"; }

expect_pass "functional: an image without a functional test passes the smoke test as before" smoke "$(ft_image none)"
# A real test depends on the image: here, on being given the image under test.
# shellcheck disable=SC2016 # for the generated test script
REAL_TEST='echo "functional test ran"; [ "$TEST_IMAGE" = registry.example/img@sha256:abc ]'
d=$(ft_image passes "$REAL_TEST")
expect_pass "functional: a passing functional test passes the smoke test" smoke "$d"
expect_pass "functional: and the smoke test says it ran it" bash -c "$(declare -f smoke); FT='$FT'; smoke '$d' 2>&1 | grep -q 'functional test passed'"
# Shutdown (ADR-010 layer 4; Hummingbird's "shutdown" test): asked to stop, the
# image stops in time. The stub cluster takes as long as it is told to.
d=$(ft_image stops "$REAL_TEST")
expect_pass "shutdown: an image that stops at once passes" bash -c "$(declare -f smoke); FT='$FT'; smoke '$d' 2>&1 | grep -q 'stopped within'"
expect_fail "shutdown: an image that does not stop in time fails the smoke test" "did not stop within 1s" \
  env STUB_DELETE_SECONDS=3 SMOKE_SHUTDOWN_SECONDS=1 bash -c "$(declare -f smoke); FT='$FT'; smoke '$d'"
# P.2f: stopped by a time limit (here, while the pod is being deleted), the
# smoke test says where it stood: its pods, events and logs.
# No race against a clock: the stub cluster marks when the run reaches the
# pod's deletion (STUB_DELETE_MARK), and only then is the run stopped, as
# run_with_limit stops it: SIGTERM to its process group. A fixed limit (3 s,
# then 15 s) failed whenever a loaded machine had not reached the pod yet
# (SA-10122, SA-10269). That run_with_limit stops a command at its limit is
# the case "run_with_limit: a command past its limit ..." above.
smoke_stopped() {
  local mark="$FT/delete-reached" log="$FT/stopped.log" pid i=0
  rm -f "$mark"
  set -m
  STUB_DELETE_SECONDS=300 STUB_DELETE_MARK="$mark" SMOKE_SHUTDOWN_SECONDS=600 PATH="$FT/bin:$PATH" \
    scripts/smoke-test.sh registry.example/img@sha256:abc "$1" >"$log" 2>&1 &
  pid=$!
  set +m
  while [ ! -e "$mark" ] && kill -0 "$pid" 2>/dev/null && [ "$i" -lt 600 ]; do sleep 1; i=$((i + 1)); done
  [ -e "$mark" ] || { kill -KILL -- "-$pid" 2>/dev/null; echo "never reached the pod's deletion: $(cat "$log")"; return 1; }
  kill -TERM -- "-$pid" 2>/dev/null
  i=0
  while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 60 ]; do sleep 1; i=$((i + 1)); done
  kill -KILL -- "-$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  grep -q -- '--- pods' "$log" || { echo "no dump: $(cat "$log")"; return 1; }
}
expect_pass "smoke: stopped by a time limit, it prints the namespace's pods, events and logs" smoke_stopped "$d"
# Stopped during the functional test's second run, or the do-nothing control,
# whose output goes to a file: the stop says how far that run got, then the
# dump. Before, the dump went into that run's file, which the cleanup then
# deleted, and a stopped run said nothing at all (cloudnative-pg on
# OpenShift, run 50738201685, issue #590). The fixture's test passes its first
# run, then (STOP_AT: its second run, or the stand-in's) says which case it
# reached, marks it and hangs.
# shellcheck disable=SC2016 # for the generated test script
STOP_TEST='n=$(cat "'"$FT"'/stop-runs" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" >"'"$FT"'/stop-runs"
[ "$n" -lt "$STOP_AT" ] || { echo "ok   - reached case one of run $n"; : >"'"$FT"'/stop-reached"; sleep 300; }
[ "$TEST_IMAGE" = registry.example/img@sha256:abc ]'
smoke_stopped_in_run() { # <image dir> <run to stop in: 2 the second run, 3 the stand-in's>
  local mark="$FT/stop-reached" log="$FT/stopped-run.log" pid i=0
  rm -f "$mark" "$FT/stop-runs"
  set -m
  STOP_AT=$2 PATH="$FT/bin:$PATH" scripts/smoke-test.sh registry.example/img@sha256:abc "$1" >"$log" 2>&1 &
  pid=$!
  set +m
  while [ ! -e "$mark" ] && kill -0 "$pid" 2>/dev/null && [ "$i" -lt 600 ]; do sleep 1; i=$((i + 1)); done
  [ -e "$mark" ] || { kill -KILL -- "-$pid" 2>/dev/null; echo "never reached run $2: $(cat "$log")"; return 1; }
  kill -TERM -- "-$pid" 2>/dev/null
  i=0
  while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 60 ]; do sleep 1; i=$((i + 1)); done
  kill -KILL -- "-$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  grep -q "reached case one of run $2" "$log" || { echo "not how far the stopped run got: $(cat "$log")"; return 1; }
  grep -q -- '--- pods' "$log" || { echo "no dump: $(cat "$log")"; return 1; }
}
d=$(ft_image stop-in-run "$STOP_TEST")
expect_pass "smoke: stopped during the functional test's second run, it prints how far that run got, then the dump" \
  smoke_stopped_in_run "$d" 2
expect_pass "smoke: stopped during the do-nothing control, it prints how far that run got, then the dump" \
  smoke_stopped_in_run "$d" 3
d=$(ft_image fails 'echo "the workload was not rolled" >&2; exit 1')
expect_fail "functional: a failing functional test fails the smoke test" "functional test failed" smoke "$d"
expect_pass "functional: and the test's own explanation is shown" bash -c "$(declare -f smoke); FT='$FT'; smoke '$d' 2>&1 | grep -q 'the workload was not rolled'"
# shellcheck disable=SC2016 # the variables are for the generated test script, not this one
d=$(ft_image env '[ -n "$TEST_NAMESPACE" ] && [ "$TEST_POD" = smoke ] && [ "$TEST_IMAGE" = registry.example/img@sha256:abc ] && [ -n "$TEST_TIMEOUT" ]')
expect_pass "functional: the test is given the namespace, pod, image and timeout" smoke "$d"
d=$(ft_image notexec 'exit 0') && chmod -x "$d/functional/test.sh"
expect_fail "functional: a test that is not executable fails, it is not skipped" "not executable" smoke "$d"

# Mutation (story T.2 step 1, SA-9845): after the real run passes, the image
# under test is replaced by one that does nothing and the functional test runs
# again. It must fail; a test that passes either way tests nothing.
UBI_MINIMAL_IMAGE=$(sed -n 's/^UBI_MINIMAL_IMAGE=//p' tools.env)
export UBI_MINIMAL_IMAGE
d=$(ft_image useless 'echo "checked nothing"; exit 0')
expect_fail "mutation: a functional test that passes whatever runs fails the smoke test" \
  "passes even when the image does nothing" smoke "$d"
d=$(ft_image real "$REAL_TEST")
expect_pass "mutation: a test that fails once the image is replaced passes, and says so" \
  bash -c "$(declare -f smoke); FT='$FT'; smoke '$d' 2>&1 | grep -q 'control: with the image replaced by one that does nothing, the functional test fails'"
# shellcheck disable=SC2016 # for the generated test script
d=$(ft_image seen 'echo "$TEST_IMAGE" >>"'"$FT"'/images-given"; [ "$TEST_IMAGE" = registry.example/img@sha256:abc ]') && rm -f "$FT/images-given"
mutant_given() {
  smoke "$1" >/dev/null 2>&1
  [ "$(sed -n 2p "$FT/images-given")" = registry.example/img@sha256:abc ] &&
    [ "$(sed -n 3p "$FT/images-given")" = "$UBI_MINIMAL_IMAGE" ]
}
expect_pass "mutation: the test runs again on the real image, then on the stand-in (UBI minimal, tools.env) as TEST_IMAGE" mutant_given "$d"
# The mutation run happens in the same namespace as the real one, so a test
# that fails on what its first run left behind ("already exists") would fail
# it whatever the image does, and prove nothing. First the test must pass a
# second time on the real image (Kubernetes e2e tests must be re-runnable).
# shellcheck disable=SC2016 # for the generated test script
d=$(ft_image once 'm="'"$FT"'/ran-once-$$PPID"; [ "$TEST_IMAGE" = registry.example/img@sha256:abc ] || exit 1; [ ! -e "'"$FT"'/ran-once" ] || { echo "already exists" >&2; exit 1; }; touch "'"$FT"'/ran-once"') && rm -f "$FT/ran-once"
expect_fail "mutation: a test that cannot run twice on the real image fails, before the stand-in" \
  "does not pass a second time" bash -c "rm -f '$FT/ran-once'; $(declare -f smoke); FT='$FT'; smoke '$d'"
d=$(ft_image twice "$REAL_TEST")
expect_pass "mutation: a test that passes twice on the real image says so" \
  bash -c "$(declare -f smoke); FT='$FT'; smoke '$d' 2>&1 | grep -q 'the functional test passes a second time'"

# Upgrade (T.2 step 2): with functional/upgrade.bats and a previous release,
# the smoke test runs the upgrade test with TEST_PREVIOUS_IMAGE and the image
# under test, then again with the stand-in as the new image, which must fail.
# bats itself is stubbed (SMOKE_BATS): the stub runs the file as a script.
# shellcheck disable=SC2016 # the stub expands $1 itself
printf '#!/usr/bin/env bash\nbash "$1"\n' >"$FT/bin/bats-stub" && chmod +x "$FT/bin/bats-stub"
up_image() { # <name> <upgrade test body>
  local dir
  dir=$(ft_image "$1" "$REAL_TEST")
  printf '%s\n' "$2" >"$dir/functional/upgrade.bats"
  echo "$dir"
}
upsmoke() { PATH="$FT/bin:$PATH" SMOKE_BATS="$FT/bin/bats-stub" scripts/smoke-test.sh registry.example/img@sha256:abc "$@"; }
# shellcheck disable=SC2016 # for the generated test
UP_REAL='[ "$TEST_PREVIOUS_IMAGE" = registry.example/img@sha256:old ] && [ "$TEST_IMAGE" = registry.example/img@sha256:abc ] && echo "ok   - data kept"'
d=$(up_image up-real "$UP_REAL")
expect_pass "upgrade: given a previous release, the upgrade test runs from it to the image under test, and passes" \
  bash -c "$(declare -f upsmoke); FT='$FT'; SMOKE_PREVIOUS_IMAGE=registry.example/img@sha256:old upsmoke '$d' 2>&1 | grep -q 'ok   - upgrade: the previous release hands over to this build'"
expect_pass "upgrade: and upgrading to the stand-in must fail, and does" \
  bash -c "$(declare -f upsmoke); FT='$FT'; SMOKE_PREVIOUS_IMAGE=registry.example/img@sha256:old upsmoke '$d' 2>&1 | grep -q 'control: upgrading to an image that does nothing fails the upgrade test'"
d=$(up_image up-useless 'echo "checked nothing"')
expect_fail "upgrade: an upgrade test that passes whatever the new image is fails" "passes even when the new image does nothing" \
  env SMOKE_PREVIOUS_IMAGE=registry.example/img@sha256:old bash -c "$(declare -f upsmoke); FT='$FT'; upsmoke '$d'"
d=$(up_image up-fails 'echo "the secret is gone" >&2; exit 1')
expect_fail "upgrade: a failing upgrade test fails the smoke test, with its reason" "the secret is gone" \
  env SMOKE_PREVIOUS_IMAGE=registry.example/img@sha256:old bash -c "$(declare -f upsmoke); FT='$FT'; upsmoke '$d'"
d=$(up_image up-none "$UP_REAL")
expect_pass "upgrade: with no previous release, it says the upgrade was not tested, and why" \
  bash -c "$(declare -f upsmoke); FT='$FT'; upsmoke '$d' 2>&1 | grep -q 'upgrade test not run: no previous release'"

# smoke/deploy.sh: an image that cannot be tested as one bare pod (it needs an
# init step, or its own chart) deploys itself. The smoke test then skips its
# generic pod and trusts the script's exit status.
# ft_deploy <case> <deploy.sh body> [functional body]
ft_deploy() {
  local dir
  dir=$(ft_image "$1" "${3:-}")
  mkdir -p "$dir/smoke"
  printf '#!/usr/bin/env bash\n%s\n' "$2" >"$dir/smoke/deploy.sh"
  chmod +x "$dir/smoke/deploy.sh"
  echo "$dir"
}
d=$(ft_deploy deploy-ok 'echo "deployed with its own chart"; exit 0')
expect_pass "smoke deploy: an image with smoke/deploy.sh is deployed by it" \
  bash -c "$(declare -f smoke); FT='$FT'; smoke '$d' 2>&1 | grep -q 'deployed with its own chart'"
expect_pass "smoke deploy: the generic pod is not created" \
  bash -c "$(declare -f smoke); FT='$FT'; ! smoke '$d' 2>&1 | grep -q 'pod admitted'"
d=$(ft_deploy deploy-fails 'echo "the chart did not come up" >&2; exit 1')
expect_fail "smoke deploy: a failing deploy fails the smoke test" "deploy.sh failed" smoke "$d"
# shellcheck disable=SC2016 # the variables are for the generated script
d=$(ft_deploy deploy-env '[ -n "$TEST_NAMESPACE" ] && [ "$TEST_IMAGE" = registry.example/img@sha256:abc ] && [ -n "$TEST_TIMEOUT" ] && [ -n "$TEST_RUN_AS_USER" ]')
expect_pass "smoke deploy: the script is given the namespace, image, timeout and UID" smoke "$d"
d=$(ft_deploy deploy-then-functional 'exit 0' 'echo "functional test ran"; exit 1')
expect_fail "smoke deploy: the functional test still runs afterwards and decides" "functional test failed" smoke "$d"
d=$(ft_deploy deploy-notexec 'exit 0') && chmod -x "$d/smoke/deploy.sh"
expect_fail "smoke deploy: a deploy.sh that is not executable fails, it is not skipped" "not executable" smoke "$d"
# A deploy that fails must say why. Without the pinned source, CloudNativePG's
# died on a failed pipeline before its own message (publish run 48340974688).
expect_fail "smoke deploy: cloudnative-pg's deploy.sh without its source says so" "no release manifest" \
  env PATH="$FT/bin:$PATH" TEST_NAMESPACE=ns TEST_IMAGE=registry.example/img@sha256:abc TEST_SOURCE="$FT/no-source" \
  images/cloudnative-pg/smoke/deploy.sh
# grafana-operator's deploy.sh renders upstream's chart, which takes a tag.
# The published image is tested on OpenShift by digest alone (name@sha256:...),
# and the deployment must run exactly that reference: deploy.sh checks it,
# and the mutation check swaps that exact string for the stand-in. Rendered
# as name:latest@sha256:..., it failed its own check (issue #500, re-test run
# 50738201685). A stub helm renders a Deployment from the image values it is
# given; a stub kubectl keeps what is applied.
GO="$TMP/grafana-deploy"
mkdir -p "$GO/bin" "$GO/src/deploy/helm/grafana-operator"
: >"$GO/src/deploy/helm/grafana-operator/Chart.yaml"
cat >"$GO/bin/helm" <<'STUB'
#!/usr/bin/env bash
reg="" repo="" tag=""
while [ $# -gt 0 ]; do
  case "$1" in --set-string)
    case "$2" in image.registry=*) reg=${2#*=} ;; image.repository=*) repo=${2#*=} ;; image.tag=*) tag=${2#*=} ;; esac
    shift ;;
  esac
  shift
done
printf '{"apiVersion":"apps/v1","kind":"Deployment","metadata":{"name":"grafana-operator"},"spec":{"template":{"metadata":{"labels":{}},"spec":{"containers":[{"name":"grafana-operator","image":"%s/%s:%s"}]}}}}\n' "$reg" "$repo" "$tag"
STUB
cat >"$GO/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *'create --dry-run=client'*) cat ;;
  *'apply --server-side'*) cat >"$STUB_APPLIED" ;;
  *'get deployments -o name'*) echo deployment.apps/grafana-operator ;;
  *'get deployment.apps/grafana-operator -o jsonpath'*) jq -r '.items[] | select(.kind == "Deployment") | .spec.template.spec.containers[0].image' "$STUB_APPLIED" ;;
esac
exit 0
STUB
chmod +x "$GO/bin/helm" "$GO/bin/kubectl"
go_deploy() { # <TEST_IMAGE>: deploy.sh passes and the deployment runs exactly it
  env PATH="$GO/bin:$PATH" STUB_APPLIED="$GO/applied.json" TEST_NAMESPACE=ns TEST_IMAGE="$1" \
    TEST_SOURCE="$GO/src" GRAFANA_IMAGE=registry.example/grafana@sha256:def images/grafana-operator/smoke/deploy.sh &&
    jq -e --arg i "$1" '[.items[] | select(.kind == "Deployment") | .spec.template.spec.containers[0].image] == [$i]' "$GO/applied.json"
}
# Harbor's job service exits if the core does not answer when it starts, and
# the core being Available is not its Service answering: it restarted once in
# the stack test (PRs #932 and #933, SA-11041). It is applied with an init
# container that waits for the core's ping through the Service, and a restart
# prints the log from before it.
harbor_waits_for_core() {
  local f=images/harbor-core/smoke/deploy.sh
  grep -q 'name: "wait-for-core"' "$f" &&
    grep -q 'http://harbor-core/api/v2.0/ping' "$f" &&
    grep -q -- '--previous' "$f"
}
expect_pass "smoke deploy: Harbor's job service waits for the core's ping before it starts, and a restart shows its log (SA-11041)" harbor_waits_for_core
# kyvernopre's test restarts Kyverno's admission controller, and the stack's
# next test (background-controller) created its policy while the API server
# could not yet reach the webhook: "failed calling webhook
# validate-policy.kyverno.svc" (PR #939, stack kyverno, 2026-12-30). The
# Deployment being Available is not the webhook answering, so the test ends
# when a policy is admitted through it, as kyverno's own deploy waits.
kyvernopre_leaves_webhook_serving() {
  local f=images/kyvernopre/functional/test.sh
  grep -q 'rollout status deployment kyverno-admission-controller' "$f" &&
    grep -q 'create --dry-run=server' "$f" &&
    grep -q "Kyverno's policy webhook is not serving again" "$f"
}
expect_pass "kyvernopre functional test: it ends only when Kyverno's policy webhook admits a policy again" kyvernopre_leaves_webhook_serving
expect_pass "smoke deploy: grafana-operator's deployment runs a digest-only reference exactly (issue #500)" \
  go_deploy ghcr.io/stakater/ubi/grafana-operator@sha256:abc
expect_pass "smoke deploy: grafana-operator's deployment runs a tagged reference exactly" \
  go_deploy ghcr.io/stakater/ubi/grafana-operator:v1@sha256:abc
d=$(ft_deploy deploy-useless 'exit 0' 'exit 0')
expect_fail "mutation: an image that deploys itself, with a test that passes whatever runs, fails" \
  "passes even when the image does nothing" smoke "$d"
d=$(ft_deploy deploy-real 'exit 0' "$REAL_TEST")
replaced_ok() {
  STUB_REPLACED="$FT/replaced.json" smoke "$1" >/dev/null 2>&1 &&
    jq -e '.items[0].spec.template.spec.containers[0].image == env.UBI_MINIMAL_IMAGE and .items[0].spec.strategy == {"type":"Recreate"}' "$FT/replaced.json" >/dev/null
}
expect_pass "mutation: in an image that deploys itself, workloads running the image get the stand-in, and Recreate" replaced_ok "$d"
# A StatefulSet of several pods (charts/redis, story C.3 step 3): a rolling
# update stops at the first stand-in pod, which is never Ready, and leaves the
# others on the image under test. So it is switched to OnDelete, as a
# Deployment is to Recreate, and its pods that run the image are deleted.
# The replace carries no resourceVersion: a StatefulSet whose status moved
# since it was read (pods just failed over) was refused with Conflict (#838,
# run 51793517489).
sts_replaced_ok() {
  : >"$FT/sts.klog"
  STUB_STS=1 STUB_KLOG="$FT/sts.klog" STUB_REPLACED="$FT/sts-replaced.json" smoke "$1" >/dev/null 2>&1 &&
    jq -e '.items[0].kind == "StatefulSet" and .items[0].spec.template.spec.containers[0].image == env.UBI_MINIMAL_IMAGE and .items[0].spec.updateStrategy == {"type":"OnDelete"} and (.items[0].metadata | has("resourceVersion") | not)' "$FT/sts-replaced.json" >/dev/null &&
    grep -q 'delete pod db-0' "$FT/sts.klog"
}
expect_pass "mutation: a StatefulSet running the image gets the stand-in and OnDelete, and its pods are made again" sts_replaced_ok "$d"
# A pod an earlier test deleted without waiting (netbird-management's
# test.bats teardown) is still listed while it terminates; replacing it fails
# with NotFound once it is gone (publish run 52250133188, SA-11005). A pod
# being deleted runs nothing the next test reaches: it is left out.
terminating_skipped() {
  STUB_TERMINATING=1 STUB_REPLACED="$FT/term-replaced.json" smoke "$1" >/dev/null 2>&1 &&
    jq -e '[.items[].metadata.name] == ["op"]' "$FT/term-replaced.json" >/dev/null
}
expect_pass "mutation: a pod already being deleted is not replaced, so its going does not fail the check (SA-11005)" terminating_skipped "$d"
expect_fail "mutation: if nothing runs the image under test, the check fails, it is not skipped" "nothing in the namespace runs the image under test" \
  env STUB_NOTHING_TO_REPLACE=1 bash -c "$(declare -f smoke); FT='$FT'; smoke '$d'"
# A Crossplane package (kind: xpkg): Crossplane runs the package pod from the
# DeploymentRuntimeConfig the package smoke test made, so the stand-in goes
# there, and Crossplane rolls the pod. SMOKE_XPKG_SCRIPT stands in for
# scripts/xpkg-smoke.sh, which needs a real Crossplane.
printf '#!/usr/bin/env bash\nexit 0\n' >"$FT/xpkg-smoke-stub.sh" && chmod +x "$FT/xpkg-smoke-stub.sh"
ft_xpkg() { # <case> <functional body>
  local dir
  dir=$(ft_image "$1" "$2")
  sed -i.bak 's/^kind: container/kind: xpkg/' "$dir/image.yaml" && rm -f "$dir/image.yaml.bak"
  echo "$dir"
}
xsmoke() { PATH="$FT/bin:$PATH" SMOKE_XPKG_SCRIPT="$FT/xpkg-smoke-stub.sh" scripts/smoke-test.sh registry.example/img@sha256:abc "$1"; }
d=$(ft_xpkg xpkg-useless 'exit 0')
expect_fail "mutation: a Crossplane package whose test passes whatever runs fails" \
  "passes even when the image does nothing" xsmoke "$d"
d=$(ft_xpkg xpkg-real "$REAL_TEST")
xpkg_replaced() {
  STUB_REPLACED="$FT/xpkg-replaced.json" xsmoke "$1" >/dev/null 2>&1 &&
    jq -e '.spec.deploymentTemplate.spec.template.spec.containers[0].image == env.UBI_MINIMAL_IMAGE and .spec.deploymentTemplate.spec.strategy == {"type":"Recreate"}' "$FT/xpkg-replaced.json" >/dev/null
}
expect_pass "mutation: for a Crossplane package the stand-in goes into its DeploymentRuntimeConfig, with Recreate" xpkg_replaced "$d"
# 2026-12-10, confirmed by the cluster's admin on 2026-12-11: each provider's
# test left a ProviderConfig with the finalizer in-use.crossplane.io, which
# only the running provider releases; the stand-in, and then the cleanup,
# removed the provider first. What the test made goes while the package runs.
xpkg_resources_first() {
  local out del swap
  : >"$FT/xpkg-order.log"
  out=$(STUB_PKG_CRD=1 STUB_KLOG="$FT/xpkg-order.log" xsmoke "$1" 2>&1) || {
    printf '%s\n' "$out"
    return 1
  }
  del=$(grep -n '^delete providerconfigs.helm.m.crossplane.io --all -A' "$FT/xpkg-order.log" | head -n 1 | cut -d: -f1)
  swap=$(grep -n '^replace -f -' "$FT/xpkg-order.log" | head -n 1 | cut -d: -f1)
  printf '%s\n' "$out" "delete at line ${del:-none}, stand-in at line ${swap:-none}" # shown only if the case fails
  [ -n "$del" ] && [ -n "$swap" ] && [ "$del" -lt "$swap" ] && ! grep -q '^patch ' "$FT/xpkg-order.log" &&
    grep -q "^ok   - what the functional test made of the package's kinds was deleted while the package still ran" <<<"$out"
}
expect_pass "mutation: for a Crossplane package, what the test made of its kinds is deleted while the package still runs, before the stand-in; no finalizer is removed" xpkg_resources_first "$d"
xpkg_resources_held() {
  local out
  out=$(STUB_PKG_CRD=1 STUB_PKG_HELD=1 xsmoke "$1" 2>&1) || return 1
  grep -q '^note - the package did not release these .*providerconfig.helm.m.crossplane.io/in-cluster' <<<"$out"
}
expect_pass "mutation: ... and what the package does not release is named" xpkg_resources_held "$d"
expect_fail "mutation: a Crossplane package with no DeploymentRuntimeConfig to change fails, it is not skipped" "no DeploymentRuntimeConfig" \
  env STUB_NOTHING_TO_REPLACE=1 bash -c "$(declare -f xsmoke); FT='$FT'; xsmoke '$d'"
# SA-10769: a Crossplane package's functional test failed, and the dump showed
# pods, events and logs only: not the package's revisions, nor what its
# resources say. A provider that could not read its ProviderConfig (SA-10741)
# failed without a trace. The dump now shows each revision (package, family,
# state, conditions), each resource of the package's kinds with its
# conditions and events, Crossplane's ClusterRoles for it, and its log.
d=$(ft_xpkg xpkg-dump 'exit 1') && printf 'package:\n  type: provider\n' >>"$d/image.yaml"
xpkg_dump() {
  local out
  out=$(STUB_PKG_CRD=1 STUB_XDUMP=1 xsmoke "$1" 2>&1) && {
    echo "the functional test's failure did not fail the smoke test"
    return 1
  }
  printf '%s\n' "$out" # shown only if the case fails
  grep -q '^--- Crossplane: package revisions' <<<"$out" &&
    grep -q 'ProviderRevision image-good-abc: ghcr.io/stakater/ubi/image-good:v1, Active, family family-x' <<<"$out" &&
    grep -q 'Healthy=False UnhealthyPackageRevision: pod not ready' <<<"$out" &&
    grep -q '^--- Crossplane: resources of its kinds' <<<"$out" &&
    grep -q 'Release smoke-1/r1' <<<"$out" &&
    grep -q 'Synced=False ReconcileError: cannot get ProviderConfig' <<<"$out" &&
    grep -q 'event Warning CannotConnectToProvider: no credentials' <<<"$out" &&
    ! grep -q 'not ours' <<<"$out" &&
    grep -q '^--- Crossplane: ClusterRoles' <<<"$out" &&
    grep -q 'crossplane:provider:image-good-abc:system (2 rules)' <<<"$out" && ! grep -q '^  admin' <<<"$out" &&
    grep -q '^--- Crossplane: the package.s log' <<<"$out" &&
    grep -q 'provider log: reconcile failed' <<<"$out"
}
expect_pass "functional: a Crossplane package's failure dump shows its revisions, its resources' conditions and events, its ClusterRoles and its log (SA-10769)" xpkg_dump "$d"
d=$(ft_deploy deploy-cleanup 'exit 0') && printf '#!/usr/bin/env bash\necho cleaned > "%s/cleanup-ran"\n' "$FT" >"$d/smoke/cleanup.sh" && chmod +x "$d/smoke/cleanup.sh" && rm -f "$FT/cleanup-ran"
expect_pass "smoke deploy: smoke/cleanup.sh runs afterwards" bash -c "$(declare -f smoke); FT='$FT'; smoke '$d' >/dev/null 2>&1; [ -f '$FT/cleanup-ran' ]"

# rule 14 with a deploy script: port and path are not needed
dir=$(mutate smoke-deploy-no-port image.yaml '/^smoke:/,/^      mode: test/d') && mkdir -p "$dir/smoke" && printf '#!/usr/bin/env bash\n' >"$dir/smoke/deploy.sh" && chmod +x "$dir/smoke/deploy.sh"
expect_pass "check-image: with smoke/deploy.sh, smoke.port and smoke.path are not required" scripts/check-image.sh "$dir"
dir=$(mutate smoke-deploy-notexec image.yaml '/^smoke:/,/^      mode: test/d') && mkdir -p "$dir/smoke" && printf '#!/usr/bin/env bash\n' >"$dir/smoke/deploy.sh"
expect_fail "check-image: a smoke/deploy.sh that is not executable fails rule 14" "rule 14:" scripts/check-image.sh "$dir"

# rule 17
dir=$(mutate functional-no-test image.yaml 's/^consumers: \[\]/consumers: []/') && rm -f "$dir/functional/test.sh" && touch "$dir/functional/notes.txt"
expect_fail "check-image: functional/ without test.sh fails rule 17" "rule 17:" scripts/check-image.sh "$dir"
dir=$(mutate functional-not-exec image.yaml 's/^consumers: \[\]/consumers: []/') && rm -f "$dir/functional/test.sh" && echo '#!/usr/bin/env bash' >"$dir/functional/test.sh"
expect_fail "check-image: a functional/test.sh that is not executable fails rule 17" "rule 17:" scripts/check-image.sh "$dir"
dir=$(mutate functional-ok image.yaml 's/^consumers: \[\]/consumers: []/') && mkdir -p "$dir/functional" && echo '#!/usr/bin/env bash' >"$dir/functional/test.sh" && chmod +x "$dir/functional/test.sh"
expect_pass "check-image: an executable functional/test.sh passes" scripts/check-image.sh "$dir"

# rule 18: build.dropVendor is a boolean (ADR-003 §7)
dir=$(mutate drop-vendor-true image.yaml 's/^build:$/build: {dropVendor: true, prefetch: '"'"'{"type": "gomod", "path": "."}'"'"'}/;/^  prefetch:/d')
expect_pass "check-image: build.dropVendor: true passes" scripts/check-image.sh "$dir"
dir=$(mutate drop-vendor-word image.yaml 's/^build:$/build: {dropVendor: yes-please, prefetch: '"'"'{"type": "gomod", "path": "."}'"'"'}/;/^  prefetch:/d')
expect_fail "check-image: build.dropVendor that is not a boolean fails rule 18" "rule 18:" scripts/check-image.sh "$dir"

# ----------------------------------------------------------- stack-test.sh
# A stack is several of our images run together (story E.1). No builds and no
# cluster here: the script's own rules, and what it hands to the test.
# st <case> <images file content> <test.sh body>: a stack directory
st() {
  local dir="$TMP/stacks/$1"
  mkdir -p "$dir"
  [ -z "$2" ] || printf '%b' "$2" >"$dir/images"
  if [ -n "$3" ]; then
    printf '#!/usr/bin/env bash\n%s\n' "$3" >"$dir/test.sh"
    chmod +x "$dir/test.sh"
  fi
  echo "$dir"
}
stack() { STACK_SKIP_BUILD=1 STACK_NO_CLUSTER=1 scripts/stack-test.sh "$@"; }
d=$(st ok '# two images\ndex\nopencost\n' 'exit 0')
expect_pass "stack-test: a stack whose test passes, passes" stack "$d"
# shellcheck disable=SC2016 # the variables are for the generated script
d=$(st env 'dex\nopencost\n' '[ "$TEST_IMAGE_DEX" = localhost/stakater/dex:build ] && [ "$TEST_IMAGE_OPENCOST" = localhost/stakater/opencost:build ] && [ -n "$TEST_SOURCE_DEX" ] && [ -d "$TEST_ROOT/images" ] && [ -n "$TEST_TIMEOUT" ]')
expect_pass "stack-test: the test is given every image, its source, the repository and a timeout" stack "$d"
d=$(st fails 'dex\nopencost\n' 'echo "etcd never started" >&2; exit 1')
expect_fail "stack-test: a failing test fails the stack" "do not work together" stack "$d"
expect_fail "stack-test: and the test's own explanation is shown" "etcd never started" stack "$d"
d=$(st no-images '' 'exit 0')
expect_fail "stack-test: a stack without an images file fails" "images is missing" stack "$d"
d=$(st unknown 'dex\nno-such-image\n' 'exit 0')
expect_fail "stack-test: an image that does not exist fails" "no images/no-such-image" stack "$d"
d=$(st single 'dex\n' 'exit 0')
expect_fail "stack-test: one image is not a stack" "at least two" stack "$d"
d=$(st bad-name 'dex\n../opencost\n' 'exit 0')
expect_fail "stack-test: a line that is not an image name fails" "not an image name" stack "$d"
d=$(st no-test 'dex\nopencost\n' '')
expect_fail "stack-test: a stack without test.sh fails, it is not skipped" "test.sh is missing" stack "$d"
d=$(st notexec 'dex\nopencost\n' 'exit 0') && chmod -x "$d/test.sh"
expect_fail "stack-test: a test.sh that is not executable fails, it is not skipped" "not executable" stack "$d"
# STACK_FROM_PUBLISHED (DX.4): each image's newest published release, not a build.
STP="$TMP/stack-published"
mkdir -p "$STP"
# shellcheck disable=SC2016 # literal text for a generated stand-in
printf '#!/usr/bin/env bash\ncase "$1" in */dex) echo ghcr.io/stakater/ubi/dex:v2-1 ;; */opencost) echo ghcr.io/stakater/ubi/opencost:v1-3 ;; */nothing) : ;; *) exit 1 ;; esac\n' >"$STP/lookup"
chmod +x "$STP/lookup"
stack_pub() { STACK_FROM_PUBLISHED=1 STACK_PUBLISHED_LOOKUP="$STP/lookup" STACK_NO_CLUSTER=1 scripts/stack-test.sh "$@"; }
# shellcheck disable=SC2016 # the variables are for the generated script
d=$(st published 'dex\nopencost\n' '[ "$TEST_IMAGE_DEX" = ghcr.io/stakater/ubi/dex:v2-1 ] && [ "$TEST_IMAGE_OPENCOST" = ghcr.io/stakater/ubi/opencost:v1-3 ] && [ -n "$TEST_SOURCE_DEX" ]')
expect_pass "stack-test: STACK_FROM_PUBLISHED gives the test each image's newest published release" stack_pub "$d"
STP_LOOKUP_NONE="$STP/lookup-none"
# shellcheck disable=SC2016 # literal text for a generated stand-in
printf '#!/usr/bin/env bash\ncase "$1" in */dex) echo ghcr.io/stakater/ubi/dex:v2-1 ;; *) : ;; esac\n' >"$STP_LOOKUP_NONE" && chmod +x "$STP_LOOKUP_NONE"
d=$(st published-none 'dex\nopencost\n' 'exit 0')
expect_fail "stack-test: ... an image with no release fails, it is not built behind the caller's back" "opencost has no release" \
  env STACK_FROM_PUBLISHED=1 STACK_PUBLISHED_LOOKUP="$STP_LOOKUP_NONE" STACK_NO_CLUSTER=1 scripts/stack-test.sh "$d"
printf '#!/usr/bin/env bash\nexit 1\n' >"$STP/lookup-broken" && chmod +x "$STP/lookup-broken"
expect_fail "stack-test: ... a lookup that fails fails the stack" "could not look up" \
  env STACK_FROM_PUBLISHED=1 STACK_PUBLISHED_LOOKUP="$STP/lookup-broken" STACK_NO_CLUSTER=1 scripts/stack-test.sh "$d"
# Every stack in the repository names real images and has an executable test.
for sdir in stacks/*/; do
  [ -d "$sdir" ] || continue
  expect_pass "stack-test: ${sdir%/} is well formed" bash -c "
    [ -x '${sdir}test.sh' ] && grep -v '^#' '${sdir}images' | grep . | while read -r i; do [ -f \"images/\$i/image.yaml\" ] || exit 1; done"
done

# ------------------------------------------------------------ scan-image.sh
# The CVE gate uses two scanners (story V.3): trivy and grype. Each finds
# things the other does not, so the gate fails if EITHER finds a fixable
# critical or high. A stub container engine plays the tools here.
SG="$TMP/scan-gate"
mkdir -p "$SG/bin" "$SG/img"
cat >"$SG/bin/docker" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$SG_LOG"
ev=""
for a in "$@"; do case "$a" in *:/ev) ev=${a%:/ev} ;; esac; done
pick() { # <scanner> <status...>: the status for this call of the scanner
  local n
  n=$(grep -c "$1" "$SG_LOG")
  shift
  while [ "$n" -gt 1 ] && [ $# -gt 1 ]; do shift; n=$((n - 1)); done
  echo "$1"
}
case " $* " in
  *mikefarah/yq*) exec "$REAL_ENGINE" "$@" ;; # check-vex.sh reads image.yaml with the real yq
  *" save "*) while [ $# -gt 0 ]; do [ "$1" = "-o" ] && : >"$2"; shift; done ;;
  *"spdx-json="*) echo '{"spdxVersion":"SPDX-2.3"}' >"$ev/sbom.image.spdx.json" ;;
  # The compiled-in sources list, copied out of the image: SG_SOURCES plays
  # the file the image carries; unset, the image carries none.
  " create "*) echo stub-container ;;
  " cp "*) [ -n "${SG_SOURCES:-}" ] || exit 1; for a in "$@"; do dest=$a; done; cp "$SG_SOURCES" "$dest" ;;
  " rm "*) ;;
  # STUB_*_RC: one exit status per call, the last one repeats ("1 0": fails once)
  *sbom:/ev/sources.spdx.json*) echo "grype sources report"; exit "$(pick sbom: ${STUB_SOURCES_RC:-0})" ;;
  *trivy*) echo "trivy report"; exit "$(pick trivy ${STUB_TRIVY_RC:-0})" ;;
  *grype*) echo "grype report"; exit "$(pick grype ${STUB_GRYPE_RC:-0})" ;;
esac
STUB
chmod +x "$SG/bin/docker"
cp "$FIX/image-good/image.yaml" "$FIX/image-good/Containerfile" "$SG/img/"
gate() { # <trivy rc> <grype rc> [image dir]
  local ctx="$SG/ctx"
  rm -rf "$ctx" "$SG/log" && mkdir -p "$ctx/hermeto-output" && echo '{}' >"$ctx/hermeto-output/bom.json"
  SG_LOG="$SG/log" STUB_TRIVY_RC="$1" STUB_GRYPE_RC="$2" SCAN_RETRY_SECONDS=0 REAL_ENGINE="$(command -v docker)" ENGINE=docker PATH="$SG/bin:$PATH" \
    scripts/scan-image.sh registry.example/img:build "${3:-$SG/img}" "$ctx"
}
expect_pass "scan-image: passes when neither scanner finds a fixable critical or high" gate 0 0
expect_pass "scan-image: both scanners are run" bash -c "$(declare -f gate); SG='$SG'; gate 0 0 >/dev/null 2>&1; grep -q trivy '$SG/log' && grep -q grype '$SG/log'"
expect_fail "scan-image: fails when trivy finds one, though grype is clean" "fixable CRITICAL or HIGH vulnerabilities found by trivy" gate 2 0
expect_fail "scan-image: fails when grype finds one, though trivy is clean" "grype" gate 0 2
expect_pass "scan-image: grype still runs after trivy has failed, so one run shows everything" \
  bash -c "$(declare -f gate); SG='$SG'; gate 2 0 >/dev/null 2>&1; grep -q grype '$SG/log'"
# SA-9931: a scanner that could not run (its database download failed, exit
# status other than 0 or 2) is retried, and reported apart from findings.
expect_pass "scan-image: trivy reports findings with exit status 2, the same as grype, so an error is told apart" \
  bash -c "$(declare -f gate); SG='$SG'; gate 0 0 >/dev/null 2>&1; grep trivy '$SG/log' | grep -q -- '--exit-code 2'"
expect_pass "scan-image: a scanner that could not run once is retried, and the gate passes" \
  bash -c "$(declare -f gate); SG='$SG'; gate '1 0' '1 1 0' >/dev/null 2>&1 && [ \$(grep -c trivy '$SG/log') = 2 ] && [ \$(grep -c grype '$SG/log') = 3 ]"
expect_fail "scan-image: a scanner that never runs fails the gate as could not run, not as findings" \
  "trivy could not run" gate 1 0
expect_pass "scan-image: a scanner that never runs is tried three times, then given up" \
  bash -c "$(declare -f gate); SG='$SG'; ! gate 1 0 >/dev/null 2>&1 && [ \$(grep -c trivy '$SG/log') = 3 ]"
expect_pass "scan-image: findings are not retried" \
  bash -c "$(declare -f gate); SG='$SG'; ! gate 2 0 >/dev/null 2>&1 && [ \$(grep -c trivy '$SG/log') = 1 ]"
expect_pass "scan-image: one scanner could not run, the other found something: both are said" \
  bash -c "$(declare -f gate); SG='$SG'; out=\$(gate 125 2 2>&1); echo \"\$out\" | grep -q 'trivy could not run' && echo \"\$out\" | grep -q 'found by grype' && ! echo \"\$out\" | grep -q 'found by trivy'"
expect_pass "scan-image: both reports are kept as evidence" \
  bash -c "$(declare -f gate); SG='$SG'; gate 0 0 >/dev/null 2>&1; [ -s '$SG/ctx/evidence/trivy.txt' ] && [ -s '$SG/ctx/evidence/grype.txt' ]"
expect_pass "scan-image: grype looks only at fixable findings, and fails from high upwards" \
  bash -c "$(declare -f gate); SG='$SG'; gate 0 0 >/dev/null 2>&1; grep grype '$SG/log' | grep -q -- '--only-fixed' && grep grype '$SG/log' | grep -q -- '--fail-on high'"
gv_stmt="{$NA,$THIS}"
gv=$(vex_image gate-vex "$gv_stmt") && cp "$FIX/image-good/Containerfile" "$gv/"
expect_pass "scan-image: an image's VEX file is given to both scanners" \
  bash -c "$(declare -f gate); SG='$SG'; NOW=$VEX_NOW gate 0 0 '$gv' >/dev/null 2>&1; grep trivy '$SG/log' | grep -q -- '--vex' && grep grype '$SG/log' | grep -q -- '--vex'"
# ADR-008 rev 4 (story L.2, SA-10104): C/C++ compiled into a shared object is
# seen by no image scan, so an image with compiled-in sources carries their
# list (scripts/sources-sbom.sh). trivy reads it in the image; grype is given
# the copy taken out of the image. A finding there fails the gate like any
# other; an image that should carry the list and does not fails too.
mkdir -p "$SG/src-img"
cp "$FIX/image-good/Containerfile" "$SG/src-img/"
awk '{ print } /^  prefetch:/ { print "  extraSources:"; print "    - path: _sources/zlib"
  print "      repo: https://github.com/madler/zlib"; print "      version: v1.3"
  print "      commit: 09155eaa2f9270dc4ed1fa13e2b4b2613e6e4851"; print "      compiledIn: true" }' \
  "$FIX/image-good/image.yaml" >"$SG/src-img/image.yaml"
echo '{"spdxVersion":"SPDX-2.3","packages":[]}' >"$SG/sources.spdx.json"
srcgate() { # <sources rc> [image dir]: gate 0 0 on an image with compiled-in sources
  SG_SOURCES="$SG/sources.spdx.json" STUB_SOURCES_RC="$1" gate 0 0 "${2:-$SG/src-img}"
}
expect_pass "scan-image: compiled-in sources are taken out of the image and scanned by grype, the list kept as evidence" \
  bash -c "$(declare -f gate srcgate); SG='$SG'; srcgate 0 >/dev/null 2>&1 &&
    grep -q 'cp stub-container:/usr/share/image-good/sources.spdx.json' '$SG/log' &&
    grep 'sbom:/ev/sources.spdx.json' '$SG/log' | grep -q -- '--only-fixed --fail-on high' &&
    [ -s '$SG/ctx/evidence/sources.spdx.json' ] && [ -s '$SG/ctx/evidence/grype-sources.txt' ]"
expect_fail "scan-image: a fixable critical or high in the compiled-in sources fails the gate" \
  "found by grype \(compiled-in sources\)" bash -c "$(declare -f gate srcgate); SG='$SG'; srcgate 2"
expect_fail "scan-image: an image with compiled-in sources that does not carry their list fails the gate" \
  "does not carry" bash -c "$(declare -f gate); SG='$SG'; gate 0 0 '$SG/src-img'"
expect_pass "scan-image: an image with no compiled-in source makes no sources pass" \
  bash -c "$(declare -f gate); SG='$SG'; gate 0 0 >/dev/null 2>&1; ! grep -q 'sbom:' '$SG/log'"
# ADR-008 rev 6 (story L.4): the main source's own CPE puts the image's list
# in the gate too, so an image that declares it and does not carry the list
# fails, as one with a compiledIn source does.
mkdir -p "$SG/cpe-img"
cp "$FIX/image-good/Containerfile" "$SG/cpe-img/"
sed 's#^  license: Apache-2.0#  license: Apache-2.0\
  cpe: "cpe:2.3:a:example:example:1.2.3:*:*:*:*:*:*:*"#' "$FIX/image-good/image.yaml" >"$SG/cpe-img/image.yaml"
expect_fail "scan-image: an image whose main source has a CPE and that does not carry the sources list fails the gate" \
  "does not carry" bash -c "$(declare -f gate); SG='$SG'; gate 0 0 '$SG/cpe-img'"
gvs=$(vex_image gate-vex-src "$gv_stmt") && cp "$SG/src-img/image.yaml" "$SG/src-img/Containerfile" "$gvs/"
expect_pass "scan-image: an image's VEX file is given to the compiled-in sources pass too" \
  bash -c "$(declare -f gate srcgate); SG='$SG'; NOW=$VEX_NOW srcgate 0 '$gvs' >/dev/null 2>&1; grep 'sbom:' '$SG/log' | grep -q -- '--vex'"

# ------------------------------------------------------------ scanner-db.sh
# The trivy and grype databases as one snapshot of our own (story DX.7 step 1,
# SA-10753): written only by scanner-db.yaml on main, read by every scan by
# digest. A stub engine plays crane, by subcommand, from a fixture registry
# directory: its tags, the digest a tag resolves to, the manifest, the layer.
SDB="$TMP/scanner-db"
mkdir -p "$SDB"
cat >"$SDB/engine" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$SDB_LOG"
case " $* " in
  *" ls "*) [ -z "${SDB_LS_FAIL:-}" ] || { echo "dial tcp: connection refused" >&2; exit 1; }; cat "$SDB_REG/tags" ;;
  *" digest "*) cat "$SDB_REG/digest" ;;
  *" manifest "*) cat "$SDB_REG/manifest.json" ;;
  *" blob "*) cat "$SDB_REG/layer" ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$SDB/engine"
sdb_sha() { { sha256sum "$1" 2>/dev/null || shasum -a 256 "$1"; } | cut -d' ' -f1; }
SDB_NOW=1798200000 # the time "now" in these cases
SDB_TAG=20261225T120000Z
sdb_registry() { # <name> [<created epoch> [<tag the snapshot says it is>]]: a registry holding one good snapshot
  local d="$SDB/$1" s="$SDB/$1/src"
  rm -rf "$d" && mkdir -p "$s/trivy/db" "$s/grype/6"
  echo trivy-db >"$s/trivy/db/trivy.db" && echo '{"UpdatedAt":"T"}' >"$s/trivy/db/metadata.json"
  echo grype-db >"$s/grype/6/vulnerability.db"
  jq -n --arg tag "${3:-$SDB_TAG}" --argjson e "${2:-$((SDB_NOW - 3600))}" \
    '{tag: $tag, created: "C", createdEpoch: $e, trivy: {image: "trivy@sha256:1", built: "TB"}, grype: {image: "grype@sha256:2", built: "GB"}}' >"$s/scanner-db.json"
  tar -C "$s" -czf "$d/layer" scanner-db.json trivy grype
  jq -nc --arg l "sha256:$(sdb_sha "$d/layer")" '{schemaVersion: 2, layers: [{digest: $l}]}' >"$d/manifest.json"
  echo "sha256:$(sdb_sha "$d/manifest.json")" >"$d/digest"
  printf 'latest\n20261224T000000Z\n%s\n' "$SDB_TAG" >"$d/tags"
  echo "$d"
}
sdb() { # <registry dir> <command> [VAR=value...]: scanner-db.sh <command> "$SDB/out"
  local reg=$1 cmd=$2
  shift 2
  rm -f "$SDB/log"
  env SDB_REG="$reg" SDB_LOG="$SDB/log" ENGINE="$SDB/engine" REGISTRY_AUTH_FILE=/nonexistent \
    SCANNER_DB_REPOSITORY=reg.example/scanner-db SCANNER_DB_NOW="$SDB_NOW" "$@" scripts/scanner-db.sh "$cmd" "$SDB/out"
}
sdb_pull_ok() { # <registry dir>: pull prints the digest, unpacks both databases, records the digest
  local out want
  want="reg.example/scanner-db@$(cat "$1/digest")"
  out=$(sdb "$1" pull 2>/dev/null) || return 1
  [ "$out" = "$want" ] || { echo "printed '$out', expected $want"; return 1; }
  [ -s "$SDB/out/trivy/db/trivy.db" ] && [ -s "$SDB/out/grype/6/vulnerability.db" ] || { echo "databases not unpacked"; return 1; }
  if ! { grep -qx "snapshot=$want" "$SDB/out/scanner-db.txt" && grep -qx "tag=$SDB_TAG" "$SDB/out/scanner-db.txt" &&
    grep -qx 'trivy_db_built=TB' "$SDB/out/scanner-db.txt" && grep -qx 'grype_db_built=GB' "$SDB/out/scanner-db.txt"; }; then
    cat "$SDB/out/scanner-db.txt"
    return 1
  fi
  # By digest, never by the tag alone, for the manifest and the layer.
  grep ' manifest ' "$SDB/log" | grep -q "reg.example/scanner-db@sha256:" && grep ' blob ' "$SDB/log" | grep -q "@sha256:"
}
sdb_refused() { # <pattern> <registry dir> [VAR=value...]: pull fails with the pattern and leaves no database
  local pattern=$1 out
  shift
  if out=$(sdb "$1" pull "${@:2}" 2>&1); then echo "pull passed: $out"; return 1; fi
  grep -Eq -- "$pattern" <<<"$out" || { echo "output did not match /$pattern/: $out"; return 1; }
  [ ! -e "$SDB/out/trivy" ] && [ ! -e "$SDB/out/grype" ] || { echo "a database was left in $SDB/out"; return 1; }
}
r=$(sdb_registry good)
expect_pass "scanner-db: pull fetches the newest snapshot by digest, unpacks both databases and records the digest" sdb_pull_ok "$r"
expect_pass "scanner-db: check on a pulled snapshot says use it" bash -c "$(declare -f sdb); SDB='$SDB' SDB_NOW=$SDB_NOW; sdb '$r' pull >/dev/null 2>&1 && [ \"\$(sdb '$r' check 2>/dev/null)\" = snapshot ]"
r=$(sdb_registry old $((SDB_NOW - 31 * 3600)))
expect_pass "scanner-db: pull refuses a snapshot older than SCANNER_DB_MAX_AGE (30 hours)" sdb_refused "31 hours old: older than SCANNER_DB_MAX_AGE \(30 hours\)" "$r"
expect_pass "scanner-db: SCANNER_DB_MAX_AGE is the limit" bash -c "$(declare -f sdb sdb_pull_ok); SDB='$SDB' SDB_NOW=$SDB_NOW SDB_TAG=$SDB_TAG; SCANNER_DB_MAX_AGE=40 sdb_pull_ok '$r'"
r=$(sdb_registry aging)
expect_fail "scanner-db: check refuses a snapshot that has grown too old since it was pulled" "older than SCANNER_DB_MAX_AGE" \
  bash -c "$(declare -f sdb); SDB='$SDB' SDB_NOW=$SDB_NOW; sdb '$r' pull >/dev/null 2>&1 || exit 0; SDB_NOW=$((SDB_NOW + 30 * 3600)) sdb '$r' check"
r=$(sdb_registry mismatch) && echo "sha256:$(printf other | { sha256sum 2>/dev/null || shasum -a 256; } | cut -d' ' -f1)" >"$r/digest"
expect_pass "scanner-db: pull refuses a manifest that does not match the digest its tag resolved to" sdb_refused "manifest of .* does not match its digest" "$r"
expect_pass "scanner-db: a digest mismatch is refused even when the fallback is on" sdb_refused "does not match its digest" "$r" SCANNER_DB_ON_MISSING=download
r=$(sdb_registry badlayer) && echo tampered >>"$r/layer"
expect_pass "scanner-db: pull refuses a layer that does not match the manifest" sdb_refused "layer of .* does not match its digest" "$r"
r=$(sdb_registry retagged "" 20261201T000000Z)
expect_pass "scanner-db: pull refuses a snapshot that says it is another tag" sdb_refused "says it is snapshot '20261201T000000Z'" "$r"
r=$(sdb_registry unreachable)
expect_pass "scanner-db: pull fails when the registry cannot be reached, and never falls back by default" \
  sdb_refused "could not list the snapshots.*SCANNER_DB_ON_MISSING=fail" "$r" SDB_LS_FAIL=1
r=$(sdb_registry empty) && echo latest >"$r/tags"
expect_pass "scanner-db: pull fails when the package holds no snapshot tag" sdb_refused "holds no snapshot" "$r"
r=$(sdb_registry fallback)
expect_pass "scanner-db: with SCANNER_DB_ON_MISSING=download a missing snapshot is said, and the scan downloads" \
  bash -c "$(declare -f sdb); SDB='$SDB' SDB_NOW=$SDB_NOW; sdb '$r' pull SDB_LS_FAIL=1 SCANNER_DB_ON_MISSING=download >/dev/null 2>&1 &&
    grep -qx snapshot=none '$SDB/out/scanner-db.txt' && grep -q '^reason=could not list' '$SDB/out/scanner-db.txt' &&
    [ \"\$(sdb '$r' check SCANNER_DB_ON_MISSING=download 2>/dev/null)\" = download ] && [ ! -e '$SDB/out/trivy' ]"
expect_fail "scanner-db: a fallback record is refused once the setting says fail" "SCANNER_DB_ON_MISSING=fail" \
  bash -c "$(declare -f sdb); SDB='$SDB' SDB_NOW=$SDB_NOW; sdb '$r' pull SDB_LS_FAIL=1 SCANNER_DB_ON_MISSING=download >/dev/null 2>&1; sdb '$r' check"
expect_fail "scanner-db: SCANNER_DB_ON_MISSING takes fail or download only" "must be fail or download" sdb "$r" pull SCANNER_DB_ON_MISSING=maybe
expect_fail "scanner-db: check without a pulled snapshot fails" "run scripts/scanner-db.sh pull" \
  bash -c "rm -rf '$SDB/out'; mkdir -p '$SDB/out'; $(declare -f sdb); SDB='$SDB' SDB_NOW=$SDB_NOW; sdb '$r' check"
# build, with the scanners played by the stub: what scanner-db.yaml runs.
# grype as the image's root user makes its schema directory (6/) mode 0700,
# so the runner's own user cannot read what it downloaded (the first run on
# main, 2026-12-25, run 51846894101: "a scanner wrote no database"); the stub
# plays that with mode 000. As the runner's user it needs a writable TMPDIR:
# the image's /tmp is root's ("unable to create listing temp file").
cat >"$SDB/build-engine" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$SDB_LOG"
mount() { for a in "$@"; do case "$a" in *:"$MP") echo "${a%:"$MP"}" ;; esac; done; }
me="--user $(id -u):$(id -g)"
case " $* " in
  *" --download-db-only "*) [ -n "${SDB_NO_TRIVY:-}" ] && exit 0; d=$(MP=/cache mount "$@"); mkdir -p "$d/db"; echo t >"$d/db/trivy.db"; echo '{"UpdatedAt":"TB"}' >"$d/db/metadata.json" ;;
  *" db update "*)
    d=$(MP=/db mount "$@")
    case " $* " in
      *" $me "*) case " $* " in *" -e TMPDIR="*) ;; *) echo "unable to create listing temp file: open /tmp/grype-db-listing1: permission denied" >&2; exit 1 ;; esac ;;
    esac
    mkdir -p "$d/6"; echo g >"$d/6/vulnerability.db"; echo now >"$d/6/last_update_check"
    case " $* " in *" $me "*) ;; *) chmod 000 "$d/6" ;; esac
    ;;
  *" db status "*) echo '{"schemaVersion":"v6","built":"GB"}' ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$SDB/build-engine"
sdb_build() { # [VAR=value...]: scanner-db.sh build with no repository
  local rc=0
  rm -f "$SDB/log"
  env SDB_LOG="$SDB/log" ENGINE="$SDB/build-engine" SCANNER_DB_NOW="$SDB_NOW" "$@" scripts/scanner-db.sh build "$SDB/build" || rc=$?
  # What the stub's "root" left unreadable must not outlive the case (the
  # test directory is removed at the end).
  [ ! -d "$SDB/build" ] || chmod -R u+rwx "$SDB/build"
  return "$rc"
}
sdb_build_ok() {
  local out tag
  out=$(sdb_build SDB_NO_TRIVY= 2>/dev/null) || return 1
  tag=$(sed -n 's/^tag=//p' <<<"$out")
  [[ "$tag" =~ ^[0-9]{8}T[0-9]{6}Z$ ]] || { echo "tag '$tag'"; return 1; }
  rm -rf "$SDB/unpacked" && mkdir -p "$SDB/unpacked" && tar -xzf "$SDB/build/out/layer.tar.gz" -C "$SDB/unpacked" || return 1
  [ "$(jq -r .tag "$SDB/unpacked/scanner-db.json")" = "$tag" ] && [ "$(jq -r .createdEpoch "$SDB/unpacked/scanner-db.json")" = "$SDB_NOW" ] &&
    [ "$(jq -r '.trivy.built + " " + .grype.built' "$SDB/unpacked/scanner-db.json")" = "TB GB" ] &&
    [ -s "$SDB/unpacked/trivy/db/trivy.db" ] && [ -s "$SDB/unpacked/grype/6/vulnerability.db" ] &&
    [ ! -e "$SDB/unpacked/grype/6/last_update_check" ] || { find "$SDB/unpacked"; cat "$SDB/unpacked/scanner-db.json"; return 1; }
}
expect_pass "scanner-db: build packs both databases and their build times, under a tag of its UTC time" sdb_build_ok
expect_pass "scanner-db: build runs the scanners as the runner's user, with a TMPDIR of its own, so it can read what they wrote" \
  bash -c "$(declare -f sdb_build); SDB='$SDB' SDB_NOW=$SDB_NOW; sdb_build >/dev/null 2>&1 &&
    [ \$(grep -E ' --download-db-only | db update$' '$SDB/log' | grep -c -- '--user $(id -u):$(id -g)') = 2 ] && [ ! -e '$SDB/build/tmp' ]"
expect_fail "scanner-db: build with a database missing fails and pushes nothing" "wrote no database" sdb_build SDB_NO_TRIVY=1
expect_pass "scanner-db: build with a database missing does not reach crane" bash -c "$(declare -f sdb_build); SDB='$SDB' SDB_NOW=$SDB_NOW; ! sdb_build SDB_NO_TRIVY=1 >/dev/null 2>&1; ! grep -q crane '$SDB/log'"

# A pull request cannot write a shared cache (DX.7): its code runs on the
# runner, so no job a pull request can start holds packages: write, and only
# scanner-db.yaml, on main, runs scanner-db.sh build.
shared_cache_writers() { # <workflow files...>
  local f bad=0 triggers job runs cond perm sec grp queue
  for f in "$@"; do
    triggers=$(awk '/^on:/ { on = 1; next } on && /^[^ #]/ { exit } on && /^  [a-z_]+:/ { sub(/:.*/, ""); sub(/^ +/, ""); print }' "$f")
    if grep -qxE 'pull_request|pull_request_target|workflow_call' <<<"$triggers"; then
      while IFS='|' read -r job runs cond perm sec grp queue; do
        [[ "$perm" == *packages:write* ]] || continue
        if [[ "$cond" != *"github.event_name != 'pull_request'"* || "$cond" != *"github.ref == 'refs/heads/main'"* ]]; then
          echo "$f: job $job holds packages: write in a workflow a pull request can start, without refusing pull requests and every ref but main in its if:"
          bad=1
        fi
      done < <(workflow_jobs "$f")
      if grep -vE '^[[:space:]]*#' "$f" | grep -q 'scanner-db.sh build'; then
        echo "$f: runs scanner-db.sh build in a workflow a pull request can start"
        bad=1
      fi
    fi
    if grep -vE '^[[:space:]]*#' "$f" | grep -q 'scanner-db.sh build' && [ "$(basename "$f")" != scanner-db.yaml ]; then
      echo "$f: runs scanner-db.sh build; only scanner-db.yaml may"
      bad=1
    fi
    if [ "$(basename "$f")" = scanner-db.yaml ]; then
      [ "$(printf '%s\n' "$triggers" | sort | paste -sd' ' -)" = "schedule workflow_dispatch" ] || {
        echo "$f: triggers '$(paste -sd' ' - <<<"$triggers")': only schedule and workflow_dispatch"
        bad=1
      }
      while IFS='|' read -r job runs cond perm sec grp queue; do
        [[ "$cond" == *"github.ref == 'refs/heads/main'"* ]] || { echo "$f: job $job does not refuse every ref but main in its if:"; bad=1; }
      done < <(workflow_jobs "$f")
    fi
  done
  return $bad
}
expect_pass "workflows: a pull request cannot write a shared cache (no packages: write, no scanner-db.sh build)" \
  shared_cache_writers "${WORKFLOW_FILES[@]}"
mkdir -p "$TMP/cache-wf"
awk '{ print } /^  workflow_dispatch:$/ { print "  pull_request:" }' .github/workflows/scanner-db.yaml >"$TMP/cache-wf/scanner-db.yaml"
expect_fail "workflows: scanner-db.yaml with a pull_request trigger is rejected" "only schedule and workflow_dispatch" \
  shared_cache_writers "$TMP/cache-wf/scanner-db.yaml"
expect_fail "workflows: and its build in a workflow pull requests start is rejected" "runs scanner-db.sh build in a workflow a pull request can start" \
  shared_cache_writers "$TMP/cache-wf/scanner-db.yaml"
mkdir -p "$TMP/cache-wf/noguard"
grep -v "^    if: \${{ github.ref == 'refs/heads/main' }}$" .github/workflows/scanner-db.yaml >"$TMP/cache-wf/noguard/scanner-db.yaml"
expect_fail "workflows: scanner-db.yaml without its main-only guard is rejected" "does not refuse every ref but main" \
  shared_cache_writers "$TMP/cache-wf/noguard/scanner-db.yaml"
sed -e 's/^name: scanner-db$/name: other/' "$TMP/cache-wf/noguard/scanner-db.yaml" >"$TMP/cache-wf/other.yaml"
expect_fail "workflows: another workflow that runs scanner-db.sh build is rejected" "only scanner-db.yaml may" \
  shared_cache_writers "$TMP/cache-wf/other.yaml"
sed -e 's/^    if: .*images.yaml.*//' -e 's/      packages: read # the tags.*/      packages: write/' .github/workflows/images.yaml >"$TMP/cache-wf/images.yaml"
expect_fail "workflows: a pull-request job with packages: write is rejected" "job image holds packages: write" \
  shared_cache_writers "$TMP/cache-wf/images.yaml"

# ------------------------------------------------------------ test-gate.sh
# SA-10710: when the control (zlib v1.4 on UBI minimal) does not pass the
# gate, the message names the packages the scanners found and the usual
# cause: a branch that pins UBI minimal older than main does. A stub engine
# and a stub scan-image.sh play the build and the scanners.
TG="$TMP/test-gate"
tg_repo() { # <control's trivy report> <control's grype report>: a checkout whose scanners report these for the control
  rm -rf "$TG" && mkdir -p "$TG/scripts" "$TG/tests/fixtures" "$TG/bin"
  cp scripts/test-gate.sh scripts/lib.sh "$TG/scripts/" && cp tools.env "$TG/"
  cp -R "$FIX/gate-zlib" "$FIX/gate-erlang" "$TG/tests/fixtures/"
  # shellcheck disable=SC2016 # the stub's own argument
  printf '#!/usr/bin/env bash\necho "{}" >"$2"\n' >"$TG/scripts/sources-sbom.sh"
  printf '%s\n' "$1" >"$TG/control-trivy.txt" && printf '%s\n' "$2" >"$TG/control-grype.txt"
  # shellcheck disable=SC2016 # the stub's own variables
  printf '#!/usr/bin/env bash\nev="$3/evidence"; mkdir -p "$ev"\ncase "$1" in\n  *:vulnerable) echo "CVE-2026-22184 zlib" >"$ev/trivy.txt"; : >"$ev/grype.txt"; echo "zlib  1.3  1.4  binary  CVE-2026-22184  High" >"$ev/grype-sources.txt"; exit 1 ;;\n  *) cp "%s/control-trivy.txt" "$ev/trivy.txt"; cp "%s/control-grype.txt" "$ev/grype.txt"; echo "scan-image: fixable CRITICAL or HIGH vulnerabilities found"; exit 1 ;;\nesac\n' "$TG" "$TG" >"$TG/scripts/scan-image.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$TG/bin/engine"
  chmod +x "$TG"/scripts/*.sh "$TG/bin/engine"
}
tg() { ENGINE="$TG/bin/engine" GATE_OUT="$TG/out" "$TG/scripts/test-gate.sh"; }
TG_TRIVY='┌──────────────┬─────────────────┬──────────┬────────┬───────────────────┬───────────────┬───────┐
│   Library    │  Vulnerability  │ Severity │ Status │ Installed Version │ Fixed Version │ Title │
├──────────────┼─────────────────┼──────────┼────────┼───────────────────┼───────────────┼───────┤
│ shadow-utils │ CVE-2026-150246 │ HIGH     │ fixed  │ 2:4.9-12.el9      │ 2:4.9-13.el9  │ x     │
│              │ CVE-2026-150247 │          │        │                   │               │       │
├──────────────┼─────────────────┼──────────┼────────┼───────────────────┼───────────────┼───────┤
│ libxml2      │ CVE-2026-1111   │ HIGH     │ fixed  │ 2.9.13-9.el9      │ 2.9.13-10.el9 │ y     │
└──────────────┴─────────────────┴──────────┴────────┴───────────────────┴───────────────┴───────┘'
TG_GRYPE='NAME          INSTALLED     FIXED IN      TYPE  VULNERABILITY    SEVERITY  EPSS  RISK
shadow-utils  2:4.9-12.el9  2:4.9-13.el9  rpm   CVE-2026-150246  High      0.1%  0.1
openssl-libs  1:3.2.2-6     1:3.2.2-7     rpm   CVE-2026-2222    High      0.1%  0.1'
tg_repo "$TG_TRIVY" "$TG_GRYPE"
expect_fail "test-gate: a control that is not clean names the packages the scanners found (SA-10710)" \
  "control is not clean.*shadow-utils, libxml2, openssl-libs|control is not clean.*libxml2, openssl-libs, shadow-utils" tg
expect_fail "test-gate: and says a base pin older than main's is the usual cause, and the fix (SA-10710)" \
  "older than main.*merge main, or move UBI_MINIMAL_IMAGE" tg
expect_pass "test-gate: the control's packages are its own, not the vulnerable case's (zlib) (SA-10710)" \
  bash -c "$(declare -f tg); TG='$TG'; ! tg 2>&1 | grep -q 'In the control:.*zlib'"
tg_repo "" ""
expect_fail "test-gate: a control that failed with no package in the reports says so, and still fails (SA-10710)" \
  "control is not clean.*no package named in the scanners' reports" tg

# ------------------------------------------------------------ site-data.sh
# The catalogue site's data (story S.1). Offline: no registry, GitHub or Red
# Hat lookups. Three images: one public with a deviation, one not declared
# public (private: listed, with no address that pulls without credentials;
# ADR-002 rev 24), one public with a stale redhat: block, which the site
# ignores (ADR-002 rev 27).
SD="$TMP/site-data"
mkdir -p "$SD/images/pub/patches" "$SD/images/priv" "$SD/images/listed" "$SD/stacks/pair" "$SD/out"
# The products (story S.2): pub and priv are one product; listed is its own.
# Every site-data.sh run of this section reads this file unless it says otherwise.
echo '[{"id":"pair-product","name":"Pair","category":"Database","summary":"Two parts","images":["pub","priv"]}]' >"$SD/products.json"
export SITE_PRODUCTS="$SD/products.json"
sd_image() { # <name> <extra yaml appended>
  sed "s/^name: image-good/name: $1/" "$FIX/image-good/image.yaml" >"$SD/images/$1/image.yaml"
  cp "$FIX/image-good/Containerfile" "$SD/images/$1/Containerfile"
  printf '%b' "$2" >>"$SD/images/$1/image.yaml"
}
sd_image pub 'staging:\n  visibility: public\ndeviations:\n  - patch: patches/0001-bump.patch\n    reason: a fix upstream has not released\n    fixes: [CVE-2026-0001]\n    bumps:\n      - example.com/dep v1.0.0 -> v1.0.1\n    upstreamPR: none yet\n'
sed -i.bak 's/^consumers: \[\]/consumers: [product-one]/' "$SD/images/pub/image.yaml" && rm -f "$SD/images/pub/image.yaml.bak"
sed -i.bak "s|^test:|test:\\
  securityProfile: $PROFILE_OK|" "$SD/images/pub/image.yaml" && rm -f "$SD/images/pub/image.yaml.bak"
sd_image priv ''
sd_image listed 'staging:\n  visibility: public\n'
printf 'redhat:\n  componentId: "0123456789abcdef01234567"\n' >>"$SD/images/listed/image.yaml"
printf 'pub\nlisted\n' >"$SD/stacks/pair/images"
printf '[{"name":"external-db","address":"registry.example/db","status":"Not assessed by our CVE gate","note":"n"}]\n' >"$SD/external.json"
# One chart the factory builds (ADR-012 rev 4, rule 21): charts/kv/chart.yaml,
# the ledger, and charts/kv/chart/Chart.yaml, the wrapper. Image pub declares
# it as a local chart (rule 23), so its chart test is the chart's test.
mkdir -p "$SD/charts/kv/chart"
cat >"$SD/charts/kv/chart.yaml" <<'LEDGER'
kind: chart
name: kv
displayName: Stakater build of KV, as a chart
summary: Upstream's KV chart with our image by approved digest
upstream:
  chart: kv
  version: "2.0.0"
  appVersion: "1.0.0"
  license: BSD-3-Clause
  repo: https://github.com/example/kv-helm
  sha256: "0000000000000000000000000000000000000000000000000000000000000000"
overrides:
  - path: image.registry
    value: ghcr.io
    reason: our image is the default
  - path: auth.enabled
    value: true
    reason: upstream ships no authentication
images:
  - name: pub
    job: the datastore
    reference: ghcr.io/stakater/ubi/pub@sha256:0000000000000000000000000000000000000000000000000000000000000000
    approved: true
  - name: exporter
    job: metrics
    reference: null
    approved: false
    offByDefault: metrics.enabled
    note: Not built
LEDGER
printf 'apiVersion: v2\nname: stakater-kv\ntype: application\nversion: 0.1.0\nappVersion: "1.0.0"\n' >"$SD/charts/kv/chart/Chart.yaml"
sed -i.bak 's#^charts:#charts:\
  - name: kv\
    local: charts/kv/chart\
    version: "0.1.0"\
    helmTest: true#' "$SD/images/pub/image.yaml" && rm -f "$SD/images/pub/image.yaml.bak"
site_data() { SITE_OFFLINE=1 SITE_IMAGES_DIR="$SD/images" SITE_STACKS_DIR="$SD/stacks" SITE_CHARTS_DIR="$SD/charts" SITE_EXTERNAL="$SD/external.json" scripts/site-data.sh "$1"; }
sdq() { jq -e "$1" "$SD/out/catalog.json" >/dev/null; } # sdq <jq filter that must be true>
expect_pass "site-data: writes catalog.json" site_data "$SD/out"
expect_pass "site-data: lists every image, public or private (ADR-002 rev 24)" sdq '[.images[].name] | sort == ["listed","priv","pub"]'
# Several images at once (SA-10397): the result is the same, in the same order,
# as one at a time, but for the times it was generated.
site_workers() { # <workers> <out>
  SITE_WORKERS=$1 site_data "$2" && (cd "$2" && find . -type f -name '*.json' | LC_ALL=C sort | while IFS= read -r f; do echo "$f"; jq -S 'del(.generated)' "$f"; done) >"$2.all"
}
site_same() { site_workers 1 "$SD/out-w1" && site_workers 5 "$SD/out-w5" && [ -s "$SD/out-w1.all" ] && cmp "$SD/out-w1.all" "$SD/out-w5.all"; }
expect_pass "site-data: several images at a time give what one at a time gives" site_same
expect_fail "site-data: a number of workers that is not one fails" "SITE_WORKERS" env SITE_WORKERS=0 SITE_OFFLINE=1 SITE_IMAGES_DIR="$SD/images" SITE_STACKS_DIR="$SD/stacks" SITE_EXTERNAL="$SD/external.json" scripts/site-data.sh "$SD/out-w0"
expect_pass "site-data: a private image is listed, with visibility private and no anonymous pull address" \
  sdq '.images[] | select(.name=="priv") | .visibility == "private" and .repository == null'
# Every GHCR package is private since 2026-12-31 (the owner): an image whose
# image.yaml still declares public (DS.3 removes the line image by image) is
# private on the site, with no address (story S.2).
expect_pass "site-data: an image still declared public is private on the site, with no address (owner 2026-12-31, S.2)" \
  sdq '[.images[] | .visibility] == ["private","private","private"] and ([.images[].repository] | all(. == null))'
# No ghcr.io/stakater/ubi reference for a private image anywhere the page reads.
sd_no_private_ref() {
  [ -f "$SD/out/details/priv.json" ] &&
    ! jq -c '.images[] | select(.name=="priv")' "$SD/out/catalog.json" | grep -q 'ghcr\.io/stakater/ubi' &&
    ! grep -q 'ghcr\.io/stakater/ubi' "$SD/out/details/priv.json"
}
expect_pass "site-data: the page data carries no ghcr.io/stakater/ubi pull reference for a private image" sd_no_private_ref
expect_pass "site-data: the upstream pin and licence are carried over" \
  sdq '.images[] | select(.name=="pub") | .upstream.version == "v1.2.3" and .upstream.commit == "0123456789abcdef0123456789abcdef01234567" and .upstream.license == "Apache-2.0"'
expect_pass "site-data: deviations are carried over; the products that use an image are not (owner, 2026-12-18)" \
  sdq '.images[] | select(.name=="pub") | (has("consumers") | not) and .deviations[0].fixes == ["CVE-2026-0001"] and .deviations[0].upstreamPR == "none yet"'
# What a build adds on top of upstream (owner, 2027-01-02: "what exactly that
# build includes like what did we add on top"): each deviation's kind, patch
# and files; the build stages with the image and digest each comes from; the
# extra sources, and which are compiled in.
expect_pass "site-data: a deviation carries its kind, its patch and the files it changes" \
  sdq '.images[] | select(.name=="pub") | .deviations[0].kind == "dependency" and .deviations[0].patch == "patches/0001-bump.patch" and .deviations[0].reason == "a fix upstream has not released" and .deviations[0].files == []'
expect_pass "site-data: the build stages are named with the image and digest each comes from, from the Containerfile" \
  sdq '.images[] | select(.name=="pub") | .buildStages == [{name: "build", ref: "docker.io/library/golang:1.27.3@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}] and .extraSources == []'
expect_pass "site-data: a declared security profile is carried over, and none is null" \
  sdq '(.images[] | select(.name=="pub") | .checks.securityProfile) == { capabilities: ["CHOWN", "DAC_READ_SEARCH"], reason: "opens files by handle" }
    and ([.images[] | select(.name!="pub") | .checks.securityProfile] | all(. == null))'
sd_no_ref_at_all() { ! grep -rq 'ghcr\.io/stakater/ubi/\(pub\|priv\|listed\)' "$SD/out"; }
expect_pass "site-data: no generated file names any image's GHCR address (S.2)" sd_no_ref_at_all
expect_pass "site-data: the base image and its digest come from the Containerfile" \
  sdq '.images[] | select(.name=="pub") | (.base.image | test("ubi")) and (.base.digest | test("^sha256:[a-f0-9]{64}$"))'
expect_pass "site-data: no image has a Red Hat status, not even one with a stale component ID (ADR-002 rev 27)" \
  sdq '[.images[] | has("redhat")] | any | not'
expect_pass "site-data: offline, no release is listed and none is marked verified" \
  sdq '[.images[] | .releases | length] == [0,0,0] and ([.images[].releases[]? | select(.provenance == "verified")] | length == 0)'
expect_pass "site-data: the stacks an image is in are named" sdq '.images[] | select(.name=="pub") | .stacks == ["pair"]'
expect_pass "site-data: images used from elsewhere are carried over" sdq '.external[0].name == "external-db"'
# Products (story S.2): site/products.json groups images; every other image is
# a product of its own, its category from its tags; a chart joins the product
# of its id or is its own; the grouping is never guessed.
expect_pass "site-data products: a listed product holds its images, with its name, category and summary" \
  sdq '.products[] | select(.id == "pair-product") | .name == "Pair" and .category == "Database" and .summary == "Two parts" and .images == ["pub","priv"] and .upstream == ["https://github.com/example/example"]'
expect_pass "site-data products: an unlisted image is a product of its own, named without 'Stakater build of', its category from its tags" \
  sdq '.products[] | select(.id == "listed") | .images == ["listed"] and (.name | startswith("Stakater build of") | not) and (.category | type == "string" and length > 0)'
expect_pass "site-data products: every image is in exactly one product" \
  sdq '[.products[].images[]] | sort == ["listed","priv","pub"]'
expect_pass "site-data products: a chart with no product of its id is a product of its own" \
  sdq '.products[] | select(.id == "kv") | .charts == ["kv"] and .images == [] and .category == "Helm chart"'
sd_products_fail() { # <products json> <out>
  echo "$1" >"$SD/products-bad.json" && mkdir -p "$2" &&
    SITE_PRODUCTS="$SD/products-bad.json" SITE_OFFLINE=1 SITE_IMAGES_DIR="$SD/images" SITE_STACKS_DIR="$SD/stacks" SITE_CHARTS_DIR="$SD/charts" SITE_EXTERNAL="$SD/external.json" scripts/site-data.sh "$2"
}
expect_fail "site-data products: an image in two products fails" "in two products: pub" \
  sd_products_fail '[{"id":"a","name":"A","category":"X","images":["pub"]},{"id":"b","name":"B","category":"X","images":["pub"]}]' "$SD/out-p1"
expect_fail "site-data products: a listed image that does not exist fails" "no such image: ghost" \
  sd_products_fail '[{"id":"a","name":"A","category":"X","images":["ghost"]}]' "$SD/out-p2"
expect_fail "site-data products: a product id that names an image it does not hold fails" "does not hold: listed" \
  sd_products_fail '[{"id":"listed","name":"A","category":"X","images":["pub"]}]' "$SD/out-p3"
expect_fail "site-data products: a malformed products file fails" "must be an array" \
  sd_products_fail '{"id":"a"}' "$SD/out-p4"
sd_categories() { # the categories CATEGORY_JQ gives, first rule that applies
  local def
  def=$(sed -n "/^CATEGORY_JQ='\$/,/^'\$/p" scripts/site-data.sh | sed '1d;$d')
  [ -n "$def" ] || { echo "no CATEGORY_JQ in scripts/site-data.sh"; return 1; }
  jq -en "$def"'
    [ {kind: "xpkg", tags: ["database"]}, {tags: ["mariadb", "database", "operator"]}, {tags: ["postgresql", "database"]},
      {tags: ["nginx", "web-server"]}, {tags: ["kubectl"]}, {tags: ["java", "jre"]} ] | map(category)
    == ["Crossplane package", "Kubernetes operator", "Database", "Networking", "Kubernetes component", "Language runtime"]' >/dev/null
}
expect_pass "site-data products: the categories by tag, first rule that applies" sd_categories
# What a product page needs of each image (story S.2).
expect_pass "site-data: an image carries its kind, upstream's image at this version or why there is none, and its parity records" \
  sdq '.images[] | select(.name=="pub") | .kind == "container" and (has("upstreamImage")) and (has("noUpstreamImage")) and (.parity | type == "array")'
expect_pass "site-data: an image carries its SBOM status, unknown offline" sdq '[.images[].sbom] == ["unknown","unknown","unknown"]'
expect_pass "site-data: it says when and from what it was generated" sdq '(.generated | test("^20[0-9]{2}-")) and (.offline == true)'
# Details per image (container configuration, SBOM, scan, signature). Offline
# none of it can be read, and the site must say so, not show an empty result.
expect_pass "site-data: every listed image has a details file" \
  bash -c "[ -f '$SD/out/details/pub.json' ] && [ -f '$SD/out/details/listed.json' ] && [ -f '$SD/out/details/priv.json' ]"
sdd() { jq -e "$1" "$SD/out/details/pub.json" >/dev/null; }
expect_pass "site-data: offline, the scan is unknown and carries no counts, not zero findings" \
  sdd '.scan.status == "unknown" and (.scan | has("total") | not) and (.scan.findings == null)'
expect_pass "site-data: offline, the SBOM is unknown, not an empty package list" \
  sdd '.sbom.status == "unknown" and (.sbom.packages == null)'
expect_pass "site-data: offline, the signature is unknown, never verified" sdd '.signature == "unknown"'
expect_pass "site-data: offline, the container configuration is absent" sdd '.container == null'
expect_pass "site-data: the catalogue carries the scan summary of each image, unknown offline" \
  sdq '[.images[].scan.status] == ["unknown","unknown","unknown"] and ([.images[].scan | has("total")] | any | not)'
# Images used from elsewhere (Red Hat's) are scanned too, when online. Offline
# their scan is unknown, never clean.
expect_pass "site-data: offline, an image used from elsewhere has an unknown scan with no counts" \
  sdq '.external[0].scan.status == "unknown" and (.external[0].scan | has("total") | not)'
expect_pass "site-data: an image used from elsewhere keeps its hand-written fields" \
  sdq '.external[0].address == "registry.example/db" and .external[0].note == "n"'
mkdir -p "$SD/empty/images" "$SD/empty/out"
expect_fail "site-data: no image at all fails; an empty site is never published" "no image" \
  env SITE_OFFLINE=1 SITE_IMAGES_DIR="$SD/empty/images" SITE_STACKS_DIR="$SD/stacks" SITE_EXTERNAL="$SD/external.json" scripts/site-data.sh "$SD/empty/out"
mkdir -p "$SD/broken/images/bad" "$SD/broken/out" && printf 'kind: container\nname: [unclosed\n' >"$SD/broken/images/bad/image.yaml"
expect_fail "site-data: a manifest that cannot be read fails, the image is not skipped" "bad" \
  env SITE_OFFLINE=1 SITE_IMAGES_DIR="$SD/broken/images" SITE_STACKS_DIR="$SD/stacks" SITE_EXTERNAL="$SD/external.json" scripts/site-data.sh "$SD/broken/out"

# The charts the factory builds (owner, 2026-12-23): each from its ledger and
# its wrapper's Chart.yaml. Charts are private, as the packages are (ADR-002
# rev 23): no address, no pull reference, whatever the ledger records.
expect_pass "site-data: a chart is listed with its version, app version and the upstream chart it wraps" \
  sdq '.charts == [.charts[0]] and (.charts[0] | .name == "kv" and .chart.name == "stakater-kv" and .chart.version == "0.1.0" and .chart.appVersion == "1.0.0"
    and .upstream == {chart: "kv", version: "2.0.0", repo: "https://github.com/example/kv-helm", license: "BSD-3-Clause"}
    and .summary == "Upstream'"'"'s KV chart with our image by approved digest" and .overrides == 2)'
expect_pass "site-data: a chart names the images it runs, and which of them the catalogue holds" \
  sdq '.charts[0].images == [{name: "pub", catalogue: "pub", job: "the datastore", inCatalogue: true, offByDefault: null, note: null},
    {name: "exporter", catalogue: null, job: "metrics", inCatalogue: false, offByDefault: "metrics.enabled", note: "Not built"}]'
expect_pass "site-data: a chart's test is the chart test of each image that declares it" \
  sdq '.charts[0].tests == [{image: "pub", script: "scripts/chart-test.sh", helmTest: true}]'
expect_pass "site-data: a chart is private and the data names no address or pull reference for it" \
  bash -c "jq -e '.charts[0].visibility == \"private\" and (.charts[0] | has(\"repository\") | not)' '$SD/out/catalog.json' >/dev/null && ! jq -c '.charts' '$SD/out/catalog.json' | grep -qE 'ghcr\.io|oci://|sha256:'"
mkdir -p "$SD/nocharts-out"
expect_pass "site-data: with no chart directory the chart list is empty, not an error" \
  bash -c "SITE_OFFLINE=1 SITE_IMAGES_DIR='$SD/images' SITE_STACKS_DIR='$SD/stacks' SITE_CHARTS_DIR='$SD/no-such-charts' SITE_EXTERNAL='$SD/external.json' scripts/site-data.sh '$SD/nocharts-out' && jq -e '.charts == []' '$SD/nocharts-out/catalog.json' >/dev/null"
mkdir -p "$SD/badcharts/kv" "$SD/badcharts-out" && cp "$SD/charts/kv/chart.yaml" "$SD/badcharts/kv/"
expect_fail "site-data: a chart without its wrapper's Chart.yaml fails, the chart is not skipped" "kv" \
  env SITE_OFFLINE=1 SITE_IMAGES_DIR="$SD/images" SITE_STACKS_DIR="$SD/stacks" SITE_CHARTS_DIR="$SD/badcharts" SITE_EXTERNAL="$SD/external.json" scripts/site-data.sh "$SD/badcharts-out"
# A chart the factory writes (ADR-012 rev 6, its third case; story C.3, the
# Redis chart): source stakater, no upstream. Its licence is the ledger's, its
# version the chart's own; it names its image by `image:`, a reference whose
# repository is the catalogue's name, and the image that declares it may run
# it in several scenarios. The live site broke on one (2026-12-28: the data
# said upstream null and version "null", and the page read upstream.repo).
mkdir -p "$SD/own/charts/kvs/chart" "$SD/own/out" && cp -R "$SD/images" "$SD/own/images" && cp -R "$SD/charts/kv" "$SD/own/charts/"
cat >"$SD/own/charts/kvs/chart.yaml" <<'LEDGER'
kind: chart
name: kvs
source: stakater
displayName: Stakater KVS chart
summary: KVS on our image by approved digest
license: Apache-2.0
images:
  - name: kvs
    image: ghcr.io/stakater/ubi/pub@sha256:0000000000000000000000000000000000000000000000000000000000000000
decisions: []
off: []
policyExceptions: []
LEDGER
printf 'apiVersion: v2\nname: kvs\ntype: application\nversion: 0.2.0\nappVersion: "1.0.0"\n' >"$SD/own/charts/kvs/chart/Chart.yaml"
sed -i.bak 's#^charts:#charts:\
  - name: kvs\
    local: charts/kvs/chart\
    version: "0.2.0"\
    helmTest: true\
  - name: kvs\
    local: charts/kvs/chart\
    version: "0.2.0"\
    helmTest: true#' "$SD/own/images/pub/image.yaml" && rm -f "$SD/own/images/pub/image.yaml.bak"
expect_pass "site-data: a chart the factory writes (source stakater) is listed as ours, with no upstream" \
  bash -c "SITE_OFFLINE=1 SITE_IMAGES_DIR='$SD/own/images' SITE_STACKS_DIR='$SD/stacks' SITE_CHARTS_DIR='$SD/own/charts' SITE_EXTERNAL='$SD/external.json' scripts/site-data.sh '$SD/own/out' &&
    jq -e '.charts[] | select(.name == \"kvs\") | .source == \"stakater\" and .upstream == null and .license == \"Apache-2.0\"
      and .chart == {name: \"kvs\", version: \"0.2.0\", appVersion: \"1.0.0\"} and .overrides == 0' '$SD/own/out/catalog.json' >/dev/null"
expect_pass "site-data: a wrapped upstream chart says source upstream" \
  jq -e '.charts[] | select(.name == "kv") | .source == "upstream" and .license == "BSD-3-Clause"' "$SD/own/out/catalog.json"
# Its published versions (story DS.6): offline, none, never a guess.
expect_pass "site-data: offline, every chart's published versions are none" \
  jq -e '.charts | length > 0 and all(.published == [])' "$SD/own/out/catalog.json"
expect_pass "site-data: no chart's data holds the string null" \
  bash -c "! jq -c '.charts' '$SD/own/out/catalog.json' | grep -q '\"null\"'"
expect_pass "site-data: an image a chart names by reference is found in the catalogue by its repository" \
  jq -e '.charts[] | select(.name == "kvs") | .images == [{name: "kvs", catalogue: "pub", job: null, inCatalogue: true, offByDefault: null, note: null}]' "$SD/own/out/catalog.json"
expect_pass "site-data: an image that runs a chart in several scenarios is one chart test, not one per scenario" \
  jq -e '.charts[] | select(.name == "kvs") | .tests == [{image: "pub", script: "scripts/chart-test.sh", helmTest: true}]' "$SD/own/out/catalog.json"

# Test history (T.2 step 6): with a history checkout, the last run and the
# runs of the last days are shown; a missing history is unknown, never passing.
HIST="$SD/history/runs/pub"
mkdir -p "$HIST/a" "$HIST/b" "$HIST/old"
now=$(date +%s)
printf '{"timestamp":%s,"image":"pub","trigger":"publish","ref":"ghcr.io/stakater/ubi/pub@sha256:aa","tag":"v1.2.3-1"}' $((now - 7200)) >"$HIST/a/started.json"
printf '{"timestamp":%s,"passed":true,"result":"SUCCESS","metadata":{"platform":"kind","kubernetes-version":"v1.36.4"}}' $((now - 7000)) >"$HIST/a/finished.json"
printf '[{"name":"smoke: serves","result":"passed"}]' >"$HIST/a/cases.json"
printf '{"timestamp":%s,"image":"pub","trigger":"retest","ref":"ghcr.io/stakater/ubi/pub@sha256:aa","tag":"v1.2.3-1"}' $((now - 600)) >"$HIST/b/started.json"
printf '{"timestamp":%s,"passed":false,"result":"FAILURE","metadata":{"platform":"openshift","openshift-version":"4.20.3","kubernetes-version":"v1.33.5"}}' $((now - 500)) >"$HIST/b/finished.json"
printf '[{"name":"smoke: serves","result":"passed"},{"name":"functional: stores","result":"failed"}]' >"$HIST/b/cases.json"
mkdir -p "$HIST/c"
printf '{"timestamp":%s,"image":"pub","trigger":"retest","ref":"ghcr.io/stakater/ubi/pub@sha256:aa","tag":"v1.2.3-1"}' $((now - 3600)) >"$HIST/c/started.json"
printf '{"timestamp":%s,"passed":true,"result":"SUCCESS","metadata":{"platform":"openshift","openshift-version":"4.20.2","kubernetes-version":"v1.33.4"}}' $((now - 3500)) >"$HIST/c/finished.json"
printf '[{"name":"smoke: serves","result":"passed"},{"name":"smoke: ran on OpenShift 4.20.2","result":"passed"},{"name":"smoke: serves twice","result":"passed"}]' >"$HIST/c/cases.json"
# a (publish) and d (re-test): kind runs with kind-only checks (the UID it
# runs as, a stop time that differs between runs); a has a check only a
# publish runs (test-image) and one d did not record (serves twice).
printf '[{"name":"smoke: serves","result":"passed"},{"name":"smoke: pod is Ready (UID 1000)","result":"passed"},{"name":"smoke: stops within 15s (3s)","result":"passed"},{"name":"smoke: serves twice","result":"passed"},{"name":"test-image: labels","result":"passed"}]' >"$HIST/a/cases.json"
mkdir -p "$HIST/d"
printf '{"timestamp":%s,"image":"pub","trigger":"retest","ref":"ghcr.io/stakater/ubi/pub@sha256:aa","tag":"v1.2.3-1"}' $((now - 5000)) >"$HIST/d/started.json"
printf '{"timestamp":%s,"passed":true,"result":"SUCCESS","metadata":{"platform":"kind","kubernetes-version":"v1.36.4"}}' $((now - 4900)) >"$HIST/d/finished.json"
printf '[{"name":"smoke: serves","result":"passed"},{"name":"smoke: pod is Ready (UID 1000)","result":"passed"},{"name":"smoke: stops within 15s (1s)","result":"passed"}]' >"$HIST/d/cases.json"
printf '{"timestamp":%s,"image":"pub","trigger":"retest","ref":"x@sha256:aa"}' $((now - 200 * 86400)) >"$HIST/old/started.json"
printf '{"timestamp":%s,"passed":true,"result":"SUCCESS","metadata":{"platform":"kind"}}' $((now - 200 * 86400)) >"$HIST/old/finished.json"
mkdir -p "$SD/out-h"
# A run of the private image names it by its address; the site keeps only the digest.
mkdir -p "$SD/history/runs/priv/a"
printf '{"timestamp":%s,"image":"priv","trigger":"retest","ref":"ghcr.io/stakater/ubi/priv@sha256:aa","tag":"v1.2.3-1"}' $((now - 600)) >"$SD/history/runs/priv/a/started.json"
printf '{"timestamp":%s,"passed":true,"result":"SUCCESS","metadata":{"platform":"kind","kubernetes-version":"v1.36.4"}}' $((now - 500)) >"$SD/history/runs/priv/a/finished.json"
printf '[{"name":"smoke: serves","result":"passed"}]' >"$SD/history/runs/priv/a/cases.json"
expect_pass "site-data: with a history, it writes catalog.json" \
  env SITE_HISTORY_DIR="$SD/history" SITE_OFFLINE=1 SITE_IMAGES_DIR="$SD/images" SITE_STACKS_DIR="$SD/stacks" SITE_EXTERNAL="$SD/external.json" scripts/site-data.sh "$SD/out-h"
sd_private_history() {
  jq -e '.history[0].ref == "sha256:aa"' "$SD/out-h/details/priv.json" >/dev/null &&
    ! grep -q 'ghcr\.io/stakater/ubi/priv' "$SD/out-h/details/priv.json" "$SD/out-h/catalog.json"
}
expect_pass "site-data: a private image's test history keeps the digest, not its address" sd_private_history
# A case may name an address inside its text (xpkg-smoke.sh: "installed as
# <address>:<tag>", "its dependency <address>:<tag>@<digest> ..."; SA-10840):
# a private image's address is taken out of every image's history, its name
# and tag kept; a public image's address, and a longer name, stay.
SDH2="$SD/history2"
rm -rf "$SDH2" && cp -R "$SD/history" "$SDH2" && mkdir -p "$SDH2/runs/listed/a" "$SD/out-h2"
printf '[{"name":"smoke: serves","result":"passed"},{"name":"smoke: installed as ghcr.io/stakater/ubi/priv:v1.2.3","result":"passed"}]' >"$SDH2/runs/priv/a/cases.json"
printf '{"timestamp":%s,"image":"listed","trigger":"retest","ref":"ghcr.io/stakater/ubi/listed@sha256:cc","tag":"v1.2.3-1"}' $((now - 600)) >"$SDH2/runs/listed/a/started.json"
printf '{"timestamp":%s,"passed":true,"result":"SUCCESS","metadata":{"platform":"kind"}}' $((now - 500)) >"$SDH2/runs/listed/a/finished.json"
printf '[{"name":"smoke: its dependency ghcr.io/stakater/ubi/priv:v1.2.3-1@sha256:aa is in the registry","result":"passed"},{"name":"smoke: up (ghcr.io/stakater/ubi/pub:v1@sha256:bb), not ghcr.io/stakater/ubi/priv-x:v1","result":"passed"}]' >"$SDH2/runs/listed/a/cases.json"
expect_pass "site-data: a history naming a private address inside a case's text still writes catalog.json" \
  env SITE_HISTORY_DIR="$SDH2" SITE_OFFLINE=1 SITE_IMAGES_DIR="$SD/images" SITE_STACKS_DIR="$SD/stacks" SITE_EXTERNAL="$SD/external.json" scripts/site-data.sh "$SD/out-h2"
sd_private_in_text() {
  jq -e '[.history[0].cases[].name] == ["smoke: serves", "smoke: installed as priv:v1.2.3"]' "$SD/out-h2/details/priv.json" >/dev/null &&
    jq -e '[.history[0].cases[].name] == ["smoke: its dependency priv:v1.2.3-1@sha256:aa is in the registry",
      "smoke: up (pub:v1@sha256:bb), not ghcr.io/stakater/ubi/priv-x:v1"]
      and .history[0].ref == "sha256:cc"' "$SD/out-h2/details/listed.json" >/dev/null &&
    ! grep -rqE 'ghcr\.io/stakater/ubi/(priv|pub|listed)[:@"]' "$SD/out-h2"
}
expect_pass "site-data: an image's address inside a case's text goes, from every image's history; a longer name stays" sd_private_in_text
sdh() { jq -e "$1" "$SD/out-h/catalog.json" >/dev/null; }
expect_pass "site-data: the last run is the newest, with its platform, result and cases" \
  sdh '.images[] | select(.name=="pub") | .tests.status == "recorded" and .tests.last.trigger == "retest" and .tests.last.passed == false and .tests.last.platform."openshift-version" == "4.20.3" and .tests.last.passedCases == 1 and .tests.last.totalCases == 2'
expect_pass "site-data: runs and failures of the last 30 days are counted; older runs are not" \
  sdh '.images[] | select(.name=="pub") | .tests.runs30 == 4 and .tests.failures30 == 1'
expect_pass "site-data: the details hold the runs of the kept period, newest first, with their cases" \
  jq -e '(.history | length) == 4 and .history[0].trigger == "retest" and (.history[1].cases[0].name == "smoke: serves")' "$SD/out-h/details/pub.json"
# The grid of checks by run (newest run first: b, c, d, a): checks in the
# order they first appear, matched across runs with every number replaced;
# every check a run did not record says why, from the recorded data alone.
sdg() { jq -e "$1" "$SD/out-h/details/pub.json" >/dev/null; }
expect_pass "site-data: the grid lists each check once, in the order it first appears, newest run first" \
  sdg '[.historyGrid[].name] == ["smoke: serves","functional: stores","smoke: ran on OpenShift 4.20.2","smoke: serves twice","smoke: pod is Ready (UID 1000)","smoke: stops within 15s (1s)","test-image: labels"]'
expect_pass "site-data: the grid has a cell per check per run, passed or failed as recorded" \
  sdg '(.historyGrid | map(.cells | length) | unique) == [4] and .historyGrid[0].cells[0] == {result: "passed"} and .historyGrid[1].cells[0] == {result: "failed"}'
expect_pass "site-data: a check a failed run did not record is not reached, and says where it stopped" \
  sdg '.historyGrid[2].cells[0] == {result: "not reached", why: "not reached: the run stopped at check 2 (functional: stores)"} and .historyGrid[3].cells[0].result == "not reached"'
expect_pass "site-data: a check recorded only on OpenShift does not run on kind" \
  sdg '.historyGrid[2].cells[2] == {result: "not run", why: "does not run on kind"} and .historyGrid[1].cells[3].why == "does not run on kind"'
expect_pass "site-data: a check recorded only on kind does not run on OpenShift, even in a failed run" \
  sdg '.historyGrid[4].cells[1] == {result: "not run", why: "does not run on OpenShift"} and .historyGrid[4].cells[0].why == "does not run on OpenShift"'
expect_pass "site-data: a check recorded only when a release was published does not run in a daily re-test" \
  sdg '.historyGrid[6].cells[2] == {result: "not run", why: "does not run in a daily re-test"}'
expect_pass "site-data: a check first recorded in a newer run was added later" \
  sdg '.historyGrid[1].cells[1] == {result: "not run", why: "not in this run: the check was added later"}'
expect_pass "site-data: any other missing check is not recorded in this run" \
  sdg '.historyGrid[3].cells[2] == {result: "not run", why: "not recorded in this run"}'
expect_pass "site-data: checks whose names differ only in numbers are one check, shown in the newest wording" \
  sdg '.historyGrid[5].cells | map(.result) == ["not run","not run","passed","passed"]'
expect_pass "site-data: without a history, the grid is empty" \
  jq -e '.historyGrid == []' "$SD/out-h/details/listed.json"
expect_pass "site-data: the newest passing OpenShift run is kept, with its version, date and tag; a newer failing one is not it" \
  sdh '.images[] | select(.name=="pub") | .tests.openshift.version == "4.20.2" and .tests.openshift.tag == "v1.2.3-1" and (.tests.openshift.timestamp | type) == "number"'
# Every platform and version a release passed on (story S.2): b failed on
# OpenShift 4.20.3, c passed on 4.20.2, a and d passed on kind v1.36.4 (d newer).
expect_pass "site-data: passedOn has the newest passing run of each platform and version, never a failed one" \
  sdh '.images[] | select(.name=="pub") | .tests.passedOn | length == 2
    and .[0].platform == "openshift" and .[0].version == "4.20.2" and .[0].kubernetes == "v1.33.4" and .[0].tag == "v1.2.3-1"
    and .[1].platform == "kind" and .[1].version == "v1.36.4" and (.[1].timestamp == ([.[1].timestamp] | max))'
expect_pass "site-data: an image never passed on OpenShift has no OpenShift claim" \
  sdh '.images[] | select(.name=="listed") | (.tests | has("openshift") | not)'
expect_pass "site-data: an image with no recorded run says none, not passed" \
  sdh '.images[] | select(.name=="listed") | .tests.status == "none" and (.tests | has("last") | not)'
expect_pass "site-data: without a history (offline), the tests are unknown" \
  sdq '[.images[].tests.status] == ["unknown","unknown","unknown"]'
# Large values (a full scan, the whole test history, an external image's scan)
# must reach jq through files: on the command line they hit ARG_MAX ("Argument
# list too long"), which broke the site on 2026-12-05 once Vector's scan grew.
site_large_values_by_file() {
  # The details' sbom and full scan, the history runs, and an external image's scan.
  # shellcheck disable=SC2016 # the pattern matches the literal text $scan in the script
  ! grep -nE -- '--argjson sbom |--argjson runs |jq -n --argjson container .*--argjson scan|--argjson scan "\$scan" .\. \+ \{scan' "${1:-scripts/site-data.sh}"
}
expect_pass "site-data: large values reach jq through files, not the command line" site_large_values_by_file

# Exceptions and the scanner (ADR-008 decision 6, Jira SA-10230). On 2026-12-11
# the site showed valkey as clean while it shipped an excepted glibc CVE: trivy
# reads no OS packages of a Red Hat Hardened Images base, and nothing read the
# VEX file. A stub engine stands in for crane, trivy and grype; cosign fails
# (nothing is signed here), and a stub gh keeps GitHub out of it.
# Both scanners (Jira SA-10230, owner 2026-12-11): the build gate fails on a
# fixable critical or high by EITHER trivy or grype, and the site scanned with
# trivy alone, so it said "No fixable critical or high" for images the gate was
# refusing to rebuild (two openssl-libs CVEs grype called fixable and trivy did
# not). Now every image is scanned with both and the results are merged the way
# the gate decides.
# Four images: plain (both scanners read its OS, and they disagree), hum (trivy
# does not read it, grype does; it has a VEX file and a compiled-in sources
# list), nobody (neither scanner reads it), half (trivy reads it, grype does
# not run, and its sources list cannot be read). One image used from elsewhere.
SX="$TMP/site-scan"
mkdir -p "$SX/images/plain" "$SX/images/hum" "$SX/images/nobody" "$SX/images/half" "$SX/stacks" "$SX/history" "$SX/bin" "$SX/out" "$SX/src/usr/share/hum"
for sx_name in plain hum nobody half; do
  sed "s/^name: image-good/name: $sx_name/" "$FIX/image-good/image.yaml" >"$SX/images/$sx_name/image.yaml"
  printf 'staging:\n  visibility: public\n' >>"$SX/images/$sx_name/image.yaml"
  cp "$FIX/image-good/Containerfile" "$SX/images/$sx_name/Containerfile"
done
for sx_name in hum half; do
  awk '{ print } /^build:$/ { print "  extraSources: [{path: _sources/lz4, compiledIn: true}]" }' "$SX/images/$sx_name/image.yaml" >"$SX/image.yaml" && mv "$SX/image.yaml" "$SX/images/$sx_name/image.yaml"
done
echo '{"spdxVersion":"SPDX-2.3","packages":[]}' >"$SX/src/usr/share/hum/sources.spdx.json"
tar -cf "$SX/hum.tar" -C "$SX/src" usr
echo '[{"name":"external-db","address":"example.com/ext/db","tag":"latest"}]' >"$SX/external.json"
cat >"$SX/images/hum/vex.openvex.json" <<'VEX'
{ "@context": "https://openvex.dev/ns/v0.2.0", "@id": "https://example.com/vex", "author": "a", "timestamp": "2026-12-10T00:00:00Z", "version": 1,
  "statements": [
    { "vulnerability": { "name": "CVE-2026-0002" }, "products": [ { "@id": "pkg:oci/hum?tag=v1.2.3-1" } ], "status": "affected",
      "action_statement": "No fixed base yet. Ask owner@example.com. Bump the base, then remove this.",
      "x-stakater-expires": "2099-01-08T00:00:00Z", "x-stakater-owner": "owner@example.com" },
    { "vulnerability": { "name": "CVE-2026-0003" }, "products": [ { "@id": "pkg:oci/hum" } ], "status": "not_affected",
      "justification": "vulnerable_code_not_present", "impact_statement": "The module is not compiled in.", "x-stakater-owner": "owner@example.com" },
    { "vulnerability": { "name": "CVE-2026-0004" }, "products": [ { "@id": "pkg:oci/hum" } ], "status": "fixed", "x-stakater-owner": "owner@example.com" }
  ] }
VEX
# plain, by trivy: 0010 is high with no fix (what trivy said of openssl-libs on 2026-12-11).
echo '{"SchemaVersion":2,"Metadata":{"OS":{"Family":"redhat","Name":"9.7"}},"Results":[{"Target":"plain (redhat 9.7)","Class":"os-pkgs","Type":"redhat","Vulnerabilities":[
  {"VulnerabilityID":"CVE-2026-0009","Severity":"LOW","PkgName":"zlib","InstalledVersion":"1","Title":"zlib flaw"},
  {"VulnerabilityID":"CVE-2026-0010","Severity":"HIGH","PkgName":"openssl-libs","InstalledVersion":"3.5.9"},
  {"VulnerabilityID":"CVE-2026-0013","Severity":"LOW","PkgName":"bash","InstalledVersion":"5"}]},
  {"Target":"app","Class":"lang-pkgs","Type":"gobinary","Vulnerabilities":[
  {"VulnerabilityID":"CVE-2026-0011","Severity":"MEDIUM","PkgName":"golang.org/x/net","InstalledVersion":"v0.1.0","FixedVersion":"0.2.0"}]}]}' >"$SX/trivy-os.json"
# plain, by grype: 0010 is fixable; 0009 is one severity higher; 0011 goes by its
# GHSA id with the CVE as a related id; 0012 only grype finds; 0010 is also in
# another package.
echo '{"descriptor":{"version":"0.0.1"},"distro":{"name":"rhel","version":"9.7"},"matches":[
  {"vulnerability":{"id":"CVE-2026-0009","severity":"Medium","fix":{"versions":[],"state":"not-fixed"}},"artifact":{"name":"zlib","version":"1","type":"rpm"}},
  {"vulnerability":{"id":"CVE-2026-0010","severity":"High","fix":{"versions":["3.5.10"],"state":"fixed"}},"artifact":{"name":"openssl-libs","version":"3.5.9","type":"rpm"}},
  {"vulnerability":{"id":"CVE-2026-0010","severity":"High","fix":{"versions":[],"state":"not-fixed"}},"artifact":{"name":"openssl","version":"3.5.9","type":"rpm"}},
  {"vulnerability":{"id":"GHSA-aaaa-bbbb-cccc","severity":"Medium","fix":{"versions":["0.2.0"],"state":"fixed"}},"relatedVulnerabilities":[{"id":"CVE-2026-0011"}],"artifact":{"name":"golang.org/x/net","version":"v0.1.0","type":"go-module"}},
  {"vulnerability":{"id":"CVE-2026-0012","severity":"Critical","fix":{"versions":["3.6.1"],"state":"fixed"}},"artifact":{"name":"go.etcd.io/etcd/v3","version":"v3.6.0","type":"go-module"}}]}' >"$SX/grype-plain.json"
# The shape trivy 0.76.2 printed for valkey 9.2.1-1 on 2026-12-11: no os-pkgs result.
echo '{"SchemaVersion":2,"Metadata":{"OS":{"Family":"none","Name":""}},"Results":[{"Target":"usr/share/x/sources.spdx.json","Class":"lang-pkgs","Type":"conan","Vulnerabilities":[{"VulnerabilityID":"CVE-2026-0008","Severity":"MEDIUM","PkgName":"lz4","InstalledVersion":"1"}]}]}' >"$SX/trivy-none.json"
echo '{"descriptor":{"version":"0.0.1"},"distro":{"name":"hummingbird","version":"1"},"matches":[
  {"vulnerability":{"id":"CVE-2026-0002","severity":"High","description":"glibc flaw","fix":{"versions":["2.43-9.6"],"state":"fixed"}},"artifact":{"name":"glibc","version":"2.43-9.5","type":"rpm"}},
  {"vulnerability":{"id":"CVE-2026-0007","severity":"Negligible","fix":{"versions":[],"state":""}},"artifact":{"name":"bash","version":"5","type":"rpm"}}]}' >"$SX/grype-os.json"
# grype on hum's compiled-in sources list: what trivy read there, one severity higher, and one more.
echo '{"descriptor":{"version":"0.0.1"},"distro":null,"matches":[
  {"vulnerability":{"id":"CVE-2026-0008","severity":"High","fix":{"versions":["2"],"state":"fixed"}},"artifact":{"name":"lz4","version":"1","type":"UnknownPackage"}},
  {"vulnerability":{"id":"CVE-2026-0014","severity":"Low","fix":{"versions":[],"state":""}},"artifact":{"name":"zlib","version":"1.3","type":"UnknownPackage"}}]}' >"$SX/grype-src.json"
echo '{"descriptor":{"version":"0.0.1"},"distro":null,"matches":[]}' >"$SX/grype-none.json"
cat >"$SX/engine" <<'STUB'
#!/usr/bin/env bash
# run --rm [options] <tool image> <arguments>: answers for crane, trivy and grype.
here=$(dirname "$0")
case "$*" in
  *"/crane:"*" ls "*) echo v1.2.3-1 ;;
  *"/crane:"*" digest "*) echo "sha256:$(printf '%064d' 0)" ;;
  *"/crane:"*" export "*) case "$*" in *"ubi/hum@"*) cat "$here/hum.tar" ;; *) exit 1 ;; esac ;;
  *"/trivy:"*)
    echo "trivy $*" >>"$here/calls"
    case "$*" in *"ubi/plain@"* | *"ubi/half@"*) cat "$here/trivy-os.json" ;; *) cat "$here/trivy-none.json" ;; esac
    ;;
  *"/grype:"*)
    echo "grype $*" >>"$here/calls"
    case "$*" in
      *" db update"*) ;;
      *" sbom:"*) cat "$here/grype-src.json" ;;
      *"ubi/plain@"*) cat "$here/grype-plain.json" ;;
      *"ubi/hum@"* | *"ext/db@"*) cat "$here/grype-os.json" ;;
      *"ubi/half@"*) exit 1 ;;
      *) cat "$here/grype-none.json" ;;
    esac
    ;;
  *"/cosign:"*) echo "cosign $*" >>"$here/calls"; exit 1 ;; # nothing verifies
  *"/yq:"*) exec "$SX_REAL_ENGINE" "$@" ;; # image.yaml is read with the real yq
  *) exit 1 ;;
esac
STUB
printf '#!/bin/sh\nexit 1\n' >"$SX/bin/gh"
chmod +x "$SX/engine" "$SX/bin/gh"
sx_real=${ENGINE:-docker}
echo '[]' >"$SX/products.json"
export SITE_PRODUCTS="$SX/products.json" # from here on: no product groups these fixtures
sx_data() {
  SITE_PRODUCTS="$SX/products.json" PATH="$SX/bin:$PATH" SX_REAL_ENGINE="$sx_real" ENGINE="$SX/engine" REGISTRY_AUTH_FILE=/nonexistent SITE_HISTORY_DIR="$SX/history" SITE_TRIVY_CACHE="$SX/tc" SITE_GRYPE_CACHE="$SX/gc" \
    SITE_IMAGES_DIR="$SX/images" SITE_STACKS_DIR="$SX/stacks" SITE_EXTERNAL="$SX/external.json" scripts/site-data.sh "$SX/out"
}
sxq() { jq -e "$1" "$SX/out/catalog.json" >/dev/null; }    # the catalogue
sxd() { jq -e "$2" "$SX/out/details/$1.json" >/dev/null; } # sxd <image> <filter>
# sxf <id> <package> <filter>: plain has exactly one finding with that id in that package, and the filter holds for it
sxf() { sxd plain ".scan.findings | map(select(.id == \"$1\" and .pkg == \"$2\")) | length == 1 and (.[0] | $3)"; }
expect_pass "site-data scan: writes catalog.json with a stub engine" sx_data
# The gate gives both scanners the image's VEX file, so a finding recorded there
# as fixed or not affected, with evidence, is none of the image's. The site
# must agree: it said Keycloak had two fixable High ones the gate had cleared.
vex_given() { # <image>: both scanners of the image itself got its VEX file
  grep -q "^trivy .*-v [^ ]*/images/$1/vex.openvex.json:/vex.openvex.json:ro .*--vex /vex.openvex.json .*ubi/$1@" "$SX/calls" &&
    grep "^grype .*registry:[^ ]*ubi/$1@" "$SX/calls" | grep -q -- '--vex /vex.openvex.json'
}
expect_pass "site-data: an image's VEX file is given to both scanners, as the gate gives it" vex_given hum
expect_fail "site-data: an image without one is scanned without" "" vex_given plain
expect_pass "site-data scan: an image both scanners read is scanned with both, and says so with their versions" \
  sxd plain '.scan.status == "scanned" and (.scan.scanners | map(.name + ":" + .state) == ["trivy:read", "grype:read"]) and (.scan.scanners | all(.version | test("^[0-9]+\\."))) and (.scan.scanner | test("^trivy [0-9.]+ and grype [0-9.]+$"))'
expect_pass "site-data scan: every image is sent to both scanners" \
  bash -c "for i in plain hum nobody half; do grep -q \"^trivy .*ubi/\$i@\" '$SX/calls' && grep -q \"^grype .*ubi/\$i@\" '$SX/calls' || exit 1; done"
expect_pass "site-data scan: grype's database is fetched once in a generation, and no scan fetches it again" \
  bash -c "[ \"\$(grep -c '^grype .* db update' '$SX/calls')\" = 1 ] && ! grep '^grype ' '$SX/calls' | grep -v ' db update' | grep -qv 'GRYPE_DB_AUTO_UPDATE=false'"
# The merge: what the gate would decide (either scanner fails it).
expect_pass "site-data merge: a finding is fixable if either scanner says a fix exists, and says which scanner does" \
  sxf CVE-2026-0010 openssl-libs '.fixed == "3.5.10" and .by == ["grype", "trivy"] and .fixableBy == ["grype"] and .severity == "HIGH"'
expect_pass "site-data merge: fixable critical or high counts what either scanner calls fixable" \
  sxd plain '.scan.fixableCriticalHigh == 2'
expect_pass "site-data merge: the severity is the higher of the two" sxf CVE-2026-0009 zlib '.severity == "MEDIUM" and .by == ["grype", "trivy"] and .fixableBy == []'
expect_pass "site-data merge: one finding per vulnerability and package: the same vulnerability in another package is another finding" \
  sxd plain '.scan.total == 6 and (.scan.findings | length == 6) and (.scan.findings | map(select(.id == "CVE-2026-0010")) | length == 2)'
expect_pass "site-data merge: a GHSA id grype relates to a CVE is the finding trivy reports under that CVE, and the other id is kept" \
  sxf CVE-2026-0011 golang.org/x/net '.by == ["grype", "trivy"] and .aliases == ["GHSA-aaaa-bbbb-cccc"] and .fixableBy == ["grype", "trivy"]'
expect_pass "site-data merge: no finding is left under the GHSA id" sxd plain '.scan.findings | all(.id | startswith("CVE-"))'
expect_pass "site-data merge: a finding only one scanner reports names that scanner" \
  bash -c "jq -e '.scan.findings | (map(select(.id == \"CVE-2026-0012\"))[0].by == [\"grype\"]) and (map(select(.id == \"CVE-2026-0013\"))[0].by == [\"trivy\"])' '$SX/out/details/plain.json' >/dev/null"
expect_pass "site-data merge: a finding has the same shape whichever scanner reported it" \
  sxd hum '.scan.findings | any(. == {id: "CVE-2026-0002", severity: "HIGH", pkg: "glibc", installed: "2.43-9.5", fixed: "2.43-9.6", title: "glibc flaw", kind: "rpm", by: ["grype"], fixableBy: ["grype"]})'
expect_pass "site-data merge: the catalogue says what each scanner counted alone, so a disagreement shows" \
  sxq '.images[] | select(.name == "plain") | .scan.byScanner == {trivy: {total: 4, fixableCriticalHigh: 0}, grype: {total: 5, fixableCriticalHigh: 2}} and (.scan | has("findings") | not)'
expect_pass "site-data scan: an image whose OS packages trivy cannot read is assessed from grype, and says trivy could not read it" \
  sxd hum '.scan.status == "scanned" and (.scan.scanners | map(.name + ":" + .state) == ["trivy:no-os", "grype:read"]) and (.scan.scanner | test("^grype [0-9.]+ \\(trivy [0-9.]+ could not read its operating system packages\\)$")) and .scan.fixableCriticalHigh == 2 and .scan.bySeverity.HIGH == 2'
expect_pass "site-data scan: grype is given the compiled-in sources list the image carries, as the gate gives it" \
  bash -c "grep -q '^grype .* sbom:' '$SX/calls' && jq -e '.scan.grypeSources == true and .scan.total == 4 and (.scan.findings | any(.id == \"CVE-2026-0014\" and .by == [\"grype\"]))' '$SX/out/details/hum.json' >/dev/null"
expect_pass "site-data scan: what trivy read in that list and grype found in it are one finding, at the higher severity" \
  sxd hum '.scan.findings | map(select(.id == "CVE-2026-0008")) | length == 1 and (.[0] | .severity == "HIGH" and .by == ["grype", "trivy"] and .fixableBy == ["grype"])'
expect_pass "site-data scan: an image without compiled-in sources says nothing about a sources list" sxd plain '.scan | has("grypeSources") | not'
expect_pass "site-data scan: a scanner that did not run is said not to have run; the other's result is shown, not called complete" \
  sxd half '.scan.status == "scanned" and (.scan.scanners | map(.name + ":" + .state) == ["trivy:read", "grype:failed"]) and (.scan.scanner | test("^trivy [0-9.]+ \\(grype [0-9.]+ did not run\\)$")) and (.scan.byScanner | has("grype") | not) and (.scan.findings | all(.by == ["trivy"]))'
expect_pass "site-data scan: a sources list that could not be read from the image is said not to have been given to grype" sxd half '.scan.grypeSources == false'
expect_pass "site-data scan: an extra source is listed, and whether it is compiled in" \
  sxq '.images[] | select(.name == "hum") | .extraSources == [{path: "_sources/lz4", repo: null, version: null, commit: null, compiledIn: true}]'
expect_pass "site-data scan: the catalogue carries the same numbers and scanners, without the findings" \
  sxq '.images[] | select(.name == "hum") | .scan.fixableCriticalHigh == 2 and (.scan.scanner | test("^grype")) and (.scan.scanners | length == 2) and (.scan | has("findings") | not)'
# A fixable finding under a temporary exception in force is counted as such
# (owner's live site, 2027-01-01: Node.js 26 read "22 fixable critical or high
# · 44 excepted" when all 22 were among the 44): hum's glibc CVE-2026-0002 is
# excepted until 2099, its lz4 CVE-2026-0008 is not; plain has no exception.
expect_pass "site-data scan: how many fixable critical or high findings are under a temporary exception in force" \
  sxq '([.images[] | select(.name == "hum") | .scan.fixableCriticalHighExcepted] == [1]) and ([.images[] | select(.name == "plain") | .scan.fixableCriticalHighExcepted] == [0])'
expect_pass "site-data scan: when no scanner reads the OS packages it is not assessed, with no counts, never zero" \
  sxd nobody '.scan.status == "not-assessed" and (.scan | has("total") | not) and (.scan | has("fixableCriticalHigh") | not) and .scan.findings == null'
expect_pass "site-data scan: and the catalogue says not assessed too" \
  sxq '.images[] | select(.name == "nobody") | .scan.status == "not-assessed" and (.scan | has("total") | not)'
expect_pass "site-data scan: an image used from elsewhere is scanned with both scanners too, and says which one read it" \
  sxq '.external[0].scan | .status == "scanned" and (.scanners | map(.name + ":" + .state) == ["trivy:no-os", "grype:read"]) and .tag == "latest" and (.digest | startswith("sha256:")) and .fixableCriticalHigh == 1 and (has("findings") | not)'
# Exceptions: from the image's VEX file, in the details and in the catalogue.
expect_pass "site-data exceptions: a temporary exception is listed with its expiry, severity (from the scan) and statement" \
  sxd hum '.exceptions[0] | .vulnerability == "CVE-2026-0002" and .status == "affected" and .temporary == true and .expires == "2099-01-08T00:00:00Z" and .severity == "HIGH" and (.statement | test("No fixed base yet"))'
expect_pass "site-data exceptions: a not_affected statement is listed as not temporary, with its reason; a fixed one is not an exception" \
  sxd hum '(.exceptions | length == 2) and (.exceptions[1] | .status == "not_affected" and .temporary == false and .expires == null and .statement == "The module is not compiled in." and .severity == null)'
expect_pass "site-data exceptions: the owner is said to be named; no address is published, not even from the statement" \
  bash -c "jq -e '.exceptions | all(.ownerNamed == true)' '$SX/out/details/hum.json' >/dev/null && ! grep -rq 'owner@example.com' '$SX/out'"
expect_pass "site-data exceptions: the catalogue carries them too (the index needs them)" \
  sxq '.images[] | select(.name == "hum") | .exceptions | length == 2 and .[0].vulnerability == "CVE-2026-0002"'
expect_pass "site-data exceptions: an image without a VEX file has none" \
  bash -c "jq -e '.exceptions == []' '$SX/out/details/plain.json' >/dev/null && jq -e '.images[] | select(.name == \"plain\") | .exceptions == []' '$SX/out/catalog.json' >/dev/null"
expect_pass "site-data exceptions: offline they are still read (the file is in the checkout), without a severity" \
  bash -c "mkdir -p '$SX/out-off' && SITE_OFFLINE=1 SITE_IMAGES_DIR='$SX/images' SITE_STACKS_DIR='$SX/stacks' SITE_EXTERNAL='$SX/external.json' scripts/site-data.sh '$SX/out-off' 2>/dev/null && jq -e '.exceptions[0].vulnerability == \"CVE-2026-0002\" and .exceptions[0].severity == null' '$SX/out-off/details/hum.json' >/dev/null"
mkdir -p "$SX/bad/images/hum" "$SX/bad/out" && cp "$SX/images/hum/image.yaml" "$SX/images/hum/Containerfile" "$SX/bad/images/hum/" && echo '{"statements": [' >"$SX/bad/images/hum/vex.openvex.json"
expect_fail "site-data exceptions: a VEX file that cannot be read fails; the image is not shown without its exceptions" "vex.openvex.json" \
  env SITE_OFFLINE=1 SITE_IMAGES_DIR="$SX/bad/images" SITE_STACKS_DIR="$SX/stacks" SITE_EXTERNAL="$SX/external.json" scripts/site-data.sh "$SX/bad/out"
# The pages: static JavaScript with no test runner, so the rule is on its text.
# "No fixable critical or high" may only be said on a line that asks clean(),
# which is false for a release with a temporary exception or a fixable finding.
site_clean_claims_guarded() {
  grep -q 'const clean = ' "${1:-site/app.js}" || {
    echo "no clean() in ${1:-site/app.js}"
    return 1
  }
  ! grep -nE 'No fixable critical or high|None is a fixable critical or high' "${1:-site/app.js}" | grep -v 'clean('
}
expect_pass "site: no page says 'No fixable critical or high' without asking clean()" site_clean_claims_guarded
printf 'const clean = 1;\n["CVE gate", "No fixable critical or high vulnerability when the release was built."],\n' >"$SX/unguarded.js"
expect_fail "site: an unguarded claim is caught" "CVE gate" site_clean_claims_guarded "$SX/unguarded.js"
expect_pass "site: the pages show exceptions and a scan that was not assessed" \
  bash -c "grep -q 'under a temporary exception' site/app.js && grep -q 'not-assessed' site/app.js"
# site_headline <app.js>: the catalogue's headline names both images and Helm
# charts, since the site lists charts too (the Charts page, 2026-12-23).
# Since story S.2 the headline is in the page itself (site/index.html): the
# name, and a subtitle naming images and Helm charts.
site_headline() {
  if ! grep -q '<h1>Stakater Hardened Artifacts</h1>' "$1" || ! grep -E '<p class="subtitle">[^<]*images[^<]*Helm charts' "$1" >/dev/null; then
    echo "$1: the catalogue's headline does not name images and Helm charts"
    return 1
  fi
}
expect_pass "site: the headline names images and Helm charts" site_headline site/index.html
cat >"$TMP/old-headline.html" <<'HTML'
<h1>Stakater Hardened Artifacts</h1>
<p class="subtitle">Open-source images, rebuilt from source and checked before you run them</p>
HTML
expect_fail "site: a headline that names only images is refused" "does not name images and Helm charts" site_headline "$TMP/old-headline.html"
# site_charts_guarded <app.js>: the Charts page renders a chart with no
# upstream (source stakater, ADR-012 rev 6; the Redis chart, story C.3) as
# Stakater's own, and calls nothing on a chart's upstream field, chart field
# or list that may be missing. The live page broke on c.upstream.repo.replace
# (2026-12-28): one chart without upstream took the whole page down.
site_charts_guarded() {
  local body
  body=$(awk '/^function renderCharts/,/^}/' "$1")
  [ -n "$body" ] || { echo "$1: no renderCharts"; return 1; }
  grep -q '"Written by Stakater"' <<<"$body" || { echo "$1: a chart with no upstream is not shown as Stakater's own"; return 1; }
  if grep -nE 'c\.upstream\.[a-zA-Z]+\.[a-zA-Z]+\(|c\.(images|tests)\.(map|length)|c\.chart\.(name|version) \+' <<<"$body"; then
    echo "$1: the Charts page reads a field a chart may not have, without a guard"
    return 1
  fi
}
expect_pass "site: the Charts page shows a chart with no upstream, and guards every field it reads" site_charts_guarded site/app.js
cat >"$TMP/unguarded-charts.js" <<'JS'
function renderCharts(data, root, foot) {
  const x = "Written by Stakater";
  const rows = charts.map((c) => el("a", { href: c.upstream.repo }, c.upstream.repo.replace(/^https:\/\/github\.com\//, "")));
}
JS
expect_fail "site: a Charts page that calls a method on c.upstream.repo is refused" "without a guard" site_charts_guarded "$TMP/unguarded-charts.js"
# Both scanners on the pages (Jira SA-10230). clean() must also ask allRan():
# zero findings from one scanner while the other did not run, or was not given
# the compiled-in sources list, is not agreement.
site_clean_asks_both() {
  grep -qE 'const clean = .*fixableCriticalHigh === 0 && allRan\(scan\)' "${1:-site/app.js}" &&
    grep -qE 'const allRan = .*state !== "failed".*grypeSources !== false' "${1:-site/app.js}"
}
expect_pass "site: clean() also needs every scanner to have run, and grype to have had the sources list" site_clean_asks_both
printf 'const allRan = 1;\nconst clean = (scan, image) => scan.fixableCriticalHigh === 0 && temporary(image || {}).length === 0;\n' >"$SX/one-scanner.js"
expect_fail "site: a clean() that does not ask whether both scanners ran is caught" "" site_clean_asks_both "$SX/one-scanner.js"
expect_pass "site: the findings table says which scanner found each finding, in a column with a header" \
  bash -c "grep -q '\"Fixed in\", \"Found by\", \"About\"' site/app.js && grep -q 'foundBy(f)' site/app.js"
expect_pass "site: 'Scan it yourself' gives both of the gate's commands" \
  bash -c "grep -q 'trivy image --scanners vuln --ignore-unfixed --severity CRITICAL,HIGH --exit-code 2 ' site/app.js && grep -q ' --only-fixed --fail-on high' site/app.js && grep -q '\"grype registry:\"' site/app.js"
expect_pass "site: the pages say how the two scanners' results are put together" \
  bash -c "grep -q 'if either scanner says a fix exists' site/app.js && grep -q 'the higher of the two severities' site/app.js"
# A private image (ADR-002 rev 24) is listed with its evidence but no address
# that pulls without credentials: a reference built from the registry address
# may only be on a line that asks isPrivate(), and anything not declared public
# counts as private. Search covers the name, the summary and the tags.
site_private_no_pull() {
  local f=${1:-site/app.js}
  grep -q 'const isPrivate = (image) => image.visibility !== "public"' "$f" || {
    echo "no isPrivate() in $f"
    return 1
  }
  grep -q 'Available to customers through Stakater' "$f" || {
    echo "no private notice in $f"
    return 1
  }
  ! grep -nE 'image\.repository \+ "@"' "$f" | grep -v 'isPrivate('
}
expect_pass "site: a private image shows the customer notice, never a pull reference" site_private_no_pull
printf 'const isPrivate = (image) => image.visibility !== "public";\n"Available to customers through Stakater"\nconst ref = image.repository + "@" + rel.digest;\n' >"$SX/private-pull.js"
expect_fail "site: a pull reference that does not ask isPrivate() is caught" "repository" site_private_no_pull "$SX/private-pull.js"
# Search is over the cards (story S.2): each card's search text holds the
# product's name, summary, images, tags and upstream.
expect_pass "site: search covers the name, the summary and the tags" \
  bash -c "grep -qF '[ \$p.name, \$p.category, (\$p.summary // \"\"), \$p.images[], \$p.charts[], ([ \$imgs[] | (.tags // [])[] ] | unique | join(\" \"))' scripts/site-pages.sh && grep -q 'c.dataset.search.includes(w)' site/app.js"
# The index is lean (owner, 2027-01-01): no table to scroll sideways, no list
# of CVEs; each product's detail is on its page.
site_lean_index() { # [<app.js>]
  local f=${1:-site/app.js} body
  body=$(sed -n '/^function renderCatalog/,/^}/p' "$f")
  [ -n "$body" ] || { echo "$f: no renderCatalog"; return 1; }
  if grep -qE 'el\("table"|exceptionNotes\(' <<<"$body"; then echo "$f: the catalogue renders a table or a list of exceptions"; return 1; fi
  if grep -q '<table' site/index.html; then echo "site/index.html: a table"; return 1; fi
}
expect_pass "site: the index renders no table and no list of CVEs (owner 2027-01-01)" site_lean_index
# The image page says what the build adds on top of upstream, in a tab of its
# own (owner, 2027-01-02): every deviation with its kind, reason, fixes,
# offer upstream and patch; the differences from upstream's image; the build
# inputs by digest, and the extra sources.
site_what_we_add() { # [<app.js>]
  local f=${1:-site/app.js} body
  grep -q '\["build", "What this build adds", () => buildTab(image, data)\]' "$f" || { echo "$f: no What this build adds tab"; return 1; }
  body=$(sed -n '/^function buildTab/,/^}/p' "$f")
  for want in 'd.reason' 'd.kind' 'd.patch' 'd.upstreamPR' 'image.parity' 'image.upstreamImage' 'image.noUpstreamImage' 'image.buildStages' 'image.extraSources' 'image.base.digest'; do
    grep -qF "$want" <<<"$body" || { echo "$f: buildTab does not show $want"; return 1; }
  done
}
expect_pass "site: the image page shows what the build adds on top of upstream (owner 2027-01-02)" site_what_we_add
printf 'const tabs = [["build", "What this build adds", () => buildTab(image, data)]];\nfunction buildTab(image) {\n  return d.bumps;\n}\n' >"$SX/no-reason.js"
expect_fail "site: a build tab without the reasons is caught" "does not show d.reason" site_what_we_add "$SX/no-reason.js"
expect_pass "site: an image page links the guide to what each licence lets you do" \
  bash -c "grep -q 'LICENCE_GUIDE' <<<\"\$(sed -n '/^function licenceCell/,/^}/p' site/app.js)\""
# Nothing on the site is certified (CLAUDE.md; ADR-002 rev 27, DS.5): no
# "certified" claim, no Red Hat status tile, column or pill, no address at Red
# Hat. What may stay: a negative statement, and the old repository name and
# workflow file in verification commands.
site_no_certified() { # [<file>...]
  local files=("$@") hits
  [ "$#" -gt 0 ] || files=(site/app.js site/index.html site/charts.html site/daily.html site/image.html scripts/site-pages.sh)
  hits=$(grep -niE 'certified|certification' "${files[@]}" | grep -viE 'certified-images|\(hardened\|certified\)|not certification|nothing on this site is certified|nothing is called certified|no factory image is certified|not distributed or certified' || true)
  [ -z "$hits" ] || { echo "a certified claim: $hits" | cut -c1-300; return 1; }
  if grep -nE 'Listed by Red Hat|redhatText|redhat\.address|redhat\.status' "${files[@]}"; then echo "a Red Hat status or address on the site"; return 1; fi
}
expect_pass "site: nothing on the site is called certified, and no Red Hat status is shown (ADR-002 rev 27)" site_no_certified
printf 'el("span", {}, "Certified, listed by Red Hat");\n' >"$SX/certified.js"
expect_fail "site: a certified claim is caught" "certified claim" site_no_certified "$SX/certified.js"
printf 'const n = data.images.filter((i) => i.redhat.status === "listed").length;\n' >"$SX/listed.js"
expect_fail "site: a Red Hat status is caught" "Red Hat status" site_no_certified "$SX/listed.js"
expect_pass "site: an image page's headline counts its exceptions; the ids are on its CVEs tab" \
  bash -c "[ \"\$(grep -c 'exceptionSummary(image).map' site/app.js)\" = 2 ] && grep -q 'function exceptionSummary' site/app.js"
printf 'function renderCatalog() {\n  el("table", {}, exceptionNotes(i));\n}\n' >"$SX/table.js"
expect_fail "site: a catalogue with a table is caught" "a table" site_lean_index "$SX/table.js"
# No table scrolls sideways (owner, 2027-01-01), the test-history grids aside:
# no table has a minimum width, and on a narrow screen a row becomes a block
# whose cells carry their column's name.
site_no_sideways() { # [<css>]
  local css=${1:-site/style.css}
  if grep -nE '^[^{]*table[^{]*\{[^}]*min-width: *[1-9]' "$css" | grep -v 'history'; then echo "$css: a table with a minimum width"; return 1; fi
  grep -q 'table:not(.history) td\[data-label\]::before' "$css" || { echo "$css: no stacked rows on a narrow screen"; return 1; }
  grep -q 'cell.dataset.label = heads\[i\]' site/app.js || { echo "site/app.js: no labelTables"; return 1; }
}
expect_pass "site: no table scrolls sideways; narrow screens stack rows (owner 2027-01-01)" site_no_sideways
printf 'table.wide { min-width: 1080px; }\ntable:not(.history) td[data-label]::before { content: attr(data-label); }\n' >"$SX/wide.css"
expect_fail "site: a table with a minimum width is caught" "minimum width" site_no_sideways "$SX/wide.css"

# The site is Stakater Hardened Artifacts, images and charts (owner,
# 2026-12-23): every page's title and brand say so, and every page's header
# has Charts after Images, linking the charts page.
site_titled() {
  local page
  for page in site/index.html site/image.html site/daily.html site/charts.html; do
    [ -f "$page" ] || { echo "no $page"; return 1; }
    grep -qE '<title>([^<]+ · )?Stakater Hardened Artifacts</title>' "$page" || { echo "$page: title"; return 1; }
    grep -q '<span>Stakater Hardened Artifacts</span>' "$page" || { echo "$page: brand"; return 1; }
    grep -q 'images and Helm charts' "$page" || { echo "$page: description"; return 1; }
  done
  grep -q '" · Stakater Hardened Artifacts"' site/app.js || { echo "app.js: document.title"; return 1; }
  ! grep -rn 'Stakater images' site/
}
expect_pass "site: every page is titled Stakater Hardened Artifacts, and none says Stakater images" site_titled
site_nav_charts() { # [<page>...]: Images, then Charts linking charts.html, in each header
  local page pages=("$@")
  [ "$#" -gt 0 ] || pages=(site/index.html site/image.html site/daily.html site/charts.html)
  for page in "${pages[@]}"; do
    [ -f "$page" ] || { echo "no $page"; return 1; }
    sed -n '/<header/,/<\/header>/p' "$page" | tr -d '\n' | grep -qE '>Images</a>[[:space:]]*<a [^>]*href="charts\.html"[^>]*>Charts</a>' ||
      { echo "$page: no Charts after Images in the header"; return 1; }
  done
}
expect_pass "site: every page's header has Charts after Images" site_nav_charts
printf '<header><nav><a href="index.html">Images</a><a href="daily.html">Daily tests</a></nav></header>\n' >"$SX/no-charts.html"
expect_fail "site: a header without Charts is caught" "no Charts" site_nav_charts "$SX/no-charts.html"
# Stakater's brand (owner, 2027-01-01): the Stakater mark in every header and
# as the icon, shipped by make site; the brand colours in the stylesheet; no
# inline style in a page, so the theme lives in one file.
site_brand() { # [<css>] [<page>...]
  local css=${1:-site/style.css} page pages
  shift || true
  pages=("$@")
  [ "$#" -gt 0 ] || pages=(site/index.html site/image.html site/daily.html site/charts.html)
  [ -s site/logo.svg ] || { echo "no site/logo.svg"; return 1; }
  # A here-string, not a pipe into grep -q: under pipefail make's broken pipe would fail it (SA-10862).
  grep -qE '^cp .*site/\*\.svg' <<<"$(make -n site SITE_OUT=/nonexistent 2>/dev/null)" || { echo "make site does not copy site/*.svg"; return 1; }
  if ! grep -qi -- '--ink: #1a0d32;' "$css" || ! grep -qi -- '--brand: #f25533;' "$css"; then echo "$css: not the Stakater colours"; return 1; fi
  for page in "${pages[@]}"; do
    sed -n '/<header/,/<\/header>/p' "$page" | grep -q '<img src="logo.svg"' || { echo "$page: no Stakater mark"; return 1; }
    grep -q '<link rel="icon" type="image/svg+xml" href="logo.svg">' "$page" || { echo "$page: no icon"; return 1; }
    ! grep -n 'style="' "$page" || { echo "$page: an inline style"; return 1; }
  done
}
expect_pass "site: every page carries the Stakater mark and the brand stylesheet, no inline style" site_brand
printf ':root { --ink: #12161c; --brand: #1d4ed8; }\n' >"$SX/blue.css"
expect_fail "site: a stylesheet without the Stakater colours is caught" "not the Stakater colours" site_brand "$SX/blue.css"
printf '<link rel="icon" type="image/svg+xml" href="logo.svg">\n<header><img src="logo.svg" alt=""><a style="padding:0">x</a></header>\n' >"$SX/inline.html"
expect_fail "site: a page with an inline style is caught" "inline style" site_brand site/style.css "$SX/inline.html"
expect_pass "site: the charts page says when there is no chart, and make site copies it" \
  bash -c "grep -q 'No charts published yet' site/app.js && make -n site SITE_OUT=/nonexistent 2>/dev/null | grep -qE '^cp .*site/(\\*|charts)\\.html' && grep -q 'data-page=\"charts\"' site/charts.html"
site_charts_no_pull() { # [<app.js>]: renderCharts gives no address, pull or install command
  local f=${1:-site/app.js} body
  # The function's text first, then grep it: 'sed | grep -q' fails by SIGPIPE
  # under pipefail when grep exits at its match (SA-10862, SA-10998).
  body=$(sed -n '/^function renderCharts/,/^}/p' "$f")
  grep -q 'PRIVATE_NOTE' <<<"$body" || { echo "no renderCharts with the customer notice in $f"; return 1; }
  ! grep -nE 'helm (pull|install)|oci://|ghcr\.io|\.repository' <<<"$body"
}
expect_pass "site: the charts page gives no pull or install command (charts are private, owner 2026-12-23)" site_charts_no_pull
printf 'function renderCharts(data) {\n  PRIVATE_NOTE;\n  "helm install x oci://ghcr.io/stakater/charts/x";\n}\n' >"$SX/charts-pull.js"
expect_fail "site: a charts page with an install command is caught" "helm install" site_charts_no_pull "$SX/charts-pull.js"
# Every artifact is private (owner, 2026-12-31, S.2): no pill per row, one
# access line on the catalogue and the charts page, an invitation linking
# Stakater's contact page; the image page keeps the practical line by the digest.
site_access_line() { # [<app.js>] [<index.html>]: the catalogue's line is in the page (S.2), the charts page's from app.js
  local f=${1:-site/app.js} index=${2:-site/index.html} body
  ! grep -n 'Customers only' "$f" "$index" || { echo "$f: a per-row Customers only pill"; return 1; }
  grep -q 'const ACCESS_URL = "https://www.stakater.com/contact/"' "$f" || { echo "$f: no ACCESS_URL"; return 1; }
  body=$(sed -n "/^function renderCharts/,/^}/p" "$f")
  grep -q 'accessLine()' <<<"$body" || { echo "$f: renderCharts has no access line"; return 1; }
  grep -q '<p class="access">.*<a href="https://www.stakater.com/contact/">Request access' "$index" || { echo "$index: no access line"; return 1; }
  if ! grep -q 'Request access' "$f" || ! grep -q 'Pull with your Stakater credentials' "$f"; then echo "$f: wording"; return 1; fi
}
expect_pass "site: one access line linking Stakater's contact page, no Customers only pill (S.2)" site_access_line
printf 'const ACCESS_URL = "https://www.stakater.com/contact/";\nfunction renderCharts() {\n  accessLine();\n  el("span", {}, "Customers only");\n}\n' >"$SX/pill.js"
expect_fail "site: a Customers only pill is caught" "pill" site_access_line "$SX/pill.js"
# Every package is private (2026-12-31): cosign, trivy and grype read a
# release with the engine's registry login, as crane does (lib.sh), or
# the site shows every signature unverified and every scan
# unread (seen on the published site, 2027-01-01).
sx_auth() {
  echo '{"auths":{}}' >"$SX/auth.json" && : >"$SX/calls" && mkdir -p "$SX/out-auth" &&
    SITE_PRODUCTS="$SX/products.json" PATH="$SX/bin:$PATH" SX_REAL_ENGINE="$sx_real" ENGINE="$SX/engine" REGISTRY_AUTH_FILE="$SX/auth.json" SITE_HISTORY_DIR="$SX/history" SITE_TRIVY_CACHE="$SX/tc" SITE_GRYPE_CACHE="$SX/gc" \
      SITE_IMAGES_DIR="$SX/images" SITE_STACKS_DIR="$SX/stacks" SITE_EXTERNAL="$SX/external.json" scripts/site-data.sh "$SX/out-auth" 2>/dev/null || return 1
  local reads unauth
  reads=$(grep -E '^(cosign|trivy|grype) .*ubi/[a-z]+@sha256' "$SX/calls" | grep -v ' sbom:')
  [ -n "$reads" ] || { echo "no registry read recorded"; return 1; }
  grep -q '^cosign ' <<<"$reads" || { echo "cosign was not run"; return 1; }
  unauth=$(grep -v -- "-v $SX/auth.json:/auth/config.json:ro -e DOCKER_CONFIG=/auth" <<<"$reads" | cut -c1-120)
  [ -z "$unauth" ] || { echo "read without the registry login: $unauth"; return 1; }
}
expect_pass "site-data: cosign, trivy and grype read a private release with the registry login (2027-01-01)" sx_auth

# What changed in each release (S.1 extension, Jira SA-10290). A fixture git
# repository holds one image, and a stub engine answers crane with six
# releases whose labels name its commits: -1 at c1; -2 at c2 (only the base
# digest changed); -3 at c3 (an unrelated file changed: no input changed); -4 at
# the merge of pull request 14 (a deviation, its patch and an exception added);
# -5 at a commit that is not in the history; -6 without a revision label.
# Nothing is signed (gh fails), and the test history records a publish of -4.
SR="$TMP/site-releases"
mkdir -p "$SR/repo/images/rel" "$SR/stacks" "$SR/bin" "$SR/out" "$SR/history/runs/rel/p"
echo '[]' >"$SR/external.json"
sr_git() { git -C "$SR/repo" -c user.name=test -c user.email=test@example.com -c commit.gpgsign=false "$@"; }
sed "s/^name: image-good/name: rel/" "$FIX/image-good/image.yaml" >"$SR/repo/images/rel/image.yaml"
printf 'staging:\n  visibility: public\n' >>"$SR/repo/images/rel/image.yaml"
cp "$FIX/image-good/Containerfile" "$SR/repo/images/rel/Containerfile"
sr_git init -q -b main
sr_git add -A && sr_git commit -q -m "rel: add the image (#11)"
sr_c1=$(sr_git rev-parse HEAD)
sed 's/^ARG BASE_TAG=latest@sha256:0123/ARG BASE_TAG=latest@sha256:4567/' "$FIX/image-good/Containerfile" >"$SR/repo/images/rel/Containerfile"
sr_git commit -q -am "rel: bump the UBI base (#12)"
sr_c2=$(sr_git rev-parse HEAD)
echo unrelated >"$SR/repo/README.md"
sr_git add -A && sr_git commit -q -m "docs: an unrelated change (#13)"
sr_c3=$(sr_git rev-parse HEAD)
sr_git checkout -q -b fix
mkdir -p "$SR/repo/images/rel/patches"
echo 'a patch' >"$SR/repo/images/rel/patches/0001-bump.patch"
printf 'deviations:\n  - patch: patches/0001-bump.patch\n    reason: a fix\n    fixes: [CVE-2026-1111]\n    bumps:\n      - golang.org/x/net v1 -> v2\n    upstreamPR: none yet\n' >>"$SR/repo/images/rel/image.yaml"
echo '{"statements":[{"vulnerability":{"name":"CVE-2026-2222"},"status":"affected"},{"vulnerability":{"name":"CVE-2026-3333"},"status":"fixed"}]}' >"$SR/repo/images/rel/vex.openvex.json"
sr_git add -A && sr_git commit -q -m "rel: fix CVE-2026-1111"
sr_git checkout -q main
sr_git merge -q --no-ff fix -m "Merge pull request #14 from stakater/fix/rel" -m "rel: fix CVE-2026-1111, except CVE-2026-2222"
sr_c4=$(sr_git rev-parse HEAD)
sr_base1=sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
sr_base2=sha256:4567456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
sr_labels() { # <n> <revision or ""> <base digest>
  jq -cn --arg r "$2" --arg b "$3" '{config: {Labels: ({"com.stakater.upstream.version": "v1.2.3", "com.stakater.upstream.commit": "0123456789abcdef0123456789abcdef01234567",
    "org.opencontainers.image.base.name": "registry.access.redhat.com/ubi9/ubi-minimal:latest", "org.opencontainers.image.base.digest": $b}
    + (if $r == "" then {} else {"org.opencontainers.image.revision": $r} end))}}' >"$SR/config-$1.json"
}
sr_labels 1 "$sr_c1" "$sr_base1"
sr_labels 2 "$sr_c2" "$sr_base2"
sr_labels 3 "$sr_c3" "$sr_base2"
sr_labels 4 "$sr_c4" "$sr_base2"
sr_labels 5 ffffffffffffffffffffffffffffffffffffffff "$sr_base2"
sr_labels 6 "" "$sr_base2"
now=$(date +%s)
printf '{"timestamp":%s,"image":"rel","trigger":"publish","ref":"ghcr.io/stakater/ubi/rel@sha256:%064d","tag":"v1.2.3-4","url":"https://github.com/stakater/hardened-images/actions/runs/4"}' $((now - 7200)) 4 >"$SR/history/runs/rel/p/started.json"
printf '{"timestamp":%s,"passed":true,"result":"SUCCESS","metadata":{"platform":"kind"}}' $((now - 7000)) >"$SR/history/runs/rel/p/finished.json"
cat >"$SR/engine" <<'STUB'
#!/usr/bin/env bash
# run --rm [options] <tool image> <arguments>: crane answers six releases; every other tool fails.
here=$(dirname "$0")
all="$*"
case "$all" in
  *"/crane:"*" ls "*) printf 'v1.2.3-%s\n' 1 2 3 4 5 6 ;;
  *"/crane:"*" digest "*) printf 'sha256:%064d\n' "${all##*-}" ;;
  *"/crane:"*" config "*) n=$(printf '%s' "${all##*:}" | sed 's/^0*//') && cat "$here/config-$n.json" ;;
  *"/yq:"*) exec "$SR_REAL_ENGINE" "$@" ;; # image.yaml is read with the real yq
  *) exit 1 ;;
esac
STUB
printf '#!/bin/sh\nexit 1\n' >"$SR/bin/gh"
chmod +x "$SR/engine" "$SR/bin/gh"
sr_real=${ENGINE:-docker}
echo '[]' >"$SR/products.json"
sr_data() {
  SITE_PRODUCTS="$SR/products.json" PATH="$SR/bin:$PATH" SR_REAL_ENGINE="$sr_real" ENGINE="$SR/engine" REGISTRY_AUTH_FILE=/nonexistent SITE_HISTORY_DIR="$SR/history" \
    SITE_TRIVY_CACHE="$SR/tc" SITE_GRYPE_CACHE="$SR/gc" SITE_GIT_DIR="$SR/repo" \
    SITE_IMAGES_DIR="$SR/repo/images" SITE_STACKS_DIR="$SR/stacks" SITE_EXTERNAL="$SR/external.json" scripts/site-data.sh "$SR/out"
}
src() { jq -e --arg tag "$1" ".changes[] | select(.tag == \$tag) | $2" "$SR/out/details/rel.json" >/dev/null; } # src <tag> <filter>
expect_pass "site-data releases: writes the details with a stub registry and a fixture history" sr_data
expect_pass "site-data releases: one record per release, newest first, each naming the one before" \
  bash -c "jq -e '[.changes[] | [.tag, .previous]] == [[\"v1.2.3-6\",\"v1.2.3-5\"],[\"v1.2.3-5\",\"v1.2.3-4\"],[\"v1.2.3-4\",\"v1.2.3-3\"],[\"v1.2.3-3\",\"v1.2.3-2\"],[\"v1.2.3-2\",\"v1.2.3-1\"],[\"v1.2.3-1\",null]]' '$SR/out/details/rel.json' >/dev/null"
expect_pass "site-data releases: a release whose inputs differ only in the base digest shows exactly that change, and its commit" \
  src v1.2.3-2 ".status == \"compared\" and .diff.inputsChanged == true and .diff.base == {from: \"$sr_base1\", to: \"$sr_base2\"} and .diff.upstream == null
    and .diff.files == [\"images/rel/Containerfile\"] and .diff.fixesAdded == [] and .diff.patches == [] and .diff.exceptionsAdded == []
    and (.diff.commits | length == 1) and .diff.commits[0].title == \"rel: bump the UBI base (#12)\" and .diff.commits[0].pr == 12"
expect_pass "site-data releases: a rebuild with no change to the image's inputs says so, with no commits and no changes" \
  src v1.2.3-3 '.status == "compared" and .diff.inputsChanged == false and .diff.files == [] and .diff.commits == [] and .diff.base == null and (.diff.paths | index("tools.env") != null)'
expect_pass "site-data releases: an added deviation shows its CVE, its bump, its patch and its exception, and the pull request" \
  src v1.2.3-4 '.diff.fixesAdded == ["CVE-2026-1111"] and .diff.fixesRemoved == [] and .diff.bumpsAdded == ["golang.org/x/net v1 -> v2"]
    and .diff.patches == [{status: "added", file: "images/rel/patches/0001-bump.patch"}] and .diff.exceptionsAdded == ["CVE-2026-2222"] and .diff.exceptionsRemoved == []
    and (.diff.commits | length == 1) and .diff.commits[0].pr == 14 and .diff.commits[0].title == "rel: fix CVE-2026-1111, except CVE-2026-2222"
    and (.diff.compare | endswith("/compare/'"$sr_c3...$sr_c4"'"))'
expect_pass "site-data releases: the publish run recorded for a digest is linked; none is invented for the others" \
  bash -c "jq -e '[.changes[] | .publishRun] == [null, null, \"https://github.com/stakater/hardened-images/actions/runs/4\", null, null, null]' '$SR/out/details/rel.json' >/dev/null"
expect_pass "site-data releases: an unsigned release says its provenance was not found, never verified" \
  bash -c "jq -e 'all(.changes[]; .provenance == \"none\")' '$SR/out/details/rel.json' >/dev/null"
expect_pass "site-data releases: a commit not in the history is unknown, never no change" \
  src v1.2.3-5 '.status == "unknown" and .diff == null and (.why | test("not in this repository"))'
expect_pass "site-data releases: a release without a revision label is unknown, never no change" \
  src v1.2.3-6 '.status == "unknown" and .diff == null and (.why | test("revision label"))'
expect_pass "site-data releases: the oldest release listed has nothing to compare with" \
  src v1.2.3-1 '.status == "first" and .diff == null and .labels.revision == "'"$sr_c1"'"'
expect_pass "site-data releases: the catalogue's releases stay small, without labels" \
  bash -c "jq -e '.images[0].releases | length == 6 and all(has(\"labels\") | not)' '$SR/out/catalog.json' >/dev/null"
expect_pass "site: each release tag links to its own view, which says when nothing changed" \
  bash -c "grep -q '\"#release-\" + ' site/app.js && grep -q 'Rebuilt, no change to the image' site/app.js"
expect_pass "workflows: the site checks out the whole history, so it can read what changed between releases" \
  bash -c "grep -A5 'stakater/actions/checkout' .github/workflows/site.yaml | grep -q 'fetch-depth: 0'"

# ------------------------------------------------------------ site-pages.sh
# The static product pages (story S.2), from a fixture catalogue: product kv
# (two images, one chart) with an online-like kv-1 (released, scanned clean,
# passed on OpenShift and kind, a parity record) and kv-2 (two fixable
# findings, no passing run); product bare, whose image nothing could be read
# of (as offline). Its summary carries markup, which must come out escaped.
PG="$TMP/site-pages"
mkdir -p "$PG/out/details"
pg_digest=sha256:$(printf '%064d' 1)
cat >"$PG/out/catalog.json" <<JSON
{ "generated": "2026-12-31T06:47:00Z", "commit": "0123456789abcdef0123456789abcdef01234567", "source": "https://github.com/stakater/hardened-images", "offline": false,
  "products": [
    { "id": "kv", "name": "KV <b>", "category": "Data store", "summary": "A <script>alert(1)</script> store", "images": ["kv-1", "kv-2"], "charts": ["kv"] },
    { "id": "bare", "name": "Bare", "category": "Kubernetes component", "summary": null, "images": ["bare"], "charts": [] } ],
  "images": [
    { "name": "kv-1", "kind": "container", "summary": "KV 1", "visibility": "private", "repository": null,
      "upstream": { "repo": "https://github.com/example/kv", "version": "1.0", "commit": "0123456789abcdef0123456789abcdef01234567", "license": "BSD-3-Clause" },
      "deviations": [ { "reason": "r", "fixes": ["CVE-2026-0001"], "bumps": ["example.com/dep v1 -> v2"], "upstreamPR": "none yet" } ],
      "base": { "image": "registry.access.redhat.com/ubi9/ubi-micro", "digest": "$pg_digest" },
      "releases": [ { "tag": "1.0-2", "digest": "$pg_digest", "provenance": "verified" }, { "tag": "1.0-1", "digest": "$pg_digest", "provenance": "verified" } ],
      "container": { "architecture": "amd64", "size": 1048576, "created": "2026-12-30T00:00:00Z" },
      "scan": { "status": "scanned", "scanner": "trivy 1 and grype 1", "scanners": [ { "name": "trivy", "state": "read" }, { "name": "grype", "state": "read" } ],
                "scannedAt": "2026-12-31T06:40:00Z", "total": 3, "bySeverity": { "HIGH": 1, "LOW": 2 }, "fixableCriticalHigh": 0 },
      "exceptions": [], "findings": { "status": "none" }, "signature": "verified", "sbom": "verified",
      "tests": { "status": "recorded", "passedOn": [
        { "platform": "openshift", "version": "4.21.32", "kubernetes": "v1.34.9", "timestamp": 1798700000, "tag": "1.0-2" },
        { "platform": "kind", "version": "v1.36.4", "kubernetes": "v1.36.4", "timestamp": 1798690000, "tag": "1.0-2" } ] },
      "upstreamImage": "docker.io/example/kv:1.0", "noUpstreamImage": null,
      "parity": [ { "difference": "entrypoint", "reason": "no shell wrapper" } ] },
    { "name": "kv-2", "kind": "container", "summary": "KV 2", "visibility": "private", "repository": null,
      "upstream": { "repo": "https://github.com/example/kv", "version": "2.0", "commit": "1123456789abcdef0123456789abcdef01234567", "license": "BSD-3-Clause" },
      "deviations": [], "base": { "image": "registry.access.redhat.com/ubi9/ubi-minimal", "digest": "$pg_digest" },
      "releases": [ { "tag": "2.0-1", "digest": "$pg_digest", "provenance": "verified" } ], "container": null,
      "scan": { "status": "scanned", "scanner": "trivy 1 and grype 1", "scanners": [ { "name": "trivy", "state": "read" }, { "name": "grype", "state": "read" } ],
                "scannedAt": "2026-12-31T06:41:00Z", "total": 2, "bySeverity": { "CRITICAL": 2 }, "fixableCriticalHigh": 2 },
      "exceptions": [], "findings": { "status": "open", "url": "https://github.com/stakater/hardened-images/issues/1" }, "signature": "verified", "sbom": "verified",
      "tests": { "status": "recorded", "passedOn": [] }, "upstreamImage": null, "noUpstreamImage": "upstream publishes none", "parity": [] },
    { "name": "bare", "kind": "container", "summary": "Bare", "visibility": "private", "repository": null,
      "upstream": { "repo": "https://github.com/example/bare", "version": "v0.1.0", "commit": "2123456789abcdef0123456789abcdef01234567", "license": "Apache-2.0" },
      "deviations": [], "base": { "image": "registry.access.redhat.com/ubi9/ubi-minimal", "digest": "$pg_digest" },
      "releases": [], "container": null, "scan": { "status": "unknown" }, "exceptions": [], "findings": { "status": "unknown" },
      "signature": "unknown", "sbom": "unknown", "tests": { "status": "unknown" }, "upstreamImage": null, "noUpstreamImage": null, "parity": [] } ],
  "charts": [ { "name": "kv", "source": "stakater", "chart": { "name": "kv", "version": "0.1.0", "appVersion": "1.0" }, "upstream": null,
                "images": [ { "name": "kv-1" } ], "tests": [ { "image": "kv-1", "script": "scripts/chart-test.sh", "helmTest": true } ] } ] }
JSON
echo '{"container": {"architecture": "amd64", "os": "linux", "user": "1001", "entrypoint": ["/usr/bin/kv"], "ports": ["6379/tcp"], "created": "2026-12-30T00:00:00Z", "labels": {"a": "b"}},
  "sbom": {"status": "verified", "files": [{"kind": "dependencies", "file": "sbom/kv-1.dependencies.spdx.json", "tool": "hermeto", "packages": 2}, {"kind": "image", "file": "sbom/kv-1.image.spdx.json", "tool": "syft", "packages": 3}]}}' >"$PG/out/details/kv-1.json"
echo '{"container": null, "sbom": {"status": "verified", "files": []}}' >"$PG/out/details/kv-2.json"
echo '{"container": null, "sbom": {"status": "unknown", "files": []}}' >"$PG/out/details/bare.json"
cp site/index.html "$PG/out/index.html"
pg_run() { SITE_BASE_URL=https://example.com/site "$ROOT/scripts/site-pages.sh" "$1"; }
expect_pass "site-pages: writes a page and its markdown per product" \
  bash -c "cd '$ROOT' && SITE_BASE_URL=https://example.com/site scripts/site-pages.sh '$PG/out' && for p in kv bare; do [ -s '$PG/out/products/'\$p/index.html ] && [ -s '$PG/out/products/'\$p/index.md ] || exit 1; done"
pgh() { grep -q -- "$2" "$PG/out/products/$1/index.html"; } # pgh <product> <fixed-ish text>
pgnot() { ! grep -q -- "$2" "$PG/out/products/$1/index.html"; }
expect_pass "site-pages: a title, description, canonical URL, Open Graph and markdown link of its own" \
  bash -c "f='$PG/out/products/kv/index.html'; grep -q '<title>KV &lt;b&gt; – hardened images and Helm chart · Stakater Hardened Artifacts</title>' \"\$f\" &&
    grep -q '<meta name=\"description\" content=\"A &lt;script&gt;' \"\$f\" && grep -q '<link rel=\"canonical\" href=\"https://example.com/site/products/kv/\">' \"\$f\" &&
    grep -q '<meta property=\"og:url\" content=\"https://example.com/site/products/kv/\">' \"\$f\" && grep -q 'property=\"og:title\"' \"\$f\" &&
    grep -q '<link rel=\"alternate\" type=\"text/markdown\" href=\"index.md\">' \"\$f\""
pg_jsonld() {
  sed -n 's#.*<script type="application/ld+json">\(.*\)</script>.*#\1#p' "$PG/out/products/kv/index.html" |
    jq -e '.["@type"] == "SoftwareApplication" and .url == "https://example.com/site/products/kv/" and .softwareVersion == "1.0-2"
      and .license == "BSD-3-Clause" and (.isBasedOn | length == 2 and all(.["@type"] == "SoftwareSourceCode" and .codeRepository == "https://github.com/example/kv"))
      and (has("offers") | not) and (has("aggregateRating") | not)' >/dev/null
}
expect_pass "site-pages: JSON-LD that parses, a SoftwareApplication based on upstream's source, nothing we cannot back" pg_jsonld
pg_sections() {
  local p s
  for p in kv bare; do
    for s in versions tested vulnerabilities evidence source install helm lifecycle sovereignty migration; do
      grep -q "<section class=\"card\" id=\"$s\">" "$PG/out/products/$p/index.html" || { echo "$p: no section $s"; return 1; }
    done
  done
}
expect_pass "site-pages: every page has the ten sections the owner listed" pg_sections
expect_pass "site-pages: every value is escaped" \
  bash -c "! grep -rq --include='*.html' '<script>alert' '$PG/out/products' && ! grep -q '<b>' '$PG/out/products/kv/index.html' && grep -q 'A &lt;script&gt;alert(1)&lt;/script&gt; store' '$PG/out/products/kv/index.html'"
expect_pass "site-pages: a platform only from a recorded passing run, with its version, date and release" \
  pgh kv 'Passed on OpenShift 4.21.32 (Kubernetes v1.34.9) on 2026-12-31, release 1.0-2'
expect_pass "site-pages: kind by its Kubernetes version" pgh kv 'Passed on Kubernetes v1.36.4 (kind) on 2026-12-31, release 1.0-2'
expect_pass "site-pages: an image with no passing run says so" pgh kv 'No passing run recorded in the last 90 days.'
expect_pass "site-pages: an unread history is not a passing result" pgh bare 'The test history could not be read'
expect_pass "site-pages: no support, works-on or certification claim" \
  bash -c "! grep -rqiE 'works on openshift|supported on|certified by|is certified|>certified' '$PG/out/products'"
expect_pass "site-pages: clean only when clean, fixable findings counted, the date of the assessment" \
  bash -c "[ \"\$(grep -o 'No fixable critical or high vulnerability' '$PG/out/products/kv/index.html' | wc -l | tr -d ' ')\" = 1 ] &&
    grep -q '2 fixable critical or high vulnerabilities; 2 detected in all (2 critical)' '$PG/out/products/kv/index.html' &&
    grep -q 'assessed 2026-12-31 06:40 UTC' '$PG/out/products/kv/index.html' && grep -q 'issues/1' '$PG/out/products/kv/index.html'"
expect_pass "site-pages: an image that could not be scanned is never clean" \
  bash -c "! grep -q 'No fixable critical' '$PG/out/products/bare/index.html' && grep -q 'could not be scanned' '$PG/out/products/bare/index.html'"
expect_pass "site-pages: what has no data says not yet available or could not be checked" \
  bash -c "grep -q 'No release could be read from the registry' '$PG/out/products/bare/index.html' && grep -q 'Signature: could not be checked' '$PG/out/products/bare/index.html' &&
    grep -qE 'Upstream&(#39|apos);s image: not yet available' '$PG/out/products/bare/index.html' && grep -q 'End-of-support dates per version: not yet available.' '$PG/out/products/bare/index.html'"
expect_pass "site-pages: the SBOM of the image first, linked for download" \
  bash -c "grep -o 'sbom/kv-1\.[a-z]*\.spdx\.json' '$PG/out/products/kv/index.html' | head -n 1 | grep -q image"
expect_pass "site-pages: installation by digest with credentials, never an address of ours" \
  bash -c "grep -q 'podman pull &quot;\$IMAGE@$pg_digest&quot;' '$PG/out/products/kv/index.html' && grep -q 'imagePullSecrets' '$PG/out/products/kv/index.html' &&
    grep -q 'Runs as: UID 1001' '$PG/out/products/kv/index.html' && ! grep -rq 'ghcr\.io/stakater' '$PG/out/products'"
expect_pass "site-pages: the Helm chart of the product, or none yet" \
  bash -c "grep -q 'Chart kv' '$PG/out/products/kv/index.html' && grep -q 'Chart test with kv-1, and its helm test' '$PG/out/products/kv/index.html' &&
    grep -q 'No Helm chart from Stakater for this product yet' '$PG/out/products/bare/index.html'"
expect_pass "site-pages: the lifecycle quotes the patch SLA (ADR-002 rule 4), no more" \
  bash -c "grep -q 'Fixable CRITICAL vulnerabilities within 7 days, fixable HIGH within 30 days; upstream minor releases within 30 days.' '$PG/out/products/kv/index.html' &&
    grep -q 'Fixable CRITICAL vulnerabilities within 7 days, fixable HIGH within 30 days; upstream minor releases within 30 days.' docs/adr/ADR-002-*.md"
expect_pass "site-pages: migration names upstream's image and each recorded difference, or why there is none" \
  bash -c "grep -q 'docker.io/example/kv:1.0' '$PG/out/products/kv/index.html' && grep -q 'Differs in entrypoint: no shell wrapper' '$PG/out/products/kv/index.html' &&
    grep -q 'Upstream publishes no image: upstream publishes none' '$PG/out/products/kv/index.html' && grep -q 'Entrypoint here: /usr/bin/kv' '$PG/out/products/kv/index.html'"
expect_pass "site-pages: the foundation is named from the base image" pgh kv 'Runtime base: UBI 9 Micro, UBI 9 Minimal, pinned by digest.'
expect_pass "site-pages: each image's full evidence page is linked" pgh kv 'href="../../image.html?name=kv-1"'
expect_pass "site-pages: the markdown copy has the same facts" \
  bash -c "grep -q '^# KV <b>' '$PG/out/products/kv/index.md' && grep -q '^## Tested on Kubernetes and OpenShift' '$PG/out/products/kv/index.md' && grep -q 'Passed on OpenShift 4.21.32' '$PG/out/products/kv/index.md'"
expect_pass "site-pages: the sitemap lists the pages and every product" \
  bash -c "f='$PG/out/sitemap.xml'; head -n 1 \"\$f\" | grep -q '^<?xml' && grep -q '<loc>https://example.com/site/</loc>' \"\$f\" && grep -q '<loc>https://example.com/site/products/kv/</loc>' \"\$f\" &&
    grep -q '<loc>https://example.com/site/products/bare/</loc>' \"\$f\" && grep -q '<lastmod>2026-12-31</lastmod>' \"\$f\""
expect_pass "site-pages: robots.txt names the sitemap" grep -qx 'Sitemap: https://example.com/site/sitemap.xml' "$PG/out/robots.txt"
expect_pass "site-pages: llms.txt has the site's name, a summary and a link to each product's markdown" \
  bash -c "f='$PG/out/llms.txt'; head -n 1 \"\$f\" | grep -qx '# Stakater Hardened Artifacts' && grep -q '^> ' \"\$f\" && grep -q '^Base URL: https://example.com/site/' \"\$f\" &&
    grep -q '^- \[KV <b>\](products/kv/index.md): Data store' \"\$f\" && grep -q '^- \[Bare\](products/bare/index.md)' \"\$f\" && grep -q 'stakater.com/contact' \"\$f\""
mkdir -p "$PG/leak/details" && cp "$PG/out/details/"*.json "$PG/leak/details/" && cp site/index.html "$PG/leak/" &&
  jq '.images[0].upstreamImage = "ghcr.io/stakater/ubi/kv-1:1.0"' "$PG/out/catalog.json" >"$PG/leak/catalog.json"
expect_fail "site-pages: a page that would name our GHCR address fails" "names a GHCR address" pg_run "$PG/leak"
mkdir -p "$PG/noprod" && jq '.products = []' "$PG/out/catalog.json" >"$PG/noprod/catalog.json"
expect_fail "site-pages: a catalogue without products fails" "no products" pg_run "$PG/noprod"
mkdir -p "$PG/badid/details" && cp "$PG/out/details/"*.json "$PG/badid/details/" && cp site/index.html "$PG/badid/" && jq '.products[1].id = "../x"' "$PG/out/catalog.json" >"$PG/badid/catalog.json"
expect_fail "site-pages: a product id that is not a safe path fails" "not a safe path" pg_run "$PG/badid"
# clean is site/app.js's clean(): scanned, nothing fixable critical or high,
# both scanners ran, no temporary exception; and the clean words only beside it.
# shellcheck disable=SC2016 # fixed strings of the script, not expansions
site_pages_clean_guarded() {
  local f=${1:-scripts/site-pages.sh}
  grep -qF 'def clean($img): ($img.scan.status == "scanned") and ($img.scan.fixableCriticalHigh == 0) and allRan($img.scan) and (($img | temporary | length) == 0);' "$f" &&
    grep -qF 'def allRan($s): (($s.scanners // []) | length) > 0 and all(($s.scanners // [])[]; .state != "failed") and ($s.grypeSources != false);' "$f" &&
    ! grep -n 'No fixable critical or high' "$f" | grep -v 'clean('
}
expect_pass "site-pages: 'No fixable critical or high' only where clean() holds, and clean() is the pages' rule" site_pages_clean_guarded
# shellcheck disable=SC2016 # a fixture of jq source, not an expansion
printf 'def clean($img): true;\n"No fixable critical or high"\n' >"$PG/unguarded.sh"
expect_fail "site-pages: an unguarded clean claim is caught" "" site_pages_clean_guarded "$PG/unguarded.sh"
# The product cards, written into index.html (after the owner's screenshot):
# kv is two images and a chart, verified and one image not clean; bare is
# one image nothing could be read of.
pgc() { grep -q -- "$1" "$PG/out/index.html"; }
expect_pass "site-pages: index.html gets a card per product, linking its page, in place of the marker" \
  bash -c "[ \"\$(grep -c 'class=\"pcard\"' '$PG/out/index.html')\" = 2 ] && ! grep -q 'products: written by scripts/site-pages.sh' '$PG/out/index.html' && grep -q 'href=\"products/kv/\"' '$PG/out/index.html'"
expect_pass "site-pages: a card says what is available and its category, for the tabs and search; no licence or foundation (lean, 2027-01-01)" \
  bash -c "grep -q '<span class=\"pline\">2 images · Helm chart</span>' '$PG/out/index.html' && grep -q '<span class=\"pline\">Latest release not read</span>' '$PG/out/index.html' &&
    ! grep -q 'Foundation:' '$PG/out/index.html' && grep -q 'data-kind=\"image chart\"' '$PG/out/index.html' && grep -q '<span class=\"pcat\">Data store</span>' '$PG/out/index.html' && grep -q 'data-search=\"kv &lt;b&gt; data store' '$PG/out/index.html'"
expect_pass "site-pages: evidence is said once for the site; a card flags only what could not be verified" \
  bash -c "! grep -q 'SBOM · Signed · Provenance' '$PG/out/index.html' && [ \"\$(grep -o 'Evidence could not be read' '$PG/out/index.html' | wc -l | tr -d ' ')\" = 1 ] && grep -q 'Every release is published signed' '$PG/out/index.html'"
expect_pass "site-pages: a patched product carries the chip inside its status" \
  grep -q '2 fixable critical or high</span><span class="chip">Patched ahead of upstream</span></span>' "$PG/out/index.html"
expect_pass "site-pages: a card is clean only if every image is clean; fixable findings are counted" \
  bash -c "! grep -q 'No fixable critical or high' '$PG/out/index.html' && grep -q '2 fixable critical or high' '$PG/out/index.html'"
# The index is lean (owner, 2027-01-01: "the home/index page should be lean
# with summary"): one short status per card, never a list of CVEs; the list is
# on the product and image pages. kv-2 ships two vulnerabilities under
# temporary exceptions; bare could not be scanned.
mkdir -p "$PG/exc/details" && cp "$PG/out/details/"*.json "$PG/exc/details/" && cp site/index.html "$PG/exc/index.html"
jq '(.images[] | select(.name == "kv-2")) |= (.scan.fixableCriticalHigh = 0 | .exceptions = [
      {vulnerability: "CVE-2026-9001", temporary: true, expires: "2099-01-27T00:00:00Z"},
      {vulnerability: "CVE-2026-9002", temporary: true, expires: "2099-02-01T00:00:00Z"}])' "$PG/out/catalog.json" >"$PG/exc/catalog.json"
expect_pass "site-pages: the lean index writes with exceptions" pg_run "$PG/exc"
expect_pass "site-pages: a card says how many are fixable and how many excepted until when, in one line" \
  grep -q '<span class="pvuln bad">0 fixable critical or high · 2 excepted until 2099-01-27</span>' "$PG/exc/index.html"
expect_pass "site-pages: a card with an image that could not be scanned says the scan is unavailable" \
  grep -q '<span class="pvuln quiet">Scan unavailable</span>' "$PG/exc/index.html"
expect_pass "site-pages: the index names no CVE; the product page lists them" \
  bash -c "! grep -q 'CVE-' '$PG/exc/index.html' && grep -q 'CVE-2026-9001' '$PG/exc/products/kv/index.html'"
# Fixable findings under a temporary exception count as excepted, not fixable.
mkdir -p "$PG/exc2/details" && cp "$PG/out/details/"*.json "$PG/exc2/details/" && cp site/index.html "$PG/exc2/index.html"
jq '(.images[] | select(.name == "kv-2")) |= (.scan.fixableCriticalHighExcepted = 2 | .exceptions = [
      {vulnerability: "CVE-2026-9001", temporary: true, expires: "2099-01-27T00:00:00Z"}, {vulnerability: "CVE-2026-9002", temporary: true, expires: "2099-01-27T00:00:00Z"}])' "$PG/out/catalog.json" >"$PG/exc2/catalog.json"
expect_pass "site-pages: fixable findings a temporary exception covers are counted as excepted, not fixable" \
  bash -c "cd '$ROOT' && SITE_BASE_URL=https://example.com/site scripts/site-pages.sh '$PG/exc2' 2>/dev/null && grep -q '>0 fixable critical or high · 2 excepted until 2099-01-27<' '$PG/exc2/index.html'"
# One header on every page (owner, 2027-01-02: the image page's menu was not
# the index's): the same brand, the same items in the same order, the same
# source link; only which item is the current page differs, and a product
# page's links start with ../../.
site_header_of() { sed -n '/<header/,/<\/header>/p' "$1" | sed -e 's# aria-current="page"##' -e 's#\.\./\.\./##g'; }
site_one_header() { # <product page> [<page>...]
  local product=$1 ref page p cur want head
  shift
  ref=$(site_header_of site/index.html)
  grep -q '<a href="index.html#redhat">Used from Red Hat</a>' <<<"$ref" || { echo "site/index.html: no 'Used from Red Hat' in the header"; return 1; }
  for page in "${@:-site/index.html site/image.html site/charts.html site/daily.html}" "$product"; do
    for p in $page; do
      [ "$(site_header_of "$p")" = "$ref" ] || { echo "$p: a header other than the index's"; diff <(site_header_of "$p") <(echo "$ref") | head -5; return 1; }
      head=$(sed -n '/<header/,/<\/header>/p' "$p")
      cur=$(grep -c 'aria-current="page"' <<<"$head")
      case "$p" in *charts.html) want=Charts ;; *daily.html) want="Daily tests" ;; *) want=Images ;; esac
      if [ "$cur" != 1 ] || ! grep -q "aria-current=\"page\"[^>]*>$want</a>" <<<"$head"; then echo "$p: not one current item, $want"; return 1; fi
    done
  done
}
expect_pass "site: a product page's breadcrumb starts where the image page's does, at Images" \
  bash -c "grep -q '<nav class=\"wrap crumb\" aria-label=\"Breadcrumb\"><a href=\"../../index.html\">Images</a>' '$PG/out/products/kv/index.html' && grep -q '<a href=\"index.html\">Images</a>' site/image.html"
expect_pass "site: every page, product pages too, has the index's header; only the current item differs (owner 2027-01-02)" \
  site_one_header "$PG/out/products/kv/index.html"
printf '<header class="top"><nav class="nav"><a aria-current="page" href="index.html#images">Images</a><a href="charts.html">Charts</a><a href="daily.html">Daily tests</a></nav></header>\n' >"$PG/short-nav.html"
expect_fail "site: a page with a shorter menu is caught" "other than the index" site_one_header "$PG/short-nav.html"
# Each image on a product page links its own page, and each release its
# changes there (owner, 2027-01-02: "why can't I click the individual image").
expect_pass "site-pages: each image of a product links its own page, and each release its changes" \
  bash -c "grep -q '<h3 class=\"mono\"><a href=\"../../image.html?name=kv-1\">kv-1</a></h3>' '$PG/out/products/kv/index.html' &&
    grep -q '<a href=\"../../image.html?name=kv-1#release-1.0-1\">1.0-1</a>' '$PG/out/products/kv/index.html' &&
    grep -q '(../../image.html?name=kv-1)' '$PG/out/products/kv/index.md'"
# What the S.1 index showed and the lean index does not (the audit of
# 2027-01-02), back on the detail pages: each image's size, and the guide to
# what each licence lets you do; and on the index one summary line.
expect_pass "site-pages: a product page gives each image's size and links the licence guide" \
  bash -c "grep -q '<li>Size: 1 MB</li>' '$PG/out/products/kv/index.html' && grep -q 'What each licence lets you do: https://github.com/stakater/hardened-images/blob/main/docs/licences-tldr.md' '$PG/out/products/kv/index.html'"
expect_pass "site-pages: the index says how many images, products and patched images there are, in one line" \
  bash -c "grep -q '<p class=\"summary\">3 images in 2 products; 1 patched ahead of upstream.</p>' '$PG/out/index.html'"
mkdir -p "$PG/nomark/details" && cp "$PG/out/details/"*.json "$PG/nomark/details/" && cp "$PG/out/catalog.json" "$PG/nomark/" && echo '<main></main>' >"$PG/nomark/index.html"
expect_fail "site-pages: an index.html without the marker fails; the grid is never left empty" "no line" pg_run "$PG/nomark"
expect_pass "site-pages: make site runs it after site-data.sh" \
  bash -c "make -n site SITE_OUT=/nonexistent 2>/dev/null | grep -A3 'scripts/site-data.sh' | grep -q 'scripts/site-pages.sh'"

# ------------------------------------------------- platform-info.sh
# What a run ran on (T.2 step 6), from a stubbed kubectl and kind.
PI="$TMP/platform"
mkdir -p "$PI/bin"
cat >"$PI/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
[ "${STUB_CLUSTER:-}" = down ] && exit 1
case "$*" in
  "version -o json") echo '{"serverVersion":{"gitVersion":"v1.36.4"}}' ;;
  "get nodes -o json") echo '{"items":[{"status":{"nodeInfo":{"architecture":"amd64","osImage":"Debian GNU/Linux 12"}}}]}' ;;
  "get clusterversion version"*) [ "${STUB_CLUSTER:-}" = openshift ] && printf '4.20.3' || exit 1 ;;
  *) exit 1 ;;
esac
STUB
printf '#!/usr/bin/env bash\necho "kind v0.32.0 go1.26 linux/amd64"\n' >"$PI/bin/kind"
chmod +x "$PI/bin/kubectl" "$PI/bin/kind"
pinfo() { PATH="$PI/bin:$PATH" scripts/platform-info.sh "$@"; }
pi_is() { # <jq filter> <args...>
  local filter=$1 out
  shift
  out=$(pinfo "$@") || return 1
  printf '%s' "$out" | jq -e "$filter" >/dev/null || {
    echo "got $out"
    return 1
  }
}
expect_pass "platform-info: a kind cluster is kind, with kind's version, node image and the Kubernetes version" \
  pi_is '.platform == "kind" and ."kind-version" == "v0.32.0" and ."node-image" == "kindest/node:v1.36.4" and ."kubernetes-version" == "v1.36.4" and .arch == "amd64"' --kind kindest/node:v1.36.4
expect_pass "platform-info: a cluster with a ClusterVersion is OpenShift, with its version" \
  env STUB_CLUSTER=openshift bash -c "PATH='$PI/bin:$PATH' scripts/platform-info.sh | jq -e '.platform == \"openshift\" and .\"openshift-version\" == \"4.20.3\" and (has(\"kind-version\") | not)'"
expect_pass "platform-info: any other cluster is kubernetes, never kind" \
  pi_is '.platform == "kubernetes" and (has("kind-version") | not)'
expect_fail "platform-info: a cluster that cannot be read fails, and no platform is guessed" "cannot read" \
  env STUB_CLUSTER=down PATH="$PI/bin:$PATH" scripts/platform-info.sh --kind kindest/node:v1.36.4

# ---------------------------------------------------- test-record.sh
# One run written down (T.2 step 6): cases from the logs only.
TR="$TMP/test-record"
mkdir -p "$TR/pass" "$TR/fail" "$TR/none" "$TR/out"
printf 'ok   - labels match\n' >"$TR/pass/test-image.txt"
printf 'ok   - Ready\nok   - functional: stores a row\n' >"$TR/pass/smoke.txt"
printf '{"platform":"kind","kubernetes-version":"v1.36.4"}' >"$TR/pass/platform.json"
printf 'ok   - Ready\nFAIL - functional: stores a row\n' >"$TR/fail/test.log"
rec() { # <evidence> <exit>
  RECORD_TRIGGER=retest RECORD_REF=ghcr.io/stakater/ubi/x@sha256:aa RECORD_EXIT=$2 RECORD_RUN="$(basename "$1")" RECORD_STARTED=1764770000 \
    scripts/test-record.sh images/x "$1" "$TR/out" >/dev/null
}
trec() { jq -e "$2" "$TR/out/x/"*"-$1/$3" >/dev/null; } # trec <run> <filter> <file>
expect_pass "test-record: writes a record" rec "$TR/pass" 0
expect_pass "test-record: a passing run is SUCCESS, with its platform" \
  trec pass '.passed == true and .result == "SUCCESS" and .metadata."kubernetes-version" == "v1.36.4"' finished.json
expect_pass "test-record: every ok line is a passed case, named by its log" \
  trec pass '. == [{"result":"passed","name":"test-image: labels match"},{"result":"passed","name":"smoke: Ready"},{"result":"passed","name":"smoke: functional: stores a row"}]' cases.json
expect_pass "test-record: started.json says which image, digest and why" \
  trec pass '.image == "x" and .trigger == "retest" and .ref == "ghcr.io/stakater/ubi/x@sha256:aa" and .timestamp == 1764770000' started.json
expect_pass "test-record: writes a failing re-test's record" rec "$TR/fail" 1
expect_pass "test-record: a FAIL line is a failed case and the run is FAILURE" \
  trec fail '.passed == false and .result == "FAILURE"' finished.json
expect_pass "test-record: the failed case is named" trec fail 'map(select(.result == "failed")) | .[0].name == "smoke: functional: stores a row"' cases.json
expect_pass "test-record: without a platform file the platform is unknown" trec fail '.metadata.platform == "unknown"' finished.json
expect_pass "test-record: writes a record when the logs are missing" rec "$TR/none" 0
# SA-10526: a run an outside outage kept from testing is Prow's ERROR, with
# its cause, not FAILURE (the daily report counts it apart).
mkdir -p "$TR/outage" && printf 'FAIL - the pod did not become Ready within 120s\n' >"$TR/outage/test.log"
expect_pass "test-record: writes an outage's record" \
  env RECORD_INFRA_CAUSE="registry.access.redhat.com/ubi9/ubi-minimal: HTTP status: 500" \
  RECORD_TRIGGER=retest RECORD_REF=ghcr.io/stakater/ubi/x@sha256:aa RECORD_EXIT=1 RECORD_RUN=outage RECORD_STARTED=1764770000 \
  scripts/test-record.sh images/x "$TR/outage" "$TR/out"
expect_pass "test-record: an outside outage is ERROR, not FAILURE, and names its cause (SA-10526)" \
  trec outage '.passed == false and .result == "ERROR" and (.metadata."infra-cause" | test("HTTP status: 500"))' finished.json
expect_pass "test-record: no log means FAILURE with no cases, even with exit 0" \
  bash -c "jq -e '.passed == false' '$TR/out/x/'*'-none/finished.json' >/dev/null && jq -e 'length == 0' '$TR/out/x/'*'-none/cases.json' >/dev/null"
expect_pass "test-record: a non-zero exit is FAILURE even when every line passed" \
  bash -c "mkdir -p '$TR/exit' && cp '$TR/pass/'* '$TR/exit/' && RECORD_TRIGGER=publish RECORD_REF=r@sha256:aa RECORD_EXIT=1 RECORD_RUN=exit scripts/test-record.sh images/x '$TR/exit' '$TR/out' >/dev/null && jq -e '.passed == false' '$TR/out/x/'*'-exit/finished.json' >/dev/null"
expect_fail "test-record: a reference without a digest is refused" "digest" \
  env RECORD_TRIGGER=retest RECORD_REF=ghcr.io/stakater/ubi/x:v1 scripts/test-record.sh images/x "$TR/pass" "$TR/out"
expect_fail "test-record: an unknown trigger is refused" "publish or retest" \
  env RECORD_TRIGGER=nightly RECORD_REF=r@sha256:aa scripts/test-record.sh images/x "$TR/pass" "$TR/out"

# ---------------------------------------------------- history-push.sh
# Records only ever added, also when someone else pushed first.
HP="$TMP/history-push"
mkdir -p "$HP/r1/x/run1" "$HP/r2/x/run2" "$HP/r3/y/run3"
for r in r1/x/run1 r2/x/run2 r3/y/run3; do echo '{}' >"$HP/$r/started.json"; done
git init -q --bare "$HP/remote.git"
hpush() { HISTORY_URL="$HP/remote.git" scripts/history-push.sh "$1" >/dev/null; }
hp_files() { git --git-dir="$HP/remote.git" ls-tree -r --name-only test-history 2>/dev/null | sort | tr '\n' ' '; }
expect_pass "history-push: creates the branch with the first record" \
  bash -c "HISTORY_URL='$HP/remote.git' scripts/history-push.sh '$HP/r1' >/dev/null && [ \"\$(git --git-dir='$HP/remote.git' ls-tree -r --name-only test-history)\" = runs/x/run1/started.json ]"
expect_pass "history-push: a second push adds, and keeps the first" \
  bash -c "HISTORY_URL='$HP/remote.git' scripts/history-push.sh '$HP/r2' >/dev/null && git --git-dir='$HP/remote.git' ls-tree -r --name-only test-history | grep -c started.json | grep -qx 2"
expect_pass "history-push: pushing a record that is there already changes nothing" \
  bash -c "before=\$(git --git-dir='$HP/remote.git' rev-parse test-history) && [ -n \"\$before\" ] && HISTORY_URL='$HP/remote.git' scripts/history-push.sh '$HP/r1' | grep -q 'already on' && [ \"\$(git --git-dir='$HP/remote.git' rev-parse test-history)\" = \"\$before\" ]"
# Someone else's record lands between our fetch and our push: simulated by a
# remote whose pre-receive refuses the first push, as a moved branch would.
cp -R "$HP/remote.git" "$HP/race.git"
printf '#!/bin/sh\n[ -f "%s/once" ] && exit 0\ntouch "%s/once"; exit 1\n' "$HP" "$HP" >"$HP/race.git/hooks/pre-receive"
chmod +x "$HP/race.git/hooks/pre-receive"
expect_pass "history-push: a refused push is fetched and retried, and no record is lost" \
  bash -c "HISTORY_URL='$HP/race.git' scripts/history-push.sh '$HP/r3' 2>/dev/null | grep -q added && git --git-dir='$HP/race.git' ls-tree -r --name-only test-history | grep -c started.json | grep -qx 3"
expect_fail "history-push: an unreachable history fails" "cannot reach" \
  env HISTORY_URL="$HP/nowhere.git" scripts/history-push.sh "$HP/r3"

# ---------------------------------------------------------- approved list
# ADR-011: one list of approved digests, and per product what runs today.
# Every rule of `approved.sh lint` is broken once; `check` is shown to refuse
# each kind of reference it must refuse.
APL="$FIX/approved/images.yaml"
APU="$FIX/approved/in-use.yaml"
APD="$TMP/approved"
mkdir -p "$APD"
GOOD_DIGEST="sha256:2222222222222222222222222222222222222222222222222222222222222222"
OTHER_DIGEST="sha256:9999999999999999999999999999999999999999999999999999999999999999"
# list_with <case> <sed expression>: the good list, changed by sed
list_with() {
  sed "$2" "$APL" >"$APD/$1.yaml"
  echo "$APD/$1.yaml"
}
# list_plus <case> <yaml entry>: the good list with one more entry
list_plus() {
  { cat "$APL"; printf '%s\n' "$2"; } >"$APD/$1.yaml"
  echo "$APD/$1.yaml"
}
# use_plus <case> <yaml entry>: the good in-use file with one more image
use_plus() {
  { cat "$APU"; printf '%s\n' "$2"; } >"$APD/$1-use.yaml"
  echo "$APD/$1-use.yaml"
}

expect_pass "approved: lint passes on the good list and in-use file" scripts/approved.sh lint "$APL" "$APU"
expect_fail "approved: lint fails when the list cannot be read" "cannot read" \
  scripts/approved.sh lint "$TMP/no-such-list.yaml"
expect_fail "approved: two entries for one job fail L1" "L1:.*oauth2-proxy" \
  scripts/approved.sh lint "$(list_plus dup-name '  - name: oauth2-proxy
    purpose: a second login proxy
    source: redhat
    repository: registry.access.redhat.com/hi/other-proxy
    dmap:
      "sha256:5555555555555555555555555555555555555555555555555555555555555555": ["v1"]')"
expect_fail "approved: one repository in two entries fails L2" "L2:.*hi/oauth2-proxy" \
  scripts/approved.sh lint "$(list_plus dup-repo '  - name: login-proxy
    purpose: the same proxy again
    source: redhat
    repository: registry.access.redhat.com/hi/oauth2-proxy
    dmap:
      "sha256:5555555555555555555555555555555555555555555555555555555555555555": ["v1"]')"
expect_fail "approved: an unknown source fails L3" "L3:.*source" \
  scripts/approved.sh lint "$(list_with bad-source 's/source: stakater/source: dockerhub/')"
expect_fail "approved: a redhat entry outside Red Hat's registry fails L3" "L3:.*oauth2-proxy" \
  scripts/approved.sh lint "$(list_with rh-elsewhere 's#registry.access.redhat.com/hi/oauth2-proxy#quay.io/oauth2-proxy/oauth2-proxy#')"
# SCO runs on vanilla Kubernetes too, so a Red Hat image must pull without a login.
expect_fail "approved: a redhat entry that needs a Red Hat login fails L3" "L3:.*oauth2-proxy.*login" \
  scripts/approved.sh lint "$(list_with rh-login 's#registry.access.redhat.com/hi/oauth2-proxy#registry.redhat.io/openshift4/ose-oauth-proxy-rhel9#')"
expect_fail "approved: a factory entry outside ghcr.io/stakater/ubi fails L3" "L3:.*pushgateway" \
  scripts/approved.sh lint "$(list_with factory-elsewhere 's#ghcr.io/stakater/ubi/pushgateway#quay.io/prometheus/pushgateway#')"
expect_fail "approved: a factory entry with no images/<name> fails L3" "L3:.*images/nosuch" \
  scripts/approved.sh lint "$(list_plus factory-unknown '  - name: nosuch
    purpose: nothing built here
    source: factory
    repository: ghcr.io/stakater/ubi/nosuch
    dmap:
      "sha256:5555555555555555555555555555555555555555555555555555555555555555": ["v1"]')"
expect_fail "approved: a stakater entry on the factory path fails L3" "L3:.*console" \
  scripts/approved.sh lint "$(list_with stakater-ubi 's#ghcr.io/stakater/console#ghcr.io/stakater/ubi/console#')"
expect_fail "approved: a digest that is not sha256 and 64 hex fails L4" "L4:.*oauth2-proxy" \
  scripts/approved.sh lint "$(list_with short-digest 's/sha256:1111111111111111111111111111111111111111111111111111111111111111/sha256:1111/')"
expect_fail "approved: an entry with no digest fails L4" "L4:.*console" \
  scripts/approved.sh lint "$(list_with no-digest '/sha256:4444/d')"
expect_fail "approved: a latest tag fails L5" "L5:.*pushgateway" \
  scripts/approved.sh lint "$(list_with latest 's/\["v1.11.4-2"\]/["latest"]/')"
expect_fail "approved: a repository with a tag fails L6" "L6:.*console" \
  scripts/approved.sh lint "$(list_with repo-tag 's#ghcr.io/stakater/console$#ghcr.io/stakater/console:v1#')"
expect_fail "approved: an in-use target that is not on the list fails U2" "U2:.*nosuch" \
  scripts/approved.sh lint "$APL" "$(use_plus bad-target '  - reference: quay.io/x/y:1
    usedBy: a chart
    group: factory
    target: nosuch
    decision: use the factory build')"
expect_fail "approved: an in-use group that is not one of six fails U1" "U1:.*quay.io/x/y" \
  scripts/approved.sh lint "$APL" "$(use_plus bad-group '  - reference: quay.io/x/y:1
    usedBy: a chart
    group: maybe
    decision: unsure')"
expect_fail "approved: a factory image in use with no target fails U3" "U3:.*quay.io/x/y" \
  scripts/approved.sh lint "$APL" "$(use_plus no-target '  - reference: quay.io/x/y:1
    usedBy: a chart
    group: factory
    decision: use the factory build')"
expect_fail "approved: an image to remove with nothing tracking it fails U4" "U4:.*quay.io/x/y" \
  scripts/approved.sh lint "$APL" "$(use_plus remove-no-tracking '  - reference: quay.io/x/y:1
    usedBy: a chart
    group: remove
    decision: stop using it')"
expect_fail "approved: a rebuild with nothing tracking it fails U4" "U4:.*quay.io/x/y" \
  scripts/approved.sh lint "$APL" "$(use_plus no-tracking '  - reference: quay.io/x/y:1
    usedBy: a chart
    group: rebuild
    decision: rebuild it')"
expect_fail "approved: an open image with no decision fails U5" "U5:.*quay.io/x/y" \
  scripts/approved.sh lint "$APL" "$(use_plus no-decision '  - reference: quay.io/x/y:1
    usedBy: a chart
    group: open')"

expect_pass "approved: check passes an approved repository at an approved digest" \
  env APPROVED_LIST="$APL" scripts/approved.sh check "ghcr.io/stakater/ubi/pushgateway:v1.11.4-1@$GOOD_DIGEST"
expect_pass "approved: check passes a digest with no tag" \
  env APPROVED_LIST="$APL" scripts/approved.sh check "ghcr.io/stakater/ubi/pushgateway@$GOOD_DIGEST"
expect_fail "approved: check refuses an unapproved digest of an approved repository" "digest not approved.*pushgateway" \
  env APPROVED_LIST="$APL" scripts/approved.sh check "ghcr.io/stakater/ubi/pushgateway@$OTHER_DIGEST"
expect_fail "approved: check refuses a tag without a digest" "not pinned by digest" \
  env APPROVED_LIST="$APL" scripts/approved.sh check "ghcr.io/stakater/ubi/pushgateway:v1.11.4-1"
expect_fail "approved: check refuses latest" "latest" \
  env APPROVED_LIST="$APL" scripts/approved.sh check "ghcr.io/stakater/ubi/pushgateway:latest"
expect_fail "approved: check refuses a reference with no registry" "no registry" \
  env APPROVED_LIST="$APL" scripts/approved.sh check "alpine:3.24"
expect_fail "approved: check refuses a repository not on the list" "not on the approved list" \
  env APPROVED_LIST="$APL" scripts/approved.sh check "docker.io/library/busybox@$GOOD_DIGEST"
expect_fail "approved: check fails if any one of several references fails" "not on the approved list" \
  env APPROVED_LIST="$APL" scripts/approved.sh check "ghcr.io/stakater/ubi/pushgateway@$GOOD_DIGEST" "quay.io/x/y@$GOOD_DIGEST"
# newest: the digest of an entry's newest approved release, for a test that
# deploys "the approved image" of a peer. Each publish adds a digest, so an
# entry approves several; the newest is the one with the highest tag, by
# version and release number (-10 after -9).
expect_pass "approved: newest gives the digest of the highest release" \
  bash -c "[ \"\$(APPROVED_LIST='$APL' scripts/approved.sh newest pushgateway)\" = 'ghcr.io/stakater/ubi/pushgateway@sha256:3333333333333333333333333333333333333333333333333333333333333333' ]"
APN=$(list_plus newest-numeric '  - name: numeric
    purpose: release numbers past nine
    source: factory
    repository: ghcr.io/stakater/ubi/numeric
    dmap:
      "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa": ["v1.2.0-9"]
      "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb": ["v1.2.0-10"]')
expect_pass "approved: newest compares release numbers as numbers (-10 after -9)" \
  bash -c "[ \"\$(APPROVED_LIST='$APN' scripts/approved.sh newest numeric)\" = 'ghcr.io/stakater/ubi/numeric@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb' ]"
APS=$(list_plus newest-snapshot '  - name: snap
    purpose: snapshot names (ADR-002 rev 25)
    source: factory
    repository: ghcr.io/stakater/ubi/snap
    dmap:
      "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa": ["v1.4.0-3"]
      "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb": ["v1.4.0_git20261215.ea27121-1"]
      "sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc": ["v1.4.0_git20261215_2.0abc123-1"]
      "sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd": ["v1.4.0_git20261214.fffffff-4"]')
expect_pass "approved: newest orders snapshot names by base, UTC date and same-day count" \
  bash -c "[ \"\$(APPROVED_LIST='$APS' scripts/approved.sh newest snap)\" = 'ghcr.io/stakater/ubi/snap@sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc' ]"
expect_fail "approved: newest of a name not on the list fails" "not on the approved list" \
  env APPROVED_LIST="$APL" scripts/approved.sh newest no-such-image
report_counts() {
  local out
  out=$(APPROVED_LIST="$APL" scripts/approved.sh report "$APU") || return 1
  grep -q '^approved .*ghcr.io/stakater/console' <<<"$out" &&
    grep -q '^change .*origin-oauth-proxy.*-> oauth2-proxy' <<<"$out" &&
    grep -q '^remove .*vault-k8s.*hardened-images#124' <<<"$out" &&
    grep -q '^rebuild .*stunnerd.*hardened-images#120' <<<"$out" &&
    grep -q '^open .*aws-cli' <<<"$out" &&
    grep -q '1 approved, 2 to change, 1 to rebuild, 1 to remove, 1 open' <<<"$out"
}
expect_pass "approved: report gives each image in use its status, and the counts" report_counts

# Story A.2: a publish adds its digest to the list, through a pull request.
# approved-add.sh edits the file as text, so comments and layout survive.
NEW_DIGEST="sha256:5555555555555555555555555555555555555555555555555555555555555555"
# add_copy <case>: a fresh copy of the good list to add to
add_copy() {
  cp "$APL" "$APD/add-$1.yaml"
  echo "$APD/add-$1.yaml"
}
# A new digest of an existing entry is one added line under its dmap; the
# older digests stay approved.
add_existing() {
  local f out
  f=$(add_copy existing)
  APPROVED_LIST="$f" scripts/approved-add.sh pushgateway "$NEW_DIGEST" v1.11.4-3 >/dev/null || return 1
  out=$(diff "$APL" "$f")
  if [ "$(grep -c '^>' <<<"$out")" != 1 ] || grep -q '^<' <<<"$out"; then
    echo "$out"
    return 1
  fi
  scripts/yaml-to-json.sh "$f" | jq -e --arg d "$NEW_DIGEST" '
    .images[] | select(.name == "pushgateway") | .dmap
    | .[$d] == ["v1.11.4-3"] and has("sha256:2222222222222222222222222222222222222222222222222222222222222222")
      and has("sha256:3333333333333333333333333333333333333333333333333333333333333333")' >/dev/null
}
expect_pass "approved-add: a new digest is added to an existing factory entry, and the old ones stay" add_existing
# A factory image with no entry gets one, its purpose from image.yaml.
add_new() {
  local f summary
  f=$(add_copy new)
  APPROVED_LIST="$f" scripts/approved-add.sh opencost "$NEW_DIGEST" v1.121.5-12 >/dev/null || return 1
  summary=$(scripts/yaml-to-json.sh images/opencost/image.yaml | jq -r .summary)
  scripts/yaml-to-json.sh "$f" | jq -e --arg d "$NEW_DIGEST" --arg p "$summary" '
    [.images[] | select(.name == "opencost")] == [{
      name: "opencost", purpose: $p, source: "factory",
      repository: "ghcr.io/stakater/ubi/opencost", dmap: { ($d): ["v1.121.5-12"] } }]' >/dev/null &&
    scripts/approved.sh lint "$f" >/dev/null
}
expect_pass "approved-add: a factory image with no entry gets one, and the list passes lint" add_new
expect_fail "approved-add: a redhat entry is never touched" "only factory" \
  env APPROVED_LIST="$(add_copy redhat)" scripts/approved-add.sh oauth2-proxy "$NEW_DIGEST" v4.23
expect_fail "approved-add: a stakater entry is never touched" "only factory" \
  env APPROVED_LIST="$(add_copy stakater)" scripts/approved-add.sh console "$NEW_DIGEST" v1.0.1
expect_fail "approved-add: a malformed digest is refused" "sha256" \
  env APPROVED_LIST="$(add_copy bad-digest)" scripts/approved-add.sh pushgateway sha256:5555 v1.11.4-3
expect_fail "approved-add: tag latest is refused" "latest" \
  env APPROVED_LIST="$(add_copy latest)" scripts/approved-add.sh pushgateway "$NEW_DIGEST" latest
expect_fail "approved-add: a name with no images/<name> is refused" "images/nosuch" \
  env APPROVED_LIST="$(add_copy nosuch)" scripts/approved-add.sh nosuch "$NEW_DIGEST" v1
# Twice is the same as once, for an existing entry and for a new one.
add_twice() {
  local f once
  f=$(add_copy twice)
  APPROVED_LIST="$f" scripts/approved-add.sh pushgateway "$NEW_DIGEST" v1.11.4-3 >/dev/null &&
    APPROVED_LIST="$f" scripts/approved-add.sh opencost "$NEW_DIGEST" v1.121.5-12 >/dev/null || return 1
  once=$(cat "$f")
  APPROVED_LIST="$f" scripts/approved-add.sh pushgateway "$NEW_DIGEST" v1.11.4-3 >/dev/null &&
    APPROVED_LIST="$f" scripts/approved-add.sh opencost "$NEW_DIGEST" v1.121.5-12 >/dev/null &&
    [ "$(cat "$f")" = "$once" ]
}
expect_pass "approved-add: a second run changes nothing" add_twice

# ADR-011 revision 3 (story DS.6): the charts the factory publishes are on
# approved/charts.yaml, with rules C1-C4; check and newest answer for them.
APC="$FIX/approved/charts.yaml"
charts_with() { # <case> <sed expression>: the good charts list, changed
  sed "$2" "$APC" >"$APD/charts-$1.yaml"
  echo "$APD/charts-$1.yaml"
}
apc_lint() { APPROVED_CHARTS="$1" scripts/approved.sh lint "$APL" "$APU"; }
expect_pass "approved: lint passes on a good charts list" apc_lint "$APC"
expect_fail "approved: lint fails when the charts list cannot be read" "cannot read" apc_lint "$APD/no-charts.yaml"
expect_fail "approved: a chart entry elsewhere than hardened/charts/<name> fails (C2)" "C2: harbor: a chart entry must be ghcr.io/stakater/hardened/charts/harbor" \
  apc_lint "$(charts_with elsewhere 's#hardened/charts/harbor#ubi/harbor#')"
expect_fail "approved: a chart entry with no charts/<name> here fails (C2)" "C2: nosuch: a chart entry needs charts/nosuch" \
  apc_lint "$(charts_with nosuch 's#harbor#nosuch#g')"
expect_fail "approved: a chart entry that is not source factory fails (C2)" "C2: harbor: a chart entry is source factory" \
  apc_lint "$(charts_with source 's#source: factory#source: stakater#')"
expect_fail "approved: a chart entry with no digest fails (C3)" "C3: harbor: no approved digest" \
  apc_lint "$(charts_with nodigest '/sha256:/d')"
expect_fail "approved: a chart version latest fails (C4)" "C4: harbor: tag latest" \
  apc_lint "$(charts_with latest 's#\["0.2.0"\]#["latest"]#')"
expect_fail "approved: two entries for one chart fail (C1)" "C1: harbor: more than one entry" \
  apc_lint "$(cat "$APC" >"$APD/charts-dup.yaml"; sed -n '/^  - name: harbor/,$p' "$APC" >>"$APD/charts-dup.yaml"; echo "$APD/charts-dup.yaml")"
expect_pass "approved: an empty charts list passes" apc_lint "$(printf 'charts: []\n' >"$APD/charts-empty.yaml"; echo "$APD/charts-empty.yaml")"
expect_pass "approved: check approves a chart at an approved digest" \
  env APPROVED_LIST="$APL" APPROVED_CHARTS="$APC" scripts/approved.sh check "ghcr.io/stakater/hardened/charts/harbor@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
expect_fail "approved: check refuses a chart at a digest not approved" "digest not approved for harbor" \
  env APPROVED_LIST="$APL" APPROVED_CHARTS="$APC" scripts/approved.sh check "ghcr.io/stakater/hardened/charts/harbor@$OTHER_DIGEST"
expect_pass "approved: newest names a chart's newest approved digest" \
  bash -c "[ \"\$(APPROVED_LIST='$APL' APPROVED_CHARTS='$APC' scripts/approved.sh newest harbor)\" = 'ghcr.io/stakater/hardened/charts/harbor@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb' ]"
# approved-add.sh --chart: a published chart's digest, the same way.
add_chart_first() {
  local f="$APD/add-chart-first.yaml"
  printf '# a comment that stays\ncharts: []\n' >"$f"
  APPROVED_CHARTS="$f" scripts/approved-add.sh --chart harbor "$NEW_DIGEST" 0.1.0 >/dev/null || return 1
  grep -q '^# a comment that stays$' "$f" &&
    scripts/yaml-to-json.sh "$f" | jq -e --arg d "$NEW_DIGEST" --arg p "$(scripts/yaml-to-json.sh charts/harbor/chart.yaml | jq -r .summary)" '
      .charts == [{ name: "harbor", purpose: $p, source: "factory",
        repository: "ghcr.io/stakater/hardened/charts/harbor", dmap: { ($d): ["0.1.0"] } }]' >/dev/null &&
    APPROVED_CHARTS="$f" scripts/approved.sh lint >/dev/null
}
expect_pass "approved-add --chart: the first chart turns the empty list into its entry, and the list passes lint" add_chart_first
add_chart_more() {
  local f="$APD/add-chart-more.yaml" once
  cp "$APC" "$f"
  APPROVED_CHARTS="$f" scripts/approved-add.sh --chart harbor "$NEW_DIGEST" 0.3.0 >/dev/null || return 1
  once=$(cat "$f")
  APPROVED_CHARTS="$f" scripts/approved-add.sh --chart harbor "$NEW_DIGEST" 0.3.0 >/dev/null && [ "$(cat "$f")" = "$once" ] &&
    scripts/yaml-to-json.sh "$f" | jq -e --arg d "$NEW_DIGEST" '.charts[0].dmap | length == 3 and .[$d] == ["0.3.0"]' >/dev/null
}
expect_pass "approved-add --chart: a new digest is added beside the old ones, and twice is once" add_chart_more
expect_fail "approved-add --chart: a chart this repository does not write is refused" "no charts/nosuch/chart.yaml" \
  env APPROVED_CHARTS="$APC" scripts/approved-add.sh --chart nosuch "$NEW_DIGEST" 0.1.0

# SA-9930: a publish adds its digests to ONE rolling pull request, on
# auto/approved, never one per run; parallel runs never lose a digest. A bare
# repository plays GitHub's, a stub gh its pull requests (AR_PRS).
AR="$TMP/approved-pr"
mkdir -p "$AR/bin" "$AR/one" "$AR/two" "$AR/none"
cat >"$AR/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$AR_LOG"
case "$1 $2" in
  "pr list") echo "${AR_PRS:-[]}" ;;
  "pr create") echo "https://github.example/pull/9" ;;
esac
STUB
chmod +x "$AR/bin/gh"
D1="sha256:6666666666666666666666666666666666666666666666666666666666666666"
D2="sha256:7777777777777777777777777777777777777777777777777777777777777777"
echo "pushgateway $D1 v1.11.4-3" >"$AR/one/pushgateway"
echo "opencost $D2 v1.121.5-12" >"$AR/two/opencost"
# ar_remote <case>: a bare remote whose main holds the good list
ar_remote() {
  local r="$AR/$1.git" w="$AR/$1.seed"
  git init -q --bare "$r"
  git init -q -b main "$w" && mkdir -p "$w/approved" && cp "$APL" "$w/approved/images.yaml"
  git -C "$w" add . && git -C "$w" -c user.name=t -c user.email=t@example.com commit -q -m seed
  git -C "$w" push -q "$r" main
  echo "$r"
}
# ar_run <remote> <published-dir> [pull requests as JSON]
ar_run() {
  AR_LOG="$AR/log" AR_PRS="${3:-[]}" REMOTE_URL="$1" APPROVED_RETRY_SECONDS=0 PATH="$AR/bin:$PATH" \
    scripts/approved-pr.sh "$2"
}
ar_has() { git --git-dir="$1" show auto/approved:approved/images.yaml | grep -qF "$2"; }
ar_tip() { git --git-dir="$1" rev-parse auto/approved; }

ar_first() {
  local r
  r=$(ar_remote first) && rm -f "$AR/log"
  ar_run "$r" "$AR/one" >/dev/null || return 1
  ar_has "$r" "$D1" && [ "$(git --git-dir="$r" rev-parse auto/approved~1)" = "$(git --git-dir="$r" rev-parse main)" ] &&
    grep -q '^pr create --head auto/approved --base main' "$AR/log" &&
    grep -q '^workflow run verify --ref auto/approved$' "$AR/log"
}
expect_pass "approved-pr: the first publish branches auto/approved from main, opens the pull request and starts verify" ar_first
ar_open() {
  local r tip
  r=$(ar_remote open)
  ar_run "$r" "$AR/one" >/dev/null && tip=$(ar_tip "$r") && rm -f "$AR/log" || return 1
  ar_run "$r" "$AR/two" "[{\"number\":7,\"state\":\"OPEN\",\"headRefOid\":\"$tip\"}]" >/dev/null || return 1
  ar_has "$r" "$D1" && ar_has "$r" "$D2" && [ "$(git --git-dir="$r" rev-parse auto/approved~1)" = "$tip" ] &&
    grep -q '^pr comment 7 ' "$AR/log" && ! grep -q '^pr create' "$AR/log"
}
expect_pass "approved-pr: while its pull request is open, the next publish adds on top and comments, and opens none" ar_open
# Run 48782274469 (2026-12-11): three images merged to main after the branch
# was cut, their digests were then added to it, and the list's lint failed on
# the branch: "a factory entry needs images/<name> in this repository".
ar_main() {
  local r tip
  r=$(ar_remote main)
  ar_run "$r" "$AR/one" >/dev/null && tip=$(ar_tip "$r") || return 1
  mkdir -p "$AR/main.seed/images/newer" && echo x >"$AR/main.seed/images/newer/image.yaml"
  git -C "$AR/main.seed" add . && git -C "$AR/main.seed" -c user.name=t -c user.email=t@example.com commit -q -m newer &&
    git -C "$AR/main.seed" push -q "$r" main || return 1
  ar_run "$r" "$AR/two" "[{\"number\":7,\"state\":\"OPEN\",\"headRefOid\":\"$tip\"}]" >/dev/null || return 1
  ar_has "$r" "$D1" && ar_has "$r" "$D2" && git --git-dir="$r" cat-file -e auto/approved:images/newer/image.yaml &&
    git --git-dir="$r" merge-base --is-ancestor "$tip" auto/approved
}
expect_pass "approved-pr: the rolling branch takes in main, so an image admitted since is there for the list's lint" ar_main
ar_stale() {
  local r tip
  r=$(ar_remote stale)
  ar_run "$r" "$AR/one" >/dev/null && tip=$(ar_tip "$r") && rm -f "$AR/log" || return 1
  ar_run "$r" "$AR/two" "[{\"number\":5,\"state\":\"MERGED\",\"headRefOid\":\"$tip\"}]" >/dev/null || return 1
  ar_has "$r" "$D2" && ! ar_has "$r" "$D1" && grep -q '^pr create' "$AR/log"
}
expect_pass "approved-pr: a branch left by a merged pull request is replaced from main, and a new one opened" ar_stale
ar_race() {
  local r
  r=$(ar_remote race)
  ar_run "$r" "$AR/one" >/dev/null && ar_run "$r" "$AR/two" >/dev/null || return 1
  ar_has "$r" "$D1" && ar_has "$r" "$D2"
}
expect_pass "approved-pr: a branch another run pushed, before its pull request exists, is built on, not replaced" ar_race
ar_again() {
  local r tip out
  r=$(ar_remote again)
  ar_run "$r" "$AR/one" >/dev/null && tip=$(ar_tip "$r") || return 1
  out=$(ar_run "$r" "$AR/one" "[{\"number\":7,\"state\":\"OPEN\",\"headRefOid\":\"$tip\"}]") || return 1
  grep -q "already has every digest" <<<"$out" && [ "$(ar_tip "$r")" = "$tip" ]
}
expect_pass "approved-pr: a digest already on the branch changes nothing" ar_again
# Another run pushes between our fetch and our push: a pre-receive hook
# refuses the first push, as a moved branch would.
ar_refused() {
  local r
  r=$(ar_remote refused)
  printf '#!/bin/sh\n[ -f "%s/refused-once" ] && exit 0\ntouch "%s/refused-once"; exit 1\n' "$AR" "$AR" >"$r/hooks/pre-receive"
  chmod +x "$r/hooks/pre-receive"
  ar_run "$r" "$AR/one" >/dev/null 2>&1 && ar_has "$r" "$D1" && [ -f "$AR/refused-once" ]
}
expect_pass "approved-pr: a refused push is fetched and retried, and no digest is lost" ar_refused
# ADR-011 revision 3: a chart publish ("<name> <digest> <version> chart")
# goes into approved/charts.yaml on the same rolling branch.
mkdir -p "$AR/chart"
echo "harbor $D1 0.1.0 chart" >"$AR/chart/chart-harbor"
ar_chart() {
  local r w
  r=$(ar_remote chart) && w="$AR/chart.seed"
  printf 'charts: []\n' >"$w/approved/charts.yaml"
  git -C "$w" add . && git -C "$w" -c user.name=t -c user.email=t@example.com commit -q -m charts && git -C "$w" push -q "$r" main || return 1
  ar_run "$r" "$AR/chart" >/dev/null || return 1
  git --git-dir="$r" show auto/approved:approved/charts.yaml | grep -qF "\"$D1\": [\"0.1.0\"]" &&
    ! ar_has "$r" "$D1"
}
expect_pass "approved-pr: a published chart's digest goes into approved/charts.yaml on the rolling branch" ar_chart
expect_pass "approved-pr: a run that published nothing does nothing" \
  bash -c "AR_LOG='$AR/none.log' PATH='$AR/bin:$PATH' REMOTE_URL='$AR/nowhere.git' scripts/approved-pr.sh '$AR/none' | grep -q 'nothing was published' && [ ! -f '$AR/none.log' ]"

# ------------------------------------------------------ netbird-network.sh
# The NetBird network the signal and relay servers' functional tests run in
# (SA-11079). Its argument checks come before any cluster call.
expect_fail "netbird-network: a peer cut off from anything but signal or relay is refused" "signal or relay, not 'management'" \
  env TEST_NAMESPACE=x scripts/netbird-network.sh peer p1 cut-off-from management
expect_fail "netbird-network: an unknown peer option is refused" "unknown peer option 'direct'" \
  env TEST_NAMESPACE=x scripts/netbird-network.sh peer p1 direct
expect_fail "netbird-network: no subcommand prints its usage" "usage: netbird-network.sh up" \
  env TEST_NAMESPACE=x scripts/netbird-network.sh
# Both servers' tests have a control, and the relay's forces its peers
# through the relay (NB_FORCE_RELAY), so a direct connection cannot pass for one.
netbird_tests_have_controls() {
  # shellcheck disable=SC2016 # the test file's own text, not expanded here
  grep -q '^@test "control: ' images/netbird-signal/functional/test.bats &&
    grep -q '^@test "control: ' images/netbird-relay/functional/test.bats &&
    grep -q 'peer "$A" relay' images/netbird-relay/functional/test.bats &&
    grep -q 'NB_FORCE_RELAY' scripts/netbird-network.sh
}
expect_pass "netbird: the signal and relay servers' functional tests each have a control, and the relay's peers are forced through it (SA-11079)" netbird_tests_have_controls

# ------------------------------------------------------ functional-lib.sh
# client_pod waits until a client of the same name from an earlier run is gone
# before making its own: applying over a terminating pod changes nothing, and
# exec into it fails (pushgateway's second run on OpenShift, 2026-12-04).
FL="$TMP/functional-lib"
mkdir -p "$FL/bin"
cat >"$FL/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$FL_LOG"
[ "$1 $2 $3" != "-n ns apply" ] || cat >/dev/null
STUB
chmod +x "$FL/bin/kubectl"
client_waits_for_old() {
  : >"$FL/log"
  PATH="$FL/bin:$PATH" FL_LOG="$FL/log" UBI_MINIMAL_IMAGE=ubi bash -c '. scripts/functional-lib.sh && client_pod ns c ""' || return 1
  [ "$(sed -n 1p "$FL/log")" = "-n ns delete pod c --ignore-not-found --wait=true --timeout=90s" ] &&
    sed -n 2p "$FL/log" | grep -q '^-n ns apply -f -'
}
expect_pass "functional-lib: client_pod waits until an earlier client of the same name is gone, then makes its own" client_waits_for_old

# unserved decides which CRDs a smoke deploy may install: only what the API
# server does not serve yet (OpenShift owns its Gateway API CRDs and refuses
# changes, run 47387933236). FL_DISCOVERY is what "kubectl get --raw" answers.
cat >"$FL/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
case "$FL_DISCOVERY" in
  notfound) echo "Error from server (NotFound): the server could not find the requested resource" >&2; exit 1 ;;
  down) echo "The connection to the server was refused" >&2; exit 1 ;;
  *) printf '{"resources":[{"name":"gateways"},{"name":"gateways/status"},{"name":"httproutes"}]}\n' ;;
esac
STUB
unserved_is() { # <discovery> <expected, space-separated> <resource...>
  local d=$1 want=$2 got
  shift 2
  got=$(PATH="$FL/bin:$PATH" FL_DISCOVERY=$d bash -c '. scripts/functional-lib.sh && unserved gateway.networking.k8s.io/v1 "$@"' _ "$@") || return 1
  got=${got//$'\n'/ }
  [ "$got" = "$want" ] || { echo "got '$got', want '$want'"; return 1; }
}
expect_pass "functional-lib: unserved names only the resources the group/version does not serve" \
  unserved_is ok "backendtlspolicies grpcroutes" gateways backendtlspolicies httproutes grpcroutes
expect_pass "functional-lib: unserved names nothing when every resource is served" unserved_is ok "" gateways httproutes
expect_pass "functional-lib: unserved names every resource when the group/version is not served at all" \
  unserved_is notfound "gateways httproutes" gateways httproutes
expect_fail "functional-lib: unserved fails when discovery cannot be read, rather than calling everything unserved" "" \
  unserved_is down "" gateways

# bounded stops a command that hangs, so one silent kubectl exec cannot eat a
# test's whole wait (plugin-barman-cloud on OpenShift, run 50587894848: one
# exec sat ten minutes and returned nothing). Inside $(...) as the tests use
# it: nothing left behind may hold the output open.
bounded_stops_a_hang() {
  local start out rc=0
  start=$(date +%s)
  out=$(bash -c '. scripts/functional-lib.sh && bounded 1 sleep 30' 2>&1) || rc=$?
  [ "$rc" -eq 143 ] || { echo "status $rc, want 143"; return 1; }
  [ $(($(date +%s) - start)) -lt 10 ] || { echo "took $(($(date +%s) - start))s for a 1s bound"; return 1; }
  grep -q 'bounded: stopped after 1s: sleep 30' <<<"$out" || { echo "no message: $out"; return 1; }
}
expect_pass "functional-lib: bounded stops a command still running after its time, says so, and exits 143" bounded_stops_a_hang
bounded_passes_through() {
  local out rc=0
  out=$(bash -c '. scripts/functional-lib.sh && bounded 30 sh -c "echo out; exit 3"') || rc=$?
  [ "$out/$rc" = "out/3" ] || { echo "got '$out', status $rc; want 'out', status 3"; return 1; }
}
expect_pass "functional-lib: bounded passes a quick command's output and status through" bounded_passes_through

# ------------------------------------------------------------ verify hook
hook() { printf '%s' "$1" | VERIFY_CMD="echo VERIFY-RAN" scripts/verify-hook.sh 2>&1; }
# Capture first, then match the command's own output line. Piping straight into
# `grep -q` let grep exit on the hook's announcement line and kill the hook
# with SIGPIPE, which failed the pipeline at random.
hook_runs() {
  local out
  out=$(hook "{\"tool_input\":{\"file_path\":\"$ROOT/$1\"}}") || return 1
  grep -qx 'VERIFY-RAN' <<<"$out"
}
hook_skips() { ! hook_runs "$1"; }

for f in images/opencost/Containerfile images/opencost/image.yaml scripts/new-image.sh images/lego/test-pins.env docs/licences/images/openbao.yaml \
  renovate.json Makefile verify.mk .github/workflows/verify.yaml tests/run.sh .hadolint.yaml \
  approved/images.yaml approved/in-use/sco.yaml; do
  expect_pass "hook: runs verify after editing $f" hook_runs "$f"
done
for f in docs/roadmap.md README.md CLAUDE.md; do
  expect_pass "hook: does nothing after editing $f" hook_skips "$f"
done
expect_fail "hook: a failing verify fails the hook" "" \
  bash -c "printf '%s' '{\"file_path\":\"$ROOT/Makefile\"}' | VERIFY_CMD=false scripts/verify-hook.sh"

# ------------------------------------------------------- check-scripts.sh
# Every script says where it failed (story Q.1, gate 3): two new scripts
# ended silently on 2026-12-18. set -Eeuo pipefail and an ERR trap, or
# errexit off on purpose with the reason; libraries and exec wrappers exempt.
CS="$TMP/check-scripts"
mkdir -p "$CS"
# shellcheck disable=SC2016 # the trap line, literally: it expands when the script runs
TRAP_LINE='trap '"'"'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2'"'"' ERR'
cs_script() { # <file> <body after the shebang>
  printf '#!/usr/bin/env bash\n%s\n' "$2" >"$CS/$1"
  chmod +x "$CS/$1"
}
cs_script good.sh "set -Eeuo pipefail
$TRAP_LINE
cat /no/such/file
echo unreachable"
cs_script no-trap.sh "set -Eeuo pipefail
echo hi"
cs_script no-big-e.sh "set -euo pipefail
$TRAP_LINE
echo hi"
cs_script errexit-off.sh "set -uo pipefail
# errexit off: best-effort cleanup, every step runs
kubectl delete x || true"
cs_script errexit-off-silent.sh "set -uo pipefail
kubectl delete x"
cs_script wrapper.sh "# shared: see that script
exec \"\$(dirname \"\$0\")/../other/deploy.sh\" \"\$@\""
cs_script my-lib.sh "helper() { :; }"
expect_pass "check-scripts: set -Eeuo pipefail with an ERR trap passes" scripts/check-scripts.sh "$CS/good.sh"
expect_fail "check-scripts: a script without an ERR trap fails, by name" "no-trap.sh: no ERR trap" scripts/check-scripts.sh "$CS/no-trap.sh"
expect_fail "check-scripts: set -euo pipefail without -E fails (functions would not inherit the trap)" "no-big-e.sh: its first set line must be 'set -Eeuo pipefail'" scripts/check-scripts.sh "$CS/no-big-e.sh"
expect_pass "check-scripts: errexit off on purpose, with the reason, passes" scripts/check-scripts.sh "$CS/errexit-off.sh"
expect_fail "check-scripts: errexit off without a reason fails" "errexit-off-silent.sh: runs without errexit" scripts/check-scripts.sh "$CS/errexit-off-silent.sh"
expect_pass "check-scripts: a one-line exec wrapper is exempt" scripts/check-scripts.sh "$CS/wrapper.sh"
expect_pass "check-scripts: a sourced library (*-lib.sh) is exempt" scripts/check-scripts.sh "$CS/my-lib.sh"
expect_fail "check-scripts: the trap names the script, the line, the command and its exit status" "good.sh: failed at line 4: cat /no/such/file \(exit 1\)" "$CS/good.sh"
expect_pass "check-scripts: every script of this repository says where it fails" scripts/check-scripts.sh

# ------------------------------------------------- agent permission rules
# An agent asks a human before an action that is hard to undo or speaks for
# Stakater elsewhere (story Q.1, gate 7): merging, deleting a branch or an API
# object, starting the publish, tools or cluster-hygiene workflows, and
# commenting or opening a pull request in another repository (-R / --repo).
agent_ask() { # <rule>: .claude/settings.json asks before it
  jq -e --arg r "$1" '.permissions.ask | index($r)' .claude/settings.json >/dev/null ||
    { echo "no ask rule $1 in .claude/settings.json"; return 1; }
}
for rule in 'Bash(gh pr merge:*)' 'Bash(git push --delete *)' 'Bash(git push * --delete *)' \
  'Bash(gh api -X DELETE *)' 'Bash(gh api * --method DELETE *)' \
  'Bash(gh workflow run publish*)' 'Bash(gh workflow run tools*)' 'Bash(gh workflow run cluster-hygiene*)' \
  'Bash(gh issue comment * -R *)' 'Bash(gh issue comment * --repo *)' 'Bash(gh pr create * -R *)' 'Bash(gh pr create * --repo *)' \
  'Bash(gh pr edit *no-regression-test*)'; do
  expect_pass "agent permissions: asks a human before $rule" agent_ask "$rule"
done
expect_pass "agent permissions: no rule asks before every git push" bash -c "! jq -e '.permissions.ask | map(select(test(\"^Bash\\\\(git push( \\\\*)?:\\\\*\\\\)$\"))) | length > 0' .claude/settings.json >/dev/null"
expect_pass "agent permissions: the verify hook is still there" jq -e '.hooks.PostToolUse[0].hooks[0].command | test("verify-hook.sh")' .claude/settings.json

# ------------------------------------------------- check-regression-test.sh
# A fix comes with a test that fails without it (story Q.1, gate 2). Each case
# is a small git repository: a base commit, then the pull request's commits.
RG="$TMP/regression"
rg_repo() { # <name> <branch> <commit subject> <file:content>...: base, then one commit
  local d="$RG/$1" branch=$2 subject=$3 x
  shift 3
  rm -rf "$d" && mkdir -p "$d" && git -C "$d" init -q -b main
  mkdir -p "$d/tests" "$d/scripts"
  printf '#!/usr/bin/env bash\necho "1 passed, 0 failed"\n' >"$d/tests/run.sh"
  printf 'echo add\n' >"$d/scripts/add.sh"
  chmod +x "$d/tests/run.sh"
  git -C "$d" add -A && git -C "$d" -c user.name=t -c user.email=t@t commit -qm base
  git -C "$d" switch -q -c "$branch"
  for x in "$@"; do
    mkdir -p "$d/$(dirname "${x%%:*}")"
    printf '%s\n' "${x#*:}" >"$d/${x%%:*}"
  done
  chmod +x "$d/tests/run.sh"
  git -C "$d" add -A && git -C "$d" -c user.name=t -c user.email=t@t commit -qm "$subject"
  echo "$d"
}
rg() { # <repo> [env...]: the check on main..HEAD of that repository
  local d=$1
  shift
  (cd "$d" && env BRANCH="$(git rev-parse --abbrev-ref HEAD)" "$@" "$ROOT/scripts/check-regression-test.sh" main HEAD)
}
d=$(rg_repo feature feat/x "Add a thing" "scripts/add.sh:echo more")
expect_pass "regression test: a change that is not a fix is not asked for one" rg "$d"
d=$(rg_repo fix-no-test fix/x "Fix the add script" "scripts/add.sh:echo fixed")
expect_fail "regression test: a fix with no test fails" "a fix with no regression test" rg "$d"
d=$(rg_repo fix-word feat/y "scripts: fixes the off-by-one in add" "scripts/add.sh:echo fixed")
expect_fail "regression test: 'fixes' in a commit subject makes it a fix" "a fix with no regression test" rg "$d"
d=$(rg_repo prefix feat/z "Add a prefix option" "scripts/add.sh:echo prefix")
expect_pass "regression test: 'prefix' is not 'fix'" rg "$d"
d=$(rg_repo fix-docs fix/typo "Fix a typo in the README" "README.md:fixed" "docs/a.md:fixed")
expect_pass "regression test: a fix to the docs only is not asked for a test" rg "$d"
d=$(rg_repo fix-label fix/x "Fix the add script" "scripts/add.sh:echo fixed")
expect_pass "regression test: a fix with the label no-regression-test passes, and says so" rg "$d" LABELS="bug,no-regression-test"
d=$(rg_repo fix-functional fix/x "Fix the image" "images/a/Containerfile:FROM x" "images/a/functional/test.sh:echo test")
expect_pass "regression test: a fix with a functional test passes" rg "$d"
# 2026-12-21, PR #594: a stack's test may be test.bats (stacks/cnpg-*), and
# gate 2 read only test.sh, so a fix that changed it was called untested.
d=$(rg_repo fix-stack-bats fix/x "Fix the stack's restore wait" "stacks/s/test.bats:@test x { true; }")
expect_pass "regression test: a fix with a stack's test.bats passes" rg "$d"
d=$(rg_repo fix-stack-sh fix/x "Fix the stack" "stacks/s/test.sh:echo test")
expect_pass "regression test: a fix with a stack's test.sh passes" rg "$d"
d=$(rg_repo fix-test-red fix/x "Fix the add script" "scripts/add.sh:echo fixed" \
  'tests/run.sh:#!/usr/bin/env bash
grep -q fixed scripts/add.sh && echo "1 passed, 0 failed" || { echo "FAIL - add is fixed"; exit 1; }')
expect_pass "regression test: a fix whose new test fails on the base passes" rg "$d" RUN_ON_BASE=1
# 2026-12-25, PR #873: hundreds of failures on the base broke the pipe of
# the list it prints (grep | head, with pipefail), and the check failed.
# shellcheck disable=SC2016 # the content of a file: expanded when that file runs
d=$(rg_repo fix-test-many-red fix/x "Fix the add script" "scripts/add.sh:echo fixed" \
  'tests/run.sh:#!/usr/bin/env bash
grep -q fixed scripts/add.sh && echo "1 passed, 0 failed" || { for i in $(seq 1 20000); do echo "FAIL - case $i"; done; exit 1; }')
expect_pass "regression test: a fix whose new tests fail on the base by the thousand passes, listing ten" rg "$d" RUN_ON_BASE=1
d=$(rg_repo fix-test-green fix/x "Fix the add script" "scripts/add.sh:echo fixed" \
  'tests/run.sh:#!/usr/bin/env bash
echo "2 passed, 0 failed"')
expect_fail "regression test: a fix whose tests pass on the base too fails (they do not test the fix)" "pass on the base" rg "$d" RUN_ON_BASE=1
# SA-10864 (PR #891): with many cases failing on the base, the gate's
# "first ten failures" pipe broke (SIGPIPE under pipefail) and the gate failed
# where it should pass.
# shellcheck disable=SC2016 # the stub tests/run.sh's own $(...) and $i
d=$(rg_repo fix-test-red-many fix/x "Fix the add script" "scripts/add.sh:echo fixed" \
  'tests/run.sh:#!/usr/bin/env bash
grep -q fixed scripts/add.sh && echo "1 passed, 0 failed" && exit 0
for i in $(seq 1 5000); do echo "FAIL - case $i fails without the fix, with a long enough line"; done; exit 1')
expect_pass "regression test: a fix whose new tests fail on the base by the thousand passes, and names the first ten (SA-10864)" \
  bash -c "$(declare -f rg); RG='$RG'; ROOT='$ROOT'; out=\$(rg '$d' RUN_ON_BASE=1) && [ \"\$(grep -c 'without the fix: FAIL - ' <<<\"\$out\")\" = 10 ]"
# PR #917, 2026-12-27: the base's tests left files the runner's user cannot
# remove (containers' root-owned .ctx/<image>/hermeto-output). The gate gave
# its verdict, then its EXIT trap's rm -rf failed and, under errexit, made the
# job exit 1 on every rerun. Here a directory made unreadable (chmod 0, which
# binds a non-root user) stands in for the root-owned files.
# shellcheck disable=SC2016 # the stub tests/run.sh's own text
rg_locked_run='#!/usr/bin/env bash
mkdir -p .ctx/opencost/hermeto-output && : >.ctx/opencost/hermeto-output/f && chmod 0 .ctx/opencost'
rg_locked() { # <repo> [env...]: rg with the worktree in a TMPDIR of its own, its permissions restored after
  local rc=0 t="$RG/locked-tmp"
  mkdir -p "$t"
  rg "$@" TMPDIR="$t" || rc=$?
  chmod -R u+rwx "$t"
  return "$rc"
}
d=$(rg_repo fix-test-red-locked fix/x "Fix the add script" "scripts/add.sh:echo fixed" \
  "tests/run.sh:$rg_locked_run
"'grep -q fixed scripts/add.sh && echo "1 passed, 0 failed" || { echo "FAIL - add is fixed"; exit 1; }')
expect_pass "regression test: files the base's tests leave that cannot be removed do not fail a passing gate, and are named (PR #917)" \
  bash -c "$(declare -f rg rg_locked); RG='$RG'; ROOT='$ROOT'; out=\$(rg_locked '$d' RUN_ON_BASE=1 2>&1) || { echo \"exit \$?: \$out\"; exit 1; }
    grep -q 'as a regression test must' <<<\"\$out\" && grep -q 'warning: could not remove .*regression-base\..*opencost' <<<\"\$out\" || { echo \"\$out\"; exit 1; }"
d=$(rg_repo fix-test-green-locked fix/x "Fix the add script" "scripts/add.sh:echo fixed" \
  "tests/run.sh:$rg_locked_run
"'echo "2 passed, 0 failed"')
expect_fail "regression test: files that cannot be removed do not change a failing gate's verdict either (PR #917)" "pass on the base" \
  rg_locked "$d" RUN_ON_BASE=1
# 2027-01-01, PR #1055: a chart's own tests (charts/<name>/tests/, ADR-012
# rev 6) were not counted, so a chart fix with helm-unittest cases that fail
# without it was called untested. A stand-in check-chart.sh (CHECK_CHART) in
# the base's worktree: it fails when the head's test asks for the fix and the
# chart does not have it.
RG_CC="$RG/check-chart"
# shellcheck disable=SC2016 # the stand-in's own text
printf '#!/usr/bin/env bash\nif grep -q wants-fix "$1/tests/unit/t.yaml" && ! grep -q fixed "$1/chart/x.yaml"; then echo "FAIL - $1: unit test"; exit 1; fi\necho "ok   - $1"\n' >"$RG_CC"
chmod +x "$RG_CC"
d=$(rg_repo fix-chart-test fix/x "Fix the chart" "charts/c/chart/x.yaml:fixed" "charts/c/tests/unit/t.yaml:wants-fix")
expect_pass "regression test: a fix with a chart's own tests (charts/<name>/tests/) passes" rg "$d"
expect_pass "regression test: a fix whose chart tests fail on the base's chart passes" rg "$d" RUN_ON_BASE=1 CHECK_CHART="$RG_CC"
d=$(rg_repo fix-chart-test-green fix/x "Fix the chart" "charts/c/chart/x.yaml:fixed" "charts/c/tests/unit/t.yaml:any")
expect_fail "regression test: a fix whose chart tests pass on the base's chart too fails" "pass on the base" rg "$d" RUN_ON_BASE=1 CHECK_CHART="$RG_CC"
d=$(rg_repo fix-chart-no-test fix/x "Fix the chart" "charts/c/chart/x.yaml:fixed" "charts/c/chart.yaml:ledger")
expect_fail "regression test: a chart fix that changes only the chart, not its tests, fails" "a fix with no regression test" rg "$d"
d=$(rg_repo fix-cve feat/bump "Fix CVE-2026-12345 in golang.org/x/net" "scripts/add.sh:echo bumped")
expect_pass "regression test: a vulnerability fix that names its CVE is left to the CVE gate" rg "$d"
d=$(rg_repo fix-auto auto/fix-opencost "bump x/net" "scripts/add.sh:echo bumped")
expect_pass "regression test: the re-scan's auto/fix-* pull request is left to the CVE gate" rg "$d"
expect_fail "regression test: a commit range it cannot read fails" "cannot read" \
  bash -c "cd '$d' && BRANCH=fix/x '$ROOT/scripts/check-regression-test.sh' no-such-base HEAD"

# ------------------------------------------------------- advisory-review.sh
# An independent reviewer comments on every pull request (story Q.1, gate 8).
# It sees the diff and the repository's rules, never the author's reasoning,
# and it never fails a run. A canned reply stands in for the model.
AR="$TMP/advisory"
ar_repo() { # <name>: a repository with a rules file and one change
  local d="$AR/$1"
  rm -rf "$d" && mkdir -p "$d/scripts" && git -C "$d" init -q -b main
  printf '# Rules\nNever weaken a check.\n' >"$d/CLAUDE.md"
  printf 'echo old\n' >"$d/scripts/a.sh"
  git -C "$d" add -A && git -C "$d" -c user.name=t -c user.email=t@t commit -qm base
  printf 'echo new\n' >"$d/scripts/a.sh"
  git -C "$d" add -A && git -C "$d" -c user.name=t -c user.email=t@t commit -qm "SECRET-REASONING: why I did it"
  echo "$d"
}
ar() { # <repo> [env...]: the review in dry-run, printing the prompt and the comment
  local d=$1
  shift
  (cd "$d" && env AI_REVIEW_DRY_RUN=1 "$@" "$ROOT/scripts/advisory-review.sh" HEAD~1 HEAD)
}
printf '{"choices":[{"message":{"content":"- scripts/a.sh:1 prints new (nit)"}}]}\n' >"$AR.reply.json"
d=$(ar_repo ok)
expect_pass "advisory review: the comment carries the model's findings, marked advisory" \
  bash -c "$(declare -f ar); ROOT='$ROOT'; ar '$d' AI_REVIEW_API_KEY=k AI_REVIEW_MODEL=m AI_REVIEW_RESPONSE='$AR.reply.json' | grep -q 'scripts/a.sh:1 prints new'"
expect_pass "advisory review: the prompt holds the diff and the repository's rules" \
  bash -c "$(declare -f ar); ROOT='$ROOT'; ar '$d' AI_REVIEW_API_KEY=k AI_REVIEW_MODEL=m AI_REVIEW_RESPONSE='$AR.reply.json' AI_REVIEW_SHOW_PROMPT=1 | grep -q 'Never weaken a check' && ar '$d' AI_REVIEW_API_KEY=k AI_REVIEW_MODEL=m AI_REVIEW_RESPONSE='$AR.reply.json' AI_REVIEW_SHOW_PROMPT=1 | grep -q '+echo new'"
expect_pass "advisory review: the prompt never holds the author's commit messages" \
  bash -c "$(declare -f ar); ROOT='$ROOT'; ! ar '$d' AI_REVIEW_API_KEY=k AI_REVIEW_MODEL=m AI_REVIEW_RESPONSE='$AR.reply.json' AI_REVIEW_SHOW_PROMPT=1 | grep -q SECRET-REASONING"
expect_pass "advisory review: with no API key it says it is not configured, and does not fail" \
  bash -c "$(declare -f ar); ROOT='$ROOT'; ar '$d' AI_REVIEW_API_KEY= AI_REVIEW_MODEL=m | grep -q 'not configured'"
expect_pass "advisory review: with no model chosen it says it is not configured, and does not fail" \
  bash -c "$(declare -f ar); ROOT='$ROOT'; ar '$d' AI_REVIEW_API_KEY=k AI_REVIEW_MODEL= | grep -q 'not configured'"
printf '{"error":{"message":"rate limited"}}\n' >"$AR.error.json"
expect_pass "advisory review: a provider error is reported, and does not fail the run" \
  bash -c "$(declare -f ar); ROOT='$ROOT'; ar '$d' AI_REVIEW_API_KEY=k AI_REVIEW_MODEL=m AI_REVIEW_RESPONSE='$AR.error.json' 2>&1 | grep -q 'rate limited'"
expect_pass "advisory review: the key is never printed" \
  bash -c "$(declare -f ar); ROOT='$ROOT'; ! ar '$d' AI_REVIEW_API_KEY=sk-very-secret AI_REVIEW_MODEL=m AI_REVIEW_RESPONSE='$AR.reply.json' AI_REVIEW_SHOW_PROMPT=1 2>&1 | grep -q sk-very-secret"
expect_pass "advisory review: the workflow runs only for this repository's own pull requests, and may only comment" \
  bash -c "grep -q 'github.event.pull_request.head.repo.full_name == github.repository' .github/workflows/advisory-review.yaml && grep -q 'pull-requests: write' .github/workflows/advisory-review.yaml && ! grep -qE 'pull_request_target|contents: write' .github/workflows/advisory-review.yaml"
# ---------------------------------------------------------- check-sweep.sh
# A changed check runs, old and new, over every image; a finding the old one
# had and the new one lost fails, unless the pull request says it is intended
# (story Q.1, gate 1). Each case is a small git repository whose
# scripts/check-image.sh is a stub that prints one line per word in the
# image's findings file.
SW="$TMP/sweep"
sw_repo() { # <name> <base stub body> <head stub body>: base commit, then head
  local d="$SW/$1"
  rm -rf "$d" && mkdir -p "$d/scripts" "$d/images/a" "$d/images/b" && git -C "$d" init -q -b main
  cp scripts/check-sweep.sh scripts/lib.sh "$d/scripts/"
  cp tools.env "$d/tools.env"
  printf 'one two\n' >"$d/images/a/findings"
  printf 'three\n' >"$d/images/b/findings"
  printf '#!/usr/bin/env bash\n%s\n' "$2" >"$d/scripts/check-image.sh"
  chmod +x "$d/scripts/check-image.sh"
  git -C "$d" add -A && git -C "$d" -c user.name=t -c user.email=t@t commit -qm base
  printf '#!/usr/bin/env bash\n%s\n' "$3" >"$d/scripts/check-image.sh"
  git -C "$d" add -A && git -C "$d" -c user.name=t -c user.email=t@t commit -q --allow-empty -m head
  echo "$d"
}
sw() { # <repo> [env...]: the sweep of check-image.sh over the repository's images, with no pause between attempts
  local d=$1
  shift
  (cd "$d" && env SWEEP_CHECKS=check-image.sh SWEEP_BACKOFF=0 "$@" scripts/check-sweep.sh HEAD~1)
}
# shellcheck disable=SC2016 # stub bodies: they expand in the stub
ALL='for w in $(cat "$1/findings"); do echo "FAIL - $w"; done; exit 1'
# shellcheck disable=SC2016 # a stub body
NO_TWO='for w in $(cat "$1/findings"); do [ "$w" = two ] || echo "FAIL - $w"; done; exit 1'
# shellcheck disable=SC2016 # a stub body
MORE='for w in $(cat "$1/findings") four; do echo "FAIL - $w"; done; exit 1'
d=$(sw_repo same "$ALL" "$ALL")
expect_pass "check sweep: the same findings, old and new, pass" sw "$d"
d=$(sw_repo lost "$ALL" "$NO_TWO")
expect_fail "check sweep: a finding the new check lost fails, with the image and the finding" "images/a.*lost.*FAIL - two" sw "$d"
expect_pass "check sweep: a lost finding the pull request lists as intended passes" sw "$d" INTENDED="Some text
intended: FAIL - two"
d=$(sw_repo more "$ALL" "$MORE")
expect_pass "check sweep: a new finding passes, and is listed for the reviewer" \
  bash -c "cd '$d' && SWEEP_CHECKS=check-image.sh scripts/check-sweep.sh HEAD~1 | grep -q 'new.*FAIL - four'"
# shellcheck disable=SC2016 # a stub body
d=$(sw_repo broken "$ALL" 'echo "could not read $1/image.yaml" >&2; exit 1')
expect_fail "check sweep: an image the new check could not read fails, never passes" "could not run.*images/a" sw "$d"
d=$(sw_repo crash "$ALL" 'exit 3')
expect_fail "check sweep: a check that exits with neither 0 nor 1 could not run, and fails" "could not run" sw "$d"
# SA-10622: a registry that is busy for a moment (TOOMANYREQUESTS, a timeout)
# is read again, with a pause, before the image counts as "could not run"; a
# read that still fails fails the sweep, and says when the image is not one
# this pull request changes.
# shellcheck disable=SC2016 # a stub body
FLAKY='n=$(cat "$1/tries" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" >"$1/tries"; [ "$n" -gt 2 ] || { echo "FAIL - parity: could not read upstream'"'"'s image: TOOMANYREQUESTS"; exit 1; }; for w in $(cat "$1/findings"); do echo "FAIL - $w"; done; exit 1'
d=$(sw_repo flaky "$ALL" "$FLAKY")
expect_pass "check sweep: a registry read that fails twice, then succeeds, passes (SA-10622)" sw "$d"
# shellcheck disable=SC2016 # a stub body
DOWN='n=$(cat "$1/tries" 2>/dev/null || echo 0); echo $((n + 1)) >"$1/tries"; echo "FAIL - parity: could not read upstream'"'"'s image: TOOMANYREQUESTS"; exit 1'
d=$(sw_repo down "$ALL" "$DOWN")
expect_fail "check sweep: a registry read that always fails still fails the sweep, after every attempt (SA-10622)" \
  "check-image.sh on images/a, after 4 attempts" sw "$d"
expect_pass "check sweep: a read that always fails is tried 4 times, no more (SA-10622)" bash -c "[ \"\$(cat '$d/images/a/tries')\" = 4 ]"
rm -f "$d/images/a/tries" "$d/images/b/tries"
expect_fail "check sweep: an image that could not run and that the pull request does not change is named as such (SA-10622)" \
  "images/a.*not changed by this pull request" sw "$d"
printf 'changed\n' >"$d/images/a/note" && git -C "$d" add -A && git -C "$d" -c user.name=t -c user.email=t@t commit -q --amend --no-edit
expect_fail "check sweep: an image that could not run and that the pull request changes is named as changed (SA-10622)" \
  "images/a, after 4 attempts \\(changed by this pull request\\)" sw "$d"
expect_pass "check sweep: a changed image that could not run is not called unchanged (SA-10622)" \
  bash -c "! (cd '$d' && SWEEP_CHECKS=check-image.sh SWEEP_BACKOFF=0 scripts/check-sweep.sh HEAD~1 2>&1) | grep -q 'images/a.*not changed'"
# SA-10509 (#565): a side that pulls a tool image prints the engine's
# progress; that is not a finding, and the other side, cached, prints none.
# shellcheck disable=SC2016 # a stub body
PULLS='echo "Unable to find image '"'"'mikefarah/yq:4@sha256:abc'"'"' locally"; echo "014ed6f36aa5: Pulling fs layer"; echo "014ed6f36aa5: Pull complete"; echo "Digest: sha256:abc"; echo "Status: Downloaded newer image for mikefarah/yq@sha256:abc"; for w in $(cat "$1/findings"); do echo "FAIL - $w"; done; exit 1'
d=$(sw_repo pull-noise "$PULLS" "$ALL")
expect_pass "check sweep: a container engine's pull progress is not a finding (SA-10509)" sw "$d"
# SA-10508 (#564): an image new in the pull request has nothing published:
# the published-release checks skip it, and say so; they do not fail.
d=$(sw_repo new-image "$ALL" "$ALL")
mkdir -p "$d/images/c" && printf 'five\n' >"$d/images/c/findings" && git -C "$d" add -A &&
  git -C "$d" -c user.name=t -c user.email=t@t commit -qm "add c"
expect_pass "check sweep: an image new in the pull request is skipped by the published-release checks (SA-10508)" \
  bash -c "cd '$d' && SWEEP_CHECKS='check-labels.sh' scripts/check-sweep.sh HEAD~2 images/c | grep -q 'images/c: skipped, new in this pull request'"
d=$(sw_repo unchanged "$ALL" "$ALL")
expect_pass "check sweep: no check changed, nothing to sweep" \
  bash -c "cd '$d' && scripts/check-sweep.sh HEAD | grep -q 'no check changed'"
# SA-10763: one push started the sweep twice on the same commit, once for
# 'synchronize' and once for 'edited' (the body edited just after the push),
# and the concurrency group cancelled one: a CANCELLED check on the pull
# request. One event per push: no 'edited'. The body is read when the job
# runs, not from the event, so a re-run after adding 'intended:' sees it.
# shellcheck disable=SC2016 # the workflow's own text, not expanded here
sweep_triggers() { # <workflow>: started by pull_request without 'edited', and reads the body when it runs
  local f=$1 types
  types=$(sed -n '/^on:/,/^[a-z]/p' "$f" | grep -E '^ +types:') || return 1
  ! grep -q edited <<<"$types" && grep -q synchronize <<<"$types" &&
    ! grep -q 'github.event.pull_request.body' "$f" &&
    grep -q 'gh api "repos/$REPO/pulls/$PR" --jq' "$f"
}
expect_pass "check sweep: one push starts the workflow once, and the body is read when it runs (SA-10763)" \
  sweep_triggers .github/workflows/check-sweep.yaml
printf 'on:\n  pull_request:\n    types: [opened, synchronize, reopened, edited]\njobs: {}\n' >"$SW/edited.yaml"
expect_fail "check sweep: a workflow started by 'edited' as well as by a push fails the trigger rule (SA-10763)" "" \
  sweep_triggers "$SW/edited.yaml"

# ------------------------------------------- private images (story DS.3)
# The factory's packages become private. Every workflow that reads a published
# image logs in to GHCR with packages: read, and a kind cluster pulls with the
# engine's login when that login is in plain auths (kind's documented way).
reads_private() { # <workflow>: logs in to GHCR, and may read packages
  local f=".github/workflows/$1"
  grep -q 'stakater/actions/docker-login@' "$f" && grep -qE 'packages: (read|write)' "$f"
}
# build-certify.yaml takes its permissions from its callers (images.yaml, publish.yaml).
for w in retest.yaml rescan.yaml site.yaml check-sweep.yaml; do
  expect_pass "private images: $w logs in to GHCR and may read packages" reads_private "$w"
done
expect_pass "private images: a pull request's image build may read packages (images.yaml)" \
  bash -c "grep -B1 -A3 'packages: read' .github/workflows/images.yaml | grep -q 'build-certify.yaml'"
expect_pass "private images: build-certify logs in on a pull request too, not only when publishing" \
  bash -c "grep -A2 'name: Log in to GHCR\$' .github/workflows/build-certify.yaml | grep -q 'stakater/actions/docker-login@' && ! grep -A2 'name: Log in to GHCR\$' .github/workflows/build-certify.yaml | grep -q 'if:'"
KS="$TMP/kind-auth"
ks() { # <case> <auth file content, or empty for none>: the kind args smoke-kind.sh used
  local d="$KS/$1"
  rm -rf "$d" && mkdir -p "$d/scripts" "$d/bin" "$d/images/x"
  cp scripts/smoke-kind.sh scripts/lib.sh "$d/scripts/" && cp tools.env "$d/"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$d/scripts/smoke-test.sh"
  cp "$d/scripts/smoke-test.sh" "$d/scripts/chart-test.sh"
  # shellcheck disable=SC2016 # the stub's own variables, expanded when it runs
  printf '#!/usr/bin/env bash\necho "$*" >>"%s/kind.log"\nfor a in "$@"; do [ -n "${prev:-}" ] && cp "$a" "%s/kind.config"; [ "$a" = --config ] && prev=1 || prev=""; done\nexit 0\n' "$d" "$d" >"$d/bin/kind"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$d/bin/kubectl"
  chmod +x "$d"/bin/* "$d"/scripts/*.sh
  [ -z "$2" ] || printf '%s\n' "$2" >"$d/auth.json"
  (cd "$d" && env PATH="$d/bin:$PATH" SMOKE_REGISTRY_AUTH="$d/auth.json" scripts/smoke-kind.sh localhost/x:build images/x >/dev/null 2>&1) || return 1
  echo "$d"
}
kind_mounts() { local d; d=$(ks plain '{"auths":{"ghcr.io":{"auth":"eDp5"}}}') && grep -q -- '--config' "$d/kind.log" && grep -q 'containerPath: /var/lib/kubelet/config.json' "$d/kind.config" && grep -q "hostPath: $d/auth.json" "$d/kind.config"; }
kind_helper() { local d; d=$(ks helper '{"auths":{"ghcr.io":{}},"credsStore":"osxkeychain"}') && ! grep -q -- '--config' "$d/kind.log"; }
kind_none() { local d; d=$(ks none '') && ! grep -q -- '--config' "$d/kind.log"; }
expect_pass "smoke-kind: a GHCR login in plain auths is mounted for the kubelet" kind_mounts
expect_pass "smoke-kind: a login kept by a credential helper is not mounted (anonymous, as before)" kind_helper
expect_pass "smoke-kind: no login file, no mount" kind_none
# e2e.sh: the single-node cluster of make e2e pulls the private factory images
# too, not only the Redis suite's workers (the e2e job timed out on
# ImagePullBackOff once the packages went private, 2027-01-01).
ke() { # <case> <auth file content, or empty> [env...]: the kind args e2e.sh used
  local d="$KS/e2e-$1" c=$2
  shift 2
  rm -rf "$d" && mkdir -p "$d/bin"
  # shellcheck disable=SC2016 # the stub's own variables, expanded when it runs
  printf '#!/usr/bin/env bash\necho "$*" >>"%s/kind.log"\nfor a in "$@"; do [ -n "${prev:-}" ] && cp "$a" "%s/kind.config"; [ "$a" = --config ] && prev=1 || prev=""; done\nexit 0\n' "$d" "$d" >"$d/bin/kind"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$d/bin/engine"
  chmod +x "$d"/bin/*
  [ -z "$c" ] || printf '%s\n' "$c" >"$d/auth.json"
  env PATH="$d/bin:$PATH" ENGINE="$d/bin/engine" E2E_REGISTRY_AUTH="$d/auth.json" "$@" scripts/e2e.sh >/dev/null 2>&1 || return 1
  echo "$d"
}
e2e_mounts() { # [env...]: every node (control-plane + workers) mounts the login
  local d n
  d=$(ke "mounts$#" '{"auths":{"ghcr.io":{"auth":"eDp5"}}}' "$@") || { echo "e2e.sh failed"; return 1; }
  grep -q -- '--config' "$d/kind.log" || { echo "no --config: $(cat "$d/kind.log")"; return 1; }
  n=$(grep -c "hostPath: $d/auth.json" "$d/kind.config")
  [ "$n" = "$(grep -c -- '- role:' "$d/kind.config")" ] || { echo "$n mounts:"; cat "$d/kind.config"; return 1; }
}
e2e_none() { local d; d=$(ke none '') && ! grep -q -- '--config' "$d/kind.log"; }
expect_pass "e2e.sh: a GHCR login in plain auths is mounted on the single node of make e2e" e2e_mounts
expect_pass "e2e.sh: and on every node of the Redis suite's cluster" e2e_mounts E2E_WORKERS=2
expect_pass "e2e.sh: no login file, no mount (anonymous, one node)" e2e_none
e2e_job_logs_in() { # each job of e2e.yaml logs in to GHCR and may read packages
  awk '/^  [a-z0-9-]+:$/ { if (job && !(login && pkg)) bad = bad " " job; job = $1; login = pkg = 0 }
       /stakater\/actions\/docker-login@/ { login = 1 } /packages: read/ { pkg = 1 }
       END { if (job && !(login && pkg)) bad = bad " " job; if (bad) { print "no login:" bad; exit 1 } }' \
    <(sed -n '/^jobs:/,$p' .github/workflows/e2e.yaml)
}
expect_pass "private images: every job of e2e.yaml logs in to GHCR and may read packages" e2e_job_logs_in
# functional-helper-function.sh: Crossplane's package manager pulls the helper
# function itself, so it gets the login as a pull secret (the function-*
# re-tests failed with "cannot fetch package", 2026-12-31).
kh() { # <case> <auth file content, or empty>: runs the helper's install with a stub kubectl
  local d="$KS/helper-$1"
  rm -rf "$d" && mkdir -p "$d/bin"
  cat >"$d/bin/kubectl" <<STUB
#!/usr/bin/env bash
echo "\$*" >>"$d/kubectl.log"
case " \$* " in
  *" create secret "*) cat >"$d/secret.in"; echo '{"kind":"Secret","metadata":{"name":"made"}}' ;;
  *" apply "*) cat >>"$d/applied" ;;
esac
exit 0
STUB
  chmod +x "$d/bin/kubectl"
  [ -z "$2" ] || printf '%s\n' "$2" >"$d/auth.json"
  env PATH="$d/bin:$PATH" TEST_NAMESPACE=ns TEST_REGISTRY_AUTH="$d/auth.json" \
    scripts/functional-helper-function.sh install h ghcr.io/stakater/ubi/function-kcl:v1@sha256:00 >"$d/out" 2>&1 || { cat "$d/out"; return 1; }
  echo "$d"
}
helper_pull_secret() {
  local d
  d=$(kh plain '{"auths":{"ghcr.io":{"auth":"c2VjcmV0"},"other.io":{"auth":"b3RoZXI="}}}') || return 1
  jq -e '.auths | keys == ["ghcr.io"]' "$d/secret.in" >/dev/null || { echo "secret holds more than ghcr.io"; return 1; }
  grep -q -- '-n ns create secret generic h-pull --type=kubernetes.io/dockerconfigjson' "$d/kubectl.log" || { cat "$d/kubectl.log"; return 1; }
  jq -se '[.[] | .items[]? | select(.kind == "Function")][0].spec.packagePullSecrets == [{"name": "h-pull"}]' "$d/applied" >/dev/null ||
    { echo "the Function names no pull secret"; cat "$d/applied"; return 1; }
  ! grep -q c2VjcmV0 "$d/out" || { echo "the login was printed"; return 1; }
}
helper_anonymous() {
  local d
  d=$(kh none '') || return 1
  ! grep -q 'create secret' "$d/kubectl.log" &&
    jq -se '[.[] | .items[]? | select(.kind == "Function")][0].spec | has("packagePullSecrets") | not' "$d/applied" >/dev/null
}
helper_removes_secret() {
  local d="$KS/helper-rm"
  rm -rf "$d" && mkdir -p "$d/bin"
  printf '#!/usr/bin/env bash\necho "$*" >>"%s/kubectl.log"\n' "$d" >"$d/bin/kubectl" && chmod +x "$d/bin/kubectl"
  env PATH="$d/bin:$PATH" TEST_NAMESPACE=ns scripts/functional-helper-function.sh remove h &&
    grep -q -- '-n ns delete secret h-pull' "$d/kubectl.log"
}
expect_pass "helper function: a GHCR login in plain auths becomes its pull secret (ghcr.io only, never printed)" helper_pull_secret
expect_pass "helper function: no login file, no pull secret (anonymous)" helper_anonymous
expect_pass "helper function: remove deletes its pull secret" helper_removes_secret
# stack-test.sh: a stack's pods pull pinned images the run does not load
# (Harbor's Valkey), so its node gets the login too (re-test stack
# (stacks/harbor) failed to pull ghcr.io/stakater/ubi/valkey, 2027-01-01).
kst() { # <case> <auth file content, or empty>: the kind args stack-test.sh used
  local d="$KS/stack-$1"
  rm -rf "$d" && mkdir -p "$d/bin" "$d/stack"
  # shellcheck disable=SC2016 # the stub's own variables, expanded when it runs
  printf '#!/usr/bin/env bash\necho "$*" >>"%s/kind.log"\nfor a in "$@"; do [ -n "${prev:-}" ] && cp "$a" "%s/kind.config"; [ "$a" = --config ] && prev=1 || prev=""; done\nexit 0\n' "$d" "$d" >"$d/bin/kind"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$d/bin/kubectl" && cp "$d/bin/kubectl" "$d/bin/engine"
  printf 'dex\nopencost\n' >"$d/stack/images" && cp "$d/bin/kubectl" "$d/stack/test.sh"
  chmod +x "$d"/bin/* "$d/stack/test.sh"
  [ -z "$2" ] || printf '%s\n' "$2" >"$d/auth.json"
  env PATH="$d/bin:$PATH" ENGINE="$d/bin/engine" STACK_SKIP_BUILD=1 STACK_REGISTRY_AUTH="$d/auth.json" \
    scripts/stack-test.sh "$d/stack" >/dev/null 2>&1 || return 1
  echo "$d"
}
stack_mounts() { local d; d=$(kst plain '{"auths":{"ghcr.io":{"auth":"eDp5"}}}') && grep -q -- '--config' "$d/kind.log" && grep -q "hostPath: $d/auth.json" "$d/kind.config"; }
stack_none() { local d; d=$(kst none '') && ! grep -q -- '--config' "$d/kind.log"; }
expect_pass "stack-test: a GHCR login in plain auths is mounted for the kubelet" stack_mounts
expect_pass "stack-test: no login file, no mount" stack_none

# ------------------------------- no Red Hat distribution (story DS.5)
# ADR-002 rev 27 (owner, 2026-12-28): no factory image is copied, submitted,
# listed or certified at Red Hat. The publish ends at GHCR; the OpenShift run
# is for every published image, and its result is attested there.
rh_gone() {
  local f
  for f in scripts/rh-component-info.sh scripts/rh-registry-login.sh scripts/preflight-submit.sh scripts/pyxis-probe.sh \
    .github/workflows/rh-submit.yaml .github/workflows/rh-login-check.yaml .github/workflows/pyxis-probe.yaml; do
    [ ! -e "$f" ] || { echo "still here: $f"; return 1; }
  done
}
expect_pass "DS.5: the Red Hat scripts and manual workflows are gone" rh_gone
no_redhat_job() {
  local f=.github/workflows/build-certify.yaml
  ! grep -nE '^  redhat:|preflight-submit|rh-registry-login|rh-component-info|redhat-isv-containers|component_id|PFLT_PYXIS' "$f" .github/workflows/publish.yaml
}
expect_pass "DS.5: no job copies or submits to Red Hat" no_redhat_job
# shellcheck disable=SC2016 # literal text of the workflow
openshift_for_every_publish() {
  local job
  job=$(job_block .github/workflows/build-certify.yaml openshift)
  grep -qF "if: \${{ inputs.publish && needs.build.outputs.openshift == 'true' && github.event_name != 'pull_request' && github.event_name != 'pull_request_target' }}" <<<"$job" &&
    ! grep -q 'outputs.redhat' <<<"$job"
}
expect_pass "DS.5: the OpenShift run is for every published image, unless it is waived" openshift_for_every_publish
# shellcheck disable=SC2016 # literal text of the workflow
openshift_result_attested() {
  local job
  job=$(job_block .github/workflows/build-certify.yaml openshift-result)
  in_order "$job" 'needs: [build, release, openshift]' 'stakater/actions/setup-cosign@' \
    'scripts/test-result.sh "$IMAGE_DIR" .ctx-openshift "$RUN_URL"' \
    'scripts/cosign-retry.sh attest --yes --type https://in-toto.io/attestation/test-result/v0.1 --predicate .ctx-openshift/test-result.json "$REF"' &&
    ! grep -nE 'sign-image|promote-image|copy-image' <<<"$job"
}
expect_pass "DS.5: openshift-result attests the OpenShift test result on the GHCR release, and nothing else" openshift_result_attested
site_never_certifies() {
  ! grep -nE 'Certified|\.redhat\b|redhatText|redhatCell|Listed by Red Hat|registry\.connect\.redhat\.com' site/app.js scripts/site-data.sh
}
expect_pass "DS.5: the site shows no Red Hat status and calls nothing certified" site_never_certifies
no_rh_package_dependency() {
  ! grep -n 'registry.connect.redhat.com' scripts/check-package.sh
}
expect_pass "DS.5: a Crossplane package may depend only on our GHCR packages, not on Red Hat's address" no_rh_package_dependency
no_image_has_redhat_block() {
  ! grep -lE '^redhat:' images/*/image.yaml scripts/new-image.sh "$FIX/image-good/image.yaml"
}
expect_pass "DS.5: no image.yaml, and nothing new-image.sh writes, has a redhat: block" no_image_has_redhat_block

# -------------------------------------------------------- check-public.sh
# This repository is public: it may cite Jira keys, never a private
# repository by name (owner, 2026-12-06). The pattern is split so this file
# does not match itself.
PRIV="stakater""-ab/"
pub=$TMP/public-check
mkdir -p "$pub/clean" "$pub/leak"
printf 'tracked in SA-1234, see the image catalogue\n' >"$pub/clean/a.md"
printf 'SCO runs it from %scatalog netbird/helm\n' "$PRIV" >"$pub/leak/b.yaml"
expect_pass "check-public: a Jira key and a generic description pass" scripts/check-public.sh "$pub/clean"
expect_fail "check-public: a private repository by name fails, with the file" "leak/b.yaml" scripts/check-public.sh "$pub/leak"
expect_pass "check-public: this repository names no private repository" scripts/check-public.sh

# ------------------------------------------------------ README image list
# The README lists no image (story DX.6 step 1, SA-10697): every admission
# added a row to one table, so every merge made the other open admissions
# conflict. The catalogue site and images/<name>/image.yaml are the list.
# readme_lists_no_image <readme> <images dir>: no line starts "| `<name>`".
readme_lists_no_image() {
  local d n found=''
  for d in "$2"/*/; do
    n=$(basename "$d")
    if grep -qE "^\| \`$n\`" "$1"; then found+=" $n"; fi
  done
  [ -z "$found" ] || {
    echo "$1 lists images in a table:$found (DX.6: link the catalogue site instead)"
    return 1
  }
}
mkdir -p "$TMP/dx6/images/foo" "$TMP/dx6/images/bar"
cat >"$TMP/dx6/README-row.md" <<'EOF'
# x

| Image | Upstream |
|---|---|
| `foo` | a/foo |
EOF
cat >"$TMP/dx6/README-none.md" <<'EOF'
# x

See the catalogue site; `foo` is an example.
EOF
expect_fail "README image list: a row for an image fails, naming it" "foo" \
  readme_lists_no_image "$TMP/dx6/README-row.md" "$TMP/dx6/images"
expect_pass "README image list: an image named in prose passes" \
  readme_lists_no_image "$TMP/dx6/README-none.md" "$TMP/dx6/images"
expect_pass "README image list: README.md lists no image" readme_lists_no_image README.md images


# ------------------------------------------------------- daily-report.sh
# One Slack message a day on the re-test (story N.2, SA-10129). Self-contained:
# its own images, records, jobs list and curl stub.
DR="$TMP/daily-report"
mkdir -p "$DR/bin" "$DR/images/alpha" "$DR/images/beta" "$DR/images/gamma" "$DR/images/delta"
printf 'name: alpha\n' >"$DR/images/alpha/image.yaml"
printf 'name: beta\ntest:\n  openshiftWaiver:\n    reason: needs cluster-admin\n    until: "2027-01-01"\n' >"$DR/images/beta/image.yaml"
printf 'name: gamma\n' >"$DR/images/gamma/image.yaml"
printf 'name: delta\n' >"$DR/images/delta/image.yaml"
cat >"$DR/bin/curl" <<'STUB'
#!/usr/bin/env bash
cat >/dev/null
printf '%s\n' "$*" >>"$DR_LOG/curl.args"
out=""
while [ $# -gt 0 ]; do case "$1" in -o) out=$2; shift ;; esac; shift; done
[ -n "$out" ] && printf ok >"$out"
printf 200
STUB
chmod +x "$DR/bin/curl"
# dr_rec <set> <image> <platform> <passed> <cases json>: one record, as test-record.sh writes it
dr_rec() {
  local d="$DR/$1/$2/20261207T060000Z-99-1"
  [ "$3" = kind ] || d="$d-openshift"
  mkdir -p "$d"
  printf '{"timestamp":1796623200,"image":"%s","trigger":"retest","ref":"ghcr.io/stakater/ubi/%s@sha256:aa","tag":"v1-1","url":"https://github.com/stakater/hardened-images/actions/runs/99"}' "$2" "$2" >"$d/started.json"
  if [ "$3" = kind ]; then
    printf '{"timestamp":1796623300,"passed":%s,"metadata":{"platform":"kind","kubernetes-version":"v1.36.4","kind-version":"v0.31.0","node-os":"Debian"}}' "$4" >"$d/finished.json"
  else
    printf '{"timestamp":1796623300,"passed":%s,"metadata":{"platform":"openshift","kubernetes-version":"v1.34.9","openshift-version":"4.21.32"}}' "$4" >"$d/finished.json"
  fi
  printf '%s' "$5" >"$d/cases.json"
}
OKC='[{"name":"smoke: serves","result":"passed"}]'
for i in alpha beta gamma; do dr_rec green "$i" kind true "$OKC"; done
dr_rec green alpha openshift true "$OKC"
dr_rec green gamma openshift true "$OKC"
dr_rec red alpha kind false '[{"name":"smoke: serves","result":"passed"},{"name":"smoke: functional test failed: the image starts but does not do its job","result":"failed"}]'
dr_rec red alpha openshift true "$OKC"
dr_rec red beta kind true "$OKC"
dr_rec red gamma kind true "$OKC"
dr_rec red gamma openshift false '[{"name":"smoke: cluster-scoped objects this run created are still there after its cleanup: clusterrole/x","result":"failed"}]'
printf '%s\n' '{"name":"images/alpha","conclusion":"failure","html_url":"https://github.com/stakater/hardened-images/actions/runs/99/job/1"}' \
  '{"name":"on OpenShift (images/gamma)","conclusion":"failure","html_url":"https://github.com/stakater/hardened-images/actions/runs/99/job/2"}' \
  '{"name":"images/delta","conclusion":"success"}' '{"name":"on OpenShift (images/delta)","conclusion":"success"}' >"$DR/jobs.jsonl"
# dr <set> [VAR=value...] [-- image...]: the text of the message --print makes
dr() {
  local set=$1 vars=() images=(alpha beta gamma)
  shift
  while [ $# -gt 0 ]; do
    if [ "$1" = -- ]; then shift; images=("$@"); break; fi
    vars+=("$1"); shift
  done
  env -u SLACK_FAILURE_MENTION DAILY_IMAGES_DIR="$DR/images" DAILY_DATE=2026-12-07 DAILY_JOBS="$DR/jobs.jsonl" \
    GITHUB_SERVER_URL=https://github.com GITHUB_REPOSITORY=stakater/hardened-images GITHUB_RUN_ID=99 ${vars[@]+"${vars[@]}"} \
    scripts/daily-report.sh --print "$DR/$set" ${images[@]+"${images[@]}"} | jq -er .text
}
dr_has() { # <set> <text> [args of dr...]
  local set=$1 want=$2 t
  shift 2
  t=$(dr "$set" "$@") && grep -qF -- "$want" <<<"$t"
}
dr_hasnt() {
  local set=$1 want=$2 t
  shift 2
  t=$(dr "$set" "$@") && ! grep -qF -- "$want" <<<"$t"
}
expect_pass "daily-report: all green says so, with the date and how many images" dr_has green "Daily test report 2026-12-07: no failures, 3 images"
# SA-10526: a run an outside outage kept from testing (finished.json result
# ERROR) is "not tested", with its cause, never "failed".
for i in alpha beta gamma; do dr_rec outage "$i" kind true "$OKC"; done
dr_rec outage gamma openshift true "$OKC"
dr_rec outage alpha openshift false '[{"name":"smoke: the pod did not become Ready within 120s","result":"failed"}]'
o="$DR/outage/alpha/20261207T060000Z-99-1-openshift/finished.json"
jq -c '. + {result: "ERROR", metadata: (.metadata + {"infra-cause": "registry.access.redhat.com/ubi9/ubi-minimal: HTTP status: 500"})}' "$o" >"$o.new" && mv "$o.new" "$o"
expect_pass "daily-report: an outside outage is 'not tested' in the head, not failed (SA-10526)" \
  dr_has outage "0 failed, 1 not tested (outside outage), 3 images"
expect_pass "daily-report: and its line names the image and the cause" \
  dr_has outage "*alpha* on OpenShift: not tested, an outside outage: registry.access.redhat.com/ubi9/ubi-minimal: HTTP status: 500"
expect_pass "daily-report: the platform line counts it apart" dr_has outage "1 not tested"
expect_pass "daily-report: it names the kind version from the records" dr_has green "kind v0.31.0 (Kubernetes v1.36.4)"
expect_pass "daily-report: it names the OpenShift version from the records" dr_has green "OpenShift 4.21.32 (Kubernetes v1.34.9)"
expect_pass "daily-report: it counts per platform" dr_has green "kind: 3 passed"
expect_pass "daily-report: a waiver counts as not run" dr_has green "OpenShift: 2 passed, 1 not run"
expect_pass "daily-report: a waiver is listed with its reason" dr_has green "Not run on OpenShift (waived): needs cluster-admin: beta"
expect_pass "daily-report: it links the run" dr_has green "<https://github.com/stakater/hardened-images/actions/runs/99|Run>"
expect_pass "daily-report: it links the daily page" dr_has green "https://stakater.github.io/hardened-images/daily.html"
expect_pass "daily-report: all green has no mention, even when one is configured" dr_hasnt green "subteam" "SLACK_FAILURE_MENTION=<!subteam^S123>"
expect_pass "daily-report: all green has no failure lines" dr_hasnt green "failed at"
expect_pass "daily-report: a failure marks the message red" dr_has red ":red_circle: *Daily test report 2026-12-07: 2 failed, 3 images*"
expect_pass "daily-report: a failure line names the image, platform and stage (kind)" dr_has red "*alpha* on kind failed at *functional*"
expect_pass "daily-report: a failure line names the image, platform and stage (OpenShift)" dr_has red "*gamma* on OpenShift failed at *cleanup (leftovers)*"
expect_pass "daily-report: a failure line links its issue" dr_has red "Published%20gamma%20fails%20on%20OpenShift"
expect_pass "daily-report: a failure line links the job's log" dr_has red "<https://github.com/stakater/hardened-images/actions/runs/99/job/2|log>"
expect_pass "daily-report: a failure mentions SLACK_FAILURE_MENTION when it is set" dr_has red "<!subteam^S123>" "SLACK_FAILURE_MENTION=<!subteam^S123>"
expect_pass "daily-report: and has no mention when it is not set" dr_hasnt red "subteam"
expect_pass "daily-report: one message for both platforms" \
  bash -c "[ \"\$(DAILY_IMAGES_DIR='$DR/images' scripts/daily-report.sh --print '$DR/red' alpha beta gamma | jq -s length)\" = 1 ]"
expect_pass "daily-report: a job that succeeded without a record is not published, not a failure" \
  dr_has green "Not run on kind: no published release: delta" -- alpha beta gamma delta
expect_pass "daily-report: and that does not make it red" dr_hasnt green ":red_circle:" -- alpha beta gamma delta
expect_pass "daily-report: an image with no record and no successful job is no result, and red" \
  bash -c "t=\$(DAILY_IMAGES_DIR='$DR/images' scripts/daily-report.sh --print '$DR/green' alpha beta gamma delta | jq -er .text) && grep -qF '*delta* on kind: no result' <<<\"\$t\" && grep -qF ':red_circle:' <<<\"\$t\""
expect_pass "daily-report: results that cannot be read are said" dr_has nowhere "results could not be read"
expect_pass "daily-report: and are never green" dr_hasnt nowhere "no failures"
cp -R "$DR/green" "$DR/broken" && printf 'not json' >"$DR/broken/alpha/20261207T060000Z-99-1/finished.json"
expect_pass "daily-report: a record that cannot be read is said" dr_has broken "results could not be read"
expect_pass "daily-report: and is never green" dr_hasnt broken "no failures"
expect_pass "daily-report: no image list is said, never green" dr_has green "results could not be read" --
# Where a run stopped, from its cases (STAGE_JQ in lib.sh), first that applies.
dr_stage() { # <expected stage> <failed case names...>
  local want=$1 cases got
  shift
  cases=$(if [ $# -gt 0 ]; then printf '%s\n' "$@"; fi | jq -R '{name: ., result: "failed"}' | jq -cs .)
  # shellcheck source=scripts/lib.sh
  got=$(. scripts/lib.sh && jq -nr --argjson c "$cases" "$STAGE_JQ"' $c | stage')
  [ "$got" = "$want" ] || { echo "got '$got'"; return 1; }
}
expect_pass "daily-report stage: the time limit wins" dr_stage "time limit" "smoke: functional test failed: x" "test: the test did not finish within 1200 s (stopped)"
expect_pass "daily-report stage: an undeclared CRD is the CRD guard" dr_stage "CRD guard" "smoke: this run installed CRDs whose API groups are not declared in images/x/smoke/crd-groups.txt: a"
expect_pass "daily-report stage: a do-nothing image passing is the control" dr_stage "control" "smoke: mutation: the functional test passes even when the image does nothing"
expect_pass "daily-report stage: a second run is the second run" dr_stage "second run" "smoke: functional test does not pass a second time on the same image: x"
expect_pass "daily-report stage: anything before the functional test is deploy" dr_stage "deploy" "smoke: the pod did not become Ready within 120s"
expect_pass "daily-report stage: a run that failed with no failed check says so" dr_stage "no failed check recorded"
# Sending: through notify-slack.sh, the webhook never on curl's command line.
DRHOOK=https://hooks.slack.com/services/T000/B000/DAILYSECRETPART
dr_send() {
  rm -rf "$DR/log" && mkdir -p "$DR/log" &&
    env DR_LOG="$DR/log" PATH="$DR/bin:$PATH" DAILY_IMAGES_DIR="$DR/images" SLACK_WEBHOOK_URL="$1" scripts/daily-report.sh "$DR/green" alpha beta gamma
}
dr_sent_once() { dr_send "$DRHOOK" >/dev/null 2>&1 && [ "$(grep -c . "$DR/log/curl.args")" = 1 ]; }
expect_pass "daily-report: sends one message when a webhook is set" dr_sent_once
dr_hook_hidden() { ! dr_send "$DRHOOK" 2>&1 | grep -q DAILYSECRETPART && ! grep -q DAILYSECRETPART "$DR/log/curl.args"; }
expect_pass "daily-report: the webhook is neither on curl's command line nor printed" dr_hook_hidden
dr_no_hook() { local out; out=$(dr_send "" 2>&1) && grep -q SLACK_WEBHOOK_URL <<<"$out" && [ ! -s "$DR/log/curl.args" ]; }
expect_pass "daily-report: no webhook: says so, sends nothing, exits 0" dr_no_hook

# site-data.sh daily.json: the daily page's data (story N.2), from fixture
# records in a history checkout. Self-contained: its own images and history.
DS="$TMP/site-daily"
# No product groups the fixture images (story S.2): each is a product of its own.
echo '[]' >"$TMP/site-daily-products.json"
export SITE_PRODUCTS="$TMP/site-daily-products.json"
mkdir -p "$DS/images/one" "$DS/images/two" "$DS/images/zed" "$DS/stacks" "$DS/out"
for i in one two zed; do
  awk -v n="$i" '/^name:/ { print "name: " n; next } { print } /^test:$/ && n == "one" { print "  openshiftWaiver:"; print "    reason: needs cluster-admin" }' \
    "$FIX/image-good/image.yaml" >"$DS/images/$i/image.yaml"
  cp "$FIX/image-good/Containerfile" "$DS/images/$i/Containerfile"
  [ "$i" = zed ] || printf 'staging:\n  visibility: public\n' >>"$DS/images/$i/image.yaml"
done
echo '[]' >"$DS/external.json"
ds_now=$(date +%s)
ds_rec() { # <image> <dir> <seconds ago> <trigger> <passed> <cases json>
  local d="$DS/history/runs/$1/$2"
  mkdir -p "$d"
  printf '{"timestamp":%s,"image":"%s","trigger":"%s","ref":"x@sha256:aa","url":"https://github.com/stakater/hardened-images/actions/runs/7"}' $((ds_now - $3)) "$1" "$4" >"$d/started.json"
  case "$2" in
    *-openshift) printf '{"timestamp":%s,"passed":%s,"metadata":{"platform":"openshift","openshift-version":"4.21.32","kubernetes-version":"v1.34.9","node-os":"RHCOS"}}' $((ds_now - $3)) "$5" >"$d/finished.json" ;;
    *) printf '{"timestamp":%s,"passed":%s,"metadata":{"platform":"kind","kind-version":"v0.31.0","kubernetes-version":"v1.36.4"}}' $((ds_now - $3)) "$5" >"$d/finished.json" ;;
  esac
  printf '%s' "$6" >"$d/cases.json"
}
# Seconds ago, kept within today (UTC) and yesterday whatever the time of day.
ds_today=$((ds_now % 86400 / 2))
ds_yesterday=$((ds_now % 86400 + 3600))
COUNTED='[{"name":"smoke: listed the cluster before the run: 1240 cluster-scoped objects of 32 kinds, to compare after it","result":"passed"}]'
ds_rec one a-1 "$ds_today" retest true "$COUNTED"
ds_rec two a-1 "$ds_today" retest false '[{"name":"smoke: serves","result":"passed"},{"name":"smoke: functional test failed: the image starts but does not do its job","result":"failed"}]'
ds_rec two a-1-openshift "$ds_today" retest true "$COUNTED"
ds_rec two b-1 "$ds_yesterday" retest true "$COUNTED"
ds_rec two c-1 0 publish true '[]'
ds_rec two old-1 $((40 * 86400)) retest false '[]'
ds_data() { SITE_HISTORY_DIR="$DS/history" SITE_OFFLINE=1 SITE_IMAGES_DIR="$DS/images" SITE_STACKS_DIR="$DS/stacks" SITE_EXTERNAL="$DS/external.json" scripts/site-data.sh "$DS/out"; }
dsq() { jq -e "$1" "$DS/out/daily.json" >/dev/null; }
expect_pass "site-data daily: writes daily.json" ds_data
expect_pass "site-data daily: 30 days, newest first, from today (UTC)" \
  dsq '(.days | length) == 30 and .days[0].date == (now | todate[:10]) and .days[0].date > .days[1].date'
expect_pass "site-data daily: every image, private ones too (ADR-002 rev 24)" dsq '.images == ["one","two","zed"]'
expect_pass "site-data daily: a failed re-test is failed, with its stage and issue" \
  dsq '.days[0].cells[1].kind | .result == "failed" and .stage == "functional" and (.issue | test("Published%20two%20fails%20its%20tests"))'
expect_pass "site-data daily: a passed re-test is passed, with its run" \
  dsq '.days[0].cells[1].openshift == {result: "passed", url: "https://github.com/stakater/hardened-images/actions/runs/7"}'
expect_pass "site-data daily: a waived image is not run on OpenShift, with the reason" \
  dsq '.days[0].cells[0].openshift == {result: "not run", why: "waived: needs cluster-admin"}'
expect_pass "site-data daily: no record on a day is not run, never passed" dsq '.days[2].cells[1].kind == {result: "not run", why: "no run recorded"}'
expect_pass "site-data daily: yesterday's run is on yesterday" dsq '.days[1].cells[1].kind.result == "passed"'
expect_pass "site-data daily: a publish run is not a daily re-test" dsq '.days[0].cells[1].kind.result == "failed"'
expect_pass "site-data daily: counts per day and platform" \
  dsq '.days[0].counts == {kind: {passed: 1, failed: 1, notRun: 1}, openshift: {passed: 1, failed: 0, notRun: 2}}'
expect_pass "site-data daily: the failures of the day" \
  dsq '.days[0].failures == [{image: "two", platform: "kind", stage: "functional", url: .days[0].cells[1].kind.url, issue: .days[0].cells[1].kind.issue}]'
expect_pass "site-data daily: the versions of the day" dsq '.days[0].versions == ["OpenShift 4.21.32 (Kubernetes v1.34.9)","kind v0.31.0 (Kubernetes v1.36.4)"]'
ds_private() { ! grep -Eq 'cluster-scoped objects|1240|RHCOS|node-os' "$DS/out/daily.json"; }
expect_pass "site-data daily: no check text, cluster object counts or node details" ds_private
ds_none() {
  SITE_OFFLINE=1 SITE_IMAGES_DIR="$DS/images" SITE_STACKS_DIR="$DS/stacks" SITE_EXTERNAL="$DS/external.json" scripts/site-data.sh "$DS/out-none" 2>/dev/null &&
    jq -e '.status == "unknown" and .days == []' "$DS/out-none/daily.json" >/dev/null
}
expect_pass "site-data daily: without a history it is unknown, with no days" ds_none

# ------------------------------------------------- one job per engine?
# Several jobs may share one container engine (self-hosted runners, story
# DX.5, SA-10722). A fixed cluster, container, network, port or tag name lets
# one job delete or overwrite another's. Each name comes from the run, and a
# cleanup removes only what its own run made.
# shellcheck disable=SC1091 # lib.sh is sourced in a subshell
rn() { (unset GITHUB_RUN_ID GITHUB_RUN_ATTEMPT GITHUB_JOB; [ -z "${2:-}" ] || export GITHUB_RUN_ID=21000000001 GITHUB_RUN_ATTEMPT=2 GITHUB_JOB=image; . scripts/lib.sh && run_name "$1"); }
rn_differ() { # <prefix> [ci]: two names, distinct, short, of the allowed characters
  local a b
  a=$(rn "$1" "${2:-}") && b=$(rn "$1" "${2:-}") || return 1
  [ -n "$a" ] && [ "$a" != "$b" ] || { echo "same name twice: '$a'"; return 1; }
  for n in "$a" "$b"; do
    [[ "$n" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] && [ "${#n}" -le 40 ] || { echo "bad name: '$n'"; return 1; }
  done
  [ -z "${2:-}" ] || [[ "$a" == *-21000000001-2* ]] || { echo "no run in '$a'"; return 1; }
}
expect_pass "one job per engine: two local runs get different names" rn_differ smoke
expect_pass "one job per engine: two matrix entries of one CI job get different names, and each names the run" rn_differ smoke ci
expect_pass "one job per engine: a long prefix does not cut the part that differs" rn_differ stack-a-stack-with-a-very-long-name-indeed ci

# A stub kind: logs every call; 'get clusters' lists $1 (a cluster that is
# already there, another run's). kj_<n> = the n-th run's log.
KJ="$TMP/kind-jobs"
kind_stub() { # <dir> [existing cluster]
  mkdir -p "$1/bin"
  # shellcheck disable=SC2016 # the stub's own variables, expanded when it runs
  printf '#!/usr/bin/env bash\necho "$*" >>"%s/kind.log"\n[ "$1 $2" = "get clusters" ] && [ -n "%s" ] && echo "%s"\nexit 0\n' "$1" "${2:-}" "${2:-}" >"$1/bin/kind"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$1/bin/kubectl"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$1/bin/engine"
  chmod +x "$1"/bin/*
  : >"$1/kind.log"
}
kj_smoke() { # <case> [existing] [env...]: smoke-kind.sh with stubs
  local d="$KJ/$1" existing=${2:-}
  shift 2 2>/dev/null || shift
  rm -rf "$d" && mkdir -p "$d/scripts" "$d/images/x" && kind_stub "$d" "$existing"
  cp scripts/smoke-kind.sh scripts/lib.sh "$d/scripts/" && cp tools.env "$d/"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$d/scripts/smoke-test.sh"
  cp "$d/scripts/smoke-test.sh" "$d/scripts/chart-test.sh"
  chmod +x "$d"/scripts/*.sh
  (cd "$d" && env PATH="$d/bin:$PATH" SMOKE_REGISTRY_AUTH=/nonexistent "$@" scripts/smoke-kind.sh localhost/x:build images/x)
}
kj_stack() { # <case> [existing] [env...]: stack-test.sh with stubs, no build
  local d="$KJ/$1" existing=${2:-}
  shift 2 2>/dev/null || shift
  rm -rf "$d" && mkdir -p "$d/stack" && kind_stub "$d" "$existing"
  printf 'dex\nopencost\n' >"$d/stack/images" && printf '#!/usr/bin/env bash\nexit 0\n' >"$d/stack/test.sh" && chmod +x "$d/stack/test.sh"
  env PATH="$d/bin:$PATH" ENGINE="$d/bin/engine" STACK_SKIP_BUILD=1 "$@" scripts/stack-test.sh "$d/stack"
}
kj_e2e() { # <case> [existing] [env...]: e2e.sh with stubs
  local d="$KJ/$1" existing=${2:-}
  shift 2 2>/dev/null || shift
  rm -rf "$d" && mkdir -p "$d" && kind_stub "$d" "$existing"
  env PATH="$d/bin:$PATH" ENGINE="$d/bin/engine" "$@" scripts/e2e.sh
}
created_name() { sed -n 's/^create cluster --name \([^ ]*\).*/\1/p' "$KJ/$1/kind.log"; }
# own_deletes <case>: it created one cluster, deleted only that one, and only after creating it
own_deletes() {
  local made
  made=$(created_name "$1")
  [ -n "$made" ] || { echo "no cluster created"; cat "$KJ/$1/kind.log"; return 1; }
  awk -v made="$made" '
    /^create cluster/ { created = 1 }
    /^delete cluster/ { for (i = 1; i < NF; i++) if ($i == "--name") n = $(i + 1)
                        if (!created || n != made) { print "deleted " n " (made " made ", after create: " created ")"; bad = 1 } }
    END { exit bad }' "$KJ/$1/kind.log"
}
two_runs() { # <runner>: two runs with the defaults, two clusters, each deletes only its own
  if ! "kj_$1" "$1-a" >/dev/null 2>&1 || ! "kj_$1" "$1-b" >/dev/null 2>&1; then
    echo "a run failed"
    return 1
  fi
  [ "$(created_name "$1-a")" != "$(created_name "$1-b")" ] || { echo "both runs used $(created_name "$1-a")"; return 1; }
  own_deletes "$1-a" && own_deletes "$1-b"
}
leaves_existing() { # <runner> <override var>: a cluster already there under the given name is not deleted, and the run fails
  "kj_$1" "$1-x" theirs "$2=theirs" >/dev/null 2>&1 && { echo "passed with another run's cluster there"; return 1; }
  ! grep -q '^delete cluster' "$KJ/$1-x/kind.log" || { echo "deleted it:"; cat "$KJ/$1-x/kind.log"; return 1; }
}
override_kept() { # <runner> <override var>
  "kj_$1" "$1-o" '' "$2=given" >/dev/null 2>&1 && [ "$(created_name "$1-o")" = given ] && own_deletes "$1-o"
}
for r in smoke:SMOKE_CLUSTER stack:STACK_CLUSTER e2e:E2E_CLUSTER; do
  expect_pass "one job per engine: two ${r%%:*} runs with the defaults use two clusters, and each deletes only its own" two_runs "${r%%:*}"
  expect_pass "one job per engine: ${r%%:*}: another run's cluster of the same name is never deleted (the run fails)" leaves_existing "${r%%:*}" "${r#*:}"
  expect_pass "one job per engine: ${r%%:*}: ${r#*:} still names the cluster" override_kept "${r%%:*}" "${r#*:}"
done
no_fixed_clusters() { # the scripts that run a smoke test do not pass a fixed cluster name
  ! grep -nE 'SMOKE_CLUSTER="?[a-z]' scripts/*.sh
}
expect_pass "one job per engine: no script hands the smoke test a fixed cluster name" no_fixed_clusters
no_fixed_tags() { # a test's own image tags come from the run: every local image name in them has a part the run sets
  local fixed
  fixed=$(grep -noE 'localhost/stakater/[^ "]*' scripts/test-smoke.sh scripts/test-hermetic.sh scripts/test-gate.sh | grep -vF '$') || true
  [ -z "$fixed" ] || { echo "fixed image names: $fixed"; return 1; }
  # shellcheck disable=SC2016 # the scripts' own text, not expanded
  ! grep -nE 'gate-zlib:\$1"' scripts/test-gate.sh && grep -q 'GATE_REPO=localhost/stakater/\$(run_name gate)' scripts/test-gate.sh
}
expect_pass "one job per engine: the self-tests' image tags are the run's, not fixed" no_fixed_tags

# A stub engine for the local registries: the engine picks the host port
# (49321) unless one is asked for; 'port' says which.
RJ="$TMP/registry-jobs"
engine_stub() { # <dir>
  mkdir -p "$1/bin"
  cat >"$1/bin/engine" <<'STUB'
#!/usr/bin/env bash
d=$(cd "$(dirname "$0")/.." && pwd)
echo "$*" >>"$d/engine.log"
case "$1" in
  network | rm | tag | push | rmi) exit 0 ;;
  run)
    case " $* " in *" -d "*) ;; *) exit 1 ;; esac
    for a in "$@"; do [ -n "${p:-}" ] && { echo "$a" >"$d/publish"; p=""; }; [ "$a" = -p ] && p=1; done
    exit 0 ;;
  port)
    if [ -n "${STUB_NO_PORT:-}" ]; then exit 0; fi
    hp=$(cut -d: -f2 "$d/publish"); echo "127.0.0.1:${hp:-49321}" ;;
  *) exit 1 ;;
esac
STUB
  # shellcheck disable=SC2016 # the stub's own variables, expanded when it runs
  printf '#!/usr/bin/env bash\necho "$*" >>"%s/curl.log"\nexit 0\n' "$1" >"$1/bin/curl"
  chmod +x "$1"/bin/*
  : >"$1/engine.log"
}
rj_rehearsal() { # <case> [env...]: publish-rehearsal.sh, stopped by the stub after the registry starts
  local d="$RJ/$1"
  shift
  rm -rf "$d" && mkdir -p "$d/scripts" "$d/images/x" && engine_stub "$d"
  cp scripts/publish-rehearsal.sh scripts/lib.sh "$d/scripts/" && cp tools.env "$d/"
  printf '#!/usr/bin/env bash\necho version=v1.0.0\n' >"$d/scripts/publish-plan.sh" && chmod +x "$d/scripts/"*.sh
  (cd "$d" && env PATH="$d/bin:$PATH" ENGINE="$d/bin/engine" "$@" scripts/publish-rehearsal.sh localhost/x:build images/x)
}
rj_preflight() { # <case> [env...]: preflight-dry-run.sh; the stub fails preflight itself
  local d="$RJ/$1"
  shift
  rm -rf "$d" && mkdir -p "$d/ctx" && engine_stub "$d"
  env PATH="$d/bin:$PATH" ENGINE="$d/bin/engine" "$@" scripts/preflight-dry-run.sh localhost/x:build "$d/ctx"
}
reg_name() { sed -n 's/^run -d --name \([^ ]*\).*/\1/p' "$RJ/$1/engine.log"; }
# reg_own <case>: removed only the container and network it started, after starting them
reg_own() {
  local made
  made=$(reg_name "$1")
  [ -n "$made" ] || { echo "no registry started"; cat "$RJ/$1/engine.log"; return 1; }
  awk -v made="$made" '
    /^run -d/ { started = 1 }
    /^rm -f / || /^network rm / { if (!started || $NF != made) { print "removed " $NF " (started " made ")"; bad = 1 } }
    END { exit bad }' "$RJ/$1/engine.log" &&
    grep -qx "rm -f $made" "$RJ/$1/engine.log" && grep -qx "network rm $made" "$RJ/$1/engine.log"
}
reg_two() { # <runner> <what it reaches the port with: curl or tag>
  "rj_$1" "$1-a" >/dev/null 2>&1
  "rj_$1" "$1-b" >/dev/null 2>&1
  [ "$(reg_name "$1-a")" != "$(reg_name "$1-b")" ] || { echo "both used $(reg_name "$1-a")"; return 1; }
  grep -q -- "-p 127.0.0.1::5000 " "$RJ/$1-a/engine.log" || { echo "asked for a fixed port:"; cat "$RJ/$1-a/engine.log"; return 1; }
  reg_own "$1-a" && reg_own "$1-b"
}
reg_reads_port() { # <runner> <log> <pattern>: it used the port the engine chose
  "rj_$1" "$1-p" >/dev/null 2>&1
  grep -q -- "$3" "$RJ/$1-p/$2" || { echo "did not use port 49321:"; cat "$RJ/$1-p/$2" "$RJ/$1-p/engine.log"; return 1; }
}
reg_override() { # <runner> <var> <log> <pattern>
  "rj_$1" "$1-o" "$2=5999" >/dev/null 2>&1
  grep -q -- "-p 127.0.0.1:5999:5000 " "$RJ/$1-o/engine.log" && grep -q -- "$4" "$RJ/$1-o/$3"
}
for r in rehearsal preflight; do
  expect_pass "one job per engine: two $r runs use two registries, the engine picks the port, each removes only its own" reg_two "$r"
  expect_fail "one job per engine: $r: no host port read back fails, it is not guessed" "host port" "rj_$r" "$r-n" STUB_NO_PORT=1
done
expect_pass "one job per engine: the rehearsal reads back the port the engine chose" reg_reads_port rehearsal curl.log 'localhost:49321/v2/'
expect_pass "one job per engine: preflight pushes to the port the engine chose" reg_reads_port preflight engine.log 'tag localhost/x:build localhost:49321/x:build'
expect_pass "one job per engine: REHEARSAL_REGISTRY_PORT still sets the rehearsal's port" reg_override rehearsal REHEARSAL_REGISTRY_PORT curl.log 'localhost:5999/v2/'
expect_pass "one job per engine: PREFLIGHT_REGISTRY_PORT still sets preflight's port" reg_override preflight PREFLIGHT_REGISTRY_PORT engine.log 'localhost:5999/x:build'

# --------------------------------- git stays inside the test area (SA-10954)
# The throwaway repositories these tests make live under tests/.tmp, inside the
# real checkout. Run in a directory with no .git of its own (a second run
# removed it, or a run was killed mid-cleanup), `git config user.name test`
# searched upward and wrote into the real repository's config: commits made
# there afterwards were authored "test". Git must stop at the test area.
git_stays_in_test_area() {
  local d="$TMP/no-git/sub" before after rc=0 out
  before=$(git -C "$ROOT" config --local user.name 2>/dev/null) || before='<unset>'
  mkdir -p "$d"
  out=$(cd "$d" && git config user.name leaked-by-tests-run 2>&1) || rc=$?
  after=$(git -C "$ROOT" config --local user.name 2>/dev/null) || after='<unset>'
  if [ "$after" != "$before" ]; then
    # Put the real config back before saying anything else.
    if [ "$before" = '<unset>' ]; then
      git -C "$ROOT" config --local --unset user.name
    else
      git -C "$ROOT" config --local user.name "$before"
    fi
    echo "git config in $d wrote user.name '$after' into $ROOT's config (restored to '$before')"
    return 1
  fi
  [ "$rc" -ne 0 ] || {
    echo "git config in $d (no .git) succeeded: $out"
    return 1
  }
}
expect_pass "tests: git run where the test area has no .git fails, and never writes into the enclosing repository's config" \
  git_stays_in_test_area

# ---------------------------------------------- tests/sections.sh (SA-10754)
# The sections of this file run in parallel, each its own process. The runner
# is tried on small files of the same shape: a prelude, then sections.
SX="$TMP/sections"
mkdir -p "$SX"
cat >"$SX/prelude" <<'PRELUDE'
#!/usr/bin/env bash
set -uo pipefail
ROOT="${TESTS_ROOT:?}"
cd "$ROOT" || exit 1
TMP="${TESTS_TMP:?}"
rm -rf "$TMP" && mkdir -p "$TMP"
pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   - $1"; }
ko() { fail=$((fail + 1)); echo "FAIL - $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/       /'; }
expect_pass() { local name=$1 out; shift; if out=$("$@" 2>&1); then ok "$name"; else ko "$name" "$out"; fi; }
expect_fail() { local name=$1 out; shift 2; if out=$("$@" 2>&1); then ko "$name" "expected failure, but it passed"; else ok "$name"; fi; }
command_not_found_handle() { printf '%s\n' "$1" >>"$TMP.not-found"; echo "$1: command not found" >&2; return 127; }
PRELUDE
sx_file() { # <name> <section text>...: the prelude, then one section per argument, s1, s2, ...
  local f="$SX/$1.sh" i=0 s
  shift
  cp "$SX/prelude" "$f"
  for s in "$@"; do
    i=$((i + 1))
    printf '# ---------- s%s\n%s\n' "$i" "$s" >>"$f"
  done
  echo "$f"
}
sx_run() { # <file> [args]: the runner, with a root of its own (never this checkout's tests/.tmp)
  rm -rf "$SX/root" && mkdir -p "$SX/root"
  TESTS_ROOT="$SX/root" TEST_JOBS=${SX_JOBS:-3} TEST_TIMES='' bash tests/sections.sh "$@"
}
sx_is() { # <expected output> <runner args...>: the run passes and prints exactly this
  local want=$1 got
  shift
  got=$(sx_run "$@" 2>&1) || { printf 'it failed:\n%s\n' "$got"; return 1; }
  [ "$got" = "$want" ] || { printf 'expected:\n%s\ngot:\n%s\n' "$want" "$got"; return 1; }
}
sx_fails() { # <expected output> <runner args...>: the run fails and prints exactly this
  local want=$1 got
  shift
  ! got=$(sx_run "$@" 2>&1) || { printf 'it passed:\n%s\n' "$got"; return 1; }
  [ "$got" = "$want" ] || { printf 'expected:\n%s\ngot:\n%s\n' "$want" "$got"; return 1; }
}
# shellcheck disable=SC2016 # a section's text, expanded by its own shell
SX_OK=$(sx_file ok 'sleep 1; expect_pass "a1" true
helper() { true; }
expect_pass "a2" helper' 'expect_pass "b1" true' 'x=1
expect_pass "c1" test "$x" = 1')
expect_pass "sections: every case runs once, in file order though the first section is the slowest, then one count line" \
  sx_is "$(printf 'ok   - a1\nok   - a2\nok   - b1\nok   - c1\n\n4 passed, 0 failed')" "$SX_OK"
sx_jobs1() { SX_JOBS=1 sx_is "$@"; }
expect_pass "sections: one at a time (TEST_JOBS=1) gives the same" \
  sx_jobs1 "$(printf 'ok   - a1\nok   - a2\nok   - b1\nok   - c1\n\n4 passed, 0 failed')" "$SX_OK"
SX_KO=$(sx_file ko 'expect_pass "a1" true' 'expect_pass "b1" sh -c "echo the reason it failed; false"
expect_pass "b2" true' 'expect_pass "c1" true')
expect_pass "sections: a failing case in one section fails the whole run, with its message, and every other case still runs" \
  sx_fails "$(printf 'ok   - a1\nFAIL - b1\n       the reason it failed\nok   - b2\nok   - c1\n\n3 passed, 1 failed')" "$SX_KO"
# shellcheck disable=SC2016 # a section's text, expanded by its own shell
SX_STOP=$(sx_file stop 'expect_pass "a1" true' 'echo "$UNSET_IN_THIS_SECTION"
expect_pass "b1" true')
expect_fail "sections: a section that stops before its last line fails the run, naming it" \
  "FAIL - section 's2' stopped before its last line \(exit 1\)" sx_run "$SX_STOP"
# shellcheck disable=SC2016 # a section's text, expanded by its own shell
SX_VAR=$(sx_file var 'SHARED=1
expect_pass "a1" true' 'expect_pass "b1" test "${SHARED:-}" = 1')
expect_fail "sections: a variable set in one section is not seen in the next" "FAIL - b1" sx_run "$SX_VAR"
# shellcheck disable=SC2016 # a section's text, expanded by its own shell
SX_CD=$(sx_file cd 'cd "$TMP" || exit 1
expect_pass "a1" true' 'expect_pass "b1" test "$PWD" = "$ROOT"')
expect_pass "sections: each section starts in the root, whatever the one above it did" sx_run "$SX_CD"
SX_FN=$(sx_file fn 'helper() { echo from a; }
expect_pass "a1" helper' 'expect_fail "b1" "" helper')
if [ "${BASH_VERSINFO[0]}" -ge 4 ]; then
  expect_fail "sections: a helper from another section fails the run, named, even under an expect_fail with no pattern" \
    "FAIL - section 's2' calls what it does not define: helper" sx_run "$SX_FN"
else
  ok "sections: a helper from another section fails the run: not run here, bash $BASH_VERSION has no command_not_found_handle (CI runs it, on bash 5)"
fi
{
  cat "$SX/prelude"
  echo 'expect_pass "in the prelude" true'
  printf '# ---------- s1\nexpect_pass "a1" true\n'
} >"$SX/pre.sh"
expect_fail "sections: a case in the prelude fails the run: it would run once in every section" \
  "the prelude runs 1 case" sx_run "$SX/pre.sh"
expect_pass "sections: one section alone, by its name" sx_is "$(printf 'ok   - b1\n\n1 passed, 0 failed')" "$SX_OK" s2
expect_pass "sections: or by its number" sx_is "$(printf 'ok   - c1\n\n1 passed, 0 failed')" "$SX_OK" 3
expect_fail "sections: an unknown section is refused, never an empty green run" "no section 'nope'" sx_run "$SX_OK" nope
expect_pass "sections: --list numbers the sections" sx_is "$(printf '  1 s1\n  2 s2\n  3 s3')" "$SX_OK" --list
sx_jobs0() { SX_JOBS=0 sx_run "$SX_OK"; }
expect_fail "sections: TEST_JOBS must be a positive number" "TEST_JOBS must be a positive number" sx_jobs0

# ------------------------------------------- smoke-test.sh: testPod, no SIGPIPE
# PR #1070's run: the testPod selector matched two pods, head -n1 closed the
# pipe, and kubectl's SIGPIPE (141) under pipefail failed the chart test.
# The selector's first pod is read with awk, which reads to the end.
# shellcheck disable=SC2016 # the script's literal text
tp_line() { grep -n 'get pod -l "$selector" -o name' scripts/smoke-test.sh; }
expect_pass "smoke-test: the testPod selector's first pod is read without closing the pipe (no head under pipefail)" \
  bash -c "$(declare -f tp_line); tp_line | grep -q \"awk 'NR == 1'\" && ! tp_line | grep -q 'head -n'"

# ------------------------------------------- the prelude's helpers (SA-10862)
# expect_fail matches the whole output, however long. Under pipefail, a
# `printf | grep -q` fails when grep exits at its match before printf has
# written everything (SIGPIPE): a case whose output matched counted as not
# matching, at random, on long outputs.
long_fail() { echo "the needle"; head -c 4000000 /dev/zero | tr '\0' 'x'; echo; return 1; }
helper_verdict() { # the verdict of one expect_fail, in a subshell, without counting it here
  (pass=0 fail=0; expect_fail "inner" "needle" long_fail >/dev/null; echo "$pass $fail")
}
helpers_long_match() {
  local i v
  for i in 1 2 3 4 5; do
    v=$(helper_verdict)
    [ "$v" = "1 0" ] || { echo "run $i: expect_fail counted a matching long output as failed (pass fail: $v)"; return 1; }
  done
}
expect_pass "expect_fail: a long output that matches its pattern passes, every time" helpers_long_match
long_other() { echo "something else"; head -c 4000000 /dev/zero | tr '\0' 'x'; echo; return 1; }
helpers_long_nomatch() {
  local v
  v=$( (pass=0 fail=0; expect_fail "inner" "needle" long_other >/dev/null; echo "$pass $fail") )
  [ "$v" = "0 1" ] || { echo "a long output without the pattern was not refused (pass fail: $v)"; return 1; }
}
expect_pass "expect_fail: a long output without its pattern still fails" helpers_long_nomatch

# ---------------------------------------------------------- publish-chart.sh
# Story DS.6 (docs/planning/ds6-chart-publishing.md): the charts a merge
# publishes, and how one is pushed, signed and described.
PCH="$TMP/publish-chart"
mkdir -p "$PCH"
# changed-charts.sh, in a repository of its own: a chart we write is listed
# only once a person made it publishable, and only when its package changed
# or it was just made publishable.
pch_ledger() { # <dir> <source line> [publish]: a ledger
  mkdir -p "$1/chart"
  printf 'kind: chart\nname: %s\n%s\n' "$(basename "$1")" "$2" >"$1/chart.yaml"
  [ -z "${3:-}" ] || printf 'publish:\n  decided: 2027-01-05\n' >>"$1/chart.yaml"
  [ -f "$1/chart/Chart.yaml" ] || printf 'name: %s\nversion: 0.1.0\n' "$(basename "$1")" >"$1/chart/Chart.yaml"
}
CG="$PCH/git"
mkdir -p "$CG/scripts"
cp scripts/changed-charts.sh scripts/change-kind-lib.sh scripts/freshness-lib.sh scripts/lib.sh "$CG/scripts/"
cp tools.env "$CG/"
(
  cd "$CG" || exit 1
  git init -q -b main .
  git config user.email test@example.com
  git config user.name test
  pch_ledger charts/ours 'source: stakater' publish
  pch_ledger charts/draft 'source: stakater'
  pch_ledger charts/wrap 'upstream: {chart: x}' publish
  git add . && git commit -q -m base
  for c in ours draft wrap; do echo '# t' >>"charts/$c/chart/values.yaml"; done
  git add . && git commit -q -m "every package changes"
  mkdir -p charts/ours/tests && echo t >charts/ours/tests/x && echo 'summary: s' >>charts/ours/chart.yaml
  git add . && git commit -q -m "tests and ledger only"
  printf 'publish:\n  decided: 2027-01-06\n' >>charts/draft/chart.yaml
  git add . && git commit -q -m "draft made publishable"
  git rm -q -r charts/ours && git commit -q -m "ours removed"
) >/dev/null 2>&1
cg_rev() { git -C "$CG" rev-parse "$1"; }
cg() { # <before> <after> <expected json>
  local got
  got=$(cd "$CG" && ALLOW_STALE=1 scripts/changed-charts.sh "$1" "$2") || return 1
  [ "$got" = "$3" ] || { echo "expected $3, got $got"; return 1; }
}
expect_pass "changed-charts: a changed package of a publishable chart we write is listed; a draft and a wrapper are not" \
  cg "$(cg_rev HEAD~4)" "$(cg_rev HEAD~3)" '["charts/ours"]'
expect_pass "changed-charts: a change to a chart's tests or its ledger's other fields publishes nothing" \
  cg "$(cg_rev HEAD~3)" "$(cg_rev HEAD~2)" '[]'
expect_pass "changed-charts: a ledger that gains publish: is listed (the first publish)" \
  cg "$(cg_rev HEAD~2)" "$(cg_rev HEAD~1)" '["charts/draft"]'
expect_pass "changed-charts: a removed chart is not listed" \
  cg "$(cg_rev HEAD~1)" "$(cg_rev HEAD)" '[]'
expect_pass "changed-charts: an all-zero before lists every publishable chart we write, and no other" \
  cg 0000000000000000000000000000000000000000 "$(cg_rev HEAD~1)" '["charts/draft","charts/ours"]'
cg_broken() {
  (cd "$CG" && git checkout -q -b broken "$(cg_rev HEAD~1)" && printf 'kind: [\n' >charts/draft/chart.yaml &&
    echo '# u' >>charts/draft/chart/values.yaml && git add . && git commit -q -m broken) >/dev/null 2>&1
  (cd "$CG" && ALLOW_STALE=1 scripts/changed-charts.sh "$(cg_rev main~1)" "$(cg_rev broken)")
}
expect_fail "changed-charts: a ledger that does not parse fails the list, never a silent skip" "" cg_broken

# publish-chart.sh with a stub engine: yq goes to the real engine, everything
# else (helm, the run's registry, crane) is answered here and logged.
PE="$PCH/engine"
cat >"$PE" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB_LOG"
case " $* " in
  *" $YQ_IMAGE "*) exec "$REAL_ENGINE" "$@" ;;
  " network "* | " rm "*) exit 0 ;;
  " port "*) echo 127.0.0.1:5999; exit 0 ;;
  " run -d "*) exit 0 ;;
esac
case " $* " in
  *" $HELM_IMAGE package "*)
    for a in "$@"; do case "$a" in *:/out) touch "${a%:/out}/$STUB_TGZ" ;; esac; done
    exit 0 ;;
  *" $HELM_IMAGE push "*) echo Pushed; exit 0 ;;
  *" ls "*) printf '%s\n' "$STUB_TAGS"; exit "${STUB_LS_RC:-0}" ;;
  *" digest dst.example/"*) echo "$STUB_DEST_DIGEST"; exit 0 ;;
  *" digest "*) echo "$STUB_DIGEST"; exit 0 ;;
  *" pull "* | *" push "*) exit 0 ;;
esac
echo "stub engine: unexpected: $*" >&2
exit 1
STUB
chmod +x "$PE"
PR_ROOT="$PCH/repo"
mkdir -p "$PR_ROOT"
cp -R scripts "$PR_ROOT/" && cp tools.env "$PR_ROOT/"
pc_chart() { # <name> <ledger extra> [<Chart.yaml name>]
  rm -rf "${PR_ROOT:?}/charts/$1"
  mkdir -p "$PR_ROOT/charts/$1/chart"
  printf 'kind: chart\nname: %s\nsource: stakater\n%b' "$1" "$2" >"$PR_ROOT/charts/$1/chart.yaml"
  printf 'apiVersion: v2\nname: %s\nversion: 0.1.0\n' "${3:-$1}" >"$PR_ROOT/charts/$1/chart/Chart.yaml"
}
pc() { # <name> [VAR=value...]: run publish-chart.sh on charts/<name>
  local name=$1
  shift
  rm -f "$PCH/engine.log"
  # shellcheck disable=SC2031 # the real engine, read here, is handed to the stub
  (cd "$PR_ROOT" && env REAL_ENGINE="${ENGINE:-docker}" ENGINE="$PE" STUB_LOG="$PCH/engine.log" STUB_TGZ="$name-0.1.0.tgz" \
    STUB_TAGS="" STUB_DIGEST="$D1" STUB_DEST_DIGEST="$D1" HARDENED_CHARTS=dst.example/charts REGISTRY_AUTH_FILE=/nonexistent \
    "$@" scripts/publish-chart.sh "charts/$name")
}
PC_PUBLISH='publish:\n  decided: 2027-01-05\n'
pc_chart demo "$PC_PUBLISH"
pc_prints() {
  local out
  out=$(pc demo 2>/dev/null) || { echo "failed"; return 1; }
  [ "$out" = "dst.example/charts/demo@$D1" ] || { echo "printed '$out'"; return 1; }
}
expect_pass "publish-chart: a publishable chart is pushed and its digest reference printed" pc_prints
pc_no_tag() {
  pc demo >/dev/null 2>&1 || return 1
  grep -q " push /l dst.example/charts/demo@$D1$" "$PCH/engine.log" || { echo "no push by digest: $(cat "$PCH/engine.log")"; return 1; }
  ! grep -E "(push|copy).*dst\.example/charts/demo:" "$PCH/engine.log" || { echo "a tag was written"; return 1; }
  ! grep -E -- "--insecure.*dst\.example" "$PCH/engine.log" || { echo "--insecure toward the destination"; return 1; }
}
expect_pass "publish-chart: the push is by digest, with no tag, and never --insecure toward the destination" pc_no_tag
pc_chart draft ''
expect_fail "publish-chart: a chart with no publish: block is refused" "no publish: block" pc draft
pc_chart misnamed "$PC_PUBLISH" other
expect_fail "publish-chart: a Chart.yaml name that is not the directory's is refused" "not the directory's" pc misnamed
pc_chart wrapped 'upstream:\n  chart: x\n'"$PC_PUBLISH"
sed -i.bak '/^source: stakater$/d' "$PR_ROOT/charts/wrapped/chart.yaml" && rm -f "$PR_ROOT/charts/wrapped/chart.yaml.bak"
expect_fail "publish-chart: a wrapper is refused" "only a chart the factory writes" pc wrapped
pc_taken() {
  local out
  if out=$(pc demo STUB_TAGS=0.1.0 2>&1); then echo "passed"; return 1; fi
  grep -q "already published" <<<"$out" || { echo "$out"; return 1; }
  ! grep -qE " (pull|push) " "$PCH/engine.log" || { echo "it pushed"; return 1; }
}
expect_pass "publish-chart: a version already published is refused, and nothing is pushed" pc_taken
expect_fail "publish-chart: when the tags cannot be listed it fails, never taking the version as free" "could not list tags" \
  pc demo STUB_TAGS='connection refused' STUB_LS_RC=1
expect_fail "publish-chart: a destination that holds another digest fails" "not the pushed" pc demo STUB_DEST_DIGEST="$D2"

# sign-chart.sh: by digest only, and only a PASSED test result.
SC_LOG="$PCH/cosign.log"
mkdir -p "$PCH/sign/scripts"
cp scripts/sign-chart.sh "$PCH/sign/scripts/"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"%s"\n' "$SC_LOG" >"$PCH/sign/scripts/cosign-retry.sh"
chmod +x "$PCH/sign/scripts/cosign-retry.sh"
echo '{"result":"PASSED"}' >"$PCH/passed.json"
echo '{"result":"FAILED"}' >"$PCH/failed.json"
expect_fail "sign-chart: a reference that is not a digest is refused" "by digest only" "$PCH/sign/scripts/sign-chart.sh" dst.example/charts/demo:0.1.0 "$PCH/passed.json"
expect_fail "sign-chart: a test result that is not PASSED is refused, and nothing signed" "not a PASSED" "$PCH/sign/scripts/sign-chart.sh" "dst.example/charts/demo@$D1" "$PCH/failed.json"
sc_signs() {
  rm -f "$SC_LOG"
  "$PCH/sign/scripts/sign-chart.sh" "dst.example/charts/demo@$D1" "$PCH/passed.json" || return 1
  in_order "$(cat "$SC_LOG")" "sign --yes dst.example/charts/demo@$D1" \
    "attest --yes --type https://in-toto.io/attestation/test-result/v0.1 --predicate $PCH/passed.json dst.example/charts/demo@$D1"
}
expect_pass "sign-chart: signs the digest, then attests its test result, through cosign-retry" sc_signs

# chart-test-result.sh: only what the publishing run's check-chart log shows.
mkdir -p "$PCH/tr/charts/demo/chart"
printf 'kind: chart\n' >"$PCH/tr/charts/demo/chart.yaml"
printf 'name: demo\n' >"$PCH/tr/charts/demo/chart/Chart.yaml"
printf 'ok   - demo: every chart rule holds\n' >"$PCH/good.log"
printf 'FAIL - demo: something\ncheck-chart: 1 problem(s)\n' >"$PCH/bad.log"
ctr() { (cd "$PCH/tr" && "$OLDPWD/scripts/chart-test-result.sh" charts/demo "$@"); }
ctr_passed() {
  ctr "$PCH/good.log" https://example.com/run | jq -e --arg s "$(shasum -a 256 "$PCH/tr/charts/demo/chart.yaml" | awk '{print $1}')" '
    .result == "PASSED" and .passedTests == ["scripts/check-chart.sh charts/demo"] and .url == "https://example.com/run"
    and .failedTests == [] and (.configuration | map(.name)) == ["charts/demo/chart.yaml", "charts/demo/chart/Chart.yaml"]
    and .configuration[0].digest.sha256 == $s' >/dev/null
}
expect_pass "chart-test-result: a passing check-chart log is PASSED, naming the check, the run and the files' checksums" ctr_passed
expect_fail "chart-test-result: a log with a failure writes nothing" "holds a failure" ctr "$PCH/bad.log"
expect_fail "chart-test-result: a missing log writes nothing" "no check-chart log" ctr "$PCH/none.log"

# The workflow: read-only by default, packages: write in the publish job only,
# and the order of ADR-002 rule 3: check, push by digest, private, sign, attest, tag.
PCW=.github/workflows/publish-charts.yaml
pcw_permissions() {
  local top
  top=$(awk '/^permissions:/ { on = 1; next } on && /^[a-z]/ { exit } on' "$PCW")
  [ "$(printf '%s\n' "$top" | sed '/^ *$/d')" = "  contents: read" ] || { echo "top-level permissions: $top"; return 1; }
  [ "$(grep -c 'packages: write' "$PCW")" = 1 ] || { echo "packages: write more than once"; return 1; }
  grep -qF 'packages: write' <<<"$(job_block "$PCW" publish)" || { echo "packages: write is not in the publish job"; return 1; }
}
expect_pass "publish-charts.yaml: permissions read-only but packages: write in the publish job alone" pcw_permissions
# shellcheck disable=SC2016 # literal text of the workflow
pcw_order() {
  in_order "$(job_block "$PCW" publish)" 'scripts/check-chart.sh "$DIR"' 'scripts/publish-chart.sh "$DIR"' \
    'scripts/assert-visibility.sh "$REPO" private' 'scripts/chart-test-result.sh "$DIR"' 'scripts/sign-chart.sh "$REF"' \
    'stakater/actions/attest@' 'scripts/promote-image.sh "$REF" "$REPO" "$VERSION"'
}
expect_pass "publish-charts.yaml: check, push by digest, private, test result, sign, attest, then tag" pcw_order
# shellcheck disable=SC2016 # literal text of the workflow
pcw_changed() { grep -qF 'scripts/changed-charts.sh "$BEFORE" "$AFTER"' <<<"$(job_block "$PCW" changed)"; }
expect_pass "publish-charts.yaml: a merge publishes what changed-charts.sh lists" pcw_changed
# ADR-011 revision 3: each published chart is handed to the rolling approved-list pull request.
# shellcheck disable=SC2016 # literal text of the workflow
pcw_approve() {
  local job
  job=$(job_block .github/workflows/publish-charts.yaml approve)
  in_order "$job" 'pattern: published-chart-*' 'scripts/approved-pr.sh "$RUNNER_TEMP/published"' &&
    grep -qF 'echo "$name ${REF##*@} $VERSION chart"' .github/workflows/publish-charts.yaml
}
expect_pass "publish-charts.yaml: the approve job hands each published chart to approved-pr.sh" pcw_approve

# ------------------------------------------- tests/e2e/harbor/fixture.sh
# The Harbor nightly suite's fixture (story C.4 step 6a) installs the pair as
# the chart test does on kind: an arbitrary UID in group 0 for every pod
# (TEST_RUN_AS_USER, which chart-postrender.sh and the fixtures read), and
# charts/harbor through chart-postrender.sh. Without the UID, containerd
# refused the S3 fixture ("user group 0 is specified without user", run
# 53211636045). Stand-ins for ha.sh, helm and kubectl record what they get.
HF="$TMP/harbor-fixture"
hf_run() { # <env...>: the fixture in a copy of the repository, with stand-ins
  rm -rf "$HF" && mkdir -p "$HF/tests/e2e/harbor" "$HF/scripts" "$HF/images/harbor-core" "$HF/charts/harbor-config/tests/chart-test" "$HF/bin"
  cp tests/e2e/harbor/fixture.sh "$HF/tests/e2e/harbor/" && cp scripts/lib.sh "$HF/scripts/" && cp tools.env "$HF/"
  : >"$HF/images/harbor-core/test-pins.env"
  # shellcheck disable=SC2016 # the stand-ins' own text
  printf '#!/usr/bin/env bash\necho "uid=${TEST_RUN_AS_USER:-}" >>"%s/ha.log"\n' "$HF" >"$HF/charts/harbor-config/tests/chart-test/ha.sh"
  # shellcheck disable=SC2016
  printf '#!/usr/bin/env bash\necho "$*" >>"%s/helm.log"\n' "$HF" >"$HF/bin/helm"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$HF/bin/kubectl"
  chmod +x "$HF/charts/harbor-config/tests/chart-test/ha.sh" "$HF/bin/"* "$HF/tests/e2e/harbor/fixture.sh"
  env PATH="$HF/bin:$PATH" HELM="$HF/bin/helm" "$@" "$HF/tests/e2e/harbor/fixture.sh" >/dev/null 2>&1
}
hf_uid() { hf_run && grep -qx 'uid=1000680000' "$HF/ha.log"; }
hf_postrender() { hf_run && grep -q -- '--post-renderer .*scripts/chart-postrender.sh' "$HF/helm.log"; }
hf_stand_in() { hf_run E2E_HARBOR_STAND_IN=1 UBI_MINIMAL_IMAGE=registry.example/ubi9/ubi-minimal@sha256:abc && grep -q 'core.image.tag=stand-in' "$HF/helm.log" && ! grep -q -- '--wait' "$HF/helm.log"; }
expect_pass "harbor fixture: the pair's pods run as an arbitrary UID in group 0, as the chart test's on kind" hf_uid
expect_pass "harbor fixture: charts/harbor is installed through chart-postrender.sh" hf_postrender
expect_pass "harbor fixture: the red run replaces the core with the stand-in and does not wait for it" hf_stand_in
