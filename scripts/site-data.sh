#!/usr/bin/env bash
# The catalogue site's data (story S.1, ADR-002 rev 12):
#   scripts/site-data.sh <out-dir>
#
# Writes <out-dir>/catalog.json: every image declared public, with what the
# site shows about it. Nothing on the site is typed in by hand except
# site/external.json; everything else is read here, at generation time, from:
#   - images/<name>/ (image.yaml, Containerfile, the tests) and stacks/
#   - the registry: its releases and their digests (scripts/list-tags.sh, crane)
#   - GitHub: whether each release's build provenance verifies
#     (gh attestation verify), and the daily re-scan's open issue, if any
#   - Red Hat's public catalogue: whether the image is listed there
#   - for each image used from elsewhere (site/external.json): a scan of it
#     with grype, which reads Red Hat Hardened Images where trivy cannot
#   - the newest release itself: its container configuration and size (crane),
#     its signature and its signed SBOMs (cosign), and a scan of it for
#     vulnerabilities of every severity (trivy; grype where trivy reads no
#     operating-system packages), all with the pinned tools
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
# Also writes <out-dir>/daily.json (the daily page, story N.2: the daily
# re-tests of the last 30 days) and <out-dir>/details/<name>.json (configuration, SBOM packages, scan
# findings, test history) and <out-dir>/sbom/<name>.<kind>.spdx.json (the signed SBOMs, for
# download).
#
# An image that is not declared public (staging.visibility) is left out.
# Where a source cannot be read the value is "unknown". It is never the
# favourable answer: nothing is "verified" or "listed" unless it was seen.
#
# SITE_OFFLINE=1 skips the registry, GitHub and Red Hat (the unit tests).
# SITE_IMAGES_DIR, SITE_STACKS_DIR, SITE_EXTERNAL point at other inputs;
# SITE_HISTORY_DIR at a checkout of the history branch (read even offline).
set -euo pipefail

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd)

