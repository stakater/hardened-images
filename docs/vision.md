# Vision and value proposition

> **📝 Draft.** Derived from the README and ADR-002 on 2026-11-25; brought in
> line with ADR-002 revisions 22, 23 and 24 and the owner's decision of
> 2026-12-18 on 2026-12-25 (Jira SA-10770), and with revision 27 (no image is
> distributed or certified through Red Hat, owner 2026-12-28, story DS.5) on
> 2026-12-28. Not yet agreed. Stories in
> `docs/roadmap.md` are checked against this page, so it needs a human decision
> before any story is approved. ⚠️ ADR-002 revisions 22 to 27 are themselves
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
2. **Images nobody vouches for.** An upstream image pulled by tag comes with
   no SBOM, no signature, no stated patch commitment and no proof that it runs
   under restricted pod security. Until 2026-12-28 the answer to this was Red
   Hat certification of each image; the owner then decided that the factory's
   images are not certified or distributed through Red Hat at all, and that the
   factory proves them itself (ADR-002 revision 27, story DS.5). Only the
   Stakater product is published at Red Hat.

Each product team solving this alone would repeat the same work and carry the
same patching burden separately.

## Who it is for

| Who | What they need |
|---|---|
| Stakater product teams (MTO, SCO, Reloader Enterprise) | a hardened, digest-pinned image for each upstream they deploy, with its evidence, without running a build pipeline themselves |
| Customers running air-gapped or regulated OpenShift | products that install from a mirror, with evidence they can check themselves |
| Customer security teams and tender reviewers | SBOM, signature, provenance and a stated patch SLA per image |
| Buyers of the hardened images as a product of their own, inside or outside Stakater's products | the same images and evidence, from the distribution channel, with credentials |

## Vision

One factory that turns an admitted upstream project into a hardened,
verifiable, digest-pinned artifact, the same way every time: built from
source, tested, scanned, signed and attested by the factory itself.

## Value proposition

- **For product teams:** air gap and supply-chain evidence are solved once and reused.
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
  repository that owns it (story DS.2), later `registry.stakater.io` (story
  DS.1; the owner, 2026-12-28: "it will be eventually registry.stakater.io
  once the harbor is available! until then it will be private and available
  on ghcr only"). The factory's own address, `ghcr.io/stakater/ubi/<name>`, "becomes
  internal: it is not given to customers again". "No new image is public";
  the images still public go private once story DS.3's preconditions hold.
- **Not from Red Hat.** From ADR-002 revision 27 (owner, 2026-12-28) no
  factory image is hosted, listed or certified by Red Hat; the owner removes
  the components in Partner Connect. Only the Stakater product is published
  at Red Hat (`docs/red-hat-distribution.md`). No factory image is
  "certified", and nothing given to a customer may say so.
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
