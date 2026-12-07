# N.2 — one daily test report in Slack, and a daily results page

Story: `docs/roadmap.md` N.2 (👍 Approved by the owner 2026-12-07; Jira
SA-10129). Driver: the daily re-test (`retest.yaml`) keeps one issue per image
that fails, on kind and on OpenShift, but nothing says in one place how the
day went. The team learns of a failure only by watching issues.

## Why (one paragraph)

Every day 37 images are tested again on kind and on the shared OpenShift
cluster. The result is spread over about 75 jobs, their issues and the test
history branch. The team needs one message a day, in the channel it already
reads, saying "all green" or naming what failed and where, and one page to see
whether a failure is new or has been there for a week.

## Governing constraints

- CLAUDE.md "One step, one script": the message is built and sent by
  `scripts/daily-report.sh`; the workflow only calls it.
- CLAUDE.md "Secrets by reference only": the webhook is `SLACK_WEBHOOK_URL`
  (N.1), sent through `scripts/notify-slack.sh`, never printed. The mention is
  a repository **variable** (`SLACK_FAILURE_MENTION`), not a secret.
- CLAUDE.md "Claims match evidence" and "A check that cannot run must fail":
  results that cannot be read are said in the message and make it red; they are
  never counted as passed.
- CLAUDE.md "This repository is public": the page shows no node names, IPs or
  cluster-wide object counts. It shows the failing stage, not the check's text.
- `docs/hardened-actions.md`: the new job uses only `stakater/actions` pinned
  by SHA, harden-runner, least permissions (`contents: read`, `actions: read`).
- A report is not a gate: it never fails the re-test of an image.

## Prior art

- TestGrid (`docs/references.md` §13): a grid of results over time; here images
  down, days across, one cell per platform.
- N.1 `scripts/notify-slack.sh`: the webhook handling (stdin config, exit 3 when
  not configured), reused through a new `--payload <file>` mode.
- Prow's `finished.json` metadata (§13): the platform versions come from the
  records the runs already write (`scripts/test-record.sh`).

## Design

- `scripts/lib.sh`: `STAGE_JQ`, one jq function `stage` that names where a run
  failed from its cases: time limit, CRD guard, cleanup (leftovers), control,
  second run, functional, image checks, otherwise deploy. Shared by the message
  and the page so they agree.
- `scripts/daily-report.sh [--print] <records-dir> <image>...`: reads the
  records of this run (`record-*` artifacts), one per image and platform;
  where an image has none on a platform it says why: waived on OpenShift
  (reason from `image.yaml`), not published (the job succeeded without a
  record), or no result (red). Builds one Slack message: date, image count,
  versions per platform, counts per platform, waivers grouped by reason, and on
  failure one line per image × platform with stage, issue search link and the
  job's log (from `DAILY_JOBS`, the run's jobs from the GitHub API), plus
  `SLACK_FAILURE_MENTION` if set. A missing records directory or unreadable
  record makes it say "results could not be read". `--print` prints the
  payload; otherwise it is sent with `notify-slack.sh --payload`; no webhook is
  a notice and exit 0.
- `.github/workflows/retest.yaml`: job `daily-report`, after `record`,
  `if: always()` on `schedule`/`workflow_dispatch` from `main` only.
- `scripts/site-data.sh`: writes `daily.json`: for the public images, the last
  30 days of daily re-test records, newest day first, a cell per image × day ×
  platform with why when not run. `site/daily.html` + `site/app.js` draw the
  newest day and the grid; the catalogue nav links it; `Makefile site` copies it.
- NOT changing: what is tested, the issues, the records, the publish workflow.

## Checks (red first)

`tests/run.sh`, block "daily-report.sh" (self-contained fixtures):
all green (one short message, no mention, no failure lines); failures (one line
per image × platform with its stage, mention only when the variable is set);
no webhook (notice, exit 0, nothing sent); unreadable results (said, never
green); the webhook is not on curl's command line. Block "site-data daily":
`daily.json` from fixture records: cells, stages, waivers, counts, 30 days, and
no cluster object counts in it. Manual: render `daily.html` locally in headless
Chrome from generated data.

## Human steps and outward-facing actions

- A repository admin adds `SLACK_WEBHOOK_URL` (if not already, N.1) and,
  optionally, the variable `SLACK_FAILURE_MENTION` (for example
  `<!subteam^ID>` for a user group). An agent does neither.
- Posting happens only from the scheduled or manually started re-test on `main`.

## Out of scope

- Per-image messages, threads, or messages from pull requests.
- History of waivers: the grid shows today's waiver reason for past days.

## Done means

The roadmap Done line; `make verify` green; `docs/setup.md` §10 names the
variable; the README status mentions the page.
