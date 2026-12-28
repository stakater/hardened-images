# First-time setup and first publish

What a person has to do, in order, to take the factory from "builds on pull
requests" to "publishes certified images". Steps 1 to 3 and 6a are once per
repository. The rest are once per image.

Staging to GHCR needs none of the Red Hat steps: it works as soon as the
pipeline is merged (step 1) and is checked in step 1a. Steps 4 to 9 are only
for publishing to Red Hat.

Nothing here can be done by an agent: it needs repository admin rights, a Red
Hat Partner Connect login, or a credential.

**Rule for every secret below:** type or paste the value only into GitHub's
secret form or the `gh secret set` prompt. Never into a file, a commit, a PR,
an issue or a chat.

## Overview

| # | Step | Who | Where | Once per |
|---|---|---|---|---|
| 1 | Merge the open pipeline PRs | Factory owner | GitHub | repo |
| 1a | Run the first staging publish, check the GHCR package | Factory owner, org admin | GitHub | repo, then each new image |
| 1b | After the first `tools` run: make sure `tools/hermeto` is public (owner's decision, 2026-12-04), then switch `tools.env` | Factory owner, org admin | GitHub | once |
| 1c | Start `scanner-db` once on `main`, make sure `tools/scanner-db` is private, before the scans read it (story DX.7) | Factory owner, org admin | GitHub | once |
| 2 | Enable Renovate | Repo admin | GitHub | repo |
| 3 | Protect `main`, add `CODEOWNERS` | Repo admin | GitHub | repo |
| 4 | Create the component, get its ID | Partner Connect user | Red Hat Partner Connect | image |
| 5 | Submit the export questionnaire | Partner Connect user | Red Hat Partner Connect | image (can be batched) |
| 6a | Add the shared API key `RH_PYXIS_TOKEN` | Repo admin | GitHub | repo |
| 6b | Run `rh-login-check` with the image and its component ID | Factory team | GitHub | image |
| 7 | Set the component ID in `image.yaml`, merge | Factory team | GitHub | image |
| 8 | Check the publish run and Partner Connect | Factory team | GitHub, Partner Connect | publish |
| 9 | Verify from outside CI, record the result | Factory team | Your own machine | first publish |
| 10 | Add the Slack webhook `SLACK_WEBHOOK_URL`; optionally the variable `SLACK_FAILURE_MENTION` (daily report) and subscribe the channel to `upstream-bump` pull requests | Slack admin, repo admin | Slack, GitHub | repo |
| 11 | Turn on the advisory reviewer: the secret `AI_REVIEW_API_KEY` and the variable `AI_REVIEW_MODEL` | Factory owner, repo admin | the provider (OpenRouter by default), GitHub | repo |
| 12 | Before the packages go private: give the OpenShift test cluster a GHCR read login (story DS.3) | Cluster owner, factory owner | GitHub, the OpenShift test cluster | repo |

Steps 6 and 7 can be done in either order. If the component ID is set but
`RH_PYXIS_TOKEN` is missing, the run stages
the image to GHCR, skips the Red Hat stage and says so. The first run with both in place publishes to
Red Hat.

## 1. Merge the pipeline

The publish workflow must be on `main` before anything else matters. Merging it
publishes nothing: an image is only published once it has a component ID.

## 1a. First staging publish to GHCR

No secrets are needed: the workflow uses its own token.

1. GitHub → Actions → `publish` → Run workflow → image `opencost`. Or merge
   any change that touches the image.
2. The run's summary shows the staged reference,
   `ghcr.io/stakater/ubi/opencost@sha256:…`, tagged `<upstream-version>-1`.
3. **Check the package's visibility matches what the image declares.** Each
   `image.yaml` declares its staging visibility; private is the default
   (ADR-002 rev 6). This repository is public, so a package it creates is
   **public by default**, whatever the image declares. As an organisation admin:
   - Once, for all future images: Organisation settings → Packages → Package
     creation → untick **Public**. New packages are then created private, and
     an image declared public is made public by hand when it is first staged.
   - For a package that should be private and is not: Packages → `ubi/<name>`
     → Package settings → Change visibility → **Private** or **Internal**, then
     give the teams that need it read access.

   The pipeline checks this itself (`scripts/assert-visibility.sh`): it asks
   the registry with no credentials, before and after each staging push, and
   fails the run if a package is public without its image declaring it. It
   cannot prevent a brand-new package from being created public; the
   organisation setting does. Until that setting is changed, **the first push
   of any private image will expose it** until the run fails a moment later.
4. Verify from your own machine with the README's commands. For a private
   image, first `docker login ghcr.io` with a token that has `read:packages`.

| It fails at | Likely cause |
|---|---|
| "Push to GHCR by digest (no tag)" or "Staged package is not more open than declared", saying the package is PUBLIC | The package is public but its `image.yaml` does not declare that. Make it private as in step 3, or declare it public in a reviewed PR, then re-run |
| "Push to GHCR by digest (no tag)", with a permission error | The organisation does not let workflows create packages, or the package already exists and is not linked to this repository. An org admin grants this repository write access in the package's settings |
| "Sign and attest the staged digest" (job "sign and tag on GHCR") | The job lacks `id-token: write`, or Sigstore did not answer four times in a row (`scripts/cosign-retry.sh` retries a network error or a 5xx answer, and says "after 4 attempts"). No tag exists yet (ADR-002 rule 3, rev 17): the digest is in GHCR untagged. Use **Re-run failed jobs**: it re-runs this job on the same digest and tags it once signed. "Re-run all jobs" also works, but builds again and may push a different digest; the release number is the same, and the first digest stays untagged |
| "Tag the release", "already exists and holds" | Another publish of the same image took this release number between the build and the tag. Nothing was overwritten. Re-run all jobs: the build takes the next number |

To pull a private staged image into a cluster, the cluster needs a pull secret
for `ghcr.io` with `read:packages`. A public one needs none. Staged images are for testing; nothing shipped
to a customer references them.

## 1b. The patched Hermeto (ADR-003 decision 12)

A merge that touches `tools/` runs `.github/workflows/tools.yaml`, which
pushes `ghcr.io/stakater/tools/hermeto:<version>-<n>`, signs it and prints
the `tools.env` line in the run's summary. Every build pulls Hermeto,
including pull-request builds and a local `make image`, which have no GHCR
login.

1. **Visibility: public.** The owner decided on 2026-12-04 that
   `tools/hermeto` is public, and `tools.yaml` declares `VISIBILITY: public`.
   A workflow cannot set a package's visibility. If the organisation creates
   new packages private, the first run still passes (more closed than
   declared is only a warning), and then an org admin makes it public:
   Packages → `tools/hermeto` → Package settings → Change visibility →
   **Public**. Check with `docker logout ghcr.io; docker pull <the pin>`.
   **Licence:** Hermeto is GPL-3.0. Publishing a modified build means its
   source must be available: it is upstream's at the version in the
   `FROM` line, plus the patches in `tools/hermeto/patches/`, all public
   (`docs/licences.md`).
2. **Switch the pin** in a pull request: `HERMETO_IMAGE=` the printed line,
   with `# renovate: datasource=docker depName=ghcr.io/stakater/tools/hermeto`
   above it.

## 1c. The scanner database snapshot (story DX.7)

`.github/workflows/scanner-db.yaml` runs every 6 hours, and when started by
hand, on `main` only. It downloads the trivy and grype vulnerability
databases with the scanners pinned in `tools.env`, pushes them as one OCI
image to `ghcr.io/stakater/tools/scanner-db` by digest, signs that digest,
and only then tags it with its UTC time (`20261225T062300Z`). Every scan
reads the newest tag, fetches it by digest, checks each piece against its
digest, and refuses a snapshot older than 30 hours (`scripts/scanner-db.sh
pull`; `docs/planning/dx7-build-caching.md`, step 1).

1. **Start it once, before the scans read it.** Actions → `scanner-db` →
   Run workflow, on `main`. It takes about 10 minutes (two downloads, about
   6 GB unpacked, packed into one layer). Until a snapshot exists, a scan
   that reads it fails, and says to start this workflow.
2. **Visibility: private** (ADR-002 rev 23); `scanner-db.yaml` declares
   `VISIBILITY: private`. A workflow cannot set a package's visibility. If
   the first push creates the package public, the step "Package is not more
   open than declared" fails before the signature and the tag, so no scan
   reads it. An org admin then makes it private (Packages →
   `tools/scanner-db` → Package settings → Change visibility → **Private**)
   and re-runs the workflow. The jobs read it with their own token and
   `packages: read`, as they read the private image packages: a package a
   workflow pushes is linked to its repository ⚠️ (not yet seen for this
   package: check that Package settings → Manage Actions access lists
   `hardened-images`).
3. **Check:** with a GHCR login, `scripts/scanner-db.sh pull /tmp/scanner-db`
   prints `ghcr.io/stakater/tools/scanner-db@sha256:…` and writes
   `/tmp/scanner-db/scanner-db.txt` (the digest, the tag, both databases'
   build times).
4. **A missing or stale snapshot fails the scan** (`SCANNER_DB_ON_MISSING=fail`,
   the default in `scripts/scanner-db.sh`). The owner may change that default
   to `download`: the scanners then download their own databases, as before,
   and the evidence says the snapshot was not used, and why. Open question 1
   of the plan.

## 1d. The mirror of upstream reference images (story T.4, SA-10785)

`scripts/check-parity.sh` reads upstream's image from
`ghcr.io/stakater/mirror/<repository's last path element>` when that holds the exact
digest of upstream's tag, so public.ecr.aws's download limit cannot fail a
pull request. Today: amazon-eks-pod-identity-webhook only.

1. **Fill it** (OUTWARD-FACING, a person): Actions → `mirror-upstream` → Run
   workflow on `main`, `image=amazon-eks-pod-identity-webhook`. Again after
   each upstream version bump merges; until then the bump's parity check
   reads upstream, and says so.
2. **Visibility: private** (ADR-002 rev 23). If the first push creates the
   package public, the run's last step fails; an org admin makes it private
   (Packages → `mirror/public.ecr.aws/eks/amazon-eks-pod-identity-webhook` →
   Package settings → Change visibility → **Private**).
3. **CI reads it** with its own token and `packages: read`: check that
   Package settings → Manage Actions access lists `hardened-images` ⚠️ (not
   yet seen for this package). Without access the check reads upstream, and
   says "no copy in our mirror".

## 2. Enable Renovate

Install the Renovate GitHub app on `stakater/hardened-images`.

Then read its first "Dependency Dashboard" issue and check that it lists:

- the UBI base digest and the Go toolchain digest in each Containerfile;
- each image's upstream version (in `image.yaml` and the Containerfile);
- the tool images in `tools.env`.

The config was run locally in report-only mode on 2026-11-28, with the
Renovate version pinned in `tools.env`
(`renovate --platform=local --report-type=file`). It found 124 pins: in every
image the UBI base digest, the Go toolchain digest and the upstream version
(in `image.yaml` and twice in the Containerfile); Node and pnpm for Prometheus;
all thirteen tool images in `tools.env`; and every pinned action in the
workflows. It offered updates for the Go toolchain, Node (within 24), Hermeto,
cosign, the kind node image and Renovate itself, and none for pnpm, which is
held below 12.

⚠️ Still not seen: the hosted app running on this repository, so no pull
request, no automerge and no Dependency Dashboard. And whether a **new
upstream release** is detected: those lookups need a GitHub token, which the
local run did not have, so they were skipped. The app has one. If the dashboard
misses something the local run found, open an issue with what is missing.

## 2a. Let the re-scan and the publish open pull requests

Settings → Actions → General → Workflow permissions → tick **"Allow GitHub
Actions to create and approve pull requests"**. A person does this; no
workflow changes it. Without it:

- the daily re-scan still opens its issue and pushes the fix branch
  `auto/fix-<image>`, but cannot open the pull request, and says so in the run;
- the publish run still pushes `auto/approved` with the new digests
  for `approved/images.yaml` (story A.2), but cannot open its pull request,
  and says so in the run.

Neither workflow merges. A pull request opened by a workflow does not start
`verify` by itself (its run waits for approval); both workflows start it on the
branch, and it reports on the pull request as the status `verify (dispatched)`.

## 3. Protect `main`

In Settings → Branches (or Rulesets), for `main`:

- Require a pull request, and review from Code Owners.
- Require the status check `verify`. It includes zizmor's audit of the
  workflows, so this also makes that audit required (`docs/hardened-actions.md`).
- Do **not** require the `image (...)` checks unless skipped checks are allowed:
  that workflow only runs when images, scripts or workflows change.
- Allow the Renovate bot to merge without review. ADR-002 rule 6 limits its
  automerge to UBI base-digest bumps.

Add `.github/CODEOWNERS` through a PR, with the factory team's handle:

```
/images/   @stakater/<factory-team>
/.github/  @stakater/<factory-team>
/scripts/  @stakater/<factory-team>
```

Recommended: Settings → Environments → create `publish` with required
reviewers. ⚠️ The workflow does not use an environment yet; say when you have
created one and the publish job will be put behind it.

## 4. Create the Partner Connect component

**Create new components as Red Hat-hosted (setup A).** That is the route that has
been seen to deliver an image to a customer. The choice is made when the
component is created and, as far as we know, cannot be changed afterwards. The
sign you got it right: the component's "Set up Preflight" page shows a
registry login. The pipeline reads it from Red Hat's API (step 6b).

In Red Hat Partner Connect, under the Stakater product the image ships with:

1. Add component → **Container image**.
2. Base image: **Red Hat Universal Base Image (UBI)**.
3. Distribution: **Red Hat Container Registry**.
4. Name it after the image, e.g. `opencost`. It will be published as
   `stakater/<name>`.

Copy the **component ID** from the component's URL or overview page. It is 24
hexadecimal characters. It is an identifier, not a secret.

## 5. Export questionnaire

Submit the export compliance questionnaire for the component. Several new
components can go in one submission (ADR-002 rule 5). Certification does not
complete without it.

## 6. Add the secrets

**One repository secret, however many images there are.** No secret is named
per image (ADR-002).

| Secret | Needed for | What it is |
|---|---|---|
| `RH_PYXIS_TOKEN` | every component | Partner Connect (Pyxis) API key. Submits certification results, and reads each component's registry login |

### 6a. `RH_PYXIS_TOKEN` — once

Partner Connect → account → API keys → generate. ⚠️ Page name from memory.

One key covers every component: the key belongs to a Partner Connect account,
and the component is chosen by the ID the pipeline passes to preflight.

**Create it from a dedicated Stakater certification account, not a personal
one.** The key is tied to the user who creates it. If that person's account
changes, or the key is revoked, every publish fails at "Submit to Red Hat".

**Rotation.** Generate a new key from the same account, run
`gh secret set RH_PYXIS_TOKEN` again, re-run the failed publish. Nothing in the
repository changes. Record who holds the account and when the key was last
rotated wherever the team keeps its runbooks.

### 6b. Check the component's registry login

Red Hat's API gives each component's registry username and password for the
key above (ADR-002 rev 21), so there is nothing to copy. Check a new component
before its ID is merged: GitHub → Actions → **`rh-login-check`** → Run workflow
→ the image name and its component ID. It logs in to Red Hat's registry, logs
out, and pushes nothing.

Until 2026-12-16 each key was stored by hand, in an environment `rh-<image>`.
Red Hat stopped accepting those that day (SA-10394); nothing reads them now,
and a person may delete the environments.

`pyxis-probe` (Actions → Run workflow → the image name) shows a component's
settings as Red Hat has them: name, status, base type and repository name. It
is the quickest way to check that a new component was created correctly.

### Where they go

GitHub → `stakater/hardened-images` → Settings → Secrets and variables →
Actions → **Repository secrets** → New repository secret, for
`RH_PYXIS_TOKEN`. Not a Dependabot secret, not a variable.

Or from a terminal. It prompts for the value, so it never appears in
your shell history:

```
gh secret set RH_PYXIS_TOKEN  --repo stakater/hardened-images
```

Check they exist (this lists names only):

```
gh secret list --repo stakater/hardened-images
```

## 7. Set the component ID and merge

Open a PR that changes one line in `images/<name>/image.yaml`:

```yaml
redhat:
  componentId: "<the 24-hex component ID>"
```

`make verify` checks the format. An image that will never go to Red Hat
carries `none: "<reason>"` under `redhat:` instead of a component ID (traefik:
it cannot pass the OpenShift run that promotion needs); it is published to
GHCR only. The PR's CI run still publishes nothing. When
the PR is merged, the `publish` workflow runs for that image: it stages to
GHCR, and if the secrets from step 6 exist it also publishes to Red Hat.

## 8. Check the publish run

In GitHub → Actions → `publish`, the run's summary shows the tag
(`<upstream-version>-1` the first time) and the digest reference.

| It fails at | Likely cause |
|---|---|
| "Log in to Red Hat's partner registry" | The step says which: Red Hat's API refused the key or has no login for the component, or the registry refused the login. Run `rh-login-check` to try it alone |
| "Promote the staged digest to Red Hat" | The robot account cannot push, the tag already exists there **with another digest** (never overwritten), Red Hat's registry could not be read, or the digest changed in transit. A tag that already holds the staged digest is not a failure: the step says "already promoted: resuming" |
| "Release number" | GHCR refused to list the staging repository's tags |
| "Sign and attest the Red Hat image" | The job lacks `id-token: write`, or Sigstore did not answer four times in a row. Re-run the failed job: it resumes |
| "Submit to Red Hat for certification" | `RH_PYXIS_TOKEN` is missing, revoked or wrong, the component ID is wrong, or the image failed a certification check (the log names it) |

A failed run can be re-run. What a re-run does depends on the job:

- **The build job** ("images/<name>") after a successful push to GHCR takes
  the next release number. The tag the failed attempt pushed stays on GHCR,
  unsigned; nothing refers to it, and it is never deleted.
- **The "to Red Hat" job** resumes the same release. It gets the tag and the
  staged digest from the build job, which is not run again. If the tag is
  already at Red Hat with that digest, `scripts/promote-image.sh` carries on
  to signing and submission; if it holds any other digest the job fails and
  writes nothing. Signing and attesting again adds a second signature and a
  second copy of each attestation to the digest, which changes nothing a
  consumer verifies. Submitting again is what preflight is written for: it
  finds the image Red Hat already has and adds test results to it.
  ⚠️ Read in preflight 1.23.0's source (`internal/pyxis/submit.go`), not
  yet seen on a real second submission.

Resume within 14 days: after that the build job's evidence artifact, which
the "to Red Hat" job attests, has expired.

GitHub re-runs a job with **the workflow and the scripts of the run's own
commit**, not `main`'s. A run of a commit that has no `promote-image.sh`
(before the fix of 2026-12-11) cannot resume: its "to Red Hat" job stops at
"the tag already exists". Finish such a release with a new one: Actions →
`publish` → Run workflow, with the image, which builds the next release
number. The tag left at Red Hat stays, unsigned and not submitted. It is
never deleted.

Then in Partner Connect: the component's Images tab should show the image, its
certification test results, and a health grade. Publish it there if it is not
set to publish automatically.

## 9. Verify from outside CI

On your own machine, with `cosign` and `gh` installed, run the commands in the
README's "Verify (customers)" section against the **public** pull spec
(`registry.connect.redhat.com/stakater/<name>@sha256:<digest>`).

Record in the PR or an issue, for each command: passed or failed, and the
output if it failed. This answers ADR-008 open question 1 (are signatures
reachable from the public registry?). Whatever the answer, it is then written
into ADR-008 and the README.

After that, the consuming product pins the digest in its CSV `relatedImages`
(story P.3).

## 10. Slack notifications

The publish workflow can post a message to a Slack channel each time a release
is published and signed (story N.1). It needs one secret.

1. In Slack: create an **incoming webhook** for the channel (Slack → Apps →
   Incoming Webhooks → Add to Slack, pick the channel). It gives an address
   that starts with `https://hooks.slack.com/services/`.
2. In GitHub: Settings → Secrets and variables → Actions → New repository
   secret, name `SLACK_WEBHOOK_URL`, value that address. Treat it like a
   password: whoever has it can post to the channel.

Until the secret exists, each publish run has a notice saying Slack was not
told, and the release is unaffected. To see the message without sending it:
`scripts/notify-slack.sh --print <image> <tag> <repository@sha256:digest>`.

**The daily test report (story N.2).** The daily re-test (`retest.yaml`) ends
with one message to the same webhook: green, or red with one line per image and
platform that failed, its stage, issue and log, and a link to the site's
`daily.html`. To have a red report mention people, add a repository
**variable** (Settings → Secrets and variables → Actions → Variables), name
`SLACK_FAILURE_MENTION`, value a Slack mention such as `<!subteam^S0123ABCD>`
(a user group's ID) or `<!here>`. It is not a secret. Without it, a red report
mentions nobody. To see the message: `scripts/daily-report.sh --print <records-dir> <image>...`.

**New upstream versions.** No code is needed for "a new version was detected":
Renovate opens a pull request labelled `upstream-bump`. With the GitHub app for
Slack installed, in the channel:

```
/github subscribe stakater/hardened-images pulls +label:"upstream-bump"
```

⚠️ Renovate has not opened a pull request on this repository yet (step 2).

## 11. The advisory reviewer (story Q.1, gate 8)

Workflow `advisory-review` runs `scripts/advisory-review.sh` on every pull
request from this repository: a model reviews the diff against `CLAUDE.md` and
posts one comment, updated on each push. It never fails a run. Until both of
these exist it says "not configured" and does nothing else:

1. An API key for an OpenAI-compatible chat completions API: OpenRouter by
   default (`AI_REVIEW_API_URL` in the workflow changes the provider). Create it
   at the provider, with a spending limit.
2. `gh secret set AI_REVIEW_API_KEY` and paste it at the prompt (never into a
   file, a commit or a chat).
3. `gh variable set AI_REVIEW_MODEL --body '<the provider's model id>'`: the
   owner's choice of model; changing it needs no code change.

Forks get no secret and no review (the job runs only when the pull request's
branch is in this repository).

## 12. The OpenShift test cluster reads private images (story DS.3)

Once the factory's packages are private, the OpenShift test cluster pulls
published images (`smoke-openshift.sh`, the daily re-test, the upgrade test's
previous release) only with a GHCR login. CI's own jobs already log in with
the workflow token, the daily OpenShift re-test on the self-hosted runner
included (SA-10986: it reads the tags and pulls on the runner); that login
is the job's, and ends with it. The pods the test starts are pulled by the
cluster's nodes, which need a login of their own, before the switch:

1. A read-only credential for `ghcr.io/stakater/ubi/*`: a fine-grained token
   or a machine user with `read:packages` only, owned by the factory owner.
   ⚠️ Which kind of credential GitHub accepts for reading an organisation's
   private packages from outside Actions: check GitHub's packages docs.
2. Add it to the cluster's global pull secret (`openshift-config/pull-secret`,
   key `ghcr.io`), the cluster's documented way to give every node a
   registry login (`oc set data secret/pull-secret -n openshift-config
   --from-file=.dockerconfigjson=<merged file>`). The nodes roll out the change.
3. Check: a pod in a scratch project runs a private factory image by digest.

Without it, every OpenShift test of a private image fails to pull (as on
2026-12-20, when Red Hat's signature server failed every pull of the test's
init image).

## 13. The build runners (story DX.5 step 3, ADR-007 rev 7)

The factory's own runners for pull-request builds and tests run as ephemeral
pods on the OpenShift test cluster. They are defined in the organisation's
runner configuration, outside this repository, by its owners.
`docs/planning/dx5-runners-openshift.md`, "What the runner configuration must
provide", lists what to set there, and who does each step: the organisation
admin, the cluster's owners and the owner. This repository holds the runner
image (`tools/build-runner`), the label and maximum
(`.github/build-runners.yaml`) and the pilot (`runner-pilot.yaml`).

## For the next image

Steps 4, 5, 6b and 7 to 9 again. The API key is already there. Steps 4 and 5 can start as soon
as the image is admitted; they do not depend on its PR.
