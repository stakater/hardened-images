# A.3 — the approved list moves to the private approved-artifacts repository

Story: `docs/roadmap.md` A.3 (📝 Draft, raised by the owner 2026-12-11; the
owner approves it by reviewing the pull request that adds this file; it must
be 👍 Approved before anything below is implemented). Decision: ADR-011
revision 2 (proposed). Driver: the owner's decision of 2026-12-11 that the
list leaves this public repository, and the first week of the product's image
check (2026-12-10 and 11).

**This is a draft. Nothing in it is built and nothing has moved.** The list
is `approved/images.yaml` in this repository until step 7 below is done.

Names used here, because this repository is public (`scripts/check-public.sh`):
"the private repository" is the private `approved-artifacts` repository the
owner is creating; "the product's chart repository" and "the compositions
repository" are the product's two private repositories that check their
images against the list. Never write their paths in this repository.

## Why (one paragraph)

The approved list (ADR-011) lives in this public repository. It names
Stakater's own images, some of them private, with their purpose and digests,
and `approved/in-use/<product>.yaml` publishes what each product runs and
where it does not comply yet ("a decision is still needed", "`latest` cannot
be approved", the same component at two versions). No pull access is exposed,
but a product's composition and gaps are, the list grows with every internal
image, and it breaks this repository's own rule that a private repository is
never named. The owner does not want two lists kept in step, so everything
moves to one private repository that every check reads. In the same week the
product's chart-hardening standard found that nothing pins an upstream
chart's bytes or records its licence, and the product's image check showed
that listing every digest of Stakater's own artifacts by a pull request in
another repository blocks routine version bumps (about 70 composition
packages, bumped often).

## Governing constraints

- **ADR-011 rev 2** (proposed): rules 1 to 12. This plan implements them and
  nothing else. Rule 8 (own artifacts) is the owner's to decide; steps 1 to 7
  do not depend on the answer.
- **ADR-011 rev 1, decision 6**, kept: one tool answers "is this approved?";
  no layer keeps its own copy.
- **ADR-001:** ADR-011 is revised with rev 1 archived (done in the pull
  request that adds this file). ADR-012 must be revised too (its rules 9 and
  22 name `scripts/approved.sh` here and `approved/charts.yaml`).
- **ADR-002 rule 3 and `CLAUDE.md`:** nothing is deleted from GHCR, and no
  package's visibility changes. This story touches no image.
- **ADR-007, one step one script:** the private repository's workflow calls
  scripts; the logic is in the scripts and tested there.
- **ADR-008 decision 2:** factory images are signed keylessly by
  `build-certify.yaml` on `main`; that identity is what the pull-based
  workflow verifies (the README's "Verify" commands; both the current and
  the pre-2026-12-01 repository name are accepted for old releases).
- **`CLAUDE.md` boundaries:** secrets by reference only; creating a
  repository, a GitHub App, a deploy key or a secret is a person's step;
  never merge to `main` (a merge that touches an image publishes; removing
  `approved/` touches no image, but the rule holds); do not weaken a check to
  get a green run; a check that cannot run must fail.
- **Public repository:** no private repository is named in any file, commit,
  pull request or issue here.
- **Workflows:** only `stakater/actions/<name>@<full sha>`
  (`docs/hardened-actions.md`), in the private repository as well.
- **Other repositories:** a product repository gets only the change of its
  pin and what that strictly needs.
- **Scripts run on bash 3.2 and bash 5.**

## Prior art

`docs/references.md` §11 (the Kubernetes image promoter: the list's shape,
digests approved by reviewed pull request) and §26, read 2026-12-11:

- sigstore policy-controller's `ClusterImagePolicy` ✅ and Kyverno's keyless
  `verifyImages` attestors ✅: images named by glob, approved by the signer's
  issuer and subject. Copied for option (b).
- Chainguard's verify instructions ✅: one signer identity for a catalogue.
- Flux image automation ✅: the repository that holds the desired state reads
  the registry and proposes the change on a branch for review. Copied for the
  pull-based update.
- Helm's `HashReq` ✅: `Chart.lock` hashes the dependency list, not the
  archive. The reason for `kind: chart`.
- GitHub's private-repository Actions access ✅ and GitHub App tokens ✅: the
  candidates for the read credential.

No reference for the whole (by digest and by signer in one file, with chart
archives): recorded under "Gaps" in `docs/references.md`. ⚠️ Red Hat's own
practice was not read.

## Design

### 1. The private repository

```
artifacts.yaml              the list (was approved/images.yaml)
in-use/<product>.yaml       what a product runs today (was approved/in-use/)
scripts/approved.sh         lint | check | newest | report (moved, then extended)
scripts/approved-add.sh     adds a factory digest (moved)
scripts/update-factory.sh   new: what the scheduled workflow runs (section 3)
scripts/yaml-to-json.sh, lib.sh, tools.env   copied: what approved.sh needs
tests/run.sh, tests/fixtures/                the approved-list tests, moved
Makefile                    make verify: shellcheck, tests, approved.sh lint
.github/workflows/verify.yaml   on every pull request
.github/workflows/update.yaml   scheduled and workflow_dispatch (section 3)
CODEOWNERS, README.md
```

The seed is a copy, not a rewrite: `approved/images.yaml` becomes
`artifacts.yaml` byte for byte, and the first commit's message records the
commit of this repository it was taken from. The tests that move are the
block "approved list" in this repository's `tests/run.sh` (from the comment
line `# ---- approved list` to the end of the `approved-add` cases) and
`tests/fixtures/approved/`. The `approved-pr` cases do not move: the push
they test is replaced by section 3.

