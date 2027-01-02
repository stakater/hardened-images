# First-time setup and first publish

What a person has to do, in order, to take the factory from "builds on pull
requests" to "publishes signed, tested images". Most steps are once per
repository.

No image goes to Red Hat (ADR-002 revision 27, owner 2026-12-28, story DS.5):
there is no Partner Connect component, export questionnaire or Red Hat secret
per image any more. Step 4 says what the owner removes.

Nothing here can be done by an agent: it needs repository admin rights, a
Partner Connect login, or a credential.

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
| 4 | Once, after DS.5 merges: remove the images' components in Partner Connect; decide on `RH_PYXIS_TOKEN` | Factory owner | Red Hat Partner Connect, GitHub | once |
| 8 | Check the publish run | Factory team | GitHub | publish |
| 9 | Verify from outside CI, record the result | Factory team | Your own machine | first publish |
| 10 | Add the Slack webhook `SLACK_WEBHOOK_URL`; optionally the variable `SLACK_FAILURE_MENTION` (daily report) and subscribe the channel to `upstream-bump` pull requests | Slack admin, repo admin | Slack, GitHub | repo |
| 11 | Turn on the advisory reviewer: the secret `AI_REVIEW_API_KEY` and the variable `AI_REVIEW_MODEL` | Factory owner, repo admin | the provider (OpenRouter by default), GitHub | repo |
| 12 | Before the packages go private: give the OpenShift test cluster a GHCR read login (story DS.3) | Cluster owner, factory owner | GitHub, the OpenShift test cluster | repo |

Steps 5 to 7 are retired (ADR-002 revision 27); their numbers are kept so
the later steps keep theirs.

## 1. Merge the pipeline

The publish workflow must be on `main` before anything else matters. Merging it
publishes nothing: an image is published by a merge that touches it, or by
hand (step 1a).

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

## 4. Red Hat Partner Connect: retired (story DS.5)

No image is distributed, listed or certified through Red Hat (ADR-002
revision 27, owner 2026-12-28). Once, by the owner, after DS.5's
implementation merges (before it, a publish of an image whose component is
gone fails its `to Red Hat` job):

1. **Remove the images' components** in Partner Connect (59 had one on
   2026-12-28). This repository never calls Red Hat to remove anything.
2. **`RH_PYXIS_TOKEN`**: no workflow reads it. Delete the repository secret
   (`gh secret delete RH_PYXIS_TOKEN --repo stakater/hardened-images`) and
   revoke the API key in Partner Connect, unless the product's own
   certification uses the same key; then delete only the secret here.
3. **The `rh-<image>` GitHub environments** (unused since 2026-12-16) may be
   deleted.
4. **The export questionnaire** no longer applies to images.

Steps 5 to 7 (export questionnaire, Red Hat secrets, component ID) are
retired with it. Their old text is in this file's history and in
`docs/adr/archive/ADR-002-certified-ubi-rebuilds.v26.md`.

## 8. Check the publish run

In GitHub → Actions → `publish`, the run's summary shows the tag
(`<upstream-version>-1` the first time) and the digest reference.

| It fails at | Likely cause |
|---|---|
| "Release number" | GHCR refused to list the staging repository's tags |
| "Sign and attest" (release job) | The job lacks `id-token: write`, or Sigstore did not answer four times in a row. Re-run the failed job: it resumes on the same digest |
| "Smoke test on OpenShift" | The release failed level 2; the log names the stage. The release stays published; the image's issue and the daily re-test follow it |
| "Attest the OpenShift test result" (OpenShift result job) | Sigstore did not answer, or the OpenShift evidence artifact expired (14 days). Re-run the failed job |

A failed run can be re-run. What a re-run does depends on the job:

- **The build job** ("images/<name>") after a successful push to GHCR takes
  the next release number. The tag the failed attempt pushed stays on GHCR,
  unsigned; nothing refers to it, and it is never deleted.
- **The release job** resumes the same digest: it signs, attests and only
  then tags; a tag that already holds the digest is "already promoted:
  resuming" (`scripts/promote-image.sh`).
- **The OpenShift result job** attests the same OpenShift run again;
  attesting twice adds a second copy, which changes nothing a consumer
  verifies.

Resume within 14 days: after that the evidence artifacts have expired.

## 9. Verify from outside CI

On your own machine, with `cosign` and `gh` installed, run the commands in the
README's "Verify (customers)" section against the GHCR pull spec
(`ghcr.io/stakater/ubi/<name>@sha256:<digest>`; log in first if the package
is private).

Record in the PR or an issue, for each command: passed or failed, and the
output if it failed. This answers ADR-008 open question 1 (are signatures
reachable from where customers pull?). Whatever the answer, it is then written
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

## 14. Making a package public (ADR-002 rev 29)

Only for an image whose `image.yaml` declares `staging.visibility: public`
with the owner's `staging.public` record (check-image rule 45), once that
pull request has merged. The organisation does not allow public packages
("Setting is disabled by organization administrators"), and no workflow can
change a package's visibility, so a person does it, each time:

1. An organisation owner: Organization settings → Packages → Package
   creation → allow **Public**
   (https://github.com/organizations/stakater/settings/packages).
2. The package (`ghcr.io/stakater/ubi/<name>`, and its copy under any other
   path it is published to, e.g. `ghcr.io/stakater/hardened/images/<name>`
   once story DS.6 moves the path: a new package starts private): Package
   settings → Change visibility → **Public**.
3. Back in the organisation's package settings: disallow **Public** again, so
   no other package is created public.
4. Check from a machine with no login, by digest:

   ```sh
   p=stakater/ubi/<name>
   t=$(curl -s "https://ghcr.io/token?scope=repository:$p:pull" | jq -r .token)
   curl -s -o /dev/null -w '%{http_code}\n' -H "Authorization: Bearer $t" \
     -H 'Accept: application/vnd.oci.image.index.v1+json' \
     "https://ghcr.io/v2/$p/manifests/sha256:<digest>"   # 200
   ```

   `scripts/assert-visibility.sh` then passes it as declared on every publish;
   until the flip it warns that the package is still private.

Done for opencost on 2027-01-02 (anonymous pull checked the same day).

## For the next image

Merge its pull request; step 8 for the first publish. Nothing is needed at
Red Hat (ADR-002 revision 27).
