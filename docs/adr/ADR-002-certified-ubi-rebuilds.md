# ADR-002: Certified UBI rebuilds of upstream OSS (umbrella)

- **Status:** Accepted (pilot: OpenCost). Proposed: revision 19, 2026-12-15 (rule 1(c): an upstream whose last release is older than the commit a product needs is pinned like one with no release; story G.1, the owner's decision of 2026-12-15, Jira SA-10293; revision 18 is in `archive/`). Revision 18, 2026-12-14 (rule 1(c): an untagged upstream may be named by its own build version; earlier: revision 17, 2026-12-13, rule 3: no release tag exists until its image is signed and attested; the image is pushed by digest, signed and attested, and tagged last, at GHCR and at Red Hat's registry, because a Sigstore outage on 2026-12-11 left public release tags on unsigned images that this rule forbids removing; decided by the owner, story P.2k, SA-10295). Revision 16, 2026-12-13 (rule 1(c): an upstream that does not release may be admitted by a recorded, reviewed exception, and one with no release at all is pinned at a default-branch commit with a Go pseudo-version; story A.4, Jira SA-10292, SA-10293, SA-10294). Revision 15, 2026-12-08 (rule 5: each Red Hat-hosted component's registry key in its own GitHub environment, `rh-<image>`, because one shared secret would pass GitHub's 48 KB limit at about 40 components; story P.2j). Revision 14, 2026-12-01 (the repository is renamed `stakater/hardened-images`: only images Red Hat lists are certified, and the old name said otherwise; signatures made before then name the old repository and stay valid). Revision 13, 2026-11-28: rule 1, Red Hat's hardened images can be assessed after all, with grype. Earlier revisions are in `archive/`.
- **Owner:** Rasheed Amir (Stakater), who is also interim factory owner until a factory team is named.
- **References:** Iron Bank, OpenShift ART, Konflux, Chainguard (see `docs/references.md`).

## Context
Stakater products deploy upstream OSS (OpenCost, Dex, Crossplane providers, …) pulled from ghcr.io/quay.io/xpkg.upbound.io by tag. This breaks two things:
1. **Air-gapped installs.** `oc-mirror` only mirrors images listed in the bundle's `relatedImages`, and IDMS only remaps digest references.
2. **Red Hat certification.** Every operand must be a certified image.

MTO needs this now. SCO needs it for many Crossplane providers and functions. Reloader Enterprise will need it later.

## Decision
One repository, `stakater/hardened-images` (called `stakater/certified-images` until 2026-12-01), with one pipeline that rebuilds admitted upstreams **from source** on Red Hat UBI, certifies them in Partner Connect, and publishes them with SBOM, signatures and provenance.

**Where an image lives, and where customers pull it from.** Every build that passes the checks is pushed to our registry, `ghcr.io/stakater/ubi/<name>`, signed and attested there. Customers pull certified images from Red Hat's address, `registry.connect.redhat.com/stakater/<name>`. How the image gets from one to the other depends on how its Partner Connect component was created (`docs/red-hat-distribution.md`):

| Setup | Who stores the certified image | What the pipeline does for Red Hat | Secrets |
|---|---|---|---|
| **A. Red Hat hosts it** (default for new components) | Red Hat's registry | Copy the same digest to Red Hat's registry, sign it there, submit | `RH_PYXIS_TOKEN` + that component's registry key |
| **B. Red Hat lists it, we host it** (not proven; do not use for new components) | Our GHCR | Submit the GHCR image for certification | `RH_PYXIS_TOKEN` only |

The pipeline does not declare which setup an image uses. It asks Red Hat's API for the component's record and follows it, and fails if it cannot read it.

**For a setup B image, GHCR is where the published image lives, not a staging area.** Three rules follow:
- A tag that has been submitted to Red Hat is never deleted from GHCR, and its package is never made private without first giving Red Hat a read credential.
- GHCR's availability is part of the product's availability.
- An image on GHCR is certified only once it has been submitted and Red Hat has accepted it. Being on GHCR is not being certified. A certified operator's bundle names Red Hat's address for its operands.

