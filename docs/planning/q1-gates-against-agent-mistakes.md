# Q.1 — gates that stop an agent's mistakes before they merge

Story: `docs/roadmap.md` Q.1, 👍 approved by the owner on 2026-12-19 ("approve
Q.1; and all those gates! I will protect the main later"). Gate 5 (protecting
`main`) stays with the owner (SA-10385); this plan covers gates 1–4 and 6–8.

## Why (one paragraph)

AI agents write most of the factory: 271 of the 323 pull requests merged
between 2026-11-25 and 2026-12-18. In one day, agent work shipped:
- a check with a blind spot (ko paths, SA-10429);
- a guard too narrow (a tag with a digest, catalog#5543);
- two scripts that stopped silently;
- a decision read from a stale checkout;
- a licence claim from memory (Redis 8, #502).

Each was caught late, by luck or a human. The factory's principle is
"linter-first": encode the rule so a machine enforces it. Today 0 of the 81
scripts trap errors.

## Governing constraints

- CLAUDE.md: a new rule starts as a failing case in `tests/run.sh`; a check
  that cannot run must fail; bash 3.2 and 5; one step, one script; workflows
  use only `stakater/actions` pinned by SHA.
- ADR-002 rule 7: each gate names its reference.
- "Deterministic first, LLM advisory second": gates 1–4, 6 and 7 decide;
  gate 8 only comments.
- `pr-images.sh`: a change to most `scripts/` re-tests every image. Batch the
  script-wide changes (gate 3) into one pull request, so it happens once.

## Prior art

- ShellCheck and the bash manual's `ERR` trap and `set -E` (errtrace) for
  gate 3.
- OpenSSF Scorecard's code-review and branch-protection checks: the
  repository runs Scorecard already.
- The factory's own sweep, run by hand on 2026-12-17 and 2026-12-18 over every
  published image, which found the ko-path gap: gate 1 makes it a job.
- Trivy's licence scan (`--scanners license`), already pinned in `tools.env`,
  for gate 6.
- Claude Code's permission rules (`ask` and `deny` in `.claude/settings.json`)
  and hooks, for gate 7.

## Design

### Gate 3: an error trap in every script (first: smallest, widest)

`scripts/lib.sh` gains one function, used by every script after `set -euo pipefail`:

```bash
set -Eeuo pipefail
trap 'echo "$(basename "$0"): failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR
```

(directly in scripts that don't source `lib.sh`). A new check,
`scripts/check-scripts.sh` (in `make verify`), fails on any `scripts/*.sh` or
`images/*/smoke/*.sh` without `set -E…euo pipefail` and an `ERR` trap.
Red-first: a fixture script without one fails the check, and a fixture script
that fails on a missing file prints the line.

### Gate 4: freshness guard for publish decisions

`scripts/lib.sh` `assert_fresh`: outside CI (`CI` unset), it compares `HEAD`
with `origin/main` (after a fetch) and fails if `HEAD` lacks commits of
`origin/main`, unless `ALLOW_STALE=1`. Called by `changed-images.sh`,
`pr-images.sh` and `publish-plan.sh`, which also print the commit they
decided on. Red-first: a test repository behind its origin fails.

### Gate 2: a regression test for every incident fix

A job on pull requests: if any commit message cites a Jira key and contains
"fix" (or the branch starts with `fix/`), the pull request must change
`tests/` or an image's `functional/` or `contracts/`. Then the CI runs
`tests/run.sh` on the merge base with the head's tests, and requires at least
one case to fail there. A pull request that isn't a fix is untouched, and an
escape label needs a person (`no-regression-test`, with a reason in the PR).
Red-first: a fixture fix with no new test fails the job.

### Gate 1: real-world sweep for changed checks

A job on pull requests that change `scripts/check-*.sh`, `test-image.sh`,
`scan-image.sh` or `check-parity.sh`. It runs the changed check, and the
base's version, over every published image (its newest release) and, where
the check compares, its upstream image. Then it compares:
- a finding the base had and the head lost **fails** the job, unless listed in
  the PR as intended;
- a new failure is **listed** in the job summary for the reviewer.

It runs three at a time with retries (the 2026-12-18 sweep), and fails on an
image it couldn't read. Red-first: the ko-path fix (#492) in reverse, the old
check against `external-dns`, loses the `/ko-app/external-dns` finding.

### Gate 6: licence policy as data

`docs/licences.yaml`:
- each SPDX licence: `allowed`, `ask-first` or `never`;
- each `ask-first` sign-off per image: who, when, and the version checked.

`check-image.sh` rule: `upstream.license` is in the file, and an `ask-first`
licence has a sign-off for this image. In the build, the licence scan of the
image's upstream source must contain `upstream.license`, and nothing `never`.
Red-first: an AGPL image without a sign-off fails; a BUSL file in the source
fails. `docs/licences.md` stays the explanation and points to the data.

### Gate 7: agent permission rules

`.claude/settings.json` (this repository): `ask` for `gh pr merge`,
`git push --delete`, `gh workflow run publish*` / `tools*` / `cluster-hygiene*`,
`gh api -X DELETE`, and `gh issue comment` or `gh pr create` with
`-R`/`--repo` naming another organisation. A test in `tests/run.sh` checks the
rules are present (the settings file is data).

### Gate 8: an independent reviewer (advisory)

A workflow on pull requests that runs an automated code review by a separate
agent, given the diff and the repository's rules but not the author's
conversation, and posts its findings as one comment. It never fails the run.
It needs an API key as a repository secret (a human adds it) and runs only on
pull requests from this repository, never forks. ⚠️ Which reviewer and
provider is the owner's choice; default to a provider interface (`CLAUDE.md`
global: OpenRouter, swappable).

## Order of pull requests

1. **Gate 3** (all scripts, once: re-tests every image).
2. **Gate 4.**
3. **Gate 7** (settings only).
4. **Gate 6.**
5. **Gate 2.**
6. **Gate 1** (the largest; needs the published images and upstream access in
   CI).
7. **Gate 8** (needs a secret, added by a human).

## Checks (red first)

Each gate's case above, in `tests/run.sh` or as the job's own fixture. Each
gate's pull request shows it **failing on the incident that motivated it**.

## Human steps and outward-facing actions

- Merging each pull request.
- Gate 8: choosing the reviewer and provider, and adding its secret.
- Gate 5 (protecting `main`): the owner, later (SA-10385).

## Out of scope

- Gate 5 (owner, later).
- Gates in the catalog and compositions: those repositories are separate. The
  same gates (3, 7, 8) are offered to them afterwards, as their own changes.

## Done means

- Gates 1–4, 6 and 7 block on pull requests; gate 8 comments.
- Each is shown failing on its incident.
- `docs/method.md` ("gates"), `CLAUDE.md` (Testing and Conventions) and
  `docs/testing.md` describe them.
- SA-10385 still open for gate 5.
