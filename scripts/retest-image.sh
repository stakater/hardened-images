#!/usr/bin/env bash
# Test the newest published release of an image again, without rebuilding it:
#   scripts/retest-image.sh images/<name> <output-dir>
#
# Looks up the newest release of the image's current upstream version on
# GHCR, pulls exactly that, and runs the smoke test and the functional test on
# it, on a throwaway kind cluster, the way a pull request does for a fresh
# build (ADR-010 layer 7; copied from Konflux's periodic integration tests and
# Hummingbird's IMAGE_URL= mode, docs/references.md section 10).
#
# Writes <output-dir>/test.log and platform.json (and the pinned source to <output-dir>/src,
# for tests that install upstream's chart) and prints key=value lines: published, tag,
# ref, digest, result (passed, failed, or infrastructure with its cause: an
# outside outage on two tries, SA-10522); or, on OpenShift for an image with
# test.openshiftWaiver, only waived=<reason>. Exits 0 whether the test passes or
# fails; it fails only if it could not look. The caller decides what a failed
# test means.
#
# RETEST_TIMEOUT (seconds, default 1200): a smoke test still running then is
# stopped (scripts/lib.sh run_with_limit), so that its own failure dump and
# cleanup run, and the result is failed (story P.2f). When the result is not
# passed, the last 200 lines of test.log go to stderr, so the job's log shows
# why without opening an artifact.
#
# For tests/run.sh only: RETEST_REF=<repo>:<tag>@<digest> names the release,
# skipping the registry lookup, the pull and the source fetch; RETEST_SMOKE is
# run instead of the smoke test, with the same arguments.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd)

DIR=${1:?usage: retest-image.sh images/<name> <output-dir>}
OUT=${2:?usage: retest-image.sh images/<name> <output-dir>}
DIR=$(cd "${DIR%/}" && pwd)
# Its own test-fixture pins (images/<name>/test-pins.env, story DX.6).
load_image_pins "$DIR"
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)

# test.openshiftWaiver (ADR-007 rev 6, check-image rule 25): this image
# cannot be tested on the OpenShift cluster. Say why and nothing else: no
# run, no record, no issue, and never a pass.
if [ "${RETEST_PLATFORM:-kind}" = openshift ]; then
  reason=$("$ROOT/scripts/yaml-to-json.sh" "$DIR/image.yaml" | jq -r '.test.openshiftWaiver.reason // empty')
  if [ -n "$reason" ]; then
    echo "waived=$reason"
    exit 0
  fi
fi

if [ -n "${RETEST_REF:-}" ]; then
  ref=${RETEST_REF%@*}
  digest=${RETEST_REF##*@}
  tag=${ref##*:}
else
  plan=$("$ROOT/scripts/publish-plan.sh" "$DIR")
  repo=$(printf '%s\n' "$plan" | sed -n 's/^staging_repository=//p')
  version=$(printf '%s\n' "$plan" | sed -n 's/^version=//p')
  tags=$("$ROOT/scripts/list-tags.sh" "$repo")
  tag=$(printf '%s\n' "$tags" | "$ROOT/scripts/latest-release.sh" "$version")
  if [ -z "$tag" ]; then
    echo "published=false"
    echo "retest-image: no release of $version is published at $repo" >&2
    exit 0
  fi
  ref="$repo:$tag"

  "$ENGINE" pull --platform linux/amd64 "$ref" >&2 || {
    echo "retest-image: could not pull $ref" >&2
    exit 1
  }
  digest=$("$ENGINE" image inspect "$ref" --format '{{ index .RepoDigests 0 }}' 2>/dev/null | sed 's/.*@//')

  # Some smoke tests install upstream's own chart, taken from the pinned source.
  # A build leaves that source behind; a re-test has no build, so fetch it. This
  # also checks again that the upstream tag still points at the pinned commit.
  "$ROOT/scripts/fetch-source.sh" "$DIR" "$OUT/src" >&2 || {
    echo "retest-image: could not fetch the pinned source of $(basename "$DIR")" >&2
    exit 1
  }
fi

echo "published=true"
echo "tag=$tag"
echo "ref=$ref"
echo "digest=$digest"
# RETEST_PLATFORM=openshift: level 2, on the OpenShift cluster kubectl points
# at, by digest (scripts/smoke-openshift.sh); otherwise a throwaway kind cluster.
if [ "${RETEST_PLATFORM:-kind}" = openshift ]; then
  smoke=("$ROOT/scripts/smoke-openshift.sh" "${ref%:*}@$digest" "$DIR")
else
  smoke=("$ROOT/scripts/smoke-kind.sh" "$ref" "$DIR")
fi
[ -z "${RETEST_SMOKE:-}" ] || smoke[0]=$RETEST_SMOKE
run_test() {
  run_with_limit "${RETEST_TIMEOUT:-1200}" env SMOKE_SOURCE="$OUT/src" SMOKE_PLATFORM_OUT="$OUT/platform.json" \
    SMOKE_CLUSTER="retest-$(basename "$DIR")" "${smoke[@]}" >"$OUT/test.log" 2>&1
}
# An outside outage (a registry's or signature server's 5xx, rate limiting, a
# timeout: scripts/test-infra-cause.sh) is not the image failing (SA-10522):
# try once more after RETEST_INFRA_WAIT seconds (default 300); if the outage
# is still there, the result is "infrastructure", with its cause.
if run_test; then
  echo "result=passed"
  tail -n 30 "$OUT/test.log" >&2
elif cause=$("$ROOT/scripts/test-infra-cause.sh" "$OUT/test.log") && [ -n "$cause" ]; then
  echo "retest-image: not the image: an outside outage ($cause); once more in ${RETEST_INFRA_WAIT:-300} s" >&2
  cp "$OUT/test.log" "$OUT/test-first.log"
  sleep "${RETEST_INFRA_WAIT:-300}"
  if run_test; then
    echo "result=passed"
    echo "retried=$cause"
    tail -n 30 "$OUT/test.log" >&2
  elif cause2=$("$ROOT/scripts/test-infra-cause.sh" "$OUT/test.log") && [ -n "$cause2" ]; then
    echo "result=infrastructure"
    echo "cause=$cause2"
    tail -n 60 "$OUT/test.log" >&2
  else
    echo "result=failed"
    tail -n 200 "$OUT/test.log" >&2
  fi
else
  echo "result=failed"
  tail -n 200 "$OUT/test.log" >&2
fi