**Setup A is the default because it is the one that has been seen to deliver.** Revision 8 made setup B the default after a component was certified and listed while its image stayed on GHCR. The same day, a pull of that image from Red Hat's address was refused ("unauthorized") for more than eight hours, with a login that pulls our Red Hat-hosted images, although Red Hat's catalog advertises that pull command. Certification and listing work in setup B; delivery to a customer does not, for a reason we do not know. A question is open with Red Hat. Until a setup B image pulls from Red Hat's address, new components are created Red Hat-hosted, and the cost is one registry key per component, each in its own GitHub environment (rule 5).

**A public image on GHCR is one customers may use, and the catalogue site says so.** Decided by the owner on 2026-11-28. Until revision 11, GHCR was staging only and customers were given Red Hat's address and nothing else. That fits a certified operator on OpenShift. It does not fit a customer on AKS or EKS, where Red Hat's partner registry needs a Red Hat login and our public GHCR images need none. So:
- The hardened images Stakater's products use are published as a public catalogue (story S.1): a site generated from this repository that lists each image declared public, its GHCR address by digest, and its evidence.
- The site and anything else given to a customer may name the GHCR address of an image declared public, **by digest**.
- It must say what the image is and is not: built, tested, scanned and signed by this pipeline; **certified only if Red Hat lists it**, which the site reads from Red Hat's catalogue and never asserts by itself.
- An operator bundle submitted to Red Hat still references Red Hat's address for its operands. That rule is Red Hat's, not ours to change.
- An image not declared public does not appear on the site at all.
This is the catalogue of images Stakater's products use, kept small by rule 1. It is not an offer to harden images on request.

**Visibility on GHCR is declared per image, and private is the default.** `image.yaml` may set `staging.visibility: public`. That is a decision made in a reviewed PR, and it is only for rebuilds of permissively licensed open-source software. An image of Stakater's own code (ADR-006) is never public by default. The pipeline asks the registry anonymously before and after each push and fails if a package is more open than its image declares. A private setup B image additionally needs Red Hat to hold a read credential for it.

The path says `ubi`, not `certified`: an image there has passed our checks, and may or may not have been certified yet.

We follow existing implementations rather than designing our own:

| Concern | Decision | Follows | ADR |
|---|---|---|---|
| Builds without network, pinned sources | Hermeto prefetch + `--network=none` | Iron Bank, Konflux/Hermeto | 003 |
| Swappable, pinned bases | `BASE_REGISTRY/BASE_IMAGE/BASE_TAG` + digests | Iron Bank | 004 |
| Containers and Crossplane packages | `kind:` in `image.yaml` | Crossplane xpkg tooling | 005 |
| Stakater-owned upstreams | `Containerfile.ubi` in their own repo, reusable workflow | OpenShift `Dockerfile.rhel` | 006 |
| Build platform | GitHub Actions; Konflux re-evaluated on triggers | Konflux, GitHub attestations guide | 007 |
| Supply-chain evidence | SBOM, cosign, SLSA provenance, VEX exceptions | Chainguard, Iron Bank VAT | 008 |

Consumers reference results **by digest** only: CSV `relatedImages` + `RELATED_IMAGE_*` for operators; xpkg digests + `ImageConfig` for Crossplane.

