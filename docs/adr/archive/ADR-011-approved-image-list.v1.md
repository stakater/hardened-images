# ADR-011: One approved list of images for Stakater products

- **Status:** Proposed (accepted when its PR merges, per ADR-001)
- **Date:** 2026-12-02
- **References:** `docs/references.md` §11. The Kubernetes image promoter: `kubernetes/k8s.io`, `registry.k8s.io/images/<project>/images.yaml` with an `OWNERS` file beside it (source read ✅ 2026-12-02). Iron Bank's approved registry (§1).
- **Story:** A.1 (`docs/roadmap.md`); Jira SA-9802 and SA-9803, under the epic SA-9801.

## Context

Nothing decides which images a Stakater product may ship. Each chart picks its own. The review of SCO's air-gapped install on 2026-12-02 (50 container images in a `scobasic` install, outside OpenShift itself) found:

- helpers Red Hat certification would refuse (alpine, busybox);
- the same tool from three images (`oc`);
- references that cannot be mirrored reproducibly (no tag, `latest`);
- the same component at two or three versions (NetBird relay, kube-health-runner, OpenBao);
- components the factory already rebuilds still pulled from upstream.

Epic SA-9801 adds a check at every layer: the pull request that adds an image, the factory's pipeline, publishing, the release gate (`stakater/registry`), admission on our clusters, and a daily inventory. Each of those asks the same question: is this image allowed? Without one answer, each layer would keep its own copy and the copies would drift.

## Decision

1. **One list, in this repository:** `approved/images.yaml`. The factory already publishes the images it builds, and the catalogue site already shows the Red Hat images we use. The site becomes the readable view of the list.
2. **Shape copied from the Kubernetes image promoter:** one entry per image, each with a `dmap` from digest to tags. A digest is what is approved; tags are only labels for people. An entry with no digest approves nothing.
3. **One entry per tool.** An entry's `name` is the job it does (`oc`, `oauth-proxy`, `cloudnative-pg`), so a second image for the same job is a second entry with the same name, which the lint refuses. Repositories are unique too.
4. **Three sources only**, each tied to an address:
   - `redhat`: `registry.access.redhat.com/...` only. SCO is to run on vanilla Kubernetes as well as OpenShift (the owner, 2026-12-02), so every approved image must pull without a Red Hat login. `registry.redhat.io` and the `openshift4/*` images (`ose-cli`, `ose-oauth-proxy`, `ose-kube-rbac-proxy`) need one; `registry.access.redhat.com` serves UBI and Red Hat's hardened images (`hi/`) to anyone (checked 2026-12-02). A Red Hat image must also pass our gate (ADR-002 rev 13);
   - `factory`: `ghcr.io/stakater/ubi/<name>`, built from `images/<name>/` here;
   - `stakater`: Stakater's own code at `ghcr.io/stakater/...`. Built by its own pipeline today; through the factory's pipeline once SA-9808 is done.
5. **What a product runs today is recorded per product**, in `approved/in-use/<product>.yaml`. Each reference has a group (`redhat`, `factory`, `stakater`, `rebuild`, `remove`, `open`), a decision, the approved entry it moves to, and where that work is tracked. This is the classification SA-9803 asks for. The report compares it with the list.
6. **One tool answers the question:** `scripts/approved.sh`.
   - `lint` checks the list and every in-use file. It runs in `make verify`.
   - `check <reference>...` passes only for a reference whose repository is on the list and whose digest is approved. It fails on a tag without a digest, `latest`, no tag, or no registry, and says which.
   - `report <in-use file>` prints each image in use with its status. It exits 0, because it is report mode (SA-9804 starts in report mode).
   The other layers call `check`; none keeps its own copy.
7. **A change to the list is a pull request here.** Today `main` has no branch protection and the repository has no CODEOWNERS, so "needs an approving review" is a convention, not enforced. Enforcing it is a human step (see the story).

## What the list may claim

An entry means: this digest may be used by Stakater products. It does not mean "certified" (ADR-002) or "works on OpenShift" (CLAUDE.md). For a `factory` entry, the image passed this repository's checks; for `redhat`, Red Hat ships it; for `stakater`, it is Stakater's own code.

## Consequences

- OpenShift-only helpers have no place on the list: `oc` becomes one `kubectl` image with a shell (the jobs that used `oc` only `get` and `patch`), built by the factory because `hi/kubectl` has no shell and failed our gate on 2026-12-02; OpenShift's `oauth-proxy` becomes `oauth2-proxy` against an OpenID Connect provider.

- Moving a product to a new image version means a PR here first, adding the digest to `dmap`. That is the point. Renovate or the publish workflow can open it for `factory` entries (follow-up).
  - *Note, 2026-12-04 (story A.2; not a change of decision):* the publish workflow now opens that PR. Its `approve` job runs `scripts/approved-add.sh` for each image the run published, which adds the digest to the image's `factory` entry (or a new entry) and never touches `redhat` or `stakater` entries, and opens one PR on `auto/approved-<run id>`. A person still reviews and merges it (decision 7).
- Images a product starts at runtime, rather than through a chart (PostgreSQL pods, etcd pods, sidecars), are not in a chart render. They still need entries, and only the admission layer (SA-9811) will catch a miss.
- Crossplane packages are not in the first version. They follow in the same file, with `kind: xpkg`.
- Stakater's private packages cannot be read without `read:packages`. Their entries are added once a digest can be read, and until then the report shows them as not pinned.
