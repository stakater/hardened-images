#!/usr/bin/env bash
# The approved list of images for Stakater products (ADR-011):
#
#   scripts/approved.sh lint [<list>] [<in-use file>...]
#       The list follows rules L1-L6, and each in-use file rules U1-U5.
#       With no arguments: approved/images.yaml and approved/in-use/*.yaml.
#   scripts/approved.sh check <reference>...
#       Exits 0 only if every reference is on the list at an approved digest.
#       Says why for each one that is not.
#   scripts/approved.sh newest <name>
#       The entry's repository at its newest approved digest: the one whose
#       highest tag is highest by version and release number (-10 after -9).
#       For a test that deploys the approved build of a peer image; each
#       publish adds a digest, so an entry approves several.
#   scripts/approved.sh report [<in-use file>]
#       What a product runs today, each image with its status, then counts.
#       Report mode: exits 0 whatever the status (it fails only if the files
#       cannot be read). Default: approved/in-use/sco.yaml.
#
# The list is approved/images.yaml, or APPROVED_LIST if set, and the charts
# the factory writes and publishes are in approved/charts.yaml, or
# APPROVED_CHARTS if set (ADR-011 revision 3, story DS.6): lint checks both
# (rules C1-C4 for charts), check and newest answer for an image or a chart.
# Every layer that asks "is this image allowed?" calls this script; none keeps
# its own copy.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/lib.sh
. "$ROOT/scripts/lib.sh"

LIST=${APPROVED_LIST:-$ROOT/approved/images.yaml}
CHARTS_LIST=${APPROVED_CHARTS:-$ROOT/approved/charts.yaml}

die() {
  echo "approved: $*" >&2
  exit 2
}

to_json() { # <yaml file>: print it as JSON, or fail saying so
  [ -f "$1" ] || die "cannot read $1"
  "$ROOT/scripts/yaml-to-json.sh" "$1" 2>/dev/null || die "cannot read $1 (not YAML?)"
}

