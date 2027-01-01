# DS.6 (charts) — publishing the charts the factory writes, at `hardened/charts/<name>`

Story: `docs/roadmap.md` DS.6 (👍 approved by the owner 2026-12-29), its
acceptance line "The first chart publishes to
`ghcr.io/stakater/hardened/charts/<name>`". Driver: the owner, 2027-01-01:
"build DS.6 chart publishing now". Decision: ADR-013 (the address), ADR-012
revision 6 (what a chart we write is, rules 35 to 43). Jira SA-11076. This
plan covers the **chart half** of DS.6. The image half (steps 2 to 5 of
`docs/planning/ds6-artifact-addresses.md`: the readers of both addresses, the
image cutover, the ADR revisions) is left for later and is not changed here.

## Why (one paragraph)

The factory writes charts (`charts/harbor`, `charts/redis`, and
`charts/harbor-config` in PR #1007), tests them in every pull request, and
cannot publish any of them: no script packages a chart, no workflow pushes one,
and nothing signs one. ADR-012 rule 25 says a chart we write is published like
an image, private, and C.3 step 11 and C.4 step 7 both end in "the merge
publishes". Harbor is the chart Stakater's own registry (DS.1) will be
installed from, so it is the first that needs a release customers and products
can pin by version and digest. Building the pipeline now, before the first
chart is ready, means a chart's first publish is one ledger change, reviewed,
and not a pipeline change made in a hurry.

## Governing constraints

- **ADR-013 decisions 1, 2, 8:** a chart is at `ghcr.io/stakater/hardened/charts/<name>`,
  `<name>` the directory's name; private. Nothing under `hardened-charts/`.
- **ADR-002 rule 3 (rev 17), ADR-012 rule 37:** pushed by digest, signed and
  attested, tagged last; a published version is never re-pushed, moved or
  removed. A chart's source is this repository at the merge commit; the
  package's digest is what is signed.
- **ADR-012 rule 40:** a chart we write has its own SemVer version, from
  `0.1.0`; a change is released as a new version.
- **ADR-012 rules 42, 43, 47:** nothing is published before its tests pass,
  before its name is checked against the software's trademark policy, and (Redis)
  before the nightly failover suite has passed. These are preconditions a person
  judges, per chart.
- **ADR-012 rule 22 (revision 1, kept by rule 25):** signed with cosign keyless,
  build provenance, a test-result attestation; approved like an image in
  `approved/charts.yaml`. See design decision 7 for what this step does about
  the list.
- **ADR-008 / invariant 8:** claims match evidence. The test-result
  attestation lists only what the publishing run ran.
- **CLAUDE.md:** one step, one script; workflows only call scripts and use only
  `stakater/actions` by SHA; merging to `main` publishes; never delete a tag or
  package; red before green; a check that cannot run fails.

## Prior art

`docs/references.md` §46 (added with this plan):

- Helm's OCI support: `helm push` names the repository after the chart and the
  tag after its version; the config and content media types; `helm pull` /
  `install oci://… --version`; pinning by digest.
- Sigstore's cosign: "Cosign can sign anything in a registry … Helm Charts",
  signed and verified by digest.
- §41 (CloudNativePG, Jetstack): charts under a `charts/` path beside images.
- This repository: `push-image.sh` (a manifest pushed by digest with crane),
  `promote-image.sh` (the tag last, resumable, never overwritten),
  `assert-visibility.sh`, `cosign-retry.sh`, `stakater/actions/attest`.

Gap (ours): packaging with Helm and pushing Helm's own artifact to a
throwaway registry, then copying it by digest with no tag. Helm has no
"push without a tag"; the copy keeps Helm's bytes unchanged (checked by digest).

## Design

### 1. Which charts a merge publishes

- A chart is **publishable** when its ledger `charts/<name>/chart.yaml` has
  `source: stakater` and a `publish:` block, written by a person when the chart
  is ready (rules 42, 43, 47):

  ```yaml
  publish:
    decided: 2027-01-05          # the day a person decided the chart may be published
    by: Rasheed Amir             # who decided (the owner, or whom the owner named)
    trademark:                   # rule 43, recorded before the first publish
      policy: https://…          # the policy's address
      read: 2027-01-05
      finding: "…"               # what it allows for this name
  ```

  `check-chart.sh` checks the block's form when it is there (all four fields,
  dates as dates, the policy an `https://` address). An agent never writes
  `publish:` the owner has not decided, as with `admission.*` in `image.yaml`.
- `scripts/changed-charts.sh <before> <after>` (the function
  `publishing_charts` in `scripts/change-kind-lib.sh`, beside
  `publishing_images`) lists, as a JSON array of `charts/<name>`, the
  publishable charts at `<after>` whose `chart/` changed, or whose ledger
  gained `publish:` (the first-publish merge). An all-zero `<before>` lists
  every publishable chart. A change to the ledger's other fields or to
  `tests/` publishes nothing: neither is in the package.
- A chart that is not publishable is never listed, whatever changed.

### 2. The version and the tag