## Rules
1. **Admission.** Rebuild only when all four hold:
   - (a) no Red Hat-provided image exists that we are entitled to ship as an operand of our product (an image that is licensed only as part of another Red Hat product does not count);
   - (b) the licence is permissive (Apache-2.0/MIT/BSD; anything else needs legal sign-off);
   - (c) upstream is maintained (release in the last 6 months), **or the owner records an exception** (below);
   - (d) a Stakater product deploys it.

   Otherwise use the Red Hat image or the customer's own (External mode).

   **An exception to (c), and only to (c).** Decided by the owner on 2026-12-13, for three upstreams a product uses regularly that do not release: patch-operator (last release 2024-05-10), rbac-permissions-operator (never released) and nfs-ganesha-server-and-external-provisioner (last release 2023-03-07). Each of the three had commits on its default branch in the last six weeks; what is missing is releases, not maintenance. (a), (b) and (d) have no exception.
   - The exception is written in the image's `image.yaml`, as `admission.exception` with `reason` (why the product needs it, and what is known of upstream's activity), `owner` (the person who decided), `decided` (the date) and `review` (a date at most 6 months ahead, the window (c) uses). `scripts/check-image.sh` rule 28 checks it, and fails once the review date has passed: the owner then renews it with a new date, or the image is retired under **Exit** below. It is reviewed like any other line, in the PR that admits the image.
   - Everything else still holds: the image is built from source at a pinned commit, patched under rule 4, and tested like any other. The exception admits a slower upstream; it does not lower the patch SLA, which falls on us.
   - **An upstream with no release at all is pinned at a commit of its default branch,** and `upstream.version` is that commit's **Go pseudo-version**, `v0.0.0-<commit time, UTC, yyyymmddhhmmss>-<first 12 characters of the commit>` (`docs/references.md` §28). It is derived from the commit, never chosen. With no tag to check (rule 2, ADR-003 §1), `scripts/fetch-source.sh` checks what the go command checks of a pseudo-version: the time must be the commit's, and the commit must be on upstream's default branch, because GitHub serves a fork's or a pull request's commit from the upstream's address too. A pseudo-version without an exception fails rule 28. **Revision 18:** when upstream's own build names an untagged commit by a version it computes, `upstream.version` may be that version instead, e.g. `v<major>.<minor>.<commits since the root>-g<short commit>` (openshift's osd-operator boilerplate). It is still derived, never chosen: `scripts/fetch-source.sh` checks that the hash is the commit's and that the count is what upstream's formula gives, and rule 28 treats it like a pseudo-version (exception required). It reads better and matches the tags upstream's own images carry (owner, 2026-12-14). Renovate does not bump a pseudo-version; moving to a newer commit is a reviewed change made by hand, at the latest at the review.
   - **Revision 19: an upstream whose last release is too old to build from** is pinned the same way, at a default-branch commit with its Go pseudo-version, when the product needs that commit and the reason is in `admission.exception`. Decided by the owner on 2026-12-15 for nfs-ganesha-server-and-external-provisioner. Its last release, `nfs-server-provisioner-1.8.0` (2023-03-07), builds NFS-Ganesha 4.0.8 on Fedora 36. Its default branch builds NFS-Ganesha V6.5. Building the release would mean patching three years of fixes into it ourselves. The pseudo-version is still derived, never chosen: upstream's tags are not semantic versions of its Go module, so the go command itself names such a commit `v0.0.0-<time>-<commit>`, and `scripts/fetch-source.sh` checks it as before.
   - ⚠️ Only "no release at all" is visible to the offline check. An upstream whose last tag is older than 6 months is caught at admission (`add-image` skill) and on every bump, not by `make verify`; a networked check in the daily re-scan is a follow-up.

   **Where to look for (a).** Search Red Hat's catalog, and look first in **Red Hat Hardened Images**, `registry.access.redhat.com/hi/<name>`. Red Hat builds them (Project Hummingbird), publishes them without a login or terms to accept, and labels them with the UBI licence and `distribution-scope: public`. On 2026-11-27 the catalog API listed 68 repositories there, among them `postgresql`, `kube-state-metrics`, `prometheus` and `dex`, and none for OpenCost, Crossplane or Reloader. 

   **A Red Hat image must pass our CVE gate, or we build.** Decided by the owner on 2026-11-28. "Red Hat ships one" settles (a) only while that image has no fixable CRITICAL or HIGH finding by our gate (ADR-008), when we pin it and in the daily re-scan afterwards. If it fails and we are able to build the software, we build it and patch it under rule 4. If it fails and we are not able to build it, we use Red Hat's and record the finding as a dated exception, as for our own images.

   **A Red Hat hardened image is assessed with grype, and held to the same line.** Revision 11 said our gate could not assess these images, and that such an image is used and recorded as "not assessed". The first half was true only of trivy, the scanner of our build gate: given `hi/postgresql`, or Red Hat's own SBOM of it, trivy reports an unsupported operating system and checks nothing. grype does recognise the packages (it identifies the distribution as `hummingbird`). Seen 2026-11-28 with grype 0.122.1 on `hi/postgresql` 18.7: 33 findings (5 high, 25 medium, 3 low), none with a fix available, which is exactly what Red Hat's own public scan of that image reports. So the line our gate holds, no fixable critical or high, can be checked for these images, and PostgreSQL passes it. From this revision: every Red Hat image a product uses is listed in `site/external.json` and scanned with the pinned grype each time the catalogue site is generated (daily, and after every publish); the site shows the result and says when it could not be scanned. If such an image has a fixable critical or high finding, rule 1's earlier paragraph applies: we build it if we can, otherwise we record the finding as a dated exception. What stays true from revision 11: building a C program ourselves would not make it more visible to trivy, and we have no dependency bump to apply to it. ⚠️ Two scanners now: trivy for what we build, grype for what we take from Red Hat. They can disagree; where one image is ever scanned by both, the stricter result counts. ⚠️ A failing scan of a Red Hat image shows on the site but does not open an issue yet (roadmap).
   Why: on 2026-11-27 three of the four hardened images we scanned failed the gate (`hi/dex`, `hi/kube-state-metrics`, `hi/prometheus`), each on Go modules at the version upstream pinned. Red Hat's own security data rates the three CVEs involved Important (CVE-2026-78661, CVE-2026-78669, CVE-2026-116587), and fixed module versions had been available since 2026-10-14 and 2026-10-27. The images are rebuilt often (`hi/postgresql` was built 2026-11-26), so the gap is not stale builds. Red Hat does patch dependencies: its kube-state-metrics 2.20.0 carried newer x/crypto, x/text and grpc than upstream pins, and had 2 of the 7 HIGH findings our own build of the same release had before patching (seen 2026-11-28). It was behind on the newest fixes only, by about a month. ⚠️ One day's sample of four images; Red Hat's patch commitment for this line is not known to us.
   **Exit.** Admission is re-checked on every upstream bump. An image that no longer passes is retired: its consumers get a dated notice, and it is patched under rule 4 until that date.
