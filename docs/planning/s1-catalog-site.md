# S.1 — a public catalogue of the images

Story: `docs/roadmap.md` S.1 (👍 Approved 2026-11-28 by the owner, in
conversation: "make it public, show ghcr address, and build it"). Driver: the
owner's request for a browsable site like Red Hat's and Chainguard's, with a
detailed page per image. Design: https://claude.ai/artifact/SMs1bEL2DsphtKsgorYnHp
(private to the owner).

## Why (one paragraph)

The factory's output is ten public images with evidence, and the only way to
see them is to read this repository. Product teams cannot see at a glance which
release to use, and customers on AKS or EKS, who can pull our public images
without a Red Hat login, have nowhere to find them. Red Hat and Chainguard show
their images on a site; ours can show something they do not lead with: what
each release was put through, what was not checked, and commands to re-check it.

## Governing constraints

- ADR-002 rev 12 (added with this story): a public image's GHCR address may be
  given to customers by digest; "certified" only if Red Hat lists it.
- ADR-002, visibility: an image not declared public must not appear.
  **Replaced by ADR-002 rev 24 (owner, 2026-12-21, Jira SA-10504):** every
  image is listed, public or private, browsable and searchable, with its
  evidence; a private image carries `visibility: private` and no address
  (`repository: null`), and its page says it is available to customers
  through Stakater, with credentials, instead of a pull command. See
  "Extension: private images" below.
- CLAUDE.md invariant 8, "Claims match evidence": every statement on the site
  comes from the repository, the registry, GitHub's attestation service or
  Red Hat's catalogue at generation time. Where a source cannot be read, the
  site says "unknown", never the favourable answer.
- CLAUDE.md "Never say an image works on OpenShift": the site carries that
  statement on every image page.
- CLAUDE.md "One step, one script", bash 3.2 and 5, tools pinned in `tools.env`.
- Secrets: none. The workflow uses its own token, read-only except for Pages.

## Prior art

Red Hat Hardened Images (images.redhat.com): a list by category; per image,
container details, a quick-start pull command, current CVE results, SBOM,
image verification and a searchable list of tags with digests. Chainguard's
image directory. The repository's own `publish-plan.sh` / `list-tags.sh` for
reading the registry.

## Design

No server and no build toolchain. A script writes one JSON file; static pages
render it in the browser.

