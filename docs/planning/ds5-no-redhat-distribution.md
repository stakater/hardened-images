# DS.5 — the factory's images are no longer distributed or certified through Red Hat

Story: `docs/roadmap.md` DS.5 (👍 Approved by the owner 2026-12-28). Jira:
SA-10993, under SA-9843 with DS.1 to DS.4. Decision: ADR-002 revision 27.
Driver: the owner's decision of 2026-12-28 (quoted below), and two answers
the same day.

## Why (one paragraph)

The owner, 2026-12-28: "we stop publishing to redhat registry going onwards;
as the decision has been made that we will keep them on our registry and then
just publish the product there and we won't use redhat registry to distribute;
so, we are now removing the components from Red Hat registry". Asked whether
the images should still be certified while staying on our registry, the owner
chose **no Red Hat certification at all**. Asked which registry customers pull
from: "it will be eventually registry.stakater.io once the harbor is
available! until then it will be private and available on ghcr only". Today 59
of 138 images have a Partner Connect component, and every publish of them runs
a `to Red Hat` job: a component lookup in Red Hat's API, a copy to Red Hat's
registry, a second signature and provenance there, and a preflight
submission, all with `RH_PYXIS_TOKEN`. That job, its scripts, its manual
workflows, the `redhat:` block in every `image.yaml` and the site's Red Hat
status now serve nothing, and keeping them would keep promising "certified".

## Governing constraints

- **ADR-002 revision 27** (this story): no image goes to Red Hat; preflight
  stays as a local dry run only; customers get images from Stakater (private
  GHCR, then `registry.stakater.io`). Accepted in PR 1 before PR 2 merges
  (ADR-001).
- **ADR-002 rule 3**: no release tag is changed or removed on GHCR, and no tag
  exists before its signature. The GHCR half of the pipeline (push by digest,
  sign, attest, tag, in that order) does not change.
- **ADR-010 / ADR-007 rev 6**: the OpenShift run (level 2) and its signed test
  result stay. Today the OpenShift job runs only for an image going to Red Hat
  (`needs.build.outputs.redhat == 'true'`), and the `redhat` job attests its
  result. Both conditions are rewritten, not dropped (Design, step 2).
- **CLAUDE.md "Claims match evidence"**: nothing may say "certified" of a
  factory image, on the site, in a summary, in a doc.
- **CLAUDE.md "Human steps stay human"**: removing Partner Connect components,
  deleting the `RH_PYXIS_TOKEN` secret, revoking the API key: the owner, by
  hand. Nothing in this repository calls Red Hat to remove anything.
- **CLAUDE.md "Do not weaken a check"**: rule 13 is not loosened; it is
  replaced by a rule that refuses the `redhat:` block, red first.
- **CI only what changed** (owner, 2026-12-16): PR 2 changes shared workflows
  and scripts, so `scripts/pr-images.sh` selects every image. It is a full
  run: it belongs in a merge train or merges alone.
- **A merge publishes what it touches** (`scripts/changed-images.sh`): PR 2
  edits every `image.yaml`. Removing `redhat:` must not publish 138 new
  releases (Design, step 5).

## Prior art

The factory's own GHCR half, which has published every image since story P.2a
(2026-11-26). Chainguard, Docker Hardened Images and Iron Bank distribute their
hardened images from their own registries with their own signatures and SBOMs,
not through Red Hat (`docs/references.md`; ⚠️ re-read their docs when DS.1
designs `registry.stakater.io`). Nothing new is invented: this story removes a
path.

## Design

PR 1 (docs, branch `docs/no-redhat-distribution`): this plan, the story,
ADR-002 revision 27 (revision 26 archived), `docs/red-hat-distribution.md`
rewritten, `docs/vision.md`, the README's promises, `CLAUDE.md`'s description
and claims, DS.1's address corrected to `registry.stakater.io`, DS.4 and P.2g
killed, P.2 and P.2d ended. PR 2 (implementation, branch
`feat/no-redhat-distribution`, on PR 1) does the rest. Docs that describe
the mechanics (README pipeline sections, `docs/setup.md`, CLAUDE.md's Layout
and secrets lines, the skills) move in PR 2, with the code they describe.

### Removed in PR 2

1. **`.github/workflows/build-certify.yaml`**
   - the `redhat` job ("to Red Hat") entirely: `rh-component-info.sh`, setup
     B's `preflight-submit.sh`, setup A's `rh-registry-login.sh`, copy, sign,
     attest, tag at Red Hat and submit, and the `evidence-<name>-redhat`
     upload;
   - the `RH_PYXIS_TOKEN` secret input; the `redhat` and `component_id`,
     `repository` outputs of `build`; the "Not submitted to Red Hat" warning
     in the `mode` step;
   - the header comment's stage 2 and "Customer-facing manifests reference
     Red Hat's registry" in the staged summary.
