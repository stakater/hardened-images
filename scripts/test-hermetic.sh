#!/usr/bin/env bash
# Prove that the factory's build mode cannot reach the network (ADR-003 §3):
#   scripts/test-hermetic.sh
#
# Builds a fixture whose only step downloads a URL, twice:
#   1. with the network: must succeed (control: the fixture and URL work)
#   2. with --network=none, as build-image.sh builds: must fail
# Without the control, a failure in 2 could be a broken fixture, not isolation.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd)
FIXTURE="$ROOT/tests/fixtures/network"
# This run's own tags (SA-10722: several jobs may share one engine).
TAG=localhost/stakater/hermetic-test:$(run_name fixture)

build() { "$ENGINE" build --no-cache "$@" -f "$FIXTURE/Containerfile" -t "$TAG" "$FIXTURE"; }
cleanup() { "$ENGINE" rmi -f "$TAG" >/dev/null 2>&1 || true; }
trap cleanup EXIT

if ! out=$(build 2>&1); then
  printf '%s\n' "$out" | tail -n 15 >&2
  echo "test-hermetic: control failed: the fixture does not build even with the network, so this test proves nothing" >&2
  exit 1
fi
echo "ok   - control: the fixture downloads successfully with the network"

if out=$(build --network=none 2>&1); then
  echo "FAIL - a build step reached the network under --network=none" >&2
  exit 1
fi
echo "ok   - with --network=none the same step fails"
echo "test-hermetic: builds cannot reach the network"

# Part 2 (ADR-003 decision 15, story U.1): a UBI package comes in through
# Hermeto's rpm prefetch and installs with the network off. The fixture
# tests/fixtures/rpm locks jq (and its dependency) against its base:
#   3. scripts/prefetch.sh fetches the lock; the dependency SBOM lists jq
#   4. the fixture builds with --network=none and runs jq
#   5. control: the same build with an empty prefetched repository fails, so
#      jq is neither in the base nor reachable any other way
RPM_FIXTURE="$ROOT/tests/fixtures/rpm"
RPM_CTX="$ROOT/.ctx/hermetic-rpm"
RPM_TAG=localhost/stakater/hermetic-test:$(run_name rpm)
trap 'cleanup; "$ENGINE" rmi -f "$RPM_TAG" >/dev/null 2>&1 || true' EXIT
rm -rf "$RPM_CTX"
mkdir -p "$RPM_CTX/src" "$RPM_CTX/empty/hermeto-output/deps/rpm/x86_64/repos.d"
# The source Hermeto reads: an empty checkout. Hermeto refuses one without an
# origin remote; it is never contacted.
git -C "$RPM_CTX/src" init -q
git -C "$RPM_CTX/src" remote add origin https://example.invalid/rpm-fixture.git
git -C "$RPM_CTX/src" -c user.name=test -c user.email=test@invalid commit -q --allow-empty -m fixture
"$ROOT/scripts/prefetch.sh" "$RPM_FIXTURE" "$RPM_CTX" >&2 || {
  echo "FAIL - the RPM prefetch of $RPM_FIXTURE failed" >&2
  exit 1
}
grep -q 'pkg:rpm/redhat/jq@' "$RPM_CTX/hermeto-output/bom.json" || {
  echo "FAIL - the dependency SBOM does not list the locked package (pkg:rpm/redhat/jq)" >&2
  exit 1
}
echo "ok   - the locked UBI package is prefetched and listed in the dependency SBOM"

rpm_build() { "$ENGINE" build --no-cache --network=none --platform linux/amd64 -f "$RPM_FIXTURE/Containerfile" -t "$RPM_TAG" "$1"; }
if ! out=$(rpm_build "$RPM_CTX" 2>&1); then
  printf '%s\n' "$out" | tail -n 20 >&2
  echo "FAIL - the locked package did not install from the prefetched repository with --network=none" >&2
  exit 1
fi
echo "ok   - with --network=none the image installs the package from the prefetched repository, and it runs"

if out=$(rpm_build "$RPM_CTX/empty" 2>&1); then
  echo "FAIL - control: the build installed the package without the prefetched repository, so the test proves nothing" >&2
  exit 1
fi
echo "ok   - control: without the prefetched repository the same build fails"
echo "test-hermetic: UBI packages install from the lock, offline"

