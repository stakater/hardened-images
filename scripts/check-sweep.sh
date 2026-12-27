#!/usr/bin/env bash
# A changed check, old and new, over every image (story Q.1, gate 1):
#   scripts/check-sweep.sh <base> [images/<name>...]
#
# A check that passes its unit cases can still lose a real finding: the
# parity check missed every path ko writes (#492), seen only when it was run
# by hand over every published image. This runs, for each check this branch
# changed since its merge base with <base>, the base's version and this
# checkout's version on the same input, for every image, and compares their
# output line by line:
#   - a line the base printed and this version does not is a LOST finding:
#     the sweep fails, unless the pull request lists it as intended, a line
#     "intended: <text>" in INTENDED (the pull request's body) whose text the
#     lost line contains;
#   - a line only this version prints is NEW: listed for the reviewer.
#   - an image either version could not read or run fails the sweep, never a
#     pass by default; but only after SWEEP_ATTEMPTS tries (default 4), with a
#     growing pause (SWEEP_BACKOFF seconds, default 15, then twice that, ...),
#     because a registry that is busy for a moment (TOOMANYREQUESTS from
#     public.ecr.aws, a timeout) answers a little later (SA-10622). An image
#     that could not run is said to be changed by this pull request or not,
#     so the reader knows whether to fix something or re-run the job.
#
# The checks and their input:
#   check-image.sh   the image's directory (no network);
#   check-labels.sh  the labels of the image's newest published release;
#   check-parity.sh  its newest published release and upstream's image, read
#                    once by this version (PARITY_KEEP) and compared by both
#                    (--compare): a change to how the images are read is not
#                    swept, only how they are compared.
# lib.sh or tools.env changed: all three. An image with no published release
# is skipped for the last two, and said so.
#
# SWEEP_JOBS: how many images at a time (default 3). SWEEP_CHECKS: the checks
# to run, overriding what changed (tests). Writes a summary to
# GITHUB_STEP_SUMMARY when set. .github/workflows/check-sweep.yaml runs it.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

BASE=${1:?usage: check-sweep.sh <base> [images/<name>...]}
shift
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
JOBS=${SWEEP_JOBS:-3}
ATTEMPTS=${SWEEP_ATTEMPTS:-4}
BACKOFF=${SWEEP_BACKOFF:-15}

mb=$(git merge-base "$BASE" HEAD 2>/dev/null) || {
  echo "check-sweep: cannot read the commits $BASE..HEAD (a shallow checkout? fetch-depth 0)" >&2
  exit 1
}

SWEPT=(check-image.sh check-labels.sh check-parity.sh)
if [ -n "${SWEEP_CHECKS:-}" ]; then
  checks=$SWEEP_CHECKS
else
  checks=""
  changed=$(git diff --name-only "$mb" HEAD -- scripts/lib.sh tools.env "${SWEPT[@]/#/scripts/}")
  for c in "${SWEPT[@]}"; do
    if grep -qxE "scripts/$c|scripts/lib\.sh|tools\.env" <<<"$changed"; then checks="$checks $c"; fi
  done
