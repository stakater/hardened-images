# R.1 + R.2 — readable versions, what breaks, and release notes from evidence

Story: `docs/roadmap.md` R.1 and R.2, both 👍 approved by the owner on
2026-12-21. Jira SA-10570 (epic SA-9843); related SA-10472 (moving untagged
pins forward) and SA-10393 (two commits with one appVersion do not sort).
Driver: ratelimit's tag `v0.0.0-20261215000003-1a27121a9a93-1` says nothing
a buyer can use (owner: "we need to get away from this 0.0.0 etc. which gives
nothing!"), and the owner wants a core factory feature that detects breaking
changes and puts them, with every other change, in release notes that are
"spot on" (2026-12-21).

The owner asked for this to copy what others do and pick the best of each,
with reasons. Every choice below names where it comes from. Research on
2026-12-21 by three agents, from primary sources; what could not be read is
marked ⚠️.

## Why (one paragraph)

Four images build an upstream that does not release (ratelimit,
patch-operator, rbac-permissions-operator, nfs-server-provisioner), and more
will come: their tags are Go pseudo-versions. Every image's release today
says what built it (labels, provenance) but not what changed for the person
upgrading: whether a CRD field went, a flag was renamed, a port moved, a CVE
was fixed. The information exists in the two pinned sources, the two images
and their scans; nothing reads it. This story makes the factory read it,
decide what is breaking with deterministic tools, and publish one signed,
machine-readable record per release, with a human note and an optional,
labelled AI explanation built from it.

## Governing constraints

- ADR-002 rule 3: a release tag is never changed or removed; rev 16 and 20: a
  version is **derived, never chosen**. This story replaces how the derived
  name is spelled, not that rule (an ADR-002 revision, step 1).
- "Deterministic first, LLM advisory second" (global rules): tools decide
  `kind` (breaking / feature / fix); a model may only explain.
- Invariant 8, claims match evidence: no compatibility promise the checks do
  not back; "fix" only from advisory sources, marked as such.
- Every tool pinned by digest in `tools.env`; no network in a check; a check
  that cannot run fails, never passes (CLAUDE.md).
- One step, one script (ADR-007); bash 3.2 and 5; red before green.
- The repository is public: no private repository named.

## Prior art, and what we take from each

### 1. The version of an untagged upstream

| Source (read 2026-12-21) | Their form, after release 1.4.0 | What we take | What we leave, and why |
|---|---|---|---|
| Go modules (go.dev/ref/mod#pseudo-versions) | `v1.4.1-0.20261215000003-1a27121a9a93` | the date is the **commit time in UTC**; the base must be an **ancestor tag** | reads as an invented 1.4.1; long |
| Debian (debian-watch(5): default `0.0~git%cd.%h`; Debian Go team: `0.0~git20130606.b00ec39-1`, "the revision ... as many repositories have multiple commits on a given day") | `1.4.0+git20261215.1a27121` | **`git` + YYYYMMDD + short hash**; a sequence number for a second snapshot on one day | `+` and `~` are not allowed in an OCI tag |
| Fedora / RPM (rpm-version(7): "the caret ... is used for post-release snapshots") | `1.4.0^20261215git1a27121` | that a snapshot sorts **after** its release and **before** the next | `^` is not allowed in an OCI tag. ⚠️ Fedora's Versioning page was behind bot protection; rpm-version(7) and a draft were read |
| Alpine / Wolfi (apk-tools `version.c`: `git` is a post-release suffix) and **Chainguard's image of this same upstream** (images.chainguard.dev envoy-ratelimit: "Upstream cuts no releases", rolling tags `0.0.0_git<date>`) | `1.4.0_git20261215` | the **`_git` separator**: valid in an OCI tag, means "after" to apk, and is what Chainguard uses for this image | Chainguard's `0.0.0` base and the missing commit |
| Nixpkgs (pkgs/README.md: "the latest upstream version preceding that commit, followed by -unstable- and the date") | `1.4.0-unstable-2026-12-15` | **base = the last release preceding the commit** | `-` reads as a semver pre-release (sorts before 1.4.0) |
| Arch (`pkgver()` from `git describe`) | `1.4.0.r345.g1a27121` | — | a commit count needs full history and reads badly |
| OCI distribution spec | tag regex `[a-zA-Z0-9_][a-zA-Z0-9._-]{0,127}` | the alphabet | — |

**Chosen: `v<base>_git<YYYYMMDD>.<hash7>`, then our `-<release>`**, e.g.
`v1.4.0_git20261215.1a27121-1`.
- `<base>` is the newest release tag that is an **ancestor** of the commit
  (`git merge-base --is-ancestor`; Go, Debian, Nix); `0` when none is (Nix,
  Alpine, Fedora's draft). For ratelimit: `v1.4.0` is an ancestor of
  `1a27121a` (345 commits after it).
- `<YYYYMMDD>` is the commit's committer date in **UTC** (Go). For
  `1a27121a` that is 20261215 (its local date is 2026-12-14).
- `<hash7>` makes it unique and checkable (Debian, Fedora, Arch).
- A second pin on the same UTC day takes Debian's sequence number:
  `_git20261215.2.<hash7>`. ⚠️ Step 1 checks that `sort -V` orders it.
- Sorting, checked with GNU sort 8.32 (`sort -V`, UBI 9) and Apple sort:
  `v1.4.0-1 < v1.4.0_git20261215.1a27121-1 < v1.4.0_git20261216.0abc123-1 < v1.4.1-1`.
  It also fixes SA-10393 (same appVersion, different commits: the date now
  orders them).
- It is **not semver**. ⚠️ Step 1 checks how Renovate's docker versioning and
  Helm treat it before any product chart pins one.
- What it says: "after 1.4.0, from main on 2026-12-15, commit 1a27121". What
  it does not say: how compatible it is. That is part 2.

### 2. What changed, and whether it breaks

| Surface | Tool (all Apache-2.0 unless noted, read 2026-12-21) | Classification | Why this one |
|---|---|---|---|
| The image itself: entrypoint, cmd, user, workdir, ports, env defaults, volumes, labels | `crane config` on both digests (already pinned) + a sorted `jq` projection | removed port/env, changed entrypoint/user: breaking; added: feature; changed default: breaking, possible | applies to **every** image; no new tool. `container-diff` is archived; `diffoci` is for reproducibility, text only |
| CRDs | **kubernetes-sigs/crdify** v0.6.0 (2026-05-19; used by OLM v1; `-o json`; checks scope, field removal, stored-version removal, enum, default, min/max, required, type, pattern, nullable, oneOf), built from source into a tool image like `tools/hermeto`; plus our own add/remove diff | crdify Error: breaking; Warn: breaking, possible; added CRD/version/field: feature; removed served version: breaking | the Kubernetes API conventions ("api_changes.md") are the definition; crdify implements them and is maintained. `openshift/crd-schema-checker` (no releases, "still evolving") as a second opinion only. ⚠️ crdify lists no served-version or CEL-rule check: ours covers served versions, a changed CEL rule is breaking, possible |
| gRPC / protobuf | **`buf breaking`** v1.76.0, rule set `WIRE_JSON`, `--error-format json`; plus a descriptor add-diff | buf: breaking; additions: feature | `WIRE_JSON` protects callers of a running service; FILE/PACKAGE protect compilers of generated code. ⚠️ imports of remote protos must be prefetched |
| REST | **oasdiff** v1.46.0, `changelog -f json` | ERR: breaking; WARN: breaking, possible; INFO: feature | per-change levels and a stable fingerprint we copy for our ids; `openapi-diff` is coarser |
| CLI flags | the binary's `--help` (and each subcommand's) captured inside the image during the image test, parsed into an inventory, diffed | removed flag, changed type: breaking; changed default: breaking, possible; new: feature | no maintained tool reads cobra/pflag; `jdx usage diff` needs a spec upstreams do not ship. Kubernetes' deprecation policy treats flags as a contract |
| Metrics | the smoke test scrapes `/metrics` from the image it runs; (name, type, label names) diffed between releases | removed/changed: breaking; added: feature | no tool exists; Kubernetes' metric stability rules are the precedent. Lazily registered metrics are false negatives: marked `possible` |
| Go library APIs | `apidiff -m` (golang.org/x/exp, BSD-3) with a small JSON wrapper | incompatible: breaking; compatible: feature | only for modules a product imports (an operator's `api/`); a binary's users never import it |
| Helm values (product wrapper charts) | key-path/default diff + JSON-schema diff | as for flags | no dedicated tool (ADR-012: the factory publishes no chart; later) |
| Rust / Java libraries | cargo-semver-checks v0.52.0 / japicmp 1.0.0 | per tool | only for library crates/jars a product links; later |
| Commits and upstream release notes | Conventional Commits parse (git-cliff style) | **advisory**: the only source of "fix" | commit messages are claims, not evidence (the spec's own FAQ); they never raise a bump to major |

Every finding records: `id` (content hash, oasdiff-fingerprint style),
`surface`, `kind` (breaking / feature / fix / deprecation / security /
dependency), `confidence` (certain / possible), `rule`, `tool` (name, version,
image digest), `location`, `old`, `new`, `evidence.source` (deterministic /
advisory). No tool sees a change of **behaviour** (Go's apidiff README: "No
tool can detect behavioral changes"); the notes say so.

### 3. The release record and the note

| Source | What we take |
|---|---|
| Red Hat errata (RHSA/RHBA/RHEA; Pyxis `image_advisory_id`, `content_advisory_ids`) | one advisory **per image digest**, linking the advisories of the content inside (the UBI base's) |
| Docker Hardened Images ("DHI Changelog: a record of changes made to the image across versions", an attestation) | the record is a **signed attestation on the image**. ⚠️ DHI's predicate URI/schema not read |
| in-toto attestation guidelines (no release-notes predicate exists; lowerCamelCase; no bare `timestamp`; version in the URI) | a predicate of our own: `https://stakater.com/attestation/release/v1` ⚠️ the URI must be one Stakater controls |
| CycloneDX `releaseNotes` (`type` major/minor/patch/pre-release/internal, `resolves[]`) | the `bump` vocabulary; mirrored into the SBOM later for SBOM readers |
| OpenVEX / CSAF | CVE status and exceptions stay in OpenVEX (ADR-008); the record references them |
| Kubernetes release notes (`krel`; "action required"; Security, Urgent Upgrade Notes, then by kind; Dependencies Added/Changed/Removed; past tense; name the field, flag or path) | `actionRequired`, the kinds, the dependency sections, and the writing rules |
| Keep a Changelog (Added, Changed, Deprecated, Removed, Fixed, Security; "Don't let your friends dump git logs into changelogs") | the human headings; no raw git log |
| git-cliff (`--context` prints JSON, `--from-context` renders it) | the record is the single source; the note is **rendered from it**, never written beside it |
| `chainctl images diff` (packages added/removed, vulnerabilities) | the package and CVE diff between the two SBOMs and scans |
| EU AI Act Art. 50 (from 2026-08-02): AI text marked "in a machine-readable format and detectable as artificially generated" | the AI text is labelled in the signed record **and** visibly |

**The record** (one per release, signed and attached by `cosign attest`
beside the SBOMs and test results, read by the site): `release` (image,
version, digest, revision, `releasedAt`, previous version and digest),
`bump` (major / minor / patch / internal: the highest deterministic finding;
`internal` when upstream did not change) and `bumpReason`, `upstream` (from
and to: tag, commit, compare URL), `base` (from and to: name, digest, Red Hat
advisories), `changes[]` (as above), `security` (fixed CVEs from the two
scans, VEX exceptions added or expired, still open), `packages` (added,
removed, changed, per ecosystem, from the two SBOMs), `deviations`,
`evidence` (digests of the other attestations), `narrative` (optional, below),
`generator`, `producedAt`.

**The note**, rendered from the record, empty sections left out, in this
order: (1) Action required before you upgrade; (2) Breaking changes, then
deprecations and removals; (3) Security; (4) Features; (5) Fixes;
(6) Upstream and base, with links to upstream's own notes; (7) Packages,
collapsed; (8) Verify (digest and `cosign verify-attestation`). Action
required first because it can block an upgrade; the CVE count goes in the
summary line (Kubernetes puts security first; ours is a deliberate change).

**The optional AI explanation**: input only the record's breaking,
deprecation and action-required findings and the diff hunks they cite;
temperature 0; behind the provider interface of `scripts/advisory-review.sh`
(OpenAI-compatible, OpenRouter default); output JSON `[{changeId,
explanation, migrationSteps[]}]`. A deterministic validator rejects it, and
the note ships without it, if a `changeId` is unknown, a change is added,
dropped or re-kinded, or a version, CVE, field, flag or URL in the text is
not in the input. It never sets `kind`, `actionRequired` or `bump`. Recorded
as `narrative {text, aiGenerated: true, provider, model, inputDigest,
promptDigest, coversChangeIds, reviewedBy: null}` and shown in a box marked
"Explanation (AI-generated, not reviewed)". Without a key it is skipped.

## Design, step by step (each step its own pull request)

**Step 0, research: done** (this doc; the three reports' sources are cited
above).

**Step 1, the version name.**
- `scripts/fetch-source.sh`: accept and check `v<base>_git<YYYYMMDD>[.<n>].<hash7>`:
  the hash is the commit's; the date is its UTC committer date; `<base>` is
  the newest tag that is an ancestor (or `0`); the commit is on the default
  branch (as today for pseudo-versions).
- `scripts/check-image.sh` rule 28: the new form counts as untagged (an
  exception is still required); the old forms stay accepted for images not
  yet moved.
- `latest-release.sh`, `next-release.sh`, `approved.sh`, `site-data.sh`:
  sorting tests with the new form, before and after a real release, and two
  pins on one day.
- `/add-image` and `new-image.sh`: compute the name.
- ADR-002 revision (the next free number) recording the form and its sources.
- Move ratelimit first (a new release under the new name; its old tag stays),
  then the other three.
- Red first: `tests/run.sh` cases for a wrong date, a wrong hash, a base that
  is not an ancestor, a newer base that is, and the sort order.

**Step 2, the change list.** `scripts/changes.sh images/<name> <old ref>
<new ref>` writes `changes.json` (schema `https://stakater.com/attestation/release/v1`,
`changes[]`). Surfaces in order of value and cost: image config (every image),
CRDs (crdify tool image), CLI flags, gRPC, REST, metrics, Go API. Each
surface its own function and fixture; a surface that cannot run fails.
Red first: a fixture pair per surface that removes a CRD field, a proto
field, a flag, a port.

**Step 3, the record and the note.** Build the record at publish (the
previous release's digest, SBOMs and scans against this one's), `cosign
attest` it in `sign-image.sh`, render the note, show both on the site's
release view and in the GitHub release body.

**Step 4, the AI explanation** with its validator, behind a key.

**Step 5, the bump pull request** (SA-10472): moving an untagged pin opens a
pull request whose body is the note; a breaking finding asks for a person.

## Checks (red first)

Per step, above. Every new rule starts as a failing `tests/run.sh` case; each
tool's surface has a fixture pair that must report the known change.

## Human steps and outward-facing actions

The predicate URI's host (a Stakater-controlled URL); approving each step's
pull request; the AI step's key (the advisory reviewer's, `docs/setup.md`
step 11).

## Out of scope

Choosing semver numbers by machine (rejected: R.2); changing upstream's
versions; charts' release notes (ADR-012).

## Done means

Step 1: ratelimit and the three others carry `v<base>_git…` names, old tags
kept, sorted correctly everywhere. Steps 2-3: every release of every image
carries a signed record and a note; the site shows them; the CRD, proto,
flag and port fixtures are caught. Step 4: the explanation is labelled and
validated. SA-10570 closed.
