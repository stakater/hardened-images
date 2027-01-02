# Stakater Hardened Artifacts — agent & contributor guide

## What this repo is

The Stakater **image factory**, which makes the product **Stakater Hardened
Artifacts** (Hardened Artifacts for short; owner, 2026-12-25). The repository
keeps the name `hardened-images` for history, as do the GHCR paths, the site's
address and every script and path: the rename is of the name only. The factory
takes an upstream open-source project that a
Stakater product deploys and turns it into an image that product can ship:

1. **rebuilt from source** at a pinned commit, on a Red Hat UBI base, with no
   network during the build;
2. **checked**: it starts, it carries the labels and licences Red Hat requires,
   and it has no fixable CRITICAL or HIGH vulnerabilities by either of two scanners;
3. **published** to a registry Stakater controls (GHCR, private), with an SBOM,
   a signature, build provenance and a signed list of the tests it passed.
   Customers get it from Stakater with credentials: on GHCR until Stakater's
   own registry, `registry.stakater.io` (Harbor, story DS.1), is available.

It is **not** certified, listed or hosted by Red Hat (ADR-002 revision 27,
owner 2026-12-28, story DS.5): "we will keep them on our registry and then
just publish the product there and we won't use redhat registry to
distribute". The factory proves its images itself; only the Stakater product
is published at Red Hat.

**Why it exists.** Stakater products (Multi-Tenant Operator first, then SCO and
Reloader Enterprise) must install in air-gapped clusters, from images pinned
by digest, with evidence a customer can check: SBOMs, signatures, provenance,
test results and a patch commitment. Upstream images pulled by tag from public
registries give neither. The factory solves both once, for every product, and
the images are also sold as a product of their own (ADR-002 revision 22).

**What kind of repo it is.** A build-and-release repo, not a service. There is
no application code. The "code" is one directory per image
(`images/<name>/`), the shell scripts that make up the pipeline, the CI
workflows that call them, and the Renovate config that keeps everything
current. Each image is data; the pipeline is the same for all of them.

**Who works here.** The factory team owns the pipeline and the third-party
images. Product teams consume the images by digest. Agents work under the
method below, with a human approving each story.

## Where the current state lives

This file describes how the factory works, not what state it is in. Do not put
status, image names or version numbers here; they go stale.

| Question | Where to look |
|---|---|
| What works today, what is not built yet | `docs/status.md` |
| Which images there are, and the state of each | `ls images`; the catalogue site (https://stakater.github.io/hardened-images/); `images/<name>/image.yaml`. The README lists no image (story DX.6) |
| Which stories are approved, in progress, done | `docs/roadmap.md` |
| What an image is pinned to, and its deviations | `images/<name>/image.yaml` |
| What is still unverified | ⚠️ marks in `docs/`, and `docs/status.md` |
| How the pieces fit together (diagrams) | `docs/how-it-works.md` (the README has the one-picture version) |
| Why images are not distributed or certified through Red Hat, and what stays from Red Hat | `docs/red-hat-distribution.md`, ADR-002 revision 27, `docs/planning/ds5-no-redhat-distribution.md` |
| What the public catalogue site shows, and from what (every image, public or private; a private one with no pull address, ADR-002 rev 24) | `docs/planning/s1-catalog-site.md`, `scripts/site-data.sh`, `site/` |
| What a person must set up, and the secrets | `docs/setup.md` |
| How an engineer works a Jira ticket with Claude Code | `docs/contributing.md`, `/pick-up-ticket` |
| How an image is proven to work, and what "passes checks" may claim | `docs/testing.md` (today, gaps, and T.2), `docs/adr/ADR-010-proving-an-image-works.md`, `docs/planning/t1-proven-images.md`, `docs/planning/t2-proven-images-next-level.md` |
| What a licence lets us do, and which need sign-off | `docs/licences-tldr.md` (one page), `docs/licences.md` (detail), `docs/licences.yaml` (the policy, as data), `docs/licences/images/<name>.yaml` (an image's licence facts and the owner's sign-off, which check-image rule 37 reads; story DX.6) |
| How an upstream Helm chart is hardened — and which of ADR-012's three cases it is: a chart a product wraps (the product's own wrapper), a chart **no product wraps** (the factory publishes it, `charts/<name>/`, `kind: chart`), or a service for which no upstream chart passes the bar (the factory writes it from scratch, `charts/<name>/`, `source: stakater`: rules 35 to 43) | `docs/adr/ADR-012-hardened-helm-charts.md` (revision 6), `docs/planning/c1-hardened-charts.md`, `docs/planning/c3-redis-chart.md`, `docs/references.md` §32, `docs/roadmap.md` stories C.1, C.2 and C.3 |
| How a chart the factory writes is published: only once a person has made it publishable (`publish:` in its ledger, with the trademark reading of ADR-012 rule 43), to `ghcr.io/stakater/hardened/charts/<name>` (ADR-013), by digest, signed, tagged last with its own version | `docs/planning/ds6-chart-publishing.md`, `.github/workflows/publish-charts.yaml`, `scripts/publish-chart.sh`, `docs/references.md` §46 |
| The licence of an upstream chart a product wraps | `docs/licences.md`, "Helm charts" |
| Why a release is tagged `<upstream-version>-<release>`, and the setting each updater needs (Renovate, Dependabot, Flux, Argo CD Image Updater) | `docs/adr/ADR-014-release-tags.md`, `docs/consuming-releases.md`, `renovate-presets/hardened-artifacts.json` |
| Which image (and chart) digests a Stakater product may use, and what each product runs today | `approved/images.yaml`, `approved/charts.yaml`, `approved/in-use/<product>.yaml`, `scripts/approved.sh` (ADR-011) |

## Read first