# The list's rules. Prints one line per broken rule.
lint_list() { # <list json> <repository root, for images/<name>>
  local json=$1 root=$2 out names
  out=$(jq -r '
    def digest: test("^sha256:[a-f0-9]{64}$");
    (.images // []) as $all
    | if ($all | length) == 0 then "L1: the list has no images" else empty end,
      ($all | group_by(.name)[] | select(length > 1) | "L1: \(.[0].name): more than one entry for one job"),
      ($all | group_by(.repository)[] | select(length > 1) | "L2: \(.[0].repository): in more than one entry"),
      ($all[] |
        (.name // "?") as $n | (.repository // "") as $r |
        (if (.name // "") | test("^[a-z0-9][a-z0-9-]*$") | not then "L1: \($n): name must be a lowercase slug" else empty end),
        (if (.purpose // "") == "" then "L1: \($n): no purpose" else empty end),
        (if (.source // "") as $s | ["redhat", "factory", "stakater"] | index($s) | not
           then "L3: \($n): source must be redhat, factory or stakater, got \(.source // "nothing")"
         elif .source == "redhat" and ($r | startswith("registry.access.redhat.com/") | not)
           then "L3: \($n): a redhat entry must be on registry.access.redhat.com, which needs no login (SCO also runs on Kubernetes without a Red Hat account), got \($r)"
         elif .source == "factory" and $r != "ghcr.io/stakater/ubi/\($n)"
           then "L3: \($n): a factory entry must be ghcr.io/stakater/ubi/\($n), got \($r)"
         elif .source == "stakater" and (($r | startswith("ghcr.io/stakater/") | not) or ($r | startswith("ghcr.io/stakater/ubi/")))
           then "L3: \($n): a stakater entry must be under ghcr.io/stakater/ and not ghcr.io/stakater/ubi/, got \($r)"
         else empty end),
        (if ($r | test("^[a-z0-9.-]+\\.[a-z]+(:[0-9]+)?/[a-z0-9._/-]+$") | not)
           then "L6: \($n): repository must name a registry and carry no tag or digest, got \($r)" else empty end),
        (if (.dmap | type) != "object" or (.dmap | length) == 0 then "L4: \($n): no approved digest"
         else (.dmap | to_entries[] |
           (if (.key | digest | not) then "L4: \($n): \(.key) is not sha256:<64 hex>" else empty end),
           (if (.value | type) != "array" then "L4: \($n): the tags of \(.key) must be a list"
            elif (.value | index("latest")) then "L5: \($n): tag latest is not allowed" else empty end))
         end)
      )' <<<"$json")
  # factory entries must be built here
  names=$(jq -r '.images[]? | select(.source == "factory") | .name' <<<"$json")
  for n in $names; do
    [ -d "$root/images/$n" ] || out="${out:+$out
}L3: $n: a factory entry needs images/$n in this repository"
  done
  [ -z "$out" ] || printf '%s\n' "$out"
}

# The charts list's rules (ADR-011 revision 3). Prints one line per broken
# rule. It may be empty: no chart has to be published.
lint_charts() { # <charts json> <repository root, for charts/<name>>
  local json=$1 root=$2 out n
  out=$(jq -r '
    def digest: test("^sha256:[a-f0-9]{64}$");
    if (.charts | type) != "array" then "C1: the charts list must be a list under charts: (it may be empty)"
    else
      (.charts) as $all
      | ($all | group_by(.name)[] | select(length > 1) | "C1: \(.[0].name): more than one entry for one chart"),
        ($all[] |
          (.name // "?") as $n | (.repository // "") as $r |
          (if (.name // "") | test("^[a-z0-9][a-z0-9-]*$") | not then "C1: \($n): name must be a lowercase slug" else empty end),
          (if (.purpose // "") == "" then "C1: \($n): no purpose" else empty end),
          (if .source != "factory" then "C2: \($n): a chart entry is source factory (a chart this repository writes and publishes), got \(.source // "nothing")"
           elif $r != "ghcr.io/stakater/hardened/charts/\($n)" then "C2: \($n): a chart entry must be ghcr.io/stakater/hardened/charts/\($n) (ADR-013), got \($r)"
           else empty end),
          (if (.dmap | type) != "object" or (.dmap | length) == 0 then "C3: \($n): no approved digest"
           else (.dmap | to_entries[] |
             (if (.key | digest | not) then "C3: \($n): \(.key) is not sha256:<64 hex>" else empty end),
             (if (.value | type) != "array" then "C3: \($n): the versions of \(.key) must be a list"
              elif (.value | index("latest")) then "C4: \($n): tag latest is not allowed" else empty end))
           end))
    end' <<<"$json")
  for n in $(jq -r '.charts[]?.name' <<<"$json"); do
    [ -f "$root/charts/$n/chart.yaml" ] || out="${out:+$out
}C2: $n: a chart entry needs charts/$n in this repository"
  done
  [ -z "$out" ] || printf '%s\n' "$out"
}

# Both lists as one JSON object, {images, charts}, for check and newest.
both_json() {
  jq -s '{images: (.[0].images // []), charts: (.[1].charts // [])}' <(to_json "$LIST") <(to_json "$CHARTS_LIST")
}

# An in-use file's rules. Prints one line per broken rule.
lint_in_use() { # <in-use json> <list json>
  jq -r --argjson list "$2" '
    ([$list.images[]?.name]) as $names
    | if (.product // "") == "" then "U1: no product named" else empty end,
      (.images // [])[] |
      (.reference // "?") as $ref |
      (if (.group // "") as $g | ["redhat", "factory", "stakater", "rebuild", "remove", "open"] | index($g) | not
         then "U1: \($ref): group must be redhat, factory, stakater, rebuild, remove or open, got \(.group // "nothing")" else empty end),
      (if (.usedBy // "") == "" then "U1: \($ref): usedBy is missing" else empty end),
      (.target as $t | if $t and ($names | index($t) | not) then "U2: \($ref): target \(.target) is not on the list" else empty end),
      (if (.group == "factory" or .group == "redhat") and ((.target // "") == "")
         then "U3: \($ref): a \(.group) image needs the target it moves to" else empty end),
      (if (.group == "rebuild" or .group == "remove") and ((.tracking // "") == "") then "U4: \($ref): a \(.group) needs tracking (an issue or Jira key)" else empty end),
      (if (.decision // "") == "" then "U5: \($ref): no decision" else empty end)' <<<"$1"
}

# Why a reference is not approved, or nothing if it is.
why_not() { # <reference> <list json>
  local ref=$1 json=$2 name rest repo tag="" digest=""
  name=${ref%%@*}
  [ "$name" != "$ref" ] && digest=${ref#*@}
  rest=${name##*/}
  case "$rest" in
    *:*) tag=${rest##*:} repo=${name%:*} ;;
    *) repo=$name ;;
  esac
  case "${repo%%/*}" in
    *.*) ;;
    *)
      echo "no registry named (a reference must say where it comes from)"
      return
      ;;
  esac
  if [ "$tag" = latest ]; then
    echo "tag latest (approve a digest, not a moving tag)"
    return
  fi
  if [ -z "$digest" ]; then
    echo "not pinned by digest${tag:+ (tag $tag only)}"
    return
  fi
  jq -r --arg repo "$repo" --arg digest "$digest" '
    [.images[]?, .charts[]? | select(.repository == $repo)] as $e
    | if ($e | length) == 0 then "not on the approved list (\($repo))"
      elif ($e[0].dmap | has($digest)) then empty
      else "digest not approved for \($e[0].name) (\($digest))" end' <<<"$json"
}

cmd=${1:-}
[ $# -gt 0 ] && shift
case "$cmd" in
  lint)
    if [ $# -gt 0 ]; then
      LIST=$1
      shift
      set -- "$@"
    else
      set -- "$ROOT"/approved/in-use/*.yaml
      [ -e "$1" ] || set --
    fi
    list_json=$(to_json "$LIST")
    problems=$(lint_list "$list_json" "$ROOT")
    charts_json=$(to_json "$CHARTS_LIST")
    p=$(lint_charts "$charts_json" "$ROOT")
    [ -z "$p" ] || problems="${problems:+$problems
}$(printf '%s\n' "$p" | sed "s|^|$(basename "$CHARTS_LIST"): |")"
    for f in "$@"; do
      use_json=$(to_json "$f")
      p=$(lint_in_use "$use_json" "$list_json")
      [ -z "$p" ] || problems="${problems:+$problems
}$(printf '%s\n' "$p" | sed "s|^|$(basename "$f"): |")"
    done
    if [ -n "$problems" ]; then
      printf '%s\n' "$problems" | sed 's/^/approved: /' >&2
      exit 1
    fi
    echo "approved: $(jq '.images | length' <<<"$list_json") entries on the list, $(jq '.charts | length' <<<"$charts_json") chart(s); $# in-use file(s) checked"
    ;;
  check)
    [ $# -gt 0 ] || die "usage: approved.sh check <reference>..."
    list_json=$(both_json) || die "cannot read the lists"
    bad=0
    for ref in "$@"; do
      reason=$(why_not "$ref" "$list_json")
      if [ -n "$reason" ]; then
        echo "not approved: $ref: $reason" >&2
        bad=1
      else
        echo "approved: $ref"
      fi
    done
    exit "$bad"
    ;;
  newest)
    [ $# -eq 1 ] || die "usage: approved.sh newest <name>"
    list_json=$(both_json) || die "cannot read the lists"
    # An image first: an image and its chart may share a name (ADR-013).
    repo=$(jq -r --arg n "$1" '[.images[]?, .charts[]? | select(.name == $n)][0].repository // empty' <<<"$list_json")
    [ -n "$repo" ] || die "$1 is not on the approved list"
    # One line per tag, "<tag> <digest>", then the highest tag by version sort.
    newest=$(jq -r --arg n "$1" '[.images[]?, .charts[]? | select(.name == $n)][0].dmap | to_entries[] | .key as $d | .value[] | "\(.) \($d)"' <<<"$list_json" |
      sort -V | tail -n 1)
    [ -n "$newest" ] || die "$1 approves no digest"
    echo "$repo@${newest##* }"
    ;;
  report)
    file=${1:-$ROOT/approved/in-use/sco.yaml}
    list_json=$(to_json "$LIST")
    use_json=$(to_json "$file")
    approved=0 change=0 rebuild=0 remove=0 open=0 pending=0
    while IFS=$'\t' read -r ref group target tracking decision; do
      [ "$tracking" = - ] && tracking=""
      if [ -z "$(why_not "$ref" "$list_json")" ]; then
        status=approved line=""
        approved=$((approved + 1))
      else
        case "$group" in
          rebuild)
            status=rebuild line="(${tracking})"
            rebuild=$((rebuild + 1))
            ;;
          remove)
            status=remove line="(${tracking}): $decision"
            remove=$((remove + 1))
            ;;
          open)
            status=open line=": $decision${tracking:+ ($tracking)}"
            open=$((open + 1))
            ;;
          *)
            if [ "$target" = - ]; then
              status=pending line=": no approved entry yet (needs a pinned digest)${tracking:+ ($tracking)}"
              pending=$((pending + 1))
            else
              status=change line="-> $target${tracking:+ ($tracking)}"
              change=$((change + 1))
            fi
            ;;
        esac
      fi
      printf '%-8s %s %s\n' "$status" "$ref" "$line"
    done < <(jq -r '.images[] | [.reference, .group, (.target // "-"), (.tracking // "-"), (.decision // "-")] | @tsv' <<<"$use_json")
    echo
    echo "$(jq -r '.product' <<<"$use_json"): $approved approved, $change to change, $rebuild to rebuild, $remove to remove, $open open${pending:+, $pending pending}" |
      sed 's/, 0 pending$//'
    ;;
  *)
    sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//' >&2
    exit 2
    ;;
esac
