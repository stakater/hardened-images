# S.2 — a product page per artifact, readable by people, search engines and AI assistants

Story: `docs/roadmap.md` S.2 (👍 Approved by the owner 2026-12-31; the quotes
are in the roadmap entry). Driver: the owner's review of the catalogue on
2026-12-31, after every GHCR package was made private: the per-image
"Customers only" pill tells nothing apart any more; a screenshot of a card
layout to borrow from; and the list of ten sections every artifact's page
must carry, for developers, for search engines and for AI assistants.

## Why (one paragraph)

The catalogue (S.1) is a wide table of 148 images and a JavaScript page per
image. It is thorough but hard to scan, it lists PostgreSQL 16, 17 and 18 as
three unrelated rows, it repeats a pill that every row now carries, and its
pages are rendered in the browser from JSON, so a crawler or an AI assistant
that does not run JavaScript sees "Loading the catalogue…". A buyer asking an
assistant "is there a hardened PostgreSQL for OpenShift with an SBOM?" cannot
be pointed at us. The evidence is already generated every day; what is
missing is a page per product, at a stable address, in plain HTML, that
answers the questions a person evaluating it asks, and says plainly where we
have no answer yet.

## Governing constraints

- CLAUDE.md invariant 8 and ADR-010 rev 4: claims match evidence. A page says
  "passed on OpenShift <version> on <date>" only for a recorded passing run of
  that release; never "works on OpenShift", "supported on", "certified",
  "verified" for anything not checked at generation time. The Kubernetes and
  OpenShift section is titled "Tested on", not "Supported".
- ADR-002 rev 24 and rev 23: every image and chart is private; no page gives
  an address that pulls without credentials. Commands use `$IMAGE`, the
  address Stakater gives a customer. Since 2026-12-31 every GHCR package is
  private (the owner made them so); 66 `image.yaml` files still carry
  `staging.visibility: public`, which DS.3 removes image by image. The site
  does not wait for that: it treats every image as private (step 1).
- ADR-002 rule 4 (patch SLA) and rule 8 (`linux/amd64` only): the lifecycle
  and architecture sections quote these and promise nothing more.
- ADR-002 rev 27 (DS.5): no image is distributed or certified through Red Hat.
- ADR-012 rev 5: a chart is private; its section gives no pull or install
  command, only that it exists, what it runs and how it is tested.
- `scripts/site-data.sh`'s rule: what cannot be read is "unknown", never the
  favourable answer. The new generator keeps it: an empty value renders as
  "Not yet available" or "Could not be read when this page was generated".
- One step, one script (ADR-007): the static pages are written by a new
  script, `scripts/site-pages.sh`, from the JSON `site-data.sh` writes; `make
  site` runs both. The site stays static, on GitHub Pages, no build tool.
- Public repository: no private repository, no customer or prospect named.

## Prior art

`docs/references.md` §44 (added with this story): Chainguard's image
directory (tabs Tags, Overview, Comparison, Provenance, Specifications, SBOM,
Vulnerabilities, Advisories; a "Compatibility Notes" and a "Migrating to"
section on the overview), Docker Hardened Images on Docker Hub (Overview,
Guides with migration guides, Images: a variant table with version, support
lifecycle, user, last pushed and vulnerability counts; a variant page with
Packages, Specifications, Vulnerabilities, Attestations), Bitnami Secure
Images (images and Helm charts side by side, "Air-Gap Ready"), llmstxt.org,
sitemaps.org and schema.org `SoftwareApplication`. What we add: the test
history as the only source of platform claims, and "not yet available" in
place of silence.

## Design

### Step 1 — one access line, no pill (quick change)

- `site/app.js`: the "Customers only" pill goes from the image table and the
  charts table. One line above the list, on the catalogue and the charts
  page: "Get access: every artifact is delivered to Stakater customers with
  credentials, signed and with its evidence. Request access →", linking
  `https://www.stakater.com/contact/` (answered 200 on 2026-12-31). The
  image page keeps, beside the digest, "Pull with your Stakater credentials".
- `scripts/site-data.sh`: every image's `visibility` is `private` and
  `repository` null, whatever `staging.visibility` says (owner, 2026-12-31:
  every package is private). The private-address guards then apply to all.

### Step 2 — the data a product page needs (`scripts/site-data.sh`)

New, in `catalog.json`:

```json
"products": [ { "id": "postgresql", "name": "PostgreSQL", "category": "Database",
                "images": ["postgresql-16", "postgresql-17", "postgresql-18"],
                "charts": [], "upstream": "https://github.com/postgres/postgres" } ],
"images[].parity":   [ { "difference": "entrypoint", "reason": "…" } ],
"images[].upstreamImage": "ghcr.io/cloudnative-pg/postgresql:{version}-minimal-trixie" | null,
"images[].noUpstreamImage": "reason" | null,
"images[].sbom": "verified" | "none" | "unknown",
"images[].kind": "container" | "xpkg",
"images[].tests.passedOn": [ { "platform": "openshift", "version": "4.21.32",
                               "kubernetes": "v1.34.9", "timestamp": 1798730547, "tag": "17.12-5" } ]
```

- **Products** come from `site/products.json`, hand-written like
  `site/external.json`: a product that groups several images (PostgreSQL,
  Redis, MariaDB, NetBird, Harbor, cert-manager, Flux, Kyverno, the
  VictoriaMetrics cluster, Java), its display name and category. Every image
  not listed is a product of its own: id its name, name its `displayName`
  without "Stakater build of ", category from its tags by a fixed ordered
  table in `site-data.sh` (`kind: xpkg` → Crossplane package; `database` →
  Database; `operator` → Kubernetes operator; …; otherwise Kubernetes
  component). A chart belongs to the product of the same id, or is a product
  of its own. An image listed in two products, or a listed image that does not
  exist, fails the generation.
- **passedOn**: from the same test history as `tests.openshift`, the newest
  passing run per platform and version (OpenShift by its version, kind by its
  Kubernetes version), within the 90 days the site reads.

### Step 3 — the static product pages (`scripts/site-pages.sh <out-dir>`)

Reads `catalog.json` and `details/*.json`, writes:

- `products/<id>/index.html`: real HTML, the site's header, CSS and footer,
  the ten sections below, and a link to each image's full evidence page
  (`image.html?name=`); no JavaScript needed to read it.
- `products/<id>/index.md`: the same content as markdown (llmstxt.org).
- `sitemap.xml` (every page), `robots.txt` (allow all, the sitemap),
  `llms.txt` (the site, then one line per product linking its `.md`).