1. `docs/vision.md` — who this is for and the value proposition.
2. `docs/method.md` — how we work: story → plan → red → green → verify → audit.
3. `docs/roadmap.md` — the stories and their lifecycle state.
4. `docs/adr/` — the decisions. ADR-001 is how we record them; ADR-002 is the
   umbrella; 003–014 are its parts. Check each ADR's status line.
5. `docs/references.md` — the prior art each decision copies.

## Workflow (the short form of `docs/method.md`)

- **No story built without approval.** Stories live in `docs/roadmap.md` and move
  📝 Draft → 👍 Approved → 🔨 In progress → ✅ Done. An agent may write or
  re-scope a Draft; only a human approves one.
- **Plan before implementing.** Each approved story gets a planning doc in
  `docs/planning/`, copied from `docs/planning/TEMPLATE.md` and committed before
  the implementation. It must be executable by a cold session with no chat history.
- **Red before green.** Write the failing check first (see *Testing*), then the
  change that makes it pass.
- **Challenge the story.** If it solves the wrong problem, or a simpler path
  exists, say so before building. Killing a weak Draft is a success.
- **One story at a time**, end to end, with something demo-able at the end.

Routine image work does not need a story each time. Adding an admitted image,
bumping an upstream version and fixing a vulnerability follow the skills below,
through a normal PR. A change to the pipeline, the rules or an ADR needs a story.

## Skills and hooks

| What | When | Where |
|---|---|---|
| `/pick-up-ticket` | Working a factory ticket from Jira to a pull request: only tickets a person labelled `agent-ready`; it runs the skills below and never merges. A person's guide: `docs/contributing.md` | `.claude/skills/pick-up-ticket/SKILL.md` |
| `/add-image` | Adding a new upstream project to the factory | `.claude/skills/add-image/SKILL.md` |
| `/fix-cve` | The CVE gate or the re-scan reports a vulnerability in an image | `.claude/skills/fix-cve/SKILL.md` |
| Daily re-scan | Scans the newest published release of every image, keeps one issue per image, and opens a fix pull request on branch `auto/fix-<image>`. It never merges | `.github/workflows/rescan.yaml`, `scripts/auto-fix.sh` |
| Approved list after a publish | Adds the digests a publish run released to `approved/images.yaml` on branch `auto/approved`: one rolling pull request that later runs add to, never one per run. It never merges; a person reviews (ADR-011) | `.github/workflows/publish.yaml` (job `approve`), `scripts/approved-pr.sh`, `scripts/approved-add.sh` |
| Daily re-test | Runs the smoke test and the functional test on the newest **published** release of every image, without rebuilding, keeps one issue per image that fails (ADR-010), and ends with one Slack message for the whole run (story N.2) | `.github/workflows/retest.yaml`, `scripts/retest-image.sh`, `scripts/report-test.sh`, `scripts/daily-report.sh` |
| Verify hook | Runs `make verify` after every edit to a checked file, so an unverified change cannot be called done | `.claude/settings.json`, `scripts/verify-hook.sh` |

If the hook reports a failure, fix it before doing anything else. Do not edit
the hook or a check to make a failure go away.

## Invariants — stop and flag before breaking one

These come from the ADRs. The ADR wins if this list and an ADR disagree.

1. **Build from source at a pinned commit.** Never re-tag or re-layer upstream
   binaries. `image.yaml` carries both the tag and the commit it must point to
   (ADR-002 rule 2, ADR-003); an upstream with no release, its commit's
   snapshot name, `v<base>_git<UTC date>.<hash>`, instead of a tag (ADR-002 rev
   25; images not yet moved keep a Go pseudo-version, rev 16). The only allowed deviations from upstream are a
   toolchain patch bump or a dependency bump that fixes a vulnerability in the
   patch SLA, recorded in `image.yaml` and offered upstream. One narrow
   exception (ADR-002 rev 26, story B.1): a `kind: script` deviation, a
   behaviour change to an upstream file that is not compiled (a shell script),
   only by the owner's recorded decision, with a DEP-3 header, offered upstream
   by a person, and only for the files it names (check-image rule 41). An agent
   never writes one the owner has not decided; never to compiled source.
2. **No network inside the build.** Dependencies are prefetched with Hermeto
   using typed fetchers, then the build runs with `--network=none` (ADR-003).
3. **Every image input is pinned by digest**: the UBI runtime base, the
   toolchain image, and the tools in `tools.env`. The Containerfile `ARG`
   defaults are the single source of truth for an image's bases (ADR-004).
4. **Consumers reference artifacts by digest only**, never by tag (ADR-002).
5. **Admission is deliberate.** Every admitted image is a permanent patching
   commitment; all four admission conditions must hold (ADR-002 rule 1).
   Only the owner can make an exception, recorded in `image.yaml`: to (c) as
   `admission.exception`, reviewed by a date (check-image rule 28); to (a) as
   `admission.redHat` (our build although Red Hat ships one); to (d) as
   `admission.catalogue` (in the catalogue as a product of its own, no
   product deploys it yet) (ADR-002 rev 22). (b) has none. An agent never
   writes one the owner has not decided.
6. **No invention.** A new pattern needs a reference in `docs/references.md`, or
   an ADR that names the missing reference as a risk (ADR-002 rule 7).
7. **CVE exceptions are OpenVEX statements**, never committed scanner ignore
   files. `not_affected` ones are re-validated on every upstream bump.
   Temporary ones (`affected`, `under_investigation`) ship a known
   vulnerability: the owner named in the statement accepts it, it expires
   within 30 days, and the gate sets it aside itself, per run, and names it
   (ADR-008 §6).
8. **Claims match evidence.** Do not claim SLSA L3, FIPS, "certified" or
   "verified" for anything the pipeline has not actually produced (ADR-007,
   ADR-008). No factory image is certified by Red Hat (ADR-002 rev 27).

## Boundaries

