#!/usr/bin/env bash
# The catalogue site's data (story S.1, ADR-002 rev 12):
#   scripts/site-data.sh <out-dir>
#
# Writes <out-dir>/catalog.json: every image, public or private, with what the
# site shows about it, and the products it is grouped into (story S.2).
# Nothing on the site is typed in by hand except site/external.json and
# site/products.json (which images are one product, its name and category);
# everything else is read here, at generation time, from:
#   - images/<name>/ (image.yaml, Containerfile, the tests) and stacks/
#   - the registry: its releases and their digests (scripts/list-tags.sh, crane)
#   - GitHub: whether each release's build provenance verifies
#     (gh attestation verify), and the daily re-scan's open issue, if any
#   - Red Hat's public catalogue: whether the image is listed there
#   - for each image used from elsewhere (site/external.json): the same scan
#     as for ours, below
#   - the newest release itself: its container configuration and size (crane),
#     its signature and its signed SBOMs (cosign), and a scan of it for
#     vulnerabilities of every severity with both of the build gate's scanners
#     (trivy and grype, merged the way the gate decides: see scan_release), all
#     with the pinned tools
#   - images/<name>/vex.openvex.json, if any: the image's CVE exceptions
#     (ADR-008 decision 6), so a release that ships an accepted vulnerability
#     says so
#
#   - the test history (branch test-history, T.2 step 6): every recorded
#     publish and re-test run, with its platform and cases
#   - each listed release's labels (crane) and this checkout's history
#     (SITE_GIT_DIR, default the repository): what changed in it against the
#     release before (S.1 extension, Jira SA-10290)
#
#   - charts/<name>/ (chart.yaml, the ledger, and chart/Chart.yaml, the
#     wrapper; ADR-012 rev 4, rule 21): the Helm charts the factory builds, and
#     each image's charts: list, for the chart test that installs each one
#     (rule 23). A chart is private, as the packages are (owner, 2026-12-23;
#     ADR-002 rev 23): no address or pull reference of it is carried.
#
# Also writes <out-dir>/daily.json (the daily page, story N.2: the daily
# re-tests of the last 30 days) and <out-dir>/details/<name>.json (configuration, SBOM packages, scan
# findings, test history) and <out-dir>/sbom/<name>.<kind>.spdx.json (the signed SBOMs, for
# download).
#
# Every image is listed, public or private (ADR-002 rev 24): the site is the
# product catalogue, browsable and searchable, with each image's evidence.
# Each carries its visibility, and since 2026-12-31 that is private for every
# image (the owner made every GHCR package private; story S.2): an image.yaml
# that still declares staging.visibility public, until DS.3 removes the line,
# is private here too. A private image carries no registry address
# ("repository" null), and the pages say it is available to customers
# through Stakater, so nothing on the site pulls a private image without
# credentials. Its releases, scans and signatures are still read, with the
# workflow's registry login. A site with no image at all fails.
# Where a source cannot be read the value is "unknown". It is never the
# favourable answer: nothing is "verified" or "listed" unless it was seen.
#
# SITE_OFFLINE=1 skips the registry, GitHub and Red Hat (the unit tests).
# SITE_IMAGES_DIR, SITE_STACKS_DIR, SITE_CHARTS_DIR, SITE_EXTERNAL, SITE_PRODUCTS point at other inputs;
# SITE_HISTORY_DIR at a checkout of the history branch (read even offline).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd)

OUT=${1:?usage: site-data.sh <out-dir>}
IMAGES=${SITE_IMAGES_DIR:-$ROOT/images}
STACKS=${SITE_STACKS_DIR:-$ROOT/stacks}
CHARTS=${SITE_CHARTS_DIR:-$ROOT/charts}
EXTERNAL=${SITE_EXTERNAL:-$ROOT/site/external.json}
PREFIX=${SITE_REGISTRY_PREFIX:-ghcr.io/stakater/ubi}
REPO=${SITE_REPO:-stakater/hardened-images}
SIGNER="$REPO/.github/workflows/build-certify.yaml"
# The repository was called stakater/certified-images until 2026-12-01. Every
# release signed before then names that repository in its signature, and is
# never signed again (a release is never changed), so both names are accepted.
OLD_REPO=${SITE_OLD_REPO:-stakater/certified-images}
OLD_SIGNER="$OLD_REPO/.github/workflows/build-certify.yaml"
PLACEHOLDER=TODO-PARTNER-CONNECT-COMPONENT-ID
MAX_RELEASES=${SITE_MAX_RELEASES:-12}
# Who must have signed: this repository's pipeline, on main.
SIGNER_RE="^https://github.com/($REPO|$OLD_REPO)/\\.github/workflows/build-certify\\.yaml@refs/heads/main\$"
ISSUER=https://token.actions.githubusercontent.com
TRIVY_CACHE=${SITE_TRIVY_CACHE:-$ROOT/.ctx/.site-trivy-cache}
GRYPE_CACHE=${SITE_GRYPE_CACHE:-$ROOT/.ctx/.site-grype-cache}
offline=false
[ -z "${SITE_OFFLINE:-}" ] || offline=true

die() {
  echo "site-data: $*" >&2
  exit 1
}
[ -d "$IMAGES" ] || die "no image directory at $IMAGES"
[ -f "$EXTERNAL" ] || die "missing $EXTERNAL"
jq -e 'type == "array"' "$EXTERNAL" >/dev/null || die "$EXTERNAL must be a JSON array"
mkdir -p "$OUT/details" "$OUT/sbom"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

have_gh=false
if [ "$offline" = false ] && command -v gh >/dev/null; then have_gh=true; fi