- `scripts/site-data.sh <out-dir>` writes `<out-dir>/catalog.json`:
  - per image (every one since ADR-002 rev 24): visibility, name, display name, summary, description, tags,
    upstream repository, version and commit, licence, deviations
    (reason, fixes, bumps, upstream PR), base image and digest, toolchain, the
    kind of smoke test, the functional test's own description, the stacks it
    is in;
  - from the registry (`scripts/list-tags.sh`, crane): its releases and each
    one's digest;
  - from GitHub (`gh attestation verify`): per release, whether build
    provenance verifies. An unsigned release shows as such;
  - from GitHub issues: the open "Vulnerabilities in <image>" issue of the
    daily re-scan, if any;
  - from Red Hat's public catalogue API: for an image with a component ID,
    whether `registry.connect.redhat.com/stakater/<name>` is published.
    Unreachable or absent means "not listed" or "unknown", never "certified";
  - from the newest release itself, with the pinned tools (added 2026-11-28,
    after the owner asked for more detail, with Red Hat's image pages as the
    model): its container configuration and size (crane); whether its signature
    verifies and its two signed SBOMs, verified and unpacked (cosign, now
    pinned in `tools.env`); and a scan of every severity (trivy and grype,
    below). These go to
    `details/<name>.json` and `sbom/<name>.<kind>.spdx.json`. The scan shown is
    wider than the build gate, which refuses fixable critical and high only:
    the site shows every finding, fixable or not, and says which is which.
  - which scanner (changed twice on 2026-12-11, Jira SA-10230; the second
    time on the owner's word, "scan all images with both scanners"): **both
    of the build gate's scanners, trivy and grype, for every image**, and for
    the images in `site/external.json`. Before, the site used trivy and fell
    back to grype only where trivy read no operating-system packages, so it
    said "No fixable critical or high" for releases the gate was refusing to
    rebuild (grype called two openssl-libs CVEs in the UBI base fixable,
    trivy did not). The two results are merged the way the gate decides
    (ADR-008 decision 4: either scanner fails it):
    - one finding per vulnerability and package (the name without regard to
      case). The vulnerability is the scanner's own id; an id that is not a
      CVE (a GHSA) becomes the CVE grype relates it to, and the other ids are
      kept as `aliases`. trivy lists no aliases. Not merged: one vulnerability
      under two ids neither scanner relates, and one package under two names;
      those show as two findings, which can only over-count;
    - `fixed`: fixable if **either** scanner says a fix exists; `fixableBy`
      says which;
    - `severity`: the higher of the two;
    - `by`: which scanner reported it;
    - `scanners`: each with its version and a state: `read` (it read the
      operating-system packages: trivy has an `os-pkgs` result, grype names a
      distribution), `no-os` (it ran and did not: trivy on a Red Hat Hardened
      Images base such as `hi/valkey`, where it logs "Unsupported os"),
      `failed` (it gave no result). The test is what the scanner says it
      read, not the base's name. Read by neither: `not-assessed`, no numbers.
      No result from either: `unknown`;
    - `byScanner`: what each scanner counted alone, at its own severities, so
      a disagreement shows in `catalog.json`;
    - `grypeSources`, only for an image with compiled-in sources (ADR-008 rev
      4): whether grype was given the list the image carries at
      `/usr/share/<name>/sources.spdx.json`, as the gate gives it. It is taken
      out of the published image with `crane export`; nothing is rebuilt.
    grype's database is fetched once per generation and the two scanners run
    side by side for each image. The pages say "No fixable critical or high"
    only when `fixableCriticalHigh` is 0, no scanner is `failed`,
    `grypeSources` is not false, and there is no temporary exception.
    ⚠️ The scan does not use the image's VEX file: a `not_affected` finding is
    counted on the page, and listed beside it as an exception.
  - `images/<name>/vex.openvex.json`, at the commit the site is generated
    from (added 2026-12-11, ADR-008 decision 6): the image's exceptions, in
    `catalog.json` and `details/<name>.json`: vulnerability, status, whether
    it is temporary, its expiry, the statement, and the severity the current
    scan gives it. The owner's address is not published, only that one is
    named: the file is public in the repository, and the site links to it,
    but does not spread an address further. A release with a temporary
    exception says "Ships with N known vulnerabilities under a temporary
    exception until <date>" on the index, in the page's header, on the
    Overview and on the CVEs tab, and is never shown as "No fixable critical
    or high"; nor is one whose current scan finds a fixable critical or high.
    A file that cannot be read fails the script.
  - `site/external.json`, kept by hand: images used from Red Hat, with how far
    we could check them.
  - `SITE_OFFLINE=1` skips every network source (releases empty, statuses
    "unknown"); the unit tests use it.
- `site/index.html`, `site/image.html`, `site/app.js`, `site/style.css`: the
  catalogue and one page per image (`image.html?name=<name>`) (and since
  2026-12-23 `site/charts.html`, the charts: see the last extension), with a header
  (architecture, stream, size, last built, and a card with the scan result)
  and tabs: Overview, Container details, Tags, SBOM (searchable, with the SPDX
  files to download), Verify build, CVEs.
- `make site` writes `_site/` (data plus pages), viewable by opening the file
  through any static server.
- `.github/workflows/site.yaml`: builds on pull requests (uploaded as an
  artifact, not deployed); builds and deploys to GitHub Pages on a push to
  `main` that touches images, stacks, the site or its script, after every
  `publish` run, daily after the re-scan, and by hand.
- NOT changing: the image pipeline. The site reads; it publishes no image and
  gates nothing.

## Checks (red first)

`tests/run.sh`, unit level, with `SITE_OFFLINE=1` and fixture image directories:

- the output is valid JSON with one entry per image, public or private;
- a private image is listed with `visibility: private` and no address, and
  no data the page reads names `ghcr.io/stakater/ubi` for it (ADR-002 rev 24;
  until then: absent);
- no image at all fails: an empty site is never published;
- upstream pin, licence and deviations are carried over exactly;
- an image with the placeholder component ID has Red Hat status
  "not submitted"; with a real ID and no network, "unknown", not "certified";
- offline, releases are empty and nothing is marked verified;
- offline, an image's scan, SBOM and signature are "unknown" with no counts and
  no package list: an unread scan must never look like a clean one;
- a malformed `image.yaml` fails the script; it does not skip the image.
- with a stub engine for crane, trivy and grype (2026-12-11): every image is
  sent to both scanners and grype's database is fetched once; a finding is
  fixable if either scanner says so, has the higher severity, is one finding
  per vulnerability and package, and names who found it; a GHSA id grype
  relates to a CVE is trivy's finding under that CVE; grype is given the
  compiled-in sources list, and it is said when it could not be; a scanner
  that did not run is named and the result is not complete; an image trivy
  cannot read is assessed from grype and says so; one neither reads is `not-assessed` with
  no counts; an image with a VEX file has its exceptions, without the owner's
  address, one without has none, and an unreadable file fails;
- in `site/app.js`, every line that says "No fixable critical or high" asks
  `clean()`, which is false with a temporary exception or a fixable finding,
  and (text test) asks `allRan()`: no scanner failed and grype had the
  sources list; the findings table has a "Found by" column; "Scan it
  yourself" gives both of the gate's commands.
- The pages are static; `make verify` lints the workflow and the script. The
  pages themselves are checked by hand against the generated data, stated in
  the pull request.

## Extension: what changed in each release (approved by the owner 2026-12-13, Jira SA-10290)

Why: an image's Tags tab lists v0.9.0-1, v0.9.0-2, v0.9.0-3, each with a
digest and its provenance, and gives no way to tell what differs between them.
A product team choosing a digest, or asked why a new one appeared, has to read
the git history. Each release tag now links to what changed in that release
against the one before it.

Sources, facts only (invariant 8):

- the release's own labels (ADR-009), read with crane from its configuration:
  `org.opencontainers.image.revision` (the factory commit that built it),
  `com.stakater.upstream.version` and `.commit`,
  `org.opencontainers.image.base.name` and `.base.digest`;
- this checkout's history between the two releases' factory commits, limited
  to the image's inputs: `images/<name>/` and the shared files a build reads
  (`tools.env`, `scripts/build-image.sh`, `fetch-source.sh`, `prefetch.sh`,
  `sources-sbom.sh`, `lib.sh`, `tools/hermeto/`). From it: the files that
  changed; the CVE IDs added to or dropped from `deviations[].fixes` and the
  module bumps added or dropped; the patches added, changed or removed; the
  VEX exceptions added or removed; and the commits on `main` in between, with
  their pull request numbers linked to GitHub;
- the release's provenance, as the Tags tab already reads it; "none" is shown
  as "no verified build provenance found for this digest", never a guessed
  cause;
- the test history: the publish run recorded for the release's digest, if any.

Rules: two releases whose inputs did not change between their commits are
"Rebuilt, no change to the image's inputs", with the paths compared named.
Where a fact cannot be read (no revision label, a commit not in the checkout,
no earlier release listed) the release says so and claims no change. The site
workflow checks out the full history so the commits can be read.

Design: `site-data.sh` writes `changes` (one record per listed release, newest
first) into `details/<name>.json`; `app.js` renders each tag in the Tags tab as
a link to `#release-<tag>`, a view of that record, keyboard reachable.

Checks (red first), in `tests/run.sh`, with the stub engine and a fixture git
repository: a release whose commit differs from the previous one only in the
base digest shows exactly that change and its commit; identical inputs give
"no change"; an added deviation shows its CVE, its patch and its exception;
an unsigned release says no verified provenance; a revision missing from the
history, or no revision label, is "unknown", never "no change"; the oldest
listed release has nothing to compare with.

## Extension: private images (ADR-002 rev 24, owner 2026-12-21, Jira SA-10504)

The owner: "list private images on the site as a catalogue; eventually all
images will be private but they should be browsable and searchable!" Every
factory image goes private (ADR-002 rev 23), so a site of public images only
would empty.

- `scripts/site-data.sh` lists every image and adds `visibility` (`public`, or
  `private` for anything not declared public). It reads a private image's
  releases, signatures, SBOMs and scan with the site workflow's GHCR login
  (`packages: read`). A private image's `repository` is null; its recorded
  test runs keep the digest, not the address; and the generation stops if a
  private image's data still names its address.
- The pages: a private image's row says "Customers only"; its page shows
  "Available to customers through Stakater. Credentials are required" and the
  digest instead of the pull command; the verify and scan commands use
  `$IMAGE`, the address a customer was given. Search covers the name, the
  upstream project, the summary and the tags.
- The daily page lists every image too.
- No channel, private repository or customer address is named on the site.

## Extension: Stakater Hardened Artifacts, images and charts (owner, 2026-12-23)

The owner: the site becomes "Stakater Hardened Artifacts", because it will
hold Helm charts as well as images; its description says both; and a
top-level menu item "Charts" lists the charts the factory builds (ADR-012
revision 4: `charts/<name>/`, its ledger `chart.yaml` and its wrapper
`chart/Chart.yaml`; the first is Valkey, story C.2). The owner decided the
same day that factory charts are private, as the packages are (ADR-002 rev 23).

- Every page's `<title>` ends "Stakater Hardened Artifacts" (an image page:
  "<name> · Stakater Hardened Artifacts"), and so does the brand in the
  header. Every page's header has Images, Charts, Stacks, From Red Hat, Daily
  tests; the image page's breadcrumb moves below the header.
