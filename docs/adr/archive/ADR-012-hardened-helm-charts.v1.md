# ADR-012: Hardened Helm charts (kind: chart)

- **Status:** Proposed (accepted when its PR merges, per ADR-001). Nothing in it is built.
- **Date:** 2026-12-11
- **References:** `docs/references.md` §25. Big Bang's passthrough chart, per-package ledger and image annotation (source read ✅ on its GitHub mirror); oc-mirror v2's Helm collector (source read ✅); Kyverno CLI and policy library (✅); `helm/chart-testing` (✅); Red Hat chart-verifier (source read ✅); HIP-0015 (✅, a draft); Helm 4's change to post-renderers (✅). The two upstream charts this starts with were read and rendered on 2026-12-11 (§25, "The first two charts").
- **Story:** C.1 (`docs/roadmap.md`), approved by the owner on 2026-12-10: "start with cert-manager and CloudNativePG; first document thoroughly". Plan: `docs/planning/c1-hardened-charts.md`.

## Context

The factory hardens images. A product does not deploy images; it deploys charts, and most of them are upstream's. Between the image and the cluster sits a chart that nobody hardens:

- **The chart decides which image runs.** Upstream's cert-manager chart, rendered with its defaults, runs `quay.io/jetstack/cert-manager-controller:v1.21.3`: by tag, from the internet, upstream's build. Our certified build of the same version is used only if every consumer overrides five image values correctly, in every environment, for ever. The review of SCO's install (ADR-011) found the opposite: components the factory already rebuilds were still pulled from upstream.
- **Mirroring tools read the chart, not our overrides.** oc-mirror v2 renders a chart with its default values only and reads the image fields of the pods (§25). A values file kept beside the chart is invisible to it, so an OpenShift customer who mirrors "the chart" mirrors upstream's images, and the install then asks for ours.
- **Some images are in no render at all.** An operator starts them at run time: CloudNativePG starts PostgreSQL pods, cert-manager's controller starts an ACME solver pod from an image it is given as an argument. Tools that find images by rendering miss them (§25; ADR-011, consequences).
- **Nothing checks the chart's security settings** before a customer's admission controller does.

Today the images' own smoke tests already install these upstream charts and manifests (ADR-010 layer 5), each with its own pin and its own `--set` flags, as test fixtures. What a product ships is not what the factory tested.

## Decision

A third artifact kind, next to `container` and `xpkg` (ADR-005): **`chart`**, one directory per upstream chart under `charts/<name>/`.

### Shape

