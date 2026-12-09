# P.2f — the daily OpenShift re-test runs one job per image

Story: `docs/roadmap.md` P.2f (👍 approved by the owner 2026-12-06: "merge
#271 and approve P.2f"). Driver: re-test run 47614964550 (2026-12-06), in
which netbird-relay hung in its smoke test from 06:18 until the run was
cancelled at 08:54, and every image after it went untested.

## Why (one paragraph)

`.github/workflows/retest.yaml`, job `openshift` ("on OpenShift"), tests
every image's newest published release in **one step**: a shell loop over
`needs.list.outputs.dirs`, under one `timeout-minutes: 300`. One hang stops
every image after it; the step's log is readable only once the whole run ends,
so which image hung cannot be seen while it hangs; and each image's smoke
output goes to `$out/test.log`, printed nowhere in the job, so even after the
run the log says only "fetch-source: ..." and then nothing. Failures of
unrelated images also land in one red job. Pull-request and publish runs
already test OpenShift one image per job (`build-certify.yaml`, job
`openshift`, `timeout-minutes: 60`); only the daily re-test does not.

## Governing constraints

- ADR-007 rev 5 and `deploy/openshift-runner/`: the shared OpenShift cluster
  runs one job at a time (the sweep and the before/after cluster listing
  depend on it); the self-hosted runner never holds a write token and never
  runs a pull request's code. Both stay as they are.
- ADR-010: a test that cannot run must fail, never skip silently; a hang is
  a failure of that image, recorded in the test history like any other.
- ADR-010 rev 4: an image with `test.openshiftWaiver` is "not run on
  OpenShift", with no record and no issue. That stays; it becomes visible per
  image instead of a line in a shared log.
- CLAUDE.md: one step, one script (workflows only call scripts; logic goes in
  `scripts/`); scripts run on bash 3.2 and bash 5; GitHub Actions only
  `stakater/actions/<name>@<sha>`; a new rule starts as a failing case in
  `tests/run.sh`.
- The test history format (`started.json` / `finished.json`, T.2 step 6) and
  `report-openshift`'s one issue per image do not change.

## Prior art

- This repository: `build-certify.yaml` job `openshift` already runs one job
  per image on the same runner label and concurrency group.
- Read 2026-12-06 (`docs/references.md` §19): Prow periodics are one named
  job each, and Prow's entrypoint has a `timeout` and a `grace_period`.
  ⚠️ Not read: how TestGrid groups them. Was: how Prow periodic jobs and
  TestGrid split runs per component. `docs/references.md` cites them only for run records (§ Prow
  started/finished.json) and the grid (§ TestGrid). Read `docs.prow.k8s.io`
  on periodics before step 2, and add a row to `docs/references.md`; if they
  do not support it, say so in the ADR-007 note below as the missing
  reference (ADR-002 rule 7).

## Design

### 1. A time limit inside the smoke test, and a log on the hang

`scripts/retest-image.sh` runs the smoke test as
`"${smoke[@]}" >"$OUT/test.log" 2>&1` (line ~77). Add a watchdog:

- New env `RETEST_TIMEOUT` (seconds, default 1200). Portable on bash 3.2
  (macOS has no `timeout`): start the smoke command in the background, start
  a sleeper that sends TERM to the smoke command's process group after
  `RETEST_TIMEOUT`, then KILL 30 s later; `wait` for the smoke command; kill
  the sleeper. Put the helper in `scripts/lib.sh` as `run_with_limit <secs>
  <cmd...>` (one function, used here first; `smoke-openshift.sh` can adopt it
  later).
- On the limit: `result=failed`, and `test.log` ends with
  `FAIL - the test did not finish within <n> s (stopped)` followed by what
  `smoke-test.sh`'s own failure dump prints (pods, events, logs of the
  namespace). The dump is today a function inside `smoke-test.sh`
  (lines ~378–392); call it from a TERM trap in `smoke-test.sh` so the
  stopped run prints it before it exits, and make the trap also run the
  normal cleanup (namespace deletion, the cluster before/after comparison).