The tag is the chart's `version` from `chart/Chart.yaml`, exactly (rule 40),
and `Chart.yaml`'s `name` must equal the directory name: Helm names the
repository after the chart, and ADR-013 after the directory.

ADR-014's `<upstream-version>-<release>` is **not** used for a chart we write,
on purpose: rule 40 replaced the `-<n>` counter for this case; the chart's
content is ours, so its version is already the release; and a `-N` suffix is a
SemVer pre-release, which Helm leaves out of ranges and of "latest" unless the
user passes `--devel`. The cost: a merged change to `chart/` of a publishable
chart without a version bump finds the tag taken, and the publish run **fails**,
loudly, and writes nothing. A pull-request check that catches it before merge is
a follow-up (ticket below).

### 3. `scripts/publish-chart.sh <charts/name>` — package and push by digest

```
publish-chart.sh charts/<name>
  stdout: ghcr.io/stakater/hardened/charts/<name>@sha256:<digest>
          and, on a second line, version=<version>
```

1. Refuse unless the chart is publishable (design 1) and `Chart.yaml`'s name is
   the directory's.
2. `assert-tag-free.sh <repo> <version>`: a taken version fails (design 2).
3. `helm package` (the pinned `HELM_IMAGE`) from the checkout.
4. `helm push` to a registry of the run's own (`REGISTRY_IMAGE`, the
   rehearsal's `start_registry`), read the digest, `crane pull --format=oci`
   that digest into a layout, then `crane push <layout> <repo>@<digest>`:
   the push to GHCR is by digest, with TLS, and writes no tag. `--insecure` is
   used only against the run's own registry. The destination must then hold
   exactly that digest.
5. `assert-visibility.sh <repo> private` after the push: a new package takes
   the organisation's default visibility, and one more open than private fails
   the run before anything is signed or tagged.

The repository is `${HARDENED_CHARTS:-ghcr.io/stakater/hardened/charts}/<name>`,
one variable in `scripts/lib.sh`, so no other script spells it.

### 4. Sign, attest, then tag

- `scripts/sign-chart.sh <repo@digest> <test-result.json>`: `cosign sign`,
  then `cosign attest --type https://in-toto.io/attestation/test-result/v0.1`,
  each through `cosign-retry.sh`; by digest only.
- The test result is written by `scripts/chart-test-result.sh <charts/name> <check log> <run url>`
  from the log of the check the publishing job itself runs: `scripts/check-chart.sh charts/<name>` (the
  chart's static and unit levels: helm lint per scenario, kubeconform, the
  image list both ways and approved, the pod rules, helm-unittest, the scripts'
  bats tests). `passedTests` names that check; `configuration` names the
  ledger and `Chart.yaml` with their sha256; `url` the run. The cluster tests
  (the chart test on kind and OpenShift) ran on the pull request and are **not**
  claimed in this attestation (invariant 8); attaching the OpenShift run of the
  published digest is the daily re-test's follow-up (below).
- No SBOM is attached: a chart holds templates, not packages; what runs are the
  images it names by digest (the `helm.sh/images` annotation, rule 7), each
  with its own SBOMs.
- Build provenance: `stakater/actions/attest` on the chart digest, as images.
- The tag last: `promote-image.sh <repo@digest> <repo> <version>` (free → tag;
  already this digest → resume; anything else → refuse). Nothing else is
  tagged.

### 5. The workflow: `.github/workflows/publish-charts.yaml`

A workflow of its own, not a job in `publish.yaml`: nothing is shared with
the image build, its trigger paths differ (`charts/**`), and PR #927 (DS.5)
rewrites `publish.yaml`. Jobs:

- `changed` (no credentials): `changed-charts.sh "$BEFORE" "$AFTER"`; or, by
  hand (`workflow_dispatch`, input `chart`), that one chart, validated as a
  slug with a ledger, and still refused unless publishable.
- `publish` (matrix over charts; `packages: write`, `id-token: write`,
  `attestations: write`; concurrency one per chart, queued): check-chart →
  publish-chart → test result → sign-chart → attest provenance → promote. The
  run summary names the chart, version and digest.

Permissions are read-only at the top; `packages: write` appears only in the
publish job.

### 6. The catalogue site