# Part 3 (ADR-003 decision 19, story Y.1): a Python package comes in through
# Hermeto's pip prefetch, as a sdist, and is built from source with the
# network off. The fixture tests/fixtures/pip locks MarkupSafe (C code: its
# _speedups module) and setuptools, its build dependency:
#   6. scripts/prefetch.sh fetches the lock; the dependency SBOM lists
#      pkg:pypi/markupsafe
#   7. the fixture builds with --network=none and imports markupsafe._speedups,
#      so it was compiled here, from the sdist
#   8. the same lock with one character of each sha256 changed fails the
#      prefetch (Hermeto checks every download against the lock)
#   9. control: the same build without the prefetched sdists fails offline, so
#      the prefetch is what makes it work
PIP_FIXTURE="$ROOT/tests/fixtures/pip"
PIP_CTX="$ROOT/.ctx/hermetic-pip"
PIP_TAG=localhost/stakater/hermetic-test:$(run_name pip)
trap 'cleanup; "$ENGINE" rmi -f "$RPM_TAG" "$PIP_TAG" >/dev/null 2>&1 || true' EXIT
pip_ctx() { # <context dir>: an empty checkout for Hermeto, as part 2's
  rm -rf "$1" && mkdir -p "$1/src"
  git -C "$1/src" init -q
  git -C "$1/src" remote add origin https://example.invalid/pip-fixture.git
  git -C "$1/src" -c user.name=test -c user.email=test@invalid commit -q --allow-empty -m fixture
}
pip_ctx "$PIP_CTX"
"$ROOT/scripts/prefetch.sh" "$PIP_FIXTURE" "$PIP_CTX" >&2 || {
  echo "FAIL - the pip prefetch of $PIP_FIXTURE failed" >&2
  exit 1
}
grep -q 'pkg:pypi/markupsafe@' "$PIP_CTX/hermeto-output/bom.json" || {
  echo "FAIL - the dependency SBOM does not list the locked sdist (pkg:pypi/markupsafe)" >&2
  exit 1
}
if find "$PIP_CTX/hermeto-output/deps/pip" -name '*.whl' | grep -q .; then
  echo "FAIL - the prefetch fetched a wheel; only sdists may be fetched (ADR-003 decision 19)" >&2
  exit 1
fi
echo "ok   - the locked sdists are prefetched, no wheel, and listed in the dependency SBOM"

pip_build() { "$ENGINE" build --no-cache --network=none --platform linux/amd64 -f "$PIP_FIXTURE/Containerfile" -t "$PIP_TAG" "$1"; }
if ! out=$(pip_build "$PIP_CTX" 2>&1); then
  printf '%s\n' "$out" | tail -n 30 >&2
  echo "FAIL - MarkupSafe did not build from its sdist with --network=none" >&2
  exit 1
fi
printf '%s\n' "$out" | grep -q 'markupsafe._speedups:' || {
  printf '%s\n' "$out" | tail -n 30 >&2
  echo "FAIL - the build did not import markupsafe._speedups: the C extension was not built" >&2
  exit 1
}
echo "ok   - with --network=none MarkupSafe builds from its sdist, and its C extension imports"

# 8: one character of each sha256 of the runtime lock changed. Every one: a
# requirement lists the hash of each file its version publishes (wheels too),
# and Hermeto checks the sdist against any of them.
BAD_FIXTURE="$PIP_CTX-bad-fixture"
rm -rf "$BAD_FIXTURE" && mkdir -p "$BAD_FIXTURE" && cp -R "$PIP_FIXTURE/." "$BAD_FIXTURE/"
awk '/--hash=sha256:/ { n = index($0, "sha256:") + 7; c = substr($0, n, 1); $0 = substr($0, 1, n - 1) (c == "0" ? "1" : "0") substr($0, n + 1) } { print }' \
  "$PIP_FIXTURE/pip/requirements.txt" >"$BAD_FIXTURE/pip/requirements.txt"
cmp -s "$PIP_FIXTURE/pip/requirements.txt" "$BAD_FIXTURE/pip/requirements.txt" && {
  echo "FAIL - the test did not change a hash" >&2
  exit 1
}
pip_ctx "$PIP_CTX-bad"
if "$ROOT/scripts/prefetch.sh" "$BAD_FIXTURE" "$PIP_CTX-bad" >/dev/null 2>&1; then
  echo "FAIL - a lock with a wrong sha256 prefetched: Hermeto did not check the download" >&2
  exit 1
fi
echo "ok   - a lock whose sha256s are changed by one character fails the prefetch"

# 9: the prefetched sdists left out.
rm -rf "$PIP_CTX-empty" && mkdir -p "$PIP_CTX-empty/hermeto-output/deps/pip" "$PIP_CTX-empty/src/.hermeto-pip"
cp "$PIP_CTX/hermeto.env" "$PIP_CTX-empty/hermeto.env"
cp "$PIP_FIXTURE/pip/requirements.txt" "$PIP_CTX-empty/src/.hermeto-pip/"
if out=$(pip_build "$PIP_CTX-empty" 2>&1); then
  echo "FAIL - control: MarkupSafe built without the prefetched sdists, so the test proves nothing" >&2
  exit 1
fi
echo "ok   - control: without the prefetched sdists the same build fails"
# The bad prefetch's context stays in .ctx, as part 2's does: Hermeto wrote
# it as root, so this user may not remove it.
rm -rf "$BAD_FIXTURE" "$PIP_CTX-empty"
echo "test-hermetic: Python packages build from their sdists, offline"