`approved.sh` changes there, each change after its failing test:

- `lint` rule L3 for `factory` entries today requires `images/<name>` in the
  same repository. There it checks the name against a checkout of this
  public repository given as `FACTORY_ROOT`, and **fails** if `FACTORY_ROOT`
  is not set (a check that cannot run must fail).
- `kind` (rule 3 of the ADR): absent means `image`.

  ```yaml
  - name: function-kcl
    kind: xpkg
    source: factory
    repository: ghcr.io/stakater/ubi/function-kcl
    dmap: { "sha256:…": ["<version>-<n>"] }

  - name: cert-manager-chart
    kind: chart
    purpose: Upstream's cert-manager chart, as the product's wrapper chart depends on it.
    source: upstream
    repository: https://charts.jetstack.io      # or oci://…
    chart: cert-manager
    licence: Apache-2.0                          # SPDX, of the chart
    dmap: { "sha256:<of the .tgz>": ["v1.21.3"] }
  ```

  New lint rules: `kind` is `image`, `xpkg` or `chart`; a `chart` entry has
  `source: upstream`, a `chart` name, a `licence`, and no other source may
  be a chart; `upstream` is refused for an image or a package.
- `check` for a chart: `approved.sh check --chart <repository> <name> <file.tgz>`
  computes the archive's SHA-256 and passes only if that entry lists it.
  It prints the version and licence it found. (The values above are
  examples of the shape; the real digests are computed when an entry is
  added, never copied from here.)
- Own artifacts, **only if the owner chooses option (b)**:

  ```yaml
  - name: composition-packages
    kind: xpkg
    source: stakater
    repositoryPrefix: ghcr.io/stakater/<path>/
    signedBy:
      issuer: https://token.actions.githubusercontent.com
      subject: https://github.com/<owner>/<repository>/.github/workflows/<release>.yaml@refs/heads/main
  ```

  An entry has `dmap` or `signedBy`, never both, and `signedBy` only with
  `source: stakater`. `check` for a reference under such a prefix still
  requires a digest, then runs `cosign verify` (the pinned `COSIGN_IMAGE`)
  with exactly that issuer and subject. Its failure messages distinguish
  "no signature by the named identity" from "could not reach the registry or
  the log" (exit 2, not "not approved"). The subject of a private
  repository's workflow is written only in the private list.
  Under option (a) nothing changes in the script; each releasing pipeline
  needs a job that opens the list's pull request (`approved-add.sh`
  generalised to `stakater` entries), and a credential to do it. Under (c)
  `check` accepts any digest under the prefix: one `jq` clause, no proof.

### 2. What is NOT changing

The list's shape for images, the three image sources and their addresses,
`check`'s refusals (no digest, `latest`, no registry), `report`, the in-use
files' groups and rules U1 to U5. No image, Containerfile, `image.yaml`,
publish step, signature or registry package. The catalogue site
(`scripts/site-data.sh` does not read the list; checked 2026-12-11).

### 3. Factory releases reach the list by pull

`scripts/update-factory.sh` in the private repository, run by
`update.yaml` on a schedule (proposed hourly) and by hand:

1. Shallow-clone this public repository at `main` (no credential). The
   factory's images are its `images/*/image.yaml`.
2. For each, the staging repository is `ghcr.io/stakater/ubi/<name>`. List
   its tags (`crane ls`, as `scripts/list-tags.sh` does) and take the
   releases (`<version>-<n>`) newer than the newest the entry lists; for an
   image with no entry, the newest release only.
