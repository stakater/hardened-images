# V.4 — a Go binary names the release it was built from

Story: `docs/roadmap.md` V.4. Driver: Jira SA-10720, found while admitting
kopia (SA-10613, 2026-12-24): kopia needed a VEX statement for
CVE-2026-45695, an advisory its release already fixes.

## Why (one paragraph)

A Go binary records its main module's version in its build information, and
both scanners read it from there (trivy, and grype through syft). Go takes it
from version control at build time: `vX.Y.Z` when the commit has that tag and
the tree is clean, `vX.Y.Z+dirty` when the tree differs, a pseudo-version
`v0.0.0-<time>-<hash>` when there is a repository but no tag, and `(devel)`
when there is no repository at all. The factory's build has no repository
(`scripts/prefetch.sh` deleted `src/.git`), so every Go image says
`(devel)`. A module with no version matches no advisory: the gate is blind to
advisories against a Go image's own module, the opposite of a false alarm.
The pseudo-version the ticket saw is what a build in a checkout without its
tag gives; trivy compares `v0.0.0-…` below every fixed version and reports
every advisory ever fixed in the project (seen locally on kopia,
CVE-2026-45695).

## Evidence (2026-12-25)

- The published kopia `v0.23.1-1` (publish run 51662591034, its evidence
  artifact): syft's image SBOM lists `github.com/kopia/kopia` with version
  `UNKNOWN` (syft's name for `(devel)`: it derives a pseudo-version from the
  `vcs.*` build settings when Go wrote any), and trivy reports nothing for
  `usr/bin/kopia`.
- A fixture module `github.com/kopia/kopia` built with Go 1.27.5
  (`golang:1.27.5@sha256:69a667…`), scanned with trivy 0.76.2 and grype
  (pinned in `tools.env`):

  | How it was built | `go version -m` (mod) | trivy | grype |
  |---|---|---|---|
  | no `.git` (the factory today) | `(devel)` | nothing | nothing |
  | `.git`, no tag, a file changed | `v0.0.0-…-d8b598e83227+dirty` | CVE-2026-45695 CRITICAL, GHSA-j5vm-7qcc-2wwg LOW | nothing |
  | tag `v0.23.1`, clean | `v0.23.1` | nothing | nothing |
  | tag `v0.23.1`, a file changed | `v0.23.1+dirty` | nothing | nothing |
  | tag `v0.22.3`, clean | `v0.22.3` | CVE-2026-45695 CRITICAL | GHSA-2q4c-3mrw-63c3 Critical |
  | tag `v0.22.3`, a file changed | `v0.22.3+dirty` | CVE-2026-45695 CRITICAL | GHSA-2q4c-3mrw-63c3 Critical |

  So both scanners compare `+dirty` as the release it decorates, and see a
  real advisory only when the binary names its release.
