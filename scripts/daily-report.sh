#!/usr/bin/env bash
# The daily re-test in one Slack message (story N.2, docs/planning/n2-daily-report.md):
#   scripts/daily-report.sh [--print] <records-dir> <image>...
#
# <records-dir> holds this run's records, <image>/<run>/ as scripts/test-record.sh
# writes them (a run ending in -openshift is the OpenShift one). <image>... are
# the images the run tested. For each image and platform it takes the newest
# record: passed, or failed at a stage (STAGE_JQ in lib.sh). An image with no
# record on a platform is: waived (OpenShift, test.openshiftWaiver in its
# image.yaml, with the reason); not published (its job succeeded without a
# record); otherwise "no result", which is a failure of the report.
#
# The message: the date, how many images, the platform versions from the
# records, counts per platform, the waivers by reason, one line per failure
# with its stage, its issue and its log, a link to the run and to the daily
# page. Any failure, or results that cannot be read, makes it red and adds
# SLACK_FAILURE_MENTION (a repository variable, e.g. <!subteam^ID>) if set.
# It never says "no failures" unless every image's records were read.
#
# --print writes the message (Slack JSON) and sends nothing. Otherwise it is
# sent with scripts/notify-slack.sh --payload, to SLACK_WEBHOOK_URL; with no
# webhook it says so and exits 0.
#
# Environment: DAILY_JOBS (optional): the run's jobs from the GitHub API, one
# JSON object per line ({name, conclusion, html_url}), for log links and for
# telling "not published" from "no result". DAILY_IMAGES_DIR (default
# images/), DAILY_DATE (default today, UTC), NOTIFY_SITE, GITHUB_SERVER_URL,
# GITHUB_REPOSITORY, GITHUB_RUN_ID.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd)

print=false
if [ "${1:-}" = "--print" ]; then
  print=true
  shift