fi
checks=${checks# }
[ -n "$checks" ] || {
  echo "check-sweep: no check changed since $(git rev-parse --short "$mb"): nothing to sweep"
  exit 0
}

if [ "$#" -gt 0 ]; then
  images=("$@")
else
  images=()
  for d in images/*/; do images+=("${d%/}"); done
fi

W=$(mktemp -d "${TMPDIR:-/tmp}/check-sweep.XXXXXX")
cleanup() {
  git -C "$ROOT" worktree remove --force "$W/base" >/dev/null 2>&1 || true
  rm -rf "$W"
}
trap cleanup EXIT
git worktree add -q --detach "$W/base" "$mb"
echo "check-sweep: $checks, base $(git rev-parse --short "$mb") against this checkout, over ${#images[@]} image(s), $JOBS at a time"

# could_not_run <rc> <output file>: the check did not get to a verdict.
could_not_run() {
  [ "$1" -ne 0 ] && [ "$1" -ne 1 ] && return 0
  grep -qiE 'could not (read|run)|cannot read' "$2"
}

# pause <attempt>: waits before attempt <attempt>+1: BACKOFF seconds after the
# first, twice that after the second, and so on.
pause() { sleep $((BACKOFF * (1 << ($1 - 1)))); }

# run_side <out prefix> <cmd...>: runs it, up to ATTEMPTS times while it could
# not run, pausing between; leaves <prefix>.out and <prefix>.rc.
run_side() {
  local p=$1 rc n
  shift
  for ((n = 1; n <= ATTEMPTS; n++)); do
    [ "$n" -eq 1 ] || pause $((n - 1))
    rc=0
    "$@" >"$p.out" 2>&1 || rc=$?
    echo "$rc" >"$p.rc"
    could_not_run "$rc" "$p.out" || return 0
  done
}

# attempts <cmd...>: runs it up to ATTEMPTS times until it succeeds, pausing
# between; its output is that of the last attempt.
attempts() {
  local n
  for ((n = 1; n <= ATTEMPTS; n++)); do
    [ "$n" -eq 1 ] || pause $((n - 1))
    "$@" && return 0
  done
  return 1
}

# read_labels <ref> <out file>: the labels of a published image.
read_labels() { crane config --platform linux/amd64 "$1" 2>/dev/null | jq '.config.Labels // {}' >"$2"; }

# published_ref <image dir>: its newest published release, or nothing.
published_ref() {
  local plan repo version tags tag
  plan=$(ALLOW_STALE=1 "$ROOT/scripts/publish-plan.sh" "$ROOT/$1" 2>/dev/null) || return 1
  repo=$(sed -n 's/^staging_repository=//p' <<<"$plan")
  version=$(sed -n 's/^version=//p' <<<"$plan")
  tags=$(attempts "$ROOT/scripts/list-tags.sh" "$repo") || return 1
  tag=$(printf '%s\n' "$tags" | "$ROOT/scripts/latest-release.sh" "$version")
  [ -z "$tag" ] || echo "$repo:$tag"
}

# job <check> <image dir>: both versions of the check on one image.
job() {
  local check=$1 img=$2 d ref
  d="$W/runs/$check/${img//\//_}"
  mkdir -p "$d"
  case "$check" in
    check-image.sh)
      run_side "$d/base" "$W/base/scripts/check-image.sh" "$ROOT/$img"
      run_side "$d/head" "$ROOT/scripts/check-image.sh" "$ROOT/$img"
      ;;
    check-labels.sh | check-parity.sh)
      # An image new in this pull request has no package yet: nothing to
      # check (SA-10508). GHCR answers "denied" for a package that does not
      # exist as for one it may not read, so "new" is read from the merge
      # base, not from the registry.
      [ -d "$W/base/$img" ] || { echo "new in this pull request, nothing published yet" >"$d/skipped"; return 0; }
      ref=$(published_ref "$img") || { echo "could not read the published releases of $img, after $ATTEMPTS attempts" >"$d/error"; return 0; }
      [ -n "$ref" ] || { echo "no published release" >"$d/skipped"; return 0; }
      if [ "$check" = check-labels.sh ]; then
        if ! { attempts read_labels "$ref" "$d/labels.json" &&
          "$ROOT/scripts/yaml-to-json.sh" "$ROOT/$img/image.yaml" >"$d/image.json"; }; then
          echo "could not read the labels of $ref, after $ATTEMPTS attempts" >"$d/error"
          return 0
        fi
        run_side "$d/base" "$W/base/scripts/check-labels.sh" "$d/labels.json" "$d/image.json"
        run_side "$d/head" "$ROOT/scripts/check-labels.sh" "$d/labels.json" "$d/image.json"
      else
        mkdir -p "$d/read"
        run_side "$d/read" env PARITY_KEEP="$d/read" "$ROOT/scripts/check-parity.sh" "$ref" "$ROOT/$img"
        if [ ! -f "$d/read/ours/files.txt" ]; then
          # no upstream image (noImage), or it could not be read: the check's
          # own verdict is the result, the same for both versions
          could_not_run "$(cat "$d/read.rc")" "$d/read.out" && { cp "$d/read.out" "$d/error"; return 0; }
          cp "$d/read.out" "$d/base.out" && cp "$d/read.out" "$d/head.out"
          cp "$d/read.rc" "$d/base.rc" && cp "$d/read.rc" "$d/head.rc"
          return 0
        fi
        run_side "$d/base" "$W/base/scripts/check-parity.sh" --compare "$d/read"
        run_side "$d/head" "$ROOT/scripts/check-parity.sh" --compare "$d/read"
      fi
      ;;
    *) echo "unknown check $check" >"$d/error" ;;
  esac
}
export -f job run_side could_not_run published_ref pause attempts read_labels
export W ROOT ATTEMPTS BACKOFF

. "$ROOT/scripts/lib.sh"
export -f crane 2>/dev/null || true
export ENGINE CRANE_IMAGE YQ_IMAGE 2>/dev/null || true

# Warm the pinned tool images once, before any check runs. run_side captures
# stdout and stderr together, and a container engine writes its pull progress
# there, so whichever side runs first would carry dozens of "Pulling fs layer"
# lines in its output - and every one of them counts as a finding the other side
# "lost". Seen on 2026-12-21: 71 such lines for the first image checked, against
# one real lost finding. Warming the images is not a weaker check: it removes
# output that was never a finding.
for t in "${YQ_IMAGE:-}" "${CRANE_IMAGE:-}"; do
  [ -n "$t" ] || continue
  "${ENGINE:-docker}" image inspect "$t" >/dev/null 2>&1 ||
    "${ENGINE:-docker}" pull -q "$t" >/dev/null 2>&1 || true
done

for c in $checks; do
  # shellcheck disable=SC2016 # expanded by the bash that xargs starts
  printf '%s\n' "${images[@]}" | xargs -P "$JOBS" -I{} bash -c 'job "$1" "$2"' _ "$c" {}
done

# findings <file>: what a check printed, without the container engine's pull
# progress, which one side prints and the other, with the image cached, does
# not (SA-10509).
PULL_NOISE='^(Unable to find image .* locally|[0-9a-f]{12}: (Pulling fs layer|Waiting|Verifying Checksum|Download complete|Pull complete|Already exists|Downloading|Extracting).*|[^ ]+: Pulling from .*|Digest: sha256:[0-9a-f]+|Status: (Downloaded newer image|Image is up to date) for .*|Trying to pull .*|Getting image source signatures|Copying (blob|config) .*|Writing manifest to image destination|Storing signatures)$'
findings() { sed 's/[[:space:]]*$//' "$1" | grep -vE "$PULL_NOISE" | sort -u || true; }

# Compare, and report.
intended=$(sed -n 's/^[[:space:]]*intended:[[:space:]]*//p' <<<"${INTENDED:-}" | sed 's/[[:space:]]*$//')
# the images this pull request changes, to say whether one that could not run
# is one of them
touched=$(git diff --name-only "$mb" HEAD -- images/ | cut -d/ -f1-2 | sort -u)
lost=0 cnr=0 report="" cnr_changed="" cnr_unchanged=""
for c in $checks; do
  for img in "${images[@]}"; do
    d="$W/runs/$c/${img//\//_}"
    if [ -f "$d/skipped" ]; then
      report="$report"$'\n'"- $c $img: skipped, $(cat "$d/skipped")"
      continue
    fi
    if [ -f "$d/error" ] || could_not_run "$(cat "$d/base.rc" 2>/dev/null || echo 9)" "$d/base.out" ||
      could_not_run "$(cat "$d/head.rc" 2>/dev/null || echo 9)" "$d/head.out"; then
      cnr=$((cnr + 1))
      why=$(cat "$d/error" "$d/head.out" "$d/base.out" 2>/dev/null | grep -iE 'could not|cannot|exit' | head -2 | tr '\n' ' ' || true)
      if grep -qxF "$img" <<<"$touched"; then
        whose="changed by this pull request"
        cnr_changed="$cnr_changed $img"
      else
        whose="not changed by this pull request"
        cnr_unchanged="$cnr_unchanged $img"
      fi
      report="$report"$'\n'"- **could not run** $c on $img, after $ATTEMPTS attempts ($whose): $why"
      continue
    fi
    while IFS= read -r l; do
      [ -n "$l" ] || continue
      ok=""
      while IFS= read -r t; do
        [ -n "$t" ] && [[ "$l" == *"$t"* ]] && ok=1
      done <<<"$intended"
      if [ -n "$ok" ]; then
        report="$report"$'\n'"- $c $img: lost, intended: $l"
      else
        lost=$((lost + 1))
        report="$report"$'\n'"- **$c $img: lost**: $l"
      fi
    done < <(comm -23 <(findings "$d/base.out") <(findings "$d/head.out"))
    while IFS= read -r l; do
      [ -n "$l" ] && report="$report"$'\n'"- $c $img: new: $l"
    done < <(comm -13 <(findings "$d/base.out") <(findings "$d/head.out"))
  done
done

summary="### Check sweep: $checks over ${#images[@]} image(s)
$lost lost finding(s) not listed as intended, $cnr image(s) that could not be checked.${report:-
No difference: every image gives the same findings, old and new.}"
echo "$summary"
[ -z "${GITHUB_STEP_SUMMARY:-}" ] || echo "$summary" >>"$GITHUB_STEP_SUMMARY"
if [ "$cnr" -gt 0 ]; then
  echo "check-sweep: $cnr image(s) could not run, after $ATTEMPTS attempts each; a sweep that cannot run fails" >&2
  [ -z "$cnr_unchanged" ] || echo "check-sweep: not changed by this pull request:$cnr_unchanged. Most often their registry was busy (a rate limit or a timeout): re-run the job; if it fails again, the registry or the image's published release is the problem, not this pull request" >&2
  [ -z "$cnr_changed" ] || echo "check-sweep: changed by this pull request:$cnr_changed. Look at the output above for why the check could not read or run it" >&2
fi
[ "$lost" -eq 0 ] || echo "check-sweep: $lost finding(s) lost: if intended, list each in the pull request as 'intended: <text>'" >&2
[ "$lost" -eq 0 ] && [ "$cnr" -eq 0 ]