- Where Go cannot name the release from a tag, it stamps `v0.0.0-…` again:
  a tag `v3.5.0` on a module path without `/v3` (Prometheus' shape), a tag
  without the `v` (`1.2.3`), and a `go.mod` below the repository root (Go
  wants a `dir/vX.Y.Z` tag). A checkout owned by another user makes
  `go build` fail ("error obtaining VCS status", git's safe.directory).
  `-ldflags -X main.version=…` does not change the build information
  (`(devel)` stays): Go has no flag that sets the main module's version.

## Governing constraints

- ADR-002 rule 2: no behaviour change. The binary's code is the same; only
  its build information gains the version and `vcs.*` settings.
- ADR-003: no network in the build. Git reads the copied metadata offline;
  the release tag is written locally from the one `fetch-source.sh` already
  checked against upstream (`git ls-remote`), not fetched again.
- CLAUDE.md "Claims match evidence": `+dirty` stays when a deviation patch
  changed the tree. It is true, and both scanners read it as the release.

## Prior art

- Chainguard (observed 2026-12-25, `cgr.dev/chainguard/crane:latest` and
  `cosign:latest`): `mod github.com/google/go-containerregistry v0.22.1+dirty`
  and `mod github.com/sigstore/cosign/v3 v3.1.7+dirty`, with `vcs.revision`
  the upstream commit and `vcs.modified=true`. They build in the release
  checkout with its tag and accept `+dirty` from their own changes. This
  story copies that.
- Red Hat Hummingbird (observed the same day, `registry.access.redhat.com/
  hi/dex:latest`, `hi/oauth2-proxy:latest`): `(devel)`, with upstream's own
  `-X …version=v2.46.1` linker flag, which trivy and syft read as a
  fallback for `(devel)`. That works only where upstream's variable name
  fits the scanners' pattern (kopia's `repo.BuildVersion` does not), so it
  is not exact for every image.

## Design

Options compared:

- (a) Build in a checkout with the release tag, as Chainguard: Go stamps the
  release itself, for every scanner (ours, Red Hat's, a customer's). Chosen.
- (b) Set the version at link time: not possible. `-X` sets a variable, not
  the build information, and Go has no other flag for it.
- (c) Leave `(devel)` and list the module with its version in the sources
  SBOM: our gate would see it (trivy reads the SBOM in the image, grype is
  given it), but a customer's scanner reading the binary would not, and every
  Go image would need a sources list. Not exact.

What changes:

- `scripts/fetch-source.sh`: for a tagged pin, records the tag it checked in
  `src/.git/stakater-release-tag`.
- `scripts/prefetch.sh` (`keep_vcs`): once Hermeto is done, instead of
  deleting `src/.git`, tags `HEAD` with that tag (a tag already in the
  checkout must be at `HEAD`), lists what the pipeline itself put in the
  source in `info/exclude` (the extra sources, `.hermeto-rpm`,
  `.hermeto-generic`, the Maven lockfile directory), and moves it to
  `<context>/src.git`. `src/` carries no git metadata, as before, so no build
  that does not ask for it sees any.
- `scripts/templates/go/Containerfile`: `COPY src.git/ /src/.git/`, and after
  `go build`, the build fails unless `go version -m` names
  `${UPSTREAM_VERSION}` or `${UPSTREAM_VERSION}+dirty`.
- `images/kopia/Containerfile`: the same two changes.

Not changing: every other image. They build exactly as before until their
Containerfile copies `src.git` (follow-up ticket, below), because their
build stages never see it.

## Checks (red first)

- Unit, `tests/run.sh` ("prefetch: …"): `src/.git` moves to `src.git`;
  `src.git` holds the release tag at the pinned commit and no marker;
  an extra source does not make the tree dirty; a changed upstream file
  does; a tag in the checkout at another commit fails; an untagged pin gets
  no tag.
- Gate, `scripts/test-gate.sh` (`make test-gate`, run on every pull request
  by `images.yaml`): `tests/fixtures/gate-go` built with the real
  `fetch-source.sh`, `prefetch.sh` and the Go template, with a dependency
  patch: at `v0.22.3` `go version -m` must say `v0.22.3+dirty` and the gate
  must fail with trivy naming CVE-2026-45695; at `v0.23.1`,
  `v0.23.1+dirty` and the gate must pass. Before the change it says
  `(devel)` and fails.
- Image: kopia's pull-request build; its image SBOM must list
  `github.com/kopia/kopia` at `v0.23.1+dirty`.

## Human steps and outward-facing actions

Merging (it publishes kopia's next release). None other.

## Out of scope

- The other Go images: each needs the two Containerfile lines and its own
  build to show Go names its release (follow-up ticket). Images Go cannot
  stamp exactly (a `vN` tag on a module without `/vN`, a tag without `v`, a
  `go.mod` below the root, an untagged pin with a snapshot name) keep
  `(devel)`; the follow-up lists them.
- Grafana's compiled-in Tempo: a dependency at the pseudo-version
  upstream's `go.mod` pins. Our build cannot change what upstream pins; its
  VEX statements stay.
- kopia's VEX statement for CVE-2026-45695: its product is a version the
  factory's binary never carried. It can go once this lands.

## Done means

The roadmap Done line; `make verify` and `make test-gate` green; kopia's
image SBOM shows `v0.23.1+dirty`; the follow-up ticket filed.
