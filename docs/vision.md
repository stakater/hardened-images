# Vision and value proposition

> **📝 Draft.** Derived from the README and ADR-002 on 2026-11-25; brought in
> line with ADR-002 revisions 22, 23 and 24 and the owner's decision of
> 2026-12-18 on 2026-12-25 (Jira SA-10770). Not yet agreed. Stories in
> `docs/roadmap.md` are checked against this page, so it needs a human decision
> before any story is approved. ⚠️ ADR-002 revisions 22 to 24 are themselves
> marked "Proposed" in its status line; where this page and the ADR disagree,
> the ADR wins.

## The name

The product is **Stakater Hardened Artifacts**, Hardened Artifacts for short
(owner, 2026-12-25). The name is the product's only: the repository is still
`hardened-images`, and the GHCR paths, the catalogue site's address and the
scripts keep their names.

## The problem

Stakater products deploy upstream OSS (OpenCost, Dex, Crossplane providers)
pulled from public registries by tag. Two things break:

1. **Air-gapped installs.** `oc-mirror` mirrors only the images listed in an
   operator bundle's `relatedImages`, and digest references are the only ones a
   cluster can remap to a mirror.
2. **Red Hat certification.** A certified operator may only deploy certified
   operand images.

Each product team solving this alone would repeat the same work and carry the
same patching burden separately.

## Who it is for

| Who | What they need |
|---|---|
| Stakater product teams (MTO, SCO, Reloader Enterprise) | a certified, digest-pinned image for each upstream they deploy, without running a build pipeline themselves |
| Customers running air-gapped or regulated OpenShift | products that install from a mirror, with evidence they can check themselves |
| Customer security teams and tender reviewers | SBOM, signature, provenance and a stated patch SLA per image |
| Buyers of the hardened images as a product of their own, inside or outside Stakater's products | the same images and evidence, from the distribution channel, with credentials |

## Vision

One factory that turns an admitted upstream project into a certified,
verifiable, digest-pinned artifact, the same way every time.

## Value proposition

- **For product teams:** air gap and certification are solved once and reused.
- **For customers:** every image a Stakater product runs can be mirrored and
  verified, and comes with a patch commitment.
- **For buyers of the catalogue:** "one build, one patch SLA (rule 4), one set
  of test evidence (ADR-010) and one version line for every image in the
  catalogue" (ADR-002 revision 22).
- **For Stakater:** the hardened images are a product of their own, sold
  separately: "On 2026-12-18 the owner decided to offer the hardened images as
  a product of their own, one image serving several Stakater products and
  buyers outside them" (ADR-002 revision 22). "The catalogue is sold as a
  product (revision 22), so access is what customers buy" (revision 23). Its
  supply-chain claims are backed by evidence the pipeline
  produces, which supports the sovereign-cloud positioning.

## How customers get the images

- **From the distribution channel, with credentials.** Since ADR-002
  revision 23 (owner, 2026-12-19 and 2026-12-20) "every factory image is
  private; customers get them from the distribution channel": first
  Stakater's private GHCR namespace, whose access follows read access to the
  repository that owns it (story DS.2), later `registry.stakater.com` (story
  DS.1). The factory's own address, `ghcr.io/stakater/ubi/<name>`, "becomes
  internal: it is not given to customers again". "No new image is public";
  the images still public go private once story DS.3's preconditions hold.
- **Certified images from Red Hat's address**, for a certified operator on
  OpenShift (`docs/red-hat-distribution.md`). An image is certified only if
  Red Hat lists it.
- **The catalogue site lists every image, public or private** (revision 24,
  owner 2026-12-21): browsable and searchable with its evidence, and for a
  private image "no address that pulls without credentials".

## What this is not

- Not a hardened-images-on-request service. The catalogue holds "images
  Stakater's products use, and ... images the owner admits as a product of
  their own (rule 1, revision 22). It is not an offer to harden images on
  request: every image in it is an admission the owner decided, and rule 1
  keeps it small" (ADR-002). An image is admitted when a Stakater product
  deploys it, or when the owner admits it to the catalogue
  (`admission.catalogue` in `image.yaml`, rule 1(d), revision 22).
- Not a fork. We rebuild upstream at a pinned commit and keep its APIs.
- Not a rebuild of everything Red Hat ships. Where Red Hat ships an image, a
  product may use Red Hat's; the owner may still admit our build of it, by a
  decision recorded as `admission.redHat` (rule 1(a), revision 22), and the
  approved list (ADR-011) records which one a product runs.

## Open questions for this page

- Who owns the factory? ADR-002 names an interim factory owner until a
  factory team is named, and every admitted image is a permanent patching
  commitment.
- Answered 2026-12-18: the hardened images are sold as a product of their own
  (ADR-002 revision 22). Still open: what patch SLA we promise in public.
