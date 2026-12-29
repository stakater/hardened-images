# ADR-013: Where the factory's artifacts live: one product prefix, images and charts side by side

- **Status:** Accepted, 2026-12-29, by the owner ("yes write the story and ADR, approved"). Not built yet: until story DS.6 is done, the pipeline publishes as ADR-002 and ADR-012 say.
- **Date:** 2026-12-29
- **Owner:** Rasheed Amir (Stakater)
- **References:** `docs/references.md` §41. CloudNativePG and Jetstack (cert-manager) publish their images and their Helm charts under one organisation, with charts in a `charts/` path of their own, and CloudNativePG uses the same name for both: read in the registries on 2026-12-29 ✅.
- **Story:** DS.6 (`docs/roadmap.md`), Jira SA-11076. It changes the address in ADR-002 ("Where an image lives") and the chart address of ADR-012 (revision 1 rule 19, which revision 6 rule 25 keeps). Those two ADRs are revised to point here in DS.6's first step, after PR #924 (ADR-002 revision 27) merges, so that the two revisions of ADR-002 do not collide.

## Context

The factory makes one product, **Stakater Hardened Artifacts**, and from C.3 on it makes two kinds of artifact for it:

- **images**: container images (`kind: container`) and Crossplane packages (`kind: xpkg`, 23 of them on 2026-12-29), each built from `images/<name>/`;
- **charts**: Helm charts, built from `charts/<name>/`: a wrapper of an upstream chart, or a chart the factory writes (ADR-012 revision 6, `source: stakater`).

Today they are addressed in two unrelated ways:

| What | Address today | Decided by |
|---|---|---|
| every image (containers and Crossplane packages) | `ghcr.io/stakater/ubi/<name>` | ADR-002, "Where an image lives" |
| a chart | `ghcr.io/stakater/hardened-charts/<name>` (planned; nothing is published yet) | ADR-012 revision 1, rule 19 |
| internal | `ghcr.io/stakater/mirror/`, `ghcr.io/stakater/tools/`, `ghcr.io/stakater/lockfiles/` | T.4, ADR-003 decision 12, L.3 |

What is wrong with that:

