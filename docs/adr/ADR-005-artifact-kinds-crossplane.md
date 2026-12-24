# ADR-005: Artifact kinds: container and Crossplane xpkg (SCO wrappers)

- **Status:** Proposed (container implemented; xpkg being built, story X.1). Edited 2026-11-25 during review, 2026-11-27 after a spike and 2026-11-29 after a second and a third spike, and 2026-12-23 (story X.2: rule 4 now also says the smoke test takes the same path; the decision is unchanged), before first acceptance.
- **References:** Crossplane package model and its package specification (`contributing/specifications/xpkg.md`), `crossplane xpkg build --embed-runtime-image`, official extension release workflow, `ImageConfig`, `DeploymentRuntimeConfig`; Upbound UXP as prior art for a vendor Crossplane distribution (see `docs/references.md` §6)

## Context
SCO consumes many upstream Crossplane providers and functions. They are **not** deployed by OLM. Crossplane's package manager:
- pulls an xpkg (OCI image with `package.yaml`);
- installs its CRDs;
- creates a Deployment for the provider's controller.

So rebuilding only the controller image is not enough. The package must be rebuilt so that what Crossplane runs is our build. Otherwise Crossplane still pulls upstream.

## Decision
`image.yaml` gets `kind:` with two values:

| kind | Output | Certified with Red Hat? | Pipeline |
|---|---|---|---|
| `container` | UBI image | Yes (Partner Connect container component) | ADR-002/003/004 |
| `xpkg` | One image: our UBI runtime image, built like `container`, with the package metadata (`/package.yaml`) written by its own Containerfile. **That xpkg is the image the provider's pod runs** (spikes, below) | Yes, as a container image: it is an ordinary OCI image on a UBI base, and it is the operand | The same pipeline as `container` (ADR-002/003/004); the Crossplane CLI is not used (second spike, below) |

OLM bundles for Stakater-owned operators are **not** a kind here. They are built in the product repo (ADR-006), so this repo's schema does not carry them.

Wrapper rules for `xpkg`:
1. **Same upstream commit** for the runtime image and `package/` (one `upstream.commit`).
2. Package name `stakater/<provider>`, e.g. `stakater/provider-kubernetes`. Keep upstream CRD API groups unchanged: forking API groups is a permanent incompatibility.
3. **Dependencies in `crossplane.yaml`** (e.g. family providers depending on `provider-family-*`) are rewritten to our package names in the same PR. CI fails on any remaining upstream registry reference.
4. **Air gap:** customers mirror our packages and set an `ImageConfig` with `matchImages` (prefix) + `rewriteImage.prefix` to their mirror. This requires Crossplane ≥ 1.20. Use `ImageConfig` signature verification against our cosign identity. The smoke test resolves a package's dependencies the same way: each is our published build, pinned in `tools.env`, pushed to the test's own registry, and found there through an `ImageConfig` (`scripts/xpkg-smoke.sh`, story X.2, `docs/planning/x2-xpkg-dependencies.md`).
5. **Runtime overrides** (non-root UID for OpenShift SCC, resources) go in a `DeploymentRuntimeConfig` that SCO ships, not in patches to upstream.
6. **Admission is per provider** (ADR-002 rule 1), never per family. A family is admitted one member at a time, each because SCO deploys it.

## What the spike showed (2026-11-27)
Crossplane 2.5.0 and `crossplane-contrib/provider-nop` v0.6.0 on a local cluster:

- **The provider's pod runs the package image itself.** The Provider asked for `xpkg.crossplane.io/crossplane-contrib/provider-nop:v0.6.0`, and the Deployment Crossplane created runs exactly that reference, in a container named `package-runtime`.
- **The xpkg is the controller image with the package metadata added.** It has four layers: two for the runtime image, and two small ones annotated `io.crossplane.xpkg` that carry `package.yaml` (the `Provider` metadata and the CRDs). Its entrypoint is the provider binary. Its package metadata names no separate controller image.
- **Crossplane sets the pod to run as UID 2000.** OpenShift's restricted SCC rejects a fixed UID outside the namespace's range, so rule 5 below is required, not optional.

So there is no "certified runtime image plus an uncertified xpkg". There is one image, and it has to be the certified one. Whether an xpkg passes Red Hat's preflight has not been tried; nothing about it looks unusual to preflight, since it is an OCI image on a UBI base with labels, licences and a non-root user, but that is the first thing to prove.