- **Merging to `main` publishes.** A merge that touches an image pushes it to
  our registry (`ghcr.io/stakater/ubi/<name>`) by digest, signs it, and only
  then tags it (ADR-002 rule 3); the tagged release then runs on OpenShift
  and its result is attested (`publish.yaml`). Nothing goes to Red Hat
  (ADR-002 rev 27). Never merge, push to `main`, or trigger a publish
  without explicit authorization. Work on a feature branch and open a PR.
- **No image goes to Red Hat** (ADR-002 rev 27, owner 2026-12-28). Never add
  a `redhat:` block or a Partner Connect component ID to an `image.yaml`, and
  never add a step that copies, submits or lists an image at Red Hat.
- **Nothing here is certified.** Never call a factory image "certified", on
  the site, in a summary, a commit or a doc. preflight runs as a local dry
  run only, a quality check that submits nothing and is never reported as
  certification. A public image's GHCR address may be given to customers, by
  digest, until it goes private (ADR-002 rev 12, rev 23). What the Stakater
  product's bundle names for its operands is the product teams' question
  with Red Hat (Jira SA-10994), not this repository's.
- **Never delete a tag or package from GHCR. A public package goes private
  only by a person, after story DS.3's preconditions** (ADR-002 rev 23: it is
  in the distribution channel; every cluster that pulls it holds a read
  credential; CI logs in). A release tag is never changed or removed (ADR-002
  rule 3).
- **GHCR packages are private, but for a selective few** (ADR-002 rev 29,
  owner 2027-01-02). An image is public only when a shipped Stakater product
  installs it on customer clusters without registry credentials, by the
  owner's recorded decision for that image, under `staging.public` (product,
  reason, decided, by), and only for a licence `docs/licences.yaml` calls
  `allowed` (check-image rule 45). Never add `staging.visibility: public` the
  owner has not decided; opencost is the only one today. Making a package
  public is a person's step (`docs/setup.md`, step 14).
- **Secrets by reference only.** No workflow reads a Red Hat secret (ADR-002
  rev 27); whether `RH_PYXIS_TOKEN` is deleted is the owner's step (DS.5). No repository secret is named per image, and none
  is read by a computed name; never add one. Never read, echo or inline a secret's
  value, and never print an API response without redacting it.
- **Human steps stay human.** Removing the images' Partner Connect components
  (the owner, DS.5), adding or deleting repository secrets, and opening a PR
  on an upstream project are done by a person. Say what is needed; do not attempt them.
- **Branches named `auto/fix-*` belong to the re-scan workflow.** It rebuilds
  them from `main` and force-pushes. Do not commit to them; review their pull
  request, and merge or close it.
- **Do not weaken a check to get a green run.** A failing gate is information.
  Fix the cause, or record an exception the way ADR-008 describes.

## Testing — what "red → green" means here

There is no application code, so tests are checks on the factory's inputs and
outputs. `make verify` runs the Static and Unit levels. The Image and End to end
levels need a build, so they run in CI and locally with `make image IMAGE=<name>`.

