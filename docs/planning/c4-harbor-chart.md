# C.4 — Harbor as a hardened, production-grade chart pair: `harbor` and `harbor-config`

Story: `docs/roadmap.md` C.4 (👍 approved by the owner 2026-12-30). Driver:
the owner, 2026-12-30: "won't we create hardened helm chart for harbor? like
we are doing for redis and valkey? etc. we should follow the same pattern!",
"if we need to write these tests then we should and shouldn't wait", and "we
are going to use this harbor as our registry for users to be able to get
fetch images for our products! so, its availability, design, etc. is going to
be very crucial and important". Jira SA-11101, epic SA-10535.

## Why (one paragraph)

The five Harbor images (core, jobservice, portal, registry, registryctl,
v2.16.0-1) are built, published, approved and pass on OpenShift, but only
inside a test deploy: `images/harbor-core/smoke/deploy.sh` renders upstream's
chart with test-only overrides, one replica of everything, no TLS, no
scanner, no metrics, and its database and cache as single pods. That proves
the images; it is not a registry anyone can run in production. Harbor is to
become `registry.stakater.io` (story DS.1), the registry customers pull every
Stakater product from, so its availability is the product's. This story makes
the chart a customer, or Stakater, installs, with production defaults, and
proves it under failure, over time and across an upgrade.

## Governing constraints

- ADR-012 revision 6: the wrapper case (rules for `kind: chart`, a ledger that
  records only what we change, the upstream pinned by version and SHA-256,
  images by approved digest, the pod rules of rule 10, the chart test of
  story T.3); charts are published private (revision 5).
- The internal handbook's ADR-0087 (proposed): the kinds and their names. A
  **wrapper** has exactly one product dependency and no templates of its own;
  a **config chart**, `<product>-config`, has no product dependency, and for a
  product run from its wrapper it carries what exists because the product
  exists (certificates, Route, bootstrap Job). Harbor is not run by an
  operator, so there is no `harbor-instance`.
- ADR-013: published at `ghcr.io/stakater/hardened/charts/<name>` once DS.6
  cuts over.
- ADR-010: every chart scenario is tested with a control; a test that passes
  on a do-nothing image proves nothing.
- ADR-011: every image the charts install is on the approved list.
- The internal handbook's ADR-0089: customers pull from the curated channel,
  by copy, unchanged; registry addresses in configuration, never in an
  artifact.
- CLAUDE.md: no network in a build; nothing from a registry we do not build
  for, in a published chart; red before green; one step, one script.

## Prior art

`docs/references.md` §42, read 2026-12-30:

- goharbor/harbor-helm, `docs/High Availability.md` at v1.20.0: most parts are
  stateless; scale `portal`, `core`, `jobservice`, `registry` to two or more;
  bring a highly available ingress, PostgreSQL and Redis (Harbor deploys
  neither in HA); store images on storage shared across nodes or on object
  storage, and then put job logs in the database (`jobservice.jobLoggers:
  database`); external Redis supports Sentinel (`redis.external.addr` as a
  list of Sentinels, `redis.external.sentinelMasterSet`); four databases are
  created by hand.
- goharbor/harbor-helm, `docs/Upgrade.md` at v1.20.0: back the database up
  first; the schema migrates on start and cannot be downgraded, so `helm
  rollback` is not supported; a chart-generated TLS certificate is replaced
  at upgrade.
- goharbor/harbor-helm `values.yaml` at v1.20.0: `podDisruptionBudget` and
  `topologySpreadConstraints` per part, `metrics.enabled` with an `exporter`,
  `trivy` as a part, `persistence.imageChartStorage.type` (`filesystem` by
  default; `s3` among others).
- C.2 (`charts/valkey`, the wrapper precedent) and C.3 (`charts/redis`, the
  nightly suite of `tests/e2e`, the Sentinel topology).

## Design

### The two charts

| | `charts/harbor` (wrapper) | `charts/harbor-config` (config chart) |
|---|---|---|
| Product dependency | `goharbor/harbor-helm` 1.20.0, pinned by SHA-256 | none |
| Own templates | none (`_helpers.tpl`, `NOTES.txt` only) | Route or Ingress, `Certificate`, CloudNativePG `Cluster` and its `ScheduledBackup`, the cache (a dependency on our `charts/redis` in Sentinel mode, a helper), the database bootstrap, the Harbor bootstrap Job |
| Installed | after `harbor-config`'s database and cache are up | first |

