# ADR-004: Parameterised, digest-pinned base images

- **Status:** Accepted. Revision 4, 2026-12-09 (a Red Hat hardened image, `hi/`, as the runtime base when the image is that product plus our additions built from source; story L.2a; accepted by the owner 2026-12-09). Revision 3, 2026-12-04 (a UBI application image as the runtime base, for a server the factory cannot build; story J.1). Revision 2, 2026-11-25. Earlier revisions are in `archive/`.
- **References:** Iron Bank `BASE_REGISTRY/BASE_IMAGE/BASE_TAG` rule; Renovate `pinDigests` (see `docs/references.md` §1); Red Hat's UBI nginx images and NetBird's own `Dockerfile.ubi` (§18); upstream's `valkey/valkey-bundle` and Red Hat's `hi/valkey` (§24)

## Decision

### Runtime base (shipped)
Every Containerfile declares, before the runtime `FROM`:
```
ARG BASE_REGISTRY=registry.access.redhat.com
ARG BASE_IMAGE=ubi9/ubi-minimal
# renovate: datasource=docker depName=registry.access.redhat.com/ubi9/ubi-minimal
ARG BASE_TAG=latest@sha256:<digest>
FROM ${BASE_REGISTRY}/${BASE_IMAGE}:${BASE_TAG}
```
- The defaults must build as-is (Iron Bank rule). CI may override `BASE_REGISTRY` to a mirror, for air-gapped or customer-side rebuilds.
- The Containerfile ARG defaults are the **single source of truth** for the base. CI passes nothing except an optional `BASE_REGISTRY` override, so `image.yaml` and the Containerfile can't drift apart.
- A `# renovate: datasource=docker depName=…` comment above `ARG BASE_TAG` lets a Renovate regex manager pin and refresh `tag@digest` (ARG-based `FROM` lines aren't reliably handled by the standard dockerfile manager; ⚠️ confirm on the first Dependency Dashboard run).
- Renovate keeps the digest current and **automerges UBI digest bumps after green CI**. This is the one exception to factory-team review (ADR-002 rule 6) and the only route for runtime-OS CVE fixes (ADR-003 §5). Each automerged bump is a new release of the image (ADR-002 rule 3).
- **Which UBI:** `ubi9/ubi-minimal` by default. `ubi9/ubi-micro` when the binary is static and needs no shell or package manager, proven with preflight and a start-up test. Every RPM in the base is something we patch under the SLA, so a static Go binary should be considered for `ubi-micro` when it is admitted. **`ubi-micro` ships no CA bundle** (checked 2026-11-25 against the image contents; `ubi-minimal` ships one), so it only suits binaries that make no outbound TLS connections. OpenCost calls cloud pricing APIs and stays on `ubi-minimal`.
- A UBI base is mandatory for certification, or a Red Hat hardened image under the rule below.
- **Where a runtime base may come from** (`scripts/check-image.sh` rule 26): `BASE_REGISTRY` is `registry.access.redhat.com` (no login), and `BASE_IMAGE` is a UBI image (`ubi<N>/<name>`) or, under the rule below, `hi/<image name>`. Any other base fails the rule; a mirror is an override at build time, never the default.
- **A UBI application image, when the image must run a server the factory cannot build.** NetBird's dashboard (story J.1) is static files that need a web server; the factory builds Go and JavaScript, not nginx (C), and installing the nginx RPM in the build would need the network (ADR-003 §5). Such an image takes Red Hat's UBI image of that server as its base, from `registry.access.redhat.com` (no login), pinned and refreshed like `ubi-minimal`: first `ubi9/nginx-126`. Its digest bumps should be automerged the same way; ⚠️ not yet: that is one line in `renovate.json`, left to a pull request of its own because a change there rebuilds every image (story DX.3). Until then a person merges them. The base's own files are not changed (preflight `HasModifiedFiles`); the image adds its configuration as new files, and its labels override the base's that would mislead (`usage`, `io.openshift.expose-services`, the s2i script URLs). Cost: these images are larger (`ubi9/nginx-126`: 311 RPMs, with Python, Perl and dnf, against 111 in `ubi-minimal`, counted from Red Hat's catalog on 2026-12-04), and every RPM is ours to patch through base bumps. Red Hat's hardened `hi/nginx` is far smaller (nginx 1.30, 46 RPMs) but has no `envsubst`, which NetBird's start-up script needs, and is a Hummingbird image, not UBI (⚠️ not tried with preflight); re-check when either changes.

- **A Red Hat hardened image (`hi/`), when the image is that Red Hat product plus our additions built from source.** Valkey (story L.2a) is Red Hat's `hi/valkey` with the JSON and search modules we build from source: `FROM registry.access.redhat.com/hi/valkey` pinned by digest. The conditions:
  - the image is the product the base is: `BASE_IMAGE` is `hi/<the image's name>` (rule 26). A hardened image is not a general-purpose base for something else; for that, UBI stays the base;
  - it is pinned by digest in the Containerfile `ARG BASE_TAG`, with the `# renovate:` comment, like `ubi-minimal`, and the defaults are the single source of truth as above;
  - Red Hat certification's preflight must pass on the result (the dry run in every build). Evidence for `hi/valkey:9.2.1`, preflight 1.23.0 run on the base itself on 2026-12-09: `BasedOnUbi`, `HasSupportedRedHatBaseImage`, `RunAsNonRoot` and `HasRequiredLabel` pass; `HasLicense` (no `/licenses`) and `HasNoProhibitedLabels` (Red Hat's `name`, `vendor`, `maintainer`) fail on the bare base, and our layer fixes both (`/licenses`, our labels per ADR-009);
  - the base's own files are not changed (preflight `HasModifiedFiles`); our additions are new files;
  - Renovate keeps the digest current. Its bumps are merged by a person for now, as the UBI application images' are (⚠️ automerge is the `renovate.json` change story DX.3 owns);
  - the product's version is the base's: `upstream.version` is the version of the server in the base, the build fails unless the base's server reports it, and the tag follows it.
  Cost: the server is Red Hat's build, so a server CVE is fixed when Red Hat publishes a new `hi/valkey` and the digest moves, not by us; and a Hummingbird image is "based on UBI" for preflight but is not UBI (`ID=hummingbird`, `ID_LIKE="fedora rhel"`). Its licence label points at the UBI EULA, so it is redistributable as UBI is. ⚠️ **The CVE gate sees the base's packages with one scanner, not two.** trivy 0.76.2 (our pin) does not recognise Hummingbird ("Detected OS family=none", "Unsupported os") and scans none of `hi/valkey`'s RPMs; grype v0.122.1 does (distro `hummingbird`, `idLike` fedora, redhat) and found no fixable vulnerability on 2026-12-09. trivy still reads the compiled-in sources list. So "no fixable critical or high by two scanners" holds for our modules' sources, and only grype's view for the base's packages, until trivy supports Hummingbird or the gate changes (Jira, filed with story L.2a). The same gap is why `hi/postgresql` is scanned with grype on the catalogue site (README).

### Build-stage base (not shipped)
- Language toolchain images (e.g. `docker.io/library/golang`) are allowed because they are not shipped.
- They are **pinned by digest in the same way as the runtime base**: a `# renovate:` comment above an `ARG` holding `tag@digest`. An unpinned toolchain image is an unpinned build input, which ADR-003 forbids.
- Toolchain bumps are **not automerged**. A toolchain change can alter the binary and needs a factory-team review. A patch-level bump made to fix a vulnerability is a deviation under ADR-002 rule 2.
- When upstream's required Go version is available in `registry.access.redhat.com/ubi9/go-toolset`, prefer that: it is the prerequisite for any future FIPS claim.

### Architecture
Digests are pinned for `linux/amd64` builds only (ADR-002 rule 8).

## Consequences
- \+ One base change = one Renovate PR across all images.
- \+ Customers or partners can rebuild against their own mirror with no edits.
- − The digest is the real pin; the tag is only a hint to Renovate. Moving to UBI 10 is a deliberate `BASE_IMAGE` change, never automatic.
- − Base bumps publish without a person looking. The PR pipeline is the safeguard, so it must include a start-up test of the image, not only scans.

## Enforcement
`scripts/check-image.sh` rule 10 fails any Containerfile whose base or toolchain image is not pinned by digest. Rule 26 fails a runtime base that is not from `registry.access.redhat.com`, or is neither `ubi<N>/<name>` nor `hi/<the image's name>`. ⚠️ Renovate's handling of the two `ARG` patterns is configured and validated but has not run on this repo yet.