2. **Build from source** at a pinned commit (ADR-003), named by its tag, or by its pseudo-version when upstream has no release (rule 1). Never re-tag upstream binaries.
   **Deviations from upstream.** We build what upstream released, with exactly two allowed deviations, both only to fix a vulnerability covered by rule 4:
   - a patch-level bump of the Go (or other language) toolchain;
   - a bump of a dependency to a version that fixes the vulnerability.

   Each deviation is recorded in `image.yaml`, offered upstream as a PR, and removed when upstream ships the fix. No other patches: no features, no behaviour changes, no backports.
3. **Naming and versions.** "Stakater build of <Project>"; registry path `stakater/<name>` at Red Hat and `stakater/ubi/<name>` in staging. Keep upstream LICENSE/NOTICE in `/licenses`. Don't use upstream logos or marks.
   Tags are `<upstream-version>-<release>`, e.g. `v1.121.5-3`, `v0.0.0-<time>-<commit>-1` for an upstream pinned by pseudo-version, or `v0.1.679-gcd638fa-1` for one named by its own build version. `release` starts at 1, goes up by one on every rebuild of the same upstream version (base-digest bump, deviation, pipeline change), and resets to 1 on an upstream bump. This is the RPM and Red Hat convention. Tags are for people; consumers still pin the digest. GHCR is the single source of release numbers. A release tag is never overwritten, and one submitted to Red Hat is never deleted.
   **No release tag before its signature** (revision 17, owner, 2026-12-13). A release tag names an image that is already signed and carries its attestations. The pipeline pushes the image **by digest, with no tag**; signs that digest; attaches every attestation the build made (both SBOMs, the test result, the build provenance); and only then creates the tag. Only a tagged release goes on: the OpenShift run, the promotion to Red Hat, the approved list. At Red Hat's registry the same order holds: the staged digest is copied there by digest, signed and attested there, then tagged, then submitted. A failed signature therefore leaves no tag, only an untagged digest that nothing names, and the release number stays free for the re-run. The OpenShift test result is attached after the tag, because OpenShift tests the tagged release; it adds evidence and never replaces any.
   Releases tagged before this revision whose signing failed (publish run 48767719087, 2026-12-11) stay as they are: the rule above forbids removing them. They are listed in `docs/planning/p2k-tag-after-signing.md` as known history; they are not hidden, and a consumer that verifies the signature before use (ADR-011) refuses them.