1. **A hardened chart is a wrapper chart.** It is a Helm chart of our own whose one dependency is upstream's chart, unmodified, and whose `values.yaml` holds our overrides. *Copied from Big Bang's passthrough chart (ADR-0005).* Why a wrapper and not a values file: the overrides become the chart's **defaults**, and defaults are all oc-mirror, Zarf and Hauler read. Why not a fork: rule 4.
2. **The dependency keeps upstream's name; there is no alias.** Big Bang aliases the dependency to `upstream`. Tried on 2026-12-11 with cert-manager v1.21.3 and CloudNativePG 0.29.2 (Helm 3.15.2): without an alias, the wrapper renders **exactly** what upstream's chart renders with the same values (no differing line outside Helm's `# Source:` comments); with `alias: upstream`, 760 lines differ, because the chart's name is part of every object's name and labels (`cert-manager-upstream-cainjector`, `app.kubernetes.io/name: upstream`). A product that moves from upstream's chart to ours must get the same objects, or the move is a migration. So our overrides sit under the upstream chart's own name (`cert-manager:`), and "the wrapper renders what upstream renders" is a check (rule 15).
3. **Upstream's chart is pinned by version and by digest, fetched and verified, not committed.** `chart.yaml` (rule 6) carries the version, the SHA-256 of the `.tgz`, and where it comes from. One script fetches it and refuses any other checksum; it is the only step that uses the network. Everything after it (render, gates, package) runs with the network off. Big Bang commits the `.tgz` "so packages install in an air-gap". We get that property another way: the chart we **publish** contains upstream's chart, so whoever installs ours fetches nothing from upstream. Not committing follows the factory's own rule for sources (ADR-003: pinned and fetched, never vendored), keeps unreviewable archives out of git, and lets Renovate bump a pin and a checksum. The cost: if upstream withdraws a chart version, a rebuild of that version fails; what was published stays.
4. **No forks.** What upstream's values cannot express is, in this order: (a) a value offered upstream; (b) an added template in the wrapper, which can add objects but not change upstream's; (c) a recorded post-render patch (rule 5); (d) a fork of the upstream chart, only as a dated exception in `chart.yaml` with its reason and the pull request that offers the change upstream. *Parallel to image deviations (ADR-002 rule 2, ADR-003 decision 6): the smallest recorded change, offered upstream, dropped when upstream has it.*
5. **A post-render patch is the consumer's to apply, so it may never carry an image or a security setting the gate relies on.** Helm applies a post-renderer at install time, on the installer's side; a chart cannot carry one that runs by itself, and oc-mirror never applies it. So a patch lives in `charts/<name>/patches/`, is listed in `chart.yaml` with its reason, is applied by our render, gates and tests, and is shipped inside the chart package for the product to apply (Flux `postRenderers`, Argo CD with Kustomize, or `helm --post-renderer`). The gates run **twice**: on the plain render, which must already pass rules 9 and 11, and on the patched render. A patch can therefore add something; it cannot be what makes the chart acceptable. ⚠️ No patch is needed yet for the first two charts as far as their values were read; the spike confirms.

### The ledger

6. **`charts/<name>/chart.yaml` is the chart's manifest**, as `image.yaml` is an image's. *Copied from Big Bang's per-package `DEVELOPMENT_MAINTENANCE.md`, made a file a check can read.* It records:
   - `kind: chart`, `name`, a description, `consumers`;
   - `upstream`: chart name, version, the `.tgz` SHA-256, its source (the HTTP URL and, where upstream publishes one, the OCI reference and digest), the application version, licence;
   - `overrides`: **every** value our `values.yaml` sets, by path, each with its reason;
   - `patches` and, if ever, the `fork` exception (rules 4 and 5);
   - `images`: the image list (rule 8);
   - `policy.exceptions` (rule 12) and `test` (rule 15);
   - `publish.visibility` (rule 20).

   The wrapper chart itself is in `charts/<name>/chart/` (`Chart.yaml`, `values.yaml`), a directory of its own because `chart.yaml` and Helm's `Chart.yaml` are the same name on a case-insensitive file system (macOS).
7. **The ledger and the chart may not disagree.** A value set in `values.yaml` and not listed under `overrides`, or listed and not set, fails `make verify`. So does an upstream default copied into `values.yaml` unchanged: we record what we change, never upstream's defaults (Big Bang's rule), so an upstream bump shows exactly what we still override.

### Images