Splitting this way keeps the wrapper a pure upstream pin with our values,
which ADR-0087 requires, and keeps everything Stakater writes in one chart of
its own kind.

### `charts/harbor` values (what we change from upstream)

1. Every image is ours, by approved digest: core, jobservice, portal,
   registry, registryctl, trivy adapter (`harbor-scanner-trivy`), exporter.
   No nginx (exposure through Route or Ingress) and no internal database or
   Redis: `database.type: external`, `redis.type: external`.
1. No fixed UID, GID or fsGroup: the pods run as the arbitrary UID in group
   0, read-only root filesystem, no capabilities, `restricted-v2` (what the
   smoke test already proves for each image).
1. Replicas: 2 for core, registry, jobservice, portal, and the trivy adapter;
   a PodDisruptionBudget of `minAvailable: 1` each; topology spread across
   nodes (`kubernetes.io/hostname`, `whenUnsatisfiable: ScheduleAnyway` so a
   single-node test cluster still installs; `DoNotSchedule` in the `ha`
   scenario).
1. Images on object storage: `persistence.imageChartStorage.type: s3`, the
   bucket and credentials from a Secret; `jobservice.jobLoggers: [database]`.
   The registry part keeps no ReadWriteOnce volume.
1. `metrics.enabled: true`, with a ServiceMonitor optional.
1. `externalURL` required (schema): no default host.

### `charts/harbor-config`