| Level | Checks | Tools |
|---|---|---|
| Static | Containerfile lint, shell lint, `image.yaml` rules, Renovate config, workflow lint and security audit, and workflows use only `stakater/actions` pinned by SHA (`docs/hardened-actions.md`) | hadolint, shellcheck, `scripts/check-image.sh`, `renovate-config-validator`, actionlint, zizmor |
| Unit | Scripts and check logic against fixtures; every check is shown to fail on a broken input | `tests/run.sh` (plain bash; its sections in parallel, `tests/sections.sh`) |
| Image | The built image has the required labels, `/licenses`, non-root user, and starts as an arbitrary UID | `scripts/test-image.sh`, `scripts/preflight-dry-run.sh` |
| Cluster | The image runs as a pod under restricted pod security (arbitrary UID, read-only root, no capabilities) **with no route to the internet**, becomes Ready and serves. On a local kind cluster this approximates OpenShift; it is not OpenShift. Level 2: the same test, functional test, mutation and upgrade checks run the published digest on a real OpenShift cluster, where every pod must be admitted under `restricted-v2` and nothing may be left on the cluster; in a publishing run it runs every published image without `test.openshiftWaiver` and its signed result is attached to the release, and it runs daily on every published release | `scripts/smoke-test.sh`, `make smoke`, `make test-smoke`, `scripts/smoke-openshift.sh`, `scripts/smoke-sweep.sh`; for a Crossplane package, `scripts/xpkg-smoke.sh`: a real Crossplane installs it under the same restrictions |
| Cluster, for an image that cannot run restricted | The owner may allow an image root and named capabilities: `test.securityProfile` in `image.yaml` (check-image rule 31, ADR-010 rev 5). The smoke test checks every pod for anything more, and on OpenShift makes an SCC of the run's own for it. Never say "restricted" of such an image | `scripts/smoke-test.sh` |
| Functional | What the image does, not just that it starts. **Required for every image** (ADR-010): `functional/test.sh` runs against the running image and its exit status decides. An image without one carries `test.functionalWaiver` in `image.yaml`, with a reason and a date at most 30 days ahead on which the rule fails. The same test runs wherever the pipeline has a cluster | `images/<name>/functional/test.sh`, run by `scripts/smoke-test.sh` |
| Chart | The image in each Helm chart that deploys it (`charts:` in `image.yaml`, rule 36, story T.3): the chart pinned by version and digest, installed under the same restrictions with no route to the internet, every pod on the image under test (none on upstream's), the chart's own `helm test`, the functional test against that install, an upgrade from `upgradeFrom` with the previous release, and the do-nothing stand-in must fail. Runs after the smoke test on kind and on OpenShift; an image with a dated `chartsWaiver` is skipped and says so; a Crossplane package's entry may be `coveredBy` another image's scenario that installs it (rule 36), and is not run itself | `scripts/chart-test.sh`, `scripts/chart-deploy.sh`, `scripts/chart-postrender.sh`, `scripts/chart-cleanup.sh` |
| Stack | Images that only work together are built from the same checkout and run with each other, not with upstream's builds of their peers | `stacks/<name>/images`, `stacks/<name>/test.sh`, run by `scripts/stack-test.sh`, `make stack STACK=<name>` |
| End to end | A PR run goes prefetch → offline build → SBOM → CVE gate → preflight → publish rehearsal against a local registry; a separate job proves builds cannot reach the network, that a locked UBI package and a locked Python sdist (C extension included) install from the prefetch offline; another that the CVE gate sees compiled-in sources and Python packages in a venv | `build-certify.yaml`, `make test-hermetic`, `make test-gate` |

Rules for working with it:

- **Run `make verify` before calling a change done**, and report its real
  output. It needs a running container engine (`ENGINE=docker` or `podman`);
  every tool is a container image pinned by digest in `tools.env`, the only
  place a shared tool is pinned (a test fixture only one image's or stack's
  tests use is pinned in its own `test-pins.env`, story DX.6).
- **A new rule starts as a failing case in `tests/run.sh`**, then the rule.
- **The gates of story Q.1 run on every pull request** (`docs/method.md`, "Gates against agent mistakes"): a changed check is swept over every image (`intended: <text>` in the PR for a finding it loses on purpose); a fix needs a test that fails without it; every build checks the source's licences. Never add the label `no-regression-test` yourself.
- A check that cannot run must fail. Never make one skip silently.
- Scripts must run on bash 3.2 (macOS) and bash 5 (CI).
- Every image has a functional test of its main jobs, with a control (ADR-010).
  "It starts" is never enough to publish.
- A functional test must fail without the thing it tests. The smoke test
  checks this on every run: after the test passes, it runs it a second time
  on the same image, which must pass (a test may not depend on a clean
  namespace), then replaces the image under test, in place, with one that
  does nothing (UBI minimal) and runs the test again, which must fail (T.2,
  SA-9845). For a Crossplane package
  the stand-in goes into its DeploymentRuntimeConfig. A test may use only
  `kubectl` and its own namespace.
- Never say an image "works on OpenShift". Say "passed on OpenShift
  <version> on <date>" exactly when its test history holds that passing
  OpenShift run (ADR-010 rev 4), for that digest, and nothing broader.
  Otherwise say "passes the smoke test under restricted pod security".
- The OpenShift test cluster outlives every run: a test must delete every
  cluster-scoped object it makes (`smoke/cleanup.sh`, `teardown_file`), or
  the run fails (`scripts/leftovers-allowed.txt` lists, with reasons, the
  only exceptions).
- `make image` under emulation on an Apple Silicon Mac is very slow. Use the
  PR's CI run as the image-level evidence and say that you did.
- For anything the checks do not cover, say plainly what was checked by hand
  and what was not checked.

## Conventions

- **ADRs never rewrite history (ADR-001).** To change a decision, either
  **revise** it (copy the old version to `docs/adr/archive/<name>.vN.md` and
  bump the revision in the header) or **supersede** it (set the old ADR's status
  to `Superseded by ADR-NNN`). ADRs are accepted by PR review before the
  implementing change merges.
- **Mark unverified facts with ⚠️** and say what would verify them. Remove the
  mark only after checking, and record the date.
- **Commits:** one logical change; the message says what and why and cites the
  story or ADR. Feature branch, never `main`.
- **This repository is public.** Jira keys may be cited (they open only with a
  Stakater login). A private repository is never named, in files, commits,
  pull requests or issues: describe it ("SCO's charts", "MTO's operator").
  Nor is a private repository's commit hash. `scripts/check-public.sh`
  (in `make verify`) fails on a private repository's path. Owner, 2026-12-06.
  **Nor is a customer or prospect**, anywhere (files, commits, pull requests,
  issues): describe the need instead ("if a product asks for it"). Jira
  tickets may name them; text copied from Jira into this repository must not.
  No script checks this: whoever writes, agent or person, checks it before
  committing. Owner, 2026-12-22.
- **Licence claims are checked, not recalled.** Before saying a licence
  allows or forbids something, read the project's own licence page or
  `LICENSE` at that version, and state the version, the date checked and the
  source. `docs/licences.md` is policy (what needs a sign-off), not a register
  of what each project's licence is ("Check before you claim").
- **Docs move with the change.** A change that leaves the README, an ADR
  reference or this file stale is unfinished.
- **One step, one script.** Each pipeline step is a script in `scripts/` that
  runs the same locally and in CI. Workflows only call them (ADR-007).

## Layout

```
images/<name>/image.yaml       one manifest per image: kind (container, or xpkg for a Crossplane package), upstream tag + commit + published image (or noImage), prefetch ('[]' when every input is an extra source; and dropVendor, and extraSources for a part built from a second repository, with submoduleOf for a git submodule of another source, compiledIn, purl and cpe for one that ends up in the artifact, headersFor for the headers of a UBI package at its locked version, and noHttps for a git:// repository), deviations, licence (and licenseChoice, when upstream offers several, Q.2), test command (and test.openshiftWaiver for an image that cannot run on OpenShift, rule 25), parity (differences from upstream's image, rule 35), charts (the Helm charts that deploy it, each with its values, preInstall and cleanup scripts; or chartsWaiver, rule 36, story T.3; for a Crossplane package, coveredBy: images/<image>#<entry>, another image's scenario that installs it), no `redhat:` block (rule 13, ADR-002 rev 27), build.gradle (a Gradle image's record by digest, repositories and builds, rule 43), notes (free text: what is tested, who deploys it, a caveat; never a label, so a change to notes alone neither rebuilds nor releases the image, rule 39, SA-10730)
images/<name>/Containerfile    hermetic build stage + parameterised, digest-pinned UBI (or hi/<name>, ADR-004 rev 4) runtime stage
images/<name>/patches/*.patch  optional dependency-only patches (version bumps, or a lockfile upstream does not commit), each listed under deviations; or a kind: script deviation's change to an upstream script, by the owner's decision (rule 41, story B.1)
images/<name>/vex.openvex.json optional CVE exceptions
images/<name>/artifacts.lock.yaml, keys/  optional: build tools from their signed release tarballs (Bison, Flex for PostgreSQL), declared in build.buildTools, never shipped (ADR-003 decision 16, rule 29); or an upstream's signed source archive, upstream.sourceDist (RabbitMQ's, ADR-003 decision 20, rule 42)
images/<name>/rpms.in.yaml     optional: UBI packages the image installs; rpms.lock.yaml pins each by URL, checksum and size, against the runtime base (ADR-003 decision 15)
images/<name>/pip/             optional: a Python application's hashed lock, requirements.txt and requirements-build.txt, sdists only, written by scripts/pip-lock.sh (build.python in image.yaml: upstreamLock or requires, replace, venv; check-image rule 40, ADR-003 decision 19)
images/<name>/test-pins.env    optional: test-fixture pins only this image's tests use (or stacks/<name>/test-pins.env), the format of tools.env; lib.sh load_image_pins loads it, Renovate keeps it current, a name is set in one place only (story DX.6)
images/<name>/smoke/*.yaml     optional fixtures the smoke test deploys first (RBAC, a stub dependency)
images/<name>/smoke/deploy.sh  optional: the image deploys itself for the smoke test (it needs an init step or its own chart); cleanup.sh undoes it. It should add the init container it is handed (TEST_NO_INTERNET_INIT) and the label stakater.com/no-internet to the pods it makes
images/<name>/functional/test.sh required test of what the image does (ADR-010); gets TEST_NAMESPACE, TEST_POD, TEST_IMAGE, TEST_TIMEOUT, the tool pins of tools.env, and its own test-pins.env
stacks/<name>/images, test.sh  images that only work together, and the test that runs them with each other
docs/licences/images/<name>.yaml  one image's licence facts (compiledIn, notes) and, for an ask-first licence, the owner's signoff (rule 37, story DX.6)
charts/<name>/chart.yaml       a chart's ledger: an upstream pin (a wrapper) or source: stakater (a chart we write, ADR-012 rev 6: chart/ with ci/<scenario>-values.yaml and files/*.sh, tests/unit (helm-unittest), tests/scripts (bats), tests/functional/<scenario>.bats run by the image's functional test in the chart test)
approved/images.yaml           the approved list (ADR-011): one entry per job, digests approved, sources redhat, factory or stakater
approved/charts.yaml           the approved charts (ADR-011 rev 3): one entry per chart the factory publishes, its digests at ghcr.io/stakater/hardened/charts/<name>; publish-charts.yaml adds each on the same rolling auto/approved pull request
approved/in-use/<product>.yaml what a product runs today: each image's group, decision, the entry it moves to, and its tracking
scripts/approved.sh            lint (in make verify), check <reference> (the one answer to "is this image approved?"), newest <name> (the newest approved digest, for a test), report <in-use file>
scripts/approved-add.sh        adds a published digest to a factory entry (or a new factory entry); --chart: to approved/charts.yaml
scripts/approved-pr.sh         publish.yaml's approve job: approved-add.sh for each published digest, on the one rolling pull request on auto/approved; starts verify
scripts/new-image.sh           scaffolds images/<name>/ from scripts/templates/ (go, rust or python) (licence.yaml: a sign-off file); writes nothing outside it, so two admissions never conflict (story DX.6, tests/run.sh "admissions")
scripts/check-image.sh         our own rules for one image directory
scripts/check-chart.sh         the static rules of charts/<name>/ (ADR-012 rev 6): the ledger's form; for a chart we write, LICENSE packaged, helm lint per ci/ scenario, kubeconform (custom resources too: CRDs-catalog pinned, scripts/chart-schemas/), helm.sh/images both ways and approved, the rule 10 pod rules, helm-unittest and the scripts' bats tests (make check-charts, in make verify)
scripts/chart-schema.sh        a strict kubeconform schema from a pinned CRD, for a kind the pinned catalogues lack (scripts/chart-schemas/: the OpenShift 4.19 Route); networked, by hand (C.4 step 4)
scripts/check-public.sh        this public repository names no private repository (in make verify)
scripts/fetch-source.sh        pinned commit, moved-tag check, a server that does not answer asked again (net_git, SA-10395), any extra pinned sources (a submodule checked against its parent's gitlink), dependency-only patches (and a kind: script patch to exactly the files its deviation names), drops upstream's vendor/ when image.yaml says so
scripts/prefetch.sh            Hermeto prefetch (the only networked build step); adds the rpm fetcher when the image has rpms.lock.yaml, and one pip entry (sdists only, both files checked first) when it has pip/ (ADR-003 decision 19); then moves the checkout's .git out of src/ to src.git, tagged with the checked release tag, which a Go Containerfile copies so go build stamps the release (story V.4)
scripts/rpm-lock.sh            writes rpms.lock.yaml with Konflux's rpm-lockfile-prototype against the image's base (networked, never in a build); bump-base.sh runs it, and so does the manual workflow rpm-lock.yaml, which commits the lock to a branch (story U.2); for prefetch '[]' it skips Hermeto and writes an empty dependency SBOM
scripts/lock-guard.sh          the guards of the lock workflows rpm-lock.yaml and pip-lock.yaml (lock-guard.sh rpm|pip): inputs (run from main only; never main or auto/*; an image with rpms.in.yaml, or build.python) and changes (only the lock files changed, and none is empty)
scripts/pip-lock.sh            writes a Python image's hashed lock, pip/requirements.txt and requirements-build.txt, with pip-compile and pybuild-deps (pinned in scripts/pip-lock.requirements.txt) in the build stage's Python; upstream's own lock is copied with only build.python.replace (pip-upstream-lock.sh); networked, never in a build; the manual workflow pip-lock.yaml runs it (ADR-003 decision 19, story Y.1)
scripts/pip-req-check.sh       one hashed requirements file: --require-hashes, name==version with sha256 (or an https archive with one), no index or VCS line; check-image rule 40 and prefetch.sh run it
scripts/maven-lockfile.sh      records a Maven image's lockfile: runs its build once with the network and lists every file Maven downloaded (Red Hat GA, then Central by Google's mirror; never in a build), pushed as one OCI image to ghcr.io/stakater/lockfiles/<name> by the manual workflow maven-lockfile.yaml (story L.3)
scripts/gradle-lockfile.sh     records a Gradle image's lockfile (story L.5, ADR-003 decision 21): runs each of its Gradle builds (build.gradle.builds) once with the network, against only build.gradle.repositories (scripts/gradle-init.gradle replaces every other repository, here and in the offline build), and lists every file in Gradle's download cache with its URL (the repository whose checksum matches) and sha256, with Gradle's own verification-metadata.xml; pushed as one OCI image to ghcr.io/stakater/lockfiles/<name> by the manual workflow gradle-lockfile.yaml; prefetch.sh replays it through Hermeto's x-maven, and the build runs gradle --offline (rule 43)
scripts/maven-align.sh         writes a Maven image's kind: alignment patch from Red Hat's published POMs (alignedTo): versions, the Quarkus BOM, added managed dependencies (ADR-003 decision 18); fetch-source checks every pom.xml patch
scripts/build-image.sh         fetch -> source licence check -> prefetch -> build with the network off
scripts/advisory-review.sh     an independent model reviews a pull request's diff against CLAUDE.md and posts one comment; advisory, never a gate; OpenAI-compatible provider (OpenRouter default), secret AI_REVIEW_API_KEY and variable AI_REVIEW_MODEL, added by a person (Q.1 gate 8; workflow advisory-review.yaml; docs/setup.md step 11)
scripts/check-sweep.sh         a changed check (check-image, check-labels, check-parity), old and new, over every image and its newest published release: a lost finding fails unless the pull request says 'intended: <text>' (Q.1 gate 1; workflow check-sweep.yaml)
scripts/check-regression-test.sh  a fix (branch fix/, or a commit subject that says fix) changes a test, and with tests/ changed, the head's tests fail on the base (Q.1 gate 2; workflow regression-test.yaml; escape: the label no-regression-test, added by a person)
scripts/check-pip-licence.sh   a Python image: each shipped package's licence from its own prefetched sdist (PKG-INFO), against docs/licences.yaml and the image's sign-off file (packages); build-only packages listed, not checked; build-image.sh runs it after the prefetch (story Y.1)
scripts/check-source-licence.sh  the fetched source carries upstream.license and nothing docs/licences.yaml puts in 'never' (trivy's licence scan, offline; Q.1 gate 6), except an offered licence in the file that offers upstream's choice (upstream.licenseChoice, Q.2); its report goes with the evidence
scripts/test-image.sh          labels, /licenses, non-root, starts
scripts/check-labels.sh        the label policy (ADR-009), checked on the built image
scripts/check-hygiene.sh       checks every image must pass: numeric user, entrypoint, safe PATH, no password hashes, no setuid files beyond the base's, no build leftovers
scripts/check-parity.sh        ours against upstream's published image of the same version (image.yaml upstream.image): entrypoint, command, user, the paths charts call; each difference recorded under parity with a reason; upstream's image read from our mirror's copy of the same digest when there is one (story T.4)
scripts/mirror-upstream.sh     OUTWARD-FACING: copies upstream's reference image into ghcr.io/stakater/mirror/<repository's last path element>, by digest, no tag, private (story T.4, SA-10785); only the manual workflow mirror-upstream.yaml runs it
scripts/check-package.sh       for a Crossplane package (kind: xpkg): /package.yaml follows Crossplane's package specification
scripts/scan-image.sh          SBOMs + CVE gate, with two scanners (trivy and grype; either one fails it), and grype again on the compiled-in sources list; check-vex.sh checks exceptions, and lists the temporary ones the gate sets aside itself
scripts/scanner-db.sh          the trivy and grype databases as one snapshot (story DX.7): build (only scanner-db.yaml, on main, every 6 hours: pushed by digest to ghcr.io/stakater/tools/scanner-db, signed, then tagged with its UTC time), pull <dir> (the newest tag, its manifest and layer checked against their digests, refused past SCANNER_DB_MAX_AGE, 30 hours), check <dir>; a missing or stale snapshot fails, unless SCANNER_DB_ON_MISSING=download
scripts/sources-sbom.sh        the compiled-in sources list (SPDX) an image carries at /usr/share/<name>/sources.spdx.json: its compiledIn sources (ADR-008 rev 4), and its main source's upstream.purl/cpe, the vendor.info files build.sourcesSbom.vendorInfo lists, and a signed source archive's lock entries (rev 6); test-gate.sh proves the gate sees it, C and Erlang (make test-gate)
scripts/check-source-dist.sh   an upstream's signed source archive (upstream.sourceDist, ADR-003 decision 20, rule 42): signature by the declared key, every file the commit's or a declared generated path, every bundled dependency equal to what the archive's own erlang.mk fetches again from hex.pm and git (networked, compare only); build-image.sh runs it after the prefetch, then the licence gate over the unpacked archive
scripts/preflight-dry-run.sh   Red Hat's container checks, locally, as a quality check: nothing submitted, never called certification (ADR-002 rev 27)
scripts/test-hermetic.sh       proves a build step cannot reach the network, and that a locked UBI package installs from its prefetched repository offline
scripts/smoke-test.sh          runs the image as a pod under restricted pod security, with no route to the internet, and asks it to serve
scripts/xpkg-smoke.sh          the smoke test of a Crossplane package: a real Crossplane installs it, after its dependencies (our published builds, from the test's own registry through an ImageConfig, story X.2); xpkg-smoke-cleanup.sh undoes it; XPKG_SMOKE_RENDER=1 prints its manifests without a cluster; XPKG_SMOKE_DUMP=1 prints what Crossplane knows of it (revisions, its kinds' objects with conditions and events, ClusterRoles, log), for smoke-test.sh's failure dump (SA-10769)
scripts/xpkg-deps.sh           a package's dependencies (spec.dependsOn of its /package.yaml), each with its pin in tools.env (<NAME>_IMAGE); fails on one that is not ours (ADR-005 rule 3) or has no pin
scripts/smoke-kind.sh          the same on a throwaway kind cluster; test-smoke.sh proves it can fail (writes to the root filesystem, never listens, needs the internet)
scripts/chart-test.sh          the image in each Helm chart its image.yaml declares (T.3): smoke-test.sh with chart-deploy.sh (pinned fetch, digest check, helm install through chart-postrender.sh, helm test) as its deploy step and chart-cleanup.sh as its cleanup; smoke-kind.sh and smoke-openshift.sh run it after the smoke test
scripts/bats.sh                runs a functional/test.bats with bats from the pinned BATS_IMAGE (ADR-010 decision 10)
tests/e2e/, scripts/e2e.sh     payload and upgrade tests in Go (sigs.k8s.io/e2e-framework) on a throwaway kind cluster; make e2e, and nightly in CI; make e2e-redis, charts/redis's failover, partition, durability and upgrade suite on kind with four workers (C.3 step 5)
scripts/functional-lib.sh      helpers a functional test may source: restart a pod from its own definition (cleanly or by force), start a client pod that has curl
scripts/functional-helper-function.sh  installs one of our published Crossplane functions as a helper for a functional test (a function that makes nothing needs one that does)
scripts/stack-test.sh          builds the images of a stack and runs them together on a throwaway kind cluster; STACK_FROM_PUBLISHED=1 runs their published releases instead (DX.4)
scripts/smoke-openshift.sh     level 2: the same on OpenShift, for a published digest, in a fresh project (or SMOKE_NAMESPACE); restricted-v2 required, nothing may be left behind
scripts/cluster-lock.sh        run [--shared] [--group <g>]... -- <cmd>: one Kubernetes Lease on the OpenShift test cluster, taken by every job of every repository that tests there (story P.2h); --shared joins a session of parallel tests on it, --group also takes a Lease per API group (story P.2l)
scripts/test-scope.sh          namespaced, scoped or serial: whether an image's test can collide with another on the OpenShift test cluster, derived from its files (crd-groups.txt, kind: xpkg, charts:, a cluster-scoped kind named in smoke/ or functional/); image.yaml test.cluster may only be more careful (check-image rule 44); --locks: the options for cluster-lock.sh (story P.2l)
scripts/smoke-sweep.sh         removes what earlier runs left on the OpenShift test cluster (and the webhook configurations that call a smoke- namespace), clears the finalizers of our own custom resources whose controller is gone (ADR-007 rev 8 rule 4, "cleared"), and says what a finalizer still holds ("still terminating"); leftovers-allowed.txt: what may stay, and why
scripts/cluster-hygiene.sh     lists (and with --apply removes) unmarked leftovers of our tests and dead webhook configurations on the OpenShift test cluster, a reason per object; hygiene-ours.txt: the names our tests' charts use (P.2i, workflow cluster-hygiene, by hand)
deploy/openshift-runner/       the RBAC the cluster's owners apply for the self-hosted runner (least privilege, checked by tests/run.sh)
.github/build-runners.yaml     the build runners' label and maximum (ADR-007 rev 7, DX.5); the runners themselves are in the organisation's runner configuration, outside this repository; tests/run.sh: no secret, login or id-token on the label, max-parallel at most the maximum
.github/openshift-runners.yaml  maxParallel: how many OpenShift jobs of the daily re-test run at once (story P.2l); tests/run.sh: no OpenShift matrix wider
scripts/publish-plan.sh        staging repository, version, visibility, and whether the publish runs the image on OpenShift (not with test.openshiftWaiver)
scripts/next-release.sh        next <version>-<release> number; list-tags.sh reads the registry
scripts/snapshot-version.sh    the snapshot name of an untagged commit, v<base>_git<UTC date>[_<n>].<hash> (ADR-002 rev 25); fetch-source.sh checks it, new-image.sh writes it
scripts/push-image.sh          pushes by digest, with no tag, and prints the digest reference; assert-tag-free.sh refuses an existing tag
scripts/sign-image.sh          signs a digest and attests both SBOMs and the test results; a release is tagged only after it (ADR-002 rule 3, rev 17)
scripts/copy-image.sh          copies a digest to another repository, unchanged; by digest, with no tag, unless one is given (promote-image.sh uses it)
scripts/promote-image.sh       the tag, last: copy-image.sh to a free tag; a tag that already holds the digest is resumed (a re-run); any other digest is refused
scripts/cosign-retry.sh        cosign sign and attest, retried when Sigstore or the registry does not answer; a refusal fails at once
scripts/assert-visibility.sh   fails if a staging package is more open than its image declares
scripts/publish-rehearsal.sh   the registry half of a publish against a local registry
scripts/changed-images.sh      which images a merge touched
scripts/changed-charts.sh      which charts a merge publishes: a chart we write with publish: in its ledger, whose chart/ changed or that just gained publish: (publishing_charts in change-kind-lib.sh, story DS.6)
scripts/publish-chart.sh       OUTWARD-FACING: packages a chart we write and pushes it to ghcr.io/stakater/hardened/charts/<name> by digest, no tag (Helm's artifact through a registry of the run's own, then crane by digest); a version already published is refused (ADR-012 rule 40); only publish-charts.yaml runs it
scripts/sign-chart.sh          signs a chart's digest and attests its test result (no SBOM: a chart holds templates; its images carry theirs); tagged only after it
scripts/chart-test-result.sh   the test result a chart's publishing run signs: its check-chart.sh run, and nothing the run did not do
scripts/ci-base.sh             the commit images.yaml compares against: a pull request's base, where a branch leaves main for a run started by hand or by the re-scan, all zeros (everything) only on main or with input all (DX.5)
scripts/pr-images.sh           what a pull request must build, and what it only re-tests (DX.4): an image change a merge would publish (change-kind-lib.sh, as changed-images.sh) is built; a change to tests only (an image's functional/, smoke/ or test-pins.env, its test waivers, TEST_SCRIPTS, BY_USER, the chart test's scripts, charts/<name>/; an xpkg smoke script, the Crossplane packages (kind: xpkg)) re-tests the published releases; a pin in tools.env, what uses it; nothing for a change to image.yaml's notes only, the rules, the tests, the source of a pipeline tool (tools/), verify.mk and the scripts it lists as unable to change an image (the CVE gate's, network and smoke self-tests among them); everything for any other shared file
scripts/timed.sh               runs one step and adds its duration to the run summary (the runner pilot, runner-pilot.yaml)
scripts/change-kind-lib.sh     the one definition of a change a merge publishes, for changed-images.sh and pr-images.sh (DX.4)
scripts/retest-resolve.sh      pr-images.sh's re-test lists, less what has no release of its current version (built instead); a registry that does not answer fails it
scripts/published-release.sh   the newest published release of an image's current version, or nothing; for retest-image.sh, retest-resolve.sh and stack-test.sh
scripts/notify-slack.sh        tells a Slack channel an image was published; the webhook is the secret SLACK_WEBHOOK_URL
scripts/daily-report.sh        the daily re-test in one Slack message: counts, versions, each failure's stage, issue and log (N.2)
scripts/site-data.sh           the catalogue site's data (Stakater Hardened Artifacts): every image, its releases and what changed in each (labels + git history), evidence and CVE exceptions (from its VEX file); no Red Hat status (ADR-002 rev 27); the charts of charts/ (private, no address) for charts.html; daily.json for the daily page (N.2)
scripts/site-pages.sh          the catalogue's static pages from site-data's JSON (story S.2): products/<id>/index.html with the ten sections, its markdown copy index.md, sitemap.xml, robots.txt, llms.txt; per page title, description, canonical, Open Graph, JSON-LD; never a GHCR address of ours (make site runs it)
site/                          the catalogue site's pages (static; they render site-data's JSON), and external.json: images used from Red Hat, scanned with grype at each generation; products.json: which images are one product (versions or parts), its name and category, every other image a product of its own (story S.2)
scripts/rescan-image.sh        scans the newest published release; scan-findings.sh and latest-release.sh support it
scripts/report-findings.sh     one GitHub issue per image for its open findings
scripts/test-result.sh         what was tested, from the tests' own logs, as an in-toto test-result predicate; the publish step signs it and attaches it to the image
scripts/retest-image.sh        tests the newest published release again, without rebuilding, stopped after RETEST_TIMEOUT; report-test.sh keeps one issue per image that fails; in a pull request (DX.4) also the image checks (RETEST_IMAGE_CHECKS) and the upgrade test (RETEST_UPGRADE)
scripts/retest-openshift.sh    one image's daily re-test on OpenShift (one job per image, P.2f): the result, the waiver, the record
scripts/fix-kind.sh            what auto-fix.sh changed: none, base (the Containerfile, and rpms.lock.yaml) or other (DX.5)
scripts/fix-unchanged.sh       a fix branch already holds this fix (by patch-id): the re-scan pushes nothing and starts no checks
scripts/base-fix-pr.sh         every base-only fix of the day as one commit on auto/fix-base, the re-scan's one rolling pull request
scripts/auto-fix.sh            prepares the fix: bump-base.sh for UBI packages, fix-go-deps.sh + update-deviations.sh for Go modules
scripts/lib.sh, tools.env      shared: container engine, and every shared tool image pinned by digest; load_image_pins <dir> adds an image's or stack's test-pins.env
tools/build-runner/            the build runners' image: GitHub's runner image by digest plus make, gawk, kind and kubectl (an assembled tool: ARG TOOL_VERSION, no patches/); published by tools.yaml like Hermeto
tools/hermeto/                 a patched Hermeto (ADR-003 decision 12): upstream's image by digest, patches offered upstream with DEP-3 headers, a self-test run in its build; check-tool.sh (in make verify) and build-tool.sh; .github/workflows/tools.yaml publishes it on merge
Makefile                       make image (one image) and the other targets the image and stack jobs run (IMAGE_GOALS); make verify (repo checks)
verify.mk                      make verify's targets, the linters, site and e2e: the Makefile reads it only for a goal outside IMAGE_GOALS, so pr-images.sh lists no image for it (SA-10773)
tests/run.sh, tests/fixtures/  tests for the scripts and the checks; each section (`# ----- <name>` to the next) runs as its own process, in parallel (tests/sections.sh, SA-10754): it may use only the prelude and itself; tests/run.sh --list, tests/run.sh <section>
.github/workflows/             verify.yaml, images.yaml (PR builds), publish.yaml (merges to main), build-certify.yaml (the reusable pipeline both call)
renovate.json                  keeps upstream versions, base digests and tool images current
renovate-presets/              the Renovate preset consumers extend for the release tags (ADR-014, docs/consuming-releases.md); make verify validates it, and pr-images.sh lists nothing for it
.claude/                       the verify hook and the skills above
docs/                          vision, method, roadmap, planning docs, ADRs, references
```
