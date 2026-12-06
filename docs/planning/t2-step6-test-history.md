# T.2 step 6 — Test results kept over time, and shown on the site

Story: `docs/roadmap.md` T.2 (👍 Approved), step 6 "Reports on the site",
extended by the owner on 2026-12-03: "save the test results and be able to see
them on the website: when the tests last ran, on which platform (kind and its
Kubernetes version, OpenShift and its version), so the history is kept and we
can track it over time." Owner's decisions the same day: the history lives on
an orphan branch of this repository; a change to an image's tests only does
not republish the image.

## Why (one paragraph)

Today a test run leaves two traces: the workflow log, which GitHub deletes
after 90 days, and, for a published release only, the signed test-result
attestation, which says what passed at publish time and nothing about the
platform. The daily re-test keeps an issue open while an image fails and
closes it when it passes, so nobody can see that an image has passed every
day for a month, or that it started failing when kind moved to Kubernetes
1.37. A customer, the product teams and we ourselves need to answer "when was
this release last proven to work, and on what?" from the site, by image,
without reading CI logs.

## Governing constraints

- ADR-010 (rev 2): what a test is and what "passed" may claim. A record is
  evidence: it lists a case only if the test's own log has its `ok` or `FAIL`
  line, and never says "OpenShift" for a kind run.
- ADR-002 rev 12 / S.1: the site shows only what was read at generation
  time; anything unreadable is "unknown", never the favourable answer.
- ADR-007, CLAUDE.md "one step, one script": every step is a script that runs
  the same locally and in CI; workflows only call them.
- Hardened Actions (SA-9816, in parallel): new workflow jobs pin actions by
  SHA, start from `permissions: {}` / `contents: read`, and the one job that
  writes gets only `contents: write`, runs no image or test code, and pushes
  only to the history branch.
- Scripts run on bash 3.2 and 5; tools pinned in `tools.env`.

## Prior art

`docs/references.md` §13:
- **Kubernetes Prow and TestGrid**: every run stores `started.json` and
  `finished.json` (timestamp, `passed`, `result`, and a free-form `metadata`
  map) beside its results. TestGrid shows history as a grid of runs by test
  cases, and turns metadata keys into column headers (its example:
  `node_os_image`). Copied: one record per run with these two files and a
  metadata map holding the platform, and the grid view.
- **Hummingbird**: its runner writes JSON results per run. Copied: plain JSON,
  one case per line of the test's own output.
- **Docker Hardened Images**: a signed test attestation per release, shown in
  the catalogue. We already copy this (`scripts/test-result.sh`). Not changed.

What we add: the platform of every run, the daily re-tests of the
**published** digest in the same history as the publish run, and a
release-by-release view of it on the public catalogue.

## Design

**One record per run**, written by `scripts/test-record.sh <image-dir>
<evidence-dir> <out-dir>`, for a publish run and for every re-test, into
`<out-dir>/<image>/<UTC time>-<run id>/`:

```
started.json   {"timestamp": 1764770000, "image": "dex", "trigger": "publish|retest",
                "ref": "ghcr.io/stakater/ubi/dex@sha256:…", "tag": "v2.46.1-7",
                "commit": "<repo commit>", "url": "<run url>"}
finished.json  {"timestamp": 1764770420, "passed": true, "result": "SUCCESS|FAILURE",
                "metadata": {"platform": "kind", "kind-version": "v0.32.0",
                             "node-image": "kindest/node:v1.36.4@sha256:…",
                             "kubernetes-version": "v1.36.4", "arch": "amd64",
                             "runner": "ubuntu-24.04"}}
cases.json     [{"name": "functional: …", "result": "passed|failed"}, …]
```

On OpenShift (step 7), `metadata` holds `"platform": "openshift"` and
`"openshift-version"` (from `clusterversion`) next to `kubernetes-version`.

- **Platform:** `scripts/platform-info.sh` prints the JSON above for the
  cluster kubectl points at: the server's `gitVersion`, the node's
  architecture, OpenShift's version if the `config.openshift.io`
  ClusterVersion exists, and kind's version and node image when kind made
  it. `scripts/smoke-kind.sh` calls it right after creating the cluster and
  writes `platform.json` to `SMOKE_PLATFORM_OUT` (the Makefile sets it to the
  evidence directory, `retest-image.sh` to its output directory).