2. **`.github/workflows/publish.yaml`**: `RH_PYXIS_TOKEN` in `secrets:`; the
   header's stage 2.
3. **Manual workflows**: `rh-submit.yaml`, `rh-login-check.yaml`,
   `pyxis-probe.yaml`.
4. **Scripts**: `rh-component-info.sh`, `rh-registry-login.sh`,
   `preflight-submit.sh`, `pyxis-probe.sh`, and their tests in
   `tests/run.sh` (the "Red Hat credentials", `preflight-submit.sh`,
   `rh-login-check` and `redhat_waits_for_openshift` blocks).
5. **`scripts/publish-plan.sh`**: the outputs `publishable`, `reason`,
   `component_id`, `repository`, `registry_username`, and `PUBLISH_REGISTRY`.
   It keeps `version`, `staging_repository`, `staging_visibility` (read by
   `previous-release.sh`, `published-release.sh`, `rescan-image.sh`,
   `check-sweep.sh`, `publish-rehearsal.sh`).
6. **`scripts/check-image.sh` rule 13**: replaced, same number, by "no
   `redhat:` block" (ADR-002 rev 27).
7. **Every `images/*/image.yaml`**: the `redhat:` block and the comment lines
   above it that describe the component (59 real IDs, 78 placeholders, one
   `none`). Also `tests/fixtures/image-good/image.yaml`, the `scripts/
   templates/` and `scripts/new-image.sh` if they write one.
8. **The site**: `redhat_status` and the `redhat` field in
   `scripts/site-data.sh`; in `site/app.js` the "Red Hat" column, the
   "Listed by Red Hat" tile and view, the Red Hat pill and address, the Red
   Hat pull command, and "see the Red Hat status above". Every "certified"
   the site says of a factory image goes.
   `site.yaml`'s run summary loses its Red Hat column.
9. **`scripts/check-package.sh`**: a Crossplane package may no longer depend
   on `registry.connect.redhat.com/stakater/*`, only on our GHCR packages.

### Kept

- `scripts/copy-image.sh` and `scripts/promote-image.sh`: the GHCR release
  tag (`release` job), the tools and the scanner DB use them.
- `scripts/preflight-dry-run.sh`, `make preflight`, `PREFLIGHT_IMAGE` in
  `tools.env`, and the "Certification dry run (preflight)" step, renamed
  "Red Hat container checks, dry run (preflight)": a quality check, nothing
  submitted, never called certification (ADR-002 rev 27 says why).
- UBI bases (ADR-004, check-image rule 26), `scripts/check-labels.sh` and the
  labels of ADR-009, `/licenses`, `scripts/test-image.sh`.
- The "From Red Hat" page (`site/external.json`, `#redhat` card): images we
  *use from* Red Hat, scanned with grype.
- `publish-rehearsal.sh`'s second registry: it rehearses copy-by-digest and
  `promote-image.sh`, both still used. Its comments stop calling it Red Hat.

### Changed in PR 2

1. **The OpenShift job runs for every published image**, not only those that
   went to Red Hat: `if: inputs.publish && needs.build.outputs.openshift ==
   'true' && <not a pull request>`. `publish-plan.sh` prints `openshift=false`
   when `image.yaml` has `test.openshiftWaiver` (the daily re-test skips
   those too, `scripts/retest-openshift.sh`), else `openshift=true`. Chosen
   by default: the factory now proves its images itself, and the owner's goal
   is every image validated on OpenShift. Cost: up to 79 more images queue on
   the one OpenShift cluster after a publish (it waits, `queue: max`).
2. **A new job, `openshift-result`** ("OpenShift result"), takes over the
   only part of the `redhat` job that is not Red Hat: it attests the
   OpenShift test result on the GHCR release (`needs: [build, release,
   openshift]`, cosign, `scripts/test-result.sh`). Same steps, same order.
3. **`scripts/change-kind-lib.sh`**: `.redhat` joins `NOT_THE_IMAGE`, so a
   change to the `redhat:` block alone (its removal) publishes nothing. The
   block never reached the image: no label, build argument or file comes from
   it (to check: `grep -rn redhat scripts/build-image.sh scripts/labels*`
   finds no `componentId`). After PR 2 merges no image has the block, and rule
   13 keeps it out.
4. **Docs**: README ("How it works", the pipeline steps 8 to 13, secrets,
   status rows, layout), `docs/setup.md` (steps 4 to 8 and 12 for Red Hat
   become "not needed since DS.5"), `CLAUDE.md` (the "Merging to main"
   boundary, `RH_PYXIS_TOKEN`, the Layout lines of the removed scripts), the
   skills (`add-image`, `pick-up-ticket`, `fix-cve`) where they ask for a
   component ID or a Red Hat step, `docs/testing.md` "gates promotion to Red
   Hat".

