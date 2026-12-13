# ADR-012: Hardened Helm charts: the hardening goes into the product's own wrapper charts

- **Status:** Proposed revision 2, 2026-12-11 (accepted when its PR merges, per ADR-001). The owner accepted this re-scope on 2026-12-11: the factory publishes no charts; the hardening goes into the wrapper charts the product already has. Revision 1 (2026-12-11, `kind: chart`, factory-published wrapper charts) is in `archive/`. Nothing in either revision is built.
- **Date:** 2026-12-11
- **References:** `docs/references.md` §25. Big Bang's passthrough chart, per-package ledger and image annotation (source read ✅ on its GitHub mirror); oc-mirror v2's Helm collector (source read ✅); Kyverno CLI and policy library (✅); `helm/chart-testing` (✅); Red Hat chart-verifier (source read ✅); HIP-0015 (✅, a draft); Helm 4's change to post-renderers (✅). The two upstream charts this starts with were read and rendered on 2026-12-11 (§25, "The first two charts").
- **Story:** C.1 (`docs/roadmap.md`), approved by the owner on 2026-12-10: "start with cert-manager and CloudNativePG; first document thoroughly". Plan: `docs/planning/c1-hardened-charts.md`. Jira: epic SA-9801 (only approved images in SCO); SA-9804 (the approved-list check on pull requests in SCO's charts), SA-10146 (their CI refuses charts that download at run time, and runs install tests with no route to the internet), SA-10161 (the backlog of image references there), SA-10231 (Crossplane functions and providers by digest).

## What changed in revision 2, and why

Revision 1 decided that the factory builds and publishes a wrapper chart per upstream chart: `charts/<name>/` here, `kind: chart`, an OCI chart at `ghcr.io/stakater/hardened-charts/<name>`, signed, on `approved/charts.yaml`.

One fact was missing from it. **The product already has those wrapper charts.** SCO's charts (a private repository, not readable from here when revision 1 was written; its open question 8 said so) hold 23 charts that each wrap one upstream chart: cert-manager, the CloudNativePG operator, Crossplane, OpenBao, NetBird, STUNner, kcp-operator, OpenCost, Pushgateway and others. Each is a chart whose dependency is the upstream chart by version and whose values are the product's defaults. None sets an image digest (owner's brief, 2026-12-11; ⚠️ not read by the factory, which does not read private repositories).

So revision 1 would have produced a wrapper of a wrapper: the factory's chart around upstream's, and the product's chart around the factory's. Every pin would exist twice (upstream's chart version in two places, each image digest as a default in one chart and possibly an override in the other), the product's values would move down one more level, and two pipelines would release what is one change. Revision 1's own "Not doing" listed this cost for one level of nesting; two levels were never considered.

**Decision of revision 2: the hardening goes into the product's existing wrapper charts, one pull request per chart. The factory does not publish a second set of charts.** What revision 1 worked out about *how* to harden a chart still holds, and now applies inside the product's wrappers; what it said about *the factory building and publishing charts* is withdrawn.

## Context (unchanged from revision 1)

The factory hardens images. A product does not deploy images; it deploys charts, and most of them are upstream's. Between the image and the cluster sits a chart:

- **The chart decides which image runs.** Upstream's cert-manager chart, rendered with its defaults, runs `quay.io/jetstack/cert-manager-controller:v1.21.3`: by tag, from the internet, upstream's build. The review of SCO's install (ADR-011) found components the factory already rebuilds still pulled from upstream.
- **Mirroring tools read the chart's defaults, not overrides kept beside it.** oc-mirror v2 renders a chart with its default values only and reads the image fields of the pods (§25). So the approved digests must be the **defaults of the chart the product ships**, which is the product's wrapper.
- **Some images are in no render at all.** An operator starts them at run time: CloudNativePG starts PostgreSQL and PgBouncer pods, cert-manager's controller starts an ACME solver pod from an image it is given as an argument.
- **Nothing checks the chart's security settings** before a customer's admission controller does.

## Decision

### Who does what

1. **The product's wrapper chart is the hardened chart.** There is one wrapper per upstream chart, it is the product's, and it stays where it is. *Big Bang's passthrough chart (ADR-0005) is the same shape; the product already had it.*
2. **One pull request per chart, in the product's repository**, opened and merged by people there. cert-manager and CloudNativePG first (owner, 2026-12-10); two pull requests are being prepared there now. The rule for other repositories holds: the pull request replaces images and adds what that strictly needs (the list, the ledger, the checks of rules 5 to 12). It does not rename a dependency, add or remove an alias, or move values: the objects the chart renders must be the same before and after, images apart.
3. **The factory supplies; it does not publish charts.** It supplies:
   - **the images**, by approved digest, including the ones a chart reveals that were never built (`cert-manager-acmesolver` is being built now);
   - **the approved list and its one check**, `scripts/approved.sh check <reference>` (ADR-011 decision 6), which the product's CI already calls or can call;
   - **the method below**, as things the product's CI can call or copy: the rules, a check that can be run against a rendered chart (planned, not written: the plan says what exists), the policy set, the no-internet install test, and the images' functional tests;
   - **the findings per chart**: which images a chart can start, which value sets each, what the chart's security defaults are (`docs/planning/c1-hardened-charts.md`).
4. **A factory-published chart is not ruled out for ever, only not decided now.** It remains possible for an upstream chart that no product repository wraps, or if Stakater ever offers hardened charts outside a product. Either is a later, separate decision with its own ADR revision. Revision 1's design for it is kept in `archive/` for that day.

### What "hardened" means for a wrapper (carried over from revision 1; the numbers in brackets are revision 1's rules)

5. **Upstream's chart is pinned by version and by digest** [3]. The wrapper's dependency names one exact version, never a range, and the SHA-256 of upstream's `.tgz` is recorded and checked when the dependency is fetched. ⚠️ Helm's `Chart.lock` carries a digest, but as far as we know it is computed from the dependency entries, not from the archive, so it is not this check; not re-read on 2026-12-11. How the product fetches and vendors dependencies is the product's; the rule is that a changed archive under the same version fails its CI.
6. **Every image is an approved digest, and it is the wrapper's default** [1, 9]. Not a values file beside the chart, not an environment's overlay: oc-mirror, Zarf and Hauler read defaults only. Every image reference must pass `approved.sh check`. An image the factory does not build and Red Hat does not ship has no approved digest; then the image is built, or the part that starts it is turned off in the defaults and recorded, or the owner records a dated exception. There is no silent fourth option.
7. **One explicit image list per chart, digests only, including what rendering cannot see** [8, 10]. It names every image the chart can cause to run, each with how it is started: `render` (a pod's image field), `hook` (a Helm hook; oc-mirror drops these), `argument` (handed to a program as a flag or environment variable: cert-manager's `--acme-http01-solver-image`, CloudNativePG's `OPERATOR_IMAGE_NAME`), `runtime` (started by an operator: CloudNativePG's PostgreSQL and PgBouncer). Its form is the `helm.sh/images` annotation in the wrapper's `Chart.yaml` (HIP-0015; a draft since 2021, so the name or shape may change ⚠️). *Big Bang ADR-0008; "digests only" from Carvel's ImagesLock.*
8. **The list is checked both ways** [9]: an image in the default render and not in the list fails; a `render`, `hook` or `argument` entry not found in the render at its digest fails; a `runtime` entry names the value or the custom-resource field that makes the operator use it, and a test shows a pod running that digest.
9. **A ledger of every override, with its reason** [6, 7]. Every value the wrapper sets that changes an image, a security setting, CRD handling or a component switched off is recorded with why, beside the wrapper. Its file and format are the product's to choose. *Big Bang's per-package `DEVELOPMENT_MAINTENANCE.md`.* Revision 1's rule that the ledger lists *every* value does not carry over as written: the product's wrappers also hold the product's own configuration, which is not hardening and is the product's to document.
10. **A policy check on the rendered chart, offline, fail closed** [11, 12]. The Kyverno CLI on `helm template` output: Kubernetes pod security at level restricted; read-only root filesystem; no image by tag or without a digest; no service-account token mounted where the Kubernetes API is not used; for OpenShift, no fixed `runAsUser`, `runAsGroup` or `fsGroup` in the defaults. A check that cannot run fails. An exception is per chart, per policy, per object, with a reason, in the ledger; an exception that matches nothing fails. *Kyverno's policy library; Big Bang's Kyverno-Policies.*
11. **Install and upgrade tests with no route to the internet, on kind and on OpenShift** [15, 16, 17]. `helm install` of the wrapper with its defaults in a namespace under restricted pod security, under the smoke test's no-internet policy; then what the software must do; then an upgrade from what the product runs today. On OpenShift every pod must be admitted under `restricted-v2`. What may be claimed follows ADR-010: never "works", never "certified"; "passed on OpenShift <version> on <date>" only from a recorded run.
12. **No forks, and a post-render patch may never carry an image or a security setting** [4, 5]. What upstream's values cannot express is, in order: a value offered upstream; a template the wrapper adds; a recorded post-render patch; a fork only as a dated exception with the upstream pull request. A patch is applied on the installer's side and no mirroring tool applies it, so the checks of rules 6, 8 and 10 must pass without it.
13. **CRDs follow upstream's chart** [18], and on OpenShift the product chooses between the chart and a Red Hat operator that owns the same CRDs (Red Hat's cert-manager Operator serves `cert-manager.io`; SCO uses it on OpenShift and the chart on vanilla Kubernetes: owner, 2026-12-02). Two installers of one CRD is the failure this avoids.
14. **No Red Hat chart certification** [25]. chart-verifier's partner profile fails a chart that ships CRDs, accepts only a PGP provenance file, takes no OCI chart, and requires every image at Red Hat's address (source read ✅, §25). Both first charts ship CRDs. The images stay certified one by one (ADR-002), which is what an operator bundle's `relatedImages` needs.
15. **`linux/amd64` only** [27] (ADR-002 rule 8): the image lists are digests of amd64 images.
16. **A wrapper follows its images** [24]. When an image is republished, its new digest reaches the approved list by the existing pull request (ADR-011, story A.2), and the wrapper's default must then move, by a pull request in the product. Without it the patch SLA (ADR-002 rule 4) stops at the chart. ⚠️ What opens that pull request (Renovate in the product's repository, or a person) is not decided; open question 3.

### Decided for the first two charts

17. **cert-manager: `startupapicheck` is off in the defaults** (owner, 2026-12-11; the product's wrapper already disables it). Its image is not built. This closes revision 1's open question 2.
18. **cert-manager: the ACME solver is built** (`cert-manager-acmesolver`, in progress, through `/add-image`). The chart always hands the solver's reference to the controller, so without our image the first HTTP-01 challenge pulls upstream's by tag. This closes revision 1's open question 1.
19. **CloudNativePG: PgBouncer is Red Hat's, not built here.** An admission check on 2026-12-11 found that Red Hat ships a usable one, `registry.access.redhat.com/hi/pgbouncer` (Red Hat Hardened Images), at 1.26.1, the version CloudNativePG v1.30.2 uses by default. By ADR-002 rule 1(a) the factory therefore uses it and builds none. It is on the approved list (`pgbouncer`, source `redhat`) and pinned in `tools.env` (`PGBOUNCER_IMAGE`). The wrapper sets it through the upstream chart's `config.data.PGBOUNCER_IMAGE_NAME`, which becomes the operator's default for every Pooler. Evidence, 2026-12-11: it pulls without a login; grype reports two High findings in glibc, neither with a fix, so the gate's "fixable" rule passes; on kind under restricted pod security, with our operator and a Cluster on Red Hat's PostgreSQL, a Pooler with `spec.pgbouncer.image` set to it became active, a query through its Service worked, a wrong password was refused, and the operator's `cnpg_pgbouncer_pools_*` metrics showed the pool. `images/cloudnative-pg/functional/test.bats` now runs these cases. ⚠️ Not tried by hand with the no-internet policy or on OpenShift; the functional test puts the Pooler's pod under the no-internet policy, and its first OpenShift run is the first evidence there. **Open point:** on 2026-12-11 the owner said "build it"; rule 1(a) says not to build what Red Hat ships. This ADR follows rule 1(a) and records the owner's instruction as superseded by it, **pending the owner's confirmation** (open question 1).
20. **CloudNativePG: PostgreSQL is Red Hat's `hi/postgresql`** (on the approved list since 2026-12-03), set through `config.data.POSTGRES_IMAGE_NAME`. ⚠️ Revision 1's open question 4 stands in part: the approved digest and the digest the image's test runs differ, and which PostgreSQL SCO ships is still "undecided" in `approved/in-use/sco.yaml`.

### Withdrawn or deferred from revision 1

| Revision 1 | Now | Why |
|---|---|---|
| `charts/<name>/` in this repository, with `chart.yaml` and a wrapper chart (rules 1, 6) | **Withdrawn** | The wrapper exists in the product's repository; a second one is a wrapper of a wrapper |
| `kind: chart`, a third artifact kind (decision's first line) | **Withdrawn** | The factory builds no chart. The kinds stay `container` and `xpkg` (ADR-005) |
| No dependency alias (rule 2) | **Replaced** by rule 2 above | The product's wrappers already exist with the names they have; changing a name or alias renames every object. The finding stands: an alias changes 760 rendered lines for cert-manager |
| Upstream's chart fetched by a factory script, not committed (rule 3) | **Withdrawn** as a factory step; the pin by version and digest stays (rule 5) | How dependencies are fetched is the product's |
| `ghcr.io/stakater/hardened-charts/<name>` (rule 19), visibility (rule 20), version `<upstream>-<n>` (rule 21) | **Withdrawn** | Nothing is published. The product's charts keep their own registry path and version |
| cosign, provenance and a test-result attestation on a chart digest; `approved/charts.yaml` (rule 22) | **Withdrawn** | No factory chart to sign or approve. How the product signs and releases its charts is the product's |
| A pin pull request after each chart publish, values moved under the upstream chart's name (rule 23) | **Replaced** by rule 2 | Nothing moves; the product's values stay where they are |
| The images' smoke tests and `stacks/cert-manager` install the hardened chart instead of their own pinned upstream chart (rule 16) | **Withdrawn** | The factory cannot install a chart from a private repository, and an image must be testable before any product uses it. The image tests keep upstream's chart as a fixture, pinned by checksum, as today |
| ImagesLock, an oc-mirror `ImageSetConfiguration` and a Hauler manifest generated per chart (rule 10) | **Deferred** | Whoever builds the product's release bundle needs them; the annotation of rule 7 is what they are generated from |
| kubescape's NSA report attached as evidence (rule 13) | **Deferred** | Evidence attached to a published chart; nothing is published |
| Factory workflows `charts.yaml`, chart jobs in `publish.yaml` and the daily re-test | **Withdrawn** | No factory chart pipeline |
| The repository's name (rule 28) | **Moot** | The repository holds no charts |

## Not doing, and why

- **A factory wrapper around upstream's chart, wrapped again by the product.** Revision 1's shape; see "What changed".
- **Replacing the product's wrappers with factory charts.** It would move 23 charts' values and release process to another repository and team, for no gain a pull request per chart does not give.
- **A values overlay next to a chart.** Invisible to oc-mirror, Zarf and Hauler.
- **A Kyverno registry allow-list.** A second copy of the approved list (ADR-011 decision 6).
- **Running upstream's own chart tests** (CloudNativePG's chart ships Chainsaw tests). ADR-010 already declined Chainsaw.

## Consequences

- \+ One wrapper per chart, one pin of each thing, in the repository that ships it. No second chart pipeline in the factory.
- \+ The factory stays what its name says: images, the approved list, and the checks.
- \+ An unapproved image fails the product's pull request (SA-9804), not a release gate.
- − **What the factory tested is no longer what the product installs, by construction.** The factory's image tests install upstream's chart with flags; the product installs its wrapper. Revision 1 closed that gap with one shared chart. Now it is closed only if the product's CI runs the install tests of rule 11 on the wrapper (SA-10146). Until then, "the image passed its functional test" says nothing about the wrapper's values.
- − The factory cannot see whether a wrapper follows these rules: the repository is private and its CI is its own. The evidence is the product's.
- − Rule 16 needs a pull request in the product for every image republish. With about forty images this is the main running cost, as it was in revision 1; it has moved, not gone.
- − 23 wrappers, one pull request each, each needing its findings first (images, security defaults). Two are documented.
- − Licences: a wrapper redistributes upstream's chart, which has a licence of its own. `docs/licences.md`, "Helm charts", records each; five need the owner.

## Risks and gaps (each ⚠️ until checked)

1. ⚠️ **The product's wrappers were not read by the factory.** "23 wrappers, a dependency by version, no digests" is the owner's brief. The per-chart findings in the plan are about upstream's charts, read on 2026-12-11. Verify: each product pull request states what its wrapper pinned before.
2. ⚠️ **Helm 4 changes post-renderers** (they are plugins; read ✅ in Helm's "Helm 4 overview"). Rule 12 allows a patch as a last resort; none is needed yet for the first two charts as far as their values were read.
3. ⚠️ **oc-mirror v2 reading the wrapper's defaults** is inferred from its source, not from a run. Verify: run the pinned oc-mirror against a hardened wrapper as a local chart.
4. ⚠️ **Kyverno offline**: which policy form the CLI applies to plain YAML without a cluster, and how it takes exceptions, is not tried.
5. ⚠️ **The NSA/CISA Kubernetes Hardening Guidance was not read** (the PDF answered 403). No chart is described as hardened to it (invariant 8).
6. ⚠️ **Removing an upstream default.** Dropping CloudNativePG's fixed `runAsUser: 10001` (rule 10) means setting a subchart's default to `null` from the parent's values, which Helm has handled inconsistently. Verify in the product's CloudNativePG pull request; if it cannot be done by values, it is a value to offer upstream.
7. ⚠️ **Charts that refuse replaced images** (Bitnami's `global.security.allowInsecureImages`). Neither first chart has such a guard. Verify per chart.
8. ⚠️ **Red Hat's PgBouncer on OpenShift, and without a route to the internet**: not tried by hand (rule 19).

## Open questions

For the owner:

1. **PgBouncer: confirm Red Hat's image in place of a build** (rule 19). If the answer is "build it anyway", that is an admission against ADR-002 rule 1(a) and needs its reason recorded there.
2. **Which PostgreSQL SCO ships** (rule 20), and which of the two `hi/postgresql` digests is the approved one.
3. **What moves a wrapper's default when an image is republished** (rule 16): Renovate in the product's repository reading the approved list, or a person.
4. **Where the reusable check lives and how the product's CI gets it**: the product's CI checks out this repository at a commit and calls its scripts (it already can for `approved.sh`), or the scripts are copied. The plan proposes the first.
5. **The chart licences that need sign-off** (`docs/licences.md`, "Helm charts"): OpenBao's chart (MPL-2.0), Vault (the application is BUSL), Wazuh (GPL and AGPL), Schema Registry (Confluent Community License; its chart could not be read), and two charts that could not be identified.

For Red Hat, through our partner contact. ⚠️ The owner's brief of 2026-12-11 says these were sent; the date and the channel are not recorded in this repository. Record them, and the answer, here:

6. Is there an exception to `not-contains-crds` for a partner chart whose software is an operator with CRDs?
7. Would Red Hat accept a split: the CRDs in a CRD-only operator bundle, the rest as a certified chart?
8. Will chart certification accept an OCI chart and a cosign signature?

Until answered, rule 14 stands.

Closed since revision 1: its questions 1 and 2 (rules 18 and 17); 5, 6 and 7 (wrapper or repackaged chart; the registry path; renaming the repository: nothing is published); 8 (how products install charts: through their own wrapper charts).
