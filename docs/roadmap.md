# Roadmap

Stories are the unit of delivery. Each one must serve `docs/vision.md`.

## How we work

- **Story format:** *As a `<role>`, I want `<capability>`, so that `<value>`.*
  Each story has a **Done:** line a third party could check.
- **Lifecycle:** **📝 Draft** (written, not agreed; may be re-scoped or killed)
  → **👍 Approved** (a human said build it) → **🔨 In progress** → **✅ Done**
  (Done line met, checks green, planning doc linked).
  Nothing moves from Draft to In progress without explicit approval.
- **One story at a time**, end to end, then demoed.
- **Walking skeleton first:** one image through the whole pipeline before a
  second image or a second artifact kind.
- The full method is in [method.md](method.md).

## Phase 0 — method and decisions

**Story DX.1 — the method and the decisions are written down and agreed** ✅ *(merged as PR #1, 2026-11-25)*
*As a maintainer or a cold agent session, I want the working method, the vision
and the ADRs agreed and in the repo, so that nobody builds from unreviewed
decisions or re-derives the method from chat history.*
- **Done:** `CLAUDE.md`, `docs/method.md`, `docs/planning/TEMPLATE.md`,
  `docs/vision.md` and this roadmap exist and are approved; each ADR has been
  reviewed and is either accepted as is, revised, or marked Proposed with its
  open questions listed; the README no longer describes files that do not exist.

**Story DX.2 — `make verify` runs the static and unit checks** ✅ *(planning: [dx2-make-verify](planning/dx2-make-verify.md))*
*As a contributor, I want one command that lints Containerfiles, scripts,
`image.yaml`, the Renovate config and workflows, so that "red → green" is
possible before any CI exists.*
- **Done:** `make verify` runs hadolint, shellcheck, the `image.yaml` rules
  (`scripts/check-image.sh`), `renovate-config-validator` and actionlint, plus tests for
  `scripts/new-image.sh`; it fails on a deliberately broken fixture for each;
  a Claude Code edit hook runs it after edits to those files.

**Story DX.3 — a pull request tests only what it can affect** 👍 *(approved by the owner 2026-12-04: "test only what changed"; planning: [dx3-pr-tests-what-changed](planning/dx3-pr-tests-what-changed.md))*
*As the factory team, I want a pull request that changes one image to build
and test that image, its stacks and the images whose tests use it, so that a
one-image change does not wait about 45 minutes for 28 images it cannot have
changed.*
- **Done:** `scripts/pr-images.sh` lists what a pull request must test: the
  changed images, the images whose own files name them, and the stacks of all
  of those; a stack change tests the stack and its images; docs test nothing;
  any other file tests everything, as before. `images.yaml` uses it on pull
  requests and tests everything otherwise. Each rule has a case in
  `tests/run.sh`.
- **Narrower, 2026-12-21 (SA-10599):** the pull-request gates' own scripts list
  nothing; the chart test's scripts list the images that declare `charts:`;
  `charts/<name>/` lists the images that name it.

**Story DX.4 — a change to a test script re-tests the published images, without rebuilding them** 🔨 *(raised by the owner 2026-12-21, on #586: "why so many checks on this chart hardening?"; approved by the owner 2026-12-21: "approve DX.4"; Jira SA-10600; planning: [dx4-pr-retests-published](planning/dx4-pr-retests-published.md))*
*As the factory team, I want a pull request that changes only how images are
tested to run that test against the images we already published, so that a
change to `smoke-test.sh` does not rebuild 69 images it cannot have changed.*
- **Why:** `smoke-test.sh` runs for every image, so `pr-images.sh` rightly
  lists every image for a change to it. But every listed image is rebuilt from
  source first, and a test script cannot change what a build produces. #586's
  change to it (a `testPod` label selector that only Valkey's chart uses)
  rebuilt all 69 images and 7 stacks.
- **Proposal:** split the scripts into those that make an image and those that
  only test one (`smoke-test.sh`, `smoke-kind.sh`, `test-image.sh`,
  `check-labels.sh`, `check-hygiene.sh`, `check-parity.sh`, `check-package.sh`,
  `xpkg-smoke.sh`, the chart test's). A pull request whose shared changes are
  all of the second kind runs them against each image's newest published
  digest, as `retest-image.sh` already does every day. Images whose own files
  changed are still built. `tests/run.sh` keeps the split true, as it does for
  `STATIC_SCRIPTS`.
- **Open questions:** an image with no published release yet (built, as
  today); a stack (its images are published too); whether the evidence of such
  a run is enough for gate 1's sweep.

**Story DX.5 — the factory never takes more than its share of the organisation's runners** 👍 *(raised and approved by the owner 2026-12-22: "hardened-images can't take up all runners; we should limit and then we should be smartly using the runners"; Jira: see the pull request)*
*As every Stakater team, I want this repository's CI to leave runners for
everyone else, so that one day's re-scan does not stop the organisation's CI.*
- **Why:** on 2026-12-22 the daily re-scan prepared a base bump for all 68
  images and started `images` on each fix branch by hand. A manual start
  compared against all zeros, so each built every image: 68 runs made 7,714
  jobs and held all 20 of the organisation's runners for hours; other
  repositories' CI waited. The owner cancelled them (108 runs) and the
  `rescan` workflow is disabled until the rest of this story lands.
- **Done (step 1):** `scripts/ci-base.sh`: a run started by hand or by the
  re-scan on a branch compares against where it leaves `main` (everything only
  on `main`, or with the input `all`). Every matrix runs at most 6 jobs at once
  (`max-parallel`, stacks 3), and `tests/run.sh` fails on a matrix without a cap.
- **Done (step 2):** the re-scan pushes a fix branch, and starts its checks,
  only when its fix changed (`fix-unchanged.sh`, by patch-id). Every base-only
  fix (`fix-kind.sh`) goes on one rolling branch and pull request,
  `auto/fix-base` (`base-fix-pr.sh`, job `base-fix`), which closes the
  per-image pull requests it replaces and starts `verify` and `images` once.
  Then `rescan` is enabled again (by a person, after the merge).
- **Step 3 (planned):** a hard cap for the whole repository, on runners of its
  own: ephemeral runner pods on the OpenShift test cluster, on nodes of their
  own, with a privileged SCC and no RBAC (owner, 2026-12-24: "use the
  OpenShift test cluster, privileged SCC is fine"). GitHub's larger runners
  were ruled out because they are billed per minute. ADR-007 revision 7 comes
  first; then a pilot, then the move. Planning:
  [dx5-runners-openshift](planning/dx5-runners-openshift.md); Jira SA-10627.
  A person sets up the nodes and the runner set. *In progress:* steps 1 and 2
  are in the repository, as far as they belong here: the runner image
  `tools/build-runner`, the label and maximum `.github/build-runners.yaml`,
  and the hand-started pilot `runner-pilot.yaml`, checked by `tests/run.sh`
  ("no secrets on our runners"). The runners themselves go in the
  organisation's runner configuration, outside this repository (owner,
  2026-12-24); the planning doc lists what it must provide. The pilot has not
  run yet: it needs the nodes, the runner definition and the published runner
  image.

**Story DX.6 — an image's pull request changes only that image's files** ✅ *(raised 2026-12-23, Jira SA-10697; approved by the owner 2026-12-24: "yes do that so, we don't have any unnecessary conflicts"; planning: [dx6-image-pr-own-files](planning/dx6-image-pr-own-files.md); done 2026-12-25)*
*As an engineer adding or changing an image, I want my pull request to touch
only `images/<name>/`, so that merging another image's pull request never
makes mine conflict, go stale, or need its checks run again.*
- **Why:** on 2026-12-23, after a few image pull requests merged, eight open
  ones conflicted (#751, #772, #776, #782, #783, #611, #603, #610). On
  2026-12-24 five more had to have main merged into them, and two of those
  (#781, #777) conflicted in `README.md` and `tools.env`. Each merge from
  main runs the pull request's checks again. A heavy image's run takes
  100–190 minutes on the shared runners, so these conflicts cost more runner
  time and calendar time than anything else in the admission flow. Two pull
  requests once added the same pin, and main held it twice (#791).
- **Where pull requests collide today** (16 admission pull requests, measured
  2026-12-24): the image table in `README.md` (all 16), test-fixture pins in
  `tools.env` that only that image uses (12), rows in `docs/licences.md` (4),
  and the owner's sign-off, written in both `docs/licences-tldr.md` and
  `docs/licences.yaml` (3).
- **Proposal:**
  1. The image table leaves `README.md`. The catalogue site already
     generates the same list from `images/*/image.yaml` (`scripts/site-data.sh`),
     so the README links to it and keeps a short summary that does not name
     each image. A generated file that is committed would still conflict, so
     nothing generated is committed.
  2. Each image's licence facts and the owner's sign-off move to one file per
     image, `docs/licences/images/<name>.yaml`, which rule 37 reads.
     `docs/licences.md`, `docs/licences-tldr.md` and `docs/licences.yaml` keep
     only the policy (CLAUDE.md: "policy, not a register"). A sign-off is
     still its own file, so it stays a separate change a reviewer sees.
  3. A test-fixture pin that only one image's tests use moves to
     `images/<name>/test-pins.env`. A pin that several images use stays in
     `tools.env`. Renovate and the scripts that run an image's tests read both.
  4. Nothing generated is committed, since a generated file in the repository
     would conflict in the same way.
  5. `scripts/new-image.sh` and `/add-image` write only inside `images/<name>/`
     (and a sign-off file when one is needed).
- **Done when:** in `tests/run.sh`, two branches that each add a fixture
  image to the same `main` merge in either order without a conflict, and
  `new-image.sh` changes no file outside `images/<name>/`. `make verify` and
  the site show the same images and licences as before the change.
- **Not in scope:** `approved/images.yaml` (it already has one rolling pull
  request, ADR-011) and the roadmap.
- **The owner's answer (2026-12-24):** the README stops listing each image
  and points to the catalogue site. The site lists private images without a
  pull address (ADR-002 rev 24), so nothing new becomes public. ⚠️ Prior art
  is not checked yet: Homebrew keeps one file per formula and has no
  hand-kept central list. A reference goes in `docs/references.md` before
  step 1 (ADR-002 rule 7).
- **Done (2026-12-25), in five pull requests:** the story and plan (#802);
  the README lists no image and points to the catalogue site (#808); each
  image's licence facts and the owner's sign-off in
  `docs/licences/images/<name>.yaml`, which rule 37 reads, and
  `docs/licences.yaml` keeps only the policy (#817); a test-fixture pin only
  one image's tests use in its `images/<name>/test-pins.env`, loaded by
  `lib.sh` `load_image_pins` and kept current by Renovate, with a name set in
  one place only: 22 pins left `tools.env` (#821); `new-image.sh`, the
  templates and the `/add-image` and `/pick-up-ticket` skills write nothing
  shared, and `tests/run.sh` ("admissions") proves it: two admissions from
  the same commit, each with a fixture pin and one with an ask-first
  sign-off, merge into each other in both orders with no conflict, and
  `new-image.sh` changes nothing outside `images/<name>/` and
  `docs/licences/images/`; its controls show two pins appended to
  `tools.env` conflict and a scaffold that writes the README is refused
  (steps 4 and 5, #825). Prior art: `docs/references.md` §33, with its
  ⚠️ kept. Still open: where the README rows' text goes (SA-10730).

**Story DX.7 — what a job downloads again comes from a cache it cannot poison** 🔨 *(step 1 in progress, from 2026-12-25; raised and approved by the owner 2026-12-25: "while we are touching the ARC configurations then why don't we start caching stuff if it makes sense between builds so, stuff happens far faster?"; Jira SA-10753; planning: [dx7-build-caching](planning/dx7-build-caching.md))*
*As an engineer waiting on a pull request, I want each job to stop
downloading what the last job already downloaded, so that CI is faster and
Docker Hub's refusals stop failing jobs, without a pull request being able to
change what another job reads.*
- **Why:** no workflow caches anything. Measured 2026-12-25 on four image
  jobs (memcached, kopia, keycloak, operaton), the scanner databases, tool
  and base image pulls, the kind node image and Hermeto's downloads take
  132–188 seconds of a 7–19 minute job (17–31 %), on every one of thousands
  of jobs a week. On our own runners (DX.5 step 3) each pod starts empty, so
  without a cache they get slower.
- **Proposal:** (1) one snapshot of the trivy and grype databases, built
  every 6 hours by a job on `main` only, pushed to GHCR, read by digest and
  its age checked by every scan, and named in the evidence; (2) pull-through
  registry caches on the test cluster for every image pulled by digest; (3)
  Hermeto's downloads through package caches, still checked against the
  lockfiles. A compile cache into the offline build is left out (ADR-003;
  decision SA-10765).
- **Done when:** the three steps are merged with their checks (a pull
  request cannot write a shared cache; a cached prefetch writes the same
  SBOM; `make test-hermetic` still passes), and before and after times for
  memcached, kopia and keycloak are recorded in the plan.

## Phase 1 — walking skeleton: OpenCost

**Story P.1 — a pull request builds OpenCost hermetically** 🔨 *(planning: [p1-opencost-pr-build](planning/p1-opencost-pr-build.md))*
*As the factory team, I want a PR to run pinned clone → Hermeto prefetch →
offline build → SBOM → CVE gate → preflight dry run for OpenCost, so that we
know the design in ADR-003, ADR-004 and ADR-008 works before we certify
anything.*
- **Done:** `.github/workflows/build-certify.yaml` exists as a reusable workflow
  (ADR-006) with this repo as its first caller; the runtime base and the
  toolchain image are digest-pinned and Renovate manages both (ADR-004); the
  image has been tried on `ubi-micro` and the result recorded; a PR run is
  green for `images/opencost`, including a start-up test of the image; the run
  fails when the tag does not match the pinned commit and when the build tries to reach the network; the "unverified items"
  list in the README is resolved item by item.
- **Open before this is ✅:** Renovate has not run on the repo, so "Renovate
  manages both" is configured and validated but not observed. The same goes
  for the managers added in review (tool images in `tools.env`, and the
  Containerfile's upstream version and commit). It needs the
  Renovate app enabled by a repository admin. Everything else in the Done line
  is met; the `ubi-micro` result is in ADR-004.

**Story P.1a — an upstream that vendors its dependencies can be built** 🔨 *(approved 2026-11-28; planning: [p1a-drop-vendor](planning/p1a-drop-vendor.md); decision: ADR-003 rev 3)*
*As the factory team, I want to build an upstream that commits a `vendor/`
directory Hermeto rejects, so that etcd-druid's operand images can be built
without loosening the prefetch.*
- **Done:** an image may declare `build.dropVendor: true`; the vendored copy is
  removed before the prefetch and dependencies are fetched and verified against
  `go.sum` as for any image; a declaration with nothing to drop fails;
  `etcd-wrapper` and `etcd-backup-restore` build in CI.

**Story E.1 — images that only work together are run together** 🔨 *(approved 2026-11-28; planning: [e1-stack-test](planning/e1-stack-test.md))*
*As a product team, I want the images I deploy as a unit built and run with
each other on every pull request, so that a set of images that each pass alone
but fail together is never published.*
- **Done:** a stack is a directory under `stacks/` listing its images, with a
  test; `scripts/stack-test.sh` builds them, runs them together on a throwaway
  cluster and fails if the test fails; pull requests run every stack; the etcd
  stack (etcd-druid, etcd-wrapper, etcd-backup-restore) is the first.
- **Why this exists:** on 2026-11-28 every check on the pull request adding
  the two etcd operand images was green while they could not work under our
  etcd-druid. The smoke tests run each image in a pod of their own making,
  next to upstream's peers.

**Story P.1b — an image with a web UI built with pnpm can be built** 🔨 *(approved 2026-11-28; planning: [p1b-pnpm-ui](planning/p1b-pnpm-ui.md); decision: ADR-003 rev 4)*
*As the factory team, I want to build Prometheus with its web UI from source,
with the network off, so that MTO gets a Prometheus we patch ourselves and no
part of it is an artifact someone else built.*
- **Done:** an image may list `pnpm` lockfiles in `build.prefetch` and build
  them in a stage of its own with digest-pinned Node and pnpm images;
  Prometheus builds that way in CI and serves the UI built here.

**Story P.2 — OpenCost is certified and published** 🔨 **Red Hat half ended by DS.5** (owner, 2026-12-28: no image is certified or distributed through Red Hat; what remains is the GHCR publish with its signature, SBOM and provenance) *(approved 2026-11-25; planning: [p2-publish](planning/p2-publish.md))*
*As the MTO team, I want a certified OpenCost image published with signature,
SBOM and provenance, so that MTO can reference it by digest.*
- **Done:** the Partner Connect component exists and its ID is in `image.yaml`;
  a merge to `main` pushes, signs, attests and submits; the image shows as
  certified in Red Hat's catalog; the README's verify commands succeed against
  the **public pull spec** from a machine outside CI (ADR-008 open question 1);
  the provenance level we claim is recorded (ADR-007).
- **State:** submitted. On 2026-11-27 the pipeline pushed `v1.121.5-6` to
  GHCR, copied the same digest to Red Hat's registry, signed it there and
  submitted it; certification is in progress. Not published: Red Hat's export
  approval for the component is pending. Still to do once it is published:
  pull it from `registry.connect.redhat.com` from outside CI.

**Story P.2a — every image is published to GHCR as a staging registry** 🔨 *(approved 2026-11-26; planning: [p2a-ghcr-staging](planning/p2a-ghcr-staging.md))*
*As a product team, I want every image that passes the checks pushed, signed and
attested to a registry Stakater controls, so that we can test it and keep adding
images without waiting for Red Hat's manual steps.*
- **Done:** a merge that touches an image stages it to
  `ghcr.io/stakater/ubi/<name>` with a `<version>-<release>` tag, a signature,
  two SBOM attestations and provenance; the README's verify commands succeed
  against it from outside CI; the package is confirmed not public; the Red Hat
  stage receives the same digest by copy; ADR-002 rev 5 is merged.

**Story P.2k — no release tag until the image is signed and attested** 👍 *(decided and approved by the owner 2026-12-13; Jira SA-10295, which closes SA-10264; planning: [p2k-tag-after-signing](planning/p2k-tag-after-signing.md); decision: ADR-002 rev 17)*
*As a consumer of a release tag, I want every tag to name an image that is
already signed and attested, so that an outage at Sigstore can never leave a
public release that fails verification and that rule 3 forbids removing.*
- **Why:** publish run 48767719087 (2026-12-11) pushed release tags first and
  signed second; Sigstore did not answer, and public tags such as
  `ghcr.io/stakater/ubi/api-syncagent:v0.9.0-2` were left on unsigned images.
- **Done:** a publish pushes to GHCR by digest with no tag, signs it, attaches
  both SBOMs, the test result and the build provenance, and only then creates
  the release tag; the OpenShift run, the promotion to Red Hat and the approved
  list need that tag; Red Hat's stage copies by digest, signs and attests there,
  then tags, then submits; a failed signature leaves no tag and a re-run of the
  failed job signs the same digest; `tests/run.sh` checks the order and
  `scripts/publish-rehearsal.sh` shows it against a local registry; the
  unsigned tags already published are listed, never removed.

**Story P.2b — an image is proven to run on OpenShift before it is promoted** 🔨 *(approved 2026-11-26, level 1 first; planning: [p2b-smoke-test](planning/p2b-smoke-test.md))*
*As a product team, I want every staged image deployed on a real OpenShift
cluster under the default restricted security context and checked for doing its
job, so that "certified" also means "works", and a broken image is never
promoted to Red Hat.*
- **Done:** each image declares a smoke test (how to deploy it and what a
  healthy answer looks like); after staging, the pipeline deploys the staged
  digest to an OpenShift test cluster under `restricted-v2`, waits for Ready,
  runs the check, and cleans up; promotion to Red Hat does not run unless it
  passes; pull requests run the same test on a local cluster with restricted
  pod security as an approximation.
- **State:** level 1 is done: every PR runs the smoke test on a local cluster
  under restricted pod security, and two broken fixtures prove it can fail.
  Level 2 (a real OpenShift cluster, gating promotion) is written: the
  pipeline is split into build, openshift and redhat jobs, and the openshift
  job runs the staged digest on an OpenShift cluster from a self-hosted
  runner (planning: [p2b-level2-openshift](planning/p2b-level2-openshift.md),
  ADR-007 rev 4). The runner exists and passed level 2 by hand on
  2026-12-04 in one namespace. 2026-12-04, owner: each run gets a fresh
  project and the runner a scoped ClusterRole (`deploy/openshift-runner/`,
  applied by the cluster's owners); nothing may be left on the cluster; the
  daily re-test also runs there. Same day, corrected: the cluster is
  **shared** with other workloads and their secrets, not dedicated, so
  ADR-007 rev 5 narrows the role (no CRD writes; ClusterRoles changed or
  deleted only by name), and the fourteen images that need escalate/bind,
  webhooks or CRDs get no OpenShift run there (owner: kind only until P.2e). ✅ only after the first publishing run passes it.
  Extended 2026-11-27 (approved by the owner 2026-11-28, with the instruction to merge its pull request):
  an image that cannot run as one bare pod ships `smoke/deploy.sh` and deploys
  itself into the same restricted namespace. Crossplane is the first.
- **Answered for level 2 (2026-11-30):** a new cluster, for the runners of
  Stakater's public repositories only, which does not exist yet; the
  credentials are the runner pod's own service account, with rights in one
  namespace. No GHCR pull secret: a private staged image cannot be tested yet.
- **Why this exists:** today nothing runs the image on OpenShift. The checks
  prove it starts with `--help` as an arbitrary UID in a plain container
  engine, and that it passes Red Hat's static checks. Neither proves it serves
  requests, runs with a read-only root filesystem, or works under an SCC.

**Story P.2e — tested on several OpenShift versions at once** 📝 *(raised by the owner 2026-12-04: "we need to support testing and validation on multiple and different OpenShift cluster versions; maybe 3 versions at the same time")*
*As anyone shipping a factory image to OpenShift customers, I want every image
proven on each OpenShift version we support, not one, so that "passed on
OpenShift" is true for the version a customer actually runs.*
- **Why:** P.2b level 2 tests on one cluster, shared with other workloads,
  so it proves one version, and cannot test the fourteen images that need
  escalate/bind, webhooks or CRDs (ADR-007 rev 5); dedicated clusters here
  could. Customers run several; OpenShift also changes what is available by
  version (Gateway API resources: BackendTLSPolicy from 4.22, TLSRoute later;
  SCO requires 4.22+, epic SA-9862).
- **Shape (to plan):** one dedicated cluster per supported version (likely
  three, e.g. the minimum, the current and the next), each with its own
  self-hosted runner labelled by version (`openshift-smoke-4.22`, ...), the same
  scoped RBAC (`deploy/openshift-runner/`), the same leftover snapshot and
  janitor; level 2 and the daily re-test run as a matrix over the versions;
  promotion to Red Hat needs every supported version to pass; the test history
  and the site show the result per version; claims stay per version ("passed
  on OpenShift 4.22 and 4.23 on <date>"). Decide which versions, how they are
  upgraded and retired, and the cost.
- **Depends on:** P.2b level 2 (#186) working on one cluster first.

**Story P.2f — the daily OpenShift re-test runs one job per image** 🔨 *(approved by the owner 2026-12-06; Jira SA-10038; planning: [p2f-openshift-per-image](planning/p2f-openshift-per-image.md); raised by the owner 2026-12-06: "why do we run all of them in one OpenShift block? maybe do it separately per image, so we can easily figure out which one fails and at which stage")*
*As the factory team reading a daily re-test, I want each image's OpenShift
run to be its own job, with its own status, log and time limit, so that one
image that hangs or fails does not hide or block the others, and the failing
image and stage are visible without reading one long log.*
- **Why (2026-12-06, run 47614964550):** `retest.yaml`'s `openshift` job tests
  every image in one step, in a loop, with one 300-minute limit. netbird-relay
  hung in its smoke test (a `kubectl` call that never returned) from 06:18
  until the run was cancelled at 08:54; every image after it was not tested
  that day, and which image had hung could only be read once the run was
  cancelled, because the smoke test's output goes to a file printed at the
  end. Failures of different images also sat in one job: three images failed
  on cert-manager's leftovers, not on their own (SA-9928). Pull-request builds
  already run OpenShift per image (`build-certify.yaml`, job `openshift`); only
  the daily re-test does not.
- **Shape (to plan):** the `openshift` job of `retest.yaml` becomes a matrix
  over the image directories `list` already outputs, one at a time on the
  shared cluster, each job named `on OpenShift (<image>)` with a per-image
  timeout (about 20 minutes; the longest passing image so far took about 5).
  The smoke test itself gets a time limit inside the job and, when it is hit,
  prints its log and the namespace's pods and events before failing, so a
  hang says where it stopped. Waived images (`test.openshiftWaiver`) are a
  job that reports "not run on OpenShift" with the reason, instead of a line
  in a shared log. Records and the per-image issue (`report-openshift`) work
  as today, from the matrix jobs' artifacts.
- **Risk to check first:** a GitHub `concurrency` group keeps one running and
  one pending job and cancels older pending ones, so a matrix whose jobs share
  `group: openshift-smoke` would drop images. One at a time must come from
  `strategy.max-parallel: 1` within the run, with the run-level group only
  keeping runs apart. ⚠️ Not checked: whether PR builds, which use the same
  group per image, already lose pending OpenShift jobs this way.
  **Checked 2026-12-06:** GitHub's docs ("Control the concurrency of workflows
  and jobs") confirm it, and add `queue: max` (up to 100 waiting, first in,
  first out). An experiment (run 47650168127, four matrix jobs per group):
  with the default queue two of four were cancelled, with `queue: max` none.
  No publish run has lost an OpenShift job yet only because just one publish
  run has reached that job so far (47642263172, one image); a publish of
  three or more images could have (when three wait at once). Decision: every self-hosted job keeps the
  one group `openshift-smoke` and gains `queue: max`, which keeps one job at
  a time on the cluster across workflows without dropping any (see the
  planning doc).
- **Cost:** a runner pod starts per image, about a minute each: roughly 35
  more minutes a night, still well inside the window before the site build.
- **Done:** a hanging image fails its own job at its time limit with its log
  shown; the other images still run that night; the Actions page shows one
  job per image with its result; the test history and issues are unchanged
  for images that pass; shown by a run with a deliberately hanging fixture.
- **Prior art:** this repository's own PR builds (one OpenShift job per
  image). Prow's periodic jobs and its entrypoint's `timeout` and
  `grace_period`, read 2026-12-06 (`docs/references.md` §19).

**Story P.2i — a reviewed, automated cleanup of the OpenShift test cluster** 👍 *(approved by the owner 2026-12-07; Jira SA-10168; planning: [p2i-cluster-hygiene](planning/p2i-cluster-hygiene.md))*
*As the factory team, I want a tool that lists what our own earlier test runs
left on the dedicated OpenShift test cluster, and what is dead there, with a
reason for each object, and removes exactly that list once a person has read
it, so that images blocked by those leftovers can be tested on OpenShift.*
- **Why:** 12 images cannot be tested on OpenShift: 5 because the cluster
  already has cert-manager's CRDs (SA-10123), 7 Crossplane packages because a
  mutating admission webhook times out (SA-10152). Most likely these are
  leftovers of our own early runs, from before runs labelled what they made
  (#293). The guard rules (ADR-007 rev 6) rightly stop a *test* from touching
  an unmarked object; nothing yet finds and removes such leftovers.
- **Shape:** runs also label what they make `stakater.com/test-owner=hardened-images`.
  `scripts/cluster-hygiene.sh` lists, one line per object with a reason:
  objects labelled as a test's; unmarked CRDs of a group some image's test
  installs (`smoke/crd-groups.txt`) and webhook configurations and RBAC
  named as our tests' charts name them (`scripts/hygiene-ours.txt`), when
  nothing else manages them (OLM, an owner, a live Helm release) and, for a
  CRD, no custom resource of it lives outside a `smoke-*` namespace; and
  webhook configurations whose service does not exist. `--apply` deletes
  exactly the removable ones and fails if any remain. A `workflow_dispatch`
  workflow on the OpenShift runner, dry run by default.
- **Done:** the unit cases pass with a stub kubectl (OLM-managed CRD left
  alone, unmarked leftover CRD found, CRD in use reported for a person, dead
  webhook found, live one not, `--apply` deletes only the list and fails on
  what remains, the runner's RBAC never listed); after merge the owner reads
  a dry run before any apply.
- **Prior art:** kube-janitor's rules with ids and its dry-run mode, Boskos's
  janitor (`docs/references.md` §21).

**Story P.2l — the OpenShift test runs clear their own leftovers, and run in parallel where they cannot collide** 🔨 *(step 1 in progress from 2027-01-01; approved by the owner 2026-12-31: "this is horrible! 15 hrs ... we need to be smarter here as I believe 90% of these can be run in parallel! its just that we need to have some sensible mechanism to define if there is something which can collide with someone else! otherwise go in parallel and finish!" and "i hate this that we have to involve someone to fix this! before next run the first thing should be that it runs and does the cleanup"; Jira: to file; planning: [p2l-openshift-clean-and-parallel](planning/p2l-openshift-clean-and-parallel.md); decision: ADR-007 revision 8)*
*As the factory team, I want every OpenShift test run to start by clearing
what earlier runs of ours left stuck on the test cluster, without a person,
and the daily re-test to run every test that cannot collide with another at
the same time, so that one dead finalizer does not fail 26 images for days,
and the re-test finishes in hours, not 15 of them.*
- **Why:** on 2026-12-31 the daily re-test took about 15 hours (146
  OpenShift jobs, one at a time: `max-parallel: 1`, one concurrency group,
  one cluster lock), and 26 images failed because four CRDs of ours
  (`locks.pkg.crossplane.io`, `providerrevisions.pkg.crossplane.io`,
  `providerconfigs.aws.m.upbound.io`,
  `grafanadashboards.grafana.integreatly.org`) and two `smoke-*` namespaces
  were stuck terminating behind custom resources whose controller had gone
  with its test. The sweep said "a person must clear them" every night
  (janitor run 52893476773). Most tests touch nothing outside their own
  project, yet wait for every other test.
- **Shape:** (1) the sweep, at the start of every OpenShift job and in the
  nightly janitor, removes the finalizers of a custom resource that holds a
  terminating object of ours (a `smoke-*` namespace, or a CRD a run of ours
  labelled or whose group a test declares), once no pod is running that
  could release it, and logs each object it clears and why; never an object
  without our mark. (2) Each image declares in `image.yaml` whether its test
  is `namespaced` (touches nothing outside its project), `scoped` (installs
  CRDs of the groups in `smoke/crd-groups.txt`, and other cluster-scoped
  objects attributable to its run) or `serial` (anything else). Namespaced
  tests run in parallel, each with an identity that cannot write anything
  cluster-scoped; scoped tests take one Lease per CRD group, so tests of
  different groups run in parallel too; serial tests take the whole cluster,
  as every test does today. Other repositories keep the whole-cluster lock
  of P.2h, which a parallel session holds for us.
- **Done:** red-first unit cases with a stub kubectl (a stuck custom
  resource of ours is cleared; a foreign one, or one whose controller still
  runs, is not; named locks exclude overlapping groups and admit others; a
  whole-cluster taker waits for a parallel session and a session waits for
  it; a namespaced test cannot write a cluster-scoped object); check-image
  rule for the declaration; the janitor, run by hand on `main`, clears the
  four CRDs and two namespaces; a manual re-test measured before and after.
- **Prior art:** the Kubernetes e2e suite's `[Serial]` and `[Disruptive]`
  labels, and Ginkgo's parallel processes with `Serial` specs run at the end
  on process 1 (`docs/references.md` §44); Kubernetes' finalizer guidance
  (remove one only when its purpose is understood and done another way).

**Story P.2j — one Red Hat registry key per component, in its own GitHub environment** ✅ *(approved by the owner 2026-12-08; Jira SA-10202; decision: ADR-002 rev 15; planning: [p2j-registry-key-per-component](planning/p2j-registry-key-per-component.md))*
*As the factory team, I want each Red Hat-hosted component's registry key in
its own place, so that the keys of 40 and more components fit, and a publish
job can read only the key of the image it publishes.*
- **Why:** the one shared secret `RH_REGISTRY_KEYS` passes GitHub's 48 KB
  limit for one secret at about 40 components (owner, 2026-12-08).
- **Shape:** environment `rh-<image>` holds secret `RH_REGISTRY_KEY`, limited
  to `main`. The `to Red Hat` job opens that environment. A repository secret
  per image was rejected: reading it by a computed name hands the job every
  repository secret (zizmor `overprovisioned-secrets`). A dispatch-only
  workflow logs in with one image's key and pushes nothing.
- **Done:** the unit cases pass; after merge, the login check succeeds for
  opencost, dex and prometheus with their environment keys, before the owner
  makes the rest; `RH_REGISTRY_KEYS` is deleted once every hosted component
  has its environment (follow-up).
- **Prior art:** GitHub's environment secrets with deployment branch
  policies; zizmor's `overprovisioned-secrets` audit (`docs/references.md`).

**Story P.2g — the Red Hat state of an image is shown in four steps, the last one proven by a pull** 📝 **Killed by DS.5** (owner, 2026-12-28: no image has a Red Hat state any more) *(raised by the owner 2026-12-06: "it is certified and pushed already on RH registry and it's published; maybe we should have two states for RH registry? 1. pushed? 2. published? published can be validated by the pipeline if I add credentials to log in to the registry")*
*As a product team or customer choosing an image, I want the site to say how
far each image has got with Red Hat (submitted, listed, pullable) and when
that was last checked, so that "certified" on the site means a customer can
pull it, and a stalled step (an export approval, a missing key) is visible.*
- **Why:** the site has three Red Hat states today (`scripts/site-data.sh`
  `redhat_status`): not submitted (no component), not listed, listed (Red
  Hat's public catalogue says `published: true`). They miss what lies between:
  on 2026-12-01 the pipeline copied OpenCost v1.121.5-11 to Red Hat and its
  preflight passed, but for five days the site said only "not listed", with
  nothing to say the image was submitted and was waiting on a person (the
  export approval). And "listed" is not "pullable": for setup B (Reloader)
  Red Hat lists the image and refuses the pull (P.2d). The site also reads
  the catalogue once a day, so it lags Red Hat by up to a day (2026-12-06:
  published 08:31, site data from 07:16).
- **The four states, each from a fact the pipeline or the site can check:**
  1. *Not submitted*: no Partner Connect component in `image.yaml`.
  2. *Submitted*: a publish copied this digest to Red Hat (setup A) or
     submitted the GHCR digest (setup B), and preflight passed. Source: the
     publish run records it (a record per digest next to the test history, or
     an attestation), with the date.
  3. *Listed*: Red Hat's public catalogue says the repository is published
     (today's check, no login).
  4. *Pull verified*: a scheduled job logs in to `registry.connect.redhat.com`
     as a customer would, resolves the newest release's tag, and the digest
     equals ours; it pulls the manifest, not the layers. With the date of the
     last check. A failed pull is shown as such, never as listed.
- **Needs a decision first:** state 4 needs a pull credential, a Red Hat
  registry service account (customer side, not a partner key). CLAUDE.md and
  ADR-002 allow two Red Hat secrets today (`RH_PYXIS_TOKEN`,
  `RH_REGISTRY_KEYS`); a third, repository-wide, read-only one
  (`RH_PULL_CREDENTIALS`, say) is an ADR-002 revision, and the owner creates
  the service account and the secret (human step). Which account owns it,
  and whether a pull counts against anything, to settle in the ADR.
- **Shape (to plan):** state 2 written by `publish.yaml`'s Red Hat job;
  states 3 and 4 by a daily job (the re-scan's time, or the site build), so
  the site shows each state with its date; the site's Red Hat pill and the
  pull box from #270 show only at state 4 (or state 3 with "not yet pulled").
  Setup B images stay at "listed, pull refused" until P.2d is solved, which
  this story makes visible rather than fixes.
- **Done:** OpenCost shows *pull verified* with a date; an image with a
  component but no export approval shows *submitted* with its date; Reloader
  (setup B, if still read) shows *listed, pull refused*; the site never says
  certified without state 4; docs/red-hat-distribution.md and ADR-002 say so.
- **Prior art:** ⚠️ to find. Red Hat's own catalogue shows only published or
  not; read how other partners or Red Hat's Hummingbird report it before
  planning (ADR-002 rule 7).

**Story P.2h — one lock on the OpenShift test cluster, for every repository** 👍 *(approved by the owner 2026-12-07; Jira SA-10148; planning: [p2h-openshift-cluster-lock](planning/p2h-openshift-cluster-lock.md))*
*As the factory team, and any other team testing on the dedicated OpenShift
test cluster, I want one lock on the cluster itself that every pipeline takes
before it tests there, so that a job of another repository never runs at the
same time as ours and fails our before/after check, or we theirs.*
- **Why:** a second repository now tests on the same cluster. GitHub
  concurrency groups (`openshift-smoke`, `queue: max`) are per repository,
  so jobs of two repositories can run at once and collide on cluster-scoped
  objects (CRDs, operators), failing each other's before/after check
  (ADR-007 rev 6 rule 1).
- **Shape:** `scripts/cluster-lock.sh run -- <cmd>` takes a Kubernetes Lease
  (`openshift-test-cluster` in `openshift-test-lock`), renews
  it while the command runs, and releases it after; a taker waits, up to a
  limit, while another holds it. Every self-hosted job runs its cluster step
  through it; other repositories call the same script from a pinned commit.
- **Done:** the unit cases (take, wait, take over an expired lease, lose a
  race, renew, release only our own, time out) pass with a stub kubectl; the
  three self-hosted jobs use it; docs say how another repository adopts it.
- **Prior art:** Kubernetes Leases and client-go leader election
  (`docs/references.md` §20).

**Story P.2c — images carry correct labels** 🔨 *(approved 2026-11-26; decision: [ADR-009](adr/ADR-009-image-labels.md))*
*As someone inspecting an image, or a scanner reading it, I want its labels to say
who built it, from which commit, on what base and when, so that I am not told
UBI's build date and Red Hat's commit.*
- **Done:** ADR-009 is merged; every image sets the labels it lists; the build
  passes the build commit, build date and base digest; `check-labels.sh` fails
  an image whose labels are missing, wrong or still inherited from the base;
  the scaffold template has them.

**Story F.1 — an image can ship a functional test** 🔨 *(approved 2026-11-26; planning: [f1-functional-tests](planning/f1-functional-tests.md))*
*As a product team, I want each image to carry a test of what it actually does,
run by the pipeline wherever it has a cluster, so that an image that starts but
does not work is caught before it is published.*
- **Done:** an image may ship `functional/test.sh`; the pipeline runs it after
  the smoke test and fails if it fails; Reloader has one proving that a
  ConfigMap change rolls the workload and an unrelated change does not; it has
  been shown to fail without Reloader.
- **State:** done on the local cluster. Run by hand without Reloader on
  2026-11-26: the control passed and the main assertion failed after its
  timeout, as it should. Not yet run on OpenShift (P.2b level 2).

**Story P.2d — Red Hat lists it, we host it** 🔨 **Ended by DS.5** (owner, 2026-12-28: images are no longer distributed through Red Hat; setup B was never proven) *(approved 2026-11-27; decision: ADR-002 rev 8; explainer: [red-hat-distribution](red-hat-distribution.md))*
*As the factory team, I want an image certified and listed by Red Hat without
pushing it to Red Hat's registry, so that adding an image adds no secret.*
- **Done:** the pipeline asks Red Hat how a component is distributed and, for a
  component Red Hat does not host, submits the GHCR image with only
  `RH_PYXIS_TOKEN`; Reloader v2 is certified and listed at
  `registry.connect.redhat.com/stakater/reloader-operator` this way.
- **Not done after all:** on 2026-11-27 an authenticated pull from Red Hat's
  address was refused ("unauthorized"), while Red Hat-hosted Stakater images
  pull with the same login. Certification and listing work; delivery to a
  customer is not proven. Cause unknown. This story is 🔨, not ✅, until that
  pull works. 2026-12-03: `images/reloader-operator` left this repository for
  the Reloader repository (ADR-006); its GHCR package and Red Hat listing stay,
  so the pull can still be checked against it.

**Story V.1 — published images are re-scanned every day** 🔨 *(built; first scheduled run pending)* *(approved 2026-11-27; planning: [v1-rescan-and-autofix](planning/v1-rescan-and-autofix.md))*
*As the factory team, I want every published image scanned daily and one issue
per image when something fixable appears, so that we know the day a
vulnerability is published, and the SLA clock is visible.*
- **Done:** a daily workflow scans the newest published release of each image
  with the build's own gate and VEX file; a finding opens or updates one issue
  per image; no findings closes it.

**Story V.2 — the fix arrives as a pull request** 🔨 *(approved 2026-11-27; same planning doc)*
*As the factory team, I want the fix for a finding prepared automatically and
built, so that a person only has to review it.*
- **Done:** for a UBI package the base digest is bumped; for a Go module the
  image's dependency patch is regenerated with the fixed version and its
  deviation recorded; the change is pushed as a pull request and built with the
  smoke and functional tests. It is never merged automatically.

**Story S.1 — a public catalogue of the images** 🔨 *(approved 2026-11-28; planning: [s1-catalog-site](planning/s1-catalog-site.md); decision: ADR-002 rev 12)*
*As a product team or a customer, I want a site that lists the hardened images
Stakater's products use, with a detailed page for each, so that I can find the
release to use, see what it was put through, and check it myself.*
- **Done:** a static site on GitHub Pages, generated from this repository, the
  registry, GitHub's attestations and Red Hat's catalogue; it lists every
  image, public or private (ADR-002 rev 24, owner 2026-12-21, Jira SA-10504:
  a private one with its evidence and no pull address; until then exactly the
  images declared public), a public one by GHCR digest; it says "certified" only where Red
  Hat lists the image; it is rebuilt after every publish and every day.
- **Extension (approved by the owner 2026-12-13, Jira SA-10290):** each
  release tag links to what changed in it against the previous release:
  upstream, base digest, deviations and their CVEs, patches, exceptions and
  the commits in between, from the release's labels and this repository's
  history; a rebuild with no change to its inputs says so. Planning: the
  "Extension" section of [s1-catalog-site](planning/s1-catalog-site.md).

**Story S.2 — a product page per artifact, readable by people, search engines and AI assistants** ✅ *(done 2027-01-01 in pull requests #1026 (the access line), #1030 (Stakater's theme, by the owner's request of 2027-01-01), #1032 (the product data), #1033 (the product pages, sitemap, robots.txt, llms.txt), #1034 (the product cards), and after the owner's review of the live site the same day #1045 (a lean index: one status line per product, no table to scroll), #1046 (nothing called certified, no Red Hat status), #1044 (the scans and signatures read private releases with the registry login) and #1054 (fixable findings under an exception counted as excepted); the published site checked 2027-01-01 19:40Z, generated from 6ca0980e: 117 product cards, a page per product with its sitemap and llms.txt, 147 of 148 images with signature, SBOM and scan read (vmselect has no release), no CVE id and no certified claim on the index, no sideways scroll at 390, 768 and 1280 px; owner input still open: a support matrix, end-of-support dates, registry hosting and data residency, which the pages show as not yet available; approved by the owner 2026-12-31: "yes do it, link to stakater contact page; also lets do another iteration of the UI and see if you can borrow some inspirations from the screenshot ... i think we have some good amount of data available per image but we should enhance it to include if something is missing ... Every artifact should eventually have a dedicated product page containing: Available versions and architectures. Supported Kubernetes and OpenShift versions. Current vulnerability status and assessment date. SBOM, signatures and provenance. Upstream source references. Installation instructions. Helm chart availability. Support lifecycle and remediation commitments. Sovereignty information. Migration instructions. These pages are also important for SEO and developer adoption; SEO & AIO are very important so, feature rich information should be available always."; planning: [s2-product-pages](planning/s2-product-pages.md); prior art: `docs/references.md` §45)*
*As a developer or a buyer looking for a hardened build of a project, I want
one page per product, at its own address, that says which versions there are,
where it was tested, how it stands on vulnerabilities, how to verify, install
and migrate to it, and what Stakater commits to, so that I can decide to use
it without reading the repository, and so that a search engine or an AI
assistant can find it and quote it correctly.*
- **Done:** every image is private on the site, which says so once, as an
  invitation to request access (https://www.stakater.com/contact/), not with
  a pill per image; the catalogue is a grid of product cards (an image's
  versions and parts grouped under one product, its category, what is
  available, its foundation, its evidence) with one search field and the tabs
  All, Images and Helm charts; each product has a statically generated page
  at `products/<id>/` with the ten sections the owner listed, every value
  from the repository, the registry, the test history or the scan, and "not
  yet available" where there is none; each page has its own title, meta
  description, canonical URL, Open Graph tags and JSON-LD; the site has
  `sitemap.xml`, `robots.txt`, `llms.txt` and a markdown copy of each product
  page; no page gives an address that pulls an image without credentials
  (ADR-002 rev 24); everything the site showed before (releases, evidence,
  both scanners, exceptions, test history, the daily and charts pages) is
  still shown.

**Story N.1 — the team is told when an image is published** 🔨 *(approved 2026-11-28; planning: [n1-slack-notify](planning/n1-slack-notify.md))*
*As a product team, I want a message in our channel when a new release of an
image is published, so that I know the digest I use has a successor.*
- **Done:** the publish workflow posts the image, release, digest and a link to
  its catalogue page to a Slack channel after signing; a missing webhook or a
  failed post never fails the release.
- **Open:** a person must add the `SLACK_WEBHOOK_URL` secret. Until then the
  step reports "not told". ⚠️ No message has been sent yet.

**Story N.2 — one daily test report in Slack, and a daily results page** 👍 *(approved by the owner 2026-12-07; planning: [n2-daily-report](planning/n2-daily-report.md); Jira SA-10129)*
*As the factory team, I want one message a day saying how the daily re-test of
every published image went, on which platform versions, and which image failed
at which stage, with a page of the last 30 days, so that a failure is seen the
day it happens without opening each issue.*
- **Done:** the re-test workflow ends with one Slack message per run (green, or
  red with one line per failed image and platform, its stage, issue and log,
  and a mention); results that cannot be read are said, never reported green;
  the catalogue site has `daily.html`: the newest day and a 30-day grid of
  images by day and platform, from the test history.
- **Open:** a person adds `SLACK_WEBHOOK_URL` (N.1) and, optionally, the
  variable `SLACK_FAILURE_MENTION`. ⚠️ No daily message has been sent yet.

**Story V.3 — the CVE gate uses two scanners** 🔨 *(approved 2026-11-28; planning: [v3-two-scanners](planning/v3-two-scanners.md); decision: ADR-008 rev 3)*
*As a product team, I want an image refused if either of two scanners finds a
fixable critical or high vulnerability, so that one scanner's blind spot is not
ours.*
- **Done:** `scan-image.sh` runs trivy and grype and fails on either; the four
  published images grype found fixable high findings in are patched.
- **Why this exists:** on 2026-11-28 grype reported fixable high findings in
  `kcp`, `etcd-wrapper`, `etcd-backup-restore` and `opencost` that trivy, the
  gate's only scanner, did not.
- **Open:** the daily re-scan, the automatic fix and the site still use trivy
  alone for our images.

**Story V.4 — a Go binary names the release it was built from** 🔨 *(raised 2026-12-24 while admitting kopia, SA-10613; Jira SA-10720, assigned to be fixed by the owner 2026-12-25; planning: [v4-go-module-version](planning/v4-go-module-version.md))*
*As a product team, I want each Go binary to carry its release as its main
module's version, so that the CVE gate, and a customer's scanner, match
advisories against the project itself: none missed, none already fixed.*
- **Done:** `prefetch.sh` keeps the checkout's git metadata, tagged with the
  checked release tag, at `src.git`; the Go template and kopia copy it, and
  their build fails unless `go version -m` names `${UPSTREAM_VERSION}` (or
  `+dirty`); `make test-gate` shows a fixture at `v0.22.3` fails the gate
  (CVE-2026-45695) and at `v0.23.1` passes.
- **Why:** the factory's Go binaries said `(devel)`, which no scanner can
  match; a build in a checkout without its tag says `v0.0.0-…`, which trivy
  matches against every advisory ever fixed (kopia's CVE-2026-45695 VEX).
- **Open:** the other Go images move one by one (follow-up ticket).

**Story X.1 — Crossplane providers and functions as packages** 🔨 *(asked for by the owner 2026-11-29; planning: [x1-crossplane-packages](planning/x1-crossplane-packages.md); decision: ADR-005)*
*As the SCO team, I want each Crossplane provider and function SCO installs
rebuilt as a package Crossplane accepts, so that what runs in a customer's
cluster is our build and not upstream's.*
- **Done:** `kind: xpkg` images are built by the same pipeline; a real
  Crossplane installs each one under restricted pod security in its smoke test.
- **Asked for:** providers `provider-kubernetes`, `provider-helm`,
  `provider-keycloak`, `provider-vault`; functions `function-kcl`,
  `function-auto-ready`, `function-environment-configs`. Each is admitted on
  its own. Added on the owner's decision of 2026-12-10, because SCO's
  compositions reference them: functions `function-go-templating`,
  `function-patch-and-transform`, `function-extra-resources`, each with a
  functional test.
- **Open:** ⚠️ Red Hat has not said whether it accepts these as operands of a
  certified operator (ADR-005 question 2).


**Story X.2 — a package's smoke test installs its dependencies** 🔨 *(raised 2026-12-21 while admitting provider-aws-s3, SA-10347; approved by the owner 2026-12-23: "approve SA-10594"; Jira SA-10594; planning: [x2-xpkg-dependencies](planning/x2-xpkg-dependencies.md))*
*As the factory team, I want the smoke test of a Crossplane package that
depends on another package to install that dependency too, so that the AWS
provider family's members can be tested and admitted.*
- **Why:** every member of crossplane-contrib/provider-upjet-aws but the
  family's own provider declares `dependsOn: provider-family-aws` (its five
  ProviderConfig CRDs). Our build rewrites that to our own package (ADR-005
  rule 3), but `scripts/xpkg-smoke.sh` pushes only the package under test to
  the in-cluster registry, the factory's packages are private (ADR-002 rev
  23), and the provider pod has no route to the internet. So each member's
  smoke test stops at "Installed" (#606).
- **Suggested shape (the planning doc decides):** as in a customer's air gap
  (ADR-005 rule 4), push each dependency too, our published build pinned by
  digest in `tools.env` (as `functional-helper-function.sh` does for
  functions), and give Crossplane an ImageConfig whose rewriteImage maps
  `ghcr.io/stakater/ubi/` to that registry. Alternative: a stack that builds
  the family provider and the member from one checkout.
- **Order:** provider-family-aws (merged, #610) first, then this story, then
  the six members (SA-10347 s3, SA-10342 ec2, SA-10343 iam, SA-10344 kms,
  SA-10345 organizations, SA-10346 route53).
- **In progress, 2026-12-23:** the spike (step 0) passed on kind; the
  implementation (`scripts/xpkg-deps.sh`, `xpkg-smoke.sh`, the cleanup, the
  pin `PROVIDER_FAMILY_AWS_IMAGE`) is in review. Done when #606 passes its
  smoke and functional tests with the dependency installed.
**Story T.1 — the factory proves each image works** 🔨 *(asked for by the owner 2026-11-29; planning: [t1-proven-images](planning/t1-proven-images.md); decision: ADR-010)*
*As anyone deciding whether to use an image, I want the factory itself to show
the image does its job, so that I do not have to take "it starts" on trust or
find out in my own product.*
- **Done:** every image has a functional test of its main jobs, tests that
  apply to all images, upstream's chart installed with our image where there
  is one, published digests tested again daily, and the result published with
  the image.
- **Steps:** seven, in the planning doc, each copied from a named source. Step 1: no image without a functional
  test, or a waiver that runs out in 30 days.
- **First finding, 2026-11-29:** OpenCost's new functional test failed on its
  first run. With a read-only root filesystem and no volume at `/var/configs`
  OpenCost cannot write its pricing, prices every node at zero, and stays
  healthy. Upstream's image does the same. ⚠️ MTO must mount a writable volume
  there; recorded in `images/opencost/image.yaml`.
- **Why this exists:** seven of 21 images were published with no test of what
  they do. What other vendors do was looked up first (`docs/references.md` §10).

**Story T.2 — proven images, the next level** 🔨 *(asked for and approved by the owner 2026-12-03, starting with SA-9845; planning: [t2-proven-images-next-level](planning/t2-proven-images-next-level.md); how we test today: [testing.md](testing.md))*
*As anyone shipping a factory image in a product, I want each image proven
by tests that would catch a broken image, an upgrade that loses data, and a
product that does not work on it, so that "hardened" also means "works" and
not "repackaged".*
- **Done:** every functional test is shown in CI to fail against an image
  that does nothing; images with state have an upgrade test; every image with
  an upstream chart passes `helm test` with our image; etcd, dex,
  kube-state-metrics and prometheus match Hummingbird's scenarios; a nightly
  SCO install runs on approved images only; results are per case and shown on
  the catalogue site, kept over time with the platform each run used.
- **2026-12-03, owner:** convert every remaining test to bats now; keep every
  publish and daily re-test with its platform and show the history on the site
  (step 6, [t2-step6-test-history](planning/t2-step6-test-history.md),
  ADR-010 rev 3); a tests-only change does not republish.
- **Step 0 is a spike** that chooses the harness: bats-core for per-image
  tests and Go (sigs.k8s.io/e2e-framework) for payload and upgrade tests are
  proposed; Chainsaw is dormant and Chainguard's harness is a work in
  progress (`docs/references.md` §12). The choice revises ADR-010.

**Story K.1 — function-kcl with a KCL engine built here** 🔨 *(decided by the owner 2026-11-29; planning: [k1-second-source-kcl](planning/k1-second-source-kcl.md); decision: ADR-003 rev 6)*
*As the SCO team, I want function-kcl with its KCL engine built from source by
the factory, so that the engine SCO's compositions run on is not a binary
nobody here built or scanned.*
- **Done:** an image can name a second pinned source; function-kcl's engine is
  built from `kcl-lang/kcl` in a Rust stage and replaces upstream's prebuilt
  library; a composition test proves the engine loaded is ours.
- **Why this exists:** the function's Go dependency carries a prebuilt
  `libkcl.so`. The owner chose to build it (option B) because SCO depends on KCL.
- **Open:** ⚠️ the engine's commit is identified, not tagged; the lockfile is
  ours; the CVE gate does not see the Rust crates (see the planning doc).

**Story A.1 — one approved list of images, and SCO's images classified against it** 🔨 *(approved by the owner 2026-12-02: "go with your recommendation", that the list lives here; planning: [a1-approved-list](planning/a1-approved-list.md); decision: ADR-011; Jira SA-9802 and SA-9803 under epic SA-9801)*
*As the team that releases a Stakater product, I want one list that says which
image digests the product may ship, read by every check, so that an image
nobody approved is stopped where it is added and not found by a customer.*
- **Done:** `approved/images.yaml` exists with every image SCO should run that
  can be approved today, pinned by digest; `approved/in-use/sco.yaml` gives
  each of the 50 images in a `scobasic` install a group, a decision and where
  it is tracked; `scripts/approved.sh check` answers for any reference, and
  `lint` runs in `make verify`, each shown to fail on a broken input; the
  report for SCO is in the PR.
- **Why this exists:** each layer of SA-9801 needs the same answer, and
  without one list each would keep its own copy.
- **Next:** SA-9804, the pull-request check in SCO's catalog and compositions,
  calls `approved.sh check`, in report mode first.

**Story A.2 — the approved list follows each publish, through a pull request** 📝 *(asked for by the owner 2026-12-04; to be approved on its pull request; planning: [a2-approved-list-follows-publish](planning/a2-approved-list-follows-publish.md); decision: ADR-011, unchanged)*
*As the factory team, I want each publish to open the pull request that adds
its new digests to `approved/images.yaml`, so that the list keeps up with the
images we publish without anyone copying digests by hand.*
- **Done:** `scripts/approved-add.sh` adds a digest to a factory entry, or a
  new factory entry, keeping the file's comments, refuses any other entry, and
  is idempotent, each shown in `tests/run.sh`; after a publish, one pull
  request on `auto/approved-<run id>` lists each image, tag and digest; a
  person merges it.
- **Human step:** "Allow GitHub Actions to create and approve pull requests"
  (`docs/setup.md` 2a).

**Story A.3 — the approved list moves to one private repository, and lists upstream charts** 📝 *(raised by the owner 2026-12-11; the owner approves it by reviewing the pull request that adds it; planning: [a3-private-approved-artifacts](planning/a3-private-approved-artifacts.md); decision: ADR-011 revision 2, proposed. Nothing is built and nothing has moved)*
*As the owner of Stakater's products, I want the approved list, and the record
of what each product runs, in one private repository that every check reads,
so that a product's composition and gaps are not published, and there is
still exactly one list.*
- **Done:** the private `approved-artifacts` repository holds the list, the
  in-use files, `approved.sh` and its tests, with its own CI green; the
  product's chart repository and the compositions repository check against a
  pinned commit of it; one factory release reached it through a workflow
  there that read GHCR and verified the signature, with no step of this
  repository involved; this repository has no `approved/`, no `approve` job
  and no reader of the list, and `make verify` is green; the docs and
  ADR-012 no longer point at a list here.
- **Why this exists:** the public list names Stakater's own images and
  publishes what each product runs and where it does not comply; the owner
  does not want two lists kept in step (2026-12-11).
- **Also in it:** entries get a `kind` (image, Crossplane package, upstream
  Helm chart pinned by its archive's SHA-256, with its licence), which
  closes two gaps the product's chart-hardening standard found.
- **For the owner to decide** (ADR-011 rev 2, rule 8 and open questions):
  how Stakater's own artifacts are approved (every digest listed; by
  repository and signer, recommended; or by repository alone); which read
  credential consumers use; how often the list is updated from the registry.
- **Human steps:** creating the private repository and its protection, the
  read credential, access, and every merge.
- **Not undone by it:** what was public stays in this repository's history;
  rewriting history is not proposed.

**Story L.1 — Rust as an image's main language, starting with Vector** ✅ *(done 2026-12-06: `vector:v0.63.0-1` published, on the approved list, SCO's entry moved (#265); re-test failure #266 open; PR #179; the Hermeto defect is worked around by the factory's patched Hermeto, ADR-003 decision 12 (#225, pin #236); approved by the owner 2026-12-04, "finish them end to end", issue #122, Jira SA-9832; planning: [l1-rust-images-vector](planning/l1-rust-images-vector.md))*
*As the SCO team, I want Vector built from source by the factory, so that the
collector of SCO's audit logs is hardened, scanned and proven like every
other image.*
- **Done:** a spike shows Vector builds offline from its pinned commit with
  typed prefetch only; `images/vector` is published with a functional test
  of SCO's pipeline shape, an upgrade test of its disk buffer, and a CVE gate
  that sees its crates; ADR-003 revised for Rust as a main language.
- **Licence:** MPL-2.0, signed off by the owner's decision to build it.

**Story L.2 — C++ with pinned submodules, starting with Valkey's search and JSON modules** 🔨 *(approved by the owner 2026-12-07; step 0 started 2026-12-07, its CVE-gate question is the owner's decision (planning doc, question 6); planning: [l2-valkey-modules](planning/l2-valkey-modules.md); raised by the owner 2026-12-06: replace Dragonfly in Reloader Enterprise with Valkey and its modules; Jira SA-10080, why: SA-10078)*
*As the Reloader Enterprise team, I want Valkey's search and JSON modules built
by the factory, so that the gateway's store is open source, certified and
patched like every other image, instead of Dragonfly, which the factory may
not build (BSL 1.1 for v1.29.0, the Dragonfly Source-Available License from
v2.1; `docs/licences-tldr.md`: never build source-available).*
- **Why:** the gateway needs Redis-compatible search (`FT.CREATE`, `FT.INFO`,
  `FT.SEARCH`) over JSON documents. Red Hat's certified Valkey
  (`registry.access.redhat.com/hi/valkey`, 9.2.1) has neither module
  (checked 2026-12-06). With a decoder change in the gateway
  (in the Reloader team's repository), its repository tests pass on Valkey 9.2.0 with
  valkey-search 1.3.0 and valkey-json 1.1.0 (all BSD-3-Clause).
- **What is new for the factory:** C++ dependencies that upstream takes from
  git. valkey-json fetches rapidjson with CMake `FetchContent`; valkey-search
  builds gRPC, Protobuf, GTest and Abseil from git submodules, and gRPC has
  submodules of its own; UBI packages none of them. Offline, each becomes a
  pinned extra source (ADR-003 decision 10, as Vector's CMake and protobuf),
  checked at its commit; CMake is pointed at the local copy
  (`FETCHCONTENT_SOURCE_DIR_*`, submodule paths). ⚠️ To find: whether Hermeto
  can prefetch git submodules, or a list of pinned sources is the way; the
  size and build time of gRPC from source.
- **Shape (to plan):** one image per module, or one image with both, that an
  init container copies into Red Hat's Valkey, as `openbao-plugin-kms-aws` does
  for OpenBao, so the server stays Red Hat's certified build; the modules must
  match its version (⚠️ module API compatibility across 9.x to check). Or, if
  that does not hold, a factory build of Valkey with both modules. Functional
  test: index JSON documents and search them, sorted, with a control.
- **Done:** the module image(s) published, passing on OpenShift, on the
  approved list; the gateway's repository tests pass against Red Hat's Valkey
  with our modules; the Reloader chart's switch is the Reloader team's PR.
- **Reshaped by L.2a (owner, 2026-12-09):** one image, `valkey`, instead of
  the two init-container images.

**Story L.2a — one Valkey image: Red Hat's Valkey with our two modules loaded** 🔨 *(approved by the owner 2026-12-09; reshapes L.2's delivery; decision: ADR-004 rev 4; planning: [l2-valkey-modules](planning/l2-valkey-modules.md), section "One image: valkey"; Jira SA-10080)*
*As the Reloader Enterprise team, I want one Valkey image that already has the
JSON and search modules loaded, so that the gateway's store is one container
and one Red Hat component, not a server plus two init containers.*
- **Why:** two module images mean two Red Hat components, two export
  questionnaires and two registry keys, and a pod of three containers whose
  shape every product must copy. Upstream ships the same thing as one image
  (`valkey/valkey-bundle`). Red Hat's `hi/valkey` passes preflight's base
  checks (`BasedOnUbi`, `HasSupportedRedHatBaseImage`), so it can be the
  runtime base, and the server stays Red Hat's build.
- **Shape:** `images/valkey`: `FROM registry.access.redhat.com/hi/valkey`
  by digest, plus `libjson.so` and `libsearch.so` built from source exactly
  as L.2 built them, loaded by the image's default command. Tagged by the
  server's version (`9.2.1-<release>`), as upstream's bundle is. Public on
  GHCR (owner, 2026-12-09). `valkey-json` and `valkey-search` retired
  (their GHCR tags stay).
- **Trade-offs:** one tag carries three versions (server, JSON, search; the
  modules' versions are in `image.yaml` and checked by the functional test);
  a JSON bump rebuilds search too (about 70 minutes).
- **Done:** `images/valkey` green in CI (build, start-up, labels, preflight
  dry run, both scanners, smoke and functional tests with the mutation);
  ADR-004 revision 4 accepted; the two module images and their stack
  removed from the repository.

**Story L.3 — Java (Maven) as an image's main language, starting with Keycloak** 🔨 *(approved by the owner 2026-12-07; in progress since 2026-12-07, step 0 (the spike) stopped at the lockfile, see the planning doc's spike results; the second attempt (2026-12-13, Red Hat-aligned dependencies) stopped at the alignment: it is not version-only, owner to choose an option; planning: [l3-keycloak](planning/l3-keycloak.md); raised by the owner 2026-12-06: "a Stakater build for Keycloak, like the Red Hat build of Keycloak"; Jira SA-10081)*
*As the SCO team, I want a Keycloak built by the factory, so that SCO on
vanilla Kubernetes has a hardened, scanned and patched Keycloak it can pull
without a Red Hat login.*
- **Why:** SCO runs the Red Hat build of Keycloak (RHBK) on OpenShift; RHBK
  (`rhbk/keycloak-rhel9`) needs a Red Hat login to pull, which SCO on vanilla
  Kubernetes must not need. Keycloak is Apache-2.0; upstream 26.8.2
  (2026-11-05); RHBK tracks 26.x.
- **What is new for the factory:** Java as a main language. Keycloak is a Maven
  build (the Quarkus distribution) plus JavaScript admin and account UIs. The
  pinned Hermeto (0.64.0) has a `maven` fetcher (checked 2026-12-06), never used
  here. ⚠️ To find: Maven plugins resolved at build time; the
  frontend-maven-plugin downloading Node and pnpm (the OpenBao UI pattern,
  ADR-003 rev 10); build time and size. An ADR-003 revision for Java.
- **Scope proposed (owner to confirm):** like cert-manager, OpenShift keeps
  RHBK (Red Hat certified, included with OpenShift) and vanilla Kubernetes uses
  ours; or ours on both. The standard Keycloak distribution with upstream's
  default features; SCO's login theme loads on top as today. Not included
  unless asked: the Keycloak operator, FIPS mode (the factory claims no FIPS).
- **Done:** `images/keycloak` published, passing on kind and OpenShift with a
  functional test (a realm, a client, a login through the OIDC flow, with a
  control), on the approved list; SCO's in-use entry updated.

**Story L.4 — Erlang and Elixir as an image's main language, starting with RabbitMQ** 🔨 *(approved by the owner 2026-12-20: "add story so, we can start on it"; in progress 2026-12-25, step 0 done; raised by an agent's stop on RabbitMQ, SA-10462: the factory had no way to build Erlang; Jira SA-10501; planning: [l4-erlang-elixir](planning/l4-erlang-elixir.md), rewritten 2026-12-25 with upstream's build read at the source)*
*As the owner of a catalogue that must include RabbitMQ, I want Erlang/OTP, Elixir and an Erlang project's dependencies built from pinned sources with the network off, so that RabbitMQ and later Erlang software can be admitted like any other image.*
- **Why:** checked 2026-12-20: Hermeto 0.66.0 has no fetcher for Erlang or Elixir dependencies (its README lists gomod, maven, npm, pnpm, yarn, pip, uv, bundler, cargo, rpm, generic), and UBI 9's repositories carry no `erlang` package (`dnf list --available 'erlang*'` in `ubi9/ubi`: none).
- **Shape (planning doc, 2026-12-25; step 0 confirms):** Erlang/OTP (OTP-29.2.1, 2026-12-21) built from its tag on UBI 9 with OpenSSL, ncurses and zlib from locked UBI packages, as a factory image `images/erlang` (RabbitMQ's toolchain and runtime base, by digest; the owner's `admission.catalogue` needed). Elixir (v1.20.5; RabbitMQ 4.4.2 needs `>= 1.17.0 and < 1.21.0`) as an extra source built in a stage and compiled into the CLI escripts. RabbitMQ's dependencies: ✅ the signed source archive `rabbitmq-server-4.4.2.tar.xz` (good signature by `0A9AF2115F4687BD29803A206B73A36E6026DFCA`, checked 2026-12-25) bundles all 30 third-party dependencies with erlang.mk's `lock.mk` (Hex versions and sha256, git commits), and upstream's own RPM spec, Debian packaging and Fedora build from it offline. So: that archive as the main source (an ADR-003 decision 20), every byte checked before the build against the pinned commit's tree and each dependency's origin (hex.pm at `lock.mk`'s checksum, or its git commit). No Hex fetcher: Hermeto has none (0.66.0 and `main`, 2026-12-25), and RabbitMQ has no `mix.lock` or `rebar.lock` one could read. The CVE gate sees OTP, its vendored C (`vendor.info`), Elixir and the Hex packages through the compiled-in sources list. RabbitMQ is MPL-2.0: signed off by the owner on SA-10462 (2026-12-20). ⚠️ Red Hat ships `hi/rabbitmq` 4.4.2, which both operators' tests already run: admission (a) is the owner's question (SA-10462).
- **Done:** an ADR-003 revision for the language; RabbitMQ's image passes its pull request's pipeline offline, with a functional test (publish and consume a message, with a control) that fails against the stand-in; `/add-image` names the precedent.

**Story L.5 — Java (Gradle) as an image's main language, starting with Kafka UI, then OpenSearch** 👍 *(approved by the owner 2026-12-26: "yes, approve the Gradle story and build it fast"; drafted 2026-12-26 because Kafka UI (SA-10930) and OpenSearch (SA-10928) build with Gradle and the factory had Java only through Maven (L.3); Jira SA-10931; planning: [l5-gradle](planning/l5-gradle.md); decision: ADR-003 revision 20, decision 21)*
*As the owner of a catalogue that must include Kafka UI and OpenSearch, I want a Gradle build's dependencies recorded once, with their checksums, and the build then run with the network off, so that Gradle projects can be admitted like any other image.*
- **Why:** Hermeto has no Gradle fetcher (0.64.0; hermetoproject/hermeto#1561, open, read 2026-12-26), and neither upstream commits a `gradle.lockfile` or `gradle/verification-metadata.xml` (Kafka UI v1.5.1, OpenSearch 3.10.1, checked 2026-12-26). Building either now would invent a mechanism (ADR-002 rule 7).
- **Shape (ADR-003 decision 21):** L.3's recording, for Gradle. `scripts/gradle-lockfile.sh`, run by the manual workflow `gradle-lockfile.yaml`, runs each Gradle build of the image once with the network, only against the repositories `image.yaml` lists (`scripts/gradle-init.gradle` replaces every other), and lists every file Gradle downloaded with its URL and sha256, in the lockfile format Hermeto's `x-maven` reads, plus Gradle's own `verification-metadata.xml`; one OCI image pinned by digest. The image's build runs `gradle --offline` against Hermeto's prefetched repository, and Gradle checks every file against its verification metadata. Gradle itself comes from its signed distribution (decision 16), never `./gradlew`; the JDK from a pinned toolchain image, never a download; several Gradle builds of one image (OpenSearch's bundled plugins, from extra sources) are recorded together.
- **First users:** Kafka UI (v1.5.1, Gradle 9.2.0, a pnpm frontend through the Gradle node plugin and openapi-generator-cli), then OpenSearch (3.10.1, Gradle 9.7.1, its own JDK provisioning, plugins from separate Gradle repositories). Neither is admitted by this story.
- **Done:** ADR-003 revision 20 accepted; `scripts/gradle-lockfile.sh`, `gradle-lockfile.yaml`, the prefetch and check-image rule 43 merged with their tests red first; the workflow's first recording for Kafka UI (by a person, after merge) and Kafka UI's own pull request passing its pipeline offline (SA-10930).

**Story DS.1 — one address for customers: registry.stakater.io, with credentials Stakater issues** 📝 *(the name is `registry.stakater.io`, not `.com`: the owner, 2026-12-28, "it will be eventually registry.stakater.io once the harbor is available! until then it will be private and available on ghcr only"; raised by the owner 2026-12-20: "can we setup registry.stakater.com and it points to ghcr and so, later we can switch to harbor without end customers having to change?"; after DS.2–DS.4, by the owner's order of 2026-12-20 ("in start we serve them through stakater/registry but we need to bring in registry.stakater.com later"): customers then change address and credentials once more; Jira SA-10502; planning: [ds-private-distribution](planning/ds-private-distribution.md))*
*As a customer, I want to pull Stakater's images from one address with credentials Stakater gives me, so that nothing changes for me when Stakater changes where the images are stored.*

**Story DS.2 — the factory's images in the distribution channel** 📝 *(raised by the owner 2026-12-20; the first step, by the owner's order of 2026-12-20; Jira SA-10503; planning: [ds-private-distribution](planning/ds-private-distribution.md))*
*As a customer, I want the factory's hardened images in the same channel as the rest of Stakater's software, so that one access grant gives me everything I am entitled to.*

**Story DS.3 — the factory's images become private** 📝 *(decided by the owner 2026-12-19, "I decided to make them private"; after DS.2; Jira SA-10504; planning: [ds-private-distribution](planning/ds-private-distribution.md))*
*As the owner of a catalogue sold as a product, I want the images pullable only by customers, so that access is what customers buy.* (Until 2026-12-28 this said "by customers and by Red Hat"; DS.5 ends Red Hat's part, so no Red Hat read credential is a precondition any more.)

**Story DS.4 — Red Hat lists the images from our own registry** 📝 **Killed by DS.5** (owner, 2026-12-28: no image is listed, hosted or certified by Red Hat any more) *(raised by the owner 2026-12-20: "change the way we publish on RH from redhat registry to self hosted registry"; after DS.3, from the distribution channel until DS.1; Jira SA-10505; planning: [ds-private-distribution](planning/ds-private-distribution.md))*
*As the owner, I want Red Hat to list the certified images from Stakater's registry instead of hosting copies, so that one copy, under our control, serves customers and Red Hat alike.*

**Story DS.5 — the factory's images are no longer distributed or certified through Red Hat** 🔨 *(in progress since 2026-12-28; decided and approved by the owner 2026-12-28: "we stop publishing to redhat registry going onwards; as the decision has been made that we will keep them on our registry and then just publish the product there and we won't use redhat registry to distribute; so, we are now removing the components from Red Hat registry"; clarified the same day: no Red Hat certification of the images at all, and the customer registry "will be eventually registry.stakater.io once the harbor is available! until then it will be private and available on ghcr only"; Jira SA-10993; planning: [ds5-no-redhat-distribution](planning/ds5-no-redhat-distribution.md); decision: ADR-002 revision 27; kills DS.4 and ends P.2d and P.2g)*
*As the owner of Stakater Hardened Artifacts, I want the factory's images to stay on Stakater's own registry, proven by the factory's own evidence, and only the Stakater product published at Red Hat, so that one copy under our control serves every customer and the factory carries no Partner Connect component, key or submission per image.*
- **Why:** 59 of 138 images have a Partner Connect component, and every publish of them copies or submits to Red Hat: one more registry, one more signature, one shared API key that can read every component's registry login (ADR-002 rev 21), an export questionnaire per batch, and setup B's pull through Red Hat's address never proven (P.2d). Customers off OpenShift never used Red Hat's address (ADR-002 rev 12), and from revision 23 every customer gets the images from Stakater with credentials anyway.
- **Shape:** ADR-002 revision 27. The publish pipeline ends at GHCR: push by digest, sign, attest, tag, the OpenShift run (level 2, for every published image) and its signed result. Removed: the `to Red Hat` job, the copy to Red Hat's registry, the preflight submission, the component lookup, the manual Red Hat workflows and their scripts, check-image rule 13 and the `redhat:` block of every `image.yaml`, and the site's Red Hat status. Kept: UBI bases (ADR-004), Red Hat's labels and `/licenses` (ADR-009), and preflight as a **local dry run only**, a quality check that is never submitted and never called certification. The "From Red Hat" page (images we *use from* Red Hat) is a different thing and stays.
- **Done:** ADR-002 revision 27 accepted; a publish of any image makes no call to Red Hat and needs no Red Hat secret (`tests/run.sh` checks the workflows, red first); `check-image.sh` refuses a `redhat:` block; no `image.yaml` carries one; the site shows no Red Hat status; `CLAUDE.md`, `README.md`, `docs/vision.md` and `docs/red-hat-distribution.md` say images are not distributed or certified through Red Hat; the owner has removed the components in Partner Connect (a person).

**Story DS.6 — one product prefix on GHCR: `hardened/images/<name>` and `hardened/charts/<name>`** 👍 *(approved by the owner 2026-12-29: "i don't like to be under ubi", proposing `ghcr.io/stakater/hardened/images/` and `ghcr.io/stakater/hardened/charts/`, then "yes write the story and ADR, approved ... we need to document the reasoning as well ... add that we have images and charts; becoz to handle scenarios like e.g. redis which is image and chart as well"; decision: [ADR-013](adr/ADR-013-artifact-addresses.md); prior art: `docs/references.md` §41; Jira SA-11076; planning: [ds6-artifact-addresses](planning/ds6-artifact-addresses.md), and for the charts [ds6-chart-publishing](planning/ds6-chart-publishing.md) (owner, 2027-01-01: "build DS.6 chart publishing now"); the chart pipeline built 2027-01-01 (`publish-charts.yaml`), no chart publishable yet: each is made publishable by a person in its ledger)*
*As a customer, a product team or an auditor, I want every artifact of Stakater Hardened Artifacts at one address that names the product, with an image and the chart that deploys it side by side under the same name, so that I can find both without knowing how either was built, and nothing I already pin breaks.*

Acceptance:
- A new release of any image publishes to `ghcr.io/stakater/hardened/images/<name>`, a Crossplane package included, signed and attested there, and tagged last (ADR-002 rule 3); its release number continues from its newest release under `ghcr.io/stakater/ubi/<name>` (ADR-013 decision 6).
- The first chart publishes to `ghcr.io/stakater/hardened/charts/<name>`; nothing is ever published under `hardened-charts/`.
- `ghcr.io/stakater/ubi/` receives no new release, and keeps every release it has, with its signature and attestations: nothing is deleted, moved or re-tagged.
- Every script that reads releases (`list-tags.sh`, `next-release.sh`, `published-release.sh`, the re-test, the re-scan, the parity sweep, `site-data.sh`) reads both addresses until no consumer is on an old one; the approved list names the address of each digest.
- A Crossplane package built after the change names the new address in its `dependsOn`.
- ADR-002 ("Where an image lives") and ADR-012 (the chart address) are revised to point to ADR-013, after PR #924 (ADR-002 revision 27) merges; `CLAUDE.md`, the README, the site and the docs name the new address.
- Red first: a failing case in `tests/run.sh` for each script above before it changes.

Steps (the plan details them):
1. ⚠️ ADR-013's check: a workflow of this repository creates one package under `hardened/images/` and one under `hardened/charts/`; the answer recorded. If GHCR refuses, stop and revise ADR-013 (fallback `hardened-images/`, `hardened-charts/`).
2. The readers of releases read both addresses (no change to where anything is published yet).
3. The cutover: publish to the new address; the approved list's new entries there; xpkg `dependsOn`.
4. ADR-002 and ADR-012 revisions, docs, site, `CLAUDE.md`, README.
5. Product image-swap pull requests move to the new address at their next bump (no pull request just for the address).

**Story R.1 — release notes for every image release** 👍 *(approved by the owner 2026-12-21, with R.2: "add details in the release notes ... so, our release notes are spot on!"; raised 2026-12-03: the owner asked whether there is a readable log of what each release adds)*
*As an MTO or SCO engineer, or a customer, deciding whether to take
`dex:v2.46.1-7` over `-6`, I want a short note that says why the release was
made and what changed in it, so that I do not have to diff SBOMs and git logs.*
- **Today:** the image's labels and provenance name the commit of this
  repository that built it; `git log images/<name>/` says why; the catalogue
  site lists releases with digests and provenance but not what changed; there
  are no GitHub Releases. The information exists but nobody can read it.
- **Copied from:** Red Hat's errata (RHSA, RHBA, RHEA) for container images:
  each release has a note of its kind (security, bug fix, enhancement), the
  CVEs it fixes and the packages it updates, shown per tag in the catalog.
- **Improved:** generated from evidence at publish, not written by hand: the
  trigger (upstream bump, base bump, CVE patch, factory change); the CVEs
  fixed (the previous release's scan against this one's); packages and Go
  modules changed (SBOM against SBOM); commits touching `images/<name>/`
  since the previous release's `vcs-ref`.
- **Done:** every publish writes the note, attaches it to the image as a
  signed attestation, opens a GitHub Release for the tag, and the catalogue
  site shows it per release.

**Story R.2 — readable versions, and what breaks, for upstreams that ship from main** 🔨 *(in progress from 2026-12-21: step 1, the snapshot name `v<base>_git<YYYYMMDD>[_<n>].<hash>` and its checks (ADR-002 rev 25); the four images move in a follow-up; approved by the owner 2026-12-21: "we should do the way others have done it and not re-invent anything new; as this is common! but we need to get away from this 0.0.0 etc. which gives nothing! if they say release from main and keep going forward then we can follow that approach"; raised from ratelimit, SA-10463; Jira SA-10570; planning: [r2-readable-versions-and-changes](planning/r2-readable-versions-and-changes.md), with R.1)*
*As a customer choosing between two builds of an upstream that does not tag releases, I want a version that says what it is built from and when, and a note that says whether anything I depend on breaks, so that I can upgrade without reading upstream's git log.*
- **Why:** four images build an upstream that does not release: ratelimit (upstream's README: "For every main commit, an image is pushed to Dockerhub. There is currently no versioning (post v1.4.0) and tags are based on commit sha", read 2026-12-21), patch-operator, rbac-permissions-operator and nfs-server-provisioner. Their tags are Go pseudo-versions such as `v0.0.0-20261215000003-1a27121a9a93-1` (ADR-002 rev 16, 20), which say nothing a buyer can use. More will come.
- **Not chosen: inventing semver.** A machine-picked major/minor/patch is a compatibility promise the factory cannot prove for a service (what breaks is its protocol, CRDs, flags, environment, config and metrics, not its Go API), and a made-up 1.5.0 collides with upstream's own if it ever tags one. Versions stay derived, never chosen (ADR-002 rev 16).
- **Copy, don't invent: a snapshot version, as distributions name them.** The form is `<last upstream release>` + `git<commit date>` + `<short commit>`, so it reads as "after 1.4.0, from main on 2026-12-15" and sorts after that release and by date. OCI tags cannot hold `+` (the distribution spec's tag pattern `[a-zA-Z0-9_][a-zA-Z0-9._-]{0,127}`, read 2026-12-21), so the separator must change. ⚠️ Step 0 confirms the convention from the distributions' own packaging guidelines before choosing (Debian's `+git` / `~git` snapshot form and Fedora's snapshot versioning guidelines; the Debian Policy Manual does not cover snapshots, and the Debian wiki pages returned 404 on 2026-12-21), and checks that `latest-release.sh` and `next-release.sh` sort it. An upstream with no release at all keeps a dated form with no release number. ADR-002 revision for the naming rule.
- **What breaks, decided by checks, narrated after:** on every bump of such an image (and later of every image), compare what customers depend on between the old and the new pinned source, with existing tools: CRDs (served versions removed, fields removed or retyped, validation tightened: kubernetes-sigs' CRD compatibility checker ⚠️ to confirm its name and maturity), gRPC/protobuf (`buf breaking`), REST (OpenAPI diff), Go library APIs (`gorelease`), plus the image's own interface: entrypoint, flags, environment variables, ports, metrics names. Each finding is breaking, feature or fix; a model may phrase the note, never decide it (deterministic first, LLM advisory second).
- **What it produces, per release** (owner, 2026-12-21: "automated detection of 'breaking' and then add details in the release notes and if required we can add little ai action as well which looks through those breaking changes and provides human readable or machine readable breaking details"):
  - a **machine-readable** list of changes (`changes.json`: each finding's kind, breaking / feature / fix, the check that found it, the file and the old and new value), signed and attached to the image with the other attestations, and read by the site;
  - the **human release note** of story R.1, built from it;
  - an **optional AI step**: given the deterministic findings and the diff they point at, a model writes a plain-language explanation and a migration hint per breaking change, in the note and as structured fields. It runs behind the same OpenAI-compatible provider interface as the advisory reviewer (`scripts/advisory-review.sh`), adds no finding the checks did not make, and never changes a finding's kind; its text is marked as model-written. Without a key it is skipped, and the note still has every finding.
- **Where it shows:** the release notes of story R.1 and the catalogue site, per release; the bump pull request (SA-10472, which moves such pins forward) waits for a person when anything is breaking.
- **Done:** step 0's convention chosen and recorded (ADR-002 revision); ratelimit and the other three rebuilt under it, old tags kept (rule 3); the compatibility checks run on a bump, red first on a CRD field removal and a proto field removal; their findings on the site.

**Story R.3 — the release tag convention is recorded, and every common updater follows it** ✅ *(done 2026-12-31 in four pull requests: the story and plan #1000, ADR-014 #1001, the guide and preset #1002, our own `renovate.json` and its test, this one; approved by the owner 2026-12-31: "we need to document this ADR as well with reasoning; with limitations; and how we overcome them and why we choose to go this way; which references we looked at to follow; and why we had no other option; and then provide battle tested settings for renovate, dependabot, flux, argocd image updater, etc."; decision: ADR-014, to write; prior art: `docs/references.md`, to add; planning: [r3-release-tags](planning/r3-release-tags.md))*
*As a product team or a customer who pins a factory image, I want to know why its tag is `<upstream-version>-<release>` and to have an update setting for my tool that has been run against our registry, so that my updater proposes our newest build, `v0.84.0-16` after `-15`, and never a wrong one.*
- **Why:** ADR-002 rule 3 sets the form (`v1.121.5-3`, "the RPM and Red Hat convention") in one sentence, with no alternatives weighed and nothing on what it costs a consumer. It does cost one: checked on 2026-12-31 with the Renovate pinned in `tools.env`, Renovate's default docker versioning offers `ghcr.io/stakater/ubi/valkey` `9.2.1-2` the update `9.2.2-2` (not the newest, `9.2.2-4`) and offers `prometheus` `v3.16.0-8` nothing at all (sixteen releases exist): it reads `-<release>` as a variant, like `-alpine`. Our own `renovate.json` has the same fault for the factory images it pins in `tools.env`.
- **Done:** ADR-014 records the decision, the alternatives and why each fails, the limitations, how each is overcome, and the prior art read at the source (`docs/references.md`, a new section); `docs/consuming-releases.md` gives settings for Renovate (a preset in this repository, `renovate-presets/hardened-artifacts.json`), Dependabot, Flux, Argo CD Image Updater and Kustomize, each with the command run, its date and the tag it selected, or ⚠️ where it was not run; our own `renovate.json` versions the factory's images the same way, with a case in `tests/run.sh` that fails without it, and a Renovate dry run proposing the newest release of a pinned factory image.

**Story Y.1 — Python applications built from source, with Hermeto's pip prefetch and hashes, and a Python template** 🔨 *(raised 2026-12-04 with issue #118: the owner decided to build the plugin's Go image now and this one as a story of its own; re-scoped 2026-12-21 when provider-ansible stopped on the same gap; approved by the owner 2026-12-25: "approve all four"; Jira SA-10623; unblocks SA-10332 and SA-10337; base: the factory's Python, SA-10607; planning: [y1-python-apps](planning/y1-python-apps.md); step 0 stopped 2026-12-25 on cramjam's sdist; owner's decision 2026-12-25: cramjam from its release archive, SA-10825; steps 1 to 5, the pipeline, in progress 2026-12-25; step 6, plugin-barman-cloud-sidecar, in progress 2026-12-25; step 7, provider-ansible, in progress 2026-12-25 after the owner's sign-off of kubernetes.core and certifi, SA-10337)*
*As SCO, which runs Barman Cloud in every PostgreSQL pod and Ansible through
a Crossplane provider, I want the factory to build Python applications from
source like every other image, so that no Python package in them is
someone else's binary or pulled unpinned from PyPI.*
- **Today:** the factory has no Python build. `images/plugin-barman-cloud`
  is the plugin's Go image; the sidecar the plugin injects into every
  PostgreSQL pod (the same Go binary plus Barman Cloud in a virtual
  environment) is upstream's, a test fixture (`BARMAN_CLOUD_SIDECAR_IMAGE`
  in `test-pins.env`). provider-ansible's upstream runs `pip wheel ansible
  ansible-runner distlib` with no versions and no hashes. `/add-image` stops
  for Python. Hermeto's `pip` fetcher is named in ADR-003 and unused, and it
  does not require hashes by itself (`main.py` at 0.64.0, read 2026-12-25).
- **Needed:** a hashed lock in `images/<name>/pip/` (runtime and build
  requirements, `--require-hashes`), upstream's own where it commits one,
  otherwise written by `scripts/pip-lock.sh` (`pip-compile
  --generate-hashes`, `pybuild-deps`; networked, never in a build, by a
  manual workflow like U.2's) and recorded as a `kind: lockfile` deviation;
  sdists only, every wheel built here offline (no `binary` prefetch, rule
  40); a fixture that builds offline from one sdist and fails on a wrong
  hash; both scanners shown to see a venv's packages; every package's
  licence checked from its own source; `scripts/templates/python/`;
  ADR-003 revision 17.
- **Done:** `images/plugin-barman-cloud-sidecar` builds hermetically,
  passes both scanners and preflight, and replaces upstream's sidecar in the
  plugin's functional test, with the fixture pin removed; provider-ansible
  admitted the same way, or its stop recorded with the owner's decision.

**Story D.1 — PostgreSQL for CloudNativePG: Red Hat's hardened image, proven feature by feature** 👍 *(raised by the owner 2026-12-13, Jira SA-10296: "does our CloudNativePG operator work with Red Hat's PostgreSQL images, across several major versions, for all of the operator's features, or must the factory build its own operand?"; approved by the owner 2026-12-14; planning and spike findings: [d1-cnpg-redhat-postgres](planning/d1-cnpg-redhat-postgres.md))*
*As SCO, which runs every tenant database under our CloudNativePG, I want its
PostgreSQL pods to run an image that pulls without a Red Hat login, is on
Red Hat's base and is proven by our tests for every feature we use, so that
no PostgreSQL comes from a public registry by tag.*
- **Today:** SCO's composition runs the CNPG community image
  (`ghcr.io/cloudnative-pg/postgresql:<major>`, default 16), by tag. Red Hat
  ships PostgreSQL without a login only as `hi/postgresql`, majors 17 and 18;
  its `rhel9`/`rhel10` images (13, 15, 16, 18) need a `registry.redhat.io`
  login, which SCO on vanilla Kubernetes cannot assume.
- **Spike (done, 2026-12-13):** `stacks/cnpg-redhat-postgres` runs our
  CloudNativePG, plugin-barman-cloud and SeaweedFS with `hi/postgresql` 17 and
  18, sixteen bats cases per major. In CI (amd64), 15 of 15 applicable features
  pass on both majors (bootstrap, TLS, `-rw`/`-ro`, replication, declarative
  role and `Database`, `pg_stat_statements`, minor update, switchover,
  failover, scaling, backup, point-in-time recovery). The in-place major
  upgrade 17 -> 18 fails: CNPG's upgrade job copies the old installation
  with `pg_config`, which the image does not ship, and copies its whole
  bindir, `/usr/bin`, which holds files UID 26 cannot read (SA-10304).
- **Decided (owner, 2026-12-14):** CNPG runs `hi/postgresql` 17 and 18,
  pinned by digest; no factory PostgreSQL now. Majors move by logical import
  (`bootstrap.initdb.import`), which the stack tests (17 into 18); SCO leaves
  the community 16 the same way. In-place major upgrades are a recorded known
  gap (SA-10306): the stack asserts the failure and goes red when Red Hat's
  image stops causing it. Exactly majors 17 and 18 (SA-10307): Renovate does
  not move a pin to a new major; 19 needs its own decision.
- **Done:** the stack passes in CI for every major Red Hat ships without a
  login; `approved/images.yaml`'s `postgresql` entry names it as SCO's operand
  for those majors; `approved/in-use/sco.yaml` records the decision for the
  operand, with the move off 16 as SCO's own change.

**Story D.2 — a factory-built PostgreSQL operand for CloudNativePG** 👍 *(raised by the owner 2026-12-15, Jira SA-10360: "Red Hat's hi/postgresql moves on Red Hat's agenda; SCO sells databases, so the operand is part of the product"; approved by the owner 2026-12-15, with Bison and Flex from their signed release tarballs (ADR-003 decision 16) and the PostgreSQL License signed off (SA-10362); planning and spike findings: [d2-factory-postgres-operand](planning/d2-factory-postgres-operand.md))*
*As SCO, which sells PostgreSQL databases on our CloudNativePG, I want an
operand image the factory builds from PostgreSQL's source on UBI, with
`pg_config`, PostgreSQL in a directory of its own, pgvector and pgaudit, so
that clusters upgrade a major in place and tenants get the extensions we
sell, on our schedule rather than Red Hat's.*
- **Today:** D.1's `hi/postgresql` 17 and 18 pass every feature but the
  in-place major upgrade (no `pg_config`, binaries in `/usr/bin`; SA-10306),
  and have no pgvector or pgaudit.
- **Unblocked (owner, 2026-12-15):** PostgreSQL needs GNU Bison and Flex,
  which UBI does not carry and which do not build from git; they come from
  their signed release tarballs through Hermeto's `generic` fetcher, checked
  with `gpgv` in a tools stage that ships nothing (ADR-003 revision 13,
  decision 16; check-image rule 29). Everything else is UBI's (libedit in
  readline's place).
- **Done:** `images/postgresql-17` and `images/postgresql-18` build offline,
  pass the CVE gate and their functional tests (pgvector, pgaudit,
  `pg_stat_statements`); `stacks/cnpg-factory-postgres` passes every D.1 case
  plus pgvector, pgaudit and the in-place upgrade 17 → 18 in CI.
- **Extended (owner, 2026-12-15): PostgreSQL 16**, SCO's default major, as
  `images/postgresql-16`. A cluster on the community's 16 (Debian) first
  moves to our 16, then upgrades in place between our images. **Done:** it
  passes the same gates, and the stack passes every case on 16 plus the
  in-place upgrades 16 → 18 and 16 → 17.
- **And the swap itself (owner, 2026-12-15: "write tests to validate it"):**
  `stacks/cnpg-community-swap` moves a cluster from the community's 16 and 18,
  each on its oldest and newest Debian, to ours (and 16 on to 18), and a server
  from Docker's official 18, which MTO runs a copy of; and proves
  `preflight.sql`, the read-only check SCO runs on a real cluster first.

**Story J.1 — a JavaScript-only image: NetBird's dashboard** 👍 *(approved 2026-12-04 by the owner, who asked for the build; planning: [j1-netbird-dashboard](planning/j1-netbird-dashboard.md); decision: ADR-004 rev 3; tracking: issue #123)*
*As SCO, which deploys NetBird, I want NetBird's web dashboard rebuilt from
source here and served by Red Hat's nginx, so that the last NetBird image SCO
pulls from upstream (`docker.io/netbirdio/dashboard`) is gated and patched like
the servers.*
- **New here:** the first image with no Go at all. The program is a Next.js
  app built to static files with npm (Hermeto's `npm` fetcher, ADR-003
  decisions 2 and 8), served by an nginx the factory cannot build (C), so the
  runtime base is Red Hat's `ubi9/nginx-126` instead of `ubi-minimal`
  (ADR-004 rev 3).
- **Done:** `images/netbird-dashboard` builds with the network off in CI,
  passes both scanners and the preflight dry run, runs as an arbitrary UID
  with a read-only root filesystem (one writable volume at `/tmp`), and its
  functional test shows it serves the dashboard with the configuration given
  in its environment, and not another.
- **Not done here:** SCO's chart switching to it (SCO's repository), and
  running NetBird headless, without the dashboard (SCO's later plan).

**Story P.3 — MTO installs OpenCost from a mirror** 📝
*As a customer with an air-gapped cluster, I want MTO to deploy OpenCost from my
mirror, so that showback works without internet access.*
- **Done:** MTO's CSV lists the OpenCost digest in `relatedImages`;
  `oc-mirror` mirrors it; MTO deploys OpenCost on a disconnected cluster;
  signature verification on that cluster is either demonstrated or documented
  as a limitation (ADR-008 open question 2).

**Story C.1 — the upstream Helm charts a product deploys are hardened, pinned and air-gap ready** 👍 *(raised by the owner 2026-12-10 and approved the same day: "start with cert-manager and CloudNativePG; first document thoroughly"; **re-scoped by the owner on 2026-12-11**; decision: [ADR-012](adr/ADR-012-hardened-helm-charts.md), revision 2; planning: [c1-hardened-charts](planning/c1-hardened-charts.md); prior art: `docs/references.md` §25; Jira: epic SA-9801, SA-9804, SA-10146, SA-10161, SA-10231)*
*As a product team shipping to air-gapped OpenShift and vanilla Kubernetes, I want each wrapper chart we already ship around an upstream chart to have approved image digests as its defaults, an explicit list of every image it can start, and checks and install tests in our CI, so that nothing in a deployment is pulled by tag or from the internet, and an install fails in our CI, not on a customer's cluster.*
- **Re-scope, 2026-12-11:** the first shape (the factory builds and publishes a wrapper chart per upstream chart: `charts/<name>/`, `kind: chart`, `ghcr.io/stakater/hardened-charts/`, `approved/charts.yaml`) is withdrawn. SCO's charts already hold 23 wrapper charts over upstream charts, each with the upstream chart as a dependency by version and the product's defaults as values, none with image digests; a factory wrapper under those would be a wrapper of a wrapper, with every pin made twice. The hardening goes **into the product's wrappers, one pull request per chart**, and the factory publishes no charts. A factory-published chart stays possible only for an upstream chart no product wraps, or if hardened charts are ever offered outside a product: a later, separate decision.
- **The factory supplies:** the images by approved digest, including ones a chart reveals that were never built; the approved list and `scripts/approved.sh check`; and the method as things the product's CI can call or copy: the upstream chart pinned by version and digest; every image an approved digest as the wrapper's **default** (oc-mirror reads defaults only); an explicit digest-only image list per chart, including images no render shows (hook, argument, started by an operator), as the `helm.sh/images` annotation; a ledger of every override with its reason; a fail-closed policy check on the rendered chart (Kyverno CLI: restricted pod security, read-only root, no tag-only image, no fixed UID); install and upgrade tests with no route to the internet on kind and OpenShift.
- **State, 2026-12-11:** in the factory, Red Hat's PgBouncer is pinned (`PGBOUNCER_IMAGE`), on the approved list, and run by `images/cloudnative-pg`'s functional test (a Pooler: a query through it, a wrong password refused, PgBouncer's own pool count); `cert-manager-acmesolver` is being built. In the product, the cert-manager and CloudNativePG pull requests are being prepared. Not written: a check of a rendered chart's images against its list, and the policy check (the plan says what exists and what would need writing).
- **Decided for the first two charts:** cert-manager's `startupapicheck` is off in the defaults (owner, 2026-12-11) and its ACME solver is built; CloudNativePG's PostgreSQL and PgBouncer are Red Hat's hardened images, set through the chart's `config.data.POSTGRES_IMAGE_NAME` and `config.data.PGBOUNCER_IMAGE_NAME`.
- **Found while documenting** (details in the plan):
  - cert-manager's chart names five images and the factory built three. The ACME solver's reference is always handed to the controller and cannot be turned off; the start-up check is a hook that can.
  - CloudNativePG's chart has no digest value for the operator's image, sets a fixed UID that OpenShift's `restricted-v2` refuses, and the operator starts two images no render shows (PostgreSQL, and PgBouncer for each Pooler). The factory's own test of the image applies upstream's release manifest, so it has never installed this chart.
  - Not Red Hat chart certification: it refuses charts that ship CRDs, which both do. Images stay certified one by one.
  - A chart has a licence of its own. Of the upstream charts SCO wraps, most are Apache-2.0, MIT or BSD; OpenBao's and Vault's charts are MPL-2.0, Vault itself is BUSL, Schema Registry is under the Confluent Community License and its chart repository is no longer public, and two charts could not be identified from here (`docs/licences.md`, "Helm charts").
- **Open questions for the owner** (ADR-012, "Open questions"): (answered 2026-12-15: PgBouncer is built here, `images/pgbouncer`, SA-10382); which PostgreSQL SCO ships; what moves a wrapper's default when an image is republished; how the product's CI gets the factory's checks; the chart licences that need sign-off. And three for Red Hat, to be recorded with their answer.
- **Done:** for cert-manager and CloudNativePG, the product's wrapper names only approved digests in its default render (the solver, PostgreSQL and PgBouncer included), carries its image list and its ledger, has an install and upgrade test with no route to the internet in its CI, and its pull request is merged there; in the factory, `cert-manager-acmesolver` is published and approved, and the Pooler cases have a passing kind run and a passing OpenShift run in the test history.

**Story C.2 — a hardened chart we publish ourselves, for a service no product deploys** 🔨 *(raised and approved by the owner on 2026-12-20, in progress since 2026-12-21; decision: [ADR-012](adr/ADR-012-hardened-helm-charts.md) revision 4, proposed; commercial decision on the sales side, ADR-S004, kept private; Jira: epic SA-10535, with SA-10544 to SA-10553. Nothing is built)*

*As a customer buying Stakater Hardened Artifacts for a datastore no Stakater product deploys, I want the image to arrive in a chart that already has its digest as a default, its security settings right for OpenShift and an install test behind it, so that I am not handed a digest and left to write the chart myself — which is the hard part of the work.*

- **Why this is not story C.1.** C.1 hardens the wrapper charts a product already ships, and ADR-012 revision 2 settled that the factory publishes none of its own. Revision 2's decision 4 left one door open, for "an upstream chart that no product repository wraps, or if Stakater ever offers hardened charts outside a product". Valkey is both at once, so revision 4 re-opens revision 1's archived `kind: chart` design for that third case, and changes nothing about C.1.
- **Cheaper than revision 1 priced it:** story T.3 already installs an image's chart with no route to the internet, on kind and on OpenShift, with an upgrade and a do-nothing control (`scripts/chart-test.sh`). The chart this story publishes becomes the entry in `images/valkey`'s `charts:`, so the factory tests exactly what it ships. Only two checks are still unwritten: the image list checked both ways, and the offline policy gate.
- **First chart: Valkey**, over `valkey-io/valkey-helm` 1.1.1 (BSD-3-Clause, appVersion 9.2.2 — the version `images/valkey` builds), pinned by version and archive SHA-256. Not Redis 8: no image is built, it needs a licence sign-off and legal (SA-10427), and no healthy upstream chart exists to wrap, which would make it the undecided third case as well.
- **Findings from rendering it on 2026-12-20** (each a ticket): the chart replaces the container's command, so our JSON and search modules silently do not load — a healthy pod with no modules, invisible in the render (SA-10546); ten fixed UID, GID and fsGroup lines that `restricted-v2` refuses, now verified removable from a wrapper on Helm 3.15.2 and unverified on Helm 4 (SA-10547, SA-9540); `auth.enabled: false` upstream, which a chart sold as hardened may not keep (SA-10548); two images in the full render that the factory does not build, HAProxy and redis_exporter, both by tag (SA-10549); and the search module's need for an AVX2 CPU (SA-10553).
- **The proof that makes it sellable:** a customer's own use of the datastore as a contract test against the chart in every build of the image (T.3 decision 3), so a release cannot break them silently (SA-10552).
- **State, 2026-12-21:** `charts/valkey/` is built — the ledger (`chart.yaml`) and the wrapper (`chart/`), with upstream pinned by version and archive SHA-256 and our image as the chart's default by approved digest. Verified by rendering: no fixed UID, GID or fsGroup anywhere, `runAsNonRoot` kept, both modules loaded in the right order, no password in the render, and the render **identical** to upstream's with the same values (rule 2). `helm lint` clean; `scripts/approved.sh check` passes on the digest as the render spells it. Not built: the two checks of SA-10550, and publishing.
- **State, 2026-12-30 (SA-10550): both checks now run on both kinds of chart.** `scripts/check-chart.sh` already carried rules 7, 8 and 10 for a chart the factory writes; it skipped a wrapper, saying so. It no longer does. A wrapper's pinned upstream is fetched and its archive checked against the ledger's `sha256` (`scripts/chart-upstream.sh`, the one networked step) and vendored in, and then the same image list and the same pod rules run on the offline render. It also checks what is a wrapper's alone: exactly one dependency, upstream's chart at the pinned version, with no alias (rule 2), and an upstream licence in the ledger. Rules 41 and 42 are not a wrapper's, and `ci/*-values.yaml` scenarios are optional for it, its defaults being what oc-mirror reads. `charts/valkey` and `charts/redis` both pass; `tests/run.sh` 2072 passed, 0 failed, with ten new cases.
  - It found a real discrepancy on its first run: `charts/valkey`'s ledger listed its images under `reference:` where the check reads `image:`, and listed two unbuilt ones the annotation omits. The ledger now matches `charts/redis`' shape, and the two components whose images are not built are recorded under `off:` — which settles the annotation-versus-ledger question SA-10550 was asked to settle.
  - One image, two spellings: a chart whose image helper prints `registry/repository:tag` cannot emit a bare `repository@digest`, so the lists are compared as `repository@digest`. The annotation must still be digest only and the render must still carry a digest.
  - ⚠️ **Open (SA-11082):** rule 10 says the check is "the Kyverno CLI on `helm template` output"; the implementation asserts the same policy set with jq, offline, and no one decided that on purpose. Rule 3's parenthetical "(planned, not written)" is now stale too. Both need an ADR revision or a switch to Kyverno — the owner's call.
- **State, 2026-12-22: the chart installs and does its job on a cluster.** From the `images/valkey` job on commit 933f45d, in order: `preInstall` prepared the users secret; the dependency matched the ledger's pin; the chart installed with the image under test **under restricted pod security with no route to the internet**; every pod Ready; a pod running the image under test; the chart's own `helm test` passed; the `testPod` selector resolved to the chart's pod (`ct-valkey-864d5dcfdf-ps2bf`); and **against that pod** `MODULE LIST`, `JSON.SET`/`JSON.GET`/`JSON.ARRAPPEND`, `FT.SEARCH` over hashes and `FT.SEARCH` over JSON documents all passed — which is the assertion SA-10546 exists for. Two controls make it non-vacuous: the same image started **without** its default command knows neither `JSON.SET` nor `FT.CREATE`, and with the image replaced by one that does nothing the functional test **fails**. The run left the cluster as it found it. ⚠️ **kind only.** A PR job runs no OpenShift leg, so nothing here may be said of OpenShift (ADR-010): the claim is "passes the chart test on kind under restricted pod security with no route to the internet", and no more.
- **Cost, recorded because it should inform the next chart:** seven of my own bugs, each found by a cluster run of roughly 75 minutes — recursion in a test helper, a broken pipe under `pipefail`, a progress line on a function's stdout return channel, pod-level `runAsNonRoot` missing once the UID fields are nulled, the harness not emulating OpenShift's `fsGroup` on kind, a kubectl jsonpath filter that skips absent fields, and a wrong announcement string. Three were in shared harness code, not in the chart. The unit tests stub out what they check, so they caught none of them; the diagnostics added at commit 6533b5f are what ended the loop, and they should have come first.
- **Open:** where a factory-published chart is published and under what visibility, now that packages are private (ADR-012 open question 9); whether this is a product line or two charts (question 10); and whether Valkey's operator is in the offering too (question 11).

**Story C.3 — a Redis chart written by the factory, on our own Redis image, proven at every level** 🔨 *(in progress: steps 2 to 4 of the plan, the standalone skeleton with its static and unit harness, primary/replica, then Sentinel (the default), `charts/redis/`, Jira SA-10535; approved by the owner on 2026-12-23: "we need to build Redis! some customers want Redis and that's it! all approved and get it built! i want redis helm chart which is battle tested and which works perfectly and has tons of automated tests on different levels so, its becomes the most well known helm chart for redis in the market and it will be for our hardened image! you should look into existing implementations; find their short comings; and then build on top the best possible helm chart which works perfectly"; published private, the same as the packages (owner, 2026-12-23, ADR-012 revision 5, PR #790); decision: [ADR-012](adr/ADR-012-hardened-helm-charts.md) revision 6 (proposed: the third case, rules 35 to 48); planning: [c3-redis-chart](planning/c3-redis-chart.md); prior art: `docs/references.md` §32; Jira: epic SA-10535; the image: SA-10461; the exporter: SA-10696. Step 2: `charts/redis/` standalone, `scripts/check-chart.sh` in `make verify`, the chart test's default scenario in the Redis image's pipeline; step 3: `architecture: replication` and its chart-test scenario; step 4: `architecture: sentinel`, the default, with its failover scenario; not published)*

*As a customer buying Stakater Hardened Artifacts who wants Redis itself, not Valkey, I want a Redis chart that installs our Redis image by digest, runs under OpenShift's `restricted-v2` and Kubernetes' `restricted` with no route to the internet, fails over without split brain, keeps acknowledged writes within a bound it states, and carries the test evidence for all of it, so that I am not left choosing between a chart that pulls `:latest`, one with authentication off, and one that nobody has ever failed over in public.*

- **Why this is not story C.2.** C.2 wraps an upstream chart (`valkey-io/valkey-helm`), ADR-012's second case. Redis has no official chart for Redis Open Source, and none of the community charts is good enough to wrap (research of 2026-12-23, summarised in the plan): Bitnami's free chart now defaults to `:latest` images, its public tests were deleted on 2025-10-01 and its Sentinel runs as a sidecar, the design behind most of its failover bugs; `redis-ha` ships authentication off and has one maintainer; CloudPirates' chart is 0.x, with one maintainer and an open "fully stopped Cluster never comes up again" bug. So the chart is **written here, from scratch**: ADR-012's third case, which revision 4 left undecided and names Redis 8 as its first instance. Revision 6 decides it.
- **What makes it the best chart, each traced to a shortcoming found:** only factory images, by digest (no `kubectl`, `busybox` or `os-shell`); Sentinel as its own StatefulSet with hostnames, not IPs; a bootstrap that cannot elect two masters; Cluster that survives a full stop; authentication on by default with ACL users per job; no fixed UID; NetworkPolicy on; durability guards that refuse persistence off with replicas; failover before a master restarts; non-empty alert rules; backup and restore. The tests are the larger half: none of the seven charts studied tests failover, durability, upgrade or OpenShift in public CI.
- **Topologies, in this order:** standalone, primary/replica, Sentinel (the HA most users want), then Redis Cluster. HAProxy for Sentinel-unaware clients, metrics, TLS, and backup are their own steps.
- **Images:** Redis server and Sentinel from one factory image (SA-10461, `ghcr.io/stakater/ubi/redis-8-12`, the name to be confirmed by that pull request); the exporter and HAProxy are factory images not yet built (SA-10696, filed with the plan, and SA-10618); no `kubectl`, `busybox` or root init image is used.
- **Done:** every topology installs from the chart's defaults on kind under `restricted` with no route to the internet, passes its `helm test` and its functional test, and fails them with the image replaced by one that does nothing, in the pull request's pipeline; the nightly suite's failover, partition, durability and upgrade scenarios pass, with lost acknowledged writes measured and within the bound the chart documents; it passes on OpenShift under `restricted-v2` in a publishing run; it is published private and signed with its test results; ADR-012 revision 6 is accepted.
- **In progress (step 1):** ADR-012 revision 6, the survey as `docs/references.md` §32, and the chart's licence row in `docs/licences.md`. Docs only; revision 6 is accepted when its pull request merges, before step 2 merges.
- **Answered by the owner on 2026-12-24:** the chart's licence is Apache-2.0; the name is checked against Redis Ltd's trademark policy before step 11 publishes (`stakater-redis` if `redis` is not allowed); the default topology is Sentinel; the first release follows step 5.

**Story C.4 — Harbor as a hardened, production-grade chart pair: `harbor` and `harbor-config`** 👍 *(the case: our own chart, the owner's decision of 2026-12-31, why in the plan's section "Why the factory writes its own Harbor chart"; approved by the owner on 2026-12-30: "won't we create hardened helm chart for harbor? like we are doing for redis and valkey? etc. we should follow the same pattern!", "if we need to write these tests then we should and shouldn't wait", and "we are going to use this harbor as our registry for users to be able to get fetch images for our products! so, its availability, design, etc. is going to be very crucial and important"; names by the internal handbook's ADR-0087 (proposed): a wrapper and a config chart; decision: [ADR-012](adr/ADR-012-hardened-helm-charts.md) revision 6, its second case for the wrapper; planning: [c4-harbor-chart](planning/c4-harbor-chart.md); prior art: `docs/references.md` §42; Jira: SA-11101 under epic SA-10535; images: the five Harbor images (SA-10325), harbor-scanner-trivy and harbor-exporter (to admit))*
*As Stakater, running the registry customers pull our products from (story DS.1, `registry.stakater.io`), and as a customer buying Stakater Hardened Artifacts who wants a registry, I want Harbor installed from a hardened chart on the factory's own images, highly available and proven by tests of failover, TLS, replication, backup, upgrade and long running, so that the registry customers depend on stays up and is shown to.*

- **Two charts, named by kind** (ADR-0087): `charts/harbor`, a **product chart the factory writes** (ADR-012's third case, `source: stakater`, as `charts/redis`; the owner's decision of 2026-12-31, because upstream's `goharbor/harbor-helm` hard-codes UID and fsGroup 10000 and its maintainer declined to make them configurable, #1819), copying the behaviour of upstream's templates with no fixed UID and a read-only root; and `charts/harbor-config`, a config chart with what exists because Harbor exists: its TLS (OpenShift Route or Ingress, certificates), its PostgreSQL (a CloudNativePG `Cluster` on our `postgresql-17`, with barman-cloud backups), its cache (Valkey with Sentinel, from `charts/redis` on our `valkey` image; the owner, 2026-12-31), and a bootstrap Job (projects, robot accounts). No instance chart: Harbor is not run by an operator.
- **Production defaults, from upstream's HA guide:** core, registry, jobservice and portal at two replicas or more, each with a PodDisruptionBudget and spread across nodes; images on S3-compatible object storage, Stakater's own S3 on OpenShift Data Foundation (the owner, 2026-12-31), not a ReadWriteOnce volume; job logs in the database; external PostgreSQL and Redis Sentinel (upstream's chart supports `redis+sentinel`).
- **Complete, on our images only:** Trivy scanning through `harbor-scanner-trivy` and metrics through Harbor's exporter, each admitted as an image; nothing from upstream's registries.
- **Proven at every level:** static and unit (`check-chart.sh`, helm-unittest), the chart test on kind and OpenShift (scenarios `default`, `ha`, `tls-route`), and a nightly suite: failover of every part under continuous pulls, TLS end to end, replication from a source registry with cosign signatures and attestations still verifiable through Harbor, backup and restore, upgrade from the previous chart with its data, and a soak of hours. Each test has a control that fails on a broken setup.

**Story U.1 — UBI packages installed into an image from a lockfile, with the network off** 👍 *(approved by the owner 2026-12-12; Jira SA-10277; decision: ADR-003 rev 12, decision 15; planning: [u1-rpm-prefetch](planning/u1-rpm-prefetch.md); prior art: `docs/references.md` §27)*
*As the factory team, I want an image to install UBI packages from a lockfile
that Hermeto prefetches, with the network off in the build, so that an image
which needs a package its base lacks (Argo CD's git and ssh, the barman-cloud
sidecar's native libraries) can be built here without giving up ADR-003.*
- **Why:** ADR-003 decision 5 names Hermeto's `rpm` fetcher with an
  `rpms.lock.yaml` as the way, and nothing uses it yet. Argo CD (story B, Jira
  SA-10278) needs `git-core`, `openssh-clients` and `git-lfs`, all in UBI 9's
  repositories (a spike installed them into `ubi9/ubi-minimal`); story Y.1
  needs libpq, lz4 and snappy.
- **Shape:** `images/<name>/rpms.in.yaml` (packages, UBI repositories) and
  `rpms.lock.yaml`, written by `scripts/rpm-lock.sh` with Konflux's
  `rpm-lockfile-prototype` against the image's runtime base;
  `scripts/prefetch.sh` adds the `rpm` fetcher; the runtime stage installs
  with `microdnf` from the prefetched repositories only; check-image rule 27;
  `scripts/bump-base.sh` relocks.
- **Done:** the rule 27 cases and the `rpm-lock.sh` and `bump-base.sh` cases
  pass in `make verify`; `make test-hermetic` (run by every pull request)
  prefetches a fixture's locked UBI package, installs it with the network
  off, shows it in the dependency SBOM, and shows that the same build without
  the prefetched repository fails; ADR-003 revision 12 accepted. Not done
  here: the Argo CD image (story B).

**Story U.2 — an image's UBI package lockfile is written by a workflow, not on a workstation** 👍 *(raised by the owner 2026-12-25: "draft the rpm-lock story"; approved by the owner 2026-12-25: "allow actions: write for U.2, approve it"; Jira SA-10521; extends story U.1; precedent: story L.3's `maven-lockfile.yaml`; planning: [u2-rpm-lock-workflow](planning/u2-rpm-lock-workflow.md))*
*As an engineer adding or bumping an image that installs UBI packages, I want
to start a workflow that writes its `rpms.lock.yaml` and commits it to my
branch, so that the lockfile does not depend on my machine's network and an
image is not left on a branch with check-image rules 6 and 27 failing.*
- **Why:** `scripts/rpm-lock.sh` is the only way to write `rpms.lock.yaml`
  (a lock is never written by hand), and nothing runs it for a new image:
  `bump-base.sh` runs it only from the re-scan's auto-fix, for images already
  published. It needs the network inside the container engine at six separate
  steps (the UBI image, the generator's dependencies from UBI's repositories,
  two wheels from PyPI, the generator's source from GitHub, the runtime base,
  UBI's repository metadata), and a container VM that drops outbound
  connections fails at any of them. It has happened twice to the same
  colleague:
  - **redis-8-4** (SA-10541, 2026-12-24): six failed runs on his machine; the
    image was committed "lockfile still to write", with rules 6 and 27
    failing, and the lock was written from another machine and pushed to the
    branch the same day before PR #810 could merge.
  - **redis-7-2** (SA-10543, 2026-12-24): committed "lockfile pending",
    because `rpm-lock.sh` could not reach UBI's repositories from his machine;
    the branch waits on the lockfile.
  - Before both, on 2026-12-20 (SA-10468, nginx), 42 attempts over about 2.5
    hours each failed at a different step, while the host itself reached
    every URL; one ran to the end and said "the generator wrote no lockfile"
    (SA-10521).
- **Proposal:** a manual workflow, `.github/workflows/rpm-lock.yaml`
  (`workflow_dispatch`), with inputs `image` (the directory under `images/`)
  and `branch`. One job on a GitHub runner (`linux/amd64`, what the image is
  built on):
  - refuses `main` and every `auto/*` branch (the re-scan's and the approved
    list's, which their workflows rebuild and force-push), and an `image`
    that is not `^[a-z0-9]([a-z0-9-]*[a-z0-9])?$` with an `rpms.in.yaml`;
  - checks out `branch` with `persist-credentials: false` beside `main`'s
    checkout, runs `main`'s `scripts/rpm-lock.sh` on the branch's
    `images/<image>` (decided below), and fails if it exits non-zero or
    leaves no `rpms.lock.yaml` (the "wrote no lockfile" case);
  - fails if anything but `images/<image>/rpms.lock.yaml` changed, and does
    nothing when the lock is unchanged;
  - otherwise commits that one file, with a message naming the run, the base
    digest and the generator's pin, and pushes it to `branch` (a fast-forward,
    never `--force`): a branch that moved meanwhile fails the push, and the
    engineer starts the workflow again; then starts `verify` and `images`
    on `branch` (decided below);
  - uses only `stakater/actions` pinned by SHA (harden-runner first, as
    `maven-lockfile.yaml`), with `permissions: contents: read` at the top and
    `contents: write` and `actions: write` on the one job, nothing else; the
    token is given only to the push step and the step that starts the checks,
    never to the step that runs the generator;
  - writes the diff and the generator's log to the run's summary and
    artifact.
- **What it must not do:** run inside a build, or be called by
  `build-certify.yaml`, `images.yaml` or `publish.yaml` (ADR-003: the build
  has no network; the lock is an input, reviewed in the pull request); change
  any file but the one lockfile; write a lock by any means but
  `rpm-lock.sh`; push to `main` or an `auto/*` branch; open, approve or merge
  a pull request.
- **Done when:** the workflow and its guards (the branch refusals, the
  one-file rule, the missing-lockfile case) are checked by cases in
  `tests/run.sh`, which fail without them; actionlint and zizmor pass; and one
  real run writes the lockfile of an image waiting on one (redis-7-2 if it
  still is) to its branch, and that branch's checks then pass rules 6 and 27.
  `docs/setup.md` or the `/add-image` skill says to run it, with
  `gh workflow run rpm-lock.yaml -f image=<name> -f branch=<branch>`.
- **Decided:**
  - **`actions: write`: yes** (owner, 2026-12-25: "allow actions: write for
    U.2"). A push with the workflow's own token starts no pull-request checks,
    so after pushing the lockfile the job starts `verify` and `images` on the
    branch itself, as the re-scan does (`rescan.yaml`). The job holds
    `contents: write` and `actions: write`, nothing else.
  - **`main`'s `rpm-lock.sh` and `tools.env`, not the branch's** (the
    planning doc's default, 2026-12-25). The scripts that run in a job with a
    write token are the reviewed ones; the branch gives only data (its
    `rpms.in.yaml` and its Containerfile's base). The workflow runs only when
    dispatched from `main`. A branch that changes the generator's pin merges
    that first, then relocks.
  - The rest (GitHub-hosted runner; `/add-image` tells authors to run it; the
    re-scan keeps its own relock path through `bump-base.sh`) are in the
    planning doc.
  - Should the re-scan's auto-fix (`bump-base.sh`) call this workflow rather
    than run `rpm-lock.sh` itself? It already runs on a GitHub runner, so it
    has no network problem; one way of writing a lock would be simpler, but a
    dispatch from a run is one more moving part.
  - Should `/add-image` and `/pick-up-ticket` start it themselves when an
    image has `rpms.in.yaml` and no lock, instead of trying locally first?
  - On which runners: GitHub's, or the factory's own once DX.5 step 3 lands?

**Story A.4 — admit upstreams that do not release, by a recorded exception** 👍 *(approved by the owner 2026-12-13: "we use them regularly and need all 3"; decision: ADR-002 revision 16, rule 1(c); Jira SA-10292, SA-10293, SA-10294)*
*As a product team that runs an upstream which no longer cuts releases, I want the factory to admit it by an exception the owner records and reviews, and to pin it at a default-branch commit when it has no release at all, so that we can ship it rebuilt and patched instead of pulling an unpatched upstream image by tag.*
- **Shape:** `admission.exception` in `image.yaml` (reason, owner, decided, review at most 6 months ahead), checked by `check-image.sh` rule 28; an untagged upstream's `upstream.version` is its Go pseudo-version, and `fetch-source.sh` checks the commit's time and that it is on the default branch.
- **First images:** patch-operator (SA-10292) and rbac-permissions-operator (SA-10294), each in its own pull request. nfs-server-provisioner (SA-10293) is admitted by the same rule; its image is a later pull request. It needs NFS-Ganesha, a C daemon. Story U.1 (SA-10277) installs UBI packages, but ⚠️ UBI 9's repositories carry no `nfs-ganesha*` package (`dnf list` in `ubi9/ubi`, 2026-12-13: BaseOS, AppStream and CodeReady Builder), so it is built from source (ADR-003 decision 14) with only its library dependencies from UBI, or a decision is needed first.
- **Done:** rule 28 and the fetch check pass their unit cases, red first; ADR-002 revision 16 is merged; patch-operator and rbac-permissions-operator each pass their pull request's pipeline with a functional test and carry an exception.

**Story A.5 — the catalogue is a product: images admitted by the owner's decision** 👍 *(decided by the owner 2026-12-19: "catalog is a product itself! and it won't be just part of SCO, MTO, etc."; "we still build our version of loki, tempo and nginx; even the redhat one exist"; "draft the ADR revision"; decision: ADR-002 revision 22, rule 1(a) and (d); Jira SA-10471)*
*As the owner of a catalogue of hardened images offered as a product of its own, I want to admit an image no Stakater product deploys yet, or our build of software Red Hat also ships, by a decision I record per image, so that the catalogue can hold what buyers need while every admission stays deliberate.*
- **Why:** a colleague's agent stopped on all eleven images of SA-10460 to SA-10470 at rule 1(d) on 2026-12-19, as the rule required: none is in a product's in-use file. Three of them (Loki, Tempo, nginx) also fail (a): Red Hat ships `hi/` images of them.
- **Shape:** ADR-002 revision 22. `admission.redHat` (image, reason, owner, decided) for (a); `admission.catalogue` (reason, owner, decided) for (d), with `consumers` empty. (b) keeps no exception. `/add-image` and `/pick-up-ticket` take the owner's decision from the ticket, and never make one.
- **Done:** revision 22 is merged; then `check-image.sh` checks both records and that empty `consumers` comes with `admission.catalogue`, red first; the eleven tickets carry the owner's decisions.

**Story G.1 — nfs-server-provisioner: NFS-Ganesha and its RPC daemons built here, tested as root under a declared profile** 👍 *(approved by the owner 2026-12-15: "I want to have our own nfs-server-provisioner image because we have been using it for quite some time and it does work"; the owner chose to ship rpcbind and rpc.statd built from source, a declared security profile for the test, the default branch as the pin, `git://` for sources with no https, and signed off the LGPL and GPL licences; Jira SA-10293; planning: [g1-nfs-server-provisioner](planning/g1-nfs-server-provisioner.md))*
*As a product team that serves ReadWriteMany volumes with nfs-server-provisioner, I want it rebuilt from source on UBI with NFS-Ganesha, rpcbind and rpc.statd built and patched by the factory, so that it installs air-gapped from an address we control instead of a Fedora image pulled by tag.*
- **Why:** admitted by story A.4 and then blocked on what UBI lacks. UBI 9 and 10 carry no rpcbind, nfs-utils or the `-devel` headers of userspace-rcu, dbus and libtirpc (queried 2026-12-15). Ganesha runs as root with DAC_READ_SEARCH and SYS_RESOURCE.
- **Shape:** ADR-003 revision 14: a UBI library's headers come from its source at the version UBI ships (rule 30), and `git://` is allowed for an extra source whose host serves no https (rule 20). ADR-010 revision 5: `test.securityProfile`, a declared root profile with named capabilities only, checked by rule 31 and applied by the smoke tests (a per-run SCC on OpenShift). ADR-002 revision 19: rule 1(c) lets an upstream whose last release is older than the commit the product needs be pinned at a default-branch commit. Then the image, with bison and flex from decision 16.
- **Done:** rules 20, 30 and 31 pass their red-first cases; both ADR revisions are accepted; the image's pull request passes its pipeline, its functional test fails against the stand-in, and it passes on OpenShift under the per-run SCC with nothing left behind; the licence sign-off is recorded in `docs/licences.md`. No Red Hat submission in this story.

**Story B — Argo CD, SCO's back-office deployer, on UBI with our Valkey** 👍 *(approved by the owner 2026-12-12/13; Jira SA-10278; planning: [b-argocd](planning/b-argocd.md); needs story U.1)*
*As SCO's team, I want Argo CD rebuilt from source on UBI, with its cache in
our Valkey, so that the tool that deploys SCO itself installs in air-gapped
clusters from images we patch, and never pulls Redis.*
- **Why:** SCO deploys itself with Argo CD (a back-office tool, not
  customer-facing; Flux is the customer-facing GitOps, owner 2026-12-13).
  Upstream's image is Ubuntu with release binaries downloaded at build time,
  and upstream's install runs Redis 8 (RSALv2, SSPLv1 or AGPLv3; AGPLv3 would
  need the owner's sign-off, `docs/licences.md`), where our Valkey (BSD) does
  the job with no conditions. A spike (2026-12-12) synced an Application with only
  the Redis image swapped for our Valkey.
- **Shape:** one image `argocd` for every component (server, repo server,
  application controller, ApplicationSet controller, notifications, Dex
  wrapper; Dex itself is `images/dex`). The UI built with pnpm 11 from
  upstream's lockfile; its `argo-ui` archive, which has no checksum upstream,
  compared file by file with the same commit fetched by git; git, ssh and
  Git LFS from `rpms.lock.yaml`; Helm, Kustomize and tini built from pinned
  sources at upstream's versions; setuid bits the RPMs add removed.
- **Done:** the PR's CI builds `argocd` and passes the image test, the CVE
  gate, preflight, and the smoke test on kind, where upstream's namespaced
  install runs this image for every component and our Valkey for the cache,
  and the functional test syncs plain, Kustomize, Helm and ApplicationSet
  Applications from a git server in the namespace, applies a change from
  git, finds Argo CD's keys in Valkey, and fails on a path not in git and
  with the image replaced by one that does nothing.

**Story T.3 — every image is tested in the charts that deploy it, in every pipeline** 👍 *(approved by the owner 2026-12-19: "approve H.2 and T.3 stories"; drafted 2026-12-19 at the owner's request: "increase our depth of tests so we ensure the images we build are working properly, and ensure they work with the helm charts we use, and they are tested in pipelines as well"; absorbs SA-9847, T.2 step 3; planning: [t3-images-in-their-charts](planning/t3-images-in-their-charts.md))*
*As a product team or a customer deploying our images with a Helm chart, I want each image proven in the exact charts we deploy it with, not only on its own, so that a passing factory build means the chart works too.*
- **Why:** a factory image can pass every test of its own and still fail in a chart. openbao-helm called a script our image lacked (SA-10156); a chart's test values pinned only a tag (catalog#5543); a ko path difference hid behind a blind spot (SA-10429). Today only Crossplane, and the images whose smoke test installs upstream's chart (cert-manager, grafana-operator), are tested through a chart; T.2 step 3 (SA-9847) was never started.
- **Shape:**
  1. **Each image declares the charts that deploy it**, in `image.yaml` (`charts:`): upstream's chart, pinned by version and digest, and the wrapper charts our products ship (from the approved list's in-use files). A check (rule) fails an image with none, or a waiver with a reason and a date, like the functional-test rule.
  2. **Chart test** (`scripts/chart-test.sh`): install each declared chart with the image overridden to the build under test, under restricted pod security with no route to the internet; wait until Ready; run the chart's own `helm test` if it has one; then the image's functional test against the chart's install; then `helm upgrade` from the chart's previous version with our previous release, and the functional test again (data kept). Leaves nothing behind.
  3. **A control for every chart test:** the same install with the do-nothing stand-in image must fail, so the test proves the image, not just the chart.
  4. **Consumer contract tests:** a product or customer may hand over a test of how they use an image (for example a rate limiter's Lua script against our Valkey), kept in `images/<name>/contracts/`, run in every build. A contract test failing blocks the release, so a customer's use is never broken silently.
  5. **In every pipeline:** on the pull request for the image (kind); before promotion to Red Hat and daily on the published release (OpenShift, level 2), next to the existing re-test.
- **Reference:** Chainguard ("the accepted Helm chart"); helm/chart-testing `ct install` and `ct upgrade`; the catalog's chart install tests (install, run twice, upgrade from `main`), which already do this for SCO's charts.
- **Done:** every image either declares its charts and passes them on kind and OpenShift, with the control failing, or carries a dated waiver; the first contract test runs; `docs/testing.md` and ADR-010 updated (a revision).
**Story T.4 — the parity check reads upstream's image from our mirror** 👍 *(decided and approved by the owner 2026-12-26: "go with mirroring the reference image to GHCR"; Jira SA-10785; planning: [t4-parity-mirror](planning/t4-parity-mirror.md); reference: `docs/references.md` §40)*
*As the factory team, I want the parity check to read upstream's reference image from a copy in our registry, so that a pull request is not failed by another registry's download allowance.*
- **Why:** `scripts/check-parity.sh` downloads upstream's published image. amazon-eks-pod-identity-webhook's is only on public.ecr.aws, whose anonymous download allowance GitHub's shared runners use up ("TOOMANYREQUESTS: Data limit exceeded"). It failed nearly every pull request that rebuilds all images; waiting 450 s did not help (#899's own run, 2026-12-26).
- **Shape:** `scripts/mirror-upstream.sh` copies upstream's image by digest to `ghcr.io/stakater/mirror/<repository's last path element>` (private, no tag), from the manual workflow `mirror-upstream.yaml`. The check asks upstream for the tag's digest only (no image data), reads the mirror's copy of that digest if there is one, refuses one with another digest, and otherwise reads upstream as before; it says which it read.
- **Scope now:** the one image whose `upstream.image` is on public.ecr.aws, amazon-eks-pod-identity-webhook. Any registry works the same way.
- **Not doing (follow-up):** filling the mirror automatically when a version bump merges; until then a bump's pull request reads upstream.
- **Done:** the mirror holds the webhook's digest, and its image job reads it (the `--- parity: upstream's image read from our mirror` line).

**Story H.2 — pnpm 12 installs offline from a registry-shaped prefetch** 👍 *(approved by the owner 2026-12-19: "approve H.2 and T.3 stories"; drafted 2026-12-18 at the owner's request, after story H.1 found that pnpm 12 refuses Hermeto's rewritten lockfile; Jira SA-10443; needs H.1; planning: [h2-pnpm-12-registry-layout](planning/h2-pnpm-12-registry-layout.md))*
*As the factory team, I want a pnpm 12 project's dependencies served to its install, inside the offline build, the way a registry serves them, with upstream's lockfile left exactly as written, so that Grafana's web UI (and any other pnpm 12 project) builds from source with the network off.*
- **Why:** Hermeto points pnpm at the prefetch by rewriting `pnpm-lock.yaml`. pnpm 12 rejects every form of that rewrite: bare file names ("relative URL without a base"), and on 12.25.1 absolute `file://` too (`ERR_PNPM_RESOLUTION_SHAPE_MISMATCH`, H.1, 2026-12-18). It also refuses the lockfile once Hermeto drops its first document (`ERR_PNPM_FROZEN_LOCKFILE_WITH_OUTDATED_LOCKFILE`).
- **Reference:** Hermeto's maintainers, hermetoproject/hermeto#1802 (2026-11-26): across pnpm 10.34.4, 11.9.0 and 12.11.2, "the only thing that works on all three is laying the mirror out like a real registry folder and letting pnpm derive the path itself instead of us overriding it". Asked upstream for plans and a timeline on 2026-12-18.
- **Shape, in order of preference:**
  1. **Upstream does it.** If #1802 lands as a registry layout in a Hermeto release, bump to it (as H.1 did) and drop our pnpm patches.
  2. **Our Hermeto writes the registry layout** (a patch in `tools/hermeto/patches/`, ADR-003 decision 12, offered upstream by a person): package metadata and tarballs at registry paths, the lockfile untouched, both documents kept.
  3. **The build serves that layout on loopback.** A static file server in the web-UI build stage, with the network still off (127.0.0.1 only), and pnpm's `registry` pointed at it, so pnpm checks every tarball against the lockfile's own integrity. ⚠️ Needs a reference for serving packages on loopback inside a `--network=none` build, or a revision of ADR-003 that names the gap.
- **Checks, red first:** a pnpm 12 fixture project that installs offline with the lockfile byte-for-byte unchanged, with a scoped and an unscoped package of the same name, and that fails when a tarball is missing or altered. Then Grafana v13.4.0's web UI.
- **Not doing:** rewriting or regenerating upstream's lockfile with another pnpm (that builds from inputs upstream never wrote; ADR-002 rule 2); taking upstream's prebuilt frontend from its release tarball (that re-ships upstream binaries).
- **Done:** Grafana's web UI built offline with pnpm 12 in the factory's pipeline, and the `images/grafana` PR (SA-10334) unblocked.

**Story Q.1 — gates that stop an agent's mistakes before they merge** 🔨 *(gates 1, 2, 3, 4, 6 and 7 merged by 2026-12-20 (#516, #515, #504, #505, #512 and #514, #506); gate 8 in #558, waiting for the owner's key and model to review; the gates are described in `docs/method.md`; approved by the owner 2026-12-19: "approve Q.1; and all those gates! I will protect the main later". Gate 5 (protecting `main`) stays with the owner, for later (SA-10385); gates 1–4 and 6–8 are this story. Drafted the same day at the owner's request: "what gates can we add so AI can't mess up? and pipelines and gates block it"; planning: [q1-gates-against-agent-mistakes](planning/q1-gates-against-agent-mistakes.md))*
*As the owner of a factory where AI agents write most changes, I want deterministic gates that block the kinds of mistakes agents have made, so that a human reviews intent and ownership, not every line.*
- **Why:** since 2026-11-25, 271 of 323 merged pull requests were written by an AI agent. In one day (2026-12-18), agent work shipped:
  - a check with a blind spot (ko's absolute paths, SA-10429);
  - a guard too narrow for a tag with a digest (catalog#5543, found after a 60-minute CI timeout);
  - two scripts that stopped without saying why;
  - a decision read from a stale local checkout;
  - a licence claim recalled, not checked (Redis 8, #502).

  None reached a customer. Today 0 of the 81 scripts trap errors, and `main` is not protected.
- **Shape**, one gate per failure:
  1. **Real-world sweep:** a pull request that changes a check (`scripts/check-*.sh`, `test-image.sh`, `scan-image.sh`) runs it over every published image and its upstream image in CI. It must not lose a finding the old check had, and every new failure is listed for the reviewer.
  2. **Regression from every incident:** a pull request whose commits cite a bug ticket must change a test that fails without the fix (checked by running `tests/run.sh` on the base and the head).
  3. **Error trap in every script:** a lint in `make verify` requires `set -euo pipefail` and an `ERR` trap that prints the script, line and command, in every `scripts/*.sh`, with a red-first case.
  4. **Freshness guard:** `changed-images.sh`, `pr-images.sh` and `publish-plan.sh` print the commit they ran on, and when run outside CI refuse a checkout behind `origin/main` unless told to.
  5. **Protect `main`, as code**: **not in this story.** The owner protects `main` later (2026-12-19; SA-10385). Recorded here so the gates are complete: a ruleset in the repository with required checks (`verify`, the image checks), no direct pushes, and CODEOWNERS review for `scripts/check-*`, `.github/`, `docs/adr/`, `docs/licences*` and `CLAUDE.md`.
  6. **Licence policy as data:** `licences.yaml` (allowed, ask first, never, each with its sign-offs), licence detection in the build (the scanner's license scan of the image), and a failure when the detected licence differs from `image.yaml` or needs a sign-off that isn't recorded.
  7. **Agent permission rules:** this repository's `.claude/settings.json` asks a human before `gh pr merge`, branch deletion, the publish and tools workflows, and any comment or pull request on another organisation's repository.
  8. **An independent reviewer**, advisory: an automated review on every pull request by a separate agent that sees the diff and not the author's reasoning. It comments; it never gates.
- **Reference:** the "linter-first" principle (planning meeting, 2026-12-08); OpenSSF Scorecard's branch-protection and code-review checks (the repository already runs Scorecard); ShellCheck's guidance on `set -e` pitfalls.
- **Done:** gates 1–4, 6 and 7 block on pull requests, each shown failing on the incident that motivated it (the ko-path check, the tag-with-digest guard, a script with no trap, a stale checkout, an unrecorded sign-off); gate 8 comments on pull requests; `docs/method.md` and `CLAUDE.md` describe them.

**Story Q.2 — a licence choice upstream offers** 🔨 *(approved by the owner 2026-12-21: "approve the Redis licence story"; Jira SA-10506 and SA-10507, found while working SA-10461 (Redis 8); planning: [q2-licence-choice](planning/q2-licence-choice.md))*
*As the owner, I want the licence gate to accept an upstream that offers several licences when we take one we may use, so that Redis 8 (RSALv2, SSPLv1 or AGPLv3; we take AGPLv3) can be built, without letting any other 'never' licence through.*
- **Why:** Q.1's source gate fails on any 'never' licence anywhere in the source. Redis 8.12.2's `LICENSE.txt` holds the SSPL text as one of three choices, so trivy finds `SSPL-1.0` there and every Redis 8 build stops at the fetch, whatever the owner signed off. Removing the text from the source is not an allowed deviation (ADR-002 rule 2), and the gate may not be weakened. Redis also compiles in Boost-licensed code (`deps/fpconv`, BSL-1.0), which `docs/licences.yaml` did not classify.
- **Shape:** `upstream.licenseChoice` in `image.yaml`: `offers` (every licence upstream offers, each in `docs/licences.yaml`) and `statedIn` (the source file that offers the choice). Check-image rule 38: `upstream.license` is one of the offers, at least two offers, `statedIn` a relative path; rule 37 still applies to the licence taken (an ask-first one needs its sign-off). `check-source-licence.sh`: the licence taken must be found in `statedIn`; a 'never' finding is set aside, and named, only when it is one of the offers and found in `statedIn`; every other 'never' finding still fails. `BSL-1.0: allowed` and `LicenseRef-RSALv2: never` in `docs/licences.yaml`, with the reasons in `docs/licences.md`.
- **Not doing:** adding Redis itself (SA-10461 does); a general "ignore this finding" list (a choice is set aside only in the file that states it).
- **Done:** red-first cases in `tests/run.sh` (an offered 'never' licence in `statedIn` passes; in another file, or not offered, it fails; the licence taken not among the offers fails; the licence taken still needs its sign-off; BSL-1.0 passes); the gate passes on Redis 8.12.2's real source with the declaration and fails without it; `docs/licences.md`, `/add-image` and `CLAUDE.md` describe it.

**Story B.1 — a behaviour change to an upstream script, by the owner's recorded decision** 👍 *(approved by the owner 2026-12-25: "go with option 1 for openbao-snapshot-agent"; Jira SA-10810, found while working SA-10333; decision: ADR-002 revision 26, rule 2, and ADR-003 revision 18, decision 6; planning: [b1-script-deviations](planning/b1-script-deviations.md))*
*As the owner, I want to ship an upstream image whose only code is a script with that script changed, when I decide it and only for the files I name, so that an image like openbao-snapshot-agent (a shell script that uploads with the unmaintained s3cmd) can be admitted with rclone, which the factory builds, without opening the door to patching compiled code.*
- **Why:** ADR-002 rule 2 allows two deviations, both dependency fixes, and `scripts/fetch-source.sh` refuses a patch to any file but dependency manifests and lockfiles. openbao-snapshot-agent compiles nothing: its image is bao, a script and s3cmd. s3cmd's last release is from 2023 and is Python, which the factory cannot build yet. The alternatives (wait for upstream, or build s3cmd with an exception) were offered on SA-10810; the owner chose this one.
- **Shape:** a `kind: script` deviation in `image.yaml`: `patch`, `reason`, `files` (exact paths), `owner`, `decided`, `offer` (`by`, `where`, `aiPolicy`). `fetch-source.sh` applies its patch only if the files it touches are exactly `files`, existing, and none compiled, a build file or a manifest (`script_file_problem`, `scripts/lib.sh`). Check-image rule 41: the owner fields, the date, the files, the offer, the DEP-3 header (`Description`, `Author`/`Origin`, `Forwarded` never `not-needed`, `Bug-Stakater`) and that the patch touches exactly the named files. Every other patch keeps today's rule.
- **Not doing:** patching compiled source, build files or tests of any image; adding openbao-snapshot-agent itself (SA-10333 does, under this rule); contributing upstream (a person does; OpenBao forbids AI-written contributions).
- **Done:** red-first cases in `tests/run.sh` (a script patch without the deviation fails; with it, passes; a `.go` file under `kind: script` fails; a file the deviation does not name, or a named file the patch does not touch, fails; an added file fails; a deviation without the owner, the date, the offer or the DEP-3 header fails rule 41); ADR-002 rev 26 and ADR-003 rev 18 with their archives; `docs/references.md` §36; `CLAUDE.md` invariant 1 and `/add-image` describe it.

## Backlog (one line each, all 📝 Draft)

- **Story T.3, one image at several values paths** (drafted 2026-12-25, found while declaring the charts of `images/external-secrets`, Jira SA-10596): rule 36 and `scripts/chart-deploy.sh` set the image under test at one values path (`image.repository`/`tag`, or `reference`). Upstream's External Secrets chart takes the same image at three (`image`, `webhook.image`, `certController.image`), so its webhook and cert-controller would stay on upstream's image and the chart test fails, as it should. Shape: `image` may also be a list of such path sets, each set to the image under test; rule 36 checks each; the do-nothing control replaces them all. Until then `images/external-secrets` keeps its dated `chartsWaiver`.
- **Story T.1, what is left** (planning doc `t1-proven-images.md`, decision ADR-010; recorded 2026-11-29 so it is not forgotten):
  - More than one scenario per image, compared with Hummingbird's lists (`docs/references.md` §10). Started with Prometheus (data survives a restart and a kill). Done since: Dex (it issues a token; its SQLite storage is not in our build) and NetBird management (its data survives a restart and a kill). Next, in this order: the etcd pair (a restart; snapshot and restore), OpenBao (not in development mode: initialise, unseal, restart), kube-state-metrics (a bad kubeconfig fails loudly), a configuration reload and TLS for Prometheus.
  - A bad configuration gives a non-zero exit and a message: built as an optional check (`test.badConfig`, rule 23) and declared for kube-state-metrics, prometheus, dex, openbao and netbird-management. Left: the other images that take a configuration file (opencost, etcd-backup-restore, etcd-wrapper, kcp, netbird-signal, netbird-relay), and deciding whether it becomes required.
  - Shutdown and the no-internet check for what they do not cover yet: packages (shutdown), Crossplane core (no internet: its test package must be served from inside the cluster).
  - The version check for the seven images that compile a version in but have no flag for it: read it from the start-up log, or from what a provider reports to Crossplane.
  - Upstream's chart installed with our image, then `helm test` (the `ct install` pattern): Prometheus, Dex, OpenBao, OpenCost, kube-state-metrics, NetBird have charts.
  - The NetBird stack test (management, signal, relay and two peers), which ends the two waivers that run out on 2026-12-29.
  - "Tested" on the catalogue site, read from the signed test-result attestation; and the re-test's last result per image.
  - The signed test-result attestation was first produced by a real publish on 2026-11-29 (`dex:v2.46.1-3`) and verified with `cosign verify-attestation`: `PASSED`, 24 checks named, bound to the image's digest. Every image gets one at its next publish; until then only Dex has it.
  - The Crossplane package tests still pull the registry image from Docker Hub inside the test cluster; move it to a registry without pull limits if it flakes.
  - A retry in `scripts/preflight-dry-run.sh`: its "based on UBI" check asks Red Hat's catalogue API, which failed five jobs once (2026-11-29) and passed on re-run.
  - Scan Hermeto's dependency SBOM in the CVE gate, so the Rust crates inside function-kcl's engine are seen.
- **Crossplane Configurations (compositions) as packages on UBI** (asked by the owner 2026-11-29). Spiked the same day (ADR-005, third spike): a Configuration on `ubi9/ubi-micro` (23 MB) passes Red Hat's preflight, a real Crossplane installs it, pulls its dependency from our registry, and its composition works. To build: `package.type: configuration` in `check-package.sh` (it holds definitions and compositions), a package smoke test without a pod, and a start-up test for an image with nothing to run. ⚠️ Open: SCO's compositions are Stakater's own code, so where they are built (here or in SCO's repository, ADR-006) is the owner's decision; and whether Red Hat wants a never-run image as an operand goes with ADR-005 question 2.
- The first outer audit (method.md), once the daily re-scan has run for a while.
- Automatic merge of dependency-only fixes whose tests pass (needs an ADR-002 revision).
- Go standard-library findings: bump the toolchain automatically.
- Reachability analysis, so findings in code that is never called become VEX statements with evidence.
- A public page of the patch SLA per image.
- Offer OpenCost's dependency bump upstream and record the PR link in `image.yaml` (ADR-002 rule 2).
- Make the pipeline callable from another repository (ADR-006), then move Reloader's build to the Reloader repository.
- OpenCost on OpenShift: its smoke fixtures need cluster-scoped RBAC and a fixed UID, which the level 2 namespace does not allow. Due when it gets a Partner Connect component.
- Reloader Console (Partner Connect component `6af9ac3f8523cfd9714c7645`) and Reloader Gateway (`6af9ac54ad3a47dac910b90b`): components exist; their source repository and release tags are not yet known to this repo.
- First external caller of the reusable workflow: template-operator-v2 (ADR-006).
- Crossplane core (`images/crossplane`) is added as a `kind: container` image so providers have something certified to run on; first built by the pull request that adds it. Admission (a) checked 2026-11-27: Red Hat's catalog API lists no container repository named or described as Crossplane, from Red Hat or any partner; the only Crossplane entries are operator bundles from IBM (last bundle 2024) and the community (Upbound's `universal-crossplane`, Crossplane 1.5), neither a Red Hat image. ⚠️ The consuming product's name is not confirmed.
- etcd-druid (`images/etcd-druid`, the operator) is added; first built by the pull request that adds it. Admission (a) to (c) checked 2026-11-28: no Red Hat image (the catalog's "druid" entries are Apache Druid), Apache-2.0, last release 2026-11-04. Admission (d): SCO deploys it (stated by the owner, 2026-11-28). Its two operand images, `etcd-wrapper` v0.8.4 and `etcd-backup-restore` v0.45.3 (the pair used with the `UpgradeEtcdVersion` feature gate on, the chart's default), are added as `images/etcd-wrapper` and `images/etcd-backup-restore` (story P.1a); admission checked 2026-11-28: no Red Hat equivalent (`hi/etcd` is plain etcd, not Gardener's wrapper), Apache-2.0, released 2026-11-03, SCO deploys them. Each is smoke-tested next to upstream's image of the other; the three of ours are run together by the etcd stack test (story E.1). Not built: the `alpine` init image (only used with a local backup store, and it runs as root) and the older operand pair used with the feature gate off. ⚠️ etcd-druid still defaults to Gardener's images; SCO must point it at ours per `Etcd` or through the operator's image override file.
- Images MTO needs that Red Hat also ships as hardened images, decided per image under ADR-002 rule 1 (rev 10: a Red Hat image must pass our CVE gate, or we build). Scanned 2026-11-27 with our pinned trivy, fixable CRITICAL and HIGH, amd64, the `latest` digests:
  - **Dex:** keep our build. `hi/dex` 2.46.1 has 3 HIGH (the three our build patches); it passes our smoke and functional tests.
  - **kube-state-metrics:** build ours: `images/kube-state-metrics`, published 2026-11-28. `hi/kube-state-metrics` 2.20.0 had 2 HIGH in `golang.org/x/net`; upstream's own pins carry 7, so Red Hat does patch dependencies and was behind on the newest.
  - **Prometheus:** build ours: `images/prometheus` (story P.1b), with its web UI built from source. `hi/prometheus` 3.13.5 had 1 HIGH in `golang.org/x/net`.
  - **PostgreSQL:** use `registry.access.redhat.com/hi/postgresql`, by digest. Decided by the owner on 2026-11-28, for now; we do not build it (ADR-002 rev 11).
    - **Assessed with grype, and it passes the line our gate holds** (ADR-002 rev 13). Our gate's scanner, trivy, cannot read the image; grype can. 2026-11-28, grype 0.122.1, version 18.7: 33 findings (5 high, 25 medium, 3 low), none with a fix available, so no fixable critical or high. Red Hat's own public scan of the same image says the same. The catalogue site re-scans it every time it is generated.
    - Tried 2026-11-28 (18.7, upstream's latest release, image built that day; local kind cluster, arm64): under restricted pod security as an arbitrary UID in group 0 with no capabilities, it started, accepted a write and returned the row, with no restarts. It also runs as its own user (UID 999).
    - **Read-only root filesystem: works, with one condition.** Tried 2026-11-28 with `readOnlyRootFilesystem: true` and volumes for `/var/lib/postgresql` (data), `/var/run/postgresql` and `/tmp`; a write was read back in each case that started:
      - as the image's own user (UID 999, group 999): **works**. This is the case on AKS, EKS and any cluster that does not assign UIDs, and policies there commonly require a read-only root filesystem.
      - as an arbitrary UID in group 0 (how OpenShift runs it): **exits at start-up**. The entrypoint adds an unknown UID to `/etc/passwd` and cannot.
      - as an arbitrary UID with `/etc/passwd` supplied read-only from a ConfigMap that names that UID: **works**. So what it needs is a passwd entry, not a writable filesystem.
      - ⚠️ On OpenShift itself the container runtime may add that entry for the pod, in which case the plain case would work there too. Not tried: nothing here has run on OpenShift. Until it has, an OpenShift deployment either leaves the root filesystem writable or supplies the passwd entry.
    - Why not ours: it fails admission (a); its licence is the PostgreSQL License, permissive but not on our named list, so it would need sign-off; and a PostgreSQL we compile would be invisible to our own gate. Building C software with RPM dependencies would also be a story of its own.
    - ⚠️ Not run on OpenShift. ⚠️ Only the default configuration was run: no replication, no TLS, no extensions.
  - ⚠️ None of the `hi/` images has been run on OpenShift by us; only Dex was run at all. ⚠️ Operand acceptance and support terms are open questions in ADR-002.
- Open an issue when a Red Hat image we use (`site/external.json`) gets a fixable critical or high finding. Today the catalogue site scans those images with grype on every generation and shows the result, but nothing alerts (ADR-002 rev 13).
- Report the three findings to Red Hat's Hummingbird project (its source is public). A human step.
- ⚠️ To decide: does MTO have to run on AKS and EKS? Then pulls without a login matter: Red Hat's hardened images allow them, our certified images on Red Hat's partner registry do not, and our GHCR address is not one customers may use today (ADR-002).
- kcp (`images/kcp`) is added; first built by the pull request that adds it. Admission (a) to (c) checked 2026-11-28: no Red Hat image or operator in the catalog, Apache-2.0, last release 2026-11-04. Admission (d): SCO deploys it (stated by the owner, 2026-11-28). ⚠️ Our image leaves out the `kubectl` binary upstream downloads into its image; whether a chart or the kcp-operator relies on it has not been checked.
- The kcp API sync agent (`images/api-syncagent`) is added from v0.9.0; first built by the pull request that adds it. Admission (a) to (c) checked 2026-12-09: no Red Hat image in the catalog, Apache-2.0, released 2026-12-03. Admission (d): SCO, which runs kcp. Its functional test runs it against our own `kcp` (v0.33.6); upstream's own e2e tests use kcp 0.34.0. ⚠️ Not yet run on OpenShift.
- Add `hi/kube-state-metrics`, `hi/prometheus` and `hi/dex` to a comparison on the site, scanned with grype like `hi/postgresql`, so it is visible when Red Hat's builds pass the line and ours could be retired. Not started.
- OpenBao (`images/openbao`) is added, **without its web UI**. Admission 2026-11-28: no Red Hat image (a partner, secretz, has a certified one); MPL-2.0, approved by the owner; released 2026-11-19. ⚠️ The consuming product was not stated. ⚠️ To add the UI: it is built with pnpm 10, and there is no pnpm 10 that can be pinned by digest and run offline (pnpm's own images start at 11; pnpm 11 refuses the project's settings). Needs a pinned source for pnpm itself. 2026-12-05 (Jira SA-9947, SA-9948): pnpm 10.34.4 now comes from a lockfile of our own, prefetched by Hermeto's npm fetcher; upstream names it by version only, so it is checked against the npm registry's integrity under ADR-003 rev 10's temporary exception, until upstream pins the checksum (an upstream pull request is optional, owner's decision 2026-12-05). The UI is built offline with Node 20 (⚠️ end of life) and compiled in.
- OpenBao's AWS KMS plugin (`images/openbao-plugin-kms-aws`, Jira SA-9920) is added: OpenBao 2.7 removed its built-in awskms seal, and SCO's hubs downloaded upstream's plugin from github.com at every start. The image is an init container that copies the plugin into OpenBao's plugin directory. Admission 2026-12-05: no Red Hat image; MPL-2.0, same project as OpenBao, on the owner's decision; released 2026-10-26; SCO. ⚠️ Its functional test shows OpenBao starts the plugin and the plugin's AWS KMS code runs; a seal round trip against AWS KMS is not tested (no AWS, no internet). ⚠️ The chart and SCO's GitOps overrides still download the plugin until they move to this image. Fixed 2026-12-05 (Jira SA-10000): the entrypoint was `cp` without `-f`, so an init container run again in the same pod failed on the read-only copy it had left; it is now `cp -f`, and the functional test copies twice into one volume.
- NetBird: the signal and relay servers are added (`images/netbird-signal`, `images/netbird-relay`). AGPL-3.0, approved by the owner on 2026-11-28; for SCO's private networks. The **management server** (`images/netbird-management`) was added on 2026-11-29: the first image compiled with cgo (it embeds SQLite; ADR-003 decision 9). Its functional test creates the first user through the API. ⚠️ For an air-gapped install it needs `NB_DISABLE_GEOLOCATION=true`, or it tries to download a geolocation database at start-up and exits. ⚠️ Not shown working together yet. Next: a NetBird stack test with a client, the three servers and two peers. ⚠️ The signal and relay servers have no functional test. ⚠️ NetBird ships its own UBI images of all three and has its client certified with Red Hat; if it certifies the servers too, re-check whether we still need to build them. ⚠️ Ask NetBird about a commercial or partner licence before SCO installs these at customers.
- Crossplane packages are story X.1, built as `kind: xpkg` without the Crossplane CLI (ADR-005, second spike). Added 2026-11-29: `provider-kubernetes` (with a functional test), `provider-keycloak`, `function-auto-ready`, `function-environment-configs` (⚠️ these three are only shown to install and become healthy; no functional test). `provider-helm` followed the same day, with a functional test (it installs a chart): upstream's package build adds a conversion webhook to one CRD with kustomize and a plugin; ours adds the same block in the Containerfile, and the result was compared with upstream's published package. ⚠️ Re-compare on every bump. It needs `/tmp` writable (`smoke.writable`). `provider-vault` was added on the owner's word (2026-11-29): it compiles in HashiCorp's Terraform provider for Vault, MPL-2.0, unchanged; ⚠️ no functional test yet, our OpenBao image is the one to test it against. `function-kcl` is story K.1: its KCL engine is a Rust library upstream ships prebuilt, so the image is built from two sources (the function, and `kcl-lang/kcl` at an untagged commit, with a lockfile of ours). With it, all seven packages the owner asked for on 2026-11-29 are built. ⚠️ provider-keycloak compiles in HashiCorp's Terraform plugin libraries (MPL-2.0) as dependencies. Next after these: a Crossplane stack test that runs our Crossplane, the providers and the functions together through one composition.
- cert-manager (issue #119): the controller, CA injector and webhook are added (`images/cert-manager-controller`, `-cainjector`, `-webhook`), all three from v1.21.3 at one commit, for SCO on vanilla Kubernetes; on OpenShift SCO uses Red Hat's cert-manager Operator (owner, 2026-12-02). Admission 2026-12-04: (a) by that decision, (b) Apache-2.0, (c) released 2026-10-23, (d) SCO. Not built: `startupapicheck` (SCO's values turn it off) and `acmesolver` (HTTP-01 only; SCO's issuers are DNS-01). Each image's smoke test installs upstream's chart (pinned by checksum) with upstream's images for the other two; the stack `stacks/cert-manager` runs our three together. The **ACME HTTP-01 solver** (`images/cert-manager-acmesolver`) was added on 2026-12-11, on the owner's decision of that day, from the same commit: the chart always hands its reference to the controller (`--acme-http01-solver-image`), so without ours an HTTP-01 issuer pulls upstream's image by tag (ADR-012, story C.1). Admission is the siblings'. It runs as one bare pod; its functional test asks it for the challenge key (controls: another token, another domain and another path get 404). ⚠️ It is not in `stacks/cert-manager`: the controller starts a solver only for a challenge of a registered ACME account, which needs an ACME server in the cluster (for example Pebble), and none is pinned yet. `startupapicheck` is still not built.
- External Secrets Operator (`images/external-secrets`, Jira SA-10167) is added from v2.15.0, for SCO on vanilla Kubernetes; on OpenShift SCO is proposed to use Red Hat's External Secrets Operator for Red Hat OpenShift, which needs a Red Hat login to pull (confirmed by the owner 2026-12-25, Jira SA-10596: this build also replaces the archived community OLM operator, through SCO's wrapper chart). Admission 2026-12-07: (a) by that split, (b) Apache-2.0, (c) released 2026-11-10, (d) SCO. One image runs the controller, webhook and cert-controller; the smoke test installs upstream's chart 2.15.0 (pinned by checksum, CRDs included) with this image for all three. Its functional test syncs Secrets from the fake provider (no network): a value, a template, a change in the store, a Password generator, and a duplicate key the webhook refuses. ⚠️ No upgrade test until a first release is published.
- ExternalDNS (`images/external-dns`) is added from v0.24.0, at the owner's request of 2026-12-12. Admission that day: (a) Red Hat ships it only as the operand of its ExternalDNS Operator for OpenShift (`edo/external-dns-rhel9`), which needs a Red Hat login to pull; (b) Apache-2.0; (c) released 2026-10-23; (d) consumer SCO (owner, 2026-12-12). Its smoke pod reads only its own namespace (a Role, no cluster-scoped object) and writes through the CoreDNS provider to an etcd fixture; the functional test checks the records in etcd: a Service's and an Ingress's A records, the TXT ownership record, an update, a deletion, and (control) nothing for a host outside the domain filter. ⚠️ Not tested: the Gateway API sources (`gateway-httproute`), the CRD source (`DNSEndpoint`), and any cloud provider.
- The Amazon EKS Pod Identity Webhook (`images/amazon-eks-pod-identity-webhook`) is added from v0.6.20, at the owner's request of 2026-12-13. Admission that day: (a) Red Hat ships it only as part of OpenShift (`openshift4/ose-aws-pod-identity-webhook-rhel9`), which needs a Red Hat login to pull; (b) Apache-2.0; (c) released 2026-12-08; (d) ⚠️ consumer SCO assumed, the owner to confirm. Its smoke test runs it with a serving certificate made by the test (no cert-manager) and a ClusterRole to watch service accounts; the functional test registers a MutatingWebhookConfiguration for its own pods only and checks the role, the token file and the projected token (audience `sts.amazonaws.com`) are injected, and (control) that a pod whose service account names no role is not changed. ⚠️ Not tested: an exchange of the token with AWS STS (no AWS, no internet), the in-cluster certificate mode (a CertificateSigningRequest), and the container-credentials (EKS Pod Identity) mode.
- First SCO Crossplane provider (ADR-005), after its open questions are answered.
- Assess the pipeline against SLSA v1 Build L3 and record the result (ADR-007).