- `scripts/site-data.sh` adds `charts` to `catalog.json` (`SITE_CHARTS_DIR`,
  default `charts/`): per chart its name, display name and summary, the
  wrapper's name, version and app version, the upstream chart, version,
  repository and licence, how many values it overrides, the images its ledger
  names (whether the catalogue holds each, which are off by default and why),
  and its tests: the chart test (`scripts/chart-test.sh`) of each image whose
  `charts:` names it as `local: charts/<name>/chart` (ADR-012 rule 23). A
  chart is `visibility: private`; no address, archive or digest of it is
  carried (the ledger's image references are dropped), and the generation
  stops if one is. No chart directory gives an empty list; a chart that
  cannot be read, or has no wrapper, stops the generation.
- A chart the factory writes (2026-12-28, SA-10991; ADR-012 revision 6, its
  third case, `source: stakater`: the Redis chart, story C.3) has no upstream.
  Each chart carries `source` (`stakater` or `upstream`) and `license` (the
  ledger's own, or the upstream chart's); for one of ours `upstream` is null,
  never fields that are null or the string "null". An image the ledger names
  by reference (`image:` or `reference:`) is found in the catalogue by that
  repository's name (`catalogue`), and an image that runs a chart in several
  scenarios is one chart test. The Charts page shows such a chart as "Written
  by Stakater", linking to `charts/<name>`, and reads every field with a
  guard: one chart without upstream took the whole page down that day.
- `site/charts.html` lists them in the image list's style, each "Customers
  only" with the same customer notice as a private image, and no pull or
  install command. With none: "No charts published yet." No chart is called
  certified.
- Red first in `tests/run.sh`: the charts list from a fixture chart, the empty
  list, a chart with no wrapper fails, no address in the charts data, every
  page's title and brand, Charts after Images in every header, the empty
  text, `make site` copies the page, and no install command on it.

## Human steps and outward-facing actions

- GitHub Pages must be enabled for the repository with "GitHub Actions" as the
  source. Enabling it and the first deploy make the site public: authorised by
  the owner on 2026-11-28.
- A custom domain, if wanted, is the owner's to set up.

## Out of scope

- Scan results for releases other than the newest.
- Search across images, RSS, a "request an image" form.
- Slack notifications (separate backlog item).

## Done means

The site is live on GitHub Pages; it lists every image (until ADR-002 rev 24: exactly the images declared public);
each image page shows its GHCR address by digest, releases with their digests
and whether provenance verifies, deviations, checks, what was not checked, and
verify commands; the unit checks are in `make verify`; ADR-002 rev 12, the
vision page, CLAUDE.md and the README are updated.