OUT=${1:?usage: site-data.sh <out-dir>}
IMAGES=${SITE_IMAGES_DIR:-$ROOT/images}
STACKS=${SITE_STACKS_DIR:-$ROOT/stacks}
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
  # A release tag is <upstream version>-<release number>. Newest first.
  for tag in $(printf '%s\n' "$tags" | grep -E -- '-[0-9]+$' | grep -v '^sha256-' | sort -Vr | sed -n "1,${MAX_RELEASES}p"); do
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
SHARED_INPUTS="tools.env scripts/build-image.sh scripts/fetch-source.sh scripts/prefetch.sh scripts/sources-sbom.sh scripts/lib.sh tools/hermeto"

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
          publishRun: ([ $runs[0][] | select(.trigger == "publish" and ((.ref // "") | endswith("@" + $r.digest))) | .url // empty ][0] // null),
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

cosign() { "$ENGINE" run --rm "$COSIGN_IMAGE" "$@" --certificate-identity-regexp "$SIGNER_RE" --certificate-oidc-issuer "$ISSUER"; }

# details <name> <repository> <digest of the newest release, or empty>
# Writes details/<name>.json and the SBOM files, and prints the scan summary
# for the catalogue. Whatever cannot be read stays "unknown" with no numbers:
# an unread scan must never look like a clean one.
details() {
  local name=$1 repo=$2 digest=$3 ref n total kind tool count files scanner assessed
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

    # A scan of the newest release, every severity, fixable or not. The CVE
    # gate at build time is narrower: fixable critical and high only.
    # trivy first. Where it read no operating-system packages (its output has
    # no "os-pkgs" result: it logs "Unsupported os" for a Red Hat Hardened
    # Images base, seen on valkey 2026-12-11), grype scans the image, as it
    # does the ones in site/external.json, and what trivy did read (the
    # compiled-in sources list) is kept. The test is what trivy says it read,
    # not the base's name, so a base nobody thought of is caught too. Where
    # neither scanner read them the release is "not-assessed", with no
    # numbers: zero findings from a scanner that read nothing is not a result.
    mkdir -p "$TRIVY_CACHE" "$GRYPE_CACHE"
    if "$ENGINE" run --rm -v "$TRIVY_CACHE:/root/.cache/trivy" "$TRIVY_IMAGE" image --platform linux/amd64 \
      --scanners vuln --no-progress --format json "$ref" >"$work/scan.json" 2>/dev/null &&
      jq -e '.SchemaVersion' "$work/scan.json" >/dev/null 2>&1; then
      scanner="trivy $(printf '%s' "${TRIVY_IMAGE%@*}" | sed 's/.*://')"
      assessed=true
      jq -c '[ .Results[]? | .Type as $type | .Vulnerabilities[]?
               | { id: .VulnerabilityID, severity: .Severity, pkg: .PkgName, installed: .InstalledVersion,
                   fixed: (.FixedVersion // ""), title: (.Title // ""), kind: $type } ]' "$work/scan.json" >"$work/found.json"
      if ! jq -e 'any(.Results[]?; .Class == "os-pkgs")' "$work/scan.json" >/dev/null 2>&1; then
        assessed=false
        if "$ENGINE" run --rm -v "$GRYPE_CACHE:/db" -e GRYPE_DB_CACHE_DIR=/db "$GRYPE_IMAGE" "registry:$ref" -o json >"$work/grype.json" 2>/dev/null &&
          jq -e '.matches and ((.distro.name // "") != "")' "$work/grype.json" >/dev/null 2>&1; then
          assessed=true
          scanner="grype $(jq -r '.descriptor.version // ""' "$work/grype.json") (operating system packages) and $scanner"
          jq -c --slurpfile trivy "$work/found.json" '
            [ .matches[] | .vulnerability as $v
              | { id: $v.id, severity: (($v.severity // "unknown") | ascii_upcase), pkg: .artifact.name, installed: .artifact.version,
                  fixed: (if ($v.fix.state // "") == "fixed" then (($v.fix.versions // []) | join(", ") | if . == "" then "yes" else . end) else "" end),
                  title: (($v.description // "") | .[0:200]), kind: .artifact.type } ] + $trivy[0]' "$work/grype.json" >"$work/found-all.json"
          mv "$work/found-all.json" "$work/found.json"
        fi
      fi
      if [ "$assessed" = true ]; then
        scan=$(jq -c --arg scanner "$scanner" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
          def rank: {"CRITICAL": 0, "HIGH": 1, "MEDIUM": 2, "LOW": 3} [.] // 4;
          (unique_by([.id, .pkg]) | sort_by([(.severity | rank), .pkg, .id])) as $f
          | { status: "scanned", scanner: $scanner, scannedAt: $at, total: ($f | length),
              bySeverity: ($f | group_by(.severity) | map({(.[0].severity): length}) | add // {}),
              fixableCriticalHigh: ([$f[] | select((.severity == "CRITICAL" or .severity == "HIGH") and .fixed != "")] | length),
              findings: $f }' "$work/found.json")
        summary=$(printf '%s' "$scan" | jq -c 'del(.findings)')
      else
        scan='{"status":"not-assessed","findings":null}'
        summary='{"status":"not-assessed"}'
      fi
    fi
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
                                         timestamp: .timestamp, tag: .tag } } else {} end) end),
        runs: $runs, grid: grid($runs[:30]) }' "$work/runs.jsonl"
}

: >"$work/images.jsonl"
for dir in "$IMAGES"/*/; do
  dir=${dir%/}
  [ -f "$dir/image.yaml" ] || continue
  name=$(basename "$dir")
  json=$("$ROOT/scripts/yaml-to-json.sh" "$dir/image.yaml" 2>/dev/null) ||
    die "could not read $dir/image.yaml; fix it, the image is not skipped"
  printf '%s' "$json" | jq -e 'type == "object" and (.name | type == "string")' >/dev/null 2>&1 ||
    die "$dir/image.yaml is not an image manifest; fix it, the image is not skipped"
  [ "$(printf '%s' "$json" | jq -r '.staging.visibility // "private"')" = "public" ] || continue
  printf '%s' "$json" | jq -c '{name, waiver: (.test.openshiftWaiver.reason // null)}' >>"$work/daily-images.jsonl"

  cf="$dir/Containerfile"
  base_registry=$(sed -n 's/^ARG BASE_REGISTRY=//p' "$cf" | head -n 1)
  base_image=$(sed -n 's/^ARG BASE_IMAGE=//p' "$cf" | head -n 1)
  base_tag=$(sed -n 's/^ARG BASE_TAG=//p' "$cf" | head -n 1)
  go_tag=$(sed -n 's/^ARG GO_TAG=//p' "$cf" | head -n 1)
  smoke=pod
  [ ! -e "$dir/smoke/deploy.sh" ] || smoke=own-deployment
  repo="$PREFIX/$name"

  # Each lookup is run on its own line, so that one that fails stops the
  # script here; inside the jq command below its failure would be lost.
  stacks=$(stacks_of "$name")
  redhat=$(redhat_status "$name" "$(printf '%s' "$json" | jq -r '.redhat.componentId // ""')")
  rels=$(releases "$repo")
  found=$(findings "$name")
  scan=$(details "$name" "$repo" "$(printf '%s' "$rels" | jq -r '.[0].digest // ""')")
  container=$(jq -c '.container | if . == null then null else {architecture, size, created} end' "$OUT/details/$name.json")
  signature=$(jq -r '.signature' "$OUT/details/$name.json")
  excepted=$(exceptions "$dir" "$name")
  hist=$(history_of "$name")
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
    --arg repo "$repo" \
    --arg base "$base_registry/$base_image" --arg base_digest "${base_tag#*@}" \
    --arg go "${go_tag%@*}" --arg smoke "$smoke" \
    --arg functional "$(functional_text "$dir")" \
    --argjson stacks "$stacks" --argjson redhat "$redhat" \
    --argjson releases "$rels" --argjson findings "$found" --argjson exceptions "$excepted" \
    --argjson scan "$scan" --argjson container "$container" --arg signature "$signature" \
    --argjson tests "$(printf '%s' "$hist" | jq -c .summary)" '
    { name, displayName, summary, description,
      tags: (.tags // []),
      repository: $repo,
      upstream: { repo: .upstream.repo, version: .upstream.version, commit: .upstream.commit, license: .upstream.license },
      consumers: (.consumers // []),
      deviations: [ (.deviations // [])[] | { reason, fixes: (.fixes // []), bumps: (.bumps // []), upstreamPR } ],
      base: { image: $base, digest: $base_digest },
      toolchain: (if $go == "" then null else ("Go " + $go) end),
      checks: { smoke: $smoke, functional: (if $functional == "" then null else $functional end) },
      stacks: $stacks, redhat: $redhat, releases: $releases, findings: $findings,
      scan: $scan, exceptions: $exceptions, container: $container, signature: $signature, tests: $tests }' >>"$work/images.jsonl"
done
[ -s "$work/images.jsonl" ] || die "no image under $IMAGES is declared public; the site would be empty"

: >"$work/stacks.jsonl"
for sdir in "$STACKS"/*/; do
  [ -f "${sdir}images" ] || continue
  grep -v '^[[:space:]]*#' "${sdir}images" | tr -d '[:blank:]' | grep . | jq -R . |
    jq -cs --arg name "$(basename "$sdir")" '{name: $name, images: .}' >>"$work/stacks.jsonl"
done

# external_scan <address> <tag>: a scan of an image we use from elsewhere, with
# grype. The build gate's scanner, trivy, does not recognise the packages of
# Red Hat Hardened Images and reports nothing for them; grype does (seen
# 2026-11-28: it reproduces Red Hat's own published scan). Same rule as for our
# images: what cannot be read is "unknown", with no numbers.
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
  mkdir -p "$GRYPE_CACHE"
  if "$ENGINE" run --rm -v "$GRYPE_CACHE:/db" -e GRYPE_DB_CACHE_DIR=/db "$GRYPE_IMAGE" "registry:$address@$digest" -o json >"$work/grype.json" 2>/dev/null &&
    jq -e '.matches' "$work/grype.json" >/dev/null 2>&1; then
    jq -c --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg digest "$digest" --arg version "$version" --arg tag "$tag" '
      ([ .matches[] | { id: .vulnerability.id, severity: (.vulnerability.severity | ascii_upcase),
                        fixed: ((.vulnerability.fix.state // "") == "fixed") } ]
       | group_by(.id) | map({ id: .[0].id, severity: .[0].severity, fixed: (map(.fixed) | any) })) as $f
      | { status: "scanned", scanner: ("grype " + (.descriptor.version // "")), scannedAt: $at,
          tag: $tag, version: $version, digest: $digest, recognised: ((.distro.name // "") != ""),
          total: ($f | length),
          bySeverity: ($f | group_by(.severity) | map({(.[0].severity): length}) | add // {}),
          fixableCriticalHigh: ([$f[] | select((.severity == "CRITICAL" or .severity == "HIGH") and .fixed)] | length) }
      | if .recognised then . else {status: "unknown"} end' "$work/grype.json"
  else
    echo '{"status":"unknown"}'
  fi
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

# The daily page (story N.2): the daily re-tests of the public images over the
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
jq -n --slurpfile images "$work/images.jsonl" --slurpfile stacks "$work/stacks.jsonl" --slurpfile external "$work/external.jsonl" \
  --arg generated "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg commit "$commit" --arg repo "$REPO" --argjson offline "$offline" '
  { generated: $generated, commit: $commit, source: ("https://github.com/" + $repo), offline: $offline,
    images: ($images | sort_by(.name)), stacks: $stacks, external: $external }' >"$OUT/catalog.json"
echo "site-data: $(jq '.images | length' "$OUT/catalog.json") public images written to $OUT/catalog.json" >&2
