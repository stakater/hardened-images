# C.1 — the upstream Helm charts a product deploys are hardened, pinned and air-gap ready

Story: `docs/roadmap.md` C.1 (👍 approved by the owner 2026-12-10: "start with
cert-manager and CloudNativePG; first document thoroughly"; re-scoped by the
owner on 2026-12-11). Decision:
[ADR-012](../adr/ADR-012-hardened-helm-charts.md), revision 2. Driver: the
review of SCO's air-gapped install (ADR-011) found charts still pulling
upstream's builds of images the factory already rebuilds. Jira: epic SA-9801;
SA-9804 (the approved-list check on pull requests in SCO's charts), SA-10146
(no downloads at run time; install tests with no route to the internet),
SA-10161 (the backlog of image references), SA-10231 (Crossplane functions
and providers by digest).

**The re-scope, in one paragraph.** The first version of this plan (in git
history, with ADR-012 revision 1 in `docs/adr/archive/`) had the factory
build and publish a wrapper chart per upstream chart. The product's own chart
repository ("SCO's charts"; private) already holds such wrappers: 23 of them,
each a chart whose dependency is the upstream chart by version and whose
values are the product's defaults; none sets an image digest. A factory
wrapper under those would be a wrapper of a wrapper, with every pin made
twice. So the hardening goes **into the product's existing wrappers, one pull
request per chart**, and the factory publishes no charts. The factory
supplies the images, the approved list and its check, and the method.

**State, 2026-12-11.** Built in the factory for this story: Red Hat's
PgBouncer is pinned, approved and tested with our CloudNativePG build (below).
In progress: the `cert-manager-acmesolver` image; two pull requests in the
product's repository (cert-manager, CloudNativePG). Not written: the reusable
checks of "Factory side", part 2. Facts marked ✅ were read or tried on the
date given; ⚠️ marks what was not, with what would check it.

## Why (one paragraph)

The factory publishes a certified, digest-pinned image of cert-manager's
controller, and the chart that installs cert-manager still names
`quay.io/jetstack/cert-manager-controller:v1.21.3`. Whether a customer runs
our image depends on what the chart the product ships has as its
**defaults**: oc-mirror renders a chart with its default values and nothing
else (`docs/references.md` §25), so overrides kept beside a chart are
invisible to it. Images an operator starts (PostgreSQL and PgBouncer under
CloudNativePG) are in no render. And nothing checks a chart's security
settings before a customer's cluster does. The chart the product ships is the
product's wrapper, so that is where the digests, the list and the checks go.

## Governing constraints

- **ADR-012 revision 2** (this story's decision). Rule numbers below are its.
- **ADR-002 rule 1** (admission): an image a chart needs is admitted on its
  own (the ACME solver), and is not built when Red Hat ships a usable one
  (PgBouncer, PostgreSQL).
- **ADR-002 rule 7** (no invention): each part names its reference
  (`docs/references.md` §25); what has none is listed under *Prior art*.
- **ADR-002 rule 8**: `linux/amd64` only; the image lists are amd64 digests.
- **ADR-004 / CLAUDE.md invariant 3**: every tool the factory supplies is a
  container image pinned by digest in `tools.env`.
- **ADR-007** (one step, one script) for anything written here.
- **ADR-010**: a functional test with a control; "passes" claims only what
  was run; OpenShift is claimed only from the test history.
- **ADR-011 decision 6**: `scripts/approved.sh check` is the one answer to
  "is this image approved?".
- **Other repositories** (owner's rule): a pull request in a product's
  repository replaces images and adds what that strictly needs. A person
  there opens and merges it. This public repository never names a private
  one, nor its paths.
- **CLAUDE.md boundaries**: scripts run on bash 3.2 and bash 5; a check that
  cannot run fails.

## Prior art

`docs/references.md` §25: Big Bang's passthrough chart, ledger and image
annotation; oc-mirror v2's collector; Zarf, Hauler and imgpkg; chart-testing;
Kyverno's policy library; chart-verifier; HIP-0015.

Parts with **no reference** (ADR-002 rule 7: named as risks):

- Checking the image list **both ways** against the render, and classing
  images as `render`, `hook`, `argument` or `runtime`. Big Bang declares the
  list; nothing we read checks it against a render.
- A control that swaps one image value for a do-nothing image through the
  chart (from ADR-010 decision 9).

## What was read and tried, 2026-12-11

Helm 3.15.2 on a workstation, reading only; nothing was installed on a
cluster and nothing pushed. These are findings about **upstream's** charts,
which is what a product's wrapper depends on. They were written for revision
1 of ADR-012 and still hold; what each means for the product's pull request
is under "Product side". Rule numbers are ADR-012 revision 2's.

### cert-manager

| Fact | Evidence |
|---|---|
| ✅ Chart `cert-manager` **v1.21.3**, application version v1.21.3, is the newest stable release; v1.22.0-beta.0 was published 2026-12-10 | `https://charts.jetstack.io/index.yaml`; `gh api repos/cert-manager/cert-manager/releases` |
| ✅ `.tgz` SHA-256 `9ec67938b2981d8b333af61b3fcf53e26b4f6f5deb7ccda3de4ea116bb373a17` | `https://charts.jetstack.io/charts/cert-manager-v1.21.3.tgz`; the same value `images/cert-manager-controller/smoke/deploy.sh` pins |
| ✅ Also an OCI chart: `oci://quay.io/jetstack/charts/cert-manager:v1.21.3`, manifest digest `sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240`; the `.tgz` pulled from it has the SHA-256 above | `helm pull` |
| ✅ It matches our images: `images/cert-manager-*/image.yaml` pin v1.21.3 | repository |
| ✅ Signed by upstream with PGP (an `artifacthub.io/signKey` annotation names the key) | `Chart.yaml`. ⚠️ The `.prov` file was not fetched or verified |
| ✅ `kubeVersion: >= 1.22.0-0`; no chart dependencies | `Chart.yaml` |

**Images.** The default render has three Deployments and one Job (a
`post-install` hook), and five image references ✅ (`helm template`):

| Chart component | Default reference | Value keys | How started | Factory image |
|---|---|---|---|---|
| controller | `quay.io/jetstack/cert-manager-controller:v1.21.3` | `image.*` | render | `images/cert-manager-controller` ✅ approved, `v1.21.3-2` |
| webhook | `quay.io/jetstack/cert-manager-webhook:v1.21.3` | `webhook.image.*` | render | `images/cert-manager-webhook` ✅ approved, `v1.21.3-2` |
| cainjector | `quay.io/jetstack/cert-manager-cainjector:v1.21.3` | `cainjector.image.*` | render | `images/cert-manager-cainjector` ✅ approved, `v1.21.3-2` |
| ACME HTTP-01 solver | `quay.io/jetstack/cert-manager-acmesolver:v1.21.3` | `acmesolver.image.*` | **argument**: `--acme-http01-solver-image=` on the controller; the controller starts a pod from it for each HTTP-01 challenge | **being built**: `cert-manager-acmesolver`, in progress (rule 18) |
| start-up API check | `quay.io/jetstack/cert-manager-startupapicheck:v1.21.3` | `startupapicheck.image.*`; `startupapicheck.enabled` (default `true`) | **hook** (Job, `post-install`) | **not built, and off** in the defaults (owner, 2026-12-11; rule 17) |

- ✅ For each component, `image.*` is: `name`, `repository` (a full override),
  `registry` (deprecated: it is *prepended*), `tag`, `digest`, `pullPolicy`
  (`values.schema.json`). Top level: `imageRegistry: quay.io`,
  `imageNamespace: jetstack`.
- ✅ **Every one of the five accepts a digest.** With `repository` and
  `digest` set and no `tag`, the chart renders `<repository>@sha256:...` for
  all five, the solver argument included (`helm template --set ...`, tried).
  With both `tag` and `digest` it renders `<repository>:<tag>@<digest>`
  (`templates/_helpers.tpl`, `cert-manager.image`).
- **The two images the factory did not build.** `image.yaml` says why they
  were left out: SCO's values turn `startupapicheck` off, and SCO uses DNS-01
  issuers only, so the solver never runs. That was right for a test fixture.
  For a chart a customer installs it is not: the solver's reference is
  **always** rendered and cannot be switched off, so with upstream's default
  the first HTTP-01 challenge on a customer's cluster pulls upstream's image
  by tag. Both are in the same repository at the same commit, each its own Go
  module ✅ (`cmd/acmesolver/go.mod`, `cmd/startupapicheck/go.mod` at commit
  `925c2228`, `gh api`). Decided on 2026-12-11: the solver is built
  (ADR-012 rule 18); the start-up check stays off and unbuilt (rule 17).

**Security settings** ✅ (`values.yaml`). Controller, webhook, cainjector
and start-up check each have:

- `securityContext` (pod; `webhook.securityContext` and so on):
  `runAsNonRoot: true`, `seccompProfile.type: RuntimeDefault`;
- `containerSecurityContext`: `allowPrivilegeEscalation: false`,
  `capabilities.drop: [ALL]`, `readOnlyRootFilesystem: true`;
- no fixed UID or GID, so `restricted-v2` can assign one;
- `serviceAccount.automountServiceAccountToken: true`, and an optional
  pod-level `automountServiceAccountToken` (the template tests for the key).
  All four talk to the Kubernetes API, so the "no token" policy needs an
  exception for each, with that reason;
- `networkPolicy.enabled: false` (also `webhook.` and `cainjector.`), with
  default egress to ports 80, 443, 53 and 6443 anywhere when enabled;
- `enableServiceLinks: false`; `global.podSecurityPolicy.enabled: false`.

So upstream's defaults already meet restricted pod security on paper
(`deploy.sh` says the same). What hardening changes is the images, and the
start-up check stays off; whether the chart's network policies become a
default is a question for the product's pull request.

**CRDs** ✅. Six, templated (`templates/crd-*.yaml`), guarded by
`crds.enabled` (default `false`; the deprecated `installCRDs` does the same)
and annotated `helm.sh/resource-policy: keep` when `crds.keep` (default
`true`). The default render has no CRDs; with `crds.enabled=true` it has six.

**Other defaults a test must know** ✅: `global.leaderElection.namespace:
kube-system`, so the chart makes Roles and RoleBindings in `kube-system` (the
image test moves it to the test namespace). The render has 13 ClusterRoles,
10 ClusterRoleBindings and two webhook configurations: all cluster-scoped,
all to be removed by name after a test.

**A wrapper renders the same objects** ✅ (tried with a wrapper made for
this purpose, not the product's). A wrapper whose dependency is
`cert-manager-v1.21.3.tgz` under its own name, with our values under
`cert-manager:`, renders output with no line different from upstream's chart
given the same values, outside Helm's `# Source:` comments. With
`alias: upstream`, 760 lines differ (names, `app.kubernetes.io/name`,
`helm.sh/chart`). `helm package` of the wrapper writes the dependency's
files unpacked under `charts/cert-manager/`, not the `.tgz`.

### CloudNativePG

| Fact | Evidence |
|---|---|
| ✅ Chart `cloudnative-pg` **0.29.2** (2026-11-17) has application version **1.30.2**, the version `images/cloudnative-pg` builds | `https://cloudnative-pg.github.io/charts/index.yaml`; `Chart.yaml` |
| ✅ `.tgz` SHA-256 `9df3f074ecaa8af10277ad155899470618ea9a565d7c7c48187bdc7887655960` | `https://github.com/cloudnative-pg/charts/releases/download/cloudnative-pg-v0.29.2/cloudnative-pg-0.29.2.tgz`; the index's `digest`; the OCI pull |
| ✅ OCI: `oci://ghcr.io/cloudnative-pg/charts/cloudnative-pg:0.29.2`, manifest digest `sha256:3bfb3670ccb80c7f2e6bef3189c1599ad4b6d6f0a52fb745f986ac5b511d2fc0` | `helm pull` |
| ✅ Newest chart is **0.30.0** (2026-12-10), application version 1.31.0, SHA-256 `993da831f6ef8dd38b8d22da88a4c21fc4d5a520c02a1ceee4cde4f593e77c3c`, OCI digest `sha256:ad21d8104e67b71ffdf7bf3a6352883bfcdfe362b13346de34f8af70ac27656f`. Upstream released operator v1.30.3 and v1.31.0 the same day | index; `gh api repos/cloudnative-pg/cloudnative-pg/releases`. ⚠️ No chart for 1.30.3 was in the index on 2026-12-11 |
| ✅ The chart installs the operator only (controller, webhooks, RBAC, CRDs), not a database | chart `README.md` |
| ✅ It carries a dependency of its own: chart `cluster` 0.0.5 from `cloudnative-pg/grafana-dashboards` (alias `monitoring`), inside the `.tgz`, enabled only by `monitoring.grafanaDashboard.create` (default `false`); it has a ConfigMap and no pod | `Chart.yaml`, `Chart.lock`, archive listing |
| ✅ `kubeVersion: >=1.29.0-0` | `Chart.yaml` |

**The chart must follow the image.** The chart to wrap is the one whose
application version equals `images/cloudnative-pg`'s `upstream.version`:
0.29.2 today. When the image moves to 1.30.3 or 1.31.0, the chart moves with
it (a check: the two versions are equal).

**Images.**

| What | Default reference | Set by | How started | Factory or Red Hat image |
|---|---|---|---|---|
| operator | `ghcr.io/cloudnative-pg/cloudnative-pg:1.30.2` | `image.repository`, `image.tag` (default: the application version). **No `image.digest` key** ✅ (`values.schema.json`: `repository`, `tag`, `pullPolicy`) | render | `images/cloudnative-pg` ✅ approved, `v1.30.2-3` |
| the same image, as the `bootstrap-controller` init container of every PostgreSQL pod | the same string | the same two values: the template writes them into the env `OPERATOR_IMAGE_NAME` ✅ (`templates/deployment.yaml`) | **argument** | the same |
| PostgreSQL (the operand) | `ghcr.io/cloudnative-pg/postgresql:18.7-system-trixie`, compiled into the operator ✅ (`pkg/versions/versions.go` at commit `30cca36d`) | operator configuration `POSTGRES_IMAGE_NAME` ✅ (`internal/configuration/configuration.go`), which the chart takes as `config.data.POSTGRES_IMAGE_NAME` and writes into the ConfigMap `cnpg-controller-manager-config` ✅ (tried); or `spec.imageName` of each Cluster | **runtime** | Red Hat's `registry.access.redhat.com/hi/postgresql`, on the approved list (`postgresql`, source `redhat`); the image's functional test already runs it (`POSTGRESQL_IMAGE`, `tools.env`) |
| PgBouncer, for each `Pooler` resource | `ghcr.io/cloudnative-pg/pgbouncer:1.26.1`, compiled in ✅ | `PGBOUNCER_IMAGE_NAME` → `config.data.PGBOUNCER_IMAGE_NAME`; or `spec.pgbouncer.image` of each Pooler ✅ (`api/v1/pooler_types.go` at the pinned commit) | **runtime** | Red Hat's `registry.access.redhat.com/hi/pgbouncer` 1.26.1, on the approved list (`pgbouncer`, source `redhat`) and in `tools.env` (`PGBOUNCER_IMAGE`) since 2026-12-11; the image's functional test runs a Pooler on it. See "PgBouncer" below |

- **A digest for the operator, without a digest key.** The template is
  `"{{ .Values.image.repository }}:{{ .Values.image.tag | default .Chart.AppVersion }}"`.
  Setting `image.tag` to `v1.30.2-3@sha256:<digest>` renders
  `ghcr.io/stakater/ubi/cloudnative-pg:v1.30.2-3@sha256:<digest>` in both
  places ✅ (tried). It works and the schema allows it (`tag` is any string),
  but it is a trick: an override in the ledger with that reason, and an
  `image.digest` value to offer upstream (ADR-012 rule 12; a person opens
  that pull request, after reading the upstream's contribution and AI policy).
- **Two PostgreSQL facts a chart default cannot carry.** Red Hat's image runs
  as user 999, so every Cluster needs `postgresUID: 999` and `postgresGID:
  999` (`images/cloudnative-pg/functional/test.bats`, `apply_cluster`), and
  on OpenShift the operator leaves the UID to the SCC, so the namespace's UID
  range must be 999/1 (`smoke/deploy.sh`, SA-10153). The wrapper's ledger
  must say both; the factory's functional test sets both.
- ⚠️ **The approved digest and the tested digest of PostgreSQL differ.**
  `approved/images.yaml` approves `hi/postgresql`
  `sha256:03367bd6...` ("18 (18.7, latest on 2026-12-03)"); `tools.env`
  pins `18.7@sha256:82aa15b3...`. The chart's default must be an approved
  digest, and the test must run that digest. Which of the two is current,
  and whether one is an index and the other a platform manifest, was not
  checked: `skopeo inspect --raw` on both settles it.
- The Barman Cloud plugin is a separate upstream chart
  (`plugin-barman-cloud`, in the same charts repository) and its sidecar
  image is not built (roadmap, story Y.1). Its wrapper is a later pull
  request.

**Security settings** ✅ (`values.yaml`):

- `containerSecurityContext`: `allowPrivilegeEscalation: false`,
  `readOnlyRootFilesystem: true`, `capabilities.drop: [ALL]`,
  `seccompProfile.type: RuntimeDefault`, and **`runAsUser: 10001`,
  `runAsGroup: 10001`**;
- `podSecurityContext`: `runAsNonRoot: true`, `seccompProfile.type:
  RuntimeDefault`;
- `hostNetwork: false`; no value for the service-account token (the operator
  uses the API, so it is mounted).

The fixed UID is the one default that fails on OpenShift: `restricted-v2`
refuses a UID outside the namespace's range. Our image test never met it,
because it does not use the chart. The wrapper's default must remove both
keys (ADR-012 rule 10), which needs a `null` override of a subchart's
default ⚠️ (risk 6).

**CRDs** ✅. Eleven, in one template (`templates/crds/crds.yaml`), guarded by
`crds.create` (default `true`), each with `helm.sh/resource-policy: keep`
fixed in the template. The default render: 11 CRDs, 3 ClusterRoles, 1
ClusterRoleBinding, 2 ConfigMaps, 1 Deployment, 1 Service, 1 ServiceAccount,
2 webhook configurations. `config.clusterWide: true` by default.

**Chart or release manifest today?** ✅ The release manifest.
`images/cloudnative-pg/smoke/deploy.sh` applies
`releases/cnpg-<version>.yaml` from the pinned source, rewritten with jq
(namespace, image, `OPERATOR_IMAGE_NAME`, security contexts). The factory
has never installed this chart. So for CloudNativePG, unlike cert-manager,
"the chart installs and the operator works from it" is new evidence, and
differences between the manifest and the chart (names, RBAC, the fixed UID)
are to be expected in the product's pull request.

**The wrapper renders the same objects** ✅: no differing line, as for
cert-manager.
### PgBouncer

Admission check, 2026-12-11 (ADR-002 rule 1): does Red Hat ship one?

| Fact | Evidence |
|---|---|
| ✅ `registry.access.redhat.com/hi/pgbouncer:1.26.1` exists, index digest `sha256:852dbb57aaac694b031b22be88f3d93275ed72158f42b15c16fe9faac9364469` (amd64 manifest `sha256:0c09333d...`, and an arm64 one) | `crane digest`, with the pinned crane and no login, 2026-12-11 |
| ✅ PgBouncer 1.26.1, the version CloudNativePG v1.30.2 uses by default | the tag; `pkg/versions/versions.go` |
| Built 2026-12-10; user 65532; entrypoint `/usr/bin/pgbouncer`, where the operator's pooler manager expects the binary | the admission check's reading of the image (owner's brief); ⚠️ not re-read here beyond the digest |
| grype: two High findings in glibc, neither with a fix, so no fixable CRITICAL or HIGH | the admission check. ⚠️ trivy cannot read Red Hat's hardened images (ADR-002 rev 13), so grype is the gate for it, as for `hi/postgresql` |
| On kind under restricted pod security, with our operator and a Cluster on `POSTGRESQL_IMAGE`: a Pooler with `spec.pgbouncer.image` set to it became active; a query through the Pooler's Service worked; a wrong password was refused; `cnpg_pgbouncer_pools_*` showed the pool | tried by hand, 2026-12-11 |
| ⚠️ Not tried by hand with the no-internet policy, or on OpenShift | the functional test below is the first evidence for both |

So, by rule 1(a), the factory uses it and builds none (ADR-012 rule 19).
Done in the factory on 2026-12-11:

- `tools.env`: `PGBOUNCER_IMAGE`, by digest, followed by Renovate.
- `approved/images.yaml`: entry `pgbouncer`, source `redhat`.
- `site/external.json`: listed among the images used from Red Hat, so the
  catalogue site scans it with grype at each generation.
- `images/cloudnative-pg/functional/test.bats`: four Pooler cases, after the
  failover case and before the Cluster is deleted. A Pooler named for the run
  is created with `spec.pgbouncer.image` set to `PGBOUNCER_IMAGE` and the
  `stakater.com/no-internet` label on its pod; its pod must run exactly that
  image and become ready; PgBouncer has no pool for the `app` user yet
  (control); a query through the Pooler's Service, as the `app` user with its
  password, is answered by the primary; then the operator's exporter in the
  Pooler's pod (`cnpg_pgbouncer_pools_*`, read through the API server's pod
  proxy) shows a pool for database `app`, user `app`, which is the proof the
  connection went through PgBouncer; a wrong password is refused (control);
  the Pooler is deleted and its pod goes. They fail when the image is not a
  PgBouncer the operator can run: the pod never becomes ready. No UID is set:
  on kind the operator sets its own, on OpenShift `restricted-v2` assigns
  one (in the test's namespace that is 999, the range `deploy.sh` sets for
  PostgreSQL after SA-10153; ⚠️ whether Red Hat's PgBouncer runs as 999 is
  shown by the first OpenShift run, not before).

**Open point for the owner** (ADR-012 open question 1): on 2026-12-11 the
owner said "build it". Rule 1(a) says the factory does not build what Red Hat
ships and we may use. This plan follows the rule and treats the instruction
as superseded, pending the owner's confirmation.

## Factory side

### 1. The images a chart needs

| Chart | Image | State |
|---|---|---|
| cert-manager | controller, webhook, cainjector | ✅ built, approved |
| cert-manager | ACME solver (`cert-manager-acmesolver`) | 🔨 in progress, through `/add-image` (same repository and commit, its own Go module) |
| cert-manager | start-up check | not built; off in the defaults (rule 17) |
| CloudNativePG | operator (also the init container of every PostgreSQL and Pooler pod) | ✅ built, approved |
| CloudNativePG | PostgreSQL | ✅ Red Hat's, approved. ⚠️ two digests (above) |
| CloudNativePG | PgBouncer | ✅ Red Hat's, approved 2026-12-11, tested with our operator on kind |

For each later chart, the first step is this table: read upstream's chart,
list every image it can start, and admit, find at Red Hat, or switch off
what is missing.

### 2. A check the product's CI can run against a rendered chart

**What exists today** (callable from a checkout of this public repository):

| What | How | Note |
|---|---|---|
| Is this image approved? | `scripts/approved.sh check <reference>...` | Exit 1 and one line per reference that is not: no digest, a digest not on the list, a registry not on the list. Needs a container engine (it reads YAML through the pinned yq) |
| The newest approved digest of an entry | `scripts/approved.sh newest <name>` | What a wrapper's default should be |
| What a product runs, against the list | `scripts/approved.sh report <in-use file>` | Counts per decision |
| The no-internet NetworkPolicy | `scripts/smoke-test.sh --render-policy <API server address>...` | For pods labelled `stakater.com/no-internet: "true"` |
| What each image must do | `images/<name>/functional/test.sh`, with `TEST_NAMESPACE`, `TEST_IMAGE`, `TEST_TIMEOUT` and the pins of `tools.env` | Needs only `kubectl` and its namespace. Written for the factory's own deploy (object names, labels); ⚠️ whether each passes unchanged against a product's wrapper is not tried |

**What would need writing** (a plan; nothing below exists, and none is
started before the owner answers ADR-012 open question 4):

| Script | Does |
|---|---|
| `scripts/chart-images.sh check <render.yaml> [<Chart.yaml>]` | Reads a rendered chart from a file. Collects every image reference: pod image fields (hooks included), and any string in arguments, environment and ConfigMap data that parses as an image reference. Fails on a reference by tag only or without a registry; runs `approved.sh check` on each. With a `Chart.yaml`: compares with its `helm.sh/images` annotation both ways (rule 8), `runtime` entries exempt from "must be in the render" but still approved |
| `scripts/chart-policy.sh <render.yaml> [<exceptions dir>]` | Rule 10: the Kyverno CLI, from an image pinned in `tools.env`, with policies kept in `policies/` (copied unchanged from `kyverno/policies` at a recorded commit, plus ours: no fixed UID). Fails closed; a stale exception fails |

Both take a file, not a chart: the product renders its wrapper its own way
(`helm template`, with its own dependency fetch) and hands over the output.
That keeps the factory's scripts free of any knowledge of the product's
repository. The product's CI gets them by checking out this repository at a
pinned commit, as it can for `approved.sh` (SA-9804).

Not planned here: anything that fetches, packages, pushes or signs a chart.

### 3. The image list per chart

The list itself lives in the product's wrapper (rule 7). The factory's part
is the finding it is written from: per chart, every image, how it is
started, and what sets it. For the first two charts that is the two tables
above. As the annotation, with digests shortened here only:

```yaml
# In the wrapper's Chart.yaml. HIP-0015 defines name and image; "startedBy"
# and "setBy" are ours, and a tool that reads the annotation ignores them. ⚠️ Not tried.
annotations:
  helm.sh/images: |
    - name: cert-manager-controller
      image: ghcr.io/stakater/ubi/cert-manager-controller@sha256:85979342...
      startedBy: render
    - name: cert-manager-acmesolver
      image: ghcr.io/stakater/ubi/cert-manager-acmesolver@sha256:...
      startedBy: argument            # --acme-http01-solver-image on the controller
      setBy: acmesolver.image
    # ... webhook, cainjector ...
```

```yaml
    - name: cloudnative-pg
      image: ghcr.io/stakater/ubi/cloudnative-pg@sha256:...
      startedBy: render               # and argument: OPERATOR_IMAGE_NAME
    - name: postgresql
      image: registry.access.redhat.com/hi/postgresql@sha256:...
      startedBy: runtime
      setBy: config.data.POSTGRES_IMAGE_NAME
    - name: pgbouncer
      image: registry.access.redhat.com/hi/pgbouncer@sha256:852dbb57...
      startedBy: runtime
      setBy: config.data.PGBOUNCER_IMAGE_NAME
```

## Product side: one pull request per chart

Opened, reviewed and merged by people in the product's repository. Each
pull request, and nothing more (ADR-012 rule 2):

1. **The upstream chart pinned** by exact version, with the `.tgz` SHA-256
   recorded and checked (rule 5). The checksums are in the tables above.
2. **Every image an approved digest, as the wrapper's default** (rule 6),
   under whatever key the wrapper already nests upstream's values. No
   dependency is renamed and no alias added or removed.
3. **The image list** as the `helm.sh/images` annotation (rule 7).
4. **The ledger**: each override of an image, a security setting, CRD
   handling or a switched-off component, with its reason (rule 9).
5. **The checks in its CI**: `approved.sh check` on the render (exists);
   the list and the policy check when they exist (factory side, part 2).
6. **The install and upgrade test** with no route to the internet (rule 11,
   SA-10146), on kind; on OpenShift where the product has a cluster for it.
7. **Evidence in the pull request**: the render before and after differs
   only in images and the recorded overrides; what the wrapper pinned
   before (ADR-012 risk 1).

### cert-manager (being prepared)

- Images: controller, webhook, cainjector at their approved digests through
  `image.repository` and `image.digest` (and `webhook.`, `cainjector.`); no
  `tag`. All five image values accept a digest ✅.
- The ACME solver: `acmesolver.image.*` at the approved digest of
  `cert-manager-acmesolver` once it is published. Until then the pull
  request either waits, or leaves upstream's reference and says so in the
  ledger as a dated exception (rule 6); never silently.
- `startupapicheck.enabled: false` stays (rule 17), with its reason in the
  ledger: the image is not built; the install test makes the same check.
- CRDs: as the wrapper has them today. On OpenShift SCO uses Red Hat's
  cert-manager Operator, not this chart (rule 13).
- Policy: upstream's defaults already meet restricted pod security on paper;
  expected exceptions are the service-account token on the three
  Deployments, each because it uses the Kubernetes API.
- To answer in the pull request: do the pods run exactly the approved
  digests; does an upgrade from the current release change anything but
  images; what is left after uninstall (the kept CRDs, the Roles in
  `kube-system`).

### CloudNativePG (being prepared)

- The chart must follow the image: chart 0.29.2 for operator 1.30.2.
- The operator's digest through `image.repository` and `image.tag` set to
  `<tag>@sha256:<digest>` (the chart has no `image.digest`): recorded in the
  ledger as a trick, and `image.digest` to be offered upstream by a person,
  after reading that project's contribution and AI policy.
- `config.data.POSTGRES_IMAGE_NAME`: Red Hat's PostgreSQL at its approved
  digest. The ledger says what a chart default cannot carry: every Cluster
  needs `postgresUID: 999` and `postgresGID: 999`, and on OpenShift the
  namespace's UID range must be 999/1 (SA-10153).
- `config.data.PGBOUNCER_IMAGE_NAME`: Red Hat's PgBouncer at its approved
  digest (rule 19; open question 1).
- The fixed `runAsUser: 10001` and `runAsGroup: 10001` removed from the
  defaults for OpenShift, if a `null` override of a subchart's default works
  (risk 6); otherwise a value offered upstream and a recorded exception.
- To answer in the pull request: does the operator, installed by the chart,
  start PostgreSQL and PgBouncer from the two configured images with no
  image named in the Cluster or the Pooler; what differs from the release
  manifest the factory's test applies.

### The other wrappers

21 more, among them Crossplane, OpenBao, NetBird, STUNner, kcp-operator,
OpenCost and Pushgateway. Order: charts whose images are all approved first
(`approved.sh report`), then those that need an image built or found
(SA-10161). Each starts with its findings added to this file, and with its
chart's licence checked (`docs/licences.md`, "Helm charts").

## Checks (red first)

Done in this change, in `images/cloudnative-pg/functional/test.bats`: the
Pooler cases above. Red: with `PGBOUNCER_IMAGE` pointing at an image that is
not PgBouncer, the first Pooler case fails (the pod never becomes ready);
and the smoke test's own control still fails the whole file when the
operator's image does nothing. ⚠️ The first of these was not run: a kind
cluster under amd64 emulation on the workstation did not get as far as the
operator starting (2026-12-11, two tries), so the pull request's CI run on
kind is the evidence that the cases pass, and nothing yet shows them fail.

For the scripts of "Factory side", part 2, when they are written: each check
is a failing case in `tests/run.sh` first, with fixture renders under
`tests/fixtures/charts/` (plain YAML files, so no test needs Helm or the
network). Carried over from the first version of this plan:

`chart-images.sh check`:

1. A render whose images are all approved digests (a fixture list) passes.
2. An image by tag only, with `latest`, or with no registry fails, and the
   message names it.
3. An image whose digest is not on the approved list fails.
4. An image handed over as an argument or in a ConfigMap is found; a hook's
   image is found.
5. With an annotation: an image in the render and not in the list fails; a
   `render`, `hook` or `argument` entry no longer rendered fails; a
   `runtime` or `argument` entry with no `setBy` fails; a `runtime` entry
   that is not approved fails.
6. An empty or unreadable render fails ("cannot run" is a failure).

`chart-policy.sh`:

7. One fixture per policy fails it (privileged; writable root file system;
   tag-only image; fixed `runAsUser`; a token mounted with no exception);
   the same fixture with a matching exception passes; an exception that
   matches nothing fails; an empty policy directory fails.

Dropped with the withdrawn pieces: the checks of the manifest
(`check-chart.sh`), the fetch, the render comparison, packaging, the emitted
lists for other tools, the chart test's own fixtures, the push,
`approved/charts.yaml`, and the chart workflow.

Where no automated check is possible from here: that a product's wrapper
follows the rules (its CI's evidence, not ours), and that a hardened wrapper
installs from a mirror on a disconnected cluster (story P.3's kind of proof).

## Steps, in order

| # | Where | What | State |
|---|---|---|---|
| 1 | factory | ADR-012 revision 2, this plan, the roadmap; chart licences documented | this change |
| 2 | factory | PgBouncer: Red Hat's, pinned, approved, tested with our operator | this change; ⚠️ OpenShift evidence comes with the first run there |
| 3 | factory | `cert-manager-acmesolver` built, published, approved | 🔨 in progress |
| 4 | product | The cert-manager pull request | being prepared |
| 5 | product | The CloudNativePG pull request | being prepared |
| 6 | factory | `chart-images.sh check`, red first (checks 1 to 6) | after the owner's answer to open question 4 |
| 7 | factory | A spike on the Kyverno CLI offline (which policy form, how exceptions are passed), then `chart-policy.sh`, red first (check 7) | after 6 |
| 8 | both | The next wrappers, one at a time: findings here, then the pull request there | after 4 and 5 have shown the shape works |

Steps 4 and 5 do not wait for 6 and 7: `approved.sh check` exists, and the
list and the policy check are added to the wrappers' CI when they exist.

## Human steps and outward-facing actions

| Who | What |
|---|---|
| Owner | Confirm Red Hat's PgBouncer in place of a build (ADR-012 open question 1) |
| Owner | Answer ADR-012's open questions 2 to 5; sign off the chart licences that need it (`docs/licences.md`) |
| Owner | Record when and how the questions to Red Hat were sent, and the answer (ADR-012, questions 6 to 8) |
| A person | Accept ADR-012 revision 2 by reviewing its pull request (ADR-001) |
| A person | Merge this change. It touches `images/cloudnative-pg/`, so the merge runs that image's publish pipeline, with its OpenShift test |
| People in the product's repository | Open, review and merge each chart's pull request |
| A person | Open the pull request upstream that adds `image.digest` to CloudNativePG's chart, after reading that project's contribution and AI policy; disclose AI help as it requires |

An agent does none of these.

## Out of scope

- **A chart published by the factory** (ADR-012 rule 4): a later, separate
  decision, for an upstream chart no product wraps or for charts offered
  outside a product.
- **Red Hat chart certification** (rule 14). Images stay certified one by one.
- **The product's own configuration** in its wrappers, and its charts'
  release, signing and versioning.
- **A release bundle per product** (charts and images in one archive), and
  the lists other mirroring tools read (ImagesLock, `ImageSetConfiguration`,
  Hauler): the product's, generated from the annotation.
- **Admission control on clusters** (SA-9811): the layer that catches an
  operator starting an image no list names.
- **arm64** (ADR-002 rule 8).
- **Proving an install from a mirror** on a disconnected cluster (story P.3).

## Done means

For the two first charts: each wrapper's default render names only approved
digests, the solver, PostgreSQL and PgBouncer included; each carries its
image list and its ledger; each has an install and upgrade test with no
route to the internet in its CI; and its pull request is merged in the
product. In the factory: `cert-manager-acmesolver` is published and approved;
the Pooler cases have a passing kind run and a passing OpenShift run in the
test history; ADR-012 revision 2 is accepted and its open question 1
answered. The reusable checks (steps 6 and 7) are done when their cases in
`tests/run.sh` are green and one wrapper's CI calls them.

Mechanically for this change: `make verify` green; `scripts/check-public.sh`
green; the pull request's `cloudnative-pg` job green on kind.
