#!/usr/bin/env bash
# Image directories changed between two commits, as a JSON list:
#   scripts/changed-images.sh <before-sha> <after-sha>
#
# Used by the publish workflow so a merge publishes only the images it touched.
# An all-zero <before> (first push of a branch) lists every image. Images that
# no longer exist at <after> are left out. So is an image whose only changes
# are its tests (functional/, smoke/, and test-pins.env, the pins of its test
# fixtures, story DX.6): the pull request built it and ran the
# new tests, and the daily re-test runs them on the published release, so a
# merge need not publish a new release of the same software (T.2, owner's
# decision 2026-12-03). Nor is one whose only change is image.yaml's notes,
# free text that is never built into the image (SA-10730, DX.6).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

BEFORE=${1:?usage: changed-images.sh <before-sha> <after-sha>}
AFTER=${2:?usage: changed-images.sh <before-sha> <after-sha>}
# A decision from a stale checkout is not CI's decision (story Q.1, gate 4).
# shellcheck source=scripts/freshness-lib.sh
. "$(dirname "$0")/freshness-lib.sh"
assert_fresh changed-images.sh

if [[ "$BEFORE" =~ ^0+$ ]]; then
  files=$(git ls-tree -r --name-only "$AFTER" -- images/)
else
  files=$(git diff --name-only "$BEFORE" "$AFTER" -- images/ |
    { grep -Ev '^images/[^/]+/((functional|smoke)/|test-pins\.env$)' || true; })
fi

# image.yaml at <rev> without comments, blank lines, the test waivers
# (test.functionalWaiver, test.openshiftWaiver, chartsWaiver), the consumers,
# what check-parity.sh reads (upstream.image, upstream.noImage, parity) and
# the charts the chart test installs (charts, story T.3): adding or renewing a
# waiver changes what is tested, not the image (owner, 2026-12-04, ADR-007 rev
# 5), so does a parity record or a declared chart, and a consumer says only
# who uses it.
without_waivers() { # <rev> <dir>
  git show "$1:$2/image.yaml" 2>/dev/null | awk '
    /^[[:space:]]*(#|$)/ { next }
    /^  (functionalWaiver|openshiftWaiver):/ { skip = 1; next }
    /^consumers:/ { skip = 2; next }
    /^(parity|charts|chartsWaiver):/ { skip = 3; next }
    skip != 3 && /^  (image|noImage): / { skip = 0; next }
    skip == 1 && /^    / { next }
    skip == 2 && /^ *- / { next }
    skip == 3 && /^ / { next }
    { skip = 0; print }'
}

# Both of the same, parsed with one yq run, equal once notes is deleted: free
# text about the image, never a label (SA-10730, DX.6). Fails if yq cannot run,
# and then the image is listed: unknown means publish, never skip.
# shellcheck source=scripts/lib.sh
same_but_notes() { # <dir>
  { without_waivers "$BEFORE" "$1" && printf '\n---\n' && without_waivers "$AFTER" "$1"; } |
    (. "$(dirname "$0")/lib.sh" && "$ENGINE" run --rm -i "$YQ_IMAGE" ea -o=json -I=0 '[.] | map(del(.notes))') |
    jq -e 'length == 2 and .[0] == .[1]' >/dev/null
}

printf '%s\n' "$files" |
  awk -F/ 'NF >= 3 && $1 == "images" { print $1 "/" $2 }' | sort -u |
  while IFS= read -r dir; do
    # Only images that exist at <after>, with a plain slug name.
    [[ "$dir" =~ ^images/[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || continue
    # Only image.yaml changed, and only in its waivers, consumers, parity, charts, notes or comments: not listed.
    if [ "$(printf '%s\n' "$files" | grep "^$dir/")" = "$dir/image.yaml" ] &&
      git cat-file -e "$BEFORE:$dir/image.yaml" 2>/dev/null &&
      { [ "$(without_waivers "$BEFORE" "$dir")" = "$(without_waivers "$AFTER" "$dir")" ] || same_but_notes "$dir"; }; then
      continue
    fi
    # `if`, not `&&`: a missing image must not fail the pipeline.
    if git cat-file -e "$AFTER:$dir/image.yaml" 2>/dev/null; then echo "$dir"; fi
  done | jq -R . | jq -cs .
