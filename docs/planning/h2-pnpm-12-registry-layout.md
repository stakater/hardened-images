# H.2 — pnpm 12 installs offline from a registry-shaped prefetch

Story: `docs/roadmap.md` H.2, 👍 approved by the owner on 2026-12-19 ("approve
H.2 and T.3 stories"). Driver: H.1's finding that pnpm 12 refuses every
rewrite of `pnpm-lock.yaml` Hermeto makes (SA-10443; `docs/planning/h1-hermeto-pnpm-12.md`).
Needs H.1 (our Hermeto on 0.66.0, #494) merged and published first.

## Why (one paragraph)

Grafana v13.4.0's web UI pins pnpm 12.25.1. Hermeto points pnpm at its
prefetch by rewriting the lockfile, and pnpm 12 rejects every form of it:
- bare file names fail with "relative URL without a base";
- absolute `file://` paths fail with `ERR_PNPM_RESOLUTION_SHAPE_MISMATCH` (on
  12.25.1);
- dropping the lockfile's first document fails with
  `ERR_PNPM_FROZEN_LOCKFILE_WITH_OUTDATED_LOCKFILE`.

Hermeto's maintainers found on hermetoproject/hermeto#1802 (2026-11-26) that the
only form pnpm 10, 11 and 12 all accept is a mirror "laid out like a real
registry folder", with pnpm deriving the paths itself. We asked upstream for
their plans on 2026-12-18 (no answer yet on 2026-12-19).

## Governing constraints

- ADR-003: no network in a build; typed fetchers; our Hermeto is upstream's
  plus patches each offered upstream (decision 12). Every tarball is checked
  against the lockfile's own integrity.
- ADR-002 rule 2: upstream's lockfile is used **exactly as written**, never
  regenerated or rewritten by another pnpm.
- ADR-002 rule 7: the registry layout's reference is hermeto#1802's finding.
  Serving it on loopback inside a `--network=none` build needs its own
  reference, or an ADR-003 revision naming the gap (path 3).
- Upstream AI policy (Hermeto): a patch is authored and submitted by a human,
  with an `Assisted-by` trailer.

## Prior art

- hermetoproject/hermeto#1802 (the maintainers' registry-folder finding);
  #1809 (multi-document lockfiles, in 0.65.0).
- Our H.1 work: the pnpm prefetch of Grafana's 2,856 tarballs with 0.66.0 plus
  our scoped-name patch.
- ⚠️ To find, for path 3: a reference for a package registry served on
  loopback inside an offline build. Candidates to read: Konflux's or Cachi2's
  npm or yarn handling, and Nix's pnpm store prefetch (`pnpm.fetchDeps`).

## Design

**Decision gate, 2027-01-08:** by then, either upstream has answered on #1802
with a plan and a timeline (go to path 1), or we start path 2. The owner can
move the date.

1. **Path 1, upstream does it.** When a Hermeto release writes the registry
   layout, bump our tool to it (as H.1 did) and drop our pnpm patches. Then
   step 4.
2. **Path 2, our Hermeto writes it** (a patch in `tools/hermeto/patches/`,
   offered upstream by a person). The pnpm fetcher stops rewriting the
   lockfile (both documents kept, byte for byte) and writes the prefetch as a
   registry: `<name>/` package metadata (the versions the lockfile pins, each
   with its `dist.tarball` and `dist.integrity`) and the tarballs. It sets
   pnpm's `registry` in the environment file it writes (`hermeto.env`).
3. **How pnpm reads that registry with the network off:**
   - first, try a `file:` registry URL in pnpm's config, if pnpm 12 accepts
     one (to test);
   - otherwise path 3: a static file server on 127.0.0.1 inside the web-UI
     build stage (loopback only, the network still off), with pnpm's
     `registry` pointed at it. This needs the reference above, or an ADR-003
     revision.
4. **Grafana:** `images/grafana` (branch `feat/image-grafana`) installs its web
   UI with pnpm 12.25.1 from the prefetch, offline, with
   `pnpm install --frozen-lockfile` on the untouched lockfile, then
   `make build-js`. Then the image's PR, as the add-image skill says.

## Checks (red first)

- **A pnpm 12 fixture project** (in the tool's self-test, offline):
  - a scoped and an unscoped package of the same name and version;
  - `pnpm install --frozen-lockfile` succeeds with the lockfile byte for byte
    unchanged;
  - it **fails** when a tarball is missing or altered.

  Show it failing on Hermeto 0.66.0 as it is.
- The same fixture on pnpm 10 and 11, so the change doesn't break images that
  use them: prometheus and openbao (pnpm 10) build in the PR that moves the pin.
- Grafana's web UI built offline in its image's PR.

## Human steps and outward-facing actions

- Offering the patch to hermetoproject/hermeto (a person, per their AI policy),
  and the scoped-name patch from H.1.
- Merging the tool PR (publishes the tool), then the pin PR (re-tests every
  image).

## Out of scope

- Regenerating Grafana's lockfile with another pnpm, or using its prebuilt
  frontend (ADR-002 rule 2).
- pnpm 12 for other images: they follow once this works.

## Done means

- Grafana's web UI built from source, offline, with pnpm 12, in the factory's
  pipeline; `images/grafana` merged; SA-10443 and SA-10334 closed.
- Our pnpm patches either upstream (path 1) or offered upstream (path 2).
- ADR-003 decision 12's patch list and `tools.env` comment updated; ADR-003
  revised if path 3 was used.