8. **One explicit image list per chart, digests only.** `images:` in `chart.yaml` names every image the chart can cause to run: its job, the full reference **by digest**, the value path that sets it, and how it is started:
   - `render`: in a pod's image field of the default render;
   - `hook`: in a Helm hook (oc-mirror drops these);
   - `argument`: handed to a program as a flag or an environment variable (cert-manager's `--acme-http01-solver-image`, CloudNativePG's `OPERATOR_IMAGE_NAME`);
   - `runtime`: started by an operator and in no render (CloudNativePG's PostgreSQL and PgBouncer images).

   *Copied from Big Bang ADR-0008 and HIP-0015; "by digest only" from Carvel's ImagesLock.*
9. **The list is checked both ways, and against the approved list.**
   - Every image reference found in the default render (pod image fields, and any string that parses as an image reference in arguments, environment and ConfigMaps) must be in the list. An image in the render and not in the list fails.
   - Every `render`, `hook` and `argument` entry must be found in the render, at its digest. A listed image that is no longer rendered fails.
   - Every entry, `runtime` included, must pass `scripts/approved.sh check` (ADR-011 decision 6: one tool answers "is this image approved?"; no second copy of the list in a policy).
   - A `runtime` entry must name what makes the operator use it (a value, or a field of the custom resource), and the chart's functional test must show a pod running that digest. Rendering cannot see these, so a test must.

   An image the factory does not build and Red Hat does not ship has no approved digest, so the chart cannot be published until the image is built, or the part that starts it is turned off in our defaults (and recorded), or the owner records a dated exception. There is no silent fourth option.
10. **The list is emitted in the forms the mirroring tools read**, generated from `chart.yaml` and shipped inside the chart package (so the chart's digest and signature cover them):
    - the `helm.sh/images` annotation in the wrapper's `Chart.yaml` (HIP-0015; a draft since 2021, so the annotation may change name or shape ⚠️);
    - an ImagesLock (Carvel imgpkg);
    - an oc-mirror v2 `ImageSetConfiguration` that lists every image under `additionalImages`, by digest, so mirroring does not depend on oc-mirror rendering our chart at all;
    - a Hauler manifest.

    ⚠️ Only HIP-0015's format was read line by line (2026-12-11). The other three schemas are read from each tool's documentation in the step that writes them, and each file is checked by running its tool against it.

### Gates

11. **Policy runs on the rendered chart, offline, and fails closed.** The Kyverno CLI applies policies to `helm template` output; any failure fails the build. *Copied from Kyverno's policy library and Big Bang's Kyverno-Policies, which enforce the same set at admission.* The set:
    - Kubernetes pod security, level **restricted** (non-root, no privilege escalation, all capabilities dropped, seccomp `RuntimeDefault`, no host namespaces or host paths);
    - read-only root filesystem on every container;
    - no image by tag, `latest` or without a digest (the approved-list check of rule 9 is the registry rule);
    - no service-account token mounted into a pod that does not use the Kubernetes API;
    - ours, for OpenShift: no fixed `runAsUser`, `runAsGroup` or `fsGroup` in our defaults, because `restricted-v2` assigns them and refuses a UID outside the namespace's range. CloudNativePG's chart sets `runAsUser: 10001` by default (read 2026-12-11), so this rule has a first case.

    A check that cannot run fails (CLAUDE.md): no policy file, no render, or a Kyverno that exits without a result is a failure, not a pass.
12. **An exception is per chart, per policy, per object, with a reason**, in `chart.yaml` under `policy.exceptions`, applied as a Kyverno `PolicyException` in `charts/<name>/exceptions/`. An exception that matches nothing in the render fails (it is stale). *Big Bang: per-package exceptions with a reason.* Exceptions do not expire by date as CVE exceptions do (ADR-008), because they describe how the software works; they are re-validated on every upstream chart bump, as `not_affected` VEX statements are.
13. **kubescape's NSA framework is evidence, not the gate.** Its report is attached to the published chart. A score is not a pass/fail rule we can state in one sentence, and "hardened" needs a published definition to point at (the NSA/CISA guidance); the gate is the named policies of rule 11.
14. **Tools are container images pinned by digest in `tools.env`**, the repository's one place for a tool pin (ADR-004): Helm (already pinned, `HELM_IMAGE`), the Kyverno CLI, chart-testing and kubescape. The Kyverno policies are files in this repository, copied unchanged from `kyverno/policies` at a commit recorded beside them, plus our own; a gate must not fetch its rules at run time.

### Tests

15. **A chart is tested by installing it, the way a product will**: `helm install` of the packaged wrapper with its defaults, never a render edited by the test. *Copied from `helm/chart-testing` and Big Bang's package CI: lint, install, upgrade from the previous release, then test.* In order:
    1. **Static**, in `make verify`: the manifest's rules (6 to 9, as far as they need no render).
    2. **Lint and render**: `ct lint`; the render equals upstream's render with the same values (rule 2); the image list (rule 9); the policy gate (rule 11).
    3. **Install on kind**, in a namespace that enforces restricted pod security, with no route to the internet; then the functional tests; then the control.
    4. **Upgrade from the previous published version** of our chart to the new one, on kind, with the functional test before and after. The first release has no previous version of ours: it upgrades from upstream's chart at the same version with upstream's images, which is the move a product makes.
    5. **The same on the OpenShift test cluster**, published digests only, every pod admitted under `restricted-v2`, nothing left behind (ADR-007 rev 6). It gates nothing at Red Hat (rule 25); it is the evidence for "installs under `restricted-v2`".
16. **The functional test is the images' own, reused, and it has a control** (ADR-010 decisions 2, 3 and 9). A chart has no test of its own to invent: what the chart must prove is that the software it installs does its jobs, and each image already carries that test. Concretely, for the first two:
    - **cert-manager.** Today `images/cert-manager-controller/smoke/deploy.sh` (shared by the three images and by `stacks/cert-manager`) downloads upstream's chart v1.21.3 by checksum, renders it with `--set` flags for the three images, `crds.enabled=true` and `startupapicheck.enabled=false`, edits the render (UID, the no-internet init container) and applies it; then `images/cert-manager-{controller,cainjector,webhook}/functional/test.bats` run (a CA issuer chain; CA injection into a webhook configuration; the webhook refusing an invalid Certificate; each with its control), and `stacks/cert-manager/test.sh` checks that the three deployments run our three images and nothing else. The chart test reuses the three `functional/test.bats` unchanged, the stack's "our images and nothing else" check (extended to every image in the list), the webhook probe from `deploy.sh`, and `smoke/cleanup.sh` with `crd-groups.txt`. It replaces `deploy.sh`'s download, flags and edits with `helm install` of our chart. Once the chart exists, the stack and the three images' smoke tests install **it**, so there is one pin of upstream's chart, in `chart.yaml`, not one in a script.
    - **CloudNativePG.** Today `images/cloudnative-pg/smoke/deploy.sh` does **not** use the chart: it applies upstream's release manifest (`releases/cnpg-<version>.yaml` from the pinned source), rewritten with jq (namespace, image, `OPERATOR_IMAGE_NAME`, security context). So the chart has never been installed by the factory. The chart test reuses `images/cloudnative-pg/functional/test.bats` unchanged (the webhook refuses a bad Cluster; two instances on Red Hat's PostgreSQL; replication; failover; deletion; with its controls), the OpenShift step of `deploy.sh` (the namespace's UID range becomes 999/1 for Red Hat's PostgreSQL image, SA-10153), `smoke/cleanup.sh` and `crd-groups.txt`. `images/plugin-barman-cloud/smoke/deploy.sh` brings up cert-manager from upstream's chart and CloudNativePG through the script above, as fixtures; it moves to the two hardened charts, which makes it the first test that runs them together.
    - **The control.** The image tests' control replaces the image under test with one that does nothing and expects the test to fail (ADR-010 decision 9). The chart's control does the same through the chart: the same install with one image value pointing at the do-nothing image must fail the functional test, for each image in turn. That proves the test exercises the image the chart's value selects, which is the thing a chart can get wrong.
    - **No internet.** The smoke test's NetworkPolicy and label (`stakater.com/no-internet`) are reused; the label is set through each chart's `podLabels` values in a test-only values file. The test may add labels and nothing else. ⚠️ Pods an operator starts (PostgreSQL) need the label through the custom resource; the plan's CloudNativePG step shows how.
17. **What a chart's status may claim** follows ADR-010: "installs with its defaults under restricted pod security with no route to the internet, and does these named jobs"; "passed on OpenShift <version> on <date>" exactly when the test history holds that run for that chart digest. Never "works", never "certified".

### CRDs

18. **CRDs are installed and upgraded the way upstream's chart does it, and our defaults say so.** Both first charts template their CRDs (they are in `templates/`, not in Helm's install-only `crds/` directory), so `helm upgrade` upgrades them:
    - cert-manager: `crds.enabled` (default `false` upstream) and `crds.keep` (default `true`: the CRDs carry `helm.sh/resource-policy: keep`). Our default is `crds.enabled: true`, an override in the ledger, because a chart that installs no CRDs does not install with its defaults.
    - CloudNativePG: `crds.create` (default `true`); the keep annotation is fixed in the template.

    Three consequences are rules:
    - **A chart whose upstream puts CRDs in `crds/`** gets no upgrade from Helm. Such a chart records in `chart.yaml` how its CRDs are upgraded, and its upgrade test must show a new CRD version served. Not needed for the first two.
    - **The test cluster's rule stands** (ADR-007 rev 6, rules 1 and 2): a chart test never installs a CRD the cluster already has and never adopts one it did not create; `crd-groups.txt` lists the API groups, and the run fails before installing anything if one exists. Because the CRDs are kept on uninstall, the test's cleanup deletes them by name, as the images' tests do.
    - **On OpenShift a Red Hat operator may own the same CRDs.** Red Hat's cert-manager Operator serves `cert-manager.io`; SCO uses it on OpenShift and our chart on vanilla Kubernetes (owner, 2026-12-02). Two installers of one CRD is the failure this avoids, so: the chart's notes and its `chart.yaml` name the operator it must not be installed beside, and the product chooses one per platform. The chart is still tested on the OpenShift test cluster, which has no such operator, as the strictest admission test we have; that run is not a statement that a product should install it there.

