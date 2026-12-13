# ADR-011: One approved list of artifacts for Stakater products

- **Status:** **Proposed revision 2, 2026-12-11, pending the owner's review. Nothing in it is built, and nothing has moved.** Until the owner accepts it and story A.3 is done, the repository works as revision 1 says (`archive/ADR-011-approved-image-list.v1.md`): the list is `approved/images.yaml` here. Revision 2: the list moves out of this public repository into one private repository that every check reads; it gains upstream Helm charts; and it asks the owner how Stakater's own artifacts are approved.
- **Date:** 2026-12-02 (revision 1); 2026-12-11 (revision 2, proposed)
- **References:** `docs/references.md` §11 and §26. The Kubernetes image promoter's `images.yaml` (source read ✅ 2026-12-02); Iron Bank's approved registry (§1); sigstore policy-controller and Kyverno `verifyImages`, which approve by repository and signer identity (docs read ✅ 2026-12-11); Chainguard's one signer identity for a catalogue (docs read ✅); Flux image automation, which reads a registry and proposes a change for review (docs read ✅); Helm's `HashReq` (source read ✅).
- **Story:** A.3 (`docs/roadmap.md`, 📝 Draft), plan `docs/planning/a3-private-approved-artifacts.md`. Revision 1: A.1 and A.2; Jira SA-9802 and SA-9803, under the epic SA-9801.

## Context

Revision 1 put the list in this repository because the factory already published the images it builds. Ten days of use showed what that costs. This repository is public, and the list in it has grown beyond the factory's own images:

- **It names Stakater's own images.** Seven `stakater` entries on 2026-12-11, each with its purpose and digests. Some of those packages are private.
- **It publishes what a product runs and where it falls short.** `approved/in-use/<product>.yaml` lists every image a product deploys, with notes such as "a decision is still needed", "`latest` cannot be approved", and the same component at two versions.
- **It grows with every internal image**, and the product's first week of checking against it (below) will add many more.
- **It contradicts this repository's own rule** that a private repository is never named here (owner, 2026-12-06; `scripts/check-public.sh`). The in-use files were written by reading a product's private charts.

No pull access is exposed: a digest is not a credential, and a private package stays private. What is disclosed is a product's composition and its gaps.

The owner's decision, 2026-12-11: the list moves to **one private, dedicated repository that everything reads. Not two lists** (a public one for the factory's images and a private one for the rest would have to be kept in step, and revision 1 exists because copies drift).

Two more things arrived in the same week:

- **The product's chart-hardening standard found two gaps the list can close.** A product pins an upstream chart by version; `Chart.lock`'s digest is a hash of the dependency list, not of the chart archive (Helm's `HashReq`, §26), so nothing pins the bytes. And nothing records each upstream chart's licence.
- **The first week of the product's image check (2026-12-10 and 11) showed revision 1's rule is too heavy for Stakater's own artifacts.** A routine version bump of one of the product's own Crossplane composition packages failed the check twice over: "not pinned by digest", and, once pinned, the new digest would have to be added to the list by a pull request in another repository before the bump could merge. There are about 70 such packages, bumped often; 36 package charts render them through one shared library chart. The same holds for the product's own service images.

## Decision

Rules 1 to 5 are the owner's decision of 2026-12-11, written down. Rules 6 to 12 are proposed here. Rule 8 is a question for the owner, with a recommendation.

1. **One list, in the private `approved-artifacts` repository.** Everything moves: the Red Hat entries, the factory entries, Stakater's own, and the in-use files. This repository keeps no copy and no part of it. The name says what it holds: images, Crossplane packages and upstream charts.
2. **The private repository holds the list and everything that reads it:** the list (one file, `artifacts.yaml`), `in-use/<product>.yaml`, `scripts/approved.sh` (`lint`, `check`, `newest`, `report`) with its tests and fixtures, and its own CI that runs them on every pull request. A change to the list is a pull request there, reviewed by a person. Branch protection and CODEOWNERS are set when the repository is made (revision 1's decision 7 recorded that this repository had neither).
3. **Every entry has a `kind`:**
   - `image`: a container image (the default, so today's entries need no edit);
   - `xpkg`: a Crossplane package. The packages already on the list are entered as images today; they get their kind;
   - `chart`: an **upstream** Helm chart: where it is fetched from, the chart's licence, and a map from the SHA-256 of the chart archive (`.tgz`) to its version. The archive's bytes are what is approved, as a digest is for an image.
   A product's own wrapper charts are **not** listed: the factory does not publish charts (⚠️ this is the re-scope of ADR-012 the owner has asked for; ADR-012 as it stands on `main` on 2026-12-11 still says the factory publishes wrapper charts and keeps `approved/charts.yaml`, so ADR-012 must be revised with or before this one).
4. **The shape, the sources and the rules of revision 1 stay** (the Kubernetes image promoter's `dmap`; one entry per job; `redhat`, `factory`, `stakater`, each tied to an address; `registry.access.redhat.com` only, so that every image pulls without a Red Hat login). A chart entry's source is `upstream`. Third-party artifacts, which are Red Hat's images, the factory's builds and upstream charts, are approved **digest by digest**, by a reviewed pull request, as now.
5. **A reference is by digest everywhere, whatever rule approves it.** A tag without a digest, `latest`, no tag and no registry stay refused, for every kind and every source.
6. **A factory release reaches the list by pull, not by push.** A workflow in the private repository, scheduled and startable by hand, reads GHCR for releases of the factory's images that the list does not have, verifies each one's cosign signature and its identity (this repository's `build-certify.yaml` on `main`, the identity in the README's verify commands), and opens or adds to its own rolling pull request, which a person reviews. Nothing in this public repository holds a credential for the private one, and nothing here knows the list exists. *Copied from Flux image automation (§26): read the registry, propose the change on a branch, a person approves.* It needs:
   - to read a public package: nothing;
   - to read a private factory package: `read:packages` on that package;
   - to open its pull request: its own repository's workflow token.
   The `approve` job, `scripts/approved-pr.sh` and `scripts/approved-add.sh` leave this repository; the adding logic moves with the list.
7. **This repository stops reading the list.** Its tests that deploy "the newest approved release" of a peer image deploy **the newest published release**, read from the registry (`scripts/list-tags.sh`, `scripts/latest-release.sh`), which is what the daily re-test already runs. `make verify` drops the list's lint. `approved/` is deleted here **last** (rule 11). The catalogue site does not read the list today (`scripts/site-data.sh` reads `images/*/image.yaml` and the registry), so it keeps showing every public factory image with its evidence.
8. **⚠️ For the owner to decide: how Stakater's own artifacts are approved.** In every option a chart still references the artifact by digest (rule 5). Options:
   - **(a) Every digest is listed** (revision 1's rule). Each release of each own image and package needs a pull request on the list before a product can use it. Workable only if each releasing pipeline opens that pull request itself, as the factory's does. About 70 packages and the service images, bumped often: many pull requests whose reviewer cannot judge a digest.
   - **(b) Approved by repository and signer.** An entry names a repository prefix and the release workflow's identity (issuer and subject), and holds no digests. A digest under that prefix is approved if it carries a valid cosign signature made by that identity. *Copied from sigstore policy-controller's `ClusterImagePolicy` and Kyverno's keyless attestors, and from how Chainguard has customers verify its catalogue (§26): a glob of images and a signer identity, not a list of digests.* It pairs with SA-9809 ("only pipelines can push"). It needs every own artifact signed keylessly by its pipeline: ⚠️ **not so today for the two looked at** (2026-12-11: two public own images on the list carry no cosign signature by `cosign tree` and no GitHub attestation for the listed digest; the private ones were not read). Verify: each releasing pipeline signs, and `cosign verify` with the entry's identity passes on one release of each.
   - **(c) Approved by repository prefix alone.** No pull requests and no signing, and no proof of where a digest came from: anyone who can push to the registry path has approved an image. Weakest.

   **Recommended: (b)**, entry by entry as each pipeline starts signing, with (a) as the rule for an entry until then, its pull requests opened by the releasing pipeline. (c) is not recommended. What (b) costs: `check` for such an entry is no longer a lookup in a file; it needs the network, cosign, and, for a private package, a login that can read it. And approval of own code moves from "a person merged a digest" to "the release pipeline is trusted": whoever can merge to the releasing repository's `main` can release an approved artifact. For Stakater's own code that is already where the review happens.
9. **Each consumer pins a commit of the private repository** and runs `approved.sh` from it, as the product's chart repository pins a commit of this repository today. A workflow needs a read credential for that one repository. ⚠️ Which credential is an open question (below); it is made by an organisation administrator, never by an agent.
10. **Layers that cannot read a repository consume a generated artifact.** The registry release gate (SA-9810), the admission policy (SA-9811) and the daily inventory (SA-9812) take a file the private repository's CI generates from the list at a commit; none keeps its own copy (revision 1's reason for one list). Under option (b) the generated admission policy for own artifacts is a repository glob with a signer identity, which is what those admission controllers take natively. **Customers** who enforce "only approved images" for a product get that product's digests with the product's release bundle. The list itself is not published.
11. **The move never leaves a check without a list.** Order: the private repository is made and seeded with the list, the in-use files, the script and its tests at a recorded commit of this repository; from that moment the list here is frozen (read, never changed; that is one list and one frozen copy, not two lists kept in step). Then the read credential; then consumers switch their pin; then the pull-based update proves itself on one factory release; then this repository's tests switch to the newest published release; and only then are `approved/`, the `approve` job and the scripts removed here. Each step has a proof and a rollback (the plan).
12. **Public history is not rewritten.** The entries and in-use files that were public stay readable in this repository's git history, in revision 1 in `archive/`, and in old pull requests. Rewriting public history is not proposed: it would break every clone, every pinned commit (the product's chart repository pins one) and the commit links in signatures' provenance. The move stops the disclosure from growing; it does not undo it.

## What the list may claim

Unchanged. An entry means: this artifact may be used by Stakater products. It does not mean "certified" (ADR-002) or "works on OpenShift" (CLAUDE.md). For a `factory` entry, the image passed this repository's checks and its signature was verified when it was added; for `redhat`, Red Hat ships it; for an `upstream` chart, these are the bytes upstream published at that version, under that licence, and nothing more (the chart is not hardened by being listed); for `stakater`, it is Stakater's own code, and under option (b) it was released by the named pipeline.

## Consequences

- \+ A product's composition, its gaps and the names of internal images are no longer added to a public repository.
- \+ One list still: every layer reads the same file through the same script.
- \+ No secret in this public repository for the list, and one job fewer with `contents: write` in its publish workflow.
- \+ Upstream charts are pinned by their bytes and carry a licence, in the place every check already reads.
- − Every consumer needs a read credential it did not need before, and a person without access to the private repository cannot run the check at all.
- − The list follows a publish with a delay (the schedule's interval), not in the same run.
- − This repository's tests run a peer image at its newest published release, which no person has approved for products. It has passed the pipeline's gates, and the daily re-test already runs the same thing.
- − ADR-012 names `scripts/approved.sh check` in this repository (rule 9) and `approved/charts.yaml` (rule 22). Both go; ADR-012 must be revised.
- − Under option (b), `check` needs the network and cosign for own artifacts, and can fail because a registry or a transparency log is unreachable, not because the artifact is wrong. It must say which.
- − The disclosure already made stays in history (rule 12).
- The pull request that added two of the product's images to the public list (#375) was merged on 2026-12-11 before this was written, so there is nothing to re-raise: the two entries move with the seed.
- The open rolling pull request on `auto/approved` (#349) is not merged once the list here is frozen. Its digests reach the private list through the pull-based workflow, and it is closed when `approved/` is removed.

## Open questions for the owner

1. **Rule 8:** (a), (b) or (c) for Stakater's own artifacts? Recommended: (b), with (a) and automation for an entry until its pipeline signs.
2. **The read credential (rule 9).** Candidates:
   - an organisation GitHub App installed on the private repository only, contents read; short-lived tokens; made by an organisation administrator. ⚠️ A workflow mints the token with an action, and `stakater/actions` has none for that today (listed 2026-12-11), so one must be added there first;
   - a read-only deploy key on the private repository, stored as a secret in each consumer: no administrator of the organisation needed, but a long-lived key in several places;
   - GitHub's setting that lets private repositories of the same organisation use the actions of a private repository ("Access", docs read ✅ §26): a check published as an action in `approved-artifacts` would need no credential at all. ⚠️ Not tried: whether the list file beside the action reaches the caller's runner, and whether the workflow rule "only `stakater/actions`" allows it.
3. **How often the pull-based workflow runs** (rule 6). Proposed: hourly, and by hand. A publish here could start it at once only with a credential in this repository, which rule 6 refuses.
4. **Are all factory packages to stay public?** Every image declares `staging.visibility: public` today, so the workflow reads them with no credential. The first private one needs `read:packages` granted to the private repository's workflow (⚠️ how GHCR grants a package to another repository's workflow token was not tried).
5. **The generated artifact (rule 10):** its format and where it is published belong to SA-9810, SA-9811 and SA-9812, none of which is built. Proposed: decide it with the first of them, not now.
6. **Who reviews pull requests on the private list** (CODEOWNERS), and may the factory team's agents open them?
7. **Chart entries (rule 3):** is the SHA-256 of the `.tgz` the right thing to pin for a chart fetched from an OCI registry as well, where a manifest digest also exists? Proposed: the archive's SHA-256 for both, because it is what `helm pull` leaves on disk and what one command can check.
