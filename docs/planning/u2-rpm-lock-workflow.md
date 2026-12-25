# U.2 — an image's UBI package lockfile is written by a workflow

Story: `docs/roadmap.md` U.2 (👍 Approved by the owner 2026-12-25: "allow
actions: write for U.2, approve it"). Driver: Jira SA-10521, after three
images were committed without their `rpms.lock.yaml` because
`scripts/rpm-lock.sh` could not reach the network from an engineer's
machine (redis-8-4 SA-10541, redis-7-2 SA-10543, nginx SA-10468).

## Why (one paragraph)

`scripts/rpm-lock.sh` is the only way to write `images/<name>/rpms.lock.yaml`
(ADR-003 decision 15: a lock is never written by hand), and it needs the
network inside the container engine at six steps. On a workstation whose
container VM drops outbound connections it fails at a different step each
time, and the image is committed with check-image rules 6 and 27 failing,
waiting for someone with a working machine. Nothing in CI writes the lock for
a new image: `scripts/bump-base.sh` relocks only from the re-scan, for images
already published. A manual workflow on a GitHub-hosted runner, which always
has the network, removes the dependency on the engineer's machine.

## Governing constraints

- **ADR-003 decision 15 / U.1:** the lock is written by `rpm-lock.sh` and
  nothing else; the workflow runs that script, unchanged, and never edits the
  lock itself.
- **ADR-003 (no network in the build):** the workflow is a separate, manual
  step. `build-certify.yaml`, `images.yaml` and `publish.yaml` never call it;
  the lock reaches a build only as a reviewed file in a pull request.
- **ADR-007 (one step, one script):** the workflow only calls scripts. Its
  guards live in `scripts/rpm-lock-guard.sh`, tested in `tests/run.sh`.
- **`docs/hardened-actions.md` (SA-9816):** only `stakater/actions` pinned by
  full SHA with a version comment; harden-runner first with
  `egress-policy: audit`; top-level `permissions: contents: read`; the job's
  write grants each with a comment saying why; actionlint and zizmor clean.
- **CLAUDE.md, Boundaries:** never push to `main`; `auto/*` branches belong
  to the re-scan and the approved list, which rebuild and force-push them;
  never open, approve or merge a pull request; secrets by reference (the job
  uses only `github.token`).
- **Invariant 3 (pins):** `tools.env` pins the generator
  (`RPM_LOCKFILE_VERSION`, `RPM_LOCKFILE_COMMIT`) and `UBI_IMAGE`; the
  workflow uses `main`'s `tools.env`.

## Prior art

- `.github/workflows/maven-lockfile.yaml` (story L.3): a manual workflow that
  records a lockfile on a GitHub runner, `linux/amd64`, and puts the result in
  the run's summary and artifact. Copied: the trigger, the image-name check,
  harden-runner, the summary and artifact.
- `.github/workflows/rescan.yaml` (stories V.2, DX.5): pushes with the job's
  token passed only to the push (`persist-credentials: false`, the token in
  the push URL), then starts `verify` and `images` with
  `gh workflow run <name> --ref <branch>`, because a push made with
  `GITHUB_TOKEN` starts no workflows. Copied as is, minus `--force`.
- `docs/references.md` §27 (UBI packages from a lockfile): the generator.
- ⚠️ Konflux regenerates `rpms.lock.yaml` with a bot on its own
  infrastructure (MintMaker). From memory, not re-read; not copied, and not
  needed for this design: the in-repository precedents cover every part.

## Design

### Decisions (the open questions of the Draft)

| Question | Decision | Why |
|---|---|---|
| Start the branch's checks? | Yes, with `actions: write` (owner, 2026-12-25) | A push by `GITHUB_TOKEN` starts none; the re-scan does the same |
| Whose `rpm-lock.sh` and `tools.env`? | `main`'s. The workflow refuses to run when dispatched from any other ref | Nothing a branch has not had reviewed runs in a job that holds a write token. The branch supplies only data: its `rpms.in.yaml` (mounted read-only into the generator's container) and its Containerfile's base, which `rpm-lock.sh` checks is pinned by digest. A branch that changes the generator's pin merges that first, then relocks |
| Which runner? | GitHub-hosted `ubuntu-24.04` | `linux/amd64`, the network, docker; as `maven-lockfile.yaml`. The self-hosted runners of DX.5 gain nothing for a 5-minute job |
| Who runs it? | The engineer, by hand; `/add-image` says when | A lock changes only with `rpms.in.yaml` or the base |
| The re-scan | Unchanged: it keeps relocking through `bump-base.sh` | It already runs on a runner with the network and owns its branches |
| Open a pull request? | No | The branch already has one, or its author opens it |

### `.github/workflows/rpm-lock.yaml` (new)