`scripts/site-data.sh` adds `published: [<version>, …]` to each chart entry,
newest first, from `list-tags.sh` of the chart's repository (only SemVer
tags; cosign's `sha256-…` tags are left out), and `[]` offline or before the
first publish. No address and no digest: a chart is private (rule 25), and the
existing guard (`ghcr.io|oci://|sha256:` in the charts' data fails the run)
stays. `site/app.js` shows "Published: 0.1.0" or "Not published yet".

### 7. The approved list

*Answered 2027-01-01 (owner: "build approved/charts.yaml"): ADR-011
revision 3. `approved/charts.yaml` holds each published chart's digests;
`publish-charts.yaml`'s `approve` job adds them with
`approved-add.sh --chart` through `approved-pr.sh`, on the images' rolling
`auto/approved` pull request. The text below is the plan as first written.*

ADR-012 rule 22 (revision 1, kept by rule 25) names `approved/charts.yaml`.
ADR-011 revision 1, the one in force, lists images only; revision 2
(proposed) lists upstream charts only, and how Stakater's own artifacts are
approved is its open question 8, the owner's. This step writes **no** approved
entry for a chart, and that is recorded as the gap it is: before the first
chart is made publishable, either `approved/charts.yaml` and its rolling pull
request are built, or ADR-012 is revised to say a chart we write needs none
(a decision for the owner; ticket below).

### Not changing

`publish.yaml`, `build-certify.yaml` and every image script; `sign-image.sh`
(images keep SBOMs it requires); where images publish (`ubi/`, until step 3 of
the image plan); the valkey wrapper chart (below).

## Checks (red first)

All in `tests/run.sh`, section `publish-chart.sh`, before the scripts:

- `changed-charts.sh`, in a throwaway git repository: a change to `chart/` of a
  publishable chart lists it; the same change without `publish:` lists nothing;
  a change to `tests/` or the ledger's other fields lists nothing; adding
  `publish:` lists it; all-zero `<before>` lists every publishable chart and
  no other; a deleted chart is not listed; a wrapper (no `source: stakater`) is
  never listed.
- `publish-chart.sh` with stubbed engine (helm, crane), as the promote-image
  tests stub crane: refuses a chart with no `publish:`; refuses a `Chart.yaml`
  name that is not the directory's; refuses when the version's tag is taken
  (and pushes nothing); when the tags cannot be listed it fails; pushes to
  `…/hardened/charts/<name>@sha256:…` with no tag, and never uses
  `--insecure` toward the destination; fails if the destination's digest is
  not the pushed one.
- `chart-test-result.sh`: PASSED with the check named only when its log ends in success; refuses a missing or failing log; `configuration` carries the ledger's and Chart.yaml's sha256.
- `sign-chart.sh`: refuses a reference that is not a digest; signs, then
  attests the test result, through `cosign-retry.sh`.
- `check-chart.sh`: a `publish:` block missing a field, with a date that is not
  a date, or a policy that is not `https://`, fails; a good one passes.
- The workflow: top-level permissions read-only; `packages: write` only in the
  publish job; the order check-chart → publish-chart → sign-chart → attest →
  promote-image; only `stakater/actions` by SHA (the existing check).
- `site-data.sh`: a chart's `published` lists its SemVer tags, not cosign's,
  and is `[]` offline; the data still names no address or digest.
- Every step: `make verify` green; the pull request's own checks green.

A local end-to-end run of the push path, by hand, before the scripts were
written (2027-01-01): `helm package charts/harbor/chart`, `helm push` to a
local `registry:3.1.2`, `crane pull --format=oci` by digest, `crane push` to a
second repository by digest: the same digest
(`sha256:3c034d0e…`, config `application/vnd.cncf.helm.config.v1+json`, the
`helm.sh/images` annotation kept), and no tag at the destination.

## Human steps and outward-facing actions

- **Making a chart publishable** (the `publish:` block, with the trademark
  reading of rule 43): a person, per chart, when its plan says it is ready
  (Harbor: C.4 step 7; Redis: C.3 step 11, after step 5's nightly suite). The
  merge of that change publishes the chart.
- Merging this story's pull requests (the merge of the implementation publishes
  nothing: no chart is publishable yet).
- Running `publish-charts.yaml` by hand for one chart, if a publish run failed
  after the push (it resumes: a re-run pushes again by digest and tags only
  after signing).

## Out of scope

- **The image half of DS.6** (`ds6-artifact-addresses.md` steps 2 to 5):
  readers of both addresses, the image cutover to `hardened/images/`, the
  approved list's addresses, ADR-002 and ADR-012 revisions naming ADR-013.
- **The valkey wrapper chart** (`charts/valkey`, ADR-012's second case): its
  package must include upstream's archive, fetched by URL and checked by sha256
  (rule 5), its version is revision 1 rule 21's `<upstream>-<n>`, and its
  `Chart.yaml` name (`stakater-valkey`) is not its directory's. Follow-up.
- **`approved/charts.yaml`** (design 7).
- **The OpenShift run of the published chart digest in the publishing run and
  the daily re-test** (C.3 step 11, C.4 step 7), and its signed result.
- A pull-request check that a change to a published chart bumps its version.

## Done means

- `publish-charts.yaml`, `changed-charts.sh`, `publish-chart.sh`,
  `chart-test-result.sh`, `sign-chart.sh`, the `publish:` rule in `check-chart.sh` and the site's
  `published` versions merged, their tests red first; `make verify` green.
- No chart published by that merge (none is publishable); the first chart's
  publish is its own ledger change, and its run is read: the digest, the tag,
  the signature and attestations.
- `README.md` (Status), `docs/testing.md` where it names what is attested,
  `CLAUDE.md`'s layout list and `docs/roadmap.md` DS.6 name the chart pipeline.
