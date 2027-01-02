# Contributing with Claude Code

How a Stakater engineer adds images to the factory with Claude Code: Claude
takes a ticket from Jira and works it to a pull request, under this
repository's rules. You review what it did. A factory-team member merges.

## What keeps it on the rails

| Guard | Where | Enforced or instructed |
|---|---|---|
| The rules: invariants, boundaries, how to test | `CLAUDE.md` (Claude Code loads it on start) | Instructed |
| The workflow from ticket to pull request | `/pick-up-ticket`, `.claude/skills/pick-up-ticket/SKILL.md` | Instructed |
| How to add an image, how to fix a vulnerability | `/add-image`, `/fix-cve` | Instructed |
| `make verify` after every edit to a checked file | the verify hook, `.claude/settings.json` | Enforced, locally |
| Claude asks you before it merges, deletes, starts a publish, or posts in another repository | `permissions.ask` in `.claude/settings.json` (story Q.1, gate 7) | Enforced, if you keep the default permission mode |
| Static checks, unit tests, image build, CVE gate, smoke and functional tests | the pull request's CI run | Enforced |
| Which tickets Claude may take | the Jira label `agent-ready`, added by a person | Instructed |

Two things depend on you:

- **Never answer "yes" when Claude asks to merge.** Merging publishes the
  image. A factory-team member merges after review.
- **Never run Claude Code with `--dangerously-skip-permissions`**, or a mode
  that approves everything. That turns off the ask rules above.

## Set up, once

1. **Access**: write access to this repository, and a Jira account in
   project SA.
2. **Tools**: `git`, [`gh`](https://cli.github.com/) (`gh auth login`), Docker
   or Podman (running), and [`jira`](https://github.com/ankitpokhrel/jira-cli)
   (`jira init`, Jira Cloud, project SA).
3. **Jira token**: create an API token for your Atlassian account and export
   it as `JIRA_API_TOKEN` in your shell profile. Never put it in a file in
   this repository, a commit, or a chat with Claude.
4. **Check**: `jira me`, `gh auth status`, `docker info` (or `podman info`)
   all answer.
5. Clone this repository and run `make verify` once. It pulls the pinned tool
   images; the first run is slow.

## Work a ticket

```
cd hardened-images
git switch main && git pull
claude
```

Then, in Claude Code:

```
/pick-up-ticket            # the oldest ready ticket nobody has
/pick-up-ticket SA-10460   # or a given one
```

Claude checks the ticket is ready, assigns it to you, moves it to In Progress,
works on a feature branch, runs `make verify`, opens a pull request, links it
on the ticket, and reads the CI run. It stops at a green pull request.

One ticket at a time. Start a new Claude Code session for the next one.

## Which tickets are ready

Image tickets live under epic SA-9843 with the label `add-image`. A ticket is
ready when a person has added `agent-ready`, after the owner has answered its
open questions: which product deploys the image, and any licence sign-off.
A ticket labelled `needs-owner-decision` is not ready. Claude stops on it,
and so should you.

## When Claude stops

Stopping is the process working, not failing. It stops when:

- admission fails (a Red Hat image we can ship, a licence that needs a
  sign-off, an unmaintained upstream, no product that deploys it, a language
  the factory cannot build yet). It says why on the ticket and puts it back.
- a check fails three times at the same stage. Read its summary, and ask the
  factory team.
- the work needs a change to the pipeline, a rule or an ADR. That needs a
  story first (`docs/method.md`).

## Review before you hand over

- The admission evidence in the pull request has sources and dates.
- `image.yaml` has no `staging.visibility: public` (only by the owner's
  recorded decision, `staging.public`, ADR-002 rev 29) and no
  `redhat:` block (no image goes to Red Hat, ADR-002 rev 27).
- The functional test checks what the image does, with a control case, not
  only that it starts.
- CI is green. Nothing was skipped, waived or weakened without a reason the
  owner agreed to.

Then ask a factory-team member to review and merge.