1. **TLS:** an OpenShift Route (`reencrypt` to the core's TLS) when the
   cluster serves `route.openshift.io`, an Ingress otherwise; a cert-manager
   `Certificate` (our cert-manager images) for the host, or a given Secret.
1. **Database:** a CloudNativePG `Cluster` of 3 instances on our
   `postgresql-17`, with the barman-cloud plugin (our images) backing up to
   object storage; the four databases Harbor needs created by the cluster's
   bootstrap.
1. **Cache:** Redis Sentinel from our `charts/redis` (C.3), three Sentinels,
   a primary and two replicas. ⚠️ Open question 3: the cache's image.
1. **Bootstrap Job:** after Harbor is up, through Harbor's API: the projects,
   and one robot account per customer group with pull-only rights, from
   values; idempotent (a second run changes nothing); on our UBI minimal.

### Steps (one pull request each, in order)

1. **This plan, the story and §42** (docs only).
1. **Admit `harbor-scanner-trivy`** (goharbor/harbor-scanner-trivy, Apache-2.0,
   latest v0.40.1) and **`harbor-exporter`** (goharbor/harbor `src/cmd/exporter`,
   Apache-2.0, at v2.16.0), each by `/add-image`, each with its functional test
   (the adapter answers Harbor's scanner API and returns a report for a known
   image from a local Trivy database snapshot; the exporter serves Harbor's
   metrics from a running core).
1. **`charts/harbor`, the wrapper**, with its ledger, `check-chart.sh` rules,
   helm-unittest suites (images by digest, no fixed UID, replicas, PDBs,
   spread, s3 storage, job logs in the database), and `ci/default-values.yaml`.
   The five Harbor images' `image.yaml` declare `charts:` with it, so the chart
   test (T.3) runs it on kind and OpenShift. The test's object storage is our
   `seaweedfs` image's S3 gateway, a pod in the namespace.
1. **`charts/harbor-config`**, with its unit suites and the `ha` and
   `tls-route` chart-test scenarios: install `harbor-config` then `harbor`,
   push and pull through the Route (or Ingress) with TLS verified against the
   test's own CA.
1. **The nightly suite** (`tests/e2e/harbor`, a job in `e2e.yaml`, as C.3 step
   5), on a kind cluster with workers:
    - **failover:** continuous pulls by several clients while each part is
      killed in turn (a core pod, a registry pod, a jobservice pod, the
      PostgreSQL primary, the Redis primary, a node drained); gate: no pull
      fails for longer than the bound stated in the README, every pull's
      digest equals what was pushed; control: the `default` scenario (one
      replica) must fail the same gate;
    - **TLS end to end:** a client that trusts only the test CA pulls; control:
      a client with no CA is refused;
    - **replication:** a pull-replication rule from a source registry (a local
      registry pod) copies an image and its cosign signature and attestations;
      `cosign verify` and `cosign verify-attestation` pass against Harbor's
      copy; control: an unsigned image fails `cosign verify` through Harbor;
    - **backup and restore:** push images, back up (CNPG and object storage),
      delete the namespace's Harbor and database, restore, pull the same
      digests; control: a restore from an empty backup does not serve them;
    - **upgrade:** install the previous published chart with data, upgrade to
      this one, every digest still pulls and the robot accounts still work;
    - **soak:** hours of push and pull (the nightly job's own time budget),
      gate: no restart, memory of each part below a stated bound, no pull
      error.
1. **The OpenShift run** of the chart-test scenarios and the parts of the
   nightly suite that need no node drain, on the shared OpenShift test
   cluster (level 2).
1. **First publish**, private, of both charts at `hardened/charts/` (ADR-013,
   after DS.6's cutover).

## Checks (red first)

- Steps 2 to 4: each new `check-chart.sh` rule starts as a failing case in
  `tests/run.sh`; each helm-unittest suite fails on upstream's defaults before
  the values change; each chart-test scenario fails with the stand-in image
  (the T.2 mutation, through the chart value).
- Step 5: each nightly test is first run against its broken setup (the
  control) and seen failing, then against the chart.
- Every step: `make verify` green, the PR's own pipeline green.

## Human steps and outward-facing actions

- Merges to `main` publish the admitted images (step 2) and, in step 7, the
  charts.
- Running `registry.stakater.io` (DS.1) is not in this story: where it runs,
  its object storage and its DNS are the owner's (open questions 1 and 2).

## Open questions (for the owner; work continues on what does not depend on them)

1. **Object storage for `registry.stakater.io`.** Recommendation: S3 in
   Stakater's own AWS account, one bucket for images and one for database
   backups, in the same region as the cluster. The chart takes any S3
   endpoint; the tests use our `seaweedfs`.
1. **Where `registry.stakater.io` runs.** Recommendation: a Stakater-operated
   OpenShift cluster across three availability zones, so `DoNotSchedule`
   spread holds per zone.
1. **The cache's image.** Our only Sentinel chart is `charts/redis` (C.3), on
   our Redis 8 image. Recommendation: Valkey (BSD-3-Clause, protocol
   compatible, and what Harbor's tests already run against), which needs
   `charts/redis` to accept the Valkey image as a supported variant (a C.3
   change with its own tests). Until decided, the plan uses Redis 8.12.

4. **A wrapper of upstream's chart cannot pass rule 10, and rule 12 leaves
   only a fork or an upstream change** (found in step 3, 2026-12-31).
   goharbor/harbor-helm 1.20.0 hardcodes `runAsUser: 10000` and
   `fsGroup: 10000` in each part's pod template (for example
   `templates/core/core-dpl.yaml`, read at v1.20.0) and offers no value to
   remove them; it sets no read-only root filesystem and gives no writable
   `/tmp`. Rule 10 (on wrappers too since SA-10550) refuses a fixed UID in
   the default render, and OpenShift's `restricted-v2` refuses UID 10000
   outside the namespace's range (the smoke test strips these fields after
   the render, which a published chart cannot). Rule 12: a security setting
   may never come from a post-render patch, and a wrapper adds no template
   that changes upstream's. Upstream has declined the change twice
   (harbor-helm #1818 and #1819, "Refactor YAML to Use Template Values for
   Security Context", both closed unmerged). So the choices are:
   - **(recommended) ADR-012's third case:** the factory writes the Harbor
     chart (`source: stakater`, as `charts/redis`), with rule 44's survey
     recording why no upstream chart passes. It frees every production
     design choice above (HA, object storage, TLS) from upstream's template
     shape, at the cost of owning the chart's upgrades with each Harbor
     release;
   - a fork of harbor-helm, only as a dated exception with an upstream pull
     request a person opens (rule 12);
   - a person proposes the values change upstream a third time, and the
     wrapper waits for it.
   Until decided, steps 2 (the images) and the tests that need no chart go
   on; steps 3 and 4 wait.

## Out of scope

- DS.1 itself: the host, the customer credentials, and replication of the
  channel's contents into Harbor (its replication *test* is here; the
  production rule set is DS.1).
- Upstream's chart's own internal PostgreSQL and Redis: never used.

## Done means

- Both charts pass `make verify` (static, unit) and the chart test on kind and
  OpenShift in the `default`, `ha` and `tls-route` scenarios, every pod on our
  images under `restricted-v2`.
- The nightly suite runs every night and passes: failover, TLS, replication
  with signatures, backup and restore, upgrade, soak; each control fails.
- `harbor-scanner-trivy` and `harbor-exporter` are admitted and published.
- Both charts are published private under `hardened/charts/`.