3. Resolve each tag to its digest, then
   `cosign verify <repo>@<digest> --certificate-identity-regexp <ID> --certificate-oidc-issuer <ISSUER>`
   with the two values of this repository's README ("Verify"). A release
   that does not verify is **not added**, the run fails, and the message
   names it. A tag is never trusted on its own.
4. `approved-add.sh <name> <digest> <tag>` for each that verified (a new
   entry's purpose is `summary` from the image's `image.yaml`, as today).
5. One rolling pull request on a fixed branch, opened or added to with the
   workflow's own token, with a table of image, tag, digest and "signature
   verified". It never merges. `verify` runs on it.

What it must be able to read: a public package, nothing (every image
declares `staging.visibility: public` on 2026-12-11); a private factory
package, `read:packages` for that package (⚠️ how a package is granted to
another repository's workflow token was not tried: "Manage Actions access"
on the package is the documented place; verify on the first private one).
Nothing in this repository changes for it, and nothing here holds a secret
for it.

### 4. Every reader of the list in this repository, and what replaces it

Found with `git grep -n -i approved -- scripts tests images stacks site .github Makefile`
on 2026-12-11.

| Reader | What it does today | After |
|---|---|---|
| `images/plugin-barman-cloud/smoke/deploy.sh` (line 73) | `scripts/approved.sh newest cloudnative-pg`: the peer operator it deploys | `scripts/published.sh newest cloudnative-pg` (new, below) |
| `tests/e2e/internal/approved` (`approved.Image`), used by `cnpg_upgrade_test.go` (`cloudnative-pg`), `netbird_dex_stack_test.go` (`dex`, `netbird-management`), `netbird_upgrade_test.go` (`netbird-management`) | reads `approved/images.yaml` from Go and picks the newest digest | the package reads only `E2E_IMAGE_<NAME>`; `scripts/e2e.sh` sets it from `scripts/published.sh newest <name>` for each image the tests name, unless it is already set. The package is renamed (`images`), its `newest` and its test go |
| `scripts/e2e.sh` (comments), `.github/workflows/e2e.yaml` (comment, and path `approved/**`) | starts the e2e tests when the list changes | the path is removed; the nightly run picks up new releases |
| `Makefile` `check-approved`, in `verify` | `scripts/approved.sh lint` | removed |
| `scripts/approved.sh`, `scripts/approved-add.sh`, `scripts/approved-pr.sh` | the tool, the adder, the rolling pull request | removed here (the first two live in the private repository) |
| `.github/workflows/publish.yaml`, job `approve` | pushes `auto/approved`, opens the pull request, starts `verify` | removed, with its `contents: write`, `pull-requests: write`, `actions: write` |
| `.github/workflows/build-certify.yaml`, steps "Note the release for the approved list" and "Keep it for the approve job" | hands name, digest and tag to `approve` | removed (only the `approve` job downloads the `published-*` artifacts; checked 2026-12-11) |
| `tests/run.sh`: the "approved list" block, the `approved-add` and `approved-pr` cases, and the two `approved/*.yaml` paths in the verify-hook loop | tests of the above | removed here; moved as said in section 1 |
| `tests/fixtures/approved/` | fixtures | moved |
| `scripts/verify-hook.sh` (`*/approved/*.yaml`) | runs verify after an edit to the list | pattern removed |
| `scripts/pr-images.sh` (line 58, `approved/` tests nothing) and its tests | a change to the list builds no image | `approved` dropped from the pattern |
| `approved/images.yaml`, `approved/in-use/*.yaml` | the list | deleted, last |
| `scripts/site-data.sh`, `site/` | **do not read the list** | no change |
| `scripts/check-public.sh` | does not read the list | no change |
| Comments only: `images/netbird-dashboard/image.yaml` (names `approved/in-use/sco.yaml`), `images/prometheus-config-reloader/smoke/deploy.sh` | | reworded |
| Docs: `CLAUDE.md` (the table row, the "Approved list after a publish" row, the layout lines), `README.md` (layout, "Then, the approved list", "Is an image approved?"), `docs/setup.md` 2a, `docs/testing.md`, ADR-012 | | updated in step 7, not before |

`scripts/published.sh newest <name>` (new, here): the staging repository
from `scripts/publish-plan.sh images/<name>`, its tags from
`scripts/list-tags.sh`, the newest by `scripts/latest-release.sh --any`,
resolved to a digest, printed as `<repository>@sha256:…`. It fails, loudly,
when the image has no published release or the registry cannot be read. It
is the same choice `scripts/retest-image.sh` makes, so the logic is taken
from there, not written twice. What changes for the tests: they run a
release that passed the pipeline but that no person has approved for
products, and they need the registry at start (they pull the image from it
anyway).