```yaml
name: rpm-lock
on:
  workflow_dispatch:
    inputs:
      image:   { description: Image name (directory under images/), required: true, type: string }
      branch:  { description: Branch to commit the lockfile to (not main, not auto/*), required: true, type: string }
permissions:
  contents: read
defaults:
  run:
    shell: bash
jobs:
  lock:
    runs-on: ubuntu-24.04
    timeout-minutes: 30
    permissions:
      contents: write # push the one lockfile to the branch
      actions: write  # start verify and images on it: a push by this token starts none
    steps:
      - harden-runner (egress-policy: audit)
      - checkout, the workflow's own ref (main), persist-credentials: false
      - checkout, ref: inputs.branch, path: branch, persist-credentials: false
      - Refuse:   scripts/rpm-lock-guard.sh inputs "$IMAGE" "$BRANCH" "$GITHUB_REF" branch
      - Write:    scripts/rpm-lock.sh "branch/images/$IMAGE"   (log tee'd to $RUNNER_TEMP/rpm-lock)
      - Check:    scripts/rpm-lock-guard.sh changes "$IMAGE" branch   -> changed=true|false
      - Summary + upload-artifact (rpm-lock: the log and the lock), also on failure
      - Push (if changed; GH_TOKEN here): commit only images/<image>/rpms.lock.yaml,
        message naming the run URL, the lock's "# base:" and "# generator:" lines;
        git push <token URL> HEAD:refs/heads/$BRANCH   (no --force)
      - Start checks (if changed; GH_TOKEN here): gh workflow run verify --ref "$BRANCH";
        gh workflow run images --ref "$BRANCH"
```

Inputs reach `run:` only through `env:` (zizmor's template-injection audit).
`github.token` appears only in the push and the start-checks steps.

`images` dispatched on a branch compares it against where it leaves `main`
(`scripts/ci-base.sh`, DX.5), so it builds only the image the branch changes.

### `scripts/rpm-lock-guard.sh` (new)

`set -Eeuo pipefail` and an ERR trap (`scripts/check-scripts.sh`); bash 3.2.

- `inputs <image> <branch> <ref> <checkout>`: fails, with the reason, when
  - `<ref>` is not `refs/heads/main` (the workflow was dispatched from a
    branch, so its scripts are not the reviewed ones);
  - `<branch>` is `main`, or starts with `auto/`, or is not a plain branch
    name (`^[A-Za-z0-9][A-Za-z0-9._/-]*$`, no `..`, no trailing `/` or `.lock`);
  - `<image>` is not `^[a-z0-9]([a-z0-9-]*[a-z0-9])?$`, or
    `<checkout>/images/<image>/rpms.in.yaml` does not exist.
- `changes <image> <checkout>`: in the checkout, fails when
  `images/<image>/rpms.lock.yaml` is missing or empty, or when
  `git status --porcelain --untracked-files=all` lists any other path;
  prints `changed=true` when the lock is new or modified, `changed=false`
  when nothing changed.

It pushes nothing and needs no token. It is listed in `STATIC_SCRIPTS` in
`scripts/pr-images.sh` (nothing the image jobs run calls it), so its pull
request builds no image.

### Other files

- `tests/run.sh`: the cases below.
- `.claude/skills/add-image/SKILL.md`: where it says `rpm-lock.sh`, run the
  workflow on the branch instead of locally:
  `gh workflow run rpm-lock.yaml -f image=<name> -f branch=<branch>`.
- `CLAUDE.md` Layout and `README.md` script list: `rpm-lock-guard.sh`, and
  that `rpm-lock.yaml` runs `rpm-lock.sh`.
- `docs/setup.md`: nothing. The job asks for its grants itself; no secret, no
  repository setting.

Not changing: `scripts/rpm-lock.sh`, `scripts/bump-base.sh`, `rescan.yaml`,
check-image rules 6 and 27, any build workflow.

## Checks (red first)

Unit, in `tests/run.sh`, written before the script, failing because it does
not exist:

- `inputs`: `main` refused; `auto/fix-x` refused; a bad image name
  (`Bad_Name`, `../x`) refused; a bad branch name refused; dispatched from a
  ref other than `refs/heads/main` refused; an image with no `rpms.in.yaml`
  refused; a good image and branch pass.
- `changes` (on a throwaway git repository): only the lock changed passes
  with `changed=true`; a new, untracked lock passes with `changed=true`;
  nothing changed passes with `changed=false`; another file changed fails and
  names it; an untracked other file fails; a missing lock fails.
- Static, on the real workflow: dispatched by hand only; job permissions
  exactly `contents: write` and `actions: write`; no `--force`; it calls both
  guards and `rpm-lock.sh`; the step that runs `rpm-lock.sh` has no token;
  it starts `verify` and `images`.
- Existing: actionlint, zizmor, the SHA-pin, `stakater/actions`-only and
  harden-runner-first rules, which run over every workflow.

Manual, after merge, by a person: one real run (below).

## Human steps and outward-facing actions

- Merging both pull requests: a person.
- The first real run, by a person, after the workflow is on `main`:
  `gh workflow run rpm-lock.yaml -f image=<name> -f branch=<branch>` on a
  branch of an open image pull request (on 2026-12-25 every open one had its
  lock already, so the first run may show "unchanged"; one that relocks after
  a base bump is the full proof). Then check the run's summary, the commit on
  the branch, and that `verify` and `images` started on it.

## Out of scope

- Running on a branch's own generator pin (decided: `main`'s).
- Writing a Maven or any other lockfile (L.3 has its own workflow).
- Opening the pull request, or running on a fork's branch (the workflow sees
  only this repository's branches).
- Changing the re-scan's relock path.

## Done means

The roadmap Done line: the guards are checked by cases in `tests/run.sh` that
fail without them; actionlint and zizmor pass; one real run writes an image's
lockfile to its branch and that branch then passes rules 6 and 27; the
`/add-image` skill says to run it. Plus: `make verify` (or, under load, the
new cases and CI's `verify`) green; CLAUDE.md Layout and the README script
list updated; this doc linked from the story.
