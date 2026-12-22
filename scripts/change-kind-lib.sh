#!/usr/bin/env bash
# What a change does to each image, for scripts/changed-images.sh (what a
# merge publishes) and scripts/pr-images.sh (what a pull request builds, and
# what it only re-tests, story DX.4). One definition, so the two cannot differ:
# an image that a merge would publish is built by its pull request; an image
# whose only changes are its tests is not published, and its pull request
# re-tests the published release instead (docs/planning/dx4-pr-retests-published.md).
#
#   . scripts/change-kind-lib.sh
#   publishing_images <before> <after>
# The image directories the change needs a new release of, one per line. An
# all-zero <before> lists every image.
publishing_images() { # <before> <after>: one image directory per line
  local BEFORE=$1 AFTER=$2 files dir
  if [[ "$BEFORE" =~ ^0+$ ]]; then
    files=$(git ls-tree -r --name-only "$AFTER" -- images/)
  else
    files=$(git diff --name-only "$BEFORE" "$AFTER" -- images/ |
      { grep -Ev '^images/[^/]+/(functional|smoke)/' || true; })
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

  printf '%s\n' "$files" |
    awk -F/ 'NF >= 3 && $1 == "images" { print $1 "/" $2 }' | sort -u |
    while IFS= read -r dir; do
      # Only images that exist at <after>, with a plain slug name.
      [[ "$dir" =~ ^images/[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || continue
      # Only image.yaml changed, and only in its waivers, consumers, parity, charts or comments: not listed.
      if [ "$(printf '%s\n' "$files" | grep "^$dir/")" = "$dir/image.yaml" ] &&
        git cat-file -e "$BEFORE:$dir/image.yaml" 2>/dev/null &&
        [ "$(without_waivers "$BEFORE" "$dir")" = "$(without_waivers "$AFTER" "$dir")" ]; then
        continue
      fi
      # `if`, not `&&`: a missing image must not fail the pipeline.
      if git cat-file -e "$AFTER:$dir/image.yaml" 2>/dev/null; then echo "$dir"; fi
    done
}
