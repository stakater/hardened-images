# T.3 — every image is tested in the charts that deploy it, in every pipeline

Story: `docs/roadmap.md` T.3, 👍 approved by the owner on 2026-12-19 ("approve
H.2 and T.3 stories"). Driver: the owner's ask of 2026-12-19 ("increase our
depth of tests so we ensure the images we build are working properly, and
ensure they work with the helm charts we use, and they are tested in pipelines
as well"); SA-9847 (T.2 step 3, never started), which this absorbs.

## Why (one paragraph)

An image can pass all of its own tests and still fail in the chart that deploys
it. It happened three times recently:
- openbao-helm called `/usr/local/bin/docker-entrypoint.sh`, which our image
  lacked (SA-10156);
- a chart's test values pinned only an image tag, which named no image once the
  repository changed (catalog#5543);
- the parity check missed ko's absolute paths and hid a real gap (SA-10429).

Today 40 images deploy for the smoke test through their own `smoke/deploy.sh`,
seven of which install upstream's chart. But no image *declares* which charts
deploy it, no chart's own `helm test` runs, no chart upgrade is tested, and a
customer's way of using an image (a rate limiter's Lua script against Valkey) is
never tested at all.

## Governing constraints

- ADR-010 (proving an image works): a functional test with a control; the
  do-nothing stand-in must fail; re-runnable; no route to the internet;
  restricted pod security, or a declared profile (decision 12). T.3 is
  ADR-010 revision 6: what "tested" covers.
- ADR-007 rev 6: the OpenShift test cluster outlives runs. A chart's
  cluster-scoped objects are claimed and removed (`crd-groups.txt`,
  `delete_run_objects`), and the leftovers check stays.
- ADR-003 / ADR-004: a chart is an input, pinned by version **and digest**, like
  every tool. No chart is fetched by tag alone, and none from an unpinned URL.
- CLAUDE.md: one step, one script; a check that cannot run fails; bash 3.2 and
  5; a new rule starts as a failing case in `tests/run.sh`.
- This repository is public. The product's own wrapper charts are private, so
  they're tested where they live (the catalog's chart install tests). The
  factory tests upstream's public charts, and links to the product's tests
  (below).

## Prior art

- helm/chart-testing `ct install` / `ct upgrade`: install a chart, run
  `helm test`, upgrade from the previous version.
- Chainguard: "the accepted Helm chart" each image is tested with
  (`docs/references.md` §10).
- The catalog's chart install tests (SA-10145): install, run the bats tests
  twice, upgrade from `main`'s chart, with no route to the internet. This is
  the model for the product side.
- The factory's own `smoke/deploy.sh` for crossplane, cert-manager and
  grafana-operator: upstream's chart from the pinned source, with the image
  overridden.

## Design

### 1. Each image declares its charts (`image.yaml`, rule 36)

```yaml
charts:
  - name: openbao                     # a label, unique in the image
    chart: oci://quay.io/openbao/charts/openbao   # or https://… repo + name, or source: <path in the pinned upstream source>
    version: 0.30.8
    digest: sha256:…                  # of the chart archive; required unless source:
    image:                            # how the chart is told to use the image under test
      repository: server.image.repository   # values paths; or reference: <path> for a full ref
      tag: server.image.tag
    values: charts/openbao.values.yaml   # optional, in the image's directory: restricted, offline settings
    helmTest: true                    # the chart ships helm tests: run them
    upgradeFrom: 0.30.6               # optional: the chart version to upgrade from
    upgradeFromDigest: sha256:…       # its archive's digest; required with upgradeFrom for a remote chart
    testPod: "{release}-0"            # optional: the pod the functional test talks to
chartsWaiver:                         # instead of charts:, when none applies yet
  reason: "…"
  until: 2027-01-31                   # at most 30 days ahead, like test.functionalWaiver
```

**Rule 36** (`scripts/check-image.sh`), red first in `tests/run.sh`:
- an image has `charts` or a `chartsWaiver`, never neither;
- each chart is pinned (version, plus digest for a remote chart);
- `image.*` names a values path;
- a waiver's date is at most 30 days ahead, and the rule fails once it has
  passed.

The rule lands with **every existing image waived** to a date, so that `main`
stays green. Each image then moves to `charts:` in its own pull request (§6).

### 2. `scripts/chart-test.sh <image-ref> images/<name> [<chart name>]`

It reuses `scripts/smoke-test.sh`'s machinery, not a copy. The shared
functions (namespace, no-internet policy, leftovers, CRD guard, stand-in) move
to `scripts/smoke-lib.sh` if needed, by a refactor with no behaviour change,
proven by the existing tests. For each declared chart:
1. Fetch it, pinned (`helm pull --version`, checking the digest), or take it
   from the pinned source. Fail on any mismatch.
