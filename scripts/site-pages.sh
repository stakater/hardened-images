#!/usr/bin/env bash
# The catalogue site's static pages (story S.2):
#   scripts/site-pages.sh <out-dir>
#
# Reads what scripts/site-data.sh wrote into <out-dir> (catalog.json and
# details/<name>.json) and writes, for search engines, AI assistants and
# anyone without JavaScript:
#   - products/<id>/index.html: one page per product (catalog.json .products),
#     plain HTML with every section the owner listed on 2026-12-31: versions
#     and architectures, where each release was tested, vulnerability status
#     and its date, SBOM, signatures and provenance, upstream source,
#     installation, Helm chart, support lifecycle and remediation,
#     sovereignty, migration from upstream's image; its own title, meta
#     description, canonical URL, Open Graph tags and JSON-LD
#   - products/<id>/index.md: the same page as markdown (llmstxt.org)
#   - sitemap.xml, robots.txt and llms.txt
#   - the product cards of the catalogue, into index.html (which make site
#     copies first) at its marker line
#
# Every value comes from the data; where there is none the page says "Not yet
# available" or that it could not be read, never the favourable answer. A
# platform is named only for a recorded passing run ("passed on OpenShift
# <version> on <date>", ADR-010 rev 4). No page names an address that pulls
# an image without credentials (ADR-002 rev 24): commands use $IMAGE, the
# address Stakater gives a customer. Every value is HTML-escaped.
#
# SITE_BASE_URL: the site's address, for canonical URLs, the sitemap and
# llms.txt (default https://stakater.github.io/hardened-images/).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

OUT=${1:?usage: site-pages.sh <out-dir>}
BASE=${SITE_BASE_URL:-https://stakater.github.io/hardened-images/}
case "$BASE" in */) ;; *) BASE="$BASE/" ;; esac
CATALOG="$OUT/catalog.json"

die() {
  echo "site-pages: $*" >&2
  exit 1
}
[ -f "$CATALOG" ] || die "no $CATALOG; run scripts/site-data.sh first"
jq -e '(.products | type == "array" and length > 0) and (.images | type == "array")' "$CATALOG" >/dev/null ||
  die "$CATALOG has no products; it was not written by this site-data.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# The page, as HTML (mode html) or markdown (mode md), from one product's
# context: {site, product, images: [catalogue entry + slim details], charts}.
# shellcheck disable=SC2016 # jq source, not shell
PAGE_JQ='
def h: tostring | @html;
def day: if type == "number" then todate[:10] elif type == "string" then .[:10] else "" end;
def when: if type == "string" then (.[:16] | sub("T"; " ")) + " UTC" else "" end;
def plural($n; $one; $many): "\($n) " + (if $n == 1 then $one else $many end);
def na: "Not yet available.";
def foundation:
  if . == null then "Not yet available"
  elif test("/ubi[0-9]+/ubi-(micro|minimal)$") then (capture("/ubi(?<v>[0-9]+)/ubi-(?<k>micro|minimal)$") | "UBI \(.v) \(.k | (.[:1] | ascii_upcase) + .[1:])")
  elif test("/ubi[0-9]+/ubi$") then (capture("/ubi(?<v>[0-9]+)/") | "UBI \(.v)")
  elif test("/ubi[0-9]+/") then (capture("/ubi(?<v>[0-9]+)/(?<n>.+)$") | "UBI \(.v), \(.n)")
  elif test("/hi/") then (capture("/hi/(?<n>.+)$") | "Red Hat Hardened Images, \(.n)")
  else . end;