### Publishing

19. **A chart is published as an OCI artifact on GHCR at `ghcr.io/stakater/hardened-charts/<name>`.** Not `ghcr.io/stakater/charts/<name>`: that path holds Stakater's own charts (`ghcr.io/stakater/charts/reloader` is public there), and on 2026-12-11 `ghcr.io/stakater/charts/cert-manager` answered "denied", not "unknown", so a package of that name probably exists already ⚠️ (inferred from the registry's answer; an organisation owner can list the packages). A hardened upstream chart and a Stakater chart of the same name must not share a path. Not under `stakater/ubi/`: that says "on UBI", which is about images.
20. **Visibility follows the images' rule** (ADR-002): private unless `publish.visibility: public` is declared in `chart.yaml`, the owner's decision per chart, and only when every image in the chart's list is public and the upstream chart's licence is permissive. A public chart that names a private image cannot be installed by the people who can read it.
21. **Version: `<upstreamChartVersion>-<n>`**, `n` counted from the registry's tags as `next-release.sh` does for images. *Big Bang's `-bb.n`; our images' `<version>-<release>`.* cert-manager's chart `v1.21.3` becomes `v1.21.3-1`. In SemVer this is a pre-release of `v1.21.3`: Helm leaves it out of version ranges and of "latest" unless asked (`--devel`). Accepted, because rule 23 has consumers pin an exact version and digest, and a floating range is what this story removes.
22. **Signed and attested like an image, and approved like one.** cosign keyless on the chart's digest (ADR-008 decision 2); build provenance; the test result as an in-toto `test-result` attestation (ADR-010 decision 8); the policy and kubescape reports attached. Approved chart digests are in `approved/charts.yaml`, the shape of `approved/images.yaml` (name, repository, digest to versions), answered by the same `scripts/approved.sh check`. A second file, because an entry's name is "the job it does" and a chart and its image share one (`cloudnative-pg`), and because a chart is never something a pod runs.
23. **After a publish, a pull request bumps the pin in the consuming product**, opened by a person or by Renovate, never merged by the factory. *Big Bang: on merge, a PR bumps the umbrella.* The rule for other repositories applies: the change is the chart's source, version and digest, and what that strictly needs. It strictly needs one more thing, said here so nobody is surprised: with a wrapper, the product's own values for that chart move under the upstream chart's name (`cert-manager:`), and its image overrides are deleted. See "Not doing" for the alternative that would avoid the move.
24. **A chart is rebuilt when an image in its list is republished.** A new image digest reaches the approved list by the existing pull request (ADR-011, story A.2); a chart that lists the old digest of that image is bumped by a pull request, tested and published as `-<n+1>`. Without this, hardened charts would pin unpatched images, and the patch SLA (ADR-002 rule 4) would stop at the chart.