### 5. Every consumer outside this repository

| Consumer | Today | After | Needs |
|---|---|---|---|
| The product's chart repository's image check | pins a commit of this repository, runs `scripts/approved.sh` from it | pins a commit of the private repository, runs the same script from it | the read credential |
| The compositions repository's check | the same (⚠️ not read from here: it is private; confirm its pin with its owners) | the same change | the read credential |
| Registry release gate (SA-9810), admission policy (SA-9811), daily inventory (SA-9812) | not built | take a file generated by the private repository's CI from the list at a commit | format decided with the first of them |
| Customers enforcing "only approved images" for a product | nothing published for them | the product's digests ship with the product's release bundle | the product's release process; not this story |
| A person at a terminal | `scripts/approved.sh check <ref>` in a clone of this repository | the same in a clone of the private repository | read access to it |

### 6. Migration: never a check without a list

From step 2 the list in this repository is **frozen**: no pull request that
changes `approved/` is merged here (the rolling pull request on
`auto/approved`, #349, stays open and unmerged). New digests go to the
private list only. The frozen copy keeps today's pinned consumers and this
repository's tests working until they have switched.

| # | Step | Who | Proof | Rollback |
|---|---|---|---|---|
| 0 | Approve this story and ADR-011 rev 2; answer the open questions | owner | the pull request is reviewed and merged by the owner | close it; nothing was built |
| 1 | Create the private repository, with branch protection (one approving review) and CODEOWNERS | owner (organisation administrator) | it exists; a push to its `main` without review is refused | delete the empty repository |
| 2 | Seed it: the list, the in-use files, `approved.sh`, `approved-add.sh`, their tests and fixtures, at a recorded commit of this repository; its `verify` workflow | factory team (an agent may prepare the pull request there, once given access) | `artifacts.yaml` is byte-identical to `approved/images.yaml` at the recorded commit (`git hash-object` of both); the moved tests pass there; `approved.sh report` prints the same lines as here | this repository is still the list; delete the seed |
| 3 | The read credential (open question 2) | organisation administrator | a hand-started workflow in the product's chart repository fetches the private repository at a commit and runs `approved.sh check` on one approved and one unapproved reference: pass and fail, as expected | revoke the credential |
| 4 | Consumers switch their pin: the product's chart repository first, in one pull request; then the compositions repository | each repository's owners (an agent may open the pull request: a pin change only) | on the same tree, the check's output before and after the switch is identical | revert that pull request: the frozen list here still answers |
| 5 | The pull-based update workflow, proved on one factory release | factory team | after the next publish here, the private repository's rolling pull request holds that digest with "signature verified", with no step of this repository involved; the workflow's tests show an unsigned and a wrongly signed digest refused | disable the schedule; add digests by hand through a pull request there |
| 6 | This repository's tests use the newest published release (section 4: `published.sh`, the e2e package, the barman smoke test) | factory team, a pull request here | red first: with `approved/` moved aside, `make verify` minus the list's own lint, the e2e tests and the plugin-barman-cloud smoke test fail; after the change they pass in CI | revert the pull request |
| 7 | Last: remove `approved/`, the `approve` job, the three scripts, their tests and fixtures, `check-approved`, the hook and path patterns; update `CLAUDE.md`, the README, `docs/setup.md`, `docs/testing.md`; accept ADR-011 rev 2; close #349 | factory team, a pull request here; the owner merges | `git grep -n -i "approved/"` finds no reader outside `docs/` history; `make verify` is green; the next publish run has no `approve` job, and the private pull request still arrives (step 5's proof, again) | revert the commit: the list returns as it was when frozen, so it must then be refreshed from the private one before anything reads it |
| 8 | `kind` for packages, and `kind: chart` entries for the upstream charts the product depends on | factory team with the product team, pull requests in the private repository | lint tests for each rule; `check --chart` passes on a fetched archive and fails on one changed byte | revert there |
| 9 | Own artifacts, as the owner decides (rule 8). For (b): each releasing pipeline signs keylessly; its entry changes from `dmap` to `signedBy` one at a time | each repository's owners; the entry change by pull request in the private repository | `cosign verify` with the entry's identity passes on a release, and fails on a digest pushed by hand | change the entry back to `dmap` |

Steps 8 and 9 do not block steps 1 to 7.

The pull request that added two of the product's images to the public list
(#375) was merged on 2026-12-11, before this plan. Nothing is re-raised: the
two entries are in the seed.

## Checks (red first)

**In the private repository** (`tests/run.sh` there, plain bash, each rule
broken once on a fixture):

1. Everything moved keeps passing unchanged (the seed's proof).
2. `lint` fails when `FACTORY_ROOT` is not set, and when a `factory` entry
   names no `images/<name>` in it.
3. `lint`: an unknown `kind`; a `chart` entry without `licence`, without
   `chart`, or with a source other than `upstream`; an `upstream` image; a
   chart digest that is not `sha256:<64 hex>`.
4. `check --chart`: passes for a listed archive; fails for the same archive
   with one byte changed; fails for a chart not on the list; fails when the
   file cannot be read.
5. `update-factory.sh` against a local registry (as
   `scripts/publish-rehearsal.sh` runs one here) and a stub `cosign`: a new
   signed release is added; an unsigned one is not, and the run fails naming
   it; a release already listed changes nothing; an image with no entry gets
   one with the newest release only; a registry that cannot be read is an
   error, never "nothing new".
6. `update.yaml`: scheduled and `workflow_dispatch` only; `contents: write`
   and `pull-requests: write` and nothing more; no secret named; every
   action is `stakater/actions/<name>@<sha>`; zizmor and actionlint pass.
7. Option (b) only: `lint` refuses `dmap` and `signedBy` together, and
   `signedBy` on a source other than `stakater`; `check` with a stub
   `cosign` passes on a verified digest under the prefix, fails on an
   unverified one, fails on a tag, and exits 2 with "could not verify" when
   `cosign` cannot reach the registry.

**In this repository** (`tests/run.sh`, before each change):

8. `published.sh newest <name>` against the test registry: the highest
   version and release (`-10` after `-9`); fails with no published release;
   fails when the tags cannot be listed.
9. `scripts/e2e.sh` passes `E2E_IMAGE_<NAME>` for each image the tests
   name, and an `E2E_IMAGE_<NAME>` already set wins (the control case of
   ADR-010 decision 10 must keep working).
10. No file under `scripts/`, `tests/`, `images/`, `stacks/`, `.github/` or
    the `Makefile` names `approved/` or `approved.sh` (a static check, added
    red in step 6 with the known readers listed, emptied in step 7).
11. `publish.yaml` has no job that asks for `contents: write` to push a
    branch (the `approve` job is gone), in step 7.

Not automated: steps 1, 3 and 4 of the migration are proved by the outputs
named in the table, run by the person named, and recorded in this file
under "Results" when done.

## Human steps and outward-facing actions

- **Creating the private repository, its branch protection and CODEOWNERS:**
  the owner.
- **The read credential** (a GitHub App installed on that one repository, a
  deploy key, or the Actions access setting): an organisation administrator.
  An agent names what is needed and never creates it or sees its value.
- **Access to the private repository** for the factory team, the product
  teams and their agents: the owner.
- **If a GitHub App is chosen:** a token-minting action must first be added
  to `stakater/actions` (its own process); no third-party action is used
  instead.
- **Pull requests in the product's repositories:** a pin change only,
  reviewed and merged by their owners.
- **Signing in the pipelines of Stakater's own artifacts** (option (b)):
  each repository's owners.
- **Merging anything to `main` here:** the owner. Step 7 touches no image,
  so it publishes none, but it is still the owner's merge.
- **Not done by anyone:** rewriting this repository's history; deleting or
  hiding any package.

## Out of scope

- The registry release gate, the admission policy and the daily inventory
  (SA-9810, SA-9811, SA-9812), and the format of the generated artifact
  they read: decided with the first of them.
- "Only pipelines can push" (SA-9809): option (b) relies on it; this story
  does not build it.
- Hardening or publishing charts: ADR-012 and story C.1. This story only
  lists upstream chart archives. ADR-012's revision is its own pull request.
- Building Stakater's own images through the factory's pipeline (SA-9808).
- Mirroring for air-gapped installs (SA-9626).
- Removing what is already public from history (ADR-011 rev 2, rule 12).
- Changing which images are approved: the seed is a copy.

## Done means

The roadmap's Done line: the private repository holds the list, the in-use
files, `approved.sh` and its tests, and its own CI is green; the product's
chart repository and the compositions repository check against a pinned
commit of it; one factory release reached it through the pull-based
workflow with its signature verified and no step of this repository
involved; this repository has no `approved/`, no `approve` job and no reader
of the list, and `make verify` is green; `CLAUDE.md`, the README,
`docs/setup.md`, `docs/testing.md` and ADR-012 no longer point at a list
here; ADR-011 rev 2 is accepted with the owner's answer to rule 8 written
into it; each ⚠️ above is resolved or still marked with what would verify
it; the results of steps 1 to 7 are recorded in this file.
