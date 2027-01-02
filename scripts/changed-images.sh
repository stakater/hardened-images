#!/usr/bin/env bash
# Image directories changed between two commits, as a JSON list:
#   scripts/changed-images.sh <before-sha> <after-sha>
#
# Used by the publish workflow so a merge publishes only the images it touched.
# An all-zero <before> (first push of a branch) lists every image. Images that
# no longer exist at <after> are left out. So is an image whose only changes
# are its tests (functional/, smoke/, and test-pins.env, the pins of its test
# fixtures, story DX.6): the pull request ran the new tests on the published
# release (DX.4), and the daily re-test runs them on the published release, so a
# merge need not publish a new release of the same software (T.2, owner's
# decision 2026-12-03). Nor is one whose only change is image.yaml's notes,
# free text that is never built into the image (SA-10730, DX.6), or whose
# only change is its redhat: block, which ADR-002 rev 27 removes (story DS.5).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

BEFORE=${1:?usage: changed-images.sh <before-sha> <after-sha>}
AFTER=${2:?usage: changed-images.sh <before-sha> <after-sha>}
# A decision from a stale checkout is not CI's decision (story Q.1, gate 4).
# shellcheck source=scripts/freshness-lib.sh
. "$(dirname "$0")/freshness-lib.sh"
assert_fresh changed-images.sh

# shellcheck source=scripts/change-kind-lib.sh
. "$(dirname "$0")/change-kind-lib.sh"
publishing_images "$BEFORE" "$AFTER" | jq -R . | jq -cs .
