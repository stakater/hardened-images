# C.1 — the upstream Helm charts a product deploys are hardened, pinned and air-gap ready

Story: `docs/roadmap.md` C.1 (👍 approved by the owner 2026-12-10: "start with
cert-manager and CloudNativePG; first document thoroughly"). Decision:
[ADR-012](../adr/ADR-012-hardened-helm-charts.md) (Proposed). Driver: the
owner's request of 2026-12-10, after the review of SCO's air-gapped install
(ADR-011) found charts still pulling upstream's builds of images the factory
already rebuilds. ⚠️ No Jira key yet: the epic it belongs under is the
owner's to name.

**Nothing in this document is built.** It was written on 2026-12-11 from the
repository as it was that day and from the upstream charts themselves. Facts
marked ✅ were read or tried that day (the command or the path is given); ⚠️
marks what was not, with what would check it.

## Why (one paragraph)

The factory publishes a certified, digest-pinned image of cert-manager's
controller, and the chart that installs cert-manager still names
`quay.io/jetstack/cert-manager-controller:v1.21.3`. Whether a customer runs
our image depends on five `--set` flags in each product's configuration, and
whether an air-gapped customer can install at all depends on their mirroring
tool finding the same images the install will ask for. oc-mirror renders a
chart with its default values and nothing else (`docs/references.md` §25), so
overrides kept beside a chart are invisible to it. Images an operator starts
(PostgreSQL under CloudNativePG) are in no render. And nothing checks a
chart's security settings before a customer's cluster does. A product ships
charts, so the factory's promise stops one step short until the chart is an
artifact it builds, checks, tests and signs like an image.

## Governing constraints

- **ADR-012** (this story's decision): every rule there is a requirement here.
  Rule numbers below are ADR-012's.
- **ADR-002 rule 1** (admission): a chart is admitted because a product
  deploys it. Both first charts are SCO's (`approved/in-use/sco.yaml`).
  Building an image the chart needs (the ACME solver) is its own admission.
- **ADR-002 rule 2 / ADR-003 decision 6**: the smallest recorded deviation,
  offered upstream. For a chart: overrides, then a patch, then a dated fork.
- **ADR-002 rule 7** (no invention): each part names its reference
  (`docs/references.md` §25); what has none is listed under *Prior art*.
- **ADR-002 rule 8**: `linux/amd64` only; the image lists are amd64 digests.
- **ADR-003 decision 3** (no network in the build): fetching upstream's chart
  is the one networked step; render, gates and packaging run with it off.
- **ADR-004 / CLAUDE.md invariant 3**: every tool is a container image pinned
  by digest in `tools.env`.
- **ADR-007** (one step, one script; workflows only call scripts) and
  **rev 6 rules 1 to 3** (a test touches only what it created; never installs
  a CRD the cluster has; reads no secret outside its project).
- **ADR-008**: cosign keyless on the digest; exceptions are recorded, with a
  reason, never an ignore file.
- **ADR-010**: a functional test with a control; "passes" claims only what
  was run; OpenShift is claimed only from the test history.
- **ADR-011 decision 6**: `scripts/approved.sh check` is the one answer to
  "is this image approved?".
- **`docs/hardened-actions.md`**: any new workflow uses only
  `stakater/actions/<name>@<full sha>`, least permissions, and passes zizmor
  the first time.
- **CLAUDE.md boundaries**: merging to `main` publishes; public visibility is
  the owner's per-artifact decision; a public repository names no private
  one; scripts run on bash 3.2 and bash 5; a check that cannot run fails.

## Prior art

`docs/references.md` §25: Big Bang's passthrough chart, ledger and image
annotation; oc-mirror v2's collector; Zarf, Hauler and imgpkg; chart-testing;
Big Bang's package CI; Kyverno's policy library; kubescape; chart-verifier;
Helm OCI with cosign; HIP-0015.

Parts with **no reference** (ADR-002 rule 7: named as risks):

- The control that swaps one image value for a do-nothing image through the
  chart. Ours, from ADR-010 decision 9.
- Checking the image list **both ways** against the render, and classing
  images as `render`, `hook`, `argument` or `runtime`. Big Bang declares the
  list; nothing we read checks it against a render.
- Running the policy gate on the plain render **and** the patched render.
- No dependency alias (ADR-012 rule 2): a deliberate difference from Big
  Bang, backed by a render comparison (below).

## What was read and tried, 2026-12-11

Helm 3.15.2 on a workstation, reading only; nothing was installed on a
cluster and nothing pushed.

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
| ACME HTTP-01 solver | `quay.io/jetstack/cert-manager-acmesolver:v1.21.3` | `acmesolver.image.*` | **argument**: `--acme-http01-solver-image=` on the controller; the controller starts a pod from it for each HTTP-01 challenge | **not built** |
| start-up API check | `quay.io/jetstack/cert-manager-startupapicheck:v1.21.3` | `startupapicheck.image.*`; `startupapicheck.enabled` (default `true`) | **hook** (Job, `post-install`) | **not built** |

- ✅ For each component, `image.*` is: `name`, `repository` (a full override),
  `registry` (deprecated: it is *prepended*), `tag`, `digest`, `pullPolicy`
  (`values.schema.json`). Top level: `imageRegistry: quay.io`,
  `imageNamespace: jetstack`.
- ✅ **Every one of the five accepts a digest.** With `repository` and
  `digest` set and no `tag`, the chart renders `<repository>@sha256:...` for
  all five, the solver argument included (`helm template --set ...`, tried).
  With both `tag` and `digest` it renders `<repository>:<tag>@<digest>`
  (`templates/_helpers.tpl`, `cert-manager.image`).
- **The two unbuilt images.** `image.yaml` says why they were left out: SCO's
  values turn `startupapicheck` off, and SCO uses DNS-01 issuers only, so the
  solver never runs. That was right for a test fixture. A published chart is
  different: the solver's reference is **always** rendered, and it cannot be
  switched off. With upstream's default, the first HTTP-01 challenge on a
  customer's cluster pulls upstream's image by tag. Both are in the same
  repository at the same commit, each its own Go module ✅
  (`cmd/acmesolver/go.mod`, `cmd/startupapicheck/go.mod` at commit
  `925c2228`, `gh api`). ADR-012 open questions 1 and 2; this plan assumes
  the recommendation (build the solver; start-up check off) and step 2 does
  not start until the owner has answered.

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
(`deploy.sh` says the same). What our overrides change is the images, the
CRDs and the start-up check; whether network policies become a default is a
spike question.

**CRDs** ✅. Six, templated (`templates/crd-*.yaml`), guarded by
`crds.enabled` (default `false`; the deprecated `installCRDs` does the same)
and annotated `helm.sh/resource-policy: keep` when `crds.keep` (default
`true`). The default render has no CRDs; with `crds.enabled=true` it has six.

**Other defaults a test must know** ✅: `global.leaderElection.namespace:
kube-system`, so the chart makes Roles and RoleBindings in `kube-system` (the
image test moves it to the test namespace). The render has 13 ClusterRoles,
10 ClusterRoleBindings and two webhook configurations: all cluster-scoped,
all to be removed by name after a test.

**The wrapper renders the same objects** ✅. A wrapper whose dependency is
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
| PgBouncer, for each `Pooler` resource | `ghcr.io/cloudnative-pg/pgbouncer:1.26.1`, compiled in ✅ | `PGBOUNCER_IMAGE_NAME` → `config.data.PGBOUNCER_IMAGE_NAME` | **runtime** | **none**: not built, not on the approved list. ⚠️ Whether Red Hat ships one under `hi/`, and whether a product creates Poolers, not checked (ADR-012 open question 3) |

- **A digest for the operator, without a digest key.** The template is
  `"{{ .Values.image.repository }}:{{ .Values.image.tag | default .Chart.AppVersion }}"`.
  Setting `image.tag` to `v1.30.2-3@sha256:<digest>` renders
  `ghcr.io/stakater/ubi/cloudnative-pg:v1.30.2-3@sha256:<digest>` in both
  places ✅ (tried). It works and the schema allows it (`tag` is any string),
  but it is a trick: an override in the ledger with that reason, and an
  `image.digest` value to offer upstream (ADR-012 rule 4a; a person opens
  that pull request, after reading the upstream's contribution and AI policy).
- **Two PostgreSQL facts a chart default cannot carry.** Red Hat's image runs
  as user 999, so every Cluster needs `postgresUID: 999` and `postgresGID:
  999` (`images/cloudnative-pg/functional/test.bats`, `apply_cluster`), and
  on OpenShift the operator leaves the UID to the SCC, so the namespace's UID
  range must be 999/1 (`smoke/deploy.sh`, SA-10153). The chart's notes and
  `chart.yaml` must say both; the functional test sets both.
- ⚠️ **The approved digest and the tested digest of PostgreSQL differ.**
  `approved/images.yaml` approves `hi/postgresql`
  `sha256:03367bd6...` ("18 (18.7, latest on 2026-12-03)"); `tools.env`
  pins `18.7@sha256:82aa15b3...`. The chart's default must be an approved
  digest, and the test must run that digest. Which of the two is current,
  and whether one is an index and the other a platform manifest, was not
  checked: `skopeo inspect --raw` on both settles it.
- The Barman Cloud plugin is a separate upstream chart
  (`plugin-barman-cloud`, in the same charts repository) and its sidecar
  image is not built (roadmap, story Y.1). Not part of this story.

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
because it does not use the chart. Our default must remove both keys
(ADR-012 rule 11), which needs a `null` override of a subchart's default ⚠️
(risk 9).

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
are to be expected in step 8.

**The wrapper renders the same objects** ✅: no differing line, as for
cert-manager.

### Where the chart is published

✅ `oci://ghcr.io/stakater/charts/reloader` exists and is public (Stakater's
own chart, version 2.2.21). ✅ `ghcr.io/stakater/charts/cert-manager`
answered `403 denied`, where `ghcr.io/stakater/charts/cloudnative-pg`
answered `404 name unknown`. ⚠️ Read as: a private package of that name
exists. Hence `ghcr.io/stakater/hardened-charts/<name>` (ADR-012 rule 19).

## Design

### Layout

```
charts/<name>/chart.yaml          the manifest (ADR-012 rule 6)
charts/<name>/chart/Chart.yaml    the wrapper: one dependency, upstream's chart, no alias
charts/<name>/chart/values.yaml   our overrides, under the upstream chart's name; nothing else
charts/<name>/chart/templates/    optional: objects the wrapper adds (rule 4b)
charts/<name>/patches/*.yaml      optional post-render patches (rule 5)
charts/<name>/exceptions/*.yaml   optional Kyverno PolicyExceptions (rule 12)
charts/<name>/test/values.yaml    test-only values: labels, nothing else
charts/<name>/test/test.sh        what to run after install: the images' functional tests, in order
charts/<name>/test/cleanup.sh     removes what the install left outside the namespace
charts/<name>/test/crd-groups.txt the API groups of the CRDs it installs (ADR-007 rev 6 rule 2)
policies/kyverno/                 policies copied unchanged from kyverno/policies, with UPSTREAM (the commit)
policies/stakater/                our own (no fixed UID; no tag-only image)
approved/charts.yaml              approved chart digests (rule 22)
```

`charts/cert-manager/chart.yaml`, as it would be (digests shortened here
only; the file holds them whole; the solver's entry assumes open question 1):

```yaml
kind: chart
name: cert-manager
description: cert-manager, installed from upstream's chart with Stakater's certified builds as its defaults.
upstream:
  chart: cert-manager
  # renovate: datasource=helm registryUrl=https://charts.jetstack.io depName=cert-manager
  version: v1.21.3
  appVersion: v1.21.3            # must equal images/cert-manager-*/image.yaml upstream.version
  url: https://charts.jetstack.io/charts/cert-manager-v1.21.3.tgz
  sha256: 9ec67938b2981d8b333af61b3fcf53e26b4f6f5deb7ccda3de4ea116bb373a17
  oci: quay.io/jetstack/charts/cert-manager@sha256:e482675a...
  license: Apache-2.0
overrides:
  - path: cert-manager.image.repository
    reason: our build of the controller (images/cert-manager-controller)
  - path: cert-manager.image.digest
    reason: by digest, on the approved list
  # ... webhook, cainjector, acmesolver the same ...
  - path: cert-manager.crds.enabled
    reason: a chart that installs no CRDs does not install with its defaults (rule 18)
  - path: cert-manager.startupapicheck.enabled
    reason: its image is not built; the chart test makes the same check (open question 2)
images:
  - name: cert-manager-controller
    image: ghcr.io/stakater/ubi/cert-manager-controller@sha256:85979342...
    startedBy: render
    setBy: cert-manager.image
  - name: cert-manager-acmesolver
    image: ghcr.io/stakater/ubi/cert-manager-acmesolver@sha256:...
    startedBy: argument
    setBy: cert-manager.acmesolver.image
    shownBy: test "an HTTP-01 challenge starts a solver pod at this digest"
  # ... webhook, cainjector ...
policy:
  exceptions:
    - policy: restrict-sa-automount-sa-token   # the library's name on 2026-12-11 (other-vpol/); confirmed in step 0
      objects: [Deployment/cert-manager, Deployment/cert-manager-webhook, Deployment/cert-manager-cainjector]
      reason: each uses the Kubernetes API
notInstallBeside:
  - Red Hat's cert-manager Operator for OpenShift (it serves the same CRDs)
test:
  functional: [cert-manager-controller, cert-manager-cainjector, cert-manager-webhook]
publish:
  visibility: private            # public is the owner's decision (rule 20)
consumers:
  - stakater-cloud-orchestrator  # on vanilla Kubernetes
```

### Scripts (one step, one script)

| Script | Does | Network |
|---|---|---|
| `scripts/check-chart.sh <dir>` | The static rules: manifest fields; `overrides` equals the paths `values.yaml` sets; one dependency, no alias, its version equal to `upstream.version`; every image by digest and approved (`approved.sh check`); `runtime` and `argument` entries have `setBy`; patches and exceptions listed both ways; application version equal to the images' | none |
| `scripts/fetch-chart.sh <name>` | Downloads upstream's `.tgz` into `.ctx/charts/`, refuses any checksum but the pinned one; where `upstream.oci` is set, also checks the registry still serves that digest | **yes, the only one** |
| `scripts/render-chart.sh <name>` | `helm template` of the wrapper with its defaults, to `.ctx/charts/<name>/render.yaml`; again with each patch applied; compares the render with upstream's own render under the same values (rule 2) | off |
| `scripts/chart-images.sh check <name>` | Rule 9: the list against the render, both ways | off |
| `scripts/chart-images.sh emit <name>` | Rule 10: the annotation, the ImagesLock, the `ImageSetConfiguration`, the Hauler manifest | off |
| `scripts/chart-policy.sh <name>` | Rule 11 and 12: Kyverno CLI on both renders, with the chart's exceptions; fails closed; a stale exception fails | off |
| `scripts/chart-kubescape.sh <name>` | Rule 13: the NSA framework report, written beside the render; never fails the build on a score | off |
| `scripts/package-chart.sh <name> <n>` | Stamps the version `<upstream>-<n>` and the annotation, `helm package`, then checks the packaged upstream files against the pinned archive | off |
| `scripts/chart-test.sh <name> <package>` | Rules 15 and 16 on the current cluster: namespace under restricted pod security, the no-internet policy, `helm install`, `test/test.sh`, the control per image, the upgrade, `test/cleanup.sh`, leftovers | cluster only |
| `scripts/chart-test-kind.sh` | The same on a throwaway kind cluster, as `smoke-kind.sh` does for an image | cluster only |
| `scripts/push-chart.sh` | `helm push` to the OCI path; refuses an existing tag (`assert-tag-free.sh`); prints the digest reference | registry |

Reused unchanged: `scripts/lib.sh` (the engine, `delete_run_objects`),
`approved.sh check`, `next-release.sh` and `list-tags.sh`,
`assert-visibility.sh`, `bats.sh`, `functional-lib.sh`, `platform-info.sh`,
`test-result.sh`, the no-internet policy of `smoke-test.sh` (moved into
`lib.sh` if it has to be shared, not copied). Extended:
`approved.sh` reads `approved/charts.yaml`; `approved-add.sh` and
`approved-pr.sh` add a published chart digest; `pr-images.sh` learns which
charts a pull request can affect (a chart's own directory, the images in its
list, the shared scripts).

Not written: a scaffold (`new-chart.sh`). Two charts do not need one.

### Make and CI

- `make verify` gains `check-charts` (`check-chart.sh` on every
  `charts/<name>/`) and the new cases in `tests/run.sh`. It still needs no
  network beyond its tool images.
- `make chart CHART=<name>`: fetch → check → render → images → policy →
  kubescape → package → test on kind. `make chart-render CHART=<name>` stops
  before the cluster.
- `.github/workflows/charts.yaml`: on a pull request that touches a chart or
  what it uses, one job per affected chart runs `make chart`. It has no
  registry write permission and no secret.
- `publish.yaml`, on a merge to `main` that touched a chart: the same build,
  then `push-chart.sh`, cosign and provenance on the digest, the test-result
  attestation, the OpenShift run on the self-hosted runner under the cluster
  lock (story P.2h), a record in the test history (ADR-010 decision 11), and
  the chart's digest onto the rolling `auto/approved` pull request.
- The daily re-test (`retest.yaml`) installs each published chart digest
  again, as it does images.
- Tool pins to add to `tools.env`, by digest, each with its Renovate line:
  the Kyverno CLI, chart-testing, kubescape. ⚠️ Which image and version of
  each is chosen in step 0; none was pulled for this document. oc-mirror,
  Hauler and imgpkg are needed only to check the emitted lists (step 3).

### Not changing

The image pipeline, `image.yaml`'s schema, `approved/images.yaml`'s shape,
anything at Red Hat (no component, no submission: rule 25), and any
product's repository (step 7 is a pull request by a person).

## Checks (red first)

Each is a failing case in `tests/run.sh`, with fixtures under
`tests/fixtures/charts/`, written and seen to fail before the script that
makes it pass. The fixture chart is a small chart of our own with one
Deployment, one hook Job and one image argument, so no test needs the
network.

`check-chart.sh` (step 1):

1. A valid fixture chart directory passes.
2. A manifest with no `upstream.sha256`, or no `upstream.version`, fails,
   and the message names the field.
3. A value set in `values.yaml` and absent from `overrides` fails; an
   override listed and not set fails; each names the path.
4. An image by tag only, with `latest`, or with no registry fails.
5. An image whose digest is not on the approved list (a fixture list) fails;
   a `runtime` or `argument` entry with no `setBy` fails.
6. A wrapper with a dependency alias, with two dependencies, or whose
   dependency version differs from `upstream.version`, fails.
7. A patch file not listed in the manifest, or listed and missing, fails; a
   `fork` entry without a date and an upstream pull request fails.

`fetch-chart.sh` (step 2):

8. An archive with another checksum is refused and nothing is left in the
   cache; the right one is accepted (served from a `file://` fixture).

`render-chart.sh` (step 2):

9. It renders with the container's network off; with the archive missing it
   fails and does not fetch.
10. A wrapper that renders differently from upstream's chart under the same
    values (the fixture adds an alias) fails.

`chart-images.sh check` and `chart-policy.sh` (step 2):

11. An image in the render and not in the list fails; a `render` entry no
    longer rendered fails; an image handed over as an argument is found; a
    hook's image is found and must be listed as `hook`. For the policy gate,
    one fixture per policy fails it (privileged; writable root file system;
    tag-only image; fixed `runAsUser`; a token mounted with no exception);
    the same fixture with a matching exception passes; an exception that
    matches nothing fails; an empty policy directory fails ("cannot run"
    is a failure).

`package-chart.sh` and `chart-images.sh emit` (step 3):

12. The packaged chart's upstream files equal the pinned archive's, file by
    file; a package with one changed upstream file fails. The version is
    `<upstream>-<n>`. The `helm.sh/images` annotation equals the list.
13. Each of the four emitted lists holds every digest of the manifest's list
    and no reference without a digest.

`chart-test.sh` (step 4; needs a cluster, so a `make test-chart` beside
`make test-smoke`, run in CI, not in `make verify`):

14. The test **fails** for a fixture chart whose image value points at a
    do-nothing image; for one whose pod needs the internet to become ready;
    for one that leaves a CRD behind; and for one whose install needs a
    value the defaults do not set.

`push-chart.sh`, `approved.sh`, workflows (steps 5 and 6):

15. Against a throwaway local registry (as `publish-rehearsal.sh`): a push
    prints a digest reference; a second push of the same version is refused.
16. `approved.sh check` passes for a chart digest in a fixture
    `approved/charts.yaml` and fails for one that is not; `lint` refuses a
    chart entry outside `ghcr.io/stakater/hardened-charts/`.
17. `charts.yaml` asks for no `packages: write` and names no secret; the
    existing rule (only `stakater/actions`, pinned by SHA) covers it.

Where no automated check is possible: that each emitted list works with its
tool (step 3: run by hand once per tool, recorded here); that the published
chart installs from a mirror (story P.3's kind of proof; out of scope).

## Steps, in order

Each step ends with something to show. A step is a pull request.

### Step 0 — spike on cert-manager (nothing kept but the answers)

On a throwaway kind cluster, with a hand-made wrapper. Each question is
answered with the command and its output, recorded in this file under
"Spike results" before step 1 starts. No script of the design is written.

1. **Digests.** Confirm on a cluster what the render showed: with our three
   approved digests, the pods run exactly those. (Answered for the render ✅;
   open for a running pod.)
2. **Which values harden it?** List every override needed, and nothing more.
   Expected: images, `crds.enabled`, `startupapicheck.enabled`. Do the
   chart's network policies (`networkPolicy.enabled`) work as a default with
   no route to the internet, and should they be one?
3. **What does Kyverno's restricted set report on the default render?**
   Choose the CLI image and the policy form (`ClusterPolicy` or
   `pod-security-vpol`) that applies to plain YAML offline, and how an
   exception is passed (ADR-012 risk 6). Expected failures: the token mount.
4. **What does kubescape's NSA framework report**, and is its output stable
   enough to attach?
5. **Does oc-mirror see our digests from the wrapper's defaults?** Run the
   pinned oc-mirror v2 against the packaged wrapper as a local chart, and
   against the OCI reference (risk 2). Does it list the solver (an argument)?
   Expected: no.
6. **Does the wrapper install as a release** under restricted pod security
   with only labels added (`test/values.yaml`), where the image test had to
   edit the render to add an init container? Is the no-internet policy
   provably in force before the install without that init container (a probe
   pod first)?
7. **`ct`**: does `ct lint` and `ct install` accept a wrapper whose
   dependency is fetched, not committed, and can `--upgrade` be used (risk
   7)? If not, the upgrade is our script.
8. **Upgrade**: from upstream's chart with upstream's images to the wrapper,
   same release name: does `helm upgrade` change anything but the images?
9. **`helm package`**: are the dependency's files in the package identical
   to the archive's (risk 8)?
10. **Leftovers**: after `helm uninstall`, what is left (the kept CRDs, the
    Roles in `kube-system`), and does `smoke/cleanup.sh` remove all of it?

**Demo:** the answers, and a go or no-go on the wrapper shape. A no-go on
question 5 or 8 goes back to the owner with ADR-012's "repackaged chart".

### Step 1 — the manifest and its static check

Checks 1 to 7; `scripts/check-chart.sh`; `charts/cert-manager/` (manifest and
wrapper); `make verify` runs it; `CLAUDE.md` layout and the README updated.
**Demo:** `make verify` fails on a wrapper with an undeclared override.

### Step 2 — fetch, render, image list, policy gate

Before it: the owner's answers to open questions 1 and 2, and, if the solver
is to be built, `images/cert-manager-acmesolver` through `/add-image`,
published and on the approved list. Checks 8 to 11; the four scripts; the
tool pins; `policies/`. **Demo:** `make chart-render CHART=cert-manager`
passes; with one image set back to upstream's tag it fails, naming the image.

### Step 3 — package and image lists

Checks 12 and 13; `package-chart.sh`; `chart-images.sh emit`. Each list tried
once with its tool against a local registry and the result recorded here.
**Demo:** the packaged chart, and `oc-mirror` (or the tool that worked in
step 0) mirroring exactly the list.

### Step 4 — the chart test on kind

Check 14; `chart-test.sh`, `chart-test-kind.sh`;
`charts/cert-manager/test/`. Reuses the three `functional/test.bats`, the
webhook probe and the cleanup (ADR-012 rule 16). Adds one case no image test
has: an HTTP-01 challenge starts a solver pod at the listed digest (only if
the solver is built). **Demo:** `make chart CHART=cert-manager` green; the
control red for each image in turn.

### Step 5 — pull requests build and test charts

Check 17; `charts.yaml`; `pr-images.sh`. Then the cert-manager images' smoke
tests and `stacks/cert-manager` install the hardened chart instead of their
own download (`deploy.sh` keeps its interface: the image under test replaces
one digest). **Demo:** a pull request that bumps one cert-manager image runs
the chart's test with it.

### Step 6 — publish

Checks 15 and 16; `push-chart.sh`; `approved/charts.yaml`; the publish job
with signature, provenance, test result, OpenShift run and test-history
record. Merging publishes: a person merges. **Demo:**
`ghcr.io/stakater/hardened-charts/cert-manager@sha256:...` verifies with
cosign, and the OpenShift run is in the test history.

### Step 7 — the product's pin

A person opens the pull request in the product (SCO's charts): the chart's
source, version and digest; the product's values for it moved under
`cert-manager:`; its image overrides deleted. Nothing else. **Demo:** the
product's own render shows only approved digests for cert-manager
(`approved.sh report`).

### Step 8 — CloudNativePG, end to end

Its own short spike first, recorded here:

1. Does the `null` override remove `runAsUser` and `runAsGroup` (risk 9)? If
   not, the value is offered upstream and an exception is recorded meanwhile.
2. Does the operator, installed by the chart, start PostgreSQL from
   `config.data.POSTGRES_IMAGE_NAME` with no `imageName` in the Cluster?
   (It still needs `postgresUID: 999`.)
3. What differs between the release manifest the image test applies and the
   chart's render (names, RBAC, the namespace), and does
   `functional/test.bats` pass unchanged against the chart's install?
4. On OpenShift: is the operator admitted under `restricted-v2` with the
   fixed UID removed, and do the PostgreSQL pods run with the namespace's
   range at 999/1?
5. Which PostgreSQL digest is approved and which is tested (above)?

Then steps 1 to 6 for `charts/cloudnative-pg/`, with these differences: the
`image.tag` trick recorded as an override, and `image.digest` offered
upstream by a person; two `runtime` entries (PostgreSQL; PgBouncer per open
question 3), each shown by the functional test running a pod at that digest;
the no-internet label reaches the PostgreSQL pods through the Cluster's
`inheritedMetadata`; `images/cloudnative-pg/smoke/deploy.sh` and
`images/plugin-barman-cloud/smoke/deploy.sh` move to the chart. **Demo:**
both charts published; the Barman plugin's test runs on the two together.

### Step 9 — a chart follows its images

ADR-012 rule 24: when the `auto/approved` pull request adds a digest for an
image a chart lists, a pull request bumps the chart (Renovate on
`charts/*/chart.yaml` and `values.yaml`, or a script beside
`approved-add.sh`; chosen then). Renovate follows upstream chart versions
through the `# renovate:` line. **Demo:** a republished cert-manager image
produces a chart pull request without a person writing it.

## Human steps and outward-facing actions

| Who | What |
|---|---|
| Owner | Answer ADR-012's open questions 1 to 8; name the Jira epic for C.1 |
| Owner | Record when and how the questions to Red Hat were sent, and the answer (ADR-012, questions 9 to 11) |
| Owner | Admit `cert-manager-acmesolver` (and a PgBouncer image, if Poolers are used): each is a permanent patching commitment |
| Owner | Decide each chart's visibility; make the GHCR package public by hand if so (a workflow cannot) |
| A person | Accept ADR-012 by reviewing its pull request (ADR-001) |
| A person | Merge to `main`: from step 6 on, a merge that touches a chart publishes it |
| A person | Open the pull request upstream that adds `image.digest` to CloudNativePG's chart, after reading that project's contribution and AI policy; disclose AI help as it requires |
| A person | Open and merge the pin pull request in each product (step 7) |
| An organisation owner | List the packages under `ghcr.io/stakater/charts/` to confirm why `cert-manager` there is denied |

An agent does none of these.

## Out of scope

- **Red Hat chart certification** (ADR-012 rule 25). Images stay certified
  one by one.
- **Stakater's own charts** and SCO's wrappers around its own components
  (rule 26): their repositories' pipelines.
- **The other upstream charts** (Crossplane, kcp, OpenBao, external-secrets,
  the Barman Cloud plugin): each is admitted after these two, as routine
  work once the pipeline exists, like `/add-image`.
- **A release bundle per product** (charts and images in one archive): the
  product's.
- **Admission control on clusters** (SA-9811): the layer that catches an
  operator starting an image no list names.
- **Renaming the repository** (rule 28).
- **arm64** (ADR-002 rule 8).
- **Proving an install from a mirror** on a disconnected cluster (story P.3
  does that for MTO and OpenCost).

## Done means

The roadmap's Done line: both charts are published at
`ghcr.io/stakater/hardened-charts/`, by digest, signed, with a test-result
attestation, on `approved/charts.yaml`; each one's default render names only
approved digests and passes the policy gate with every exception recorded;
each has a passing kind run and a passing OpenShift run in the test history;
each chart's pull-request pipeline has been seen to fail on a tag-only
image, an unapproved digest, a writable root file system and a do-nothing
image; the image lists are emitted and each has been used once with its
tool; and a pin pull request exists in the product.

Mechanically: checks 1 to 17 green; `make verify` green; README (status, how
it works), `CLAUDE.md` (layout, testing table), `docs/testing.md` and
`docs/setup.md` updated in the step that changes them; ADR-012 accepted, its
⚠️ risks 2 and 6 to 9 resolved by steps 0 and 8 and recorded with dates;
risks 1, 3, 4 and 5 either resolved or still marked.

## Spike results

None yet (step 0 has not run).