### Red Hat

25. **C.1 does not aim at Red Hat chart certification.** Read in chart-verifier 1.16's source (§25): the partner profile fails a chart that ships CRDs (`not-contains-crds`: "CRDs should be defined using operators"), accepts only a PGP provenance file as a signature, takes a chart from `http(s)` or a file and not from an OCI registry, and requires every image to be Red Hat-certified, which means at Red Hat's address. Both first charts ship CRDs, we sign with cosign, we publish to OCI, and our defaults name GHCR. chart-verifier is run for its report, as evidence, where it is cheap; its verdict gates nothing. **The images stay certified one by one** (ADR-002), which is what an operator bundle's `relatedImages` needs; that does not change.

### Scope

26. **Upstream charts only.** A chart Stakater writes (a product's own, or SCO's wrappers around its own components) is tested in its own repository by its own pipeline. Admission is as deliberate as for an image (ADR-002 rule 1): a chart is admitted when a Stakater product deploys it, and each one is a standing commitment to follow upstream's chart releases and to rebuild on every image fix (rule 24).
27. **`linux/amd64` only** (ADR-002 rule 8). A chart is not built for an architecture, but its image list is digests of amd64 images, so the chart installs on amd64 nodes only. It says so in its notes.
28. **The repository's name undersells this.** `hardened-images` will hold charts. Renaming it a second time (ADR-002 rev 14 was the first) changes every signing identity again; that is the owner's separate decision and is not taken here. Until then the README says the factory also hardens charts, once it does.

