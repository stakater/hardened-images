# Q.2 — a licence choice upstream offers

Story: `docs/roadmap.md` Q.2 (approved by the owner 2026-12-21: "approve the
Redis licence story"). Driver: Jira SA-10506 (the source licence gate cannot
take a licence choice) and SA-10507 (BSL-1.0 not classified), both found while
working SA-10461 (Redis 8).

## Why (one paragraph)

Q.1's gate 6 (`scripts/check-source-licence.sh`, run by `build-image.sh` after
the fetch) fails on any licence in 'never' found anywhere in the fetched
source. Redis 8.12.2 (commit `048c952b2e2625af56ed152431a18556804a322d`) offers
RSALv2, SSPLv1 or AGPLv3 in one `LICENSE.txt`; we take AGPLv3 (owner's
sign-off, SA-10461). The pinned trivy (0.76.2, `fs --scanners license
--license-full --offline-scan`, run 2026-12-21) reports `AGPL-3.0` (confidence
1) and `SSPL-1.0` (confidence 0.9985) in `LICENSE.txt`, so every Redis 8 build
stops at the fetch. There is no way to say "upstream offers a choice and we
take this one". It also reports `BSL-1.0` in `deps/fpconv` (four files), which
`docs/licences.yaml` did not classify.

## Governing constraints

- ADR-002 rule 1(b) and rule 2: the licence is recorded; the source is not
  changed to remove a licence text (not an allowed deviation).
- CLAUDE.md "Do not weaken a check": every 'never' finding outside the one
  file that states the choice, or not among the offers, still fails.
- CLAUDE.md "Licence claims are checked, not recalled": Redis's `LICENSE.txt`
  and boost.org/LICENSE_1_0.txt read on 2026-12-21.
- Check-image rule 37 (Q.1): unchanged; applies to the licence taken.

## Prior art

The SPDX licence expression `OR` (a choice of licences, the recipient picks
one) and SPDX's `LicenseRef-` for a licence with no SPDX identifier
(RSALv2). The factory's own VEX gate (ADR-008 §6) for the pattern of a
finding set aside only by a declared, scoped exception that is named in the
output.

## Design

- `images/<name>/image.yaml`:

  ```yaml
  upstream:
    license: AGPL-3.0-only          # the one we take
    licenseChoice:
      offers: [LicenseRef-RSALv2, SSPL-1.0, AGPL-3.0-only]
      statedIn: LICENSE.txt          # relative to the upstream source
  ```
- `scripts/check-image.sh` rule 38: when `licenseChoice` is present, at least
  two offers, each in `docs/licences.yaml`; `upstream.license` is one of them;
  `statedIn` is a relative path inside the source.
- `scripts/check-source-licence.sh`: with a choice, `upstream.license` must be
  among the offers and be found in `statedIn`; a 'never' finding whose
  identifier is among the offers and whose file is `statedIn` is set aside and
  named; every other 'never' finding fails as before. Without a choice,
  nothing changes.
- `docs/licences.yaml`: `BSL-1.0: allowed`, `LicenseRef-RSALv2: never`.

Not changing: rule 37, the scan command, `build-image.sh`.

## Checks (red first)

`tests/run.sh`, unit level, fixture reports in place of trivy's:
an offered 'never' licence in `statedIn` passes and is named; the same licence
in another file fails; a 'never' licence not offered fails even in
`statedIn`; the licence taken not found in `statedIn` fails; the licence taken
not among the offers fails (check-image rule 38 and the gate); one offer, no
`statedIn`, `statedIn` outside the source, an unlisted offer fail rule 38; the
licence taken still needs its sign-off (rule 37); BSL-1.0 as a licence passes
rule 37 against the real policy. By hand: the gate on Redis 8.12.2's real
source passes with the declaration and fails without it.

## Human steps and outward-facing actions

Merging (the owner). Adding Redis is SA-10461's pull request.

## Out of scope

Redis itself (SA-10461). A general list of findings to ignore.

## Done means

The roadmap Done line; `make verify` green; `docs/licences.md`,
`docs/licences-tldr.md`, `docs/method.md`, `/add-image` and `CLAUDE.md` updated.