1. **`ubi` names an implementation detail, not the product.** It says which base the runtime stage uses. A buyer, a product team or an auditor reads the address as the name of what they are getting, and what they are getting is a hardened artifact, not "a UBI image".
2. **It is already untrue.** `valkey` runs on Red Hat's Hummingbird base (`hi/valkey`, ADR-004 revision 4) and is published under `ubi/`. Every non-UBI base we add (ADR-004 allows them) makes it more wrong, and a Crossplane package is not an operating system image at all.
3. **Images and charts do not look like one product.** `ubi/<name>` and `hardened-charts/<name>` share no prefix, no word and no pattern. Nothing in the two addresses says they come from the same factory, under the same rules.
4. **The same software is often both an image and a chart.** Redis is the clearest case: images `redis-8-12`, `redis-8-4` and the others, and the chart `charts/redis` that deploys them (story C.3). Valkey is another: image `valkey` and chart `charts/valkey`, the same name exactly. Whatever the addresses are, they must hold both kinds of the same software without a clash and without a rename.
5. **Red Hat no longer constrains our names** (DS.5, the owner's decision of 2026-12-28: images are not distributed or certified through Red Hat). Our registry's layout is ours to choose.

Why decide it now: 138 images and 9 stacks, consumers that pin digests (the approved list, MTO, SCO), and no chart published yet. Every month of new releases, references and documents under `ubi/` makes the change dearer, and the first chart (C.3 step 11) would otherwise publish under a name we already want to leave.

## Decision

1. **One product prefix: `ghcr.io/stakater/hardened/`.** Everything the factory publishes for customers and products lives under it, and nothing else does.

2. **Two kinds, side by side, each in its own path:**

   | Kind | Address | Built from | Consumed by |
   |---|---|---|---|
   | images | `ghcr.io/stakater/hardened/images/<name>` | `images/<name>/` (`kind: container` and `kind: xpkg`) | a container runtime (kubelet, Docker) or Crossplane, by `<name>@sha256:…` |
   | charts | `ghcr.io/stakater/hardened/charts/<name>` | `charts/<name>/` | Helm, `helm install oci://ghcr.io/stakater/hardened/charts/<name> --version …` |

   `<name>` is the directory's name, unchanged: `images/keycloak/` is `hardened/images/keycloak`, `charts/redis/` is `hardened/charts/redis`.

3. **A name is unique within its kind, not across kinds.** `hardened/images/valkey` and `hardened/charts/valkey` are two artifacts with the same name, on purpose: the chart is the one that deploys that software. This is why there are two paths and not one flat `hardened/<name>`, which could not hold both: one OCI repository cannot be both an image and a chart, and its tags would collide. The path, not a suffix or a rename, says which kind it is.

4. **Crossplane packages are images.** They are OCI images, referenced as `<name>@sha256:…` like any image, built from `images/<name>/`, and `image.yaml` already says which kind each is (`kind: xpkg`). A third path (`hardened/packages/`) would be a distinction no consumer needs. A package's dependencies (`spec.dependsOn`, ADR-005 rule 3) name the new address in every new build.

5. **`ghcr.io/stakater/ubi/` is frozen, never moved.**
   - After the cutover no new release is published there.
   - Every release already there stays, with its tag, signature and attestations (ADR-002 rule 3: a release tag is never changed or removed). Nothing is deleted, nothing is re-tagged, and every reference to an old digest keeps working.
   - Old releases are **not copied** to the new path. A product moves to the new address when it takes a new release, the way it takes any image bump. Copying hundreds of old releases, and their signatures, would serve no consumer.

6. **Release numbers continue across the move.** The next release of an image is one more than its newest release at either address: `keycloak:26.6.9-3` under `ubi/` is followed by `26.6.9-4` under `hardened/images/`, never by a second `-1`. A release number names one build, wherever it is published.

7. **The internal prefixes are unchanged and are not part of the product**: `mirror/` (copies of upstream images, T.4, SA-11043), `tools/` (the pipeline's own tools) and `lockfiles/` (build records, L.3, L.5). They are never given to a customer or a product.

8. **Visibility is unchanged:** every package under `hardened/` is private (ADR-002 revision 23), and so is every package under `ubi/` once DS.3 has moved it.

9. **Every address a customer sees keeps the same path.** The factory's part of an address is `hardened/images/<name>` or `hardened/charts/<name>`, wherever the artifact is served from:
   - in the distribution channel of DS.2 (`stakater/registry`, whose own images are `ghcr.io/stakater/registry/images/<name>`), the factory's artifacts are published under the channel's namespace as `hardened/images/<name>` and `hardened/charts/<name>`, not as `ubi/<name>` as the DS.2 plan proposed before this ADR (the plan is changed with it). That keeps them apart from the channel's own images of the same name, which was the reason for `ubi/` there;
   - at `registry.stakater.com` (DS.1): `registry.stakater.com/hardened/images/<name>` and `registry.stakater.com/hardened/charts/<name>`.

   A customer has one layout to learn, and a change of host (channel, then DS.1) changes nothing after the host. DS.1 and DS.2 decide hosts and credentials; this ADR decides the path.

## Alternatives considered

| Option | Why not |
|---|---|
| **Keep `ubi/<name>`**, and add `hardened-charts/<name>` for charts (today's plan) | Costs nothing now, but keeps all five problems in the context. The cost of changing grows with every release and reference. |
| **`hardened/<name>`**, one flat path for everything | An image and a chart of the same name (valkey, and redis once its image is named so) cannot share one repository, so one of them would need a suffix or a rename, which is a second naming scheme in disguise. |
| **`hardened-images/<name>` and `hardened-charts/<name>`**, two top-level names | Two prefixes for one product, and "hardened-images" is the repository's old name, not the product's ("Stakater Hardened Artifacts", 2026-12-25). |
| **A path per base**: `ubi/<name>`, `hi/<name>` | The base is a property of a build, recorded in its labels (ADR-009) and its SBOM. Moving an image to another base would move its address, and every consumer with it. |
| **A third path for Crossplane packages**, `hardened/packages/<name>` | See decision 4: no consumer needs it, and `kind` in `image.yaml` already records it. |
| **Copy every old release to the new path** | Doubles every release and its signatures for no reader. A product moves at its next bump anyway. Decision 5 keeps the old ones where they are, by digest. |
| **Leave GHCR as it is and fix the name only on `registry.stakater.com`** (DS.1) | GHCR addresses are what the approved list, MTO, SCO, the catalogue site and the docs use today, and DS.1 has no date. Choosing the path once, here, gives DS.1 the same path to put behind its host (decision 9). |

## Consequences

- \+ One prefix says "Stakater Hardened Artifacts" for everything a customer or a product gets, whatever its base or kind.
- \+ An image and the chart that deploys it have the same name in two paths, so the chart for `hardened/images/valkey` is found at `hardened/charts/valkey`, with no lookup table.
- \+ The first chart publishes once, under its final address: nothing is ever published under `hardened-charts/`.
- \+ No consumer breaks: every old digest keeps working at `ubi/` (decision 5).
- − For a while, the releases of one image live at two addresses: the old ones under `ubi/`, the new ones under `hardened/images/`. The approved list, the catalogue site and `scripts/list-tags.sh` (and every script that reads releases) must read both until no consumer is on an old release; the approved list's entries name the address of each digest.
- − Products change the address with their next image bump: one line per image, in the image-swap pull requests that already happen.
- − A one-time change to the publish pipeline, its tests, the approved list, the site, `CLAUDE.md`, the README, ADR-002, ADR-012 and the docs that name `ghcr.io/stakater/ubi/` (about 450 lines on 2026-12-29), done in DS.6's steps.
- GHCR holds package paths three levels deep in this organisation already: `ghcr.io/stakater/registry/images/<name>`, `ghcr.io/stakater/saap-catalog/images/<name>`, `ghcr.io/stakater/public/mto/<name>` (named in this repository, 2026-12-29 ✅). ⚠️ Not checked yet: that this repository's workflow token may create a new one under `hardened/` (GHCR refused to create the four-level `mirror/public.ecr.aws/eks/...` from a workflow on 2026-12-27, SA-10785). DS.6's first step creates one package under `hardened/images/` and one under `hardened/charts/` from a workflow and records the answer. If GHCR refuses, the fallback is `hardened-images/<name>` and `hardened-charts/<name>` (the third row above), and this ADR is revised before anything else is built.

## Not doing

- Moving, re-tagging or deleting any existing release (ADR-002 rule 3).
- Renaming `mirror/`, `tools/` or `lockfiles/`: they are internal, and decision 7 keeps them out of the product.
- Choosing the customer's host name or credentials: that is DS.1.