fi
RECORDS=${1:?usage: daily-report.sh [--print] <records-dir> <image>...}
shift
IMAGES_DIR=${DAILY_IMAGES_DIR:-$ROOT/images}
DATE=${DAILY_DATE:-$(date -u +%Y-%m-%d)}
SITE=${NOTIFY_SITE:-https://stakater.github.io/hardened-images}
SERVER=${GITHUB_SERVER_URL:-https://github.com}
REPO=${GITHUB_REPOSITORY:-stakater/hardened-images}
run=""
[ -z "${GITHUB_RUN_ID:-}" ] || run="$SERVER/$REPO/actions/runs/$GITHUB_RUN_ID"
MENTION=$(printf '%s' "${SLACK_FAILURE_MENTION:-}" | tr -d '[:space:]')

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
echo '[]' >"$work/empty.json"
jobs="$work/jobs.json"
if [ -n "${DAILY_JOBS:-}" ] && [ -s "$DAILY_JOBS" ] && jq -cs '[.[] | objects]' "$DAILY_JOBS" >"$jobs" 2>/dev/null; then :; else echo '[]' >"$jobs"; fi

unreadable=""
[ $# -gt 0 ] || unreadable="no list of images was given"
[ -n "$unreadable" ] || [ -d "$RECORDS" ] || unreadable="no records were found"

: >"$work/rows.jsonl"
if [ -z "$unreadable" ]; then
  for name in "$@"; do
    [[ "$name" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || {
      echo "daily-report: '$name' is not an image name" >&2
      exit 1
    }
    for platform in kind openshift; do
      job="images/$name"
      [ "$platform" = kind ] || job="on OpenShift (images/$name)"
      rec=""
      for r in "$RECORDS/$name"/*/; do # oldest first: the newest is kept
        [ -d "$r" ] || continue
        case "$(basename "$r")" in *-openshift) p=openshift ;; *) p=kind ;; esac
        [ "$p" != "$platform" ] || rec=$r
      done
      if [ -n "$rec" ]; then
        cases="${rec}cases.json"
        [ -f "$cases" ] || cases="$work/empty.json"
        jq -cn --arg image "$name" --arg platform "$platform" --arg job "$job" --slurpfile jobs "$jobs" \
          --slurpfile s "${rec}started.json" --slurpfile f "${rec}finished.json" --slurpfile c "$cases" "$STAGE_JQ"'
          ($f[0] | if type == "object" then . else error("no finished.json") end) as $fin
          | { image: $image, platform: $platform,
              status: (if $fin.passed == true then "passed" elif $fin.result == "ERROR" then "not tested" else "failed" end),
              stage: (if $fin.passed == true or $fin.result == "ERROR" then null else ($c[0] | stage) end),
              why: (if $fin.result == "ERROR" then (($fin.metadata // {})["infra-cause"] // "an outside outage") else null end),
              version: (($fin.metadata // {}) | platform_text),
              log: ([$jobs[0][] | select(.name == $job) | .html_url // empty][0] // $s[0].url // null) }' \
          >>"$work/rows.jsonl" 2>/dev/null || {
          unreadable="a record could not be read"
          jq -cn --arg image "$name" --arg platform "$platform" \
            '{image: $image, platform: $platform, status: "no result", why: "its record could not be read"}' >>"$work/rows.jsonl"
        }
        continue
      fi
      reason=""
      if [ "$platform" = openshift ]; then
        reason=$("$ROOT/scripts/yaml-to-json.sh" "$IMAGES_DIR/$name/image.yaml" 2>/dev/null |
          jq -r '.test.openshiftWaiver.reason // empty' 2>/dev/null) || reason=""
      fi
      jq -cn --arg image "$name" --arg platform "$platform" --arg job "$job" --arg reason "$reason" --slurpfile jobs "$jobs" '
        ([$jobs[0][] | select(.name == $job)][0] // {}) as $j
        | { image: $image, platform: $platform }
        + if $reason != "" then { status: "waived", why: $reason }
          elif $j.conclusion == "success" then { status: "not published" }
          else { status: "no result", why: (if $j.conclusion then "the job ended \($j.conclusion) without a record" else "no record" end),
                 log: ($j.html_url // null) } end' >>"$work/rows.jsonl"
    done
  done
fi

payload=$(jq -cn --slurpfile r "$work/rows.jsonl" --arg date "$DATE" --argjson n $# --arg unreadable "$unreadable" \
  --arg mention "$MENTION" --arg run "$run" --arg page "$SITE/daily.html" --arg server "$SERVER" --arg repo "$REPO" "$STAGE_JQ"'
  def esc: gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;");
  def pname: { kind: "kind", openshift: "OpenShift" }[.];
  def count($s): [ .[] | select(.status == $s) ] | length;
  $r as $rows
  | ($rows | count("failed")) as $failed
  | ($rows | count("no result")) as $none
  | ($rows | count("not tested")) as $untested
  | ($unreadable != "" or $failed > 0 or $none > 0 or $untested > 0) as $red
  | (if $unreadable != "" then ":warning: *Daily test report \($date): results could not be read* (\($unreadable)), \($n) images"
     elif $red then ":red_circle: *Daily test report \($date): \($failed) failed\(if $untested > 0 then ", \($untested) not tested (outside outage)" else "" end)\(if $none > 0 then ", \($none) without a result" else "" end), \($n) images*"
     else ":large_green_circle: *Daily test report \($date): no failures, \($n) images*" end) as $head
  | ([ $rows[] | .version // empty ] | unique) as $versions
  | [ ((if $red and $mention != "" then $mention + " " else "" end) + $head),
      (if ($versions | length) > 0 then $versions | join(" · ") else empty end),
      ([ "kind", "openshift" ] | map(. as $p | [ $rows[] | select(.platform == $p) ] as $x
          | select(($x | length) > 0)
          | ($p | pname) + ": " + ([ "\($x | count("passed")) passed",
              (if ($x | count("failed")) > 0 then "\($x | count("failed")) failed" else empty end),
              (if ($x | count("not tested")) > 0 then "\($x | count("not tested")) not tested" else empty end),
              (($x | count("waived")) + ($x | count("not published"))) as $nr | (if $nr > 0 then "\($nr) not run" else empty end),
              (if ($x | count("no result")) > 0 then "\($x | count("no result")) without a result" else empty end) ] | join(", ")))
        | if length > 0 then join(" · ") else empty end),
      ($rows[] | select(.status == "failed")
        | "• *\(.image)* on \(.platform | pname) failed at *\(.stage)* · <\(issue_url($server; $repo; .image; .platform))|issue>"
          + (if .log then " · <\(.log)|log>" else "" end)),
      ($rows[] | select(.status == "not tested")
        | "• *\(.image)* on \(.platform | pname): not tested, an outside outage: \(.why | esc)" + (if .log then " · <\(.log)|log>" else "" end)),
      ($rows[] | select(.status == "no result")
        | "• *\(.image)* on \(.platform | pname): no result (\(.why | esc))" + (if .log then " · <\(.log)|log>" else "" end)),
      ($rows | map(select(.status == "waived")) | group_by([.platform, .why])[]
        | "Not run on \(.[0].platform | pname) (waived): \(.[0].why | esc): \(map(.image) | join(", "))"),
      ($rows | map(select(.status == "not published")) | group_by(.platform)[]
        | "Not run on \(.[0].platform | pname): no published release: \(map(.image) | join(", "))"),
      ((if $run != "" then "<\($run)|Run> · " else "" end) + "<\($page)|Daily results page>") ]
  | { text: join("\n") }')

if [ "$print" = true ]; then
  printf '%s\n' "$payload"
  exit 0
fi
printf '%s\n' "$payload" | jq -r .text
printf '%s' "$payload" >"$work/payload.json"
rc=0
"$ROOT/scripts/notify-slack.sh" --payload "$work/payload.json" || rc=$?
if [ "$rc" = 3 ]; then
  echo "daily-report: not sent (no webhook); the message is above."
  exit 0
fi
exit "$rc"