4. **Patch SLA.** Fixable CRITICAL vulnerabilities within 7 days, fixable HIGH within 30 days; upstream minor releases within 30 days.
   - The clock starts on the day a fix is available, in UBI or in upstream, whichever applies.
   - The CVE gate (ADR-008) fails on fixable CRITICAL **and** HIGH.
   - Published digests that consumers still reference are re-scanned on a schedule, at least daily, because a build-time gate cannot see a vulnerability disclosed after publication.
   - Renovate opens the PRs.
   - We maintain one stream per image: the latest admitted upstream version.
5. **Partner Connect.** One component per image, Red Hat Container Registry distribution. Batch new images into one export questionnaire.
   **Credentials.** We will publish many components, so credentials must not multiply with them where Red Hat allows:
   - **One Partner Connect API key for all images** (`RH_PYXIS_TOKEN`). The key belongs to a Partner Connect account; the component is chosen by the ID passed to preflight. It is created from a dedicated Stakater certification account, not a personal one, and its rotation is a documented runbook step (`docs/setup.md`).
   - **New components are created Red Hat-hosted (setup A)**, see above.
   - **One registry key per component, each in its own GitHub environment** (revision 15). A setup A component has its own registry login, which Red Hat issues. Its username is derived from the component ID. Its key is the secret `RH_REGISTRY_KEY` of the environment `rh-<image>`, limited to `main`; the publish job that pushes that image opens that environment and reads only that key. Fetching the key from Red Hat's API was tried and is not possible. Revisions 7 to 14 held every key in one shared secret, `RH_REGISTRY_KEYS`, a JSON object keyed by component ID: GitHub limits one secret to 48 KB, which the owner expects about 40 components to pass. It was read when a component's environment had no key, until every hosted component had its environment, and was deleted on 2026-12-09 (SA-10203).
   - **No repository secret is named per image.** A repository secret per image would have to be read by a computed name, `secrets[format(...)]`, and that hands the job every secret of the repository (zizmor `overprovisioned-secrets`). The environment's secret has one fixed name.
   - The repository therefore holds one Red Hat repository secret, `RH_PYXIS_TOKEN`, whatever the number of images, and one environment per Red Hat-hosted component.
6. **Governance.** CODEOWNERS on `images/**` and `.github/**`: only the factory team merges to `main`, which publishes (Iron Bank model). Anyone may open a PR.
   **One exception:** Renovate automerges UBI base-digest bumps after green CI. The diff is a single digest line, and waiting for a person on each one would break the 7-day SLA. Every other change, including upstream bumps and deviations, needs a factory-team review.
7. **No invention.** A new pattern needs a reference in `docs/references.md`, or an ADR that names the gap as a risk.
8. **Architectures.** `linux/amd64` only. `linux/arm64` is added when a consumer asks for it, as a revision of this rule, because each architecture multiplies build, scan and certification work.

