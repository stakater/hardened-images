# B.1 — a behaviour change to an upstream script, by the owner's recorded decision

Story: `docs/roadmap.md` B.1 (👍 Approved by the owner 2026-12-25: "go with
option 1 for openbao-snapshot-agent"). Driver: Jira SA-10810, found while
working SA-10333 (openbao-snapshot-agent).

## Why (one paragraph)

openbao-snapshot-agent's upstream image compiles nothing: it is Alpine, bao
copied from upstream's OpenBao image, `kubernetes/bao-snapshot.sh`, and s3cmd
from `apk`. The script uploads snapshots with `s3cmd put` and prunes with
`s3cmd ls`/`del`. s3cmd's last release is v2.4.0 (2023-12-12), it is Python,
and the factory has no Python build yet. The owner decided (SA-10333,
2026-12-25) to ship the script changed to use rclone, which the factory
builds. ADR-002 rule 2 forbids behaviour changes, and `scripts/fetch-source.sh`
refuses any patch outside dependency manifests and lockfiles. SCO runs the
agent in production (SA-10329), so without a rule change it stays on
upstream's unpinned, unscanned image.

## Governing constraints

- CLAUDE.md invariant 1 and ADR-002 rule 2: build what upstream released;
  this story adds exactly one deviation kind, for non-compiled files, and
  keeps every other patch on the dependency-files rule.
- ADR-003 decision 6: patches are applied after the pinned clone and before
  the prefetch; the refusal of any other file stays, except for the files a
  `kind: script` deviation names.
- ADR-001: both ADRs are revised (archived as `ADR-002…v25.md`,
  `ADR-003…v17.md`), accepted by the owner's review of the pull request.
- Invariant 5's spirit: only the owner decides; an agent never writes a
  script deviation the owner has not decided.
- Invariant 6 (no invention): DEP-3 is the reference for the record; the
  limit by file type has none, and is listed under Gaps.
- Upstream AI policy: OpenBao forbids AI-written contributions, so the offer
  upstream is a person's, and the deviation records the policy.

## Prior art

`docs/references.md` §36: Debian DEP-3 (read 2026-12-25) for the patch
header, the same one `tools/hermeto/patches/` uses (§16). Fedora's "Patch
Upstream Status" ⚠️ not re-read (the page refused an automated fetch). No
reference limits downstream patches by file type: named as a gap.

## Design

`image.yaml`:

```yaml
deviations:
  - patch: patches/0003-upload-with-rclone.patch
    kind: script
    reason: <why the owner decided it>
    files: [kubernetes/bao-snapshot.sh]   # exactly what the patch touches
    owner: <the person who decided>
    decided: 2026-12-25
    offer:
      by: <who offers it upstream: a person>
      where: <the upstream repository or issue tracker>
      aiPolicy: forbidden                 # allowed | forbidden
```

The patch starts with a DEP-3 header, then the `git diff`:

```
Description: <one line>
Author: <name and address>
Forwarded: no
Bug-Stakater: SA-NNNNN
```

- `scripts/lib.sh`: `script_file_problem <path>` prints why a file may not be
  changed by a script deviation (not relative; vendored directory; a compiled
  or bundled source by extension; a build file by extension or name; a
  dependency manifest), or nothing. One function, used by both scripts below.
- `scripts/fetch-source.sh`: for a patch whose deviation is `kind: script`,
  `script_check` requires the touched files (from `git apply --numstat`) to
  equal `files` exactly, each to pass `script_file_problem` and to exist in
  the source, and `git apply --summary` to show no create, delete, rename,
  copy or mode change. Other patches: unchanged (`allowed`, `pom_check`).
- `scripts/check-image.sh`: rule 12 lets a `kind: script` deviation leave
  `fixes` out (it still needs `reason`). Rule 40: `owner`; `decided` a date not
  in the future; `files` non-empty, each passing `script_file_problem`;
  `offer.by`, `offer.where`, `offer.aiPolicy` in {allowed, forbidden}; the
  DEP-3 header; `Forwarded` present and not `not-needed`; the `diff --git`
  paths equal `files`; no new, deleted, renamed or re-moded file. `files` on
  any other kind fails.
- Docs: ADR-002 rev 26 (rule 2, consequences), ADR-003 rev 18 (decision 6,
  consequences), `docs/references.md` §36 and Gaps, `CLAUDE.md` invariant 1
  and layout, `/add-image`.

Not changing: the two vulnerability deviations, lockfile and alignment
deviations, `pom_check`, any image.

## Checks (red first)

Unit, `tests/run.sh` (both seen failing before the change, 17 of 20, on
2026-12-25):

- fetch-source, against a local upstream with `kubernetes/run.sh`,
  `kubernetes/other.sh`, `main.go`: a script patch without a `kind: script`
  deviation fails; with one naming it, applies and changes the file; `main.go`
  under `kind: script` fails ("compiled"); a touched file not named fails; a
  named file not touched fails; an added file fails; a dependency manifest
  fails.
- check-image rule 41 on the good fixture: a complete script deviation passes;
  without `owner`, without `decided`, decided in the future, naming `.go` or a
  `Makefile`, the patch touching another file, without `offer`, an unknown
  `aiPolicy`, no DEP-3 header, `Forwarded: not-needed`, and no `reason` (rule
  12) each fail.

## Human steps and outward-facing actions

- The owner reviews and merges the pull request; that review accepts the two
  ADR revisions.
- Offering any script change upstream is a person's (and for OpenBao, written
  by a person).

## Out of scope

- openbao-snapshot-agent itself: SA-10333, a pull request of its own under
  this rule.
- A Python build for s3cmd (story Y.1 covers Python applications).
- Patching compiled code or build files: still refused.

## Done means

The roadmap's Done line; `make verify` green; the CI checks of the pull
request green. `scripts/pr-images.sh` selects every image, because
`fetch-source.sh` and `lib.sh` are pipeline scripts every image job runs;
nothing in any image changes, so each build must come out as before.