- `retest-image.sh` prints the last 200 lines of `test.log` to stderr when the
  result is not `passed`, so the job log shows the failure without opening an
  artifact. (kind jobs gain the same, harmlessly.)

### 2. One job per image

In `retest.yaml`, job `openshift`:

```yaml
openshift:
  name: on OpenShift (${{ matrix.dir }})
  needs: list
  if: ...unchanged...
  runs-on: [self-hosted, openshift-smoke]
  timeout-minutes: 30            # per image; RETEST_TIMEOUT (20 min) fires first
  strategy:
    fail-fast: false
    max-parallel: 1              # one image at a time on the shared cluster
    matrix:
      dir: ${{ fromJSON(needs.list.outputs.dirs) }}
  # no job-level `concurrency`: see "Risk" below
```

The loop body becomes one script, `scripts/retest-openshift.sh <dir>
<records-dir>`, holding exactly what the loop does for one image today
(retest-image.sh, the waiver line, test-record.sh, the "<name>: <result> on
OpenShift" line). The job uploads artifacts named per image:
`record-openshift-<name>` and `retest-openshift-<name>`.
`report-openshift` downloads `retest-openshift-*` with `merge-multiple:
true` (same layout as today: `<name>.env`, `<name>/test.log`), and `record`
already downloads `record-*`.

A waived image: the script prints `<name>: not run on OpenShift: <reason>`
and writes a job summary line (`$GITHUB_STEP_SUMMARY`) with the reason; the
job is green.

### Risk to check first (before step 2)

A GitHub `concurrency` group keeps one running and **one** pending job and
cancels older pending ones. If each matrix job carried `group:
openshift-smoke`, 35 queued images would collapse to 2. So the matrix jobs
carry no job-level group; `max-parallel: 1` serialises them within the run.
Two separate workflows still need keeping apart on the one cluster:
`build-certify.yaml`'s `openshift` job keeps `group: openshift-smoke`, and
the re-test run as a whole gets a workflow-level `concurrency: group:
openshift-smoke-retest`. ⚠️ That leaves a publish's OpenShift job able to run
**while** a re-test image job runs. Decide in this step, from the docs
(`docs.github.com` "Control the concurrency of workflows and jobs") and one
experiment with two dummy workflows on a throwaway runner label, between:
(a) a lock on the cluster itself (a Lease in the runner's namespace, taken
and released by `smoke-test.sh`), or (b) accepting that publish jobs wait for
the whole re-test (a workflow-level group shared by both). ⚠️ Not checked:
whether PR/publish builds already lose pending OpenShift jobs to this rule
when several images publish at once; read the last publish runs with more
than two images (e.g. 2026-12-01) for jobs cancelled with "Canceling since a
higher priority waiting request ... exists".

#### Decided while building (2026-12-06)

- **Concurrency: neither (a) nor (b).** GitHub's docs ("Control the
  concurrency of workflows and jobs", read 2026-12-06) add `queue: max` to a
  group: up to 100 jobs wait, first in, first out, none is cancelled by the
  next. Experiment run 47650168127 (GitHub-hosted, throwaway branch, deleted
  after): four matrix jobs in one group, two cancelled with the default
  queue, none with `queue: max`; with `max-parallel: 1` and the default queue,
  none in that run either (one waiter at a time). So every self-hosted job
  (`build-certify.yaml` `openshift`, `retest.yaml` `openshift`,
  `openshift-janitor.yaml`) keeps `group: openshift-smoke` and gains
  `queue: max`: one job at a time on the cluster across all workflows, no job
  lost, a publish's job interleaves with the re-test's instead of waiting for
  all of it. No lock code, no RBAC change. `tests/run.sh` requires `queue:
  max` on every self-hosted job. actionlint 1.7.12 (the latest release) does
  not know the key yet; `.github/actionlint.yaml` ignores that one message.
  ⚠️ Owner: the first scheduled re-test after merge is the first run of
  `queue: max` on the self-hosted runner.
- **Lost jobs in publish runs so far: none,** because only one publish run
  has reached its `openshift` job (47642263172, one image); every other run
  skipped it. A publish of three or more images could have lost one under
  the default queue; `queue: max` fixes that too.
- **The grace after TERM is 120 s, not 30** (`RUN_LIMIT_GRACE`): the smoke
  test's cleanup waits up to 180 s for leftovers to go; 30 s would cut it.
  Whatever the KILL still cuts, the nightly janitor sweeps.
- `retest-openshift.sh` takes an output directory too
  (`<dir> <out-dir> <records-dir>`), so the artifacts keep today's layout.
- `RETEST_REF` (test only) skips the source fetch as well as the lookup and
  the pull, so the unit cases need no network.

## What does not change

The kind re-test job, the test history format, `report-test.sh`, the issue
per image, the waiver rule, `build-certify.yaml` (except possibly the
concurrency decision above), the RBAC of the runner.

## Checks (red first)

- `tests/run.sh` (unit):
  - `run_with_limit 1 sleep 5` returns non-zero within ~2 s and leaves no
    process behind; `run_with_limit 5 true` returns 0. Red: the function
    does not exist.
  - `retest-image.sh` with a fake smoke command that sleeps past
    `RETEST_TIMEOUT=2` writes `result=failed`, and `test.log`. The smoke
    command is hard-coded today (`scripts/retest-image.sh` lines 73–75:
    `smoke-openshift.sh` or `smoke-kind.sh`); add an override, `RETEST_SMOKE`
    (a command, for tests only, documented as such in the script header).
    The script also looks up the newest release in the registry and pulls it
    before the smoke test; no unit case reaches that today (the only one,
    `os_retest` in `tests/run.sh` ~line 234, is a waiver, which exits
    first). Add a second test-only override, `RETEST_REF` (tag reference and
    digest given, lookup and pull skipped), or put the time limit in a step
    the unit case can reach without a registry; choose the smaller. The red
    case writes `test.log`
    contains `did not finish within 2 s`. Red: today it waits forever (bound
    the test itself with `run_with_limit` so the red case fails, not hangs).
  - `retest-openshift.sh` on a fixture image with `test.openshiftWaiver`
    prints `not run on OpenShift` and exits 0; on a fixture with a failing
    fake smoke it exits non-zero and writes a record.
- Static: `actionlint` and `zizmor` (in `make verify`) on the new matrix job;
  the existing `tests/run.sh` rule that a self-hosted job never runs on
  `pull_request` must still hold for the matrix job.
- End to end (manual, by the owner or an agent with dispatch rights):
  `gh workflow run retest.yaml` on the branch, before merge, is not possible
  for the self-hosted job (it skips pull requests); instead merge, then
  dispatch with `image=` empty and confirm: one job per image on the run
  page, each waived image green with its reason, report and record jobs as
  before. A deliberate hang: dispatch with a temporary fixture image whose
  smoke never becomes ready is not possible without an image change; use the
  unit case above as the evidence, and say so.

## Human steps and outward-facing actions

- Merging to `main` (owner). This story touches no image, so the merge
  publishes nothing.
- The first full dispatch on the shared cluster after merge: owner's call on
  timing (the cluster is shared; memory: apply changes only when idle).

## Out of scope

- Several OpenShift versions (P.2e).
- Fixing the images that fail today: cert-manager's three (no waiver,
  leftovers that break later images, SA-9928), dex (an admission-webhook
  timeout on the cluster on 2026-12-06), netbird-relay's hang itself. This
  story makes them visible and stops them blocking others.
- The same per-image split for the kind re-test (already per image).

## Done means

The roadmap's Done line holds: a hanging image fails its own job at its time
limit with its log shown; the other images still run that night; the Actions
page shows one job per image; the test history and issues are unchanged for
images that pass. `make verify` green with the new unit cases; `docs/testing.md`
(how the re-test runs) and `README.md` "How it works" updated; the ⚠️ on the
concurrency rule resolved with the decision recorded (ADR-007 note or
revision if it changes the one-job-at-a-time rule); the Prow/TestGrid ⚠️
resolved or kept as a named risk.
