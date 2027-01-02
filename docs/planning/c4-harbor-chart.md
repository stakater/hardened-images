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

## Why the factory writes its own Harbor chart

ADR-012 revision 6, rule 35: wrapping comes first, and a chart is written here
only when upstream's fails on something its values cannot change, the reason
recorded with a link per finding (`docs/references.md` §42). For Harbor:

- **Upstream hard-codes the pod's user.** `goharbor/harbor-helm` 1.20.0 sets
  pod-level `runAsUser` and `fsGroup` in every pod template, with no value to
  change or remove them (read at the tag, 2026-12-31): `runAsUser: 10000` and
  `fsGroup: 10000` in `templates/core/core-dpl.yaml`,
  `templates/jobservice/jobservice-dpl.yaml`, `templates/registry/registry-dpl.yaml`,
  `templates/portal/deployment.yaml`, `templates/trivy/trivy-sts.yaml`,
  `templates/exporter/exporter-dpl.yaml` and `templates/nginx/deployment.yaml`;
  `999` in `templates/database/database-ss.yaml` and
  `templates/redis/statefulset.yaml`. Its containers get no read-only root
  filesystem and no writable `/tmp` by default.
- **OpenShift refuses it.** `restricted-v2` assigns each pod a UID from the
  namespace's range and refuses a fixed one outside it.
- **Our rules forbid both the fixed UID and fixing it after rendering.**
  ADR-012 rule 10: no fixed `runAsUser`, `runAsGroup` or `fsGroup` in the
  default render, a read-only root filesystem, checked on wrappers too since
  SA-10550 (`scripts/check-chart.sh`). Rule 12: a post-render patch may never
  carry a security setting, and the checks must pass without it. The smoke
  test strips these fields after the render, which is allowed in a test and
  never in a published chart.
- **Upstream declined twice, and the issue is open.** goharbor/harbor-helm
  #1818 (pod-level security contexts as values) was closed on 2024-08-28 for a
  missing DCO sign-off; #1819, the same change, was closed on 2024-09-09 by
  maintainer MinerYang: "this pod-level security contexts do not needs anymore
  actually, and we don't have any plan to expose this as a configuration
  anymore. Please kindly use the container-level security contexts." The
  pod-level values are still hard-coded at 1.20.0. Issue #2380 ("OpenShift
  restricted SCC: hardcoded UID/GID 10000 and Harbor images do not support
  arbitrary UIDs") is open since 2026-06-18, unresolved.

The options:

