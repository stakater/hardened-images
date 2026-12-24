# DX.6 — an image's pull request changes only that image's files

Story: `docs/roadmap.md` DX.6 (👍 Approved by the owner 2026-12-24). Driver:
Jira SA-10697, after the admission pull requests of 2026-12-23 and 2026-12-24
conflicted with each other.

## Why (one paragraph)

Every admission edits the same few hand-kept lists, at the same place in
each. So every merge makes the other open admissions conflict, or leaves them
on a stale base. Each then needs main merged in and its checks run again,
which takes 100–190 minutes on the shared runners. On 2026-12-23 that hit
eight pull requests; on 2026-12-24 it hit five, two of them with conflicts.
These conflicts are why admissions move slowly, and they make parallel work
unsafe. Measured on 16 admission pull requests merged or open on 2026-12-24
(#603, #610, #611, #612, #751, #772, #774–#777, #779–#783, #795), the files
they changed outside `images/<name>/` were:

| File | Pull requests | What they add |
|---|---|---|
| `README.md` | 16 of 16 | a row in the image table |
| `tools.env` | 12 of 16 | a test-fixture pin only that image's tests use (`SEAWEEDFS_IMAGE`, `VELERO_IMAGE`, `CSI_HOSTPATH_IMAGE`, `RABBITMQ_IMAGE`, …) |
| `docs/licences.md` | 4 of 16 | a row on what the image compiles in |
| `docs/licences-tldr.md`, `docs/licences.yaml` | 3 of 16 | the owner's sign-off for an ask-first licence, written twice |

## Governing constraints

- CLAUDE.md, "Docs move with the change": the README must not go stale. After
  this story it cannot, because it no longer lists the images.
- CLAUDE.md, "Licence claims are checked, not recalled", and
  `docs/licences.md` being policy, not a register: the per-image licence
  facts move next to the image they describe, with their source and date.
- Q.1 gate 6 and check-image rule 37: the owner's sign-off stays data that a
  check reads. Its new place must be just as readable, and a sign-off must
  still be a change a reviewer sees (it is the owner's word).
- ADR-004, invariant 3: every tool and fixture is pinned by digest, and
  Renovate keeps every pin current. A pin that moves must stay visible to
  Renovate, and `tools.env` stays the only place a **shared** tool is pinned.
- ADR-002 rev 24: the catalogue site lists private images without a pull
  address. Moving the list to the site makes nothing more public than it is.
- DX.3, `scripts/pr-images.sh`: a pull request tests only what it can affect.
  A pin in an image's own file must select only that image.
- Bash 3.2 and 5; a check that cannot run fails.

## Prior art

⚠️ Not checked yet. Before step 1, read and record in `docs/references.md`:
- Homebrew/homebrew-core: one file per formula and no hand-kept central list;
  the index at formulae.brew.sh is generated from the formulae.
- chainguard-images: one directory per image, and the catalogue generated
  from them.

If neither holds as described, say so in the pull request and treat this as
a pattern of our own (ADR-002 rule 7). The risk is small: this changes where
data lives in our repository, not what the factory ships or claims.

## Design

Five steps, one pull request each, in this order. Each step leaves `make
verify` green and the catalogue site unchanged, except where a step says
otherwise. The order is by cost: step 1 is docs only, runs no image job, and
removes the collision every admission hits. Step 3 changes the scripts every
image's tests use, so it runs every image once; it comes after steps 1 and 2
so the runners are not taken while those land.

**Step 1: the README stops listing each image.**
- In `README.md`, "Status", the paragraph before `Images:` and the whole
  image table (from `| Image | Upstream |` to the blank line before "For how
  an image reaches a customer") are replaced by: the catalogue site's link;
  one sentence saying every image directory is `images/<name>/` and its
  `image.yaml` is the record; and how to list them (`ls images`). No count
  or name of an image is left that would go stale.
- Before deleting a row, compare its text with the image's `image.yaml`
  `description`. Where the row says something the description does not (what
  is tested, a deviation, who deploys it), and `image.yaml` has no field for
  it, add it to `description`. Do this for all ~80 rows, by hand, and show
  the moved text in the pull request.
- Other README sections that name single images as examples stay: examples
  do not go stale the way a list does.

**Step 2: per-image licence facts and sign-offs live in one file per image.**
- New directory `docs/licences/images/`, one `<name>.yaml` per image that has
  something to record:
  ```yaml
  # docs/licences/images/rabbitmq-cluster-operator.yaml
  signoff:                    # only for an ask-first licence (rule 37)
    license: MPL-2.0
    by: Rasheed Amir (owner)
    date: 2026-12-21
    version: v2.23.3
    ticket: SA-10601
  compiledIn: |               # optional: the row docs/licences.md had
    ...
  ```
- `scripts/check-image.sh` rules 37 and 38 and `scripts/check-source-licence.sh`
  read `signoff` from `docs/licences/images/<name>.yaml`, not from
  `docs/licences.yaml` `signoffs`. `docs/licences.yaml` keeps only the policy
  (the allowed, ask-first and never groups).
- Move every existing `signoffs.<name>` entry and every per-image row of
  `docs/licences.md` and `docs/licences-tldr.md` ("Who said yes to what")
  into these files, unchanged. The two pages keep their policy text and link
  to the directory and to the catalogue site.
- A sign-off is still its own file, so the reviewer sees it as a separate
  change, and rule 37 still fails without it.

**Step 3: test-fixture pins live with the image that uses them.**
- New optional file `images/<name>/test-pins.env`, in the same format as
  `tools.env` (comment, `# renovate:` line, `NAME=ref@sha256:…`).
- `scripts/lib.sh`: new function `load_image_pins <image dir>`, which exports
  each pin the way `tools.env` is loaded (a variable already set wins). The
  scripts that run one image's tests call it after sourcing `lib.sh`. Find
  them with `grep -l 'lib.sh' scripts/*.sh` and keep those that take an image
  name or directory: at least `smoke-test.sh`, `smoke-kind.sh`,
  `smoke-openshift.sh`, `retest-image.sh`, `retest-openshift.sh`,
  `chart-test.sh`, `xpkg-smoke.sh`, and `stack-test.sh` (for each image of
  the stack).
- Move each pin in `tools.env` that exactly one image's or stack's tests name
  (`grep -rl NAME images stacks`) into that image's `test-pins.env`. A pin two
  or more images name stays in `tools.env`.
- `renovate.json`: the `tools.env` regex manager's `fileMatch` also matches
  `^images/[^/]+/test-pins\.env$`.
- `scripts/pr-images.sh` needs no change: the file is under `images/<name>/`,
  so it selects that image. A unit case pins this.
- The once-per-name check from #791 is extended: no name is set in both
  `tools.env` and an image's `test-pins.env`, and none is set twice in one
  file. Two images may pin the same name in their own files only at the same
  digest; otherwise the check asks for the pin to move to `tools.env`.

**Step 4: nothing an admission writes is shared.** `scripts/new-image.sh`,
`scripts/templates/` and the `/add-image` and `/pick-up-ticket` skills are
changed so that an admission writes only `images/<name>/` and, for an
ask-first licence, `docs/licences/images/<name>.yaml`. Remove every
instruction to edit the README, `docs/licences*.md` or `tools.env` for a new
image (in `/add-image`, the line about pinning a test dependency in
`tools.env`).

**Step 5: a check that keeps it so.** Check 4 below.

**Not changing:** `approved/images.yaml` and its rolling `auto/approved` pull
request (ADR-011); `docs/roadmap.md`; `CLAUDE.md` (except its Layout and
"Where the current state lives" tables, which must name the new files); the
catalogue site's pages; the pipeline itself.

## Checks (red first)

All in `tests/run.sh` (unit level), each written to fail before its step:

1. For step 1: `README.md` has no image table (no line starting
   ``| `<name>` `` for a directory under `images/`).
2. For step 2: a fixture image with an ask-first licence and no
   `docs/licences/images/<name>.yaml` fails rule 37; with the file it passes;
   a `signoffs` entry left in `docs/licences.yaml` fails and says where it
   moved, so no sign-off is lost by being read from the old place.
3. For step 3: a fixture image with `test-pins.env` pinning `FOO_IMAGE`:
   `load_image_pins` exports it, and an environment variable already set
   wins. A name in both `tools.env` and a `test-pins.env` fails the
   once-per-name check, and so does one name pinned at two digests in two
   images' files. `pr-images.sh` with only `images/a/test-pins.env` changed
   selects `a` and nothing else. `renovate-config-validator` passes, and a
   case checks that `fileMatch` covers `images/x/test-pins.env`.
4. For step 5, the main one: two branches made from the same commit, each
   adding a different fixture image with `scripts/new-image.sh` plus a
   test-fixture pin and, for one, an ask-first sign-off, merge into each
   other in both orders with no conflict (`git merge` exit status 0). And
   `new-image.sh` changes no file outside `images/<name>/` and
   `docs/licences/images/`.

Manual: after step 1, the catalogue site (`make site`) shows every image the
README table used to list. The person reviewing step 1 compares the two
lists once.

## Human steps and outward-facing actions

- The owner approved this story on 2026-12-24 and answered the open question:
  the README stops listing each image and points to the catalogue site.
- Merging each step's pull request is the owner's. No step publishes an
  image (no `images/*/Containerfile` or source pin changes). Step 3 changes
  the scripts every image's tests use, so `pr-images.sh` selects every image
  for that pull request: expect one full run.

## Out of scope

- Showing the owner's sign-off on the catalogue site: a follow-up for S.1 if
  the owner wants it.
- A generated image list committed to the repository: rejected, because a
  committed generated file conflicts in the same way.
- Conflicts on shared files a pull request really changes (two pull requests
  changing `scripts/smoke-test.sh`): those are real conflicts, and this story
  does not try to remove them.
- The stale base pin of an open pull request (SA-10632): a different cause of
  re-runs, kept on its own ticket.

## Done means

- The roadmap's Done line: two admissions made from the same `main` merge in
  either order without a conflict, and `new-image.sh` changes nothing outside
  `images/<name>/` and `docs/licences/images/` (check 4 green).
- Checks 1–4 green, `make verify` green with its output reported, and
  `renovate-config-validator` passing.
- The README, `docs/licences.md`, `docs/licences-tldr.md`, `docs/licences.yaml`,
  the `/add-image` and `/pick-up-ticket` skills, `scripts/templates/` and
  CLAUDE.md's Layout and "Where the current state lives" tables updated.
- Prior art checked and recorded in `docs/references.md`, or the ⚠️ under Prior
  art kept, saying what is unchecked.
- SA-10697 closed with the pull requests listed.
