# H.1 — Hermeto 0.66 for pnpm 11 and 12 lockfiles, so Grafana's web UI can be built

Story: `docs/roadmap.md` H.1, 👍 approved by the owner on 2026-12-18 ("yes
approve the Hermeto story"). Driver: the Grafana image (Jira SA-10334;
licence AGPL-3.0, signed off by the owner 2026-12-18) stopped on its web UI;
evidence in SA-10431 and on branch `feat/image-grafana` (commit `96349276`).

## Why (one paragraph)

Grafana v13.4.0 builds its web UI with pnpm 12.25.1 (`package.json`
`packageManager`). The factory's patched Hermeto (0.64.0 plus one cargo patch,
`tools/hermeto/`, ADR-003 decision 12) cannot read the lockfile pnpm 11 and
later write, which is two YAML documents in one file: upstream fixed that in
Hermeto 0.65.0 (hermetoproject/hermeto#1809). Hermeto 0.66.0 (2026-12-15)
reads it, then fails a checksum: `@types/ramda@0.30.1` and `types-ramda@0.30.1`
both get the tarball name `types-ramda-0.30.1.tgz`
(`hermeto/core/package_managers/pnpm/project.py`, around line 115), so one
overwrites the other and is checked against the other's integrity (seen
2026-12-18; the file on disk matched `types-ramda`'s lockfile integrity). And
pnpm 12 installing offline from Hermeto's output is unproven: `images/prometheus`
records pnpm 12 refusing the relative tarball paths Hermeto writes, and
hermetoproject/hermeto#1802 ("Add support for pnpm 12") is open. Grafana's Go
server already builds offline with the current Hermeto (2026-12-18), so the web
UI is the only gap.

## Governing constraints

- ADR-003 decision 12: our Hermeto is upstream's release image plus patches in
  `tools/hermeto/patches/`, each offered upstream (by a person), built and
  self-tested offline by `.github/workflows/tools.yaml`, pinned by digest in
  `tools.env` (`HERMETO_IMAGE`). A patch upstream has merged is dropped at the
  bump: the Containerfile's `git apply` then fails, which is the signal.
- ADR-003 (hermetic builds): no network in a build; typed fetchers only. pnpm
  is installed from our own lockfile with its registry integrity (decision 11,
  as `images/openbao` does for pnpm 10), or from upstream's checksum if
  upstream pins one.
- ADR-002 rule 7: no invention. If pnpm 12 needs something Hermeto does not
  do, either a patch with a reference (Hermeto's own design in #1802) or stop
  and report.
- CLAUDE.md: a pin in `tools.env` that pipeline scripts use re-tests every
  image (`scripts/pr-images.sh`); that is expected and wanted here.

## Prior art

Hermeto upstream: #1809 (pnpm 11 multi-document lockfiles, in 0.65.0), #1802
(pnpm 12, open). Our own: `tools/hermeto/patches/0001-cargo-inherited-workspace-version.patch`
(merged upstream as #1876 on 2026-12-08, so expected in 0.66.0) and its offline
self-test; `images/openbao` (pnpm from our own lockfile, Hermeto's npm fetcher).

## Design

1. `tools/hermeto/Containerfile`: base `ghcr.io/hermetoproject/hermeto:0.66.0@sha256:b6abb749da1615e4b93b2c90d6a13a76c9bf53467b9de0b008c91529cd58926e`.
   Drop `0001-cargo-inherited-workspace-version.patch` if 0.66.0 contains #1876
   (the `git apply` fails: confirm against upstream's source, then remove the
   patch; keep the cargo self-test, which now tests upstream's fix).
2. A new patch `tools/hermeto/patches/0001-pnpm-tarball-name-per-package.patch`
   (DEP-3 header: what, why, `Forwarded: no` until a person offers it): the
   pnpm fetcher names each tarball so that two packages with the same base name
   and version (a scoped and an unscoped one) cannot collide, e.g. by keeping
   the scope in the name (`types-ramda-0.30.1.tgz` and `@types+ramda-0.30.1.tgz`,
   or whatever scheme the fetcher's own npm path uses). Smallest change that
   fixes it; read how the npm fetcher names scoped tarballs first and copy that.
3. A self-test in `tools/hermeto/selftest/` (offline, in the tool's build, like
   the cargo one): a tiny pnpm project whose lockfile has `@types/ramda@0.30.1`
   and `types-ramda@0.30.1` (or two equally colliding packages), prefetched
   from a local fixture with no network, and the output must hold two distinct
   tarballs each matching its integrity. If an offline pnpm fixture is not
   possible inside the tool build, put the test in `tests/run.sh` against the
   built tool image and say why.
4. pnpm 12 offline: in a throwaway build (not shipped), install Grafana's UI
   with pnpm 12.25.1 from the 0.66 prefetch with the network off. Install pnpm
   12 itself the openbao way (our own lockfile via the npm fetcher), or from the
   checksums upstream's lockfile carries for pnpm's native executable. If pnpm
   12 refuses Hermeto's output (the prometheus note), find out exactly why and
   whether #1802's design covers it; if a further Hermeto patch is needed, it
   goes in step 2's style; if not possible without invention, stop and report.
5. `tools.env`: `HERMETO_IMAGE` to the new tool image (its version tag
   `0.66.0-1` and digest from the tools workflow's publish), comment updated
   (which patches it carries and their upstream state).
6. Every image re-tested by its PR (the pin moves): read the run; a regression
   on any image's prefetch is a blocker.
7. Then the Grafana image: finish `images/grafana` on `feat/image-grafana` (its
   own PR, add-image skill), and the grafana + grafana-operator stack
   (`stacks/grafana`) once both images are on main.

Not changing: the build scripts, the pipeline's order, any image's own files
(except where a bump forces it, each named in the PR).

## Checks (red first)

- The tool's self-test for the collision: fails on upstream 0.66.0 (show it),
  passes with the patch.
- The cargo self-test keeps passing on 0.66.0 without our cargo patch (shows
  #1876 is in upstream).
- `make verify` (check-tool.sh covers the tool's source).
- The PR that moves `HERMETO_IMAGE`: every image's prefetch and build green in
  CI.
- Grafana: the offline pnpm 12 install of its UI (step 4), then its image PR's
  CI with the functional test already written on `feat/image-grafana`.

## Human steps and outward-facing actions

- Offering the pnpm patch upstream (hermetoproject/hermeto): a person, after
  reading Hermeto's contribution and AI policy (CLAUDE.md global rule:
  `Assisted-by` trailer, or nothing if the project forbids AI-written code).
- Merging the tools PR publishes the tool image (`tools.yaml`); merging the
  pin PR changes every image's build.
- Grafana's Partner Connect component and export questionnaire.

## Out of scope

- pnpm 12 for images other than Grafana (Prometheus's note): they benefit, but
  are not moved here; a line in the backlog if any needs it.
- Building Grafana's frontend any other way (e.g. upstream's release tarball):
  that re-ships upstream binaries (ADR-002 rule 2).

## Done means

- Our Hermeto on 0.66.0 with the collision patch, self-tested offline, pinned
  in `tools.env`; every image green on it.
- Grafana's UI installed and built offline with pnpm 12 (evidence in the PR).
- `images/grafana` merged through its own PR; then `stacks/grafana` runs our
  grafana-operator with our Grafana.
- `tools.env` comment, ADR-003 decision 12's list of carried patches, and
  `docs/roadmap.md` H.1 updated; SA-10431 and SA-10334 closed with evidence.

## Findings, 2026-12-18 (steps 1 to 4 run locally)

- **Step 1 done.** Hermeto 0.66.0 has hermetoproject/hermeto#1876 (`cargo/resolver.py`
  line 140 at the tag), so the cargo patch is dropped; the cargo self-test passes on
  upstream 0.66.0 without it.
- **Step 2 done.** `tools/hermeto/patches/0001-pnpm-scoped-tarball-name.patch`: a scoped
  package's tarball is `<scope>+<name>-<version>.tgz`. Self-test in the tool's build,
  offline: on upstream 0.66.0 it fails (`AssertionError: one tarball file for two
  packages: /d/npm/types-ramda-0.30.1.tgz`), with the patch it passes
  (`types+ramda-0.30.1.tgz types-ramda-0.30.1.tgz`). Issue #493 tracks dropping it.
  ⚠️ Not yet offered upstream: `Forwarded: no`, so `scripts/check-tool.sh` (and so
  `make verify`) fails until a person forwards it and puts the pull request's URL there.
- **The prefetch works.** The patched 0.66.0 tool prefetched Grafana v13.4.0's pnpm
  dependencies: 2,856 npm tarballs, 1.7 GB, every one checked against its integrity
  ("All dependencies fetched successfully"); `types+ramda-0.30.1.tgz` and
  `types-ramda-0.30.1.tgz` side by side.
- **Step 4 stops: pnpm 12 does not install offline from Hermeto's output.** pnpm
  12.25.1 (`ghcr.io/pnpm/pnpm:12.25.1@sha256:b500fcca…`) on Node 26.13.0, network off:
  1. `ERR_PNPM_FROZEN_LOCKFILE_WITH_OUTDATED_LOCKFILE` ("Cannot update
     packageManagerDependencies"): Hermeto keeps only the last document of a pnpm 11+
     lockfile (`PnpmLock.from_file`, `documents[-1]`) and writes only that back, so the
     first document, pnpm's own (`packageManagerDependencies: pnpm 12.25.1` with its
     executables' integrity), is lost. Restoring it by hand clears this. A small,
     referenced patch (pnpm.io/lockfile, the comment in Hermeto's own code) would keep it.
  2. With that restored: `relative URL without a base` for every registry package.
     Hermeto writes a registry package's `resolution.tarball` as a bare file name, to be
     resolved against `registry=file://…/deps/pnpm/npm/`; pnpm 12's fetcher does not
     resolve it (the note in `images/prometheus/Containerfile`).
  3. With each tarball rewritten by hand to an absolute `file://` URL:
     `ERR_PNPM_RESOLUTION_SHAPE_MISMATCH`, "2856 lockfile entries failed verification:
     a registry-style dependency path is backed by a non-registry resolution". pnpm 12
     verifies that a registry package keeps a registry resolution, so any rewrite of the
     lockfile, which is how Hermeto's pnpm support works, is refused.
  So pnpm 12 needs the lockfile left as upstream wrote it and the tarballs served as a
  registry (package metadata plus tarballs at registry paths, over HTTP inside the
  build). Hermeto does not do that, no reference we hold does it for pnpm, and
  hermetoproject/hermeto#1802 ("Add support for pnpm 12") is open with no design. That
  is beyond a small patch (ADR-002 rule 7): the story stops here for a decision.

## Options for the owner (Grafana's web UI)

1. Wait for upstream Hermeto's pnpm 12 support (#1802), and ship the tool change
   (0.66.0 plus the tarball-name patch) now: it is needed on any path.
2. A story of its own: serve the prefetched tarballs as a local npm registry inside the
   build stage (metadata generated from the lockfile, a static server on localhost, no
   network), with an ADR-003 decision and the risk named, since no reference does it.
3. Build Grafana's UI with pnpm 11 against a lockfile we regenerate with pnpm 11: a
   patch to upstream's lockfile, which ADR-002 rule 2 allows only for dependency bumps
   that fix a vulnerability; so not without an ADR change.
