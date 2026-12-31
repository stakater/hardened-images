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
      { grep -Ev '^images/[^/]+/((functional|smoke|charts)/|test-pins\.env$)' || true; })
  fi

  # image.yaml at <before> and at <after>, parsed with one yq run, equal once
  # these are deleted by their paths: the test waivers (test.functionalWaiver,
  # test.openshiftWaiver, chartsWaiver), the consumers, what check-parity.sh
  # reads (upstream.image, upstream.noImage, parity), the charts the chart test
  # installs (charts, story T.3), notes, and the redhat: block, which never
  # reached the image and which ADR-002 rev 27 removes from every image.yaml
  # (story DS.5; check-image rule 13 refuses it). Adding or renewing a waiver changes
  # what is tested, not the image (owner, 2026-12-04, ADR-007 rev 5), so does a
  # parity record or a declared chart; a consumer says only who uses it, and
  # notes is free text about the image, never a label (SA-10730, DX.6).
  # Comments and layout are not compared. Deleted by path, not by stripping
  # lines: a value over several lines left text that was not YAML (SA-10767).
  # Fails if yq cannot run or a file does not parse, and then the image is
  # listed: unknown means publish, never skip.
  local NOT_THE_IMAGE='del(.test.functionalWaiver, .test.openshiftWaiver, .chartsWaiver, .consumers, .upstream.image, .upstream.noImage, .parity, .charts, .notes, .redhat)'
  local here
  here=$(dirname "${BASH_SOURCE[0]}")
  # shellcheck source=scripts/lib.sh
  same_image() { # <dir>
    { git show "$BEFORE:$1/image.yaml" 2>/dev/null && printf '\n---\n' && git show "$AFTER:$1/image.yaml" 2>/dev/null; } |
      (. "$here/lib.sh" && "$ENGINE" run --rm -i "$YQ_IMAGE" ea -o=json -I=0 "[.] | map($NOT_THE_IMAGE)") |
      jq -e 'length == 2 and .[0] == .[1]' >/dev/null
  }

  printf '%s\n' "$files" |
    awk -F/ 'NF >= 3 && $1 == "images" { print $1 "/" $2 }' | sort -u |
    while IFS= read -r dir; do
      # Only images that exist at <after>, with a plain slug name.
      [[ "$dir" =~ ^images/[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || continue
      # Only image.yaml changed, and only in its waivers, consumers, parity, charts, notes, redhat: block or comments: not listed.
      if [ "$(printf '%s\n' "$files" | grep "^$dir/")" = "$dir/image.yaml" ] &&
        git cat-file -e "$BEFORE:$dir/image.yaml" 2>/dev/null &&
        same_image "$dir"; then
        continue
      fi
      # `if`, not `&&`: a missing image must not fail the pipeline.
      if git cat-file -e "$AFTER:$dir/image.yaml" 2>/dev/null; then echo "$dir"; fi
    done
}