## Not doing, and why

- **A repackaged upstream chart** (upstream's templates untouched, only its `values.yaml` defaults and `Chart.yaml` changed). It would keep the product's values where they are (rule 23) and need no nesting. Not chosen: it publishes a modified copy of upstream's chart under upstream's name, "unmodified" stops being checkable by one checksum, and no reference does it. It is the fallback if the nesting of rule 23 proves too costly for products; that is an open question for the owner, not a closed door.
- **A values overlay next to upstream's chart.** Invisible to oc-mirror, Zarf and Hauler (context).
- **A Kyverno registry allow-list.** It would be a second copy of the approved list (rule 9).
- **Running upstream's own chart tests** (CloudNativePG's chart ships Chainsaw tests). ADR-010 already declined Chainsaw; our functional tests cover the jobs.
- **Bundles of charts and images per product release** (Big Bang's Hauler bundle). A product's release is the product's; the factory emits what such a bundle is built from (rule 10).

## Consequences

- \+ What a product installs is what the factory tested: one artifact, by digest, whose defaults are approved images.
- \+ An OpenShift customer can mirror from the chart or from the image list and get the same digests; a customer on vanilla Kubernetes can use Zarf, Hauler or imgpkg.
- \+ The images' smoke tests stop carrying their own copies of upstream's chart pin and flags.
- \+ The approved-list check moves left for charts: an unapproved image fails the chart's build, not the product's release gate.
- − A second pipeline to keep: fetch, render, gates, test, package, push, for a new kind. It reuses the cluster tests, the approved list, signing and the release counter, but the scripts are new.
- − Every image republish now causes a chart republish and a product pull request (rule 24). With about forty images, that is the main running cost, and it must be automated before a third chart is admitted.
- − A product moving to a hardened chart changes where its values sit (rule 23).
- − Images that were never built become visible and must be decided: cert-manager's ACME solver and start-up check, CloudNativePG's PgBouncer (open questions 1 to 3). That is the point, and it is work.
- − The chart's version looks like a pre-release to Helm (rule 21).

## Risks and gaps (each ⚠️ until checked)

1. ⚠️ **Helm 4 changes post-renderers**: they are plugins, and an executable can no longer be passed to `--post-renderer` (read ✅ in Helm's own "Helm 4 overview", 2026-12-11). Our pinned Helm is 3.22.1. Rule 5 names three ways a product applies a patch; whether each works under Helm 4 is not tried. Verify: when a first patch exists, apply it with Helm 4 and with Flux in the chart's test.
2. ⚠️ **oc-mirror v2 has no OCI chart source**, inferred from its source (it reads chart repositories and local charts), not from a statement or a run. If true, a customer cannot point oc-mirror at our OCI chart, and rule 10's `ImageSetConfiguration` (images listed directly) is the route. Verify: run the pinned oc-mirror against the published chart and against the generated configuration, on the OpenShift test cluster's mirror or a local registry.
3. ⚠️ **Charts that refuse replaced images.** Bitnami's charts fail to render with a replaced image unless `global.security.allowInsecureImages: true`. Neither first chart has such a guard (their templates were read). A later chart may; setting such a key is an override in the ledger like any other. Verify per chart: the render with our images succeeds without it.
4. ⚠️ **Iron Bank's testing manifest was not read** (its sites were unreachable; search snippets only). It may hold a cheaper first check than a functional test. Verify: read `testing_manifest.yaml`'s schema from repo1.dso.mil from a network that reaches it.
5. ⚠️ **The NSA/CISA Kubernetes Hardening Guidance was not read** (the PDF answered 403). kubescape's NSA framework was read instead, which is someone's mapping of it. Verify: read the PDF and compare its pod-level controls with rule 11's set before "hardened to NSA guidance" is written anywhere. Until then no chart is described that way (invariant 8).
6. ⚠️ **Kyverno offline.** Which policy form the pinned CLI applies to plain YAML without a cluster (`ClusterPolicy`, or the newer `ValidatingPolicy` set `pod-security-vpol`), and how it takes exceptions, is not tried. Verify: the plan's step 0.
7. ⚠️ **`ct` and a fetched dependency.** chart-testing's upgrade test checks the previous revision of the chart out of git, where upstream's `.tgz` is not committed (rule 3). If it cannot be given one, rule 15.4 is done by our own script with `helm upgrade`, from the previous published digest. Verify: step 0.
8. ⚠️ **A packaged wrapper holds upstream's chart unpacked.** `helm package` wrote the dependency's files into our archive, not the `.tgz` (seen 2026-12-11, Helm 3.15.2). "Unmodified" is therefore checked file by file against the pinned archive after packaging, not by one checksum. Verify: the check exists and fails on a changed file (plan, check 12).
9. ⚠️ **Removing an upstream default.** Dropping CloudNativePG's fixed `runAsUser` (rule 11) means setting a subchart's default to `null` from the parent's values, which Helm has handled inconsistently across versions. Verify: step 0; if it cannot be done by values, it is the first case for rule 4(a), a value offered upstream.

## Open questions

For the owner:

1. **cert-manager's ACME solver** (`cert-manager-acmesolver`) is not built by the factory, and the chart always hands its reference to the controller. Recommendation: build it (same repository and commit as the other three, its own Go module), because otherwise a customer who creates an HTTP-01 issuer pulls upstream's image by tag. The alternative is a recorded exception that says HTTP-01 is not supported by this chart.
2. **cert-manager's start-up check** (`cert-manager-startupapicheck`) is not built either. SCO's values turn it off. Recommendation: off in our defaults (an override in the ledger; our chart test does what it checks), not a fifth image.
3. **CloudNativePG's PgBouncer.** The operator starts `ghcr.io/cloudnative-pg/pgbouncer:1.26.1` for every `Pooler` resource. Does a product create Poolers? If yes, an image must be found or built ⚠️ (whether Red Hat ships one under `hi/` was not checked). If no, the chart says Poolers are not supported with its image list.
4. **Which PostgreSQL** the chart names as the operator's default. Proposed: Red Hat's `hi/postgresql`, at the digest on the approved list (ADR-002 rule 1; the image's tests already use it). It needs `postgresUID: 999` in every Cluster and, on OpenShift, the namespace's UID range, neither of which a chart default can set; the in-use file still calls SCO's PostgreSQL undecided.
5. **Wrapper or repackaged chart** (rule 23 and "Not doing"): is moving a product's values under the chart's name acceptable?
6. **The path** `ghcr.io/stakater/hardened-charts/<name>` (rule 19), and which of the two charts are public.
7. **Renaming the repository** (rule 28).
8. **How products install charts** (Flux, Argo CD, Helm from a pipeline): it decides how a post-render patch would be applied (rule 5) and who opens the pin pull request (rule 23). Not readable from here: the products' repositories are private.

For Red Hat, through our partner contact. ⚠️ The owner's brief of 2026-12-11 says this was sent; the date and the channel are not recorded in this repository. Record them, and the answer, here:

9. Is there an exception to `not-contains-crds` for a partner chart whose software is an operator with CRDs?
10. Would Red Hat accept a split: the CRDs in a CRD-only operator bundle, the rest as a certified chart?
11. Will chart certification accept an OCI chart and a cosign signature?

Until answered, rule 25 stands.