2. Install it into a fresh namespace, under restricted pod security with no
   route to the internet, with `values` and the image overrides set to the
   image under test. Every pod the chart makes gets the no-internet label and
   init container (`helm template` → patch → apply, as the cert-manager
   deploy does). A chart that takes the image as repository and tag renders
   `<name>:<tag>@<digest>`, so a digest-only reference (the published image
   on OpenShift) is tested as `<name>:latest@<digest>`: the digest decides what
   is pulled, and the smoke test looks for, and swaps, the string the pods run
   (`chart_tagged_ref`, `scripts/lib.sh`; issue #542, 2026-12-20).
3. Wait until Ready, and require that every pod of the chart that should run
   the image under test does (no fallback to upstream's image).
4. Run `helm test` if `helmTest: true`.
5. Run the image's `functional/test.sh` against this install, with
   `TEST_NAMESPACE` and the chart's release name.
6. **Upgrade**, if `upgradeFrom` is set: install that chart version with our
   previous published release (from the approved list, `approved.sh newest`),
   write data through the functional test's setup, then `helm upgrade` to this
   chart and this image, and run the functional test again (data kept).
7. **Control:** the same install with the do-nothing stand-in as the image
   must fail at step 3, 4 or 5. Otherwise the chart test proves the chart, not
   the image.
8. Uninstall; fail on any leftover outside what the image declares.

It prints `ok`/`FAIL` lines in the factory's format, and its evidence goes into
the test-result attestation (`scripts/test-result.sh`), so "tested in chart X
version Y" is signed per release.

### 3. Consumer contract tests (`images/<name>/contracts/<consumer>/test.sh`)

A product or customer's own use of an image, handed over and kept here. The
first one: a rate limiter's Lua script against Valkey, with its key pattern and
expected counts. Each contract:
- runs after the functional test, against the same install;
- has its own control (fails on the stand-in);
- is named by consumer **without naming a customer** (public repository);
- blocks the release when it fails, so a consumer's use is never broken
  silently.

### 4. Where it runs

| Pipeline | What |
|---|---|
| Pull request (`build-certify.yaml`, kind) | Every declared chart, after the smoke test, for the images `pr-images.sh` selects. A change under `charts/` or `contracts/` selects the image |
| Before promotion to Red Hat (OpenShift, level 2) | The same, on the published digest (`smoke-openshift.sh` gains the chart step) |
| Daily (`retest.yaml` and its OpenShift job) | The same, on the newest published release, so a chart change or a cluster change shows up the next morning |
| The product's wrapper charts | In the catalog, by its own chart install tests: they install the wrapper chart with the approved digest. The approved-list PR that a publish opens is the link (a Renovate bump in the catalog follows it) |

### 5. Renovate

Each `charts[].version` + `digest` gets a Renovate rule (helm and OCI
datasources), grouped with the image's own upstream bump where the chart's
`appVersion` follows the image.

### 6. Rollout, in this order

1. Rule 36 with every image waived (one PR).
2. `chart-test.sh`, the control, the attestation field and the tests in
   `tests/run.sh` (one PR).
3. **First images:** openbao (openbao-helm, the SA-10156 case, with
   `upgradeFrom`), grafana-operator (its chart, already used by its smoke test)
   and valkey (with the first contract test). One PR each.
4. Then the seven images whose `deploy.sh` already uses upstream's chart, and
   the charts T.2 step 3 named: prometheus, dex, opencost, kube-state-metrics,
   netbird, pushgateway, cloudnative-pg, cert-manager.
5. The rest, by product priority, each waiver ending as its image moves.

## Checks (red first)

- `tests/run.sh`: rule 36's cases (missing, unpinned, no values path, waiver
  too long or expired) fail before the rule exists.
- `chart-test.sh` against fixtures: a chart that doesn't use the image under
  test fails; the stand-in fails; a leftover fails; a digest mismatch fails.
- The first image's PR shows the chart test failing on a broken image (the
  OpenBao image without the start script, SA-10156, reproduces it) and
  passing on the real one.

## Human steps and outward-facing actions

- Merging each PR (merge publishes only for image changes; rule and script PRs
  publish nothing).
- Contract tests handed over by a product or customer: a person agrees with
  them what the test checks, and that it may be kept in a public repository
  with no customer named.

## Out of scope

- Testing the product's private wrapper charts in this public repository: the
  catalog does that (§4).
- Charts for images no product deploys with a chart: a dated `chartsWaiver`
  with the reason, reviewed like any waiver.

## Done means

- Rule 36 on `main`; every image declares `charts:` or carries a dated waiver.
- `chart-test.sh` runs on pull requests, before promotion and daily, with the
  control failing as it should.
- openbao, grafana-operator and valkey pass in their charts on kind and
  OpenShift, and valkey has its first contract test.
- ADR-010 revision 6, `docs/testing.md`, `CLAUDE.md` (Testing table and
  Layout) and the README updated; SA-9847 closed into T.3.