## Checks (red first)

In `tests/run.sh`, written first and shown failing on `main`:

1. `workflows: no workflow reads RH_PYXIS_TOKEN` (`grep -rn RH_PYXIS_TOKEN
   .github/workflows` finds nothing). Fails on `main`.
2. `build-certify: no job submits to or copies to Red Hat` (no `redhat` job,
   no `preflight-submit`, `rh-registry-login`, `rh-component-info`,
   `quay.io/redhat-isv-containers` in the workflow). Fails on `main`.
3. `build-certify: the OpenShift run is for every published image`: its `if`
   names `needs.build.outputs.openshift`, not `redhat`. Fails on `main`.
4. `build-certify: openshift-result attests the OpenShift test result and
   needs the openshift job`. Fails on `main`.
5. `check-image: a redhat: block fails rule 13` (the fixture with
   `redhat:\n  componentId: "0123456789abcdef01234567"`), and the good
   fixture without one passes. Fails on `main` (a real ID passes there).
6. `publish-plan: prints no Red Hat field` (no `publishable`, `component_id`,
   `repository=quay.io`); `publish-plan: openshift=false with a waiver,
   true without`. Fail on `main`.
7. `changed-images: removing the redhat: block lists nothing`. Fails on
   `main`.
8. `site-data: no image has a redhat field`, and `app.js` never says
   "Certified". Fail on `main`.
9. The removed scripts' own tests go with them; the test that "the redhat job
   waits for the openshift job" becomes check 4.

Then the change. Then `tests/run.sh` in full once, `make verify`'s lint parts
(shellcheck with `lib.sh`, actionlint, zizmor, hadolint), `check-image.sh` on
every image, `check-public.sh`, with their real output in the PR.

Manual: after merge, the next publish run's summary shows no Red Hat step and
an `OpenShift result` job (factory team, on the first publish).

## Human steps and outward-facing actions

- **The owner removes the 59 components in Red Hat Partner Connect.** Not an
  agent's step; this repository never calls Red Hat's API to remove anything.
  Order does not matter for the pipeline once PR 2 merges (nothing reads
  them); before PR 2 merges, a publish of an image whose component is gone
  fails its `to Red Hat` job.
- **`RH_PYXIS_TOKEN`**: once PR 2 merges, no workflow reads it. The owner
  decides whether to delete the repository secret (`gh secret delete
  RH_PYXIS_TOKEN --repo stakater/hardened-images`) and revoke the API key in
  Partner Connect. Recommended: delete and revoke, since that key could read
  every component's registry login (ADR-002 rev 21). If the product's own
  certification uses the same key, keep the key and only delete the secret
  here.
- **The `rh-<image>` GitHub environments** (revision 15, unused since revision
  21): a person may delete them.
- **The export questionnaire** no longer applies to factory images: nothing is
  exported through Red Hat. Whether Stakater's own export obligations for
  distributing the images from its registry need anything is a question for
  legal (ADR-002, Open questions), not for Partner Connect.
- **Customers or clusters that pull from `registry.connect.redhat.com/
  stakater/<name>`**: the same digest is on Stakater's registry. Telling them,
  and moving product bundles, is the product teams' (Jira SA-10994, which
  also asks Red Hat whether the product can be certified with these
  operands).
- **Merging both PRs**: a person. PR 2 is a full run.

## Out of scope

- DS.1 (`registry.stakater.io`), DS.2 (the distribution channel) and DS.3
  (private packages): unchanged, except that DS.3 no longer needs a Red Hat
  read credential and DS.4 is killed.
- The Stakater product's own Red Hat certification and bundle (SA-10994).
- Renaming the repository, `build-certify.yaml` or the ADR-002 file: names
  stay for history (as the product rename of 2026-12-25 kept them).
- Old planning docs and archived ADRs that describe the Red Hat path: history,
  left as written.
- `admission.redHat` and rule 1(a): about images we *take from* Red Hat,
  unchanged.

## Done means

The roadmap's Done line: ADR-002 revision 27 accepted; a publish of any image
makes no call to Red Hat and needs no Red Hat secret (checks 1 and 2);
`check-image.sh` refuses a `redhat:` block (check 5); no `image.yaml` carries
one; the site shows no Red Hat status (check 8); `CLAUDE.md`, `README.md`,
`docs/vision.md` and `docs/red-hat-distribution.md` say images are not
distributed or certified through Red Hat; the owner has removed the
components in Partner Connect. Plus: `tests/run.sh`, `make verify`'s lint,
`check-image.sh` on every image and `check-public.sh` green, output in the PR;
PR 2's CI green on its full run.