- **Cases:** from the logs the tests already write (`smoke.txt` or the
  re-test's `test.log`, and `test-image.txt`): every `ok   - ` and `FAIL - `
  line, as `test-result.sh` reads them. Nothing is invented. A run whose logs
  hold no case is recorded as FAILURE with no cases.
- **Storage:** the orphan branch `test-history`. `scripts/history-push.sh
  <records-dir>` adds the records under `runs/` and pushes, retrying on a
  race. Records are append-only, never edited.
- **Workflows:**
  - `publish.yaml` (after `build-certify` for each image) and `retest.yaml`
    (after each image's re-test) upload the record as an artifact.
  - A final `record` job (permissions `contents: write` only, SHA-pinned
    checkout, no image or test code run) downloads the records and runs
    `history-push.sh`.
  - Pull-request runs are not recorded: they test a build that may never ship.
- **Site:** `scripts/site-data.sh` fetches `test-history` (or reads
  `SITE_HISTORY_DIR`) and adds, per image:
  - in `catalog.json`: the last run (when, trigger, result, platform and
    Kubernetes version) and the count of runs and failures in 30 days;
  - in `details/<name>.json`: every run of the last 90 days, newest first,
    with its cases.

  `site/image.html` shows a "Test history" section: a table of runs (when,
  release, trigger, platform with versions, result, cases passed of total,
  link to the run), and a TestGrid-style grid of cases by the last 30 runs.
  Unknown fields show "unknown".
  *Added 2026-12-06 (S.1, SA-9850):* runs are numbered (#1 newest) in both
  the table and the grid; each grid column shows the run's day, time (UTC),
  platform (OpenShift, kind or unknown, as text) and why it ran; each check
  is numbered. `site-data.sh` builds the grid (`historyGrid` in
  `details/<name>.json`), and every cell without a result says why, from the
  record alone, first that applies: never recorded on that platform; never
  recorded in that kind of run (publish or daily re-test); first recorded
  after that run; not reached (the run failed, at check N); otherwise not
  recorded.
- **The signed test result** (`test-result.sh`) also gets the platform, as
  `x-stakater-platform` beside the standard fields, and its `configuration`
  now hashes every file under `functional/` (it missed `test.bats`).
- **Test-only changes** (owner's decision): `scripts/changed-images.sh`
  leaves out an image whose only changes are under `functional/` or
  `smoke/`, so a merge does not republish it. The pull request still builds
  and tests it in full, and the next daily re-test runs the new test against
  the published release, which then shows in the history.

**Not changing:** the mutation check, what the pipeline gates on, the issue
the re-test keeps per failing image, and JUnit. ⚠️ Per-case JUnit files are
kept in the evidence artifact, not in the history: the `ok`/`FAIL` lines
cover every test, bats or not.

## Checks (red first)

Unit (`tests/run.sh`):
- changed-images: a tests-only change lists nothing; tests plus another file
  lists the image.
- platform-info: with a stub kubectl, a kind cluster gives
  `platform: kind` and the versions; a ClusterVersion gives `platform:
  openshift` and its version; an unreachable cluster fails, never prints
  "kind".
- test-record: a passing log gives SUCCESS with every `ok` line as a passed
  case; a log with a `FAIL` line gives FAILURE with that case failed; a
  missing log gives FAILURE with no cases; a missing platform gives
  `"platform": "unknown"`.
- test-result: `configuration` lists `functional/test.bats`.
- site-data (offline): a history fixture shows its last run, the 30-day
  counts, and the runs in details, newest first. No history means
  "unknown", not "passing".
- history-push: against a local bare repository, two runs append two
  records. A second push after someone else's push retries and keeps both.

End to end: the first publish and re-test after merge write records, and the
site shows them. That check is manual, by the owner.

## Human steps and outward-facing actions

- Merging to `main`: the owner.
- The `test-history` branch is created by the first `record` job. It should
  not get branch protection that blocks the workflow's push. ⚠️ Check the
  repository's rulesets after the first run.

## Out of scope

- OpenShift runs: step 7, once a cluster exists (P.2b level 2, PR #70). The
  record format already carries them.
- Go e2e tier results (`make e2e`): a later step. They have their own JUnit.
- Alerting on trends (for example "failing since"): the re-test issue covers
  a failing image today.

## Done means

- The checks above are green, `make verify` passes, and shellcheck and
  actionlint are clean.
- A publish and a re-test after merge appear on the site with platform and
  versions.
- `docs/testing.md` ("Evidence" and the gaps list), README "Status", the
  roadmap T.2 step 6, ADR-010 (rev 3: a layer for history), and
  `docs/references.md` §13 are updated.
