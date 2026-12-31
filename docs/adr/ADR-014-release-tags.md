# ADR-014: Release tags: `<upstream-version>-<release>`, and what every updater must be told

- **Status:** Accepted, 2026-12-31, by the owner, who asked for it to be written down ("we need to document this ADR as well with reasoning; with limitations; and how we overcome them and why we choose to go this way; which references we looked at to follow; and why we had no other option", story R.3). It records the decision ADR-002 rule 3 made in one sentence and adds nothing to the tag itself; ADR-002 is not revised.
- **Date:** 2026-12-31
- **Owner:** Rasheed Amir (Stakater)
- **References:** `docs/references.md` §43: RPM's Version-Release, Debian's `debian_revision`, Alpine's `pkgrel`, Wolfi's epoch and Chainguard's epoch tags, Bitnami's immutable `rN` tags, Red Hat's `version`/`release` labels and tags; the OCI distribution spec's tag grammar; Semantic Versioning 2.0.0; and the four updaters' own documentation and code. Read at the source on 2026-12-31 ✅ except where §43 says ⚠️.
- **Story:** R.3 (`docs/roadmap.md`), plan `docs/planning/r3-release-tags.md`. The consumer settings: `docs/consuming-releases.md` and `renovate-presets/hardened-artifacts.json`.

## Context

The factory rebuilds an upstream version it has already published, for reasons of its own: a new UBI base digest (the only route for an OS fix, ADR-003 §5), a dependency bumped for a CVE (ADR-002 rule 2), a pipeline change. `prometheus` `v3.16.0` had sixteen releases by 2026-12-31, `netbird-signal` `v0.84.0` sixteen, `valkey` `9.2.2` four. Each is a different image, with its own digest, SBOMs, signature and test record.

ADR-002 rule 3 fixes three things that leave little room:

1. **A release tag never moves and is never deleted.** A rebuild cannot take the old tag; it needs a new one.
2. **Consumers pin the digest; tags are for people.** The tag must still say, to a person and to an updater, which upstream version is inside and which build of it this is.
3. **The tag is derived, never chosen** (ADR-002 rule 1(c), rev 16): the upstream version is upstream's; the factory adds only what it owns.

And an OCI tag may hold only `[a-zA-Z0-9_][a-zA-Z0-9._-]{0,127}` (the distribution spec).

## Decision

1. **A release is tagged `<upstream-version>-<release>`**: `v0.84.0-16`, `9.2.2-4`, `4.57-5`, `0.64.0-1`. `<upstream-version>` is upstream's tag (or ADR-002 rev 25's snapshot name for an upstream with no release), unchanged, `v` and all. `<release>` is a decimal integer.
2. **`<release>` counts the factory's builds of that upstream version.** It starts at 1, goes up by one on every rebuild, and starts again at 1 on a new upstream version. It is read from the registry (`scripts/list-tags.sh`, `scripts/next-release.sh`); GHCR is the single source, and the count continues across `ubi/` and `hardened/images/` (ADR-013 decision 6).
3. **Nothing else is tagged.** No floating tag (`9.2`, `latest`), no second form for the same release. Signatures and attestations that cosign stores as `sha256-<digest>` tags are cosign's, not releases.
4. **Consumers are told how to order the tags**, per tool, in `docs/consuming-releases.md`, with a Renovate preset in this repository, and this repository's own `renovate.json` does the same for the factory images it pins (story R.3).

## Why this form, and why there was no other option

The constraints above leave one free choice: **what follows the upstream version, and with which separator**. Each alternative was checked; the result is beside it.