def temporary: [ (.exceptions // [])[] | select(.temporary) ];
def allRan($s): (($s.scanners // []) | length) > 0 and all(($s.scanners // [])[]; .state != "failed") and ($s.grypeSources != false);
# The only result that may be called clean, as site/app.js clean(): scanned,
# nothing fixable critical or high by either scanner, both ran, no temporary exception.
def clean($img): ($img.scan.status == "scanned") and ($img.scan.fixableCriticalHigh == 0) and allRan($img.scan) and (($img | temporary | length) == 0);
def latest: (.releases // [])[0];
def evidence:
  if .signature == "verified" and .sbom == "verified" and ((latest // {}).provenance == "verified") then "verified"
  elif .signature == "unknown" or .sbom == "unknown" or latest == null or (latest.provenance == "unknown") then "unknown"
  else "partial" end;
def platformLine:
  if .platform == "openshift" then "Passed on OpenShift \(.version)" + (if .kubernetes then " (Kubernetes \(.kubernetes))" else "" end)
  else "Passed on Kubernetes \(.version) (kind)" end
  + " on \(.timestamp | day)" + (if .tag then ", release \(.tag)" else "" end);
def vulnLine:
  .scan as $s
  | if $s.status == "scanned" then
      (if clean(.) then "No fixable critical or high vulnerability"
       elif ($s.fixableCriticalHigh - ($s.fixableCriticalHighExcepted // 0)) > 0 then plural($s.fixableCriticalHigh - ($s.fixableCriticalHighExcepted // 0); "fixable critical or high vulnerability"; "fixable critical or high vulnerabilities")
         + (if ($s.fixableCriticalHighExcepted // 0) > 0 then ", and \($s.fixableCriticalHighExcepted) more under a temporary exception" else "" end)
       elif (temporary | length) > 0 then plural(temporary | length; "known vulnerability"; "known vulnerabilities") + " under a temporary exception"
       else "Not a full scan: one of the two scanners did not run" end)
      + "; \($s.total) detected in all ("
      + ([ ["CRITICAL","HIGH","MEDIUM","LOW","NEGLIGIBLE","UNKNOWN"][] as $k | select($s.bySeverity[$k]) | "\($s.bySeverity[$k]) \($k | ascii_downcase)" ] | join(", ") | if . == "" then "none" else . end)
      + "), by \($s.scanner), assessed \($s.scannedAt | when)"
    elif $s.status == "not-assessed" then "Not assessed: no scanner could read the operating system packages of the newest release. That is not a clean result."
    else "The newest release could not be scanned when this page was generated. That is not a clean result." end;
def crossplaneKind: if (.name | startswith("function-")) then "Function" else "Provider" end;
def installText:
  (latest) as $r
  | if $r == null then null
    elif .kind == "xpkg" then
      "# IMAGE: the address Stakater gave you for \(.name). Create the pull secret stakater-pull from your Stakater credentials.\n"
      + "apiVersion: pkg.crossplane.io/v1\nkind: \(crossplaneKind)\nmetadata:\n  name: \(.name)\nspec:\n  package: $IMAGE@\($r.digest)\n  packagePullSecrets:\n    - name: stakater-pull"
    else
      "# IMAGE: the address Stakater gave you for \(.name). Log in with your Stakater credentials first.\n"
      + "podman login \"${IMAGE%%/*}\"\npodman pull \"$IMAGE@\($r.digest)\"\n\n"
      + "# In Kubernetes, by digest, with a pull secret made from the same credentials:\n"
      + "spec:\n  imagePullSecrets:\n    - name: stakater-pull\n  containers:\n    - name: \(.name)\n      image: $IMAGE@\($r.digest)"
    end;
def verifyText($ref):
  "REF=\($ref)\n"
  + "ID=\u0027^https://github.com/stakater/(hardened|certified)-images/\\.github/workflows/build-certify\\.yaml@refs/heads/main$\u0027\n"
  + "ISSUER=https://token.actions.githubusercontent.com\n"
  + "cosign verify \"$REF\" --certificate-identity-regexp \"$ID\" --certificate-oidc-issuer \"$ISSUER\"\n"
  + "cosign verify-attestation --type spdxjson \"$REF\" --certificate-identity-regexp \"$ID\" --certificate-oidc-issuer \"$ISSUER\"\n"
  + "gh attestation verify \"oci://$REF\" --repo stakater/hardened-images \\\n  --signer-workflow stakater/hardened-images/.github/workflows/build-certify.yaml";

# The facts of the page, the same for HTML and markdown: a list of sections,
# each {id, title, intro, rows: [{image, text|code|list}], after}.
def sections($site):
  .product as $p | .images as $imgs | .charts as $charts
  | ($imgs | length > 1) as $many
  | [
    { id: "versions", title: "Versions and architectures",
      intro: (if $many then "This product is \(plural($imgs | length; "image"; "images")): one per version or part. Each is released as <upstream version>-<release>; pin the digest, not the tag." else "Pin the digest, not the tag. A release is <upstream version>-<release>; the number goes up with each rebuild of the same upstream version." end),
      rows: [ $imgs[] | latest as $r | { image: .name, href: "../../image.html?name=\(.name | @uri)", href: "../../image.html?name=\(.name | @uri)",
        list: (if $r == null then ["No release could be read from the registry when this page was generated."] else
          [ "Newest release: \($r.tag)", "Digest: \($r.digest)",
            "Built: " + (if .container.created then (.container.created | day) else na end),
            "Architecture: " + (if .container.architecture then "linux/\(.container.architecture)" else na end),
            "Size: " + (if .size then "\((.size / 1048576) | round) MB" else na end),
            "Earlier releases listed: " + ((.releases[1:] | map(.tag) | join(", ")) | if . == "" then "none" else . end) ] end),
        tags: [ .name as $n | (.releases // [])[] | { href: "../../image.html?name=\($n | @uri)#release-\(.tag | @uri)", text: .tag } ] } ],
      after: "Architectures: linux/amd64 only (ADR-002 rule 8); no other architecture is built yet." },
    { id: "tested", title: "Tested on Kubernetes and OpenShift",
      intro: "Every release is deployed on a test cluster with no route to the internet, under restricted pod security or the security profile its evidence page names, and its functional test is run. Below are the platforms and versions each image passed on, from its recorded test history (the last 90 days). Stakater publishes no support matrix: these are recorded runs, not a support statement.",
      rows: [ $imgs[] | { image: .name, href: "../../image.html?name=\(.name | @uri)",
        list: (if (.tests.status // "unknown") == "unknown" then ["The test history could not be read when this page was generated. That is not a passing result."]
               elif ((.tests.passedOn // []) | length) == 0 then ["No passing run recorded in the last 90 days."]
               else [ .tests.passedOn[] | platformLine ] end) } ] },
    { id: "vulnerabilities", title: "Vulnerability status",
      intro: "A scan of each newest release by trivy and grype, the build gate'"'"'s two scanners, when this page was generated (every day, after the daily re-scan). A finding is fixable if either scanner says a fix exists; the build gate refuses a fixable critical or high one.",
      rows: [ $imgs[] | { image: .name, href: "../../image.html?name=\(.name | @uri)",
        list: ([ vulnLine ]
          + [ temporary[] | "Temporary exception: \(.vulnerability)" + (if .expires then " until \(.expires | day)" else "" end) + ", accepted by a named owner" ]
          + (if .findings.status == "open" then ["The daily re-scan has an open finding: \(.findings.url)"] else [] end)) } ] },
    { id: "evidence", title: "SBOM, signatures and provenance",
      intro: "Each release is signed by this repository'"'"'s pipeline (Sigstore, keyless), with two signed SBOMs (what is in the image, and every build input) and SLSA build provenance. Checked for the newest release when this page was generated:",
      rows: [ $imgs[] | latest as $r | { image: .name, href: "../../image.html?name=\(.name | @uri)",
        list: [ "Signature: " + ({verified: "verifies", none: "did not verify", unknown: "could not be checked"}[.signature // "unknown"] // "could not be checked"),
                "SBOM attestations: " + ({verified: "verify", none: "none verified", unknown: "could not be checked"}[.sbom // "unknown"] // "could not be checked"),
                "Build provenance: " + (if $r == null then "could not be checked" else ({verified: "verifies", none: "did not verify", unknown: "could not be checked"}[$r.provenance] // "could not be checked") end) ],
        links: [ (.sbomFiles // [])[] | { href: "../../\(.file)", text: "SBOM (\(.kind)), SPDX, \(.packages) packages" } ] } ],
      code: (($imgs | map(select(latest != null)) | first) as $i | if $i then verifyText("$IMAGE@\($i | latest | .digest)") else null end),
      after: "cosign 3 or newer is needed. Verifying a signature uses Sigstore'"'"'s public transparency log." },
    { id: "source", title: "Upstream source",
      intro: "Built from upstream'"'"'s source at a pinned commit, with the network off during the build. Nothing of upstream'"'"'s code is changed, except where a deviation below says so.",
      after: "What each licence lets you do: https://github.com/stakater/hardened-images/blob/main/docs/licences-tldr.md",
      rows: [ $imgs[] | { image: .name, href: "../../image.html?name=\(.name | @uri)",
        list: ([ "Repository: \(.upstream.repo)", "Version: \(.upstream.version)", "Pinned commit: \(.upstream.commit)", "Licence: \(.upstream.license)" ]
          + (if (.deviations | length) == 0 then ["Deviations: none, built from upstream'"'"'s release as it is"]
             else [ .deviations[] | "Patched ahead of upstream: " + (.bumps | join(", ")) + (if (.fixes | length) > 0 then " (fixes " + (.fixes | join(", ")) + ")" else "" end) ] end)) } ] },
    { id: "install", title: "Installation",
      intro: "Every artifact is private: you pull it with the credentials Stakater gives you, by digest. IMAGE is the address Stakater gives you for each image.",
      rows: [ $imgs[] | { image: .name, href: "../../image.html?name=\(.name | @uri)",
        list: (if latest == null then ["No release could be read; ask Stakater for the digest."] else
          [ "Runs as: " + (if .container.user then "UID \(.container.user) (any UID in group 0 also works)" else na end) ]
          + (if (.container.ports // []) | length > 0 then ["Ports: " + (.container.ports | join(", "))] else [] end) end),
        code: installText } ],
      after: "To keep the digest current, see the settings for Renovate, Dependabot, Flux and Argo CD: \($site.source)/blob/main/docs/consuming-releases.md" },
    { id: "helm", title: "Helm chart",
      intro: (if ($charts | length) == 0 then "No Helm chart from Stakater for this product yet. Not yet available." else "A Helm chart from Stakater, private like the images. Its defaults run Stakater'"'"'s images by approved digest, so no image value needs setting. Every value it changes from upstream'"'"'s chart is recorded with its reason." end),
      rows: [ $charts[] | { image: "Chart \(.name)",
        list: ([ "Version: \(.chart.version // "unknown")" + (if .chart.appVersion then ", app \(.chart.appVersion)" else "" end),
                 (if .source == "stakater" then "Written by Stakater: no upstream chart passed the bar" else "Wraps upstream'"'"'s chart \(.upstream.chart // "unknown") \(.upstream.version // "")" end),
                 "Runs: " + ([ .images[]?.name ] | join(", ")) ]
          + [ (.tests // [])[] | "Chart test with \(.image)" + (if .helmTest then ", and its helm test" else "" end) ]) } ] },
    { id: "lifecycle", title: "Support lifecycle and remediation",
      intro: "What Stakater commits to for every image in the catalogue (ADR-002 rule 4, the patch SLA):",
      list: [ "Fixable CRITICAL vulnerabilities within 7 days, fixable HIGH within 30 days; upstream minor releases within 30 days. The clock starts on the day a fix is available, in UBI or in upstream, whichever applies.",
              "The CVE gate fails a build on a fixable CRITICAL or HIGH vulnerability, by either of two scanners.",
              "Every published release is re-scanned every day; a new finding opens an issue and a prepared fix pull request, which a person reviews.",
              "One stream per image: the latest admitted upstream version. An admitted image is a permanent patching commitment.",
              "End-of-support dates per version: not yet available." ] },
    { id: "sovereignty", title: "Sovereignty",
      list: ([ "Built from upstream'"'"'s source in Stakater'"'"'s own pipeline, in a public repository, with no network during the build: nothing is re-tagged from another vendor'"'"'s binaries.",
               "Runtime base: " + ([ $imgs[].base.image | foundation ] | unique | join(", ") | if . == "" then na else . end) + ", pinned by digest.",
               "Not distributed or certified through Red Hat (since 2026-12-28): you get it from Stakater, with Stakater'"'"'s evidence.",
               "Tested with no route to the internet, as it would run in an air-gapped cluster.",
               "Referenced by digest: a copy into your own registry keeps the same digest, and the signatures and attestations can be copied with it (cosign copy). The factory does not test such a copy.",
               "Where the registry you pull from is hosted, and any data-residency statement: not yet available." ]) },
    { id: "migration", title: "Migrating from upstream'"'"'s image",
      intro: "Replace upstream'"'"'s image reference with $IMAGE@<digest>, add the pull secret, and check each difference below.",
      rows: [ $imgs[] | { image: .name, href: "../../image.html?name=\(.name | @uri)",
        list: ((if .upstreamImage then ["Upstream'"'"'s image: \(.upstreamImage)"]
                elif .noUpstreamImage then ["Upstream publishes no image: \(.noUpstreamImage)"]
                else ["Upstream'"'"'s image: not yet available"] end)
          + (if .container.entrypoint then ["Entrypoint here: " + (.container.entrypoint | join(" "))] else [] end)
          + (if (.parity | length) > 0 then [ .parity[] | "Differs in \(.difference): \(.reason)" ]
             elif .upstreamImage then ["No difference from upstream'"'"'s image is recorded: entrypoint, command, user and the paths charts call match (checked on every build)."]
             else [] end)) } ] }
  ];

def title: .product.name + " – hardened " + (if (.images | length) > 1 then "images" elif (.images | length) == 1 then "image" else "" end)
  + (if (.charts | length) > 0 then (if (.images | length) > 0 then " and " else "" end) + "Helm chart" else "" end) + " · Stakater Hardened Artifacts";
def description: (.product.summary // .product.name) + ". Versions, test results on Kubernetes and OpenShift, vulnerability status, SBOM, signatures and provenance, installation and migration.";
def url($site): $site.base + "products/" + .product.id + "/";
def jsonld($site):
  { "@context": "https://schema.org", "@type": "SoftwareApplication",
    name: ("Stakater Hardened " + .product.name), description: description, url: url($site),
    applicationCategory: "DeveloperApplication", applicationSubCategory: .product.category, operatingSystem: "Linux",
    publisher: { "@type": "Organization", name: "Stakater", url: "https://www.stakater.com/" } }
  + (if (.images | length) > 0 then { softwareVersion: ((.images[0] | latest | .tag) // .images[0].upstream.version),
       license: ([ .images[].upstream.license ] | unique | join(", ")),
       isBasedOn: [ .images[].upstream | { "@type": "SoftwareSourceCode", codeRepository: .repo, version: (.version | tostring) } ] | unique } else {} end);

def html:
  .site as $site | sections($site) as $sections
  | "<!doctype html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n"
  + "<title>\(title | h)</title>\n<meta name=\"description\" content=\"\(description | h)\">\n"
  + "<link rel=\"canonical\" href=\"\(url($site) | h)\">\n"
  + "<link rel=\"alternate\" type=\"text/markdown\" href=\"index.md\">\n"
  + "<meta property=\"og:type\" content=\"website\">\n<meta property=\"og:site_name\" content=\"Stakater Hardened Artifacts\">\n"
  + "<meta property=\"og:title\" content=\"\(title | h)\">\n<meta property=\"og:description\" content=\"\(description | h)\">\n<meta property=\"og:url\" content=\"\(url($site) | h)\">\n"
  + "<link rel=\"icon\" type=\"image/svg+xml\" href=\"../../logo.svg\">\n<link rel=\"stylesheet\" href=\"../../style.css\">\n"
  + "<script type=\"application/ld+json\">\(jsonld($site) | tojson | gsub("<"; "\\u003c"))</script>\n</head>\n"
  + "<body data-page=\"product\">\n<header class=\"top\">\n  <div class=\"wrap\">\n    <a class=\"brand\" href=\"../../index.html\">\n      <img src=\"../../logo.svg\" alt=\"\" width=\"40\" height=\"40\">\n      <span>Stakater Hardened Artifacts</span>\n    </a>\n    <nav class=\"nav\" aria-label=\"Sections\">\n      <a aria-current=\"page\" href=\"../../index.html#images\">Images</a>\n      <a href=\"../../charts.html\">Charts</a>\n      <a href=\"../../index.html#stacks\">Stacks</a>\n      <a href=\"../../index.html#redhat\">Used from Red Hat</a>\n      <a href=\"../../daily.html\">Daily tests</a>\n    </nav>\n    <a class=\"source\" href=\"https://github.com/stakater/hardened-images\">Source on GitHub</a>\n  </div>\n</header>\n"
  + "<nav class=\"wrap crumb\" aria-label=\"Breadcrumb\"><a href=\"../../index.html\">Images</a> <span aria-hidden=\"true\">/</span> <span>\(.product.name | h)</span></nav>\n"
  + "<main class=\"wrap product\">\n<section class=\"stack\">\n<p class=\"category\">\(.product.category | h)</p>\n<h1>\(.product.name | h)</h1>\n"
  + "<p class=\"lede\">\((.product.summary // "") | h)</p>\n"
  + "<p class=\"access\"><strong>Get access: </strong>every artifact is delivered to Stakater customers with credentials, signed and with its evidence. <a href=\"https://www.stakater.com/contact/\">Request access →</a></p>\n"
  + "<nav class=\"toc\" aria-label=\"On this page\">" + ([ $sections[] | "<a href=\"#\(.id)\">\(.title | h)</a>" ] | join(" ")) + "</nav>\n"
  + "<p class=\"small\">Full evidence of each image (every release, the SBOM packages, every finding, the test history): "
  + ([ .images[] | "<a href=\"../../image.html?name=\(.name | @uri)\">\(.name | h)</a>" ] | join(", ") | if . == "" then "none" else . end) + ".</p>\n</section>\n"
  + ([ $sections[] |
      "<section class=\"card\" id=\"\(.id)\">\n<h2>\(.title | h)</h2>\n"
      + (if .intro then "<p class=\"soft\">\(.intro | h)</p>\n" else "" end)
      + (if .list then "<ul class=\"dots\">" + ([ .list[] | "<li>\(h)</li>" ] | join("")) + "</ul>\n" else "" end)
      + ([ (.rows // [])[] |
          "<div class=\"inner\"><h3 class=\"mono\">" + (if .href then "<a href=\"\(.href | h)\">\(.image | h)</a>" else (.image | h) end) + "</h3><ul class=\"dots\">" + ([ .list[] | "<li>\(h)</li>" ] | join("")) + "</ul>"
          + (if (.tags // []) | length > 0 then "<p class=\"small\">Each release, with what changed in it: " + ([ .tags[] | "<a href=\"\(.href | h)\">\(.text | h)</a>" ] | join(", ")) + "</p>" else "" end)
          + ([ (.links // [])[] | "<a class=\"button\" href=\"\(.href | h)\">\(.text | h)</a> " ] | join(""))
          + (if .code then "<pre>\(.code | h)</pre>" else "" end) + "</div>\n" ] | join(""))
      + (if .code then "<pre>\(.code | h)</pre>\n" else "" end)
      + (if .after then "<p class=\"small\">\(.after | h)</p>\n" else "" end)
      + "</section>\n" ] | join(""))
  + "</main>\n<footer class=\"wrap\" id=\"foot\"><span>Generated \($site.generated | when) from <a href=\"\($site.source | h)/tree/\($site.commit | h)\">commit \($site.commit[:7] | h)</a>.</span> <span>Every statement on this page comes from the repository, the registry, the test history or the scan at that time.</span></footer>\n</body>\n</html>\n";

def md:
  .site as $site | sections($site) as $sections
  | "# \(.product.name)\n\n> \(.product.summary // .product.name)\n\n"
  + "Category: \(.product.category). Page: \(url($site)). Every artifact is private: delivered to Stakater customers with credentials. Request access: https://www.stakater.com/contact/\n\n"
  + ([ $sections[] |
      "## \(.title)\n\n" + (if .intro then "\(.intro)\n\n" else "" end)
      + (if .list then ([ .list[] | "- \(.)" ] | join("\n")) + "\n\n" else "" end)
      + ([ (.rows // [])[] | "### " + (if .href then "[\(.image)](\(.href))" else .image end) + "\n\n" + ([ .list[] | "- \(.)" ] | join("\n")) + "\n"
          + ([ (.links // [])[] | "- [\(.text)](\(.href))" ] | join("\n") | if . == "" then "" else . + "\n" end)
          + (if .code then "\n```\n\(.code)\n```\n" else "" end) + "\n" ] | join(""))
      + (if .code then "```\n\(.code)\n```\n\n" else "" end)
      + (if .after then "\(.after)\n\n" else "" end) ] | join(""));

if $mode == "html" then html else md end
'

jq -c --arg base "$BASE" '{base: $base, generated, commit, source}' "$CATALOG" >"$work/site.json"
mkdir -p "$OUT/products"
count=$(jq '.products | length' "$CATALOG")
i=0
while [ "$i" -lt "$count" ]; do
  jq -c ".products[$i]" "$CATALOG" >"$work/product.json"
  id=$(jq -r .id "$work/product.json")
  [[ "$id" =~ ^[a-z0-9][a-z0-9._-]*$ ]] || die "product id '$id' is not a safe path"
  # Each image of the product: its catalogue entry, and from its details only
  # what the page needs (the container's configuration and the SBOM files).
  : >"$work/images.jsonl"
  for name in $(jq -r '.images[]' "$work/product.json"); do
    d="$OUT/details/$name.json"
    [ -f "$d" ] || die "no $d for product $id"
    jq -c --arg n "$name" --slurpfile d "$d" '.images[] | select(.name == $n)
      | . + { size: (.container.size // null), container: (if $d[0].container then ($d[0].container | del(.labels)) else null end),
              sbomFiles: ($d[0].sbom.files // [] | sort_by(.kind != "image")) }' "$CATALOG" >>"$work/images.jsonl"
  done
  jq -c --slurpfile p "$work/product.json" '[ .charts[] | select(.name as $n | $p[0].charts | index($n) != null) ]' "$CATALOG" >"$work/charts.json"
  jq -n --slurpfile site "$work/site.json" --slurpfile p "$work/product.json" --slurpfile i "$work/images.jsonl" --slurpfile c "$work/charts.json" \
    '{site: $site[0], product: $p[0], images: $i, charts: $c[0]}' >"$work/ctx.json"
  mkdir -p "$OUT/products/$id"
  jq -r --arg mode html "$PAGE_JQ" "$work/ctx.json" >"$OUT/products/$id/index.html"
  jq -r --arg mode md "$PAGE_JQ" "$work/ctx.json" >"$OUT/products/$id/index.md"
  i=$((i + 1))
done

# The catalogue's product cards (story S.2, after the owner's screenshot of
# 2026-12-31), written into index.html where it says so, so that the grid is
# in the page itself and not only built by JavaScript: an icon by category,
# the name, the category, what is available, the foundation (the runtime
# base) and the evidence, said only as far as it was verified.
# shellcheck disable=SC2016 # jq source, not shell
CARDS_JQ='
def h: tostring | @html;
def temporary: [ (.exceptions // [])[] | select(.temporary) ];
def allRan($s): (($s.scanners // []) | length) > 0 and all(($s.scanners // [])[]; .state != "failed") and ($s.grypeSources != false);
def clean($img): ($img.scan.status == "scanned") and ($img.scan.fixableCriticalHigh == 0) and allRan($img.scan) and (($img | temporary | length) == 0);
# One path per category, 24x24, stroked (Lucide-style shapes, drawn here).
def icon:
  { "Database": "M12 3c4.4 0 8 1.3 8 3s-3.6 3-8 3-8-1.3-8-3 3.6-3 8-3ZM4 6v12c0 1.7 3.6 3 8 3s8-1.3 8-3V6M4 12c0 1.7 3.6 3 8 3s8-1.3 8-3",
    "Data store": "M12 3c4.4 0 8 1.3 8 3s-3.6 3-8 3-8-1.3-8-3 3.6-3 8-3ZM4 6v12c0 1.7 3.6 3 8 3s8-1.3 8-3V6M4 12c0 1.7 3.6 3 8 3s8-1.3 8-3",
    "Kubernetes operator": "M21 12a9 9 0 0 1-15.5 6.2M3 12A9 9 0 0 1 18.5 5.8M18 2v4h-4M6 22v-4h4",
    "GitOps": "M6 3v12M18 9a3 3 0 1 0 0-6 3 3 0 0 0 0 6ZM6 21a3 3 0 1 0 0-6 3 3 0 0 0 0 6ZM18 9a9 9 0 0 1-9 9",
    "Networking": "M12 21a9 9 0 1 0 0-18 9 9 0 0 0 0 18ZM3 12h18M12 3a14 14 0 0 1 0 18M12 3a14 14 0 0 0 0 18",
    "Certificates": "M7 11V7a5 5 0 0 1 10 0v4M5 11h14v10H5z",
    "Secrets management": "M15 7a4 4 0 1 1-3.9 5H3v3h3v3h3v-3h2.1A4 4 0 0 1 15 7Z",
    "Identity and access": "M12 12a4 4 0 1 0 0-8 4 4 0 0 0 0 8ZM4 21a8 8 0 0 1 16 0",
    "Backup and restore": "M3 7h18v4H3zM5 11v9h14v-9M10 15h4",
    "Security and policy": "M12 2 4 5v6c0 5 3.4 9.4 8 11 4.6-1.6 8-6 8-11V5l-8-3Z",
    "Observability": "M3 3v18h18M7 15l4-4 3 3 6-6",
    "Messaging": "M21 15a2 2 0 0 1-2 2H7l-4 4V5a2 2 0 0 1 2-2h14a2 2 0 0 1 2 2Z",
    "Container registry": "M21 8 12 3 3 8v8l9 5 9-5V8ZM3 8l9 5 9-5M12 13v8",
    "Storage": "M22 12H2M5.5 5h13L22 12v6a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2v-6L5.5 5ZM6 16h.01M10 16h.01",
    "Language runtime": "M16 18l6-6-6-6M8 6l-6 6 6 6",
    "Command-line tool": "M4 17l6-6-6-6M12 19h8",
    "Crossplane package": "M20 7h-3a2 2 0 0 1-2-2V2M9 2h6l5 5v13a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h3ZM9 13h6M9 17h6",
    "Helm chart": "M12 22a10 10 0 1 0 0-20 10 10 0 0 0 0 20ZM12 7a5 5 0 1 0 0 10 5 5 0 0 0 0-10ZM12 2v5M12 17v5M2 12h5M17 12h5" }[.]
  // "M21 8 12 3 3 8v8l9 5 9-5V8ZM3 8l9 5 9-5M12 13v8";
def svg($d): "<svg aria-hidden=\"true\" width=\"22\" height=\"22\" viewBox=\"0 0 24 24\" fill=\"none\" stroke-width=\"1.8\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><path d=\"\($d)\"/></svg>";
.images as $all | .charts as $allCharts
| [ .products[] | . as $p
    | [ $all[] | select(.name as $n | $p.images | index($n) != null) ] as $imgs
    | ($imgs | length) as $n | ($p.charts | length) as $c
    # The index is lean (owner, 2027-01-01): the name, what it is, the newest
    # release (or how many images), and one status line. Evidence is said once
    # for the site; a card flags only what could not be verified. Licence,
    # foundation and every CVE are on the product page.
    | ((if $n == 1 then "Latest \(($imgs[0].releases // [])[0].tag // "release not read")" elif $n > 1 then "\($n) images" else "" end)
       + (if $c > 0 then (if $n > 0 then " · " else "" end) + "Helm chart" else "" end)) as $avail
    | (if $n == 0 then null
       elif all($imgs[]; .signature == "verified" and .sbom == "verified" and ((.releases // [])[0].provenance == "verified")) then "verified"
       elif any($imgs[]; .signature == "unknown" or .sbom == "unknown" or ((.releases // [])[0] == null) or ((.releases // [])[0].provenance == "unknown")) then "unknown"
       else "partial" end) as $ev
    # Fixable ones a temporary exception in force covers are counted as excepted, not as fixable.
    | ([ $imgs[] | select(.scan.status == "scanned") | .scan.fixableCriticalHigh - (.scan.fixableCriticalHighExcepted // 0) ] | add // 0) as $fix
    | ([ $imgs[] | temporary[] | select((.expires // "") > $today) ]) as $held
    | (if ($held | length) > 0 then " · \($held | length) excepted until \([ $held[].expires[:10] ] | min)" else "" end) as $exc
    | (if any($imgs[]; (.deviations // []) | length > 0) then "<span class=\"chip\">Patched ahead of upstream</span>" else "" end) as $patched
    | ((if $n > 0 then ["image"] else [] end) + (if $c > 0 then ["chart"] else [] end) | join(" ")) as $kinds
    | ([ $p.name, $p.category, ($p.summary // ""), $p.images[], $p.charts[], ([ $imgs[] | (.tags // [])[] ] | unique | join(" ")), ([ $imgs[].upstream.repo ] | join(" ")) ] | join(" ") | ascii_downcase) as $text
    | "<a class=\"pcard\" href=\"products/\($p.id | @uri)/\" data-kind=\"\($kinds | h)\" data-search=\"\($text | h)\">"
      + "<span class=\"pcard-head\"><span class=\"picon\">\(svg($p.category | icon))</span><span><span class=\"pname\">\($p.name | h)</span><span class=\"pcat\">\($p.category | h)</span></span></span>"
      + "<span class=\"prule\"></span>"
      + "<span class=\"pline\">\($avail | h)</span>"
      # One line, never a list: how many are fixable, how many ship under a
      # temporary exception and until when; a scan not read says so.
      + "<span class=\"pstatus\">"
      + (if $n == 0 then ""
         elif any($imgs[]; .scan.status != "scanned") then "<span class=\"pvuln quiet\">Scan unavailable\($exc | h)</span>"
         elif all($imgs[]; clean(.)) then "<span class=\"pvuln ok\">No fixable critical or high</span>"
         else "<span class=\"pvuln bad\">\("\($fix) fixable critical or high\($exc)" | h)</span>" end)
      + $patched + "</span>"
      + (if $ev == "partial" then "<span class=\"pev bad\">Evidence not fully verified</span>"
         elif $ev == "unknown" then "<span class=\"pev quiet\">Evidence could not be read</span>" else "" end)
      + "</a>" ]
| join("\n")
'
INDEX="$OUT/index.html"
MARK='<!-- products: written by scripts/site-pages.sh -->'
[ -f "$INDEX" ] || die "no $INDEX: make site copies site/index.html first"
grep -qF "$MARK" "$INDEX" || die "$INDEX has no line '$MARK' for the product cards"
jq -r --arg today "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$CARDS_JQ" "$CATALOG" >"$work/cards.html"
awk -v mark="$MARK" -v cards="$work/cards.html" '
  index($0, mark) { while ((getline line < cards) > 0) print line; next } { print }' "$INDEX" >"$work/index.html"
mv "$work/index.html" "$INDEX"
# One summary line above the cards (the S.1 index's counts, 2027-01-02).
SUMMARY='<!-- summary: written by scripts/site-pages.sh -->'
grep -qF "$SUMMARY" "$INDEX" || die "$INDEX has no line '$SUMMARY' for the summary"
summary=$(jq -r 'def n($k; $one; $many): "\($k) " + (if $k == 1 then $one else $many end);
  "<p class=\"summary\">" + n(.images | length; "image"; "images") + " in " + n(.products | length; "product"; "products") + "; "
  + "\([ .images[] | select((.deviations // []) | length > 0) ] | length) patched ahead of upstream.</p>"' "$CATALOG")
awk -v mark="$SUMMARY" -v line="$summary" 'index($0, mark) { print line; next } { print }' "$INDEX" >"$work/index.html"
mv "$work/index.html" "$INDEX"

# No page may name an address that pulls an image without credentials.
if grep -rlE 'ghcr\.io/stakater/(ubi|hardened)/' "$OUT/products" >/dev/null; then
  die "a product page names a GHCR address of ours: $(grep -rlE 'ghcr\.io/stakater/(ubi|hardened)/' "$OUT/products" | head -n 3 | tr '\n' ' ')"
fi

# sitemap.xml, robots.txt and llms.txt.
jq -r --arg base "$BASE" '
  def x: tostring | @html;
  (.generated[:10]) as $d
  | "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<urlset xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\">\n"
  + ([ ($base), ($base + "charts.html"), ($base + "daily.html"), (.products[] | $base + "products/" + .id + "/") ]
     | map("  <url><loc>\(x)</loc><lastmod>\($d)</lastmod></url>") | join("\n"))
  + "\n</urlset>"' "$CATALOG" >"$OUT/sitemap.xml"
# GitHub Pages serves this site under a path: crawlers read robots.txt only at
# a host's root, so this one takes effect only if the site moves to a host of
# its own. The sitemap is valid where it is.
printf 'User-agent: *\nAllow: /\n\nSitemap: %ssitemap.xml\n' "$BASE" >"$OUT/robots.txt"
jq -r --arg base "$BASE" '
  "# Stakater Hardened Artifacts\n\n"
  + "> Hardened container images and Helm charts by Stakater: open-source software rebuilt from source on Red Hat UBI, tested on Kubernetes and OpenShift with no route to the internet, scanned by two scanners, signed, and published with an SBOM, build provenance and test results. Every artifact is private: it is delivered to Stakater customers with credentials. Request access: https://www.stakater.com/contact/\n\n"
  + "Base URL: \($base)\n\n"
  + "Each product page says which versions there are, where each release passed its tests, its vulnerability status and when it was assessed, how to verify, install and migrate to it, and what Stakater commits to. A platform is named only for a recorded passing run; nothing is called certified. The data behind every page is catalog.json, regenerated every day.\n\n"
  + "## Products\n\n"
  + ([ .products[] | "- [\(.name)](products/\(.id)/index.md): \(.category). \(.summary // "")" ] | join("\n"))
  + "\n\n## Pages\n\n- [Catalogue](index.html)\n- [Helm charts](charts.html)\n- [Daily tests](daily.html)\n- [Catalogue data (JSON)](catalog.json)\n"' "$CATALOG" >"$OUT/llms.txt"
echo "site-pages: $count product pages, sitemap.xml, robots.txt and llms.txt written to $OUT" >&2
