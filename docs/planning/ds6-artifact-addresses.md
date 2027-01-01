# DS.6 — one product prefix on GHCR: `hardened/images/<name>` and `hardened/charts/<name>`

Story: `docs/roadmap.md` DS.6 (👍 approved by the owner 2026-12-29). Driver:
the owner, 2026-12-29: "i don't like to be under ubi", proposing
`ghcr.io/stakater/hardened/images/` and `ghcr.io/stakater/hardened/charts/`.
Decision: `docs/adr/ADR-013-artifact-addresses.md` (accepted 2026-12-29).
Jira SA-11076.

## Why (one paragraph)

Every image is published at `ghcr.io/stakater/ubi/<name>`, a name that says
which base the runtime stage uses rather than what the product is, that is
already untrue (valkey runs on Hummingbird), and that shares nothing with the
planned chart address `hardened-charts/<name>`. The product is Stakater
Hardened Artifacts; images and charts belong side by side under one prefix,
and the same software is often both (valkey; the Redis images and
`charts/redis`). ADR-013 has the reasoning and the alternatives.

## Governing constraints

- ADR-013 (all of it): the addresses, `<name>` unique within a kind, Crossplane
  packages are images, `ubi/` frozen and never copied (decision 5), release
  numbers continue (decision 6), internal prefixes unchanged, customer
  addresses keep the path.
- ADR-002 rule 3: a release tag is never changed or removed; push by digest,
  sign and attest, tag last. Revision 23: every package private.
- ADR-005 rule 3: a package's `dependsOn` names our own builds.
- ADR-011: the approved list names each digest with its repository.
- CLAUDE.md: never delete a tag or package from GHCR; merging to `main`
  publishes; red before green; one step, one script; workflows only use
  `stakater/actions` pinned by SHA.

## Prior art

`docs/references.md` §41: CloudNativePG (`ghcr.io/cloudnative-pg/cloudnative-pg`
and `ghcr.io/cloudnative-pg/charts/cloudnative-pg`) and Jetstack
(`quay.io/jetstack/charts/cert-manager`), read in the registries on
2026-12-29. Gap: release numbers continued across two addresses (ours, §41).

## Design

The charts (publishing the charts the factory writes at `hardened/charts/<name>`)
have a plan of their own: `docs/planning/ds6-chart-publishing.md`
(owner, 2027-01-01). The steps below are the images'.

One pull request per step, in order.

1. **The path check (ADR-013 ⚠️).** A manual workflow,
   `.github/workflows/ds6-path-check.yaml`, run by a person: it copies the
   newest published release of one image (`opencost`, the pilot), by digest
   and with no tag, from `ghcr.io/stakater/ubi/<name>` to
   `ghcr.io/stakater/hardened/images/<name>` (`scripts/copy-image.sh` with no
   tag), then asserts the new package is private (`scripts/assert-visibility.sh`).
   It answers whether this repository's workflow token may create a package
   three levels deep. The copy is one untagged digest, the same bytes as a
   release under `ubi/`; it is the only exception to decision 5, recorded here,
   and the cutover's first release of that image lands in the same package.
   Charts: the same GHCR rule (same depth, same organisation, same token) is
   then shown for images only; the first chart push (C.3 step 11) is the
   charts path's own proof. If GHCR refuses: stop, revise ADR-013 to its
   fallback (`hardened-images/`, `hardened-charts/`), and replan.
   *Done 2026-12-29:* run 52634892965 created
   `ghcr.io/stakater/hardened/images/opencost`, private, with the one
   untagged digest `sha256:a240128f…`. GHCR accepts the path; step 2 next.
2. **Readers of releases read both addresses** (nothing published moves):
   `scripts/list-tags.sh` callers, `next-release.sh` (decision 6: one more than
   the newest at either), `published-release.sh`, `latest-release.sh` users,
   the re-test, the re-scan, `check-sweep.sh`, `site-data.sh`,
   `approved.sh`. One variable for each prefix in `scripts/lib.sh`
   (`STAGING_PREFIX`, `FROZEN_PREFIX`), so no script spells either address.
3. **The cutover:** `publish-plan.sh` gives `ghcr.io/stakater/hardened/images/<name>`
   as the staging repository; `approved-add.sh` writes it; a Crossplane
   package's `dependsOn` (and `tools.env` pins of our own packages) name it.
   Nothing more is published under `ubi/`.
4. **ADR-002 and ADR-012 revisions** pointing to ADR-013 (after PR #924,
   ADR-002 revision 27), `CLAUDE.md`, the README, `docs/`, the catalogue site.
5. **Products** move at their next image bump, in their image-swap pull
   requests (none just for the address).

## Checks (red first)

- Step 1: `tests/run.sh` "ds6-path-check.yaml": manual only, `packages: write`
  in its one job and nowhere else, copies with `copy-image.sh` to
  `ghcr.io/stakater/hardened/images/` with no tag, and asserts private. Then
  the run itself (outward-facing, below) is the answer.
- Step 2: for each reader, a case with tags at both addresses (stub registry):
  the newest release found at either; `next-release.sh` continues the number.
- Step 3: `publish-plan.sh` gives the new repository; the publish rehearsal
  (`publish-rehearsal.sh`) publishes there; `xpkg-deps.sh` refuses a
  `dependsOn` at `ubi/` for a new build.
- Every step: `make verify` green, the PR's own pipeline green.

## Human steps and outward-facing actions

- Step 1's workflow run creates `ghcr.io/stakater/hardened/images/opencost`
  (private, one untagged digest). Run by the owner's instruction of
  2026-12-29 ("start step 1"): `gh workflow run ds6-path-check.yaml -f image=opencost`.
- Step 3's first merge publishes to the new path.
- The DS.2 channel's owners change its source to `hardened/` (the DS.2 plan,
  as changed by ADR-013).

## Out of scope

- Moving, re-tagging, copying (beyond step 1's one digest) or deleting
  anything under `ubi/`.
- The customer's host and credentials (DS.1, DS.2).
- Renaming `mirror/`, `tools/`, `lockfiles/`.

## Done means

- A new release of every kind publishes under `hardened/images/` with its
  number continued, signed and attested; the first chart under
  `hardened/charts/`.
- Nothing new under `ubi/`; every old release still pulls by digest.
- Every reader reads both; ADR-002, ADR-012, `CLAUDE.md`, README and site name
  the new address; `make verify` green.