- Per page: `<title>`, `<meta name="description">` (the product's summary),
  `<link rel="canonical">` at `https://stakater.github.io/hardened-images/`
  (`SITE_BASE_URL`), Open Graph (`og:title`, `og:description`, `og:url`,
  `og:type`), `<link rel="alternate" type="text/markdown">`, and JSON-LD: a
  `SoftwareApplication` (name, description, applicationCategory
  `DeveloperApplication`, operatingSystem `Linux`, softwareVersion of the
  newest release, license, publisher Stakater, `isBasedOn` the upstream
  `SoftwareSourceCode` with its `codeRepository`). No `offers`, no rating:
  nothing we cannot back.

Every field of a product page, with its source, and what is not yet there:

| Section | Field | Source | When missing |
|---|---|---|---|
| Versions and architectures | each image (a version or a part): name, newest release tag, digest, built date, the other listed releases | `images[].releases`, `images[].container.created` (registry) | "No release could be read" |
| | architecture | newest release's configuration (`container.os/architecture`); ADR-002 rule 8 says `linux/amd64` only | "Not yet available" |
| Tested on (Kubernetes and OpenShift) | each platform and version with a passing run: "Passed on OpenShift 4.21.32 (Kubernetes v1.34.9) on 2026-12-31, release 17.12-5"; kind likewise | `tests.passedOn` (test history) | "No passing run recorded in the last 90 days" |
| | support matrix | **gap: none exists**; Stakater has stated no list of supported versions | "Stakater states no support matrix; these are recorded runs" — **owner input** |
| Vulnerability status | fixable critical or high, total by severity, both scanners, assessment date, temporary exceptions, open re-scan issue | `images[].scan` (scanned at generation, which runs daily after the re-scan), `exceptions`, `findings` | "Not scanned" / "Not assessed", never clean |
| SBOM, signatures, provenance | signature, SBOM attestation, build provenance of the newest release; SBOM download; the verify commands | `images[].signature`, `images[].sbom`, `releases[0].provenance`, `details.sbom.files` | "Could not be checked" |
| Upstream source | repository, version, pinned commit, licence; deviations (patched ahead of upstream) | `images[].upstream`, `deviations` | — (always in `image.yaml`) |
| Installation | `podman login`, pull by digest, a Kubernetes snippet with `imagePullSecrets`, runs as (user), ports | newest digest; `details.container` | "Ask Stakater for access"; container facts "Could not be read" |
| Helm chart | the chart(s) of this product, version, what it wraps, images it runs, tests | `charts[]` | "No Helm chart from Stakater for this product yet" |
| | Helm values | the chart's defaults already run our images by approved digest (ADR-012); no install command (charts private) | — |
| Support lifecycle and remediation | ADR-002 rule 4 quoted; one stream per image (the latest admitted upstream version); the daily re-scan and the fix pull request it opens; admission is a permanent patching commitment | ADR-002, CLAUDE.md, `rescan.yaml` | end-of-support dates per version: **gap, owner input** |
| Sovereignty | built from source here, network off; base UBI; no Red Hat distribution dependency (ADR-002 rev 27); tested with no route to the internet; copy by digest into your own registry | ADR-002, ADR-003, ADR-010, smoke test | registry hosting location and any data-residency statement: **owner input**; verifying a signature uses the public Sigstore log (said plainly) |
| Migration from upstream's image | upstream's image (`upstream.image` with the version), our entrypoint and user, each recorded difference with its reason, the digest swap | `images[].upstreamImage`, `parity`, `details.container` | "Upstream publishes no image: <reason>"; "No difference recorded" when `parity` is empty and the check passed |

**Gaps that need new data, and how to fill them:**

1. *Architectures per release*: only the newest release's configuration is
   read. Fill: read `crane manifest` media type per release (an index means
   several platforms) when arm64 is added (ADR-002 rule 8). Today every
   release is amd64 by rule.
2. *A support matrix of Kubernetes and OpenShift versions*: the owner's
   decision (story P.2e plans several OpenShift versions). Until then only
   recorded runs are shown.
3. *End-of-support dates per upstream version*: owner input; a field in
   `site/products.json` (`lifecycle`) when decided. Not invented.
4. *Category and grouping*: `site/products.json` (this story).
5. *Sovereignty statements beyond the facts above* (where the customer
   registry is hosted, data residency, support from the EU): owner input.

### Step 4 — the redesign (`site/`)

After the screenshot: a header with a shield icon, "Stakater Hardened
Artifacts" and a subtitle; one rounded search field ("Search artifacts...");
tabs All / Images / Helm charts; a two-column grid of rounded cards, each with
an icon by category, the product name, its category, a divider, what is
available ("Image + Helm chart", "3 versions"), "Foundation: UBI 9 Minimal"
(from the base image), and a shield line "SBOM · Signed · Provenance" only
when all three were verified at generation time, else what was not. Clean,
white, light borders. The cards are written into `index.html` by
`site-pages.sh` (so crawlers read them) and the JavaScript filters them. The
image table stays reachable as "All images (table)" so nothing it showed is
lost; the image, daily and charts pages keep their content in the new style.

### Not changing

The evidence itself (scans, signatures, tests); `image.yaml` (no new field:
grouping lives in the site's own file, so no image is rebuilt); the per-image
page's tabs; the workflow (it runs `make site`).

## Checks (red first)

`tests/run.sh`, section `site-data.sh` and a new section `site-pages.sh`:

1. No "Customers only" pill in `site/app.js`; the access line links
   `https://www.stakater.com/contact/` on the catalogue and charts pages.
2. An image still declared public is private on the site: no `repository`,
   no GHCR address anywhere in the generated files.
3. Products: grouped images are one product; an unlisted image is its own
   product with a category from its tags; an image in two products fails; a
   listed image that does not exist fails.
4. `passedOn`: one entry per platform and version, newest passing run; a
   failing run is not one.
5. `parity`, `upstreamImage`, `sbom` and `kind` are carried.
6. `site-pages.sh` on the fixture output: a page per product; title,
   description, canonical, Open Graph, JSON-LD that parses as JSON with
   `@type` SoftwareApplication; every one of the ten section headings; "Not
   yet available" where the fixture has no data (offline); no GHCR address;
   no "works on OpenShift", "supported on" or "certified"; the OpenShift line
   only with a recorded run; sitemap lists every page; robots names the
   sitemap; llms.txt links every product's markdown; every value is HTML-
   escaped (a fixture summary with `<script>` comes out escaped).
7. `make site` copies and runs `site-pages.sh`.

## Human steps and outward-facing actions

Merging publishes the site (GitHub Pages); the owner authorised merging green
pull requests of this story (2026-12-31). The owner's input is needed for the
gaps marked above (support matrix, end-of-support dates, sovereignty
statements beyond the facts). Submitting the sitemap to search engines'
consoles, if wanted, is a person's step.

## Out of scope

Removing `staging.visibility: public` from `image.yaml` (DS.3, image by
image); a static page per image (the product page carries each image's
facts and links the full evidence page); arm64; translations; analytics.

## Done means

The roadmap Done line; `make verify` green; CI green; `make site` works
locally offline (`SITE_OFFLINE=1`); README "Status" and CLAUDE.md's layout
name `site/products.json` and `scripts/site-pages.sh`; the owner-input gaps
listed in the report.
