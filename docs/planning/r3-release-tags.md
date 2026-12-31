# R.3 — the release tag convention, recorded, and settings for every common updater

Story: `docs/roadmap.md` R.3, 👍 approved by the owner on 2026-12-31 ("we
need to document this ADR as well with reasoning; with limitations; and how we
overcome them and why we choose to go this way; which references we looked at
to follow; and why we had no other option; and then provide battle tested
settings for renovate, dependabot, flux, argocd image updater, etc.").
Driver: the owner asked why the factory tags `-1`, `-2`, and whether that hurts
Renovate or anything else. Jira: none yet (Jira was unreachable on
2026-12-31; the ticket is to file, see "Human steps").

## Why (one paragraph)

Every published release is tagged `<upstream-version>-<release>` (ADR-002 rule
3), because the factory rebuilds one upstream version for its own reasons (a
base digest, a CVE fix, a patch) and a tag never moves. Rule 3 states the form
in one sentence: no alternative is weighed, and nothing says what it costs a
consumer. It costs one. Renovate's default docker versioning reads the
`-<release>` as a variant, like `-alpine`, and only offers a tag with the same
suffix: on 2026-12-31 it offered `valkey` `9.2.1-2` the update `9.2.2-2` (not
`9.2.2-4`) and `prometheus` `v3.16.0-8` nothing, with sixteen releases
published. Semver tools read `1.2.3-1` as a pre-release of `1.2.3`. Our own
`renovate.json` has the Renovate fault for the factory images in `tools.env`.
Product teams and customers will hit the same faults, each in their own tool.

## Governing constraints

- ADR-002 rule 3: a release tag is never overwritten or deleted; push by
  digest, sign, attest, tag last; consumers pin the digest. This story changes
  none of it, and does not rename a tag.
- ADR-013: images live at `ghcr.io/stakater/hardened/images/<name>` after
  DS.6's cutover; `ghcr.io/stakater/ubi/` is frozen; release numbers continue
  across the two. Every consumer setting covers both prefixes.
- ADR-001: the decision is a new ADR (ADR-014), accepted by pull request
  review; ADR-002 is not revised (ADR-014 references rule 3).
- ADR-002 rule 7 / CLAUDE.md invariant 6: no invention. Every alternative and
  every setting cites its source, read at the source, dated.
- CLAUDE.md "Claims match evidence": a setting is "proven" only with the
  command, its date and the tag it selected; anything not run is ⚠️.
- CLAUDE.md "This repository is public": no private repository, customer or
  prospect is named in the guide or the preset.
- CLAUDE.md: a tool used in a check is pinned by digest in `tools.env`.

## Prior art

To be added to `docs/references.md` as a new section (ADR-014 step): RPM's
Version-Release; Debian's `debian_revision`; Alpine's `pkgrel` (`-rN`);
Wolfi's `epoch` and Chainguard's epoch tags (`-rN`); Bitnami's immutable
`-rN` tags; Red Hat's `version` and `release` labels and its
`<version>-<release>` tags on its own registry. The OCI distribution spec's
tag grammar and Semantic Versioning 2.0.0 for what a tag can and cannot be.
For the consumers: Renovate's docker and regex versioning, Flux's ImagePolicy,
Argo CD Image Updater's strategies, Dependabot's docker tag logic.

## Design

Four pull requests, in order, each with `make verify` green:

1. **This plan and the story** (`docs/roadmap.md` R.3,
   `docs/planning/r3-release-tags.md`).
2. **ADR-014**, `docs/adr/ADR-014-release-tags.md`, in ADR-001's format:
   context; the decision (unchanged from rule 3, stated in full); the
   alternatives, each with the check that rules it out: re-tagging (rule 3,
   and a digest pin would no longer match the tag); semver build metadata
   `+N` (not a legal OCI tag); `-rN` (legal, Alpine's and Bitnami's; no
   consumer orders it better, and changing now renames 138 images' tags);
   a date or commit stamp (orders builds but hides the count, and collides
   with R.2's snapshot names); digest only, no tag (rule 3 already pins by
   digest; people and every updater need a tag to choose by); the counter
   (chosen). The limitations, each verified by a run, and how each is
   overcome. A new section in `docs/references.md`; the README's ADR table.
3. **The consumer guide and the preset**: `docs/consuming-releases.md`;
   `renovate-presets/hardened-artifacts.json` (regex versioning with a
   `build` group for `ghcr.io/stakater/hardened/images/**`,
   `ghcr.io/stakater/ubi/**` and `registry.stakater.io/**`, digests
   pinned); a link from the README and from the catalogue site's image page
   where it already explains pinning; the appendix with every command run and
   its output.
4. **Our own `renovate.json`**: the same versioning for the factory's images
   pinned in `tools.env` (`ghcr.io/stakater/ubi/*`, `ghcr.io/stakater/tools/*`,
   and `hardened/images/*` for after the cutover), red first in `tests/run.sh`,
   then a local Renovate run that proposes netbird-signal's next release.

Not changing: the tag form, `next-release.sh`, `list-tags.sh`, any published
tag, ADR-002.

## Checks (red first)

- Unit (`tests/run.sh`, PR 4): every `docker` datasource rule that names
  `ghcr.io/stakater/` sets the regex versioning, and the regex parses
  `v0.84.0-16`, `9.2.2-4`, `4.57-5` and `0.64.0-1` with the counter in the
  `build` group, and does not parse a cosign tag `sha256-<hex>.sig`. Fails
  on today's `renovate.json`.
- The same case reads the preset (PR 3): the preset and `renovate.json` use
  one regex, so the two cannot drift.
- Static: `renovate-config-validator --strict` over the preset (PR 3).
- Manual, recorded in the guide's appendix with dates (no cluster in
  `make verify`): Renovate (pinned `RENOVATE_IMAGE`, `--platform=local`);
  Flux image-reflector-controller on kind (pinned node image); Argo CD Image
  Updater's `test` command; the Dependabot CLI. Against GHCR's public
  `ghcr.io/stakater/tools/hermeto` and `ghcr.io/stakater/ubi/*`, and a local
  registry seeded with `v1.2.3-1`, `v1.2.3-2`, `v1.2.3-10`, `v1.2.4-1`
  (numeric, not lexical; version, then build).

## Human steps and outward-facing actions

- File in Jira, under the release-notes epic (SA-9843, as R.1 and R.2), one
  ticket for this story and one per finding the guide records; Jira was not
  reachable from the agent on 2026-12-31.
- Consumers (product teams) adopt the preset in their own repositories;
  nothing here changes another repository.

## Out of scope

- Renaming any tag, or a second tag form (ADR-014 says why).
- Snapshot names (`v<base>_git<date>.<hash>-<n>`, ADR-002 rev 25): our
  `renovate.json` already leaves them to a person; the guide says a consumer
  does the same.
- Floating tags (`:9.2`, `:latest`): not published (rule 3); a follow-up only
  if a product asks.
- Running Argo CD's Image Updater controller with Argo CD end to end: its own
  `test` command, which runs the controller's selection code, is the proof
  here; the full controller is ⚠️ in the guide.

## Done means

The roadmap Done line; `make verify` green on each pull request; CI green;
each pull request merged; the guide's appendix holds every command with its
date and output; ⚠️ marks remain only for what was not run, each saying what
would verify it.