# stacks_of <image>: the stacks that list it, as a JSON array
stacks_of() {
  local image=$1 sdir names=""
  for sdir in "$STACKS"/*/; do
    [ -f "${sdir}images" ] || continue
    if grep -v '^[[:space:]]*#' "${sdir}images" | tr -d '[:blank:]' | grep -qx -- "$image"; then
      names="$names$(basename "$sdir")"$'\n'
    fi
  done
  printf '%s' "$names" | jq -R . | jq -cs .
}

# functional_text <dir>: what the image's functional test says it proves: the
# comment block at the top of functional/test.sh, without its first paragraph
# (which says where the test is run from, not what it proves). If the block
# has only one paragraph, that one is used.
functional_text() {
  local f="$1/functional/test.sh" block rest
  [ -f "$f" ] || return 0
  block=$(sed -n '2,/^[^#]/p' "$f" | sed -n 's/^# \{0,1\}//p')
  rest=$(printf '%s\n' "$block" | awk 'seen { print } /^[[:space:]]*$/ { seen = 1 }')
  if [ -n "$rest" ]; then printf '%s\n' "$rest"; else printf '%s\n' "$block"; fi
}

# redhat_status <name> <component id>: JSON {status, address?}
redhat_status() {
  local name=$1 id=$2 code body
  if [ -z "$id" ] || [ "$id" = "$PLACEHOLDER" ]; then
    echo '{"status":"not-submitted"}'
    return
  fi
  if [ "$offline" = true ]; then
    echo '{"status":"unknown"}'
    return
  fi
  body="$work/rh.json"
  code=$(curl -s --max-time 30 -o "$body" -w '%{http_code}' \
    "https://catalog.redhat.com/api/containers/v1/repositories/registry/registry.connect.redhat.com/repository/stakater/$name" || true)
  if [ "$code" = "200" ] && jq -e '.published == true' "$body" >/dev/null 2>&1; then
    jq -cn --arg a "registry.connect.redhat.com/stakater/$name" '{status: "listed", address: $a}'
  elif [ "$code" = "404" ] || { [ "$code" = "200" ] && jq -e '.published == false' "$body" >/dev/null 2>&1; }; then
    echo '{"status":"not-listed"}'
  else
    echo '{"status":"unknown"}'
  fi
}

# releases <repository>: JSON array, newest first, of {tag, digest, provenance}
releases() {
  local repo=$1 tags tag digest prov labels
  if [ "$offline" = true ]; then
    echo '[]'
    return
  fi
  tags=$("$ROOT/scripts/list-tags.sh" "$repo" 2>/dev/null) || die "could not list the tags of $repo"
  : >"$work/releases.jsonl"
  # A release tag is <upstream version>-<release number>. Newest first, in the
  # order latest-release.sh keeps (and tests/run.sh checks, snapshots included).
  for tag in $(printf '%s\n' "$tags" | "$ROOT/scripts/latest-release.sh" --newest-first | sed -n "1,${MAX_RELEASES}p"); do
    digest=$(crane digest "$repo:$tag" 2>/dev/null | tail -n 1) || digest=""
    [[ "$digest" =~ ^sha256:[a-f0-9]{64}$ ]] || die "could not read the digest of $repo:$tag"
    prov=unknown
    if [ "$have_gh" = true ]; then
      if gh attestation verify "oci://$repo@$digest" --repo "$REPO" --signer-workflow "$SIGNER" >/dev/null 2>&1 ||
        gh attestation verify "oci://$repo@$digest" --repo "$OLD_REPO" --signer-workflow "$OLD_SIGNER" >/dev/null 2>&1; then
        prov=verified
      else
        prov=none
      fi
    fi
    # The labels that say what the release was built from (ADR-009); null
    # when its configuration cannot be read. Only the details carry them.
    labels=$(crane config "$repo@$digest" 2>/dev/null | jq -c '.config.Labels // {} | {
      revision: (.["org.opencontainers.image.revision"] // null),
      upstreamVersion: (.["com.stakater.upstream.version"] // null), upstreamCommit: (.["com.stakater.upstream.commit"] // null),
      baseName: (.["org.opencontainers.image.base.name"] // null), baseDigest: (.["org.opencontainers.image.base.digest"] // null) }' 2>/dev/null) || labels=null
    [ -n "$labels" ] || labels=null
    jq -cn --arg tag "$tag" --arg digest "$digest" --arg prov "$prov" --argjson labels "$labels" \
      '{tag: $tag, digest: $digest, provenance: $prov, labels: $labels}' >>"$work/releases.jsonl"
  done
  jq -cs . "$work/releases.jsonl"
}

# What changed in each release against the one before it (S.1 extension, Jira
# SA-10290), from the releases' labels and this checkout's history between the
# factory commits that built them, limited to the image's inputs: its directory
# and the shared files a build reads. Where a commit cannot be read the record
# is "unknown" with the reason, never "no change".
SRC=${SITE_GIT_DIR:-$ROOT}
SHARED_INPUTS="tools.env scripts/build-image.sh scripts/fetch-source.sh scripts/prefetch.sh scripts/check-source-dist.sh scripts/sources-sbom.sh scripts/lib.sh tools/hermeto"

# deviations_at <commit> <name>: {fixes, bumps} of the image's deviations at that commit
deviations_at() {
  local out
  out=$({ git -C "$SRC" show "$1:images/$2/image.yaml" 2>/dev/null || echo '{}'; } |
    "$ENGINE" run --rm -i "$YQ_IMAGE" -o=json '.' 2>/dev/null |
    jq -c '{fixes: ([.deviations[]?.fixes[]?] | unique), bumps: ([.deviations[]?.bumps[]?] | unique)}' 2>/dev/null) || out=""
  printf '%s\n' "${out:-null}"
}

# exceptions_at <commit> <name>: the IDs of the image's CVE exceptions at that commit
exceptions_at() {
  { git -C "$SRC" show "$1:images/$2/vex.openvex.json" 2>/dev/null || echo '{}'; } |
    jq -c '[.statements[]? | select(.status != "fixed") | .vulnerability.name] | unique'
}

# diff_of <name> <from commit> <to commit>: what changed in the image's inputs
diff_of() {
  local name=$1 from=$2 to=$3 files patches commits devs='{"from":null,"to":null}' vex
  # shellcheck disable=SC2086 # SHARED_INPUTS is a list of paths
  set -- "images/$name" $SHARED_INPUTS
  files=$(git -C "$SRC" diff --name-only "$from" "$to" -- "$@" | jq -R . | jq -cs .)
  patches=$(git -C "$SRC" diff --name-status "$from" "$to" -- "images/$name/patches" |
    jq -R 'split("\t") | {status: ({"A": "added", "M": "changed", "D": "removed", "R": "renamed"}[.[0][:1]] // .[0]), file: .[-1]}' | jq -cs .)
  # The commits on main in between. A merge's subject names its pull request
  # and its body's first line is the pull request's title.
  commits=$(git -C "$SRC" log --first-parent --format='%H%x1f%s%x1f%b%x1e' "$from..$to" -- "$@" | jq -Rs --arg repo "$REPO" '
    split("\u001e") | map(ltrimstr("\n") | select(. != "") | split("\u001f")
      | (.[1] | capture("^Merge pull request #(?<n>[0-9]+)") // capture("\\(#(?<n>[0-9]+)\\)$") // null) as $pr
      | { sha: .[0],
          title: (if (.[1] | startswith("Merge pull request #")) then ((.[2] // "") | split("\n") | map(select(. != "")) | first // null) else null end // .[1]),
          pr: (if $pr then ($pr.n | tonumber) else null end) })')
  if ! git -C "$SRC" diff --quiet "$from" "$to" -- "images/$name/image.yaml"; then
    devs=$(jq -cn --argjson a "$(deviations_at "$from" "$name" || echo null)" --argjson b "$(deviations_at "$to" "$name" || echo null)" '{from: $a, to: $b}')
  fi
  vex=$(jq -cn --argjson a "$(exceptions_at "$from" "$name" || echo null)" --argjson b "$(exceptions_at "$to" "$name" || echo null)" '{from: $a, to: $b}')
  jq -cn --argjson files "$files" --argjson patches "$patches" --argjson commits "$commits" --argjson devs "$devs" --argjson vex "$vex" \
    --arg from "$from" --arg to "$to" --arg repo "$REPO" --arg paths "images/$name/ $SHARED_INPUTS" '
    # added and removed between two lists; null when either could not be read
    def delta($a; $b): if $a == null or $b == null then [null, null] else [($b - $a), ($a - $b)] end;
    (if $devs.from == null and $devs.to == null then [[], []] else delta($devs.from.fixes; $devs.to.fixes) end) as $fx
    | (if $devs.from == null and $devs.to == null then [[], []] else delta($devs.from.bumps; $devs.to.bumps) end) as $bx
    | delta($vex.from; $vex.to) as $vx
    | { paths: ($paths | split(" ")), inputsChanged: ($files | length > 0), files: $files,
        compare: "https://github.com/\($repo)/compare/\($from)...\($to)",
        fixesAdded: $fx[0], fixesRemoved: $fx[1], bumpsAdded: $bx[0], bumpsRemoved: $bx[1],
        patches: $patches, exceptionsAdded: $vx[0], exceptionsRemoved: $vx[1], commits: $commits }'
}

# changes <name> <releases file> <runs file>: prints the JSON array of changes,
# newest release first, with the publish run the test history holds for each.
changes() {
  local name=$1 rels=$2 runs=$3 n i from to status why diff
  n=$(jq length "$rels")
  : >"$work/changes.jsonl"
  i=0
  while [ "$i" -lt "$n" ]; do
    from=$(jq -r ".[$((i + 1))].labels.revision // \"\"" "$rels")
    to=$(jq -r ".[$i].labels.revision // \"\"" "$rels")
    status=unknown diff=null why=""
    if [ "$((i + 1))" -ge "$n" ]; then
      status=first why="No earlier release is listed to compare it with."
    elif [ "$(jq -r ".[$i].labels" "$rels")" = null ]; then
      why="Its configuration could not be read from the registry."
    elif [ -z "$to" ]; then
      why="It carries no revision label (org.opencontainers.image.revision), so the commit that built it is not known."
    elif [ -z "$from" ]; then
      why="The release before it carries no revision label, so the commit that built that one is not known."
    elif ! git -C "$SRC" cat-file -e "$to^{commit}" 2>/dev/null; then
      why="The commit that built it, ${to:0:12}, is not in this repository's history."
    elif ! git -C "$SRC" cat-file -e "$from^{commit}" 2>/dev/null; then
      why="The commit that built the release before it, ${from:0:12}, is not in this repository's history."
    else
      status=compared why="" diff=$(diff_of "$name" "$from" "$to")
    fi
    jq -c --argjson i "$i" --arg status "$status" --arg why "$why" --argjson diff "$diff" --slurpfile runs "$runs" '
      .[$i] as $r | .[$i + 1] as $p
      | { tag: $r.tag, digest: $r.digest, previous: ($p.tag // null), provenance: $r.provenance, labels: $r.labels,
          publishRun: ([ $runs[0][] | select(.trigger == "publish" and ((.ref // "") | . == $r.digest or endswith("@" + $r.digest))) | .url // empty ][0] // null),
          status: $status, why: (if $why == "" then null else $why end),
          diff: (if $diff == null then null else $diff
            + { upstream: (if ($p.labels.upstreamVersion != $r.labels.upstreamVersion) or ($p.labels.upstreamCommit != $r.labels.upstreamCommit)
                           then { from: { version: $p.labels.upstreamVersion, commit: $p.labels.upstreamCommit },
                                  to: { version: $r.labels.upstreamVersion, commit: $r.labels.upstreamCommit } } else null end),
                base: (if $p.labels.baseDigest != $r.labels.baseDigest then { from: $p.labels.baseDigest, to: $r.labels.baseDigest } else null end) } end) }' \
      "$rels" >>"$work/changes.jsonl"
    i=$((i + 1))
  done
  jq -cs . "$work/changes.jsonl"
}

# findings <name>: the daily re-scan's open issue for the image, if any
findings() {
  local name=$1 out
  if [ "$have_gh" = false ]; then
    echo '{"status":"unknown"}'
    return
  fi
  if out=$(gh issue list --repo "$REPO" --state open --label vulnerability \
    --search "\"Vulnerabilities in $name\" in:title" --json number,url,updatedAt 2>/dev/null); then
    printf '%s' "$out" | jq -c --arg t "Vulnerabilities in $name" \
      'if length > 0 then {status: "open", url: .[0].url, updated: .[0].updatedAt} else {status: "none"} end'
  else
    echo '{"status":"unknown"}'
  fi
}

# cosign, trivy and grype read a private release with the engine's login, the
# way lib.sh's crane() does (they all read DOCKER_CONFIG): every package is
# private since 2026-12-31, and without it a release reads as missing. Kept
# here, not in lib.sh, which every image build uses.
AUTH=()
auth_file=${REGISTRY_AUTH_FILE:-${DOCKER_CONFIG:-$HOME/.docker}/config.json}
if [ -f "$auth_file" ]; then AUTH=(-v "$auth_file:/auth/config.json:ro" -e DOCKER_CONFIG=/auth); fi
cosign() { "$ENGINE" run --rm ${AUTH[@]+"${AUTH[@]}"} "$COSIGN_IMAGE" "$@" --certificate-identity-regexp "$SIGNER_RE" --certificate-oidc-issuer "$ISSUER"; }

# The scan (Jira SA-10230, owner 2026-12-11): with BOTH of the build gate's
# scanners, because the gate fails on either (ADR-008 decision 4) and the two
# disagree. On 2026-12-11 the site, scanning with trivy alone, said "No fixable
# critical or high" for images whose rebuilds the gate was refusing: grype
# called two openssl-libs CVEs of the UBI base fixable, trivy did not.
#
# Both databases are fetched once for the generation, here; no scan fetches
# them again, and scans running at once only read them (trivy keeps its layer
# cache in memory for the same reason: its file takes a lock). If one cannot be
# fetched, its scanner is shown as "did not run".
TRIVY_VERSION=$(printf '%s' "${TRIVY_IMAGE%@*}" | sed 's/.*://; s/^v//')
GRYPE_VERSION=$(printf '%s' "${GRYPE_IMAGE%@*}" | sed 's/.*://; s/^v//')
if [ "$offline" = false ]; then
  mkdir -p "$TRIVY_CACHE" "$GRYPE_CACHE"
  "$ENGINE" run --rm -v "$GRYPE_CACHE:/db" -e GRYPE_DB_CACHE_DIR=/db "$GRYPE_IMAGE" db update >&2 ||
    echo "site-data: grype's vulnerability database could not be fetched; grype is shown as not run" >&2
  for db in --download-db-only --download-java-db-only; do
    "$ENGINE" run --rm -v "$TRIVY_CACHE:/root/.cache/trivy" "$TRIVY_IMAGE" image "$db" --no-progress >&2 ||
      echo "site-data: trivy's database could not be fetched ($db); trivy is shown as not run" >&2
  done
fi
grype() { "$ENGINE" run --rm -v "$GRYPE_CACHE:/db" -v "$work:/work:ro" -e GRYPE_DB_CACHE_DIR=/db -e GRYPE_DB_AUTO_UPDATE=false "$GRYPE_IMAGE" "$@"; }

# How the two results become one, the way the gate decides:
#   - one finding per vulnerability and package (the package name without
#     regard to case). The vulnerability is the scanner's own id, except that
#     an id that is not a CVE (a GHSA) becomes the CVE grype relates it to, in
#     either scanner's findings; the other ids are kept as aliases. trivy lists
#     no aliases. NOT merged: the same vulnerability under two ids that neither
#     scanner relates, and the same package under two names (a source package
#     and its binary package); such a pair shows as two findings, each found
#     by one scanner. That can only over-count.
#   - fixable if EITHER scanner says a fix exists (fixableBy says which);
#   - the severity is the higher of the two;
#   - by: which scanner reported it.
# A scanner is "read" when it read the operating-system packages (trivy: an
# os-pkgs result; grype: a distribution), "no-os" when it ran and did not (trivy
# on a Red Hat Hardened Images base), "failed" when it gave no result. Nothing
# read by either is "not-assessed", and no result from either is "unknown":
# zero findings from a scanner that read nothing is not a result.
# shellcheck disable=SC2016 # jq source, not shell
MERGE_JQ='
def rank: {"CRITICAL": 0, "HIGH": 1, "MEDIUM": 2, "LOW": 3, "NEGLIGIBLE": 4}[.] // 5;
def grave: .severity == "CRITICAL" or .severity == "HIGH";
def of_trivy: [ .Results[]? | .Type as $type | .Vulnerabilities[]?
  | { id: .VulnerabilityID, ids: [.VulnerabilityID], severity: ((.Severity // "UNKNOWN") | ascii_upcase), pkg: .PkgName,
      installed: .InstalledVersion, fixed: (.FixedVersion // ""), title: (.Title // ""), kind: $type, by: "trivy" } ];
def of_grype: [ .matches[]? | .vulnerability as $v
  | { id: $v.id, ids: ([$v.id] + [.relatedVulnerabilities[]?.id]), severity: (($v.severity // "unknown") | ascii_upcase), pkg: .artifact.name,
      installed: .artifact.version,
      fixed: (if ($v.fix.state // "") == "fixed" then (($v.fix.versions // []) | join(", ") | if . == "" then "yes" else . end) else "" end),
      title: (($v.description // "") | .[0:200]), kind: .artifact.type, by: "grype" } ];
$trivy[0] as $t | $grype[0] as $g | $src[0] as $s
| [ { name: "trivy", version: $tv, state: (if $t == null then "failed" elif any($t.Results[]?; .Class == "os-pkgs") then "read" else "no-os" end) },
    { name: "grype", version: $gv, state: (if $g == null then "failed" elif ($g.distro.name // "") != "" then "read" else "no-os" end) } ] as $scanners
| if all($scanners[]; .state == "failed") then { status: "unknown", findings: null }
  elif all($scanners[]; .state != "read") then { status: "not-assessed", findings: null }
  else
    (($t | of_trivy) + ($g | of_grype) + ($s | of_grype)) as $raw
    | (reduce ($raw[] | select(any(.ids[]; startswith("CVE-")))) as $f ({};
        ([$f.ids[] | select(startswith("CVE-"))] | sort | .[0]) as $cve
        | reduce ($f.ids[] | select(startswith("CVE-") | not)) as $i (.; .[$i] //= $cve))) as $alias
    | [ $raw[] | .key = (if .id | startswith("CVE-") then .id else ($alias[.id] // .id) end) ] as $all
    | ($all | group_by([.key, (.pkg | ascii_downcase)]) | map(
        sort_by(.by != "trivy") as $m
        | [ $m[] | select(.fixed != "") ] as $fx
        | ([ $m[].ids[] ] | unique - [$m[0].key]) as $aliases
        | { id: $m[0].key, severity: ($m | min_by(.severity | rank) | .severity), pkg: $m[0].pkg, installed: $m[0].installed,
            fixed: ($fx[0].fixed // ""), title: ([ $m[].title | select(. != "") ][0] // ""), kind: $m[0].kind,
            by: ($m | map(.by) | unique), fixableBy: ($fx | map(.by) | unique) }
          + (if ($aliases | length) > 0 then { aliases: $aliases } else {} end))
       | sort_by([(.severity | rank), .pkg, .id])) as $f
    | ($scanners | map(select(.state == "read"))) as $read
    | ($scanners | map(select(.state != "read"))) as $not
    | { status: "scanned",
        scanner: (($read | map(.name + " " + .version) | join(" and "))
                  + ($not | map(" (" + .name + " " + .version + (if .state == "failed" then " did not run" else " could not read its operating system packages" end) + ")") | join(""))),
        scanners: $scanners, scannedAt: $at, total: ($f | length),
        bySeverity: ($f | group_by(.severity) | map({(.[0].severity): length}) | add // {}),
        fixableCriticalHigh: ([ $f[] | select(grave and .fixed != "") ] | length),
        # What each scanner that gave a result counted by itself, at its own severities.
        byScanner: ([ $scanners[] | select(.state != "failed") | .name as $n
                      | ([ $all[] | select(.by == $n) ] | unique_by([.key, (.pkg | ascii_downcase)])) as $own
                      | { ($n): { total: ($own | length), fixableCriticalHigh: ([ $own[] | select(grave and .fixed != "") ] | length) } } ] | add) }
      # For an image with compiled-in sources: whether grype was given their list, as the gate gives it.
      + (if $sources == "" then {} else { grypeSources: ($s != null) } end)
      + { findings: $f }
  end
'

# scan_release <reference by digest> <image name if it has compiled-in sources, else empty> [<VEX file>]
# Prints the scan, with its findings. The two scanners run side by side: each
# pulls the image, and one after the other would add their times for every image.
# An image with compiled-in sources (ADR-008 rev 4) carries their list at
# /usr/share/<name>/sources.spdx.json; trivy reads it in the image, grype only
# when given the file, so it is taken out of the image (crane export, no
# rebuild) and given to grype, as scan-image.sh does.
scan_release() {
  local ref=$1 sources=$2 vex=${3:-} tpid
  # As the gate does (scan-image.sh): a finding the image's VEX file records as
  # fixed or not affected is not one of its findings. A temporary exception
  # (affected, under_investigation) stays one: no scanner drops those.
  local vex_mount=() vex_flag=()
  if [ -n "$vex" ] && [ -f "$vex" ]; then
    vex_mount=(-v "$vex:/vex.openvex.json:ro")
    vex_flag=(--vex /vex.openvex.json)
  fi
  echo null >"$work/trivy.json"
  echo null >"$work/grype.json"
  echo null >"$work/grype-src.json"
  {
    "$ENGINE" run --rm ${AUTH[@]+"${AUTH[@]}"} -v "$TRIVY_CACHE:/root/.cache/trivy" ${vex_mount[@]+"${vex_mount[@]}"} "$TRIVY_IMAGE" image --platform linux/amd64 ${vex_flag[@]+"${vex_flag[@]}"} \
      --cache-backend memory --skip-db-update --skip-java-db-update --scanners vuln --no-progress --format json "$ref" >"$work/trivy.out" 2>/dev/null &&
      jq -e '.SchemaVersion' "$work/trivy.out" >/dev/null 2>&1 && mv "$work/trivy.out" "$work/trivy.json"
  } &
  tpid=$!
  if "$ENGINE" run --rm ${AUTH[@]+"${AUTH[@]}"} -v "$GRYPE_CACHE:/db" ${vex_mount[@]+"${vex_mount[@]}"} -e GRYPE_DB_CACHE_DIR=/db -e GRYPE_DB_AUTO_UPDATE=false \
    "$GRYPE_IMAGE" "registry:$ref" ${vex_flag[@]+"${vex_flag[@]}"} -o json >"$work/grype.out" 2>/dev/null && jq -e '.matches' "$work/grype.out" >/dev/null 2>&1; then
    mv "$work/grype.out" "$work/grype.json"
  fi
  wait "$tpid" || true
  if [ -n "$sources" ]; then
    if crane export --platform linux/amd64 "$ref" - 2>/dev/null | tar -xOf - "usr/share/$sources/sources.spdx.json" >"$work/sources.spdx.json" 2>/dev/null &&
      [ -s "$work/sources.spdx.json" ] && grype sbom:/work/sources.spdx.json -o json >"$work/grype.out" 2>/dev/null &&
      jq -e '.matches' "$work/grype.out" >/dev/null 2>&1; then
      mv "$work/grype.out" "$work/grype-src.json"
    fi
  fi
  jq -cn --slurpfile trivy "$work/trivy.json" --slurpfile grype "$work/grype.json" --slurpfile src "$work/grype-src.json" \
    --arg tv "$TRIVY_VERSION" --arg gv "$GRYPE_VERSION" --arg sources "$sources" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$MERGE_JQ"
}

# details <name> <repository> <digest of the newest release, or empty> <name again if it has compiled-in sources, else empty>
# Writes details/<name>.json and the SBOM files, and prints the scan summary
# for the catalogue. Whatever cannot be read stays "unknown" with no numbers:
# an unread scan must never look like a clean one.
details() {
  local name=$1 repo=$2 digest=$3 sources=${4:-} ref n total kind tool count files
  local container=null signature=unknown
  local sbom='{"status":"unknown","packages":null,"files":[]}'
  local scan='{"status":"unknown","findings":null}'
  local summary='{"status":"unknown"}'
  if [ "$offline" = false ] && [ -n "$digest" ]; then
    ref="$repo@$digest"

    # The container as the registry describes it.
    if crane config "$ref" >"$work/config.json" 2>/dev/null && crane manifest "$ref" >"$work/manifest.json" 2>/dev/null; then
      container=$(jq -c --slurpfile m "$work/manifest.json" '
        { architecture, os, created, user: .config.User,
          entrypoint: (.config.Entrypoint // []), command: (.config.Cmd // []),
          ports: ((.config.ExposedPorts // {}) | keys), workdir: (.config.WorkingDir // ""),
          layers: ($m[0].layers | length), size: ([$m[0].layers[].size] | add),
          labels: (.config.Labels // {}) }' "$work/config.json" 2>/dev/null) || container=null
    fi

    # The signature.
    if cosign verify "$ref" >/dev/null 2>&1; then signature=verified; else signature=none; fi

    # The signed SBOMs: verified, then unpacked. One comes from syft (what is
    # in the image), one from Hermeto (what the build was given).
    if cosign verify-attestation --type spdxjson "$ref" >"$work/att.jsonl" 2>/dev/null && [ -s "$work/att.jsonl" ]; then
      files='[]'
      n=0
      total=$(grep -c . "$work/att.jsonl")
      while [ "$n" -lt "$total" ]; do
        n=$((n + 1))
        sed -n "${n}p" "$work/att.jsonl" |
          jq -c '.payload | @base64d | fromjson | .predicate | if type == "string" then fromjson else . end' >"$work/spdx.json" 2>/dev/null || continue
        tool=$(jq -r '[.creationInfo.creators[]? | select(startswith("Tool: ")) | ltrimstr("Tool: ")] | first // "unknown"' "$work/spdx.json")
        case "$tool" in syft*) kind=image ;; *) kind=dependencies ;; esac
        count=$(jq '.packages | length' "$work/spdx.json")
        cp "$work/spdx.json" "$OUT/sbom/$name.$kind.spdx.json"
        files=$(printf '%s' "$files" | jq -c --arg kind "$kind" --arg file "sbom/$name.$kind.spdx.json" --arg tool "$tool" --argjson n "$count" \
          'map(select(.kind != $kind)) + [{kind: $kind, file: $file, tool: $tool, packages: $n}]')
      done
      if [ -f "$OUT/sbom/$name.image.spdx.json" ]; then
        sbom=$(jq -c --argjson files "$files" '
          { status: "verified", files: $files,
            packages: ([ .packages[]
              | ([.externalRefs[]? | select(.referenceType == "purl") | .referenceLocator] | first // "") as $purl
              | select($purl != "")
              | { n: .name, v: (.versionInfo // ""),
                  t: ($purl | ltrimstr("pkg:") | split("/")[0]),
                  l: ((.licenseDeclared // .licenseConcluded // "") | if . == "NOASSERTION" then "" else . end) } ]
              | unique_by([.t, .n, .v]) | sort_by([.t, .n])) }' "$OUT/sbom/$name.image.spdx.json")
      else
        sbom=$(jq -cn --argjson files "$files" '{status: "verified", packages: null, files: $files}')
      fi
    else
      sbom='{"status":"none","packages":null,"files":[]}'
    fi

    # A scan of the newest release, every severity, fixable or not, by both
    # scanners (scan_release). The CVE gate at build time is narrower: fixable
    # critical and high only.
    scan=$(scan_release "$ref" "$sources" "$(cd "$IMAGES/$name" && pwd)/vex.openvex.json")
    summary=$(printf '%s' "$scan" | jq -c 'del(.findings)')
  fi
  # Large values go through files, not the command line (ARG_MAX: a big scan failed with "Argument list too long").
  printf '%s' "$container" >"$work/d-container.json"; printf '%s' "$sbom" >"$work/d-sbom.json"; printf '%s' "$scan" >"$work/d-scan.json"
  jq -n --slurpfile container "$work/d-container.json" --arg signature "$signature" --slurpfile sbom "$work/d-sbom.json" --slurpfile scan "$work/d-scan.json" \
    '{container: $container[0], signature: $signature, sbom: $sbom[0], scan: $scan[0]}' >"$OUT/details/$name.json"
  printf '%s\n' "$summary"
}

# exceptions <image dir> <name>: the image's CVE exceptions (ADR-008 decision
# 6) as a JSON array, from its VEX file in this checkout; [] without one. A
# "fixed" statement is not an exception. The severity is the current scan's,
# null when the scan does not hold the vulnerability. The owner's address is
# not published: the site says only that one is named (the file itself is
# public, in the repository; the site does not spread an address further), and
# anything shaped like an address is taken out of the statement too.
exceptions() {
  local vex="$1/vex.openvex.json"
  if [ ! -f "$vex" ]; then
    echo '[]'
    return
  fi
  jq -c --slurpfile d "$OUT/details/$2.json" '
    ($d[0].scan.findings // []) as $found
    | [ .statements[] | select(.status != "fixed") | .vulnerability.name as $id
        | { vulnerability: $id, status,
            temporary: (.status == "affected" or .status == "under_investigation"),
            expires: (.["x-stakater-expires"] // null),
            ownerNamed: ((.["x-stakater-owner"] // "") != ""),
            statement: ((.action_statement // .impact_statement // .status_notes // .justification // "")
                        | gsub("[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}"; "(address removed)")),
            products: [ .products[]? | .["@id"] ],
            severity: ([ $found[] | select(.id == $id) | .severity ][0] // null) } ]' "$vex" 2>/dev/null ||
    die "could not read $vex; fix it, the image is not shown without its exceptions"
}

# The test history (T.2 step 6): the branch test-history, as written by
# scripts/history-push.sh. "unknown" when it cannot be read, so the site never
# shows a release as tested because a history was missing.
HISTORY=${SITE_HISTORY_DIR:-}
if [ -z "$HISTORY" ] && [ "$offline" = false ]; then
  if git -C "$ROOT" fetch -q --depth 1 origin test-history 2>/dev/null; then
    HISTORY="$work/history"
    mkdir -p "$HISTORY"
    git -C "$ROOT" archive FETCH_HEAD | tar -x -C "$HISTORY"
  fi
fi
HISTORY_DAYS=${SITE_HISTORY_DAYS:-90}

# The grid of checks by run that the site shows (TestGrid): one row per check,
# in the order checks first appear, newest run first, one cell per run. A check
# is the same check across runs when its name differs only in numbers (a
# namespace with a timestamp, how long a stop took); the row shows the newest
# wording. A run that did not record a check says why, from the record alone,
# first that applies: never recorded on this run's platform; never recorded in
# a run of this kind (publish or daily re-test); first recorded after this
# run; not reached, when the run failed at a check; otherwise not recorded.
# shellcheck disable=SC2016 # jq source, not shell
GRID_JQ='
def grid($shown):
  def key: gsub("[0-9]+"; "N");
  def short: if length > 60 then .[:59] + "…" else . end;
  def who($p): { kind: "kind", openshift: "OpenShift" }[$p] // null;
  def why($t): { publish: "when a release is published", retest: "in a daily re-test" }[$t] // null;
  ($shown | map({ p: (.platform.platform // "unknown"), t: .trigger, failed: (.passed | not),
                  res: (reduce (.cases // [])[] as $c ({}; if has($c.name | key) then . else . + { ($c.name | key): $c.result } end)) })) as $r
  | (reduce ($shown[] | (.cases // [])[]) as $c ([];
       if any(.[]; .k == ($c.name | key)) then . else . + [{ k: ($c.name | key), name: $c.name }] end)) as $checks
  | [ $checks | to_entries[] | .key as $j | .value as $c
      | [ $r[] | select(.res | has($c.k)) ] as $in
      | ([ $in[].p ] | unique) as $plats
      | ([ $in[].t ] | unique) as $trigs
      | ([ $r | to_entries[] | select(.value.res | has($c.k)) | .key ] | max) as $oldest
      | { name: $c.name, cells: [ $r | to_entries[] | .key as $i | .value as $run
          | if $run.res | has($c.k) then { result: $run.res[$c.k] }
            else ([ $checks | to_entries[] | select($run.res[.value.k] == "failed") | .key ][0]) as $stop
              | if who($run.p) and (any($plats[]; . == $run.p) | not) and any($plats[]; who(.)) then
                  { result: "not run", why: "does not run on \(who($run.p))" }
                elif why($run.t) and (any($trigs[]; . == $run.t) | not) and any($trigs[]; why(.)) then
                  { result: "not run", why: "does not run \(why($run.t))" }
                elif $oldest < $i then { result: "not run", why: "not in this run: the check was added later" }
                elif $run.failed and $stop != null then
                  { result: "not reached", why: "not reached: the run stopped at check \($stop + 1) (\($checks[$stop].name | short))" }
                else { result: "not run", why: "not recorded in this run" } end
            end ] } ];
'

# history_of <name>: prints {summary, runs, grid}. runs: the image's recorded runs of
# the last HISTORY_DAYS days, newest first, each its started.json and
# finished.json merged, with its cases. summary: the last run, and the runs and
# failures of the last 30 days. grid: the newest 30 runs, as GRID_JQ makes it.
history_of() {
  local name=$1 run
  if [ -z "$HISTORY" ] || [ ! -d "$HISTORY" ]; then
    echo '{"summary":{"status":"unknown"},"runs":[],"grid":[]}'
    return
  fi
  : >"$work/runs.jsonl"
  for run in "$HISTORY/runs/$name"/*/; do
    [ -f "${run}started.json" ] && [ -f "${run}finished.json" ] || continue
    jq -c -n --slurpfile s "${run}started.json" --slurpfile f "${run}finished.json" \
      --slurpfile c <(if [ -f "${run}cases.json" ]; then cat "${run}cases.json"; else echo '[]'; fi) '
      $s[0] + { finished: $f[0].timestamp, passed: $f[0].passed, result: $f[0].result,
                platform: ($f[0].metadata // {platform: "unknown"}), cases: $c[0] }' \
      >>"$work/runs.jsonl" 2>/dev/null || continue
  done
  jq -cs --argjson now "$(date +%s)" --argjson days "$HISTORY_DAYS" "$GRID_JQ"'
    map(select(.timestamp >= ($now - $days * 86400))) | sort_by(-.timestamp) as $runs
    | [ $runs[] | select(.timestamp >= ($now - 30 * 86400)) ] as $month
    | { summary: (if ($runs | length) == 0 then { status: "none" } else
          { status: "recorded",
            last: ($runs[0] | del(.cases) + { passedCases: ([.cases[] | select(.result == "passed")] | length),
                                              totalCases: (.cases | length) }),
            runs30: ($month | length),
            failures30: ([ $month[] | select(.passed | not) ] | length) }
          # The newest passing OpenShift run: the only basis for saying an
          # image ran on OpenShift (ADR-010: version and date from a recorded run).
          + ([ $runs[] | select(.passed and .platform.platform == "openshift") ][0]
             | if . then { openshift: { version: (.platform["openshift-version"] // "unknown"),
                                         timestamp: .timestamp, tag: .tag } } else {} end)
          # Every platform and version it passed on (story S.2): the newest
          # passing run of each, OpenShift by its version, kind by its
          # Kubernetes version. The product page says "passed on" each, no more.
          + { passedOn: ([ $runs[] | select(.passed == true and (.platform.platform == "openshift" or .platform.platform == "kind"))
                           | { platform: .platform.platform,
                               version: (if .platform.platform == "openshift" then (.platform["openshift-version"] // "unknown")
                                         else (.platform["kubernetes-version"] // "unknown") end),
                               kubernetes: (.platform["kubernetes-version"] // null), timestamp, tag: (.tag // null) } ]
                         | group_by([.platform, .version]) | map(max_by(.timestamp))
                         | sort_by([(if .platform == "openshift" then 0 else 1 end), -.timestamp])) } end),
        runs: $runs, grid: grid($runs[:30]) }' "$work/runs.jsonl"
}

# one_image <image dir>: everything the site says about one image, added to
# $work/images.jsonl and $work/daily-images.jsonl.
one_image() {
  local dir=$1 stages name json visibility sbom_status cf base_registry base_image base_tag go_tag smoke repo stacks redhat rels found scan container signature excepted hist
  name=$(basename "$dir")
  json=$("$ROOT/scripts/yaml-to-json.sh" "$dir/image.yaml" 2>/dev/null) ||
    die "could not read $dir/image.yaml; fix it, the image is not skipped"
  printf '%s' "$json" | jq -e 'type == "object" and (.name | type == "string")' >/dev/null 2>&1 ||
    die "$dir/image.yaml is not an image manifest; fix it, the image is not skipped"
  # Every package is private (owner, 2026-12-31, S.2), whatever image.yaml still declares.
  visibility=private
  printf '%s' "$json" | jq -c '{name, waiver: (.test.openshiftWaiver.reason // null)}' >>"$work/daily-images.jsonl"
  # The charts of this repository the image's chart test installs (ADR-012 rule 23).
  printf '%s' "$json" | jq -c '.name as $image | (.charts // [])[] | select(.local != null)
    | {local, image: $image, helmTest: (.helmTest == true)}' >>"$work/chart-tests.jsonl"

  cf="$dir/Containerfile"
  base_registry=$(sed -n 's/^ARG BASE_REGISTRY=//p' "$cf" | head -n 1)
  base_image=$(sed -n 's/^ARG BASE_IMAGE=//p' "$cf" | head -n 1)
  base_tag=$(sed -n 's/^ARG BASE_TAG=//p' "$cf" | head -n 1)
  go_tag=$(sed -n 's/^ARG GO_TAG=//p' "$cf" | head -n 1)
  smoke=pod
  [ ! -e "$dir/smoke/deploy.sh" ] || smoke=own-deployment
  # The build stages (owner, 2027-01-02: what the build includes): each
  # "FROM <image> AS <name>", its ${ARG}s filled from the Containerfile's
  # defaults, so the page names every build image by digest.
  # shellcheck disable=SC2016 # awk source, not shell
  stages=$(awk '
    /^ARG [A-Za-z_][A-Za-z0-9_]*=/ { sub(/^ARG /, ""); k = $0; sub(/=.*/, "", k); v = $0; sub(/^[^=]*=/, "", v); if (!(k in d)) d[k] = v; next }
    /^FROM .* [Aa][Ss] [^ ]+$/ { ref = $2; while (match(ref, /\$\{[A-Za-z_][A-Za-z0-9_]*\}/)) { k = substr(ref, RSTART + 2, RLENGTH - 3); ref = substr(ref, 1, RSTART - 1) d[k] substr(ref, RSTART + RLENGTH) }
      print $NF "\t" ref }' "$cf" | jq -R -c -s 'split("\n") | map(select(. != "") | split("\t") | {name: .[0], ref: .[1]})')
  repo="$PREFIX/$name"

  # Each lookup is run on its own line, so that one that fails stops the
  # script here; inside the jq command below its failure would be lost.
  stacks=$(stacks_of "$name")
  redhat=$(redhat_status "$name" "$(printf '%s' "$json" | jq -r '.redhat.componentId // ""')")
  rels=$(releases "$repo")
  found=$(findings "$name")
  scan=$(details "$name" "$repo" "$(printf '%s' "$rels" | jq -r '.[0].digest // ""')" \
    "$(printf '%s' "$json" | jq -r "if $SOURCES_LISTED then .name else \"\" end")")
  container=$(jq -c '.container | if . == null then null else {architecture, size, created} end' "$OUT/details/$name.json")
  signature=$(jq -r '.signature' "$OUT/details/$name.json")
  sbom_status=$(jq -r '.sbom.status' "$OUT/details/$name.json")
  excepted=$(exceptions "$dir" "$name")
  # Of the fixable critical or high findings, how many a temporary exception in
  # force covers (by id or alias): the gate sets those aside (ADR-008 section 6),
  # so a page must not count them as fixable ones still to fix.
  scan=$(printf '%s' "$scan" | jq -c --slurpfile d "$OUT/details/$name.json" --argjson ex "$excepted" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
    if .status != "scanned" then . else
      ([ $ex[] | select(.temporary and ((.expires // "") > $now)) | .vulnerability ]) as $held
      | . + { fixableCriticalHighExcepted: ([ ($d[0].scan.findings // [])[]
                | select((.severity == "CRITICAL" or .severity == "HIGH") and .fixed != "")
                | select(any(((.aliases // []) + [.id])[]; . as $i | any($held[]; . == $i))) ] | length) } end')
  hist=$(history_of "$name")
  # A recorded run names the image it tested by its address; for a private
  # image only the digest (or tag) is kept (ADR-002 rev 24). A case's text may
  # name an address too, its own or another image's (xpkg-smoke.sh: "installed
  # as <address>:<tag>", "its dependency <address>:<tag>@<digest>"; SA-10840):
  # in every image's history, a private image's address becomes its bare name,
  # with its tag and digest. (No image is public since 2026-12-31.) The publish run of a release is found by its digest either way.
  if [ "$visibility" = private ]; then
    hist=$(printf '%s' "$hist" | jq -c --arg r "$repo" \
      'walk(if type == "string" and (startswith($r + "@") or startswith($r + ":")) then .[($r | length) + 1:] else . end)')
  fi
  if [ "$PRIVATE_NAMES" != '[]' ]; then
    hist=$(printf '%s' "$hist" | jq -c --arg p "$PREFIX/" --argjson names "$PRIVATE_NAMES" '
      def re: gsub("(?<c>[.\\\\^$|?*+()\\[\\]{}])"; "\\\(.c)");
      ("(?:" + ($p | re) + ")(?<n>" + ($names | map(re) | join("|")) + ")(?![A-Za-z0-9._-])") as $rx
      | walk(if type == "string" then gsub($rx; .n) else . end)')
  fi
  printf '%s' "$rels" >"$work/d-rels.json"
  printf '%s' "$hist" | jq -c .runs >"$work/d-runs.json"
  changes "$name" "$work/d-rels.json" "$work/d-runs.json" >"$work/d-changes.json"
  printf '%s' "$hist" | jq -c .runs >"$work/d-runs.json" &&
  printf '%s' "$hist" | jq -c .grid >"$work/d-grid.json" &&
  jq --slurpfile runs "$work/d-runs.json" --slurpfile grid "$work/d-grid.json" --argjson exceptions "$excepted" --slurpfile changes "$work/d-changes.json" \
    '. + {exceptions: $exceptions, history: $runs[0], historyGrid: $grid[0], changes: $changes[0]}' "$OUT/details/$name.json" >"$work/details.json" &&
    mv "$work/details.json" "$OUT/details/$name.json"
  rels=$(printf '%s' "$rels" | jq -c 'map(del(.labels))')
  printf '%s' "$json" | jq -c \
    --arg repo "$repo" --arg visibility "$visibility" \
    --arg base "$base_registry/$base_image" --arg base_digest "${base_tag#*@}" \
    --arg go "${go_tag%@*}" --arg smoke "$smoke" \
    --arg functional "$(functional_text "$dir")" \
    --argjson stacks "$stacks" --argjson redhat "$redhat" --argjson stages "$stages" \
    --argjson releases "$rels" --argjson findings "$found" --argjson exceptions "$excepted" \
    --argjson scan "$scan" --argjson container "$container" --arg signature "$signature" --arg sbom "$sbom_status" \
    --argjson tests "$(printf '%s' "$hist" | jq -c .summary)" '
    { name, displayName, summary, description,
      kind: (.kind // "container"),
      tags: (.tags // []),
      visibility: $visibility,
      # A private image has no address on the site: none would pull without credentials.
      repository: (if $visibility == "public" then $repo else null end),
      upstream: { repo: .upstream.repo, version: .upstream.version, commit: .upstream.commit, license: .upstream.license },
      deviations: [ (.deviations // [])[] | { kind: (.kind // "dependency"), patch: (.patch // null), files: (.files // []),
                                               reason, fixes: (.fixes // []), bumps: (.bumps // []), upstreamPR } ],
      buildStages: $stages,
      extraSources: [ (.build.extraSources // [])[] | { path, repo: (.repo // null), version: ((.version // null) | if . == null then null else tostring end),
                                                        commit: (.commit // null), compiledIn: (.compiledIn == true) } ],
      base: { image: $base, digest: $base_digest },
      toolchain: (if $go == "" then null else ("Go " + $go) end),
      checks: { smoke: $smoke, functional: (if $functional == "" then null else $functional end),
        securityProfile: (.test.securityProfile // null | if . then { capabilities, reason } else null end) },
      stacks: $stacks, redhat: $redhat, releases: $releases, findings: $findings,
      scan: $scan, exceptions: $exceptions, container: $container, signature: $signature, sbom: $sbom, tests: $tests,
      # Migrating from the image upstream publishes (story S.2): which image that is, at
      # this version (as check-parity.sh reads it), or why there is none, and
      # each recorded difference with its reason (check-image rule 35).
      upstreamImage: (.upstream as $u | if $u.image then ($u.image | gsub("\\{version\\}"; ($u.version | tostring | sub("^[^0-9]*"; "")))) else null end),
      noUpstreamImage: (.upstream.noImage // null),
      parity: [ (.parity // [])[] | { difference, reason } ] }' >>"$work/images.jsonl"
  # The site must not show a private image's address anywhere: stop, never publish it.
  # (grep without -q: under pipefail, -q would stop reading early and the
  # writer's broken pipe would hide the match.)
  if [ "$visibility" = private ] && { tail -n 1 "$work/images.jsonl" | grep -F "$repo" >/dev/null || grep -F "$repo" "$OUT/details/$name.json" >/dev/null; }; then
    die "the data of private image $name names its address $repo; the site would show it"
  fi
}

# Several images at a time (SA-10397): nearly all the time goes on waiting for
# the registry, GitHub and the scanners, and one after the other 60 images took
# over an hour. Each worker takes every WORKERS-th image, in a work directory of
# its own, so nothing is shared but what is only read. A worker that fails stops
# the generation: an image is never left out quietly.
WORKERS=${SITE_WORKERS:-6}
[[ "$WORKERS" =~ ^[1-9][0-9]?$ ]] || die "SITE_WORKERS must be a number from 1 to 99, got '$WORKERS'"
shared=$work
dirs=()
for dir in "$IMAGES"/*/; do
  [ ! -f "${dir}image.yaml" ] || dirs+=("${dir%/}")
done
# The names of the private images, read in one run of yq: every image since
# 2026-12-31 (S.2). Their addresses are taken out of every image's test history.
PRIVATE_NAMES='[]'
if [ "${#dirs[@]}" -gt 0 ]; then
  PRIVATE_NAMES=$(for dir in "${dirs[@]}"; do cat "$dir/image.yaml"; printf '\n---\n'; done |
    "$ENGINE" run --rm -i "$YQ_IMAGE" -o=json -I=0 'select(.name != null) | .name' |
    jq -cs 'map(strings)') || die "could not read which images are private"
fi
worker() { # <number, from 0>
  local n=$1
  while [ "$n" -lt "${#dirs[@]}" ]; do
    work="$shared/image-$(printf '%04d' "$n")"
    mkdir "$work"
    : >"$work/images.jsonl"
    : >"$work/daily-images.jsonl"
    : >"$work/chart-tests.jsonl"
    one_image "${dirs[$n]}"
    n=$((n + WORKERS))
  done
}
pids=()
n=0
while [ "$n" -lt "$WORKERS" ]; do
  # A subshell of its own, without the parent's clean-up of the shared directory.
  (trap - EXIT; worker "$n") &
  pids+=("$!")
  n=$((n + 1))
done
failed=0
for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
[ "$failed" = 0 ] || die "an image could not be read (above); nothing is published"
# In the images' order, whichever worker finished first.
: >"$work/images.jsonl"
: >"$work/daily-images.jsonl"
: >"$work/chart-tests.jsonl"
for dir in "$shared"/image-*/; do
  [ -d "$dir" ] || continue
  cat "${dir}images.jsonl" >>"$work/images.jsonl"
  cat "${dir}daily-images.jsonl" >>"$work/daily-images.jsonl"
  cat "${dir}chart-tests.jsonl" >>"$work/chart-tests.jsonl"
done
[ -s "$work/images.jsonl" ] || die "no image under $IMAGES; the site would be empty"

: >"$work/stacks.jsonl"
for sdir in "$STACKS"/*/; do
  [ -f "${sdir}images" ] || continue
  grep -v '^[[:space:]]*#' "${sdir}images" | tr -d '[:blank:]' | grep . | jq -R . |
    jq -cs --arg name "$(basename "$sdir")" '{name: $name, images: .}' >>"$work/stacks.jsonl"
done

# The Helm charts the factory builds (owner, 2026-12-23; ADR-012 rev 4): one
# entry per charts/<name>/chart.yaml, with its wrapper's version, the upstream
# chart it wraps, the images it runs and the chart test of each image that
# declares it (once, however many scenarios it runs). A chart the factory
# writes (source: stakater, ADR-012 rev 6, its third case; the Redis chart,
# story C.3) has no upstream: upstream is null, its licence is the ledger's and
# its version its own Chart.yaml's. An image a ledger names by reference
# (image: or reference:) is found in the catalogue by that repository's name. None is fine: the page says so. A chart that cannot be read
# fails, as an image does; it is never skipped. Charts are private: the ledger
# records each image's reference, and none of it is carried.
: >"$work/charts.jsonl"
for cdir in "$CHARTS"/*/; do
  [ -f "${cdir}chart.yaml" ] || continue
  cname=$(basename "$cdir")
  ledger=$("$ROOT/scripts/yaml-to-json.sh" "${cdir}chart.yaml" 2>/dev/null) ||
    die "could not read ${cdir}chart.yaml; fix it, the chart is not skipped"
  printf '%s' "$ledger" | jq -e '.kind == "chart" and (.name | type == "string")' >/dev/null 2>&1 ||
    die "${cdir}chart.yaml is not a chart ledger (kind: chart, name); fix it, chart $cname is not skipped"
  [ -f "${cdir}chart/Chart.yaml" ] || die "chart $cname has no wrapper at ${cdir}chart/Chart.yaml; it is not skipped"
  wrapper=$("$ROOT/scripts/yaml-to-json.sh" "${cdir}chart/Chart.yaml" 2>/dev/null) ||
    die "could not read ${cdir}chart/Chart.yaml; fix it, chart $cname is not skipped"
  printf '%s' "$ledger" >"$work/c-ledger.json"
  printf '%s' "$wrapper" >"$work/c-wrapper.json"
  jq -s '.' "$work/chart-tests.jsonl" >"$work/c-tests.json"
  # Its published versions (story DS.6), newest first: the SemVer tags of its
  # repository, never cosign's sha256-... tags, and never the address or a
  # digest (a chart is private). Only a publishable chart (publish: in its
  # ledger) is asked for; offline, or before the first publish, none.
  published='[]'
  if [ "$offline" != true ] && printf '%s' "$ledger" | jq -e '.publish | type == "object"' >/dev/null; then
    ctags=$("$ROOT/scripts/list-tags.sh" "${HARDENED_CHARTS:-ghcr.io/stakater/hardened/charts}/$cname" 2>/dev/null) ||
      die "could not list the published versions of chart $cname"
    published=$(printf '%s\n' "$ctags" | { grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' || true; } |
      sort -t. -k1,1nr -k2,2nr -k3,3nr | jq -R . | jq -cs 'map(select(. != ""))')
  fi
  jq -cn --slurpfile l "$work/c-ledger.json" --slurpfile w "$work/c-wrapper.json" --slurpfile t "$work/c-tests.json" \
    --argjson published "$published" \
    --slurpfile images "$work/images.jsonl" --arg local "charts/$cname/chart" '
    $l[0] as $l | $w[0] as $w | ([ $images[].name ]) as $known |
    def str: if . == null then null else tostring end;
    ($l.source == "stakater") as $ours |
    { name: $l.name, displayName: ($l.displayName // null), summary: ($l.summary // null),
      visibility: "private", source: (if $ours then "stakater" else "upstream" end),
      license: (if $ours then $l.license else $l.upstream.license end // null),
      chart: { name: $w.name, version: ($w.version | str), appVersion: ($w.appVersion | str) },
      upstream: (if $ours then null else
        { chart: $l.upstream.chart, version: ($l.upstream.version | str), repo: $l.upstream.repo, license: $l.upstream.license } end),
      published: $published,
      overrides: (($l.overrides // []) | length),
      images: [ ($l.images // [])[]
        | (.name as $n | if ($known | index($n)) != null then $n
           else ((.reference // .image // "") | sub("@.*$"; "") | sub(":[^/]*$"; "") | split("/") | last // "") as $r
             | if $r != "" and ($known | index($r)) != null then $r else null end end) as $cat
        | { name, catalogue: $cat, job: (.job // null), inCatalogue: ($cat != null),
            offByDefault: (.offByDefault // null), note: (.note // null) } ],
      tests: ([ $t[0][] | select(.local == $local) | { image, script: "scripts/chart-test.sh", helmTest } ] | unique) }' >>"$work/charts.jsonl"
done
# A chart is private: its data names no registry address, archive or digest.
if grep -E 'ghcr\.io|oci://|sha256:' "$work/charts.jsonl" >/dev/null; then
  die "the charts' data names an address or digest; a chart is private and the site would show it"
fi

# The products (story S.2): what the catalogue shows as one card and one page.
# site/products.json (SITE_PRODUCTS) groups the images that are one product
# (a version each, or a part each), with its name and category; every other
# image is a product of its own, named by its displayName without "Stakater
# build of ", its category from its tags (CATEGORY_JQ, first rule that
# applies). A chart belongs to the product of the same id, or to the one that
# lists it, else it is a product of its own. A listed image or chart that does
# not exist, an image in two products, or a product id that is also the name
# of an image it does not hold fails: the grouping is never guessed.
PRODUCTS=${SITE_PRODUCTS:-$ROOT/site/products.json}
[ -f "$PRODUCTS" ] || die "missing $PRODUCTS"
jq -e 'type == "array" and all(.[]; (.id | type == "string") and (.name | type == "string") and (.category | type == "string") and (.images | type == "array"))' "$PRODUCTS" >/dev/null ||
  die "$PRODUCTS must be an array of {id, name, category, images}"
# shellcheck disable=SC2016 # jq source, not shell
CATEGORY_JQ='
def category:
  (.tags // []) as $t | def has_any($xs): any($t[]; . as $x | any($xs[]; . == $x));
  if .kind == "xpkg" then "Crossplane package"
  elif has_any(["runtime", "jdk", "jre", "interpreter"]) then "Language runtime"
  elif has_any(["operator"]) then "Kubernetes operator"
  elif has_any(["database"]) then "Database"
  elif has_any(["gitops"]) then "GitOps"
  elif has_any(["certificates", "pki"]) then "Certificates"
  elif has_any(["secrets"]) then "Secrets management"
  elif has_any(["identity", "sso", "authentication", "oidc"]) then "Identity and access"
  elif has_any(["backup"]) then "Backup and restore"
  elif has_any(["policy", "security", "vulnerability-scanning"]) then "Security and policy"
  elif has_any(["logging", "tracing", "monitoring", "metrics", "observability", "exporter"]) then "Observability"
  elif has_any(["messaging"]) then "Messaging"
  elif has_any(["registry"]) then "Container registry"
  elif has_any(["storage", "object-storage", "csi"]) then "Storage"
  elif has_any(["web-server", "reverse-proxy", "load-balancer", "ingress", "gateway-api", "gateway", "proxy", "dns", "vpn", "networking", "turn"]) then "Networking"
  elif has_any(["cache", "key-value"]) then "Data store"
  elif has_any(["cli"]) then "Command-line tool"
  else "Kubernetes component" end;
'
jq -s '.' "$work/images.jsonl" >"$work/p-images.json"
jq -s '.' "$work/charts.jsonl" >"$work/p-charts.json"
if ! jq -c --slurpfile images "$work/p-images.json" --slurpfile charts "$work/p-charts.json" "$CATEGORY_JQ"'
  . as $listed | $images[0] as $images | $charts[0] as $charts
  | ([ $images[].name ]) as $names | ([ $charts[].name ]) as $cnames
  | ([ $listed[].images[] ] | group_by(.) | map(select(length > 1) | .[0])) as $twice
  | def among($xs): . as $x | any($xs[]; . == $x);
  ([ $listed[].images[] | select(among($names) | not) ]) as $unknown
  | ([ $listed[] | (.charts // [])[] | select(among($cnames) | not) ]) as $unknownCharts
  | ([ $listed[] | .id as $id | .images as $own | select(($id | among($names)) and (($id | among($own)) | not)) | .id ]) as $clash
  | if ($twice | length) > 0 then error("in two products: \($twice | join(", "))")
    elif ($unknown | length) > 0 then error("listed in a product but no such image: \($unknown | join(", "))")
    elif ($unknownCharts | length) > 0 then error("listed in a product but no such chart: \($unknownCharts | join(", "))")
    elif ($clash | length) > 0 then error("a product id that is also the name of an image it does not hold: \($clash | join(", "))")
    else . end
  | ([ $listed[].images[] ]) as $grouped
  | ($listed | map({ id, name, category, summary: (.summary // null), images, charts: (.charts // []) }))
    + [ $images[] | select(.name | among($grouped) | not)
        | { id: .name, name: ((.displayName // .name) | sub("^Stakater build of "; "")), category: category,
            summary: (.summary // null), images: [.name], charts: [] } ]
  | ([ .[].id ]) as $ids
  | ([ .[].charts[] ]) as $claimed
  | map(.id as $id | .charts += [ $cnames[] | select(. == $id and (among($claimed) | not)) ])
  | ([ .[].charts[] ]) as $attached
  | . + [ $charts[] | select(.name | among($attached) | not)
          | { id: .name, name: ((.displayName // .name) | sub("^Stakater "; "")), category: "Helm chart",
              summary: (.summary // null), images: [], charts: [.name] } ]
  | map(. as $p | ($images | map(select(.name | among($p.images)))) as $mine
      | .summary //= ($mine[0].summary // null)
      | .upstream = ([ $mine[].upstream.repo ] | unique)
      | .kinds = ([ $mine[].kind ] | unique)
      | .tags = ([ $mine[].tags[] ] | unique))
  | sort_by(.name | ascii_downcase)' "$PRODUCTS" >"$work/products.json" 2>"$work/p-err"; then
  die "$PRODUCTS: $(sed 's/^jq: error[^:]*: //' "$work/p-err")"
fi

# external_scan <address> <tag>: a scan of an image we use from elsewhere, the
# same way as ours (scan_release), without its findings. trivy reads no
# operating-system packages of a Red Hat Hardened Images base, so there the
# result is grype's and says so (seen 2026-11-28: grype reproduces Red Hat's
# own published scan). Same rule: what cannot be read has no numbers.
external_scan() {
  local address=$1 tag=$2 digest version
  if [ "$offline" = true ] || [ -z "$address" ]; then
    echo '{"status":"unknown"}'
    return
  fi
  digest=$(crane digest --platform linux/amd64 "$address:$tag" 2>/dev/null | tail -n 1) || digest=""
  [[ "$digest" =~ ^sha256:[a-f0-9]{64}$ ]] || {
    echo '{"status":"unknown"}'
    return
  }
  version=$(crane config "$address@$digest" 2>/dev/null | jq -r '.config.Labels.version // ""' 2>/dev/null) || version=""
  scan_release "$address@$digest" "" | jq -c --arg digest "$digest" --arg version "$version" --arg tag "$tag" \
    'del(.findings) | if .status == "scanned" then . + {tag: $tag, version: $version, digest: $digest} else . end'
}

: >"$work/external.jsonl"
count=$(jq 'length' "$EXTERNAL")
i=0
while [ "$i" -lt "$count" ]; do
  entry=$(jq -c ".[$i]" "$EXTERNAL")
  scan=$(external_scan "$(printf '%s' "$entry" | jq -r '.address // ""')" "$(printf '%s' "$entry" | jq -r '.tag // "latest"')")
  printf '%s' "$scan" >"$work/d-ext-scan.json"
  printf '%s' "$entry" | jq -c --slurpfile scan "$work/d-ext-scan.json" '. + {scan: $scan[0]}' >>"$work/external.jsonl"
  i=$((i + 1))
done

# The daily page (story N.2): the daily re-tests of every image over the
# last 30 days, newest day first, one cell per image, day and platform. A cell
# with no record says why: waived on OpenShift (today's reason), or no run
# recorded. A failure carries its stage (STAGE_JQ), never the check's text,
# which can hold cluster names and counts. Without a history: unknown.
daily_status=unknown
: >"$work/daily-runs.jsonl"
echo '[]' >"$work/empty.json"
if [ -n "$HISTORY" ] && [ -d "$HISTORY" ]; then
  daily_status=recorded
  for name in $(jq -r .name "$work/daily-images.jsonl"); do
    for run in "$HISTORY/runs/$name"/*/; do
      [ -f "${run}started.json" ] && [ -f "${run}finished.json" ] || continue
      cases="${run}cases.json"
      [ -f "$cases" ] || cases="$work/empty.json"
      jq -cn --arg dir "$(basename "$run")" --argjson now "$(date +%s)" \
        --slurpfile s "${run}started.json" --slurpfile f "${run}finished.json" --slurpfile c "$cases" "$STAGE_JQ"'
        $s[0] | select(.trigger == "retest" and .timestamp >= ($now - 31 * 86400))
        | { image, timestamp, day: (.timestamp | todate[:10]), url: (.url // null),
            platform: (if ($dir | endswith("-openshift")) then "openshift" else "kind" end),
            passed: ($f[0].passed == true),
            stage: (if $f[0].passed == true then null else ($c[0] | stage) end),
            version: (($f[0].metadata // {}) | platform_text) }' >>"$work/daily-runs.jsonl" 2>/dev/null || continue
    done
  done
fi
jq -n --slurpfile runs "$work/daily-runs.jsonl" --slurpfile images "$work/daily-images.jsonl" --arg status "$daily_status" \
  --argjson now "$(date +%s)" --arg repo "$REPO" "$STAGE_JQ"'
  def cell($i; $p; $today):
    ([ $today[] | select(.image == $i.name and .platform == $p) ] | sort_by(.timestamp) | last) as $r
    | if $r == null then
        (if $p == "openshift" and $i.waiver then { result: "not run", why: ("waived: " + $i.waiver) }
         else { result: "not run", why: "no run recorded" } end)
      elif $r.passed then { result: "passed", url: $r.url }
      else { result: "failed", stage: $r.stage, url: $r.url, issue: issue_url("https://github.com"; $repo; $i.name; $p) } end;
  { generated: ($now | todate), status: (if $status == "unknown" then "unknown" elif ($runs | length) == 0 then "none" else "recorded" end),
    images: [ $images[].name ],
    days: (if $status == "unknown" then [] else
      [ range(0; 30) | ($now - . * 86400 | todate[:10]) as $d
        | [ $runs[] | select(.day == $d) ] as $today
        | [ $images[] as $i | { image: $i.name, kind: cell($i; "kind"; $today), openshift: cell($i; "openshift"; $today) } ] as $cells
        | { date: $d, runs: ([ $today[].url // empty ] | unique), versions: ([ $today[].version // empty ] | unique),
            counts: ([ "kind", "openshift" ] | map(. as $p | { ($p): { passed: ([ $cells[][$p] | select(.result == "passed") ] | length),
                                                                       failed: ([ $cells[][$p] | select(.result == "failed") ] | length),
                                                                       notRun: ([ $cells[][$p] | select(.result == "not run") ] | length) } }) | add),
            failures: [ $cells[] as $c | ("kind", "openshift") as $p | $c[$p] | select(.result == "failed")
                        | { image: $c.image, platform: $p, stage, url, issue } ],
            cells: $cells } ] end) }' >"$OUT/daily.json"

commit=$(git -C "$ROOT" rev-parse HEAD 2>/dev/null || echo unknown)
jq -n --slurpfile images "$work/images.jsonl" --slurpfile stacks "$work/stacks.jsonl" --slurpfile external "$work/external.jsonl" --slurpfile charts "$work/charts.jsonl" \
  --slurpfile products "$work/products.json" --arg generated "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg commit "$commit" --arg repo "$REPO" --argjson offline "$offline" '
  { generated: $generated, commit: $commit, source: ("https://github.com/" + $repo), offline: $offline,
    products: $products[0],
    images: ($images | sort_by(.name)), charts: ($charts | sort_by(.name)), stacks: $stacks, external: $external }' >"$OUT/catalog.json"
echo "site-data: $(jq '.images | length' "$OUT/catalog.json") images ($(jq '[.images[] | select(.visibility == "private")] | length' "$OUT/catalog.json") private) written to $OUT/catalog.json" >&2