| Alternative | What rules it out | Checked |
|---|---|---|
| **Re-tag** the rebuild with the upstream version alone (`9.2.2`) | Rule 3: a tag never moves. A consumer who pinned `9.2.2@sha256:A` would hold a tag that now names `B`; every signature, SBOM and test record attached to `A` would sit beside a tag that no longer names it | ADR-002 rule 3 |
| **Semver build metadata**, `9.2.2+4` | `+` is not allowed in an OCI tag. And semver says build metadata "MUST be ignored when determining version precedence", so even where it is allowed no tool could order the rebuilds | Distribution spec tag pattern; a registry refused it: `crane tag … 'v1.2.3+1'` → `PUT …/manifests/v1.2.3+1: 404`, registry 3.1.2, 2026-12-31. semver.org §10 |
| **`.N`**, `9.2.2.4` | Ambiguous: a four-part upstream version (`java-jdk` and `java-jre` `25.0.5.1`; Erlang's patch releases, `29.2.1.1`) then reads as a build of `25.0.5`. No tool could tell where upstream's version stops | By construction; the factory has such images today |
| **`_N`**, `9.2.2_4` | Not semver at all: semver tools drop the tag (Argo CD Image Updater: "will omit any tags … that do not match a semantic version"); `_` already means "snapshot" in ADR-002 rev 25 (`v1.4.0_git20261215.1a27121`) | Argo CD Image Updater docs; ADR-002 rev 25 |
| **`-rN`**, `9.2.2-r4` (Alpine, Wolfi, Bitnami) | Legal, and the closest prior art. But it orders worse in every tool that reads semver: `r10` is an alphanumeric identifier, compared as text, so `-r2` beats `-r10`. Dependabot reads a suffix that starts with a letter as a variant and only offers the same one. And moving to it now renames the tags of every one of the 148 images (2026-12-31) | Argo CD Image Updater 1.5.1 `test`, `>=0.0.0-0`, tags `v1.2.3-r1`, `-r2`, `-r10` → selected `v1.2.3-r2` (2026-12-31); semver.org §11; Dependabot `docker/tag.rb` (read, not run) |
| **A date or time stamp**, `9.2.2-202612311200` (Red Hat's UBI releases look like this today; Chainguard's "unique tags") | Orders, and every tool reads it like a counter. But it hides what the counter says ("the seventh build of 9.2.2", which release notes and people use, story R.1), needs a clock that never goes back across re-runs, and a snapshot name already carries a date (`v1.4.0_git20261215.1a27121-202612311200`) | A judgement, not a test |
| **A commit stamp**, `9.2.2-1a27121` | Does not order at all | By construction |
| **Digest only, no tag** | Rule 3 already pins by digest. But every updater run for this ADR chooses among **tags**; none can choose among untagged digests, and a person cannot read one | The four runs below |
| **A counter per upstream version, `-N`** (chosen) | RPM's Version-Release, Debian's `upstream-N`, Red Hat's `<version>-<release>` tags; numeric, so it orders as a number in every tool that compares numbers; derived from the registry; readable | §43 |

So the choice was between separators, and `-` is the only one that keeps the upstream version intact, is legal in a tag, orders numerically in the tools that order semver, and is what the distributions we copy already use. What it costs is below.

## Limitations, and how each is overcome

Each was run on 2026-12-31 against GHCR's public `ghcr.io/stakater/tools/hermeto` and `ghcr.io/stakater/ubi/*`, and against a local registry seeded with `v1.2.3-1`, `v1.2.3-2`, `v1.2.3-10` and `v1.2.4-1`. The commands and their output are in `docs/consuming-releases.md`, appendix.

1. **Semver reads `9.2.2-4` as a pre-release of `9.2.2`.** It sorts below `9.2.2` (semver §11) and most semver tools leave pre-releases out by default. Since the factory never publishes a bare `9.2.2`, the order among our tags is still right (`9.2.2-2 < 9.2.2-10 < 9.2.3-1`: numeric identifiers compare as numbers, §11); only the default exclusion bites.
   - Flux 1.3.1 (`image-reflector-controller`), `semver: {range: '>=0.0.0'}`: not ready, "unable to determine latest version from provided list". **Overcome:** `range: '>=0.0.0-0'` (the `-0` admits pre-releases) → `v1.2.4-1`; `netbird-signal` → `v0.84.0-16`.
   - Argo CD Image Updater 1.5.1, `semver` with no constraint: "no tags … matched". **Overcome:** constraint `>=0.0.0-0` → `v1.2.4-1` (written `>0.0.0-0` inside an image string, where Image Updater reads `=` as the alias separator; same result); `>=1.2.3-0 <1.2.4-0` → `v1.2.3-10`.
2. **Renovate's docker versioning reads `-4` as a variant**, like `-alpine` ("treats the text after the first hyphen as a type of platform/compatibility indicator"), and only offers a tag with the same suffix and the same number of parts. Renovate 44.263.3 (the version in `tools.env`): `valkey` `9.2.1-2` was offered `9.2.2-2`, not the newest `9.2.2-4`; `prometheus` `v3.16.0-8` and `netbird-signal` `v0.84.0-15` were offered nothing. This is the worst of the limitations, because it fails quietly. **Overcome:** regex versioning, the release number as the `build` part: `^v?(?<major>\d+)\.(?<minor>\d+)(?:\.(?<patch>\d+))?-(?<build>\d+)$` → `9.2.2-4`, `v3.16.0-16`, `v0.84.0-16`; locally `v1.2.4-1`, and `v1.2.3-10` when held on `1.2.3`. In the preset; and in our own `renovate.json` (R.3).
3. **Lexical ordering puts `-2` above `-10`.** Flux's `alphabetical` policy and Argo CD Image Updater's `alphabetical` strategy, held on `v1.2.3-*`, both selected `v1.2.3-2`. The registry's own tag list is lexical too. **Overcome:** never order by name; the settings use semver (with `-0`) or numerical policies.
4. **Dependabot needs nothing.** Its docker tag parser reads a numeric `-N` as part of the version; dependabot CLI 1.99.0 proposed `v0.84.0-15 → v0.84.0-16`, `9.2.1-2 → 9.2.2-4` and `v3.16.0-8 → v3.16.0-16`, digest included. Its limit is elsewhere: it has no versioning option for docker, so it cannot be told anything else, and it did not read a Kubernetes manifest in our run (Dockerfiles only; ⚠️ not investigated).
5. **Cosign's `sha256-<digest>` tags sit in the tag list** (GHCR: `sha256-726ccb…` beside `0.64.0-1`). **Overcome:** every setting accepts only tags that match the release form.
6. **Two forms are not covered by the one pattern:** a four-part upstream version (`25.0.5.1-2`), which the preset covers with a second rule (Renovate's `revision` part; run: `25.0.5.1-2 → 25.0.6.1-1`), and a snapshot name (`v1.4.0_git20261215.1a27121-1`), which no rule moves: as in our own `renovate.json`, a person moves it. Semver tools cannot read four parts; there, a four-part image is pinned by hand.
7. **The tag says nothing about compatibility.** A new `<release>` is the same upstream version, rebuilt; updaters call it a "patch" (Renovate) or a newer pre-release. What changed is in the release note (story R.1), not the tag.

## Consequences

- \+ One tag per build, never moved: a pin by tag and digest stays true for ever, and the count of rebuilds is visible.
- \+ The form is the distributions' own; nothing about it is ours but the registry as the counter's source.
- − Every consumer's updater needs one setting, and Renovate's default is wrong without it. The preset and the guide carry the settings; the guide's appendix is the evidence, dated.
- − A four-part upstream version and a snapshot name need a person, in semver tools always.

## Not doing

- Renaming any tag, or adding a second form.
- Floating tags (`9.2`, `latest`): rule 3 publishes none; a follow-up if a product asks.
