# Stakater Hardened Artifacts

Hardened container images and Helm charts of the open-source software Stakater's products ship, and that customers can buy on their own. Every image is **rebuilt from source** on Red Hat UBI, **proven to work**, and published with the evidence to check it yourself.

**Browse the catalogue:** https://stakater.github.io/hardened-images/: a card and a page of its own for every product (products/<id>/, plain HTML with a markdown copy, listed in sitemap.xml and llms.txt), and every image and chart, its releases, its vulnerability scan, its test history and the commands to verify it.

## What "hardened" means here

"Hardened" has no standard definition, so this is ours. Every image published from this repository:

- is **rebuilt from source** at a pinned upstream commit, with the network off during the build, on a digest-pinned UBI base ([ADR-003](docs/adr/ADR-003-hermetic-builds.md), [ADR-004](docs/adr/ADR-004-base-images.md));
- has **no fixable critical or high vulnerability** by two scanners, trivy and grype, or a dated exception its named owner accepted, which runs out within 30 days ([ADR-008](docs/adr/ADR-008-supply-chain-evidence.md));
- **runs as a non-root, arbitrary user** with a read-only root filesystem, no capabilities and no route to the internet: its smoke test passes that way under restricted pod security, and it is tested on a real OpenShift cluster on every publish and every day;
- **does its job**: a functional test of what it is for, with a control that must fail when the image does nothing ([ADR-010](docs/adr/ADR-010-proving-an-image-works.md));
- is **scanned and tested again every day** as published, and a new vulnerability opens a fix pull request by itself;
- is **signed**, with two SBOMs, build provenance and a signed record of the tests it passed.

## How it works

```mermaid
flowchart LR
  UP["Upstream project<br/>pinned commit"] --> PIPE
  UBI["Red Hat UBI<br/>pinned digest"] --> PIPE
  DATA["images/NAME/<br/>charts/NAME/"] --> PIPE
  PIPE["Pipeline<br/>offline build, two scanners,<br/>smoke, functional and<br/>OpenShift tests"] -->|signed, with SBOMs,<br/>provenance, test record| REG["GHCR<br/>(private)"]
  REG -->|by digest| PROD["Stakater products<br/>and customers"]
  REN["Renovate and<br/>daily re-scan"] -.->|bump and fix<br/>pull requests| DATA
```

Each image is data in `images/<name>/`, each chart in `charts/<name>/`; the pipeline is the same for all of them. A pull request builds and checks everything it can affect; a merge to `main` publishes, signs, then runs the release on OpenShift. The full picture, with every step: [docs/how-it-works.md](docs/how-it-works.md).

## Use an image

Images are private. Customers get them from Stakater, with credentials; Stakater products pin them by digest. Each image's page on the catalogue site gives its digest; the address comes with the credentials.

Verify what you pulled (cosign 3 or newer):

```sh
REF=ghcr.io/stakater/ubi/<name>@sha256:<digest>
# Releases signed before 2026-12-01 name the repository's old name, certified-images.
ID='^https://github.com/stakater/(hardened|certified)-images/\.github/workflows/build-certify\.yaml@refs/heads/main$'
ISSUER=https://token.actions.githubusercontent.com

cosign verify "$REF" --certificate-identity-regexp "$ID" --certificate-oidc-issuer "$ISSUER"
cosign verify-attestation --type spdxjson "$REF" --certificate-identity-regexp "$ID" --certificate-oidc-issuer "$ISSUER"
gh attestation verify "oci://$REF" --repo stakater/hardened-images \
  --signer-workflow stakater/hardened-images/.github/workflows/build-certify.yaml
```

Keep a pinned image current: a release is tagged `<upstream-version>-<release>` (`v0.84.0-16`, [ADR-014](docs/adr/ADR-014-release-tags.md)), which Renovate's default misreads; extend `github>stakater/hardened-images//renovate-presets/hardened-artifacts`, or see [docs/consuming-releases.md](docs/consuming-releases.md) for Dependabot, Flux and Argo CD Image Updater.

Is a digest approved for a Stakater product? `scripts/approved.sh check <registry/repository:tag@sha256:...>` ([ADR-011](docs/adr/ADR-011-approved-image-list.md)).

## Contribute

- **Add an image:** `/add-image <name> <owner/repo> <tag>` in Claude Code, or by hand: [docs/development.md](docs/development.md).
- **Fix a vulnerability:** `/fix-cve`, or `.claude/skills/fix-cve/SKILL.md`.
- **Work a Jira ticket:** [docs/contributing.md](docs/contributing.md).
- **Run it locally:** `make verify` (the repository's checks), `make image IMAGE=<name>` (build and check one image). You need docker or podman, `make`, `git` and `jq`; every other tool runs from a pinned image.

## Documentation

| | |
|---|---|
| Why this exists, for whom | [docs/vision.md](docs/vision.md) |
| How we work | [docs/method.md](docs/method.md) |
| The pipeline, step by step, with diagrams | [docs/how-it-works.md](docs/how-it-works.md) |
| What works today, and what is still unverified | [docs/status.md](docs/status.md) |
| Decisions (ADRs) | [docs/adr/](docs/adr/README.md) |
| Keeping a pinned image current: the release tags, and the setting for Renovate, Dependabot, Flux and Argo CD Image Updater | [docs/consuming-releases.md](docs/consuming-releases.md) |
| Stories and their state | [docs/roadmap.md](docs/roadmap.md) |
| How an image is tested | [docs/testing.md](docs/testing.md) |
| Licences: what each allows | [docs/licences-tldr.md](docs/licences-tldr.md), [docs/licences.md](docs/licences.md) |
| Setup and secrets | [docs/setup.md](docs/setup.md) |
| Layout, local commands, adding an image by hand | [docs/development.md](docs/development.md) |
| The prior art each decision copies | [docs/references.md](docs/references.md) |
| Red Hat: what stays, and why nothing is distributed there | [docs/red-hat-distribution.md](docs/red-hat-distribution.md) |

The product is called Stakater Hardened Artifacts since 2026-12-25; the repository keeps the name `hardened-images`, and was called `certified-images` until 2026-12-01.