## Consequences
- \+ Air gap and certification are solved once and reused across MTO, SCO and Reloader.
- − A public catalogue is a public promise. Each listed image shows whether it is patched and when it was last built, so a neglected image is visible to everyone, not only to us.
- \+ Pushing to GHCR first removes Red Hat's manual gates from the critical path: an image is usable for testing before its component or export approval exist.
- \+ With setup B, adding an image needs no new secret, and the signature customers can verify sits beside the very digest Red Hat lists.
- − A public GHCR image can be pulled by anyone before it is certified, and stays pullable if it later fails.
- − With setup B we carry the storage: if GHCR is down, or the tag is gone, Red Hat's address has nothing to serve. ⚠️ Inferred from Red Hat's record of the component (hosted: false), not yet observed with an authenticated pull.
- − Two references to the same image invite the wrong one being shipped. The rule is simple and must be enforced in product repos: customer-facing manifests reference Red Hat's registry only.
- \+ CVE, SBOM, signing and provenance claims become verifiable, which is a sellable sovereign-supply-chain story.
- \+ The SLA is measurable: the gate and the scheduled re-scan cover the same severities the SLA promises.
- − Every admitted image is a permanent patching commitment; the admission rule must keep the set small.
- − Deviations are patches we carry. The two-case limit and the upstream-PR requirement keep them few and short-lived.
- − Automerged base bumps publish without a human. The safeguard is the full PR pipeline (CVE gate, preflight), not review.
- − Partner Connect component creation and export approval stay manual (once per image).
- − One registry key per component still has to be copied from Partner Connect by hand, into its own environment (with the environment made first), unless the API fetch works. `rh-login-check` proves a key before a publish needs it. GitHub cannot show a secret's value, so the full set of keys must also live in the team's password manager.
- − One API key means the certification account is a single point of failure, hence the dedicated account and the rotation runbook.

## Open questions
- A public staging package makes Stakater a public distributor of that software, uncertified builds included. Licence files ship in the image; whether export rules add anything is a question for legal, per image.
- Answered 2026-11-26: the per-component registry key cannot be fetched with the API key. With a working key, `GET /projects/certification/id/<id>/secrets` returns only `docker_config_json`, empty, and the component record carries no registry credential. A key per component stays. (Probed against the Reloader component with `scripts/pyxis-probe.sh`.)
- ⚠️ How `registry.connect.redhat.com` serves a setup B image has not been observed: whether it fetches from GHCR on each pull or keeps a copy. `docs/red-hat-distribution.md` has the two commands that settle it; they need a Red Hat login.
- ⚠️ Whether a certified operator bundle may reference setup B images has not been tested. They are certified and listed under Red Hat's address, so it should.
- Confirmed 2026-11-27: the derived username format, `redhat-isv-containers+<componentId>-robot`, logs in, and Red Hat's registry lists tags for a repository that has none yet.
- ⚠️ That one API key covers every component is Red Hat's documented model and has not yet been exercised by this pipeline; the first publish of a second image confirms it.
- Answered 2026-11-27: Red Hat ships a Dex image, `registry.access.redhat.com/hi/dex` (Red Hat Hardened Images), at the same version we build, v2.46.1. Tried at digest `sha256:89603c42…994c6b` on a local kind cluster: it passes our smoke test under restricted pod security and our functional test (discovery, signing keys). Two differences from our build: its entrypoint is `/usr/bin/dex`, so it takes `serve <config>` as arguments, not `dex serve <config>`; and our pinned trivy reports the three fixable HIGH findings in it that our build patches (CVE-2026-116587, CVE-2026-78661, CVE-2026-78669), so at that digest it does not pass our CVE gate. Under rule 1 as revised, our Dex build stays.
- Answered 2026-11-28: Red Hat publishes a scan per image and version through a public API (`api-hummingbird.hummingbird-project.io/v1/images/<name>/vulnerabilities/<version>`, made with grype) and a VEX feed. We do not depend on either: we run grype ourselves and got the same result for `hi/postgresql` 18.7.
- ⚠️ Whether Red Hat's operator certification accepts `hi/` images as operands of a partner operator has not been asked. They are Red Hat's own images, so it should; ask the partner contact.
- ⚠️ What support and lifecycle a customer gets for a `hi/` image, and how long a digest stays pullable, is not known. Red Hat's 2025 announcement said the free images are unsupported and that subscribers get support; the general-availability material does not state the terms.
- The factory team is not named yet. Until it is, the interim owner is the only person who can merge.

Delivery status and the order of the next images are in `docs/roadmap.md`, not here.
