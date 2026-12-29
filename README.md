# Stakater Hardened Artifacts

**Stakater Hardened Artifacts** (Hardened Artifacts for short): hardened images of the upstream open-source software that Stakater products (MTO, SCO, Reloader Enterprise) ship. Each image is rebuilt from source on Red Hat UBI and published with SBOMs, a signature, build provenance and a signed record of the tests it passed. None is certified or distributed by Red Hat: from 2026-12-28 the images stay on Stakater's own registry, proven by the factory's own evidence, and only the Stakater product is published at Red Hat (owner's decision, ADR-002 revision 27, story DS.5).

## What "hardened" means here

"Hardened" has no standard definition, so this is ours. Every image published from this repository:

- is **rebuilt from source** at a pinned upstream commit, with the network off during the build, on a digest-pinned Red Hat UBI base, or on Red Hat's hardened image of the same product when the image is that product plus our additions (`valkey`; ADR-003, ADR-004);
- has **no fixable critical or high vulnerability** according to two scanners, trivy and grype, or a dated exception that its named owner accepted and that runs out within 30 days; such an image ships a known vulnerability until then (ADR-008 §6);
- **runs as a non-root, arbitrary user** with a read-only root filesystem, no capabilities and no route to the internet, and passes its smoke test that way under restricted pod security (on kind; not yet on OpenShift);
- passes **checks applied to every image**: a numeric user, a safe `PATH`, no password hashes, no setuid files beyond the base image's, nothing left behind by the build, the pinned version, a clean stop when asked (ADR-010);
- **does its job**: a functional test of what it is for, with a control, or a dated waiver that runs out within 30 days (ADR-010);
- is **tested again every day as published**, and scanned again every day;
- is **signed**, with two SBOMs, build provenance and a signed list of the tests it passed attached.

The product is called Hardened Artifacts since 2026-12-25 (owner's decision: name only). The repository keeps the name `hardened-images` for history, and so do the GHCR paths (`ghcr.io/stakater/ubi/<name>`), the catalogue site's address, and every script and path in it. The repository was called `certified-images` until 2026-12-01. It was renamed because only images Red Hat lists are certified, and most were not; since ADR-002 revision 27 (2026-12-28) none is.

**We build on existing, proven implementations rather than inventing our own:** Iron Bank, OpenShift ART, Konflux/Hermeto, Chainguard, Crossplane packaging. See [docs/references.md](docs/references.md).

## Decisions
| ADR | Decision |
|---|---|
| [001](docs/adr/ADR-001-record-architecture-decisions.md) | How we record decisions: ADR format, revise or supersede, ⚠️ for unverified claims |
| [002](docs/adr/ADR-002-certified-ubi-rebuilds.md) | Umbrella: one factory, admission, allowed deviations, versions, patch SLA, governance |
| [003](docs/adr/ADR-003-hermetic-builds.md) | Commit-pinned source, Hermeto prefetch, `--network=none`, dependency-only patches |
| [004](docs/adr/ADR-004-base-images.md) | `BASE_REGISTRY/BASE_IMAGE/BASE_TAG`, digest-pinned UBI (or `hi/<name>`, rev 4) and toolchain, Renovate |
| [005](docs/adr/ADR-005-artifact-kinds-crossplane.md) | `kind: container / xpkg`; SCO Crossplane wrappers (Proposed) |
| [006](docs/adr/ADR-006-stakater-owned-upstreams.md) | Our own repos carry `Containerfile.ubi` + call the reusable workflow (Proposed) |
| [007](docs/adr/ADR-007-build-platform.md) | GitHub Actions; Konflux re-evaluated when a trigger fires |
| [009](docs/adr/ADR-009-image-labels.md) | Image labels: what built it, what is inside, what it is based on (Proposed) |
| [008](docs/adr/ADR-008-supply-chain-evidence.md) | SBOMs, cosign, provenance, CVE gate + daily re-scan, OpenVEX exceptions |
| [010](docs/adr/ADR-010-proving-an-image-works.md) | How an image is proven to work: functional tests, checks for every image, daily re-test (Proposed) |
| [011](docs/adr/ADR-011-approved-image-list.md) | One approved list of image digests for Stakater products, read by every check. Revision 2 is proposed and not built: the list moves to a private repository (story A.3) |
| [012](docs/adr/ADR-012-hardened-helm-charts.md) | Hardened Helm charts, in three cases: a chart a product wraps is hardened in the product's own wrapper, one pull request per chart, with the images, the approved list and the checks from the factory; a chart no product wraps is wrapped and published by the factory (revision 4); where no upstream chart passes the bar, the factory writes one from scratch (revision 6). Factory charts are private (revision 5) (Proposed revision 6) |
| [013](docs/adr/ADR-013-artifact-addresses.md) | Where the factory's artifacts live: `ghcr.io/stakater/hardened/images/<name>` and `ghcr.io/stakater/hardened/charts/<name>`, one product prefix, an image and its chart side by side under the same name; `ghcr.io/stakater/ubi/` frozen, never moved (Accepted 2026-12-29, not built yet: story DS.6) |

## Status
**Pull requests build and check, end to end, every image they can affect (every image when they touch a script, a workflow or `tools.env`; story DX.3). A merge publishes each image it touches to GHCR, signed and attested, and, for an image with a Partner Connect component, submits it to Red Hat (`publish.yaml`; for example the etcd-wrapper publish of 2026-12-23 copied the digest to Red Hat's registry, signed it and submitted it). Red Hat's public catalogue API, asked on 2026-12-25, lists 58 of the 59 images that carry a component ID as published under `registry.connect.redhat.com/stakater/<name>`; ⚠️ the other, rbac-permissions-operator, was not found under that name, and why was not checked. A pull from Red Hat's address has been seen for a Red Hat-hosted (setup A) image, OpenCost on 2026-12-06; for a setup B image it is still refused, so setup B is not proven end to end ([docs/red-hat-distribution.md](docs/red-hat-distribution.md)).**

| Stage | State |
|---|---|
| Checks on the repo itself (`make verify`) | Runs on every PR |
| Pinned source → Hermeto prefetch → offline build | Runs on every PR |
| Start-up test, SBOMs, CVE gate, preflight dry run | Runs on every PR |
| **Smoke test as a pod** on a local cluster under restricted pod security | Runs on every PR. An approximation of OpenShift, **not OpenShift** |
| Smoke test on a real OpenShift cluster (level 2), gating promotion to Red Hat, and daily on every published release | The runner exists, inside a cluster the owner states is **dedicated** to these tests (ADR-007 rev 6), and has passed level 2 by hand in one namespace (dex, prometheus, netbird-management, 2026-12-04). From 2026-12-07 it is cluster-admin there (`deploy/openshift-runner/`, applied by the cluster's owners while the runner is idle), so every image is run on OpenShift, except traefik, which is vanilla-only by design. Three checks keep a test to its own objects: it may not change or delete a cluster-scoped object it did not create, install a CRD the cluster already has, or read a secret outside its own project (`docs/testing.md`, SA-10054). ⚠️ Not yet run with cluster-admin: the first daily re-test will show which images need changes (story P.2b, level 2) |
| Release numbering, push, promotion by digest | Rehearsed on every PR against a throwaway local registry |
| **Staging to GHCR**: push, cosign signature, SBOM attestations, provenance | Works. First run 2026-11-26. Provenance verified from outside CI with `gh attestation verify`; the `cosign verify` commands have not been run yet |
| **Red Hat, when Red Hat lists and we host** (setup B): submit the GHCR image | Submission and certification work (first on 2026-11-27). ❌ The certified image is not yet pullable from Red Hat's address, so the route is **not proven end to end** |
| **Red Hat, when Red Hat hosts** (setup A): login, copy by digest, signing, submit | Works. First run 2026-11-27 with OpenCost: logged in, copied the same digest, signed, submitted. Red Hat published it on 2026-12-06, once the export approval was through, and the owner pulled `v1.121.5-11` from Red Hat's address with a Red Hat login the same day (`docs/red-hat-distribution.md`) |
| **Daily re-scan** of published images, one issue per image, automatic fix pull request | Runs. Scheduled runs succeeded on 2026-12-24 and 2026-12-25, and its automatic fix pull requests have been opened and merged (for example #771, 2026-12-23) |
| **UBI packages in an image, from a lockfile** (ADR-003 decision 15, story U.1) | Built, ⚠️ not yet used by an image: `make test-hermetic` (every PR) prefetches a test fixture's locked UBI package with Hermeto's `rpm` fetcher and installs it with the network off. Argo CD (story B) is the first image to use it. A Renovate base bump of an image with a lock fails check-image rule 27 until `scripts/rpm-lock.sh` is run on it |
| **Python applications, built from their sdists** (ADR-003 decision 19, story Y.1) | Built; the first image, `plugin-barman-cloud-sidecar` (SA-10332), is in review: check-image rule 40 checks the hashed lock in `images/<name>/pip/`; `scripts/prefetch.sh` hands it to Hermeto's `pip` fetcher, sdists only; `scripts/pip-lock.sh` (and the manual workflow `pip-lock.yaml`) writes it; `scripts/check-pip-licence.sh` reads each shipped package's licence from its sdist; `make test-hermetic` builds a fixture's C extension (MarkupSafe) offline from its sdist and `make test-gate` shows both scanners see a package in a venv, on every PR; `scripts/new-image.sh <name> <repo> <tag> python` |
| **Patched Hermeto** (ADR-003 decision 12, for Vector, issue #221) | Published 2026-12-04, public and signed: `ghcr.io/stakater/tools/hermeto:0.64.0-1`, pinned by digest in `tools.env`; every build prefetches with it |
| `CODEOWNERS`, branch protection, Renovate app | Not set up. They need a repository admin |

**Licences:** [one page](docs/licences-tldr.md) on what each licence lets us do; [the full guide](docs/licences.md) for the detail.

**Catalogue site:** https://stakater.github.io/hardened-images/, titled **Stakater Hardened Artifacts** since 2026-12-23, lists every image with its releases, evidence and Red Hat status, generated from this repository (story S.1). **Charts** (`charts.html`, owner 2026-12-23): the Helm charts the factory builds (`charts/<name>/`, ADR-012 revision 4), each with its version, the upstream chart it wraps, the images it runs and its chart test; private, as the packages are, so no pull or install command is shown, and "No charts published yet" while there is none. ⚠️ Not live until its pull request merges. Since ADR-002 revision 24 (2026-12-21) that includes private images: browsable and searchable like the rest, with no address that pulls without credentials; their pages say they are available to customers through Stakater. ⚠️ Live from the first generation after its pull request merges. Live since 2026-11-28; each image has a page with its container details, releases, signed SBOM, verify commands, a full vulnerability scan and the image's CVE exceptions (since 2026-12-11: a release that ships a vulnerability under a temporary exception says so, with its date; every image is scanned with both of the gate's scanners, trivy and grype, and the two results are merged the way the gate decides: a finding is fixable if either scanner says a fix exists and has the higher of the two severities, and each finding says which scanner found it; an image only one scanner can read says which, and one no scanner can read is "not assessed"). ⚠️ The both-scanner scan is live from the first generation after its pull request merges. ⚠️ Test history (when each image was last tested and on which platform, every run since): built in T.2 step 6, shown once the first runs after its merge are recorded. **Daily tests** (`daily.html`, story N.2): the newest daily re-test and a 30-day grid of every image by day and platform, with the failing stage; the same run posts one message to Slack. ⚠️ Not live until its pull request merges; no Slack message sent yet.

**Tested:** every image has a functional test of what it does, run before it is published, or a dated waiver (ADR-010). "Passes checks" means: starts, runs under restricted pod security, does the jobs its test names, and has no fixable critical or high vulnerability by two scanners. It does not mean it ran on OpenShift.

**Images:** the [catalogue site](https://stakater.github.io/hardened-images/) lists every image with its releases, evidence, test history and Red Hat status. This README does not list them (story DX.6): each image is a directory `images/<name>/`, and its `image.yaml` is the record of what it is built from, who deploys it, its deviations, waivers and exceptions. To list them, run `ls images`.

Why images are not distributed or certified through Red Hat, what stays from Red Hat (UBI bases, labels, `/licenses`, a local preflight dry run), and what Red Hat held before 2026-12-28: [docs/red-hat-distribution.md](docs/red-hat-distribution.md).

### Where images live

| Address | What it is |
|---|---|
| `ghcr.io/stakater/ubi/<name>` | Our registry. Every build that passes the checks, signed, with SBOMs. Private (the images still public go private under story DS.3); customers get the images from Stakater, with credentials |
| `registry.stakater.io` | Later: Stakater's own registry (Harbor, story DS.1), the one customer address. Until it is available the images are private on GHCR only (owner, 2026-12-28) |

No image is distributed through Red Hat (ADR-002 revision 27). The owner removes the images' Partner Connect components; what Red Hat already copied was copied by digest, so the same digest is on GHCR. A release tag is never deleted from GHCR (ADR-002 rule 3).

How we work: [docs/method.md](docs/method.md).

## How it works

### The pieces

```mermaid
flowchart LR
  subgraph repo["this repository"]
    IMG["images/NAME/<br/>image.yaml, Containerfile,<br/>patches, VEX"]
    SCR["scripts/<br/>one script per step"]
    TOOLS["tools.env<br/>tool images by digest"]
    WF["workflows<br/>verify, images, publish,<br/>build-certify"]
    REN["renovate.json"]
  end
  UP["Upstream project<br/>on GitHub"]
  UBI["Red Hat UBI<br/>base image"]
  GHCR["GHCR staging<br/>ghcr.io/stakater/ubi"]
  RH["Red Hat partner registry<br/>and Partner Connect"]
  SIG["Sigstore<br/>signature log"]
  PROD["Stakater product<br/>MTO, SCO, Reloader"]
  CUST["Customer cluster<br/>often air-gapped"]

  UP -->|pinned commit| WF
  UBI -->|pinned digest| WF
  IMG --> WF
  SCR --> WF
  TOOLS --> SCR
  REN -.->|opens bump PRs| IMG
  REN -.->|opens bump PRs| TOOLS
  WF -->|stage every build| GHCR
  GHCR -->|same digest, when ready| RH
  GHCR -.->|testing only| PROD
  WF -->|sign, attest| SIG
  RH -->|certified image by digest| PROD
  PROD -->|mirrored by digest| CUST
```

Each image is data in `images/NAME/`. The pipeline is the same for every image: workflows call scripts, and scripts run tools from pinned container images.

### Life of an image, end to end

```mermaid
sequenceDiagram
  autonumber
  actor Dev as Contributor
  actor Team as Factory team
  participant GH as GitHub PR
  participant CI as Pipeline
  participant RH as Red Hat registry and Partner Connect
  participant Prod as Stakater product
  participant Cust as Customer cluster

  Dev->>Dev: Check admission, ADR-002 rule 1
  Dev->>GH: PR adding images/NAME (scaffold, fill in TODOs)
  GH->>CI: Build and check, nothing published
  CI-->>GH: Build, image test, CVE gate, preflight dry run
  Team->>RH: Create component, export questionnaire
  Team->>GH: Add secrets, set component ID in image.yaml
  Team->>GH: Review and merge
  GH->>CI: Publish run on main
  CI->>RH: Push, sign, attest, submit
  RH-->>RH: Certify and publish to the catalog
  Prod->>RH: Reference the image by digest in relatedImages
  Cust->>RH: Mirror the digest, install the product
```

### What a pull request runs

Nothing here needs a secret, and nothing leaves the runner except downloads.

```mermaid
sequenceDiagram
  autonumber
  participant WF as build-certify workflow
  participant UP as Upstream repo
  participant HE as Hermeto
  participant BLD as Container build
  participant IMG as Built image
  participant SC as syft and trivy
  participant PF as preflight
  participant LR as Local throwaway registry

  WF->>WF: check-image.sh, the image.yaml and Containerfile rules
  WF->>UP: fetch-source.sh fetches the pinned commit
  UP-->>WF: Source. Fails if the tag points elsewhere
  WF->>WF: Apply patches, dependency files only
  WF->>HE: prefetch.sh, the only networked build step
  HE-->>WF: Dependencies and their SBOM
  WF->>BLD: build-image.sh with the network off
  BLD-->>IMG: linux/amd64 image
  WF->>IMG: test-image.sh checks labels, licences, non-root, starts
  WF->>IMG: smoke-kind.sh runs it as a pod under restricted pod security
  WF->>SC: scan-image.sh
  SC-->>WF: Image SBOM. Fails on fixable CRITICAL or HIGH
  WF->>LR: Push a copy for the dry run
  WF->>PF: preflight-dry-run.sh, Red Hat's checks, nothing submitted
  PF-->>WF: Pass or fail per check
  WF->>LR: publish-rehearsal.sh, release 1 then release 2
```

### What a merge to main runs

The same job as above, then two stages. Staging needs no secrets. The Red Hat stage runs only when the image has a component ID and its secrets exist, and it is a separate job: between the two, an `openshift` job runs the staged digest on a real OpenShift cluster, and Red Hat is not reached unless that passes (story P.2b level 2; written, not yet run).

```mermaid
sequenceDiagram
  autonumber
  participant PUB as publish workflow
  participant WF as build-certify workflow
  participant GH as GHCR staging registry
  participant SIG as Sigstore
  participant Q as Red Hat partner registry
  participant PC as Partner Connect
  participant CAT as Red Hat catalog

  PUB->>PUB: changed-images.sh, which images did the merge touch
  PUB->>WF: Call with publish true, for each image
  WF->>WF: publish-plan.sh, staging path and Red Hat readiness
  WF->>GH: Log in with the workflow token
  WF->>GH: list-tags.sh
  GH-->>WF: Existing tags
  WF->>WF: next-release.sh gives VERSION-N
  WF->>WF: Build with that release, then every PR check
  Note over WF,SIG: Stage 1, every image. No tag before the signature (ADR-002 rule 3)
  WF->>GH: assert-tag-free.sh, then push-image.sh by digest, no tag
  GH-->>WF: Digest
  Note over WF,SIG: release job. If signing fails, no tag exists; re-run the failed job, same digest
  WF->>SIG: sign-image.sh, cosign sign the digest, keyless
  WF->>GH: Attest both SBOMs, the test result and the build provenance
  WF->>GH: promote-image.sh tags VERSION-N, or resumes if it already holds the digest
  alt no component ID, or Red Hat secrets missing
    WF-->>PUB: Staged only, report what is missing
  else ready for Red Hat
    Note over WF,CAT: Stage 2, the same digest, after the OpenShift run
    WF->>Q: Log in with the image's registry secrets
    WF->>Q: copy-image.sh copies the staged digest, by digest, no tag
    Q-->>WF: Same digest, or the step fails
    WF->>SIG: sign-image.sh on that reference
    WF->>Q: Attest both SBOMs, both test results and the build provenance
    WF->>Q: promote-image.sh tags VERSION-N there
    WF->>PC: preflight-submit.sh with the shared API key
    PC-->>CAT: Certified image published
  end
```

### One job at a time on the OpenShift test cluster

Every job that tests on the OpenShift test cluster (the `openshift` jobs of `build-certify.yaml` and `retest.yaml`, and the nightly janitor) must run alone: each run lists the cluster before and after itself and fails if something it did not make changed. Within this repository the concurrency group `openshift-smoke` (with `queue: max`) keeps them in line. Other repositories test on the same cluster, and a concurrency group does not reach across repositories, so each job also runs its cluster step through `scripts/cluster-lock.sh`: a Kubernetes Lease on the cluster itself, by one contract every repository follows (story P.2h, `docs/testing.md`).

```mermaid
sequenceDiagram
  autonumber
  participant A as job A (any repository)
  participant L as Lease openshift-test-cluster<br/>in openshift-test-lock
  participant B as job B (any repository)

  A->>L: create (or replace an expired one, with its resourceVersion)
  L-->>A: taken, holder A
  B->>L: read
  L-->>B: held by A since T
  loop every 10 s, doubling to 60 s, at most 120 min
    B->>L: read
  end
  loop every 200 s while A's test runs
    A->>L: renew (renewTime, with its resourceVersion)
  end
  A->>L: release: delete, only if still A, with its resourceVersion
  B->>L: create
  L-->>B: taken, holder B
  Note over A,B: Two takers at once: one gets AlreadyExists or Conflict and reads again
```

### Staying on top of vulnerabilities

Every day `rescan.yaml` looks at what is actually published, not at what was true when it was built:

```mermaid
sequenceDiagram
  autonumber
  participant RS as rescan workflow (daily)
  participant GH as GHCR
  participant DB as Vulnerability database
  participant IS as GitHub issue
  participant PR as Fix pull request
  participant CI as Pipeline
  actor Team as Factory team

  RS->>GH: Newest published release of each image
  RS->>DB: Scan it, fixable CRITICAL and HIGH, VEX applied
  alt nothing found
    RS->>IS: Close the image's issue if one is open
  else something found
    RS->>IS: Open or update one issue for the image. Its date starts the SLA clock
    RS->>RS: auto-fix.sh. UBI package: bump the base digest. Go module: regenerate the dependency patch
    RS->>PR: Push branch auto/fix-NAME, open the pull request
    RS->>CI: Start verify and images on that branch
    CI-->>PR: Patched image builds, smoke and functional tests
    Team->>PR: Review and merge
    PR->>CI: Merge publishes the fixed release
  end
```

Nobody learns of a vulnerability before it is disclosed. What this buys is the time from disclosure to a tested fix waiting for review: hours, not whenever someone next rebuilds. It does not merge. Go standard-library findings are reported but not fixed automatically yet.

### How an image stays current

```mermaid
sequenceDiagram
  autonumber
  participant REN as Renovate
  participant GH as GitHub PR
  participant CI as Pipeline
  actor Team as Factory team
  participant RH as Red Hat registry

  Note over REN,RH: New UBI base digest, usually an OS security fix
  REN->>GH: PR bumping BASE_TAG
  GH->>CI: Full PR checks
  CI-->>GH: Green
  GH->>GH: Automerge, the one exception to review
  GH->>CI: Publish run
  CI->>RH: Same version, next release number

  Note over REN,RH: New upstream release
  REN->>GH: PR bumping version and commit
  GH->>CI: Full PR checks
  Team->>GH: Review, re-check admission, drop obsolete patches
  Team->>GH: Merge
  GH->>CI: Publish run
  CI->>RH: New version, release 1

  Note over REN,RH: Vulnerability upstream has not fixed
  CI-->>GH: CVE gate fails
  Team->>GH: Dependency-only patch recorded as a deviation, or a VEX exception
  Team->>GH: Review and merge
  GH->>CI: Publish run
  CI->>RH: Same version, next release number
```

⚠️ The hosted Renovate app and the automerge have not run on this repository yet; the last diagram shows the design. The config itself was run locally in report-only mode on 2026-11-28 and detects every pin (docs/setup.md, step 2).

## Layout
```
images/<name>/image.yaml        # kind, upstream repo+tag+commit, prefetch input, deviations, test command, Partner Connect ID
images/<name>/Containerfile     # hermetic build stage + parameterised, digest-pinned UBI (or hi/<name>, ADR-004 rev 4) runtime stage
images/<name>/patches/*.patch   # optional dependency-only patches, each listed under deviations (ADR-002 rule 2)
images/<name>/vex.openvex.json  # optional CVE exceptions (ADR-008)
images/<name>/rpms.in.yaml      # optional: UBI packages the image installs; rpms.lock.yaml, written by scripts/rpm-lock.sh, pins them (ADR-003 decision 15)
images/<name>/smoke/*.yaml      # optional fixtures the smoke test deploys first
images/<name>/smoke/deploy.sh   # optional: the image deploys itself for the smoke test, when one bare pod is not enough
images/<name>/functional/test.sh # optional test of what the image does, run after the smoke test
stacks/<name>/                  # images that only work together: the list, and a test that runs them with each other
site/                           # the public catalogue site's pages; scripts/site-data.sh generates its data
approved/images.yaml            # the approved list: which image digests Stakater products may use (ADR-011)
approved/in-use/<product>.yaml  # what a product runs today, and the approved entry each image moves to
scripts/approved-add.sh         # adds a published factory digest to the list; publish.yaml's approve job opens the PR (story A.2)
scripts/                        # one script per pipeline step; the same scripts run locally and in CI
scripts/templates/              # what new-image.sh scaffolds from
.claude/skills/                 # add-image and fix-cve procedures for Claude Code
Makefile                        # make verify (checks on the repo), make image (build + check one image)
verify.mk                       # make verify's targets; never read for an image job's goal
tools.env                       # every shared tool image, pinned by digest; a fixture only one image's tests use is in its images/<name>/test-pins.env (story DX.6)
tools/hermeto/                  # a patched Hermeto, while its fix waits upstream (ADR-003 decision 12, issue #221): Containerfile, patches, self-test
tests/                          # tests for the scripts and the checks
.github/workflows/build-certify.yaml  # the pipeline, as a reusable workflow (ADR-006)
.github/workflows/images.yaml         # calls it on pull requests for the images the change can affect (pr-images.sh; read-only)
.github/workflows/publish.yaml        # calls it with publish=true on merges to main: stage to GHCR, then Red Hat when ready
.github/workflows/verify.yaml         # make verify on pull requests
.github/workflows/rescan.yaml         # daily: scan published images, keep an issue per image, open a fix pull request
.github/workflows/retest.yaml         # daily: test the newest published release of every image again, one job per image on kind and on OpenShift; an issue per image that fails
.github/workflows/pyxis-probe.yaml    # manual: what Red Hat's API returns for a component, names only
.github/workflows/rh-submit.yaml      # manual, OUTWARD-FACING: submit a tag already on GHCR to Red Hat (setup B)
.github/workflows/rh-login-check.yaml # manual: log in to Red Hat's registry with one image's key, push nothing
.github/workflows/tools.yaml          # builds tools/hermeto on pull requests; on merge, OUTWARD-FACING: pushes and signs ghcr.io/stakater/tools/hermeto
renovate.json                   # upstream tag+commit, UBI digest, toolchain digest, tool images
docs/                           # vision, method, roadmap, planning docs, ADRs, references
```

## Pipeline
On a pull request, per image:

1. **Fetch** the pinned commit. Fails if the tag points anywhere else.
2. **Patch**: apply `patches/*.patch`. Fails if a patch touches anything but dependency manifests and lockfiles.
3. **Prefetch** dependencies with Hermeto. This is the only step that uses the network.
4. **Build** with `--network=none`, for `linux/amd64`.
5. **Test** the image: labels follow the label policy (ADR-009) and match `image.yaml`, `/licenses` is populated, non-root, starts as an arbitrary UID.
6. **Smoke test**: run it as a pod on a throwaway local cluster that enforces restricted pod security, with an arbitrary UID, a read-only root filesystem and no capabilities. It must become Ready, answer on its declared port and path, and not restart. If the image ships a **functional test** (`images/<name>/functional/test.sh`), that runs next, against the running image: it tests what the image does, not just that it starts.
7. **Scan**: syft SBOM of the image, Hermeto SBOM of the inputs, trivy and grype gate on fixable CRITICAL and HIGH. An unexpired temporary exception in the image's VEX file is set aside by the gate itself and named in its log (ADR-008 §6).
8. **Preflight dry run**: Red Hat's certification checks against a throwaway local registry. Nothing is submitted.

Three separate jobs prove the checks can fail: a build step cannot reach the network, and a locked UBI package installs only from its prefetched repository (`make test-hermetic`), the smoke test rejects an image that writes to its root filesystem or never serves (`make test-smoke`), and the CVE gate fails an image whose compiled-in sources list holds a vulnerable zlib (`make test-gate`, ADR-008 rev 4).

On a merge to `main` that touches an image (`publish.yaml`), the same job continues with stage 1. For an image that goes to Red Hat, two more jobs follow: `openshift` runs the staged digest on a real OpenShift cluster under `restricted-v2` (`scripts/smoke-openshift.sh`, on a self-hosted runner inside the cluster), and `redhat` runs stage 2 only if that passed.

**Stage 1, every image: GHCR.** Needs no secrets.

9. **Release number**: the next free `<upstream-version>-<release>` tag in the staging repository. The image is built with that release.
10. **Push** to `ghcr.io/stakater/ubi/<name>`. A tag that already exists is refused.
11. **Sign** the digest with cosign (keyless), and **attest** both SBOMs and the build provenance.

**Stage 2, when the image has a Partner Connect component ID: Red Hat.** The pipeline asks Red Hat how the component is distributed and follows that.

*Red Hat lists it, we host it (setup B, the default):*

12. **Submit** the GHCR image to Red Hat with `preflight --submit`. Red Hat certifies it and lists it under `registry.connect.redhat.com`. Needs only `RH_PYXIS_TOKEN`: no login, no push, no copy.

*Red Hat hosts it (setup A):*

12. **Copy the same digest** to `quay.io/redhat-isv-containers/<componentId>`, using that component's registry key. The copy fails unless the digest arrives unchanged.
13. **Sign and attest** that reference, then **submit**.

If `RH_PYXIS_TOKEN` is missing, or a setup A component has no registry key, the run says what is missing and stops after stage 1.

**Then, the approved list.** The run's `approve` job adds each GHCR digest it published to `approved/images.yaml` with `scripts/approved-add.sh`, through `scripts/approved-pr.sh`: one rolling pull request on `auto/approved`, which later runs add to (each as a comment) until it is merged, never one per run. Each run merges `main` into the branch first, so an image admitted since the branch was cut is there for the list's lint. It starts `verify` on the branch, which reports as the status `verify (dispatched)`. A person reviews and merges it (ADR-011, story A.2, SA-9930).

To republish one image after a pipeline change, run the `publish` workflow by hand with the image name.

### Setup and secrets
Pushing to GHCR needs no secrets. Red Hat needs **one repository secret**. No repository secret is named per image:

| Secret | Needed for | What |
|---|---|---|
| `RH_PYXIS_TOKEN` | Every component | Partner Connect API key. Submits certification results, reads how a component is distributed, and gives the component's registry login |

New components are created Red Hat-hosted, which is the route that has been seen to deliver. The other route, where Red Hat lists an image that stays on GHCR, needs no registry login but is not proven: see [docs/red-hat-distribution.md](docs/red-hat-distribution.md).

**[docs/setup.md](docs/setup.md) is the step-by-step guide**: where each value comes from, where it goes in GitHub, the order to do things in, and what to check after the first publish. In short: add `RH_PYXIS_TOKEN` once; then per image, create the component and merge the PR that sets its ID. Only a Red Hat-hosted component also needs an entry in `RH_REGISTRY_KEYS`. That merge is the publish.

## Run it locally
You need docker or podman, `make`, `git` and `jq`. Every other tool runs from a container image pinned by digest.

```
make verify                  # checks on the repo: lint, image.yaml rules, script tests
make image IMAGE=opencost    # build, test, scan and dry-run certify one image
make test-hermetic           # prove a build step cannot reach the network, and a locked UBI package installs offline
scripts/rpm-lock.sh images/<name>  # write the image's rpms.lock.yaml from rpms.in.yaml (network; ADR-003 decision 15; on a branch, the manual workflow rpm-lock.yaml runs it and commits the lock, story U.2)
scripts/lock-guard.sh rpm|pip inputs|changes ...  # the lock workflows' guards: which branch and image, and that only the lock changed (stories U.2, Y.1)
scripts/pip-lock.sh images/<name>  # write a Python image's pip/requirements.txt and requirements-build.txt (network; ADR-003 decision 19; on a branch, the manual workflow pip-lock.yaml runs it, story Y.1)
scripts/maven-lockfile.sh images/<name> <out>  # record a Maven image's lockfile from one build, one OCI image on GHCR when pushed (network; run by the manual workflow maven-lockfile.yaml, story L.3)
scripts/gradle-lockfile.sh images/<name> <out> # record a Gradle image's lockfile from one run of its builds, with Gradle's verification metadata, one OCI image on GHCR when pushed (network; run by the manual workflow gradle-lockfile.yaml, story L.5)
make test-gate               # prove the CVE gate sees compiled-in C/C++ (real scanners)
make smoke IMAGE=opencost    # run a built image as a pod on a local kind cluster (needs kind and kubectl)
make test-smoke              # prove the smoke test rejects broken images
# make smoke also runs the image's functional test, if it has one
make publish-rehearsal IMAGE=opencost   # release numbering + push against a local registry (needs a built image)
```

On an Apple Silicon Mac, `make image` compiles under amd64 emulation and is very slow. CI takes about four minutes.

## Add an image
With Claude Code: `/add-image <name> <owner/repo> <tag>`. By hand, the same steps:

1. **Admission** (ADR-002 rule 1). All four must hold: no Red Hat image we may ship, a permissive licence, a maintained upstream, and a Stakater product that deploys it. The owner may except an upstream that does not release from the third, in its `image.yaml`, until a review date (revision 16).
2. **Scaffold:** `scripts/new-image.sh <name> <owner/repo> <tag>`. It pins the tag's commit and writes `images/<name>/` from a template. Only Go upstreams have a template today.
3. **Fill in every `TODO`** in `image.yaml` and the Containerfile: licence, tags, start-up test command, smoke test (port and health path), Go version, main package path, labels, licence files. If the image needs something to start (API access, a dependency), add test fixtures in `images/<name>/smoke/`. To test what the image does, add `images/<name>/functional/test.sh`.
4. **`make verify`** until it passes. It rejects the scaffold as generated.
5. **Open a PR.** CI builds the image offline, tests it, scans it and runs Red Hat's checks as a dry run. If the CVE gate fails, see `.claude/skills/fix-cve/SKILL.md`.
6. **Human steps for certification:** create the Partner Connect component (Container image, **UBI**, **Red Hat Container Registry**), put its ID in `image.yaml`, submit the export questionnaire, add the repository secrets.
7. **A factory-team member merges.** The merge stages the image to GHCR. If the component ID and secrets are in place it also publishes to Red Hat and submits for certification; steps 6 and 7 can happen in either order.
8. **The consuming product pins the published digest** in its CSV `relatedImages`.

The full procedure, with what each CI failure means, is in `.claude/skills/add-image/SKILL.md`.

## Consuming
- **Is an image approved?** `scripts/approved.sh check <registry/repository:tag@sha256:...>`. `scripts/approved.sh report` shows what SCO runs today against the list (ADR-011).
- **Operators:** CSV `relatedImages` + `RELATED_IMAGE_<NAME>`, by digest. Never upstream tags.
- **Crossplane (SCO):** install `stakater/<provider>` packages by digest. Air-gapped customers add an `ImageConfig` with `rewriteImage.prefix` to their mirror (Crossplane ≥ 1.20). This path is Proposed (ADR-005).

## Verify (customers)
Run from outside CI on 2026-11-28 for the seven images published that week: signatures, SBOM attestations and provenance all verify, and an unsigned release correctly fails. **cosign 3 or newer is needed.** The pipeline signs with cosign 3, and cosign 2 reports "no signatures found" for a correctly signed image. The catalogue site shows these commands filled in for each image.

```
REF=<registry>/<repository>@sha256:<digest>   # staging: ghcr.io/stakater/ubi/<name>@sha256:...  (log in first if the image's staging is private)
# The repository was called certified-images until 2026-12-01; releases signed
# before then carry that name, so both are accepted.
ID='^https://github.com/stakater/(hardened|certified)-images/\.github/workflows/build-certify\.yaml@refs/heads/main$'
ISSUER=https://token.actions.githubusercontent.com

cosign verify "$REF" --certificate-identity-regexp "$ID" --certificate-oidc-issuer "$ISSUER"
cosign verify-attestation --type spdxjson "$REF" --certificate-identity-regexp "$ID" --certificate-oidc-issuer "$ISSUER"
# For a release signed before 2026-12-01, use certified-images in both places.
gh attestation verify "oci://$REF" --repo stakater/hardened-images \
  --signer-workflow stakater/hardened-images/.github/workflows/build-certify.yaml
```

Open questions this run answers (ADR-008): whether the signature and attestations are reachable from Red Hat's public registry, and what provenance level we can claim (ADR-007).

## What has been settled by running it, and what is still unverified
Checked by running it (2026-11-25):
- Hermeto's `gomod` prefetch works with upstream's `go 1.27.3` directive and its local `replace` modules. It needs the source to be a git repository.
- Hermeto's dependency SBOM is `hermeto-output/bom.json`. It is CycloneDX by default; we ask for SPDX.
- preflight 1.23.0 uses `--certification-component-id`. A dry run needs a registry, so the pipeline starts a local one.
- `ubi9/ubi-minimal` ships a CA bundle. `ubi9/ubi-micro` does not, so OpenCost stays on `ubi-minimal` (ADR-004).
- All tool images and GitHub actions are pinned by digest or commit.
- **Red Hat images our products use instead of a build from this factory** (ADR-002 rule 1) are in `site/external.json`, by digest, and are scanned each time the catalogue site is generated. One of our build gate's two scanners, trivy, cannot read their packages, so the result is grype's, which the site says. PostgreSQL is no longer one of them: the factory builds it (`postgresql-16`, `-17`, `-18`; story D.2, owner 2026-12-15). ⚠️ `registry.access.redhat.com/hi/postgresql` is still on the approved list and in two tests until the products have moved (Jira SA-10381).
- **What the smoke test found about OpenCost** (2026-11-26). It runs as an arbitrary UID with a read-only root filesystem and no capabilities. Inside a cluster it exits at start-up unless it has read access to the Kubernetes API and a Prometheus that already reports a running scrape job. It tries to create `/var/configs` and falls back to memory when it cannot. A product deploying it needs RBAC, a reachable Prometheus, and a writable volume at `/var/configs` if that state should persist.
- Staging to GHCR (2026-11-26): the workflow token can create `ghcr.io/stakater/ubi/<name>`; push, keyless signing, SBOM attestations and provenance all ran. `gh attestation verify` from outside CI confirms the provenance was signed by `build-certify.yaml` on `main`.
- **A package created by this public repository is public by default.** Each image declares its staging visibility (private unless stated), and the pipeline fails if a package is more open than declared.

Still unverified:
- [ ] **That an image works on OpenShift itself.** The smoke test runs on a local Kubernetes cluster with restricted pod security, which approximates OpenShift's `restricted-v2`. It does not exercise OpenShift's SCC admission, its UID ranges, SELinux or FIPS mode. Level 2 of story P.2b runs the same tests on a real OpenShift cluster, where every pod must be admitted under `restricted-v2` with a UID the cluster assigns. An image may be described as "passed on OpenShift <version> on <date>" only when its test history holds that run (ADR-010 rev 4). SELinux and FIPS mode are whatever that cluster has, and are not asserted.
- [ ] That OpenCost does its job. It has no functional test: producing cost data needs real metrics, which is story P.3. Reloader has one (a ConfigMap change rolls the workload, an unrelated one does not), so far run only on a local cluster, not on OpenShift.
- [ ] That a Red Hat-hosted image pulls from `registry.connect.redhat.com` once published. The pipeline's part ran on 2026-11-27 (login, copy by digest, signing, submission); publication waits on export approval.
- [x] `cosign verify` and `cosign verify-attestation` against published images from outside CI (2026-11-28, cosign 3.1.5): pass for seven images; cosign 2.6.1 cannot see the signatures.
- [ ] trivy applies an OpenVEX file passed with `--vex` (marked experimental in trivy 0.76). `valkey` has had a VEX file since 2026-12-10, and trivy 0.76.2 and grype v0.122.1 ran with it without rejecting it, but it holds only an `affected` statement, which no scanner applies: the gate sets it aside itself (ADR-008 rev 5). A `not_affected` statement applied by a scanner on a real image has not run.
- [ ] That a temporary CVE exception is visible wherever the image is shown. The catalogue site shows it (2026-12-11, generated data checked by hand for `valkey`; ⚠️ the live page is to be looked at after the first generation on `main`). The daily re-scan and the signed evidence do not show it, and its expiry is checked only when the image is built (ADR-008 §6, known limits).
- [ ] Renovate keeps current: the UBI and toolchain digests, the upstream tag and commit (in `image.yaml` and the Containerfile together), and the tool images in `tools.env`. The config validates, but the Renovate app has not run on this repo.
- [ ] OpenCost's outbound TLS to cloud pricing APIs works in a cluster. The CA bundle is present; no request has been made.
