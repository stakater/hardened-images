# DX.4 — a change to a test re-tests the published images, without rebuilding them

Story: `docs/roadmap.md` DX.4 (👍 approved by the owner 2026-12-21: "approve
DX.4"). Jira SA-10600. Driver: #586 (the hardened Valkey chart) changed a
`testPod` branch in `scripts/smoke-test.sh` that only Valkey's chart uses, and
its pull request rebuilt all 69 images and 7 stacks from source. Follows
DX.3's narrowing of 2026-12-21 (#609, SA-10599), which could not help here.

## Why (one paragraph)

`scripts/smoke-test.sh` runs for every image, so a change to it must test
every image: `pr-images.sh` is right to list them all. What is wasted is the
build. Every listed image goes through `build-certify.yaml` (pinned source,
prefetch, offline build, SBOMs, CVE gate, preflight, publish rehearsal)
before its tests run, yet a test script cannot change what a build produces.
The same tests can run on the release we already published, the way the
daily re-test does. Measured on 2026-12-21: #586's image jobs took a median
of 7.8 minutes and 509 runner-minutes for 57 images; the last scheduled daily
re-test (run 50738201685) took a median of 2.9 minutes and 241 runner-minutes
for 68 images. The same is true of the most common test-only pull request: an
image's own `functional/` or `smoke/` change (#596, cloudnative-pg), which a
merge already does not publish.

## Governing constraints

- **ADR-010 (proving an image works):** the evidence that decides a publish
  is unchanged. DX.4 changes only what a pull request runs; a merge still
  publishes exactly what `changed-images.sh` lists, built and tested by
  `build-certify.yaml`.
- **ADR-002 rule 3 / CLAUDE.md "Merging to main publishes":** nothing here
  pushes, signs or tags. The new job only pulls (`packages: read`).
- **ADR-007 / CLAUDE.md "One step, one script":** every new step is a script
  in `scripts/`, run the same locally and in CI; the workflow only calls it.
- **ADR-011:** the re-test pulls our own published digest from GHCR, by
  digest; nothing from a tag alone.
- **CLAUDE.md "A check that cannot run must fail":** a registry that cannot be
  read is an error, never "nothing published, so skip" and never a silent
  re-test of nothing. An image with no release of its current version is
  built, as today.
- **CLAUDE.md "Unknown means everything":** a file `pr-images.sh` does not
  classify still builds every image. DX.4 only moves known test-only files
  from "build" to "re-test".
- **ADR-002 rev 23 (private packages, DS.3):** GHCR packages are private; the
  job logs in with `GITHUB_TOKEN` and `packages: read`, as `retest.yaml` does.
- **Only `stakater/actions`** pinned by SHA in the workflow (hook and
  `make verify` enforce it).
- **Q.1 gate 2:** this is a feature, not a fix; the branch is `feat/`.

## Prior art

`docs/references.md` section 10, "Proving a rebuilt image works": Konflux's
periodic integration tests against a published snapshot, and Hummingbird's
`IMAGE_URL=` mode, which runs an image's tests against a given reference
instead of a fresh build. `scripts/retest-image.sh` already copies both for
the daily re-test; DX.4 reuses it on pull requests. No new pattern.

## Design

### 1. One definition of "a test-only change" (`scripts/change-kind-lib.sh`, new)

`changed-images.sh` already decides that an image whose only changes are its
tests (`functional/`, `smoke/`, and the test-only fields of `image.yaml`)
needs no new release. Move that decision into a sourced library both scripts
use, so the pull request and the publish can never disagree:

```bash
# image_change_kind <before> <after> images/<name>  ->  "none" | "test" | "image"
```

`changed-images.sh` keeps its behaviour exactly (its existing cases in
`tests/run.sh` must pass unchanged); `pr-images.sh` gains the same function.

### 2. `scripts/pr-images.sh`: a third list, `retest`

Output becomes:

```json
{"dirs":[...],"stacks":[...],"retest":[...],"retestStacks":[...]}
```

- `dirs`/`stacks`: built from this checkout and tested, as today.
- `retest`/`retestStacks`: tested against the newest published release,
  with this checkout's scripts and tests. **A directory in `dirs` is never in
  `retest`** (build wins), and the same for stacks.

New classification (everything else unchanged):

| Change | Today | DX.4 |
|---|---|---|
| `TEST_SCRIPTS` (new list, below) | every image, built | every image and stack, re-tested |
| `CHART_SCRIPTS` (DX.3, #609) | images that declare charts, built | the same images, re-tested |
| `BY_USER` (`functional-lib`, ...) | the images and stacks that name it, built | the same, re-tested |
| `charts/<name>/` (a chart the factory builds) | the images and stacks that name it, built | the same, re-tested (added while implementing: a chart is what the chart test installs, not part of the image) |
| `images/<name>/`, kind `test` (step 1) | that image and its readers, built | the same, re-tested |
| `images/<name>/`, kind `image` | built | built (unchanged) |
| `stacks/<name>/` | the stack and its images, built | unchanged in v1 (out of scope) |

`TEST_SCRIPTS` starts as: `test-image`, `check-labels`, `check-hygiene`,
`check-parity`, `check-package`, `smoke-kind`, `smoke-test`, `xpkg-smoke`,
`xpkg-smoke-cleanup`, `platform-info`, `previous-release`, `retest-image`.
`retest-image` leaves `STATIC_SCRIPTS` (the pull-request workflow now runs
it). A script stays on the list only if the invariant test below passes for
it; if it fails, take it off the list, do not weaken the test.

### 3. `scripts/retest-resolve.sh` (new): re-test only what is published

`pr-images.sh` reads no registry. The `list` job pipes its JSON through
`retest-resolve.sh`, which, for each `retest` image, looks up the newest
release of its current upstream version exactly as `retest-image.sh` does
(`publish-plan.sh`, `list-tags.sh`, `latest-release.sh`), and moves the image
to `dirs` if there is none (a new image, or a merged bump whose publish has
not run). A stack moves to `stacks` if any of its images moved. `list-tags.sh`
failing fails the job; it is never read as "not published".
`RETEST_LIST_TAGS=<script>` is the stub `tests/run.sh` uses.

### 4. `scripts/retest-image.sh`: also the image-level checks and the upgrade

Two opt-in switches, both off for the daily re-test (no change there):

- `RETEST_IMAGE_CHECKS=1`: before the smoke test, run `scripts/test-image.sh`
  on the pulled reference, with `RELEASE` taken from the tag
  (`<version>-<release>`), so labels, `/licenses`, hygiene, parity and the
  Crossplane package checks run on the published digest too.
- `RETEST_UPGRADE=1`: set `SMOKE_PREVIOUS_IMAGE` to the release before the one
  under test (`latest-release.sh --newest-first`, the second entry; none if it
  is the only release, said in the log), so `functional/upgrade.bats` runs as
  in a build.

### 5. `scripts/stack-test.sh`: `STACK_FROM_PUBLISHED=1`

For each image of the stack: the newest published release by digest, pulled
and loaded instead of built; `TEST_SOURCE_<NAME>` from `fetch-source.sh` at
that image's pin (a build leaves it today). Fails if any image has no release
(`retest-resolve.sh` will already have sent such a stack to `stacks`).

### 6. `.github/workflows/images.yaml`

- `list`: gains `packages: read` and a GHCR login, runs
  `scripts/pr-images.sh "$base" HEAD | scripts/retest-resolve.sh`, and outputs
  `retest` and `retest_stacks` beside `dirs` and `stacks`.
- New job `retest` (matrix over `retest`, `fail-fast: false`,
  `packages: read`): checkout, harden-runner, GHCR login, then
  `RETEST_IMAGE_CHECKS=1 RETEST_UPGRADE=1 scripts/retest-image.sh "$IMAGE_DIR" "$RUNNER_TEMP/retest"`;
  the job fails unless `result=passed` (as `retest.yaml`'s last step does).
  It uploads `test.log` as an artifact. No issue, no Slack, no record: those
  belong to the daily re-test.
- New job `retest-stack` (matrix over `retest_stacks`):
  `STACK_FROM_PUBLISHED=1 make stack STACK_DIR=...`.
- Job names say what ran: `re-test published (images/<name>)`, so a reviewer
  never mistakes a re-test for a build.

### What is NOT changing

- `publish.yaml`, `changed-images.sh`'s output, `build-certify.yaml`, signing,
  evidence, the daily `retest.yaml`, the OpenShift jobs.
- Anything under `STATIC_SCRIPTS` (still nothing) and any unclassified file
  (still everything, built).
- `make verify`, gate 1's sweep (`check-sweep.sh`), gate 2.

## Checks (red first)

All in `tests/run.sh` (unit), written and seen failing before the change:

1. `pr-images`, on the existing fixture plus new commits:
   - a `TEST_SCRIPTS` change: `dirs` and `stacks` empty, `retest` every image,
     `retestStacks` every stack;
   - a `TEST_SCRIPTS` change plus one image's `Containerfile`: that image in
     `dirs` only, every other image in `retest`;
   - an image's `functional/test.sh` change: that image and its readers in
     `retest`, nothing in `dirs`;
   - an image's `image.yaml` test waiver change: `retest` (same as
     `changed-images.sh`: no publish);
   - an image's `image.yaml` `upstream.commit` change: `dirs`;
   - `CHART_SCRIPTS` and `BY_USER`: their images in `retest`, not `dirs`;
   - an unknown script: everything in `dirs` (unchanged; the guard).
2. `change-kind-lib`: `changed-images.sh` and `pr-images.sh` agree on every
   fixture commit (the same image is "publish" for one exactly when it is
   "build" for the other).
3. **Invariant** `test scripts stay out of the build`: nothing `make build`
   runs (the `build` target, `build-image.sh`, and every script those call,
   transitively) calls a `TEST_SCRIPTS` script. Shown failing on a fixture
   where `build-image.sh` calls one.
4. `retest-resolve.sh` with a stub `RETEST_LIST_TAGS`: a published image
   stays in `retest`; an unpublished one moves to `dirs`; a stack with one
   unpublished image moves to `stacks`; a failing lookup fails the script.
5. `retest-image.sh`: `RETEST_IMAGE_CHECKS=1` calls the image checks with the
   tag's release (stub via `RETEST_REF`, as its existing cases do);
   `RETEST_UPGRADE=1` hands the smoke test the previous release, and says so
   when there is none.
6. `stack-test.sh` with `STACK_NO_CLUSTER=1 STACK_FROM_PUBLISHED=1`: `test.sh`
   receives the published references and a fetched source per image.
7. Static: `images.yaml` passes actionlint, zizmor and the `stakater/actions`
   check (already in `make verify`).

End to end (CI, by the implementer, said in the pull request): the pull
request that implements DX.4 changes `smoke-test.sh`, so its own `list` job
must show `dirs: []` and every image in `retest`; report its runner-minutes
against #586's 509.

## Human steps and outward-facing actions

- Merging the pull request (the owner). It publishes nothing: it changes
  scripts, tests and a workflow only.
- If branch protection later names required checks (SA-10385), the new job
  names must be added there; nothing to do today (no protection on `main`).
- None of: secrets, Partner Connect, Red Hat.

## Out of scope

- **Stack-only changes** (`stacks/<name>/test.sh`): still build the stack's
  images. A follow-up can route them to `retestStacks` once `STACK_FROM_PUBLISHED`
  has run in CI; file it as a ticket under SA-9843 when this lands.
- **Changes to the CVE gate or preflight** (`scan-image.sh`, `check-vex.sh`,
  `preflight-dry-run.sh`): they could run on the published digest
  (`rescan-image.sh` already scans one), but they decide a publish, so they
  stay "build" until a story says otherwise.
- **OpenShift on pull requests:** unchanged (none today).
- **Narrowing `smoke-test.sh` changes to fewer images:** a test script runs
  for every image; re-testing all of them is correct and is what this story
  keeps.

## Done means

- `docs/roadmap.md` DX.4 ✅, with a **Done:** line in the DX.3 style.
- All checks above green; `make verify` green with its real output in the
  pull request.
- The implementing pull request's own CI shows `dirs: []` and every image
  re-tested, with the runner-minutes compared to #586.
- Docs: `CLAUDE.md` (layout lines for `pr-images.sh`, `retest-image.sh`,
  `stack-test.sh`, and the two new scripts), `docs/planning/dx3-pr-tests-what-changed.md`
  (a pointer to this story), `docs/testing.md` (what a pull request runs),
  `README.md` "How it works" if it describes the pull-request jobs.
- Jira SA-10600 Done, every finding filed under SA-9843 and listed there.