| Option | Why not, or why |
|---|---|
| (a) Wrap upstream's chart and patch after rendering | Forbidden: rule 12 (no post-render security setting); rule 10 must pass without it |
| (b) Fork upstream's chart | Allowed only as a dated exception with an upstream pull request a person opens (rule 12), and it keeps upstream's layout, which we would fight for HA, S3 on ODF and Route TLS |
| (c) Wait for upstream | Upstream has said it has no plan to change it (#1819) |
| **(d) Our own chart** (chosen) | Our templates, copying upstream's behaviour at v1.20.0 (Apache-2.0), with no fixed UID, a read-only root and `restricted-v2` everywhere. The cost: we track each Harbor release's configuration changes ourselves; the nightly upgrade test (step 5) catches what we miss |

The owner decided (d) on 2026-12-31: "lets write our own chart then and
maintain it". The same reasoning heads `charts/harbor/chart.yaml` (step 3), as
`charts/redis/chart.yaml`'s does.

## The owner's decisions (2026-12-31)

1. **The factory writes the Harbor chart** (ADR-012 revision 6's third case,
   `source: stakater`, as `charts/redis`), and maintains it with each Harbor
   release. Why: upstream's `goharbor/harbor-helm` hard-codes pod-level
   `runAsUser: 10000` and `fsGroup: 10000` in every pod template, which
   OpenShift's `restricted-v2` refuses and rule 10 forbids, and no value
   removes them. Its maintainer closed the change that would have made them
   configurable: harbor-helm #1819, closed 2024-09-09 by MinerYang, "we don't
   have any plan to expose this as a configuration anymore. Please kindly use
   the container-level security contexts" (read 2026-12-31); #1818, the same
   change, closed for a missing DCO sign-off; and issue #2380 ("OpenShift
   restricted SCC: hardcoded UID/GID 10000", open since 2026-06-18) is
   unresolved. Rule 12 allows no post-render security patch, so a wrapper
   cannot pass, and a fork would carry the same burden as our own chart
   without its freedom.
   - **Names (the internal handbook's ADR-0087):** Harbor is not run by an
     operator, so the chart that runs Harbor's own workloads is a **product
     chart**, `harbor` (own templates, no product dependency); `harbor-config`
     stays the config chart (Route or Ingress with TLS, the CloudNativePG
     `Cluster`, the bootstrap Job). No instance chart.
   - **What it copies:** the behaviour of upstream's templates at v1.20.0
     (Apache-2.0, `LICENSE` at the tag, read 2026-12-31; cited in the chart's
     `NOTICE`), with no fixed UID, GID or fsGroup, a read-only root
     filesystem with writable emptyDirs where a part writes, and
     `restricted-v2` for every pod.
1. **The cache is Valkey**, as upstream's own chart now bundles
   (`valkey-photon`, harbor-helm #2367, merged; `make/photon/valkey` in
   goharbor/harbor at v2.16.0), on our `valkey` image, with Sentinel for HA.
   Of our two charts only `charts/redis` has a tested Sentinel topology (C.3
   step 4, and the nightly failover suite, #922); `charts/valkey`'s HA is
   blocked on an HAProxy image (SA-10549). So the cache is `charts/redis`'s
   Sentinel topology on the `valkey` image: a supported image variant of
   `charts/redis` is its own step (3a), with its own tests. The Redis 8.12
   default is dropped.
1. **Object storage is Stakater's own S3 on OpenShift Data Foundation** (the
   Multicloud Object Gateway or Ceph RGW, S3-compatible), not AWS. The
   registry uses its `s3` driver with `regionendpoint`; the chart takes an
   existing Secret for the credentials and never a key in values; the chart
   test uses our `seaweedfs` image's S3 gateway as the stand-in.
1. **Where `registry.stakater.io` runs** stays the recommendation below (an
   OpenShift cluster across three zones) until the owner says otherwise.

## The split (owner, 2027-01-02)

The first design (above, "The two charts") put everything Harbor needs from
other products into `harbor-config`: the TLS certificate and Route, a
CloudNativePG `Cluster` with its backups, the cache's wiring, and the
bootstrap. The owner questioned it: "why did you call it harbor-config where
as we have been using the config for day 2 operations using the CRs of that
product! ... these are dependencies ... we should discuss". He then approved
the proposal: "yes restructure harbor charts and check the Crossplane
provider".

Why: in the internal handbook's ADR-0087 kinds, a config chart is stateless
day-2 configuration applied into a running product. A database is a stateful
dependency with its own lifecycle (upgrades, backups, restores), and a Route
and its certificate exist because Harbor exists. Mixing them into one chart
ties a database's lifecycle to Harbor's configuration, and hides a dependency
another product could share.

The new shape:

| Chart | Kind (ADR-0087) | What it holds | Installed |
|---|---|---|---|
| `charts/cloudnative-postgres-instance` | instance chart of the CloudNativePG operator | a CloudNativePG `Cluster`, its backups (the Barman Cloud plugin's `ObjectStore`, a `ScheduledBackup`), monitoring. Generic: nothing Harbor-specific, for any product's database | first, its own release |
| `charts/redis` (C.3), on the `valkey` image | product chart | the cache, through Sentinel | first, its own release |
| `charts/harbor` | product chart | Harbor's workloads, and what exists because Harbor exists: its Route or Ingress, and its TLS certificate (cert-manager's `Certificate`, or your Secret) | after the two above, wired to them by values |
| `charts/harbor-config` | config chart | stateless day-2 configuration applied into a running Harbor: projects, robot accounts; later registries, replication, retention, OIDC. A Job that calls Harbor's API | after Harbor |

- **The Route's fix moves with the Route.** PR #1055's fix (with a Route and
  cert-manager, the TLS Secret exists before the Route, a self-signed
  placeholder cert-manager replaces) goes into `charts/harbor`. #1055 is
  closed unmerged; `harbor-config` is not published in its first shape.
- **Versions.** `harbor` 0.1.x is published: taking in the Route and
  certificate is a minor bump, 0.2.0. `harbor-config`'s new shape is its
  first publish, 0.1.0, after the split merges.
- **The Crossplane provider.** A Crossplane provider would apply Harbor's
  day-2 configuration as custom resources, the way the owner's products do.
  Read on 2027-01-02, correcting the facts first relayed: `crossplane-contrib/provider-upjet-harbor` is maintained (Apache-2.0, upjet on `goharbor/terraform-provider-harbor`, v1.5.0 on 2026-12-19, commits to 2026-12-29). It is not admitted; admission is the owner's, through `/add-image`. `globallogicuki/provider-harbor`, the one first named, has had no code change since 2025-11-23. `harbor-config`'s values follow the provider's resources (`Project`, `RobotAccount`), so a later switch changes the engine, not the interface.
- **Cases 1 to 4 keep working through the split.** They are the owner's key
  use cases (Route end to end, scanning, restore, cache failover), in the
  chart test's `harbor-ha` and `harbor-restore` scenarios; each step below
  moves them with the charts, red first.

Steps of the split, one pull request each:

1. this section (docs);
1. `charts/cloudnative-postgres-instance`: the `Cluster`, `ObjectStore` and
   `ScheduledBackup` templates moved out of `harbor-config`, made generic
   (database, owner, size, backups by values), with their unit tests;
1. `charts/harbor` 0.2.0: the Route or Ingress and the certificate moved in,
   #1055's fix included, with their unit tests;
1. `charts/harbor-config` reshaped: only the bootstrap Job, values in the
   provider's shape; `ha.sh` installs the instance chart and the cache, the
   chart test installs Harbor, and `harbor-config` is applied after it, in
   the scenarios' checks; the nightly suite's fixture the same.

### The split, as built (2027-01-02)

- **Step 2** (#1067): `charts/cloudnative-postgres-instance`.
- **Step 3** (#1068): `charts/harbor` 0.2.0 with its Route, Ingress and certificate. 0.2.1 (this step) adds `expose.host`, the Route's or Ingress's host when `externalURL` is another address (the chart test's pods use the core's Service).
- **Step 4** (this step):
  - `harbor-config` is day-2 only: `projects` and `robotAccounts` in the Crossplane provider's shape, applied by its Job. Every permission of one robot takes the same access, which is the Job's limit.
  - `ha.sh` installs the database as its own release, `<release>-db`, and harbor-config after it; its Job waits for Harbor.
  - The harbor-ha entry's new `openshiftValues` (rule 36, `chart-deploy.sh`) gives charts/harbor its Route only on OpenShift, and only to the chart under test, not to an older release it upgrades from.
  - Cases 1 to 4 follow: h5 reads the harbor release's Routes, and the restore the `<release>-db` Cluster.
- **Upgrade:** `charts/harbor` 0.1.x → 0.2.x is in place, since expose is off by default. harbor-ha upgrades from the published 0.1.0 (#1066). The database moving to its own chart needs no migration, because harbor-config was never published.

### The database chart is `cnpg-cluster` (owner, 2027-01-02)

`charts/cloudnative-postgres-instance` became `charts/cnpg-cluster`. It was never published, so no migration is needed. The owner's words: "yes keep our chart as cnpg-cluster".

- **Why not upstream's chart:** its always-rendered `ping.yaml` test Job fails rules 6, 7 and 10, and only a post-render, which rule 12 forbids, could fix it. The ledger records this, along with the trademark reading.
- **Scope:** minimal by intent. The Cluster, its ObjectStore and ScheduledBackup, and `recovery` from a backup; nothing more.
- **No upstream pull request for now** (the owner).

### harbor-config moves to the provider's resources (owner, 2027-01-02)

The owner's words: "yes admit provider-upjet-harbor and move harbor-config to CRs!".

The order:
1. #1059 and #1070 land as they are, harbor-config with its Job, so Harbor ships.
1. `crossplane-contrib/provider-upjet-harbor` is admitted as a factory package (kind xpkg), in its own pull request.
1. harbor-config then renders the provider's resources instead of the Job, with its values unchanged:
   - a ProviderConfig pointing at Harbor, with a credentials Secret by reference;
   - the projects and robot accounts;
   - retention and immutability, when asked for.
   It declares the provider as something installed before it (dependsOn-style, not a subchart).
1. The harbor-ha scenario installs Crossplane and the provider (the factory's builds, as `scripts/xpkg-smoke.sh` does). It checks that the projects and robots exist through Harbor's API, with a control.

### Step 6, trimmed (owner, 2027-01-02: avoid over-engineering)

The nightly suite keeps only:
- the harness (6a);
- failover under load (6b);
- the chart upgrade.

Soak and replication with cosign signatures are deferred until registry.stakater.io needs them (DS.1). TLS end to end and backup/restore are already covered by the chart test's harbor-ha (h5) and harbor-restore scenarios, on kind and on OpenShift.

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

| | `charts/harbor` (product chart, ours) | `charts/harbor-config` (config chart) |
|---|---|---|
| Product dependency | none: our templates, copied in behaviour from `goharbor/harbor-helm` 1.20.0 | none |
| Own templates | core, jobservice, portal, registry with registryctl, trivy adapter, exporter: Deployments, Services, ConfigMaps, Secrets, PodDisruptionBudgets, NetworkPolicies | Route or Ingress, `Certificate`, CloudNativePG `Cluster` and its `ScheduledBackup`, the cache (a dependency on our `charts/redis` in Sentinel mode, a helper), the database bootstrap, the Harbor bootstrap Job |
| Installed | after `harbor-config`'s database and cache are up | first |

`harbor` runs Harbor's own parts; everything Harbor needs from other
products (a database, a cache, a certificate, a Route) is in `harbor-config`,
the config chart, so each chart has one kind (ADR-0087).

### `charts/harbor` (what differs from upstream's templates)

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
1. **Cache:** Valkey with Sentinel from our `charts/redis` (C.3) on the `valkey`
   image (step 3a), three Sentinels, a primary and two replicas; Harbor's
   `redis+sentinel` address.
1. **Bootstrap Job:** after Harbor is up, through Harbor's API: the projects,
   and one robot account per customer group with pull-only rights, from
   values; idempotent (a second run changes nothing); on our UBI minimal.

### Steps (one pull request each, in order)

State, 2026-12-31: steps 2, 3a and 3 are done (#992, #993, #997, #1005).
Step 4 is below ("Step 4, as built"). Step 3 is `charts/harbor`: the five Harbor images, the exporter and the
Trivy adapter, by approved digest, all on by default. Its chart test's default scenario runs PostgreSQL,
Valkey and SeaweedFS's S3 as fixtures in the namespace
(`charts/harbor/tests/chart-test/fixtures.sh`). They stand in for
`harbor-config`, which is step 4.

1. **This plan, the story and §42** (docs only).
1. **Admit `harbor-scanner-trivy`** (goharbor/harbor-scanner-trivy, Apache-2.0,
   latest v0.40.1) and **`harbor-exporter`** (goharbor/harbor `src/cmd/exporter`,
   Apache-2.0, at v2.16.0), each by `/add-image`, each with its functional test
   (the adapter answers Harbor's scanner API and returns a report for a known
   image from a local Trivy database snapshot; the exporter serves Harbor's
   metrics from a running core).
1. **(3a) `charts/redis` on the `valkey` image**, a supported variant with its
   unit, chart-test and Sentinel failover tests.
1. **`charts/harbor`, the product chart**, `source: stakater`, with its ledger
   (design choices and why), `check-chart.sh` (rules 35 to 43), a strict
   `values.schema.json`, helm-unittest suites (images by digest, no fixed UID,
   read-only root, replicas, PDBs, spread, s3 storage with an existing Secret,
   job logs in the database), `ci/default-values.yaml`, `LICENSE` and a
   `NOTICE` crediting upstream's templates.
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

### Step 4, as built (2026-12-31, SA-11105)

`charts/harbor-config` 0.1.0, `source: stakater`, its ledger beside it. What
differs from the design above, and why:

- **The cache is not a dependency.** Rule 37: a chart the factory writes has
  no dependencies (`scripts/check-chart.sh` refuses one). The cache is its own
  release of `charts/redis` (`image.flavor: valkey`, Sentinel,
  `sentinel.anonymousDiscovery: true`), installed beside `harbor-config`; the
  chart's README gives its values. It is the same chart C.3 and step 3a test.
- **TLS terminates at the edge**, not `reencrypt` to the core: `charts/harbor`'s
  core serves HTTP inside the cluster. A Route takes the certificate by
  `spec.tls.externalCertificate` (GA in OpenShift 4.19, its release notes,
  read 2026-12-31), and the router gets a Role on that one Secret, as
  OpenShift's docs say; an Ingress names it in `tls`. ⚠️ Internal TLS
  (reencrypt) is a follow-up of both charts.
- **Route paths.** Without nginx, the Route or Ingress routes `/api/`,
  `/service/`, `/v2/` and `/c/` to the core and the rest to the portal (one
  Route per path on the same host), with a 30-minute request timeout for a
  large layer.
- **The bootstrap sets each robot's secret from a Secret the customer owns**
  (Harbor's `PATCH /robots/{id}` with a secret), so nothing Harbor generates
  has to be read back, and a second run changes nothing.
- **kubeconform for custom resources.** `check-chart.sh` validates
  cert-manager's and CloudNativePG's kinds from datreeio/CRDs-catalog at a
  pinned commit, and the OpenShift 4.19 Route from `scripts/chart-schemas/`
  (written by `scripts/chart-schema.sh` from openshift/api's CRD, by sha256),
  since the catalogue's newest Route (4.15) has no `externalCertificate`. A
  CloudNativePG `Cluster`'s `imageName` counts as an image the chart runs
  (rule 7).
- **The chart test's scenario is `harbor-ha`, on the core's image only**
  (`images/harbor-core/image.yaml`): `harbor-config` with the operators it
  needs (cert-manager, our CloudNativePG and Barman Cloud plugin), the cache,
  then `charts/harbor` on them; a new charts-entry field `cleanup` (rule 36)
  removes the operators after. kind has no router, so `tls-route` runs on
  OpenShift (step 7, below); `sentinel-cache` and `external-s3` are part of
  `harbor-ha` (the cache through Sentinel; S3 for both images and backups),
  not scenarios of their own, to keep the chart test's time.

### Step 7, as built (2027-01-01): `tls-route` inside `harbor-ha` on OpenShift

`tls-route` is not a charts entry of its own: a second full install (three
operators, the database, the cache, Harbor) does not fit in one image's
re-test (RETEST_TIMEOUT, 20 minutes), which `harbor-ha` alone nearly fills.
Where the Route API is served, `ha.sh` installs `harbor-config` with
`expose.type: route`, the host `<namespace>.harbor.test` and a certificate
cert-manager issues from the test's own CA (a self-signed Issuer, then a CA
Issuer, in the namespace), and `ha-checks.sh` case h5 checks: every Route
admitted; `/api/v2.0/ping` through the router's internal Service over TLS
verified against that CA only; control, a client with no CA is refused (curl
exit 60); `products/hello:1` pulls through the Route with the digest the core
serves. On kind, h5 prints a `skip -` line naming OpenShift. It runs on
OpenShift in the daily re-test of `harbor-core` (and by hand,
`retest.yaml` with `image: harbor-core`). ⚠️ What it does not test: Harbor's
`externalURL` stays the core's Service (the token realm a `docker login`
through the Route is sent to); a push through the Route; a client outside the
cluster. Those are the nightly suite's TLS case (step 6).

### Step 6, split into pull requests (2027-01-01)

Each one has its control and merges when green. All of them run in the e2e workflow's `harbor-chart` job (`make e2e-harbor`, kind with three workers).

- **6a, the harness:** `scripts/e2e.sh` `E2E_FIXTURE` runs `tests/e2e/harbor/fixture.sh` on the host before `go test`. The fixture runs the chart test's `ha.sh` (operators, S3, the Valkey cache, harbor-config) and then `charts/harbor` on its approved images (`tests/e2e/harbor/values.yaml`) in `harbor-e2e`. The test is `TestHarborPair`: Harbor's health API names every part healthy. Control: with the job service scaled to nothing it is reported unhealthy, then healthy again. Red run: `harbor_stand_in` (the core is UBI minimal).
- **6b, failover under load:** continuous pulls while a core pod, a registry pod, the PostgreSQL primary and the Valkey primary are each killed, and a node is drained.
- **6c, TLS end to end**, with a client that trusts only the test CA.
- **6d, replication with cosign signatures**, and **backup and restore**.
- **6e, the upgrade** from the published 0.1.0 to this version (both are published now), **and soak.**

### Step 6's upgrade case waits for the first publish

The nightly suite's upgrade case installs the previous published chart.
None is published until step 8, so it is not part of step 6's pull request,
and it is not skipped there: it is a separate test, added in the pull request
after step 8's first publish.

### Case 5: the chart test upgrades from the published chart (2027-01-02)

With 0.1.0 published and approved, the chart test's harbor-ha scenario
installs `oci://ghcr.io/stakater/hardened/charts/harbor` 0.1.0 (by the digest
on `approved/charts.yaml`) with the image under test, pushes an image
(`images/harbor-core/charts/ha-upgrade-data.sh write`), runs `helm upgrade` to
the chart under test, and pulls it back with the same digest and admin
password (`check`), before the functional test. Rule 36's `upgradeFrom` for a
`local:` chart (`upgradeFromChart`, `upgradeData`) is what makes this
possible; the nightly suite's upgrade case (robot accounts, every digest) is
still its own test.

### Air-gapped Trivy (owner, 2026-12-31)

`registry.stakater.io` reaches no internet, so its Trivy adapter takes both
databases from a Stakater mirror: `charts/harbor`'s `trivy.dbRepository` and
`trivy.javaDBRepository`, upstream's repositories by default, the mirror in
`ci/airgap-values.yaml` and the chart's README ("Air-gapped"). The mirror
itself (a scheduled copy of `ghcr.io/aquasecurity/trivy-db:2` and
`trivy-java-db:1` to `registry.stakater.io/mirror/`) is **a follow-up story
under DS.1**, not this one: it needs the registry to exist and a person to
give the copy job its push credential. ⚠️ Nothing is mirrored yet.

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

1. **Object storage for `registry.stakater.io`.** *Decided 2026-12-31:*
   Stakater's own S3 on ODF (decision 3 above).
1. **Where `registry.stakater.io` runs.** Recommendation: a Stakater-operated
   OpenShift cluster across three availability zones, so `DoNotSchedule`
   spread holds per zone.
1. **The cache's image.** *Decided 2026-12-31:* Valkey (decision 2 above).

4. *Decided 2026-12-31: the factory writes the chart (decision 1 above).*
   **A wrapper of upstream's chart cannot pass rule 10, and rule 12 leaves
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