## What the second spike showed (2026-11-29)
Crossplane 2.5.0 and `crossplane-contrib/provider-kubernetes` v1.4.1, built on UBI 9 by a plain Containerfile:

- **The Crossplane CLI is not needed.** The first version of this ADR built the package with `crossplane xpkg build --embed-runtime-image`. Since Crossplane 2.x the CLI lives in its own repository and would be one more tool to build or pin, and one more pipeline step after the image build. Crossplane's package specification says `package.yaml` must be in the root of the image's filesystem; it *prefers* a layer annotated `io.crossplane.xpkg: base`, and reads the flattened filesystem when no layer is annotated. So the Containerfile writes `/package.yaml` (upstream's `package/crossplane.yaml` followed by its CRDs, which is what the CLI writes) and nothing else changes.
- Crossplane installed that image as a Provider: Installed and Healthy, 9 CRDs. The pod ran as an arbitrary UID in group 0 with a read-only root filesystem, set by a `DeploymentRuntimeConfig`, and created the object it was asked for.
- ⚠️ Risk: the specification calls reading the flattened filesystem "primarily for backwards compatibility". If a later Crossplane drops it, every package fails its smoke test, which installs it into a real Crossplane; the fix is a step that annotates the layer.
- What the CLI did that we now do ourselves: it lints the package. `scripts/check-package.sh` checks the same rules of the specification, and the smoke test has Crossplane itself accept or refuse the package.

## What the third spike showed (2026-11-29): Configurations
The owner asked whether SCO's compositions can be on UBI too, and pass preflight. A Configuration (composite resource definitions and compositions) is a package like a provider, but Crossplane only reads it and never runs it. Tried with a small one built on `ubi9/ubi-micro` by a five-line Containerfile (`/package.yaml`, `/licenses`, the required labels, `USER 1001`), 23 MB:

- **Red Hat's preflight passed every check** (1.23.0, dry run), `BasedOnUbi` and `HasSupportedRedHatBaseImage` among them. `ubi-micro` is accepted as a base.
- **Crossplane 2.5.0 installed it**: Installed and Healthy, the definition established, the composition present.
- **It fetched its dependency by itself, from where the package said**: `dependsOn` named `ghcr.io/stakater/ubi/function-kcl`, and Crossplane installed that function from our registry. That is what rule 3 is for: had it named upstream's registry, upstream's build would have been pulled.
- **The composition worked**: a resource of the new kind produced the ConfigMap its KCL program describes.

So a Configuration can be `kind: xpkg` with `package.type: configuration`. Not built: the factory's package check and smoke test know providers and functions only (a Configuration holds definitions and compositions, and has no pod), and an image with nothing to run needs an answer for the start-up test. ⚠️ Open: SCO's compositions are Stakater's own code, so whether they are built here or in SCO's repository (ADR-006) is the owner's decision; whether Red Hat wants a never-run image as an operand goes with question 2.

## Open questions (all must be answered before the first xpkg; this ADR stays Proposed until then)
1. **Answered.** The pod runs the xpkg itself (spike, 2026-11-27). An xpkg built on our UBI runtime image passes Red Hat's preflight: on 2026-11-29 the pull request that adds `images/provider-kubernetes` ran `preflight check container` (1.23.0, dry run, nothing submitted) on it and every check passed, among them HasLicense, HasRequiredLabel, RunAsNonRoot, LayerCountAcceptable, HasModifiedFiles and BasedOnUbi. That is the tool's verdict on the image, not Red Hat's answer to question 2.
2. ⚠️ Does Red Hat accept Crossplane provider images as operands of a certified SCO operator? Ask our Red Hat partner contact; no public precedent found.
3. SCO's Crossplane version: is it ≥ 1.20 for `rewriteImage`?
4. Upjet providers are large (one image per family member). Measure build time and image count for one member before admitting a second.
5. Licence or terms check per provider: crossplane-contrib is Apache-2.0; check Upbound-official providers individually.
6. Which providers and functions does SCO deploy, and at which versions? The first one to build should be small and one SCO really uses.

## Consequences
- \+ One factory for MTO operands and SCO providers.
- − An xpkg adds package metadata to the image, and for a provider family a dependency-rewrite step, on top of the container build.
- − Question 2, and the preflight result in question 1, can each invalidate the design. A first xpkg is built as a pull-request-only experiment before anything is promised.
