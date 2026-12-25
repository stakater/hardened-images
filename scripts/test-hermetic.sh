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
