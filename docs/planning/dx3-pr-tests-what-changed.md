# DX.3 — a pull request tests only what it can affect

Story: `docs/roadmap.md` DX.3 (👍 Approved by the owner 2026-12-04: "test only
what changed"). Driver: every pull request that touches `images/**` runs the
whole matrix, about 28 images and the etcd stack, around 45 minutes, even when
one image changed.

## Why (one paragraph)

`images.yaml`'s `list` job lists every image directory and every stack on every
run. A version bump of one image waits for 27 builds it cannot have changed,
and each of those can fail for its own reasons (an upstream flake, a rate
limit), which blocks an unrelated change. The cost is paid on every pull
request, by the factory team and by the re-scan's fix pull requests alike.

## Governing constraints

- CLAUDE.md "Do not weaken a check": anything that can affect more than one
  image (scripts, `tools.env`, the Makefile, the workflows, test fixtures)
  still tests everything. A path the rule does not know tests everything.
- CLAUDE.md "One step, one script": the choice is `scripts/pr-images.sh`; the
  workflow only calls it.
- ADR-010: an image's functional test is part of the image; a change to
  `functional/` or `smoke/` tests the image (unlike publishing, where
  `changed-images.sh` leaves test-only changes out).
- Story E.1: a stack is tested whenever any of its images is.
- `docs/hardened-actions.md`: harden-runner first, actions pinned by SHA,
  `contents: read`, no new permission.

## Prior art

- Kubernetes Prow presubmits, `run_if_changed`: a job runs only when a changed
  file matches its pattern (`docs/references.md` §15).
- Wolfi (`wolfi-dev/os`): a pull request builds only the packages whose
  definitions it changed.
- Improved: shared files fall back to everything, and dependents are derived
  from the images' own files, so the mapping cannot drift from the tests.

## Design

`scripts/pr-images.sh <base-sha> <head-sha>` prints
`{"dirs":[...],"stacks":[...]}`:

| Changed file | Tested |
|---|---|
| `images/<name>/**` (tests included) | that image; every image whose own files read its directory, until nothing is added; every stack listing any of them |
| `stacks/<name>/**` | that stack and the images it lists |
| `docs/**`, `approved/**`, `site/**`, `.claude/**`, top-level `*.md` | nothing |
| anything else (`scripts/**`, `tools.env`, `Makefile`, workflows, `tests/**`, `renovate.json`, ...) | every image and stack |
| all-zero base (not a pull request) | every image and stack |

"Reads it" means the image's own files contain the path `images/<name>/` (a
checkout dependency: plugin-barman-cloud's smoke test runs
`images/cloudnative-pg/smoke/deploy.sh`). Derived with `git grep` at the head
commit, not kept as a list. On 2026-12-04 that is the only such pair.

2026-12-04, owner's decision: images that only use our *published* build of
another image (`ghcr.io/stakater/ubi/<name>`, or its `tools.env` pin) are no
longer listed. Their test runs a pinned digest, so a change to the other
image's source does not change what they test; the real change reaches them
when Renovate bumps `tools.env`, which tests everything.

`images.yaml`, `list` job: checkout with `fetch-depth: 2`; on `pull_request`
the base is `HEAD^1` of the merge commit, otherwise all zeros. Job names do not
change.

Not changing: `publish.yaml` and `changed-images.sh`, `retest.yaml`, the
`hermetic` and `smoke-selftest` jobs (they run on every run, as today), the
workflow's path filter.

## Checks (red first)

`tests/run.sh`, unit, a fixture git repository: one image changed → it and its
stack; an image's test changed → also the image that reads its directory; an
image changed → not the images that only use our published, pinned build of
it; a stack-only change
→ the stack and its images; docs → nothing; a script, `tools.env`, or an
unknown file → everything; a removed image → not listed; all-zero base →
everything; an unknown commit fails.

End to end: this pull request changes `scripts/` and the workflow, so its own
run must list everything.

## Human steps and outward-facing actions

Merging is the owner's. Branch protection on `main` is not set up (checked
2026-12-04, no rulesets); if it later requires per-image check names, a
skipped image's check never reports, so require the `list` job and the
`verify` check instead.

## Out of scope

- Crossplane core's pin is used by every package's smoke test through
  `scripts/xpkg-smoke.sh`, not by the packages' own files, so a change to
  `images/crossplane` does not list the packages, for the same reason: they run its published, pinned build.

## Done means

`tests/run.sh` cases pass; `make verify` green; this pull request's own run
lists every image; a later one-image pull request runs one image job.

## Narrower, 2026-12-16 (owner: "we are wasting tons of unnecessary CI cycles")

One changed lint rule rebuilt all 58 images (#449), because any shared file
meant everything. Of the last eight pull requests seven built every image, about
400 builds. Now:

- files that cannot change a built image list nothing: the rules, `tests/`,
  `renovate.json`, the other workflows, and the scripts only those use
  (`STATIC_SCRIPTS` in `scripts/pr-images.sh`). `tests/run.sh` fails if
  anything the image or stack jobs run calls one;
- a pin in `tools.env` lists the images and stacks that name it, or everything
  if a pipeline script does;
- the functional tests' library lists the images that use it;
- `tools/<name>/`, the source of a pipeline tool, lists nothing: images are
  built with its published image, and the bump of that pin in `tools.env` is
  what tests them. `tests/run.sh` fails if anything the image or stack jobs run
  reads a tool's source. #431 built 54 images before this; now none.

## Narrower, 2026-12-21 (owner: "why so many checks on this chart hardening?")

#598 changed only `scripts/check-regression-test.sh` and its tests, and #586's
chart work changed the chart test's scripts: both built all 69 images and 7
stacks. Now:

- the pull-request gates' own scripts (`check-regression-test.sh`,
  `check-sweep.sh`, `advisory-review.sh`) are in `STATIC_SCRIPTS`: only their
  workflows run them. #598 now builds nothing;
- the chart test's scripts (`CHART_SCRIPTS`: `chart-test.sh`,
  `chart-deploy.sh`, `chart-postrender.sh`, `chart-cleanup.sh`) list the images
  whose `image.yaml` declares `charts:`. `smoke-kind.sh` runs `chart-test.sh`
  for every image, but for one without charts it stops before any cluster
  work, and `tests/run.sh` covers that path on every pull request;
- `charts/<name>/`, a chart the factory builds (ADR-012 revision 4), lists the
  images and stacks that name its directory.

Still everything: `scripts/smoke-test.sh` runs for every image, so a change to
it re-tests every image, and today that means rebuilding each one. Re-testing
the published digests instead is story DX.4 (SA-10600).

Replayed on the same eight: 4 of the 7 need three images or fewer. Not changed:
any other shared file still means everything.
