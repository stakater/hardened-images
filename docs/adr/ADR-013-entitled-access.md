# ADR-013: The hardened-images offering is sold as access and service, not as a narrower licence

- **Status:** Proposed, 2026-12-18. Accepted when its PR merges (ADR-001). Nothing in it is built.
- **Date:** 2026-12-18
- **Owner:** Rasheed Amir (Stakater).
- **References:** ⚠️ all from memory, not re-read for this ADR, to be checked before acceptance: Chainguard Images (a free tier with the newest build only; every version, the SLA and support by subscription); Docker Hardened Images (a free catalogue, and an enterprise tier with an SLA); Bitnami Secure Images (Broadcom moved most of Bitnami's catalogue behind a subscription in 2025); Red Hat UBI (freely redistributable; support only with a subscription). GPL-3.0 §10 and AGPL-3.0 §10 ("You may not impose any further restrictions"), MPL-2.0 §3.1 (read in the licence texts).
- **Story:** O.2 (`docs/roadmap.md`), Draft. Jira SA-10427. Related: ADR-002 revision 22 (proposed, #488): images admitted for the offering.

## Context

The owner plans to sell the hardened images as a product of their own, next to MTO and SCO (2026-12-18), and asked whether the images published to GHCR and Red Hat can carry a licence that allows their use only with Stakater products, and whether other use can be blocked.

What is true today:
- Every image is a rebuild of upstream open-source software, under its upstream licence: Apache-2.0, MIT, BSD, MPL-2.0, LGPL, GPL or AGPL (`docs/licences.md`). Those licences let anyone use the software for any purpose. GPL, AGPL and MPL forbid adding restrictions.
- The source, our patches and the recipe are public in this repository, so anyone can rebuild an identical image.
- All 60 images are public on GHCR (`staging.visibility: public`, ADR-002 rev 12), listed on the public catalogue site, and a release tag is never removed (ADR-002 rule 3). For a component Red Hat lists without hosting (setup B), Red Hat's address depends on the GHCR package staying public, so a public package is never made private (`CLAUDE.md`).
- Red Hat's address (`registry.connect.redhat.com`) needs a Red Hat login, but any Red Hat account will do.
- An image cannot be stopped once it has been pulled: it is files. A check inside the image would mean changing upstream's code (ADR-002 rule 2; and GPL forbids the restriction it would enforce).

## Decision (proposed)

1. **The licence of every image stays upstream's.** We add no restriction on use, to the images or in any text that ships with them. We would not be able to enforce it, and for GPL, AGPL and MPL software it would break the licence we distribute under.
2. **What a customer buys is access and service, not permission to use the software:** the patch SLA (ADR-002 rule 4), support, the signed evidence (SBOM, provenance, test results), the OpenShift test record, and Red Hat certification. These are terms of a commercial agreement with Stakater.
3. **Access is controlled where images are pulled, never inside them.** One of the three options below; the owner chooses.
4. **What is ours to protect stays ours:** the Stakater name and "Stakater build of …", and our signatures. A rebuild by someone else may not use either.

| Option | Public | Entitled (customers with a pull credential) | Changes |
|---|---|---|---|
| **A. Everything public, service sold** (Red Hat's model for UBI) | Every release, as today | Nothing extra to pull; the SLA, support and evidence are the product | None to the pipeline. Only the commercial terms |
| **B. Newest public, the rest entitled** (Chainguard's model) ⭐ recommended | The newest release of each image, on GHCR as today | Every release, kept patched, from a second repository that needs a credential | A second, private repository per image and a per-customer credential; ADR-002 revised: what the public repository holds. Tags already public stay public (rule 3) |
| **C. Everything entitled** | Nothing new (what is public stays public) | Every release | Every new release private; the catalogue site shows evidence, not addresses. Conflicts with ADR-002 rev 12 and with Red Hat setup B: needs every component Red Hat-hosted first |

Why B: it keeps what ADR-002 rev 12 gave customers on AKS and EKS (an image that pulls without a login, with its evidence), keeps Red Hat setup B working, and still gives a subscription something to hold that the public tier does not: every version, patched, by digest. A product of ours (MTO, SCO) ships the credential to its customers, so a Stakater customer sees no difference.

## Consequences

- \+ Nothing we sell depends on a restriction we cannot enforce.
- \+ Customers get the same software under the same licence; what differs is service and access, which is what Chainguard and Docker sell (⚠️ to be checked, References).
- − Anyone may still rebuild from this public repository. That is the cost of building in the open, and what makes the evidence checkable.
- − Options B and C need a registry that hands out and revokes per-customer credentials. GHCR's credentials are tied to GitHub users, which suits neither customers nor air-gapped mirrors (⚠️ to check: GitHub's options for organisation-owned tokens). A registry of our own, or a token service in front of one, is likely.
- − Option B makes the publish pipeline write to two repositories per image, and the catalogue site say which releases are public.

## Not doing

- A licence that limits use to Stakater products, or a check inside an image that refuses to run elsewhere.
- Making a public GHCR package private (`CLAUDE.md`; Red Hat setup B).
- Removing or re-tagging any release already published (ADR-002 rule 3).

## Open questions (for the owner, with legal)

1. A, B or C.
2. The commercial terms: what a subscription includes, the public patch SLA (also ADR-002 revision 22), and support.
3. Which registry serves the entitled tier, and how a customer's air-gapped mirror authenticates to it.
4. Whether the public tier carries any notice (e.g. "no SLA, no support") and where: the catalogue site, the image's labels (ADR-009), or both.
