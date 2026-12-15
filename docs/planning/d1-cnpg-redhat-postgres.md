# D.1 — PostgreSQL for CloudNativePG: Red Hat's image, or our own?

Story: `docs/roadmap.md` D.1 (👍 Approved 2026-12-14 by the owner, SA-10296).
Driver: the
owner's question of 2026-12-13 (Jira SA-10296): does our CloudNativePG
operator work with Red Hat's PostgreSQL container images, across several
major versions, for all of the operator's features, tested in bats; or must
the factory build its own PostgreSQL operand image for CNPG?

This doc is the spike's findings first (facts, then test results), then the
decision and the story that follows from them.

## Decision (owner, 2026-12-14)

- CloudNativePG runs Red Hat's `hi/postgresql`, majors **17 and 18**, pinned
  by digest. No factory PostgreSQL now.
- A cluster moves to another major by **logical import** into a new cluster
  (`bootstrap.initdb.import`); the stack proves it (17 into 18). That is also
  how SCO leaves the community image and its default 16.
- In-place major upgrades are a **recorded known gap** (SA-10306): the stack
  asserts they stop at CNPG's copy of the old installation, and goes red the
  day they get past it, so Red Hat's fix is noticed.
- Majors (SA-10307): exactly 17 and 18. Renovate bumps no `hi/postgresql`
  pin to a new major (`renovate.json`); 19 needs its own decision.

## Why (one paragraph)

Every CloudNativePG cluster runs two images: the operator's (ours, built
here, `images/cloudnative-pg`), which also starts each PostgreSQL pod as its
init container, and the PostgreSQL **operand** image named in the Cluster's
`imageName`. SCO's PostgreSQL composition sets `imageName` to the CNPG
community image, `ghcr.io/cloudnative-pg/postgresql:<major>`, by tag, major
16 by default; that image is neither on UBI nor certified, and is pulled from
a public registry by tag (`approved/in-use/sco.yaml` records the operator and
plugin decisions; the operand is "a separate entry, not yet decided"). Before
anyone builds a PostgreSQL here (C, RPM dependencies, a story of its own:
roadmap backlog, "PostgreSQL"), we need to know whether Red Hat's image
already does the job, for which majors, and which features.

## Facts (checked 2026-12-13)

### What CNPG requires of an operand image

From CNPG's "Container Image Requirements", at the commit our image pins
(<https://github.com/cloudnative-pg/cloudnative-pg/blob/30cca36d32328a78dc96c51db966ce629d5b72db/docs/src/container_images.md>;
published at <https://cloudnative-pg.io/docs/current/container_images>):

- `initdb`, `postgres`, `pg_ctl`, `pg_controldata`, `pg_basebackup` on the
  `PATH`; proper locale settings.
- Optional: the PGAudit extension (only for audit logging), `du` (for
  `kubectl cnpg status`).
- Barman Cloud is no longer required in the image: backups go through the
  Barman Cloud plugin (ours, `images/plugin-barman-cloud`; its sidecar is
  upstream's, story Y.1).
- No entrypoint or command is required: "CloudNativePG automatically
  overrides it with its instance manager". The bootstrap-controller init
  container copies the operator's binary into the pod and runs PostgreSQL
  under it, so the image's entrypoint script never runs.
- The tag must start with the major version (`17`, `17.12`, `18.7-1`), or the
  Cluster must use an `ImageCatalog`; `latest` is refused.
- Only majors PGDG supports.
- In-place major upgrades (`pg_upgrade`, triggered by a higher major in
  `imageName`) "are only supported between images based on the same
  operating system distribution"
  (<https://github.com/cloudnative-pg/cloudnative-pg/blob/30cca36d32328a78dc96c51db966ce629d5b72db/docs/src/postgres_upgrades.md>).
  So a cluster on the community image (Debian) cannot be upgraded in place
  to `hi/postgresql`: moving one is a logical import into a new cluster
  (`bootstrap.initdb.import`), which also avoids carrying indexes across two
  C libraries' collations.

### Red Hat's PostgreSQL images

Red Hat's catalog API, `repository=regex=postgres`
(<https://catalog.redhat.com/api/containers/v1/repositories?filter=repository=regex=postgres>),
and anonymous `GET /v2/<repo>/tags/list` on `registry.access.redhat.com`:

| Repository | Majors | Pull without a Red Hat login? |
|---|---|---|
| `hi/postgresql` (Red Hat Hardened Images) | **17** (17.9 to 17.12) and **18** (18.3 to 18.7), plus `-fips` and `-builder` tags | **yes**: `requires_terms: false`, served by `registry.access.redhat.com` |
| `rhel9/postgresql-13`, `-15`, `-16`, `-18` | 13, 15, 16, 18 | **no**: `requires_terms: true`; `registry.access.redhat.com` answers "This repo requires terms acceptance and is only available on registry.redhat.io" |
| `rhel10/postgresql-16`, `-18` | 16, 18 | **no**, as above |
| `rhel8/postgresql-*` | 10 to 16 | **no**, as above |

There is no `rhel9/postgresql-17` or `rhel10/postgresql-17`. **No Red Hat
image of PostgreSQL 16 or older pulls without a login.** SCO must install on
vanilla Kubernetes without a Red Hat login, so for SCO only `hi/postgresql`
counts, and it ships majors 17 and 18 only.

The test machine (and CI) has no `registry.redhat.io` login: a pull of
`registry.redhat.io/rhel9/postgresql-16` answers "unauthorized: Please login
to the Red Hat Registry". So the `rhel9`/`rhel10` images were **not run**.
Their content was not inspected either. No credential was used or printed.

What `hi/postgresql` 17.12 and 18.7 contain (`docker image inspect` and a
shell in the image, arm64, 2026-12-13):

- Entrypoint `/usr/bin/docker-entrypoint.sh`, command `postgres`; user
  `postgres`, **UID 999**; `PGDATA=/var/lib/postgresql/data`,
  `LANG=en_US.utf8`. The entrypoint is bypassed under CNPG (above).
- `/etc/passwd` also has `postgres_fedora`, **UID 26**: the UID CNPG runs
  PostgreSQL as by default (`postgresUID: 26`). No other UID has an entry.
- All five required binaries, plus `pg_rewind`, `pg_upgrade`, `psql` and
  `du`, in `/usr/sbin` (on the `PATH`).
- Locales: `C`, `C.utf8` and the `en_*` locales (glibc locale data for
  English only; no other languages).
- Extensions (`/usr/share/pgsql/extension`): the PostgreSQL contrib set,
  including `pg_stat_statements`, `pgcrypto`, `pg_trgm`, `hstore`, `citext`,
  `uuid-ossp`, `postgres_fdw`, `btree_gist`, `amcheck`, `pg_buffercache`,
  `pg_prewarm`, `pg_walinspect`, `pgstattuple` (18 adds
  `pg_logicalinspect`). **Not there: `pgaudit`, `pgvector` (`vector`),
  PostGIS**, or anything else outside contrib.
- Scanned under ADR-002 rev 13 with grype (no fixable critical or high, 18.7,
  2026-11-28; `approved/images.yaml`).

### What SCO asks of the operand today

From SCO's PostgreSQL composition and its catalogue charts (private; read
locally, not named here): `imageName` is the CNPG community image at
`postgresVersion`, default **16**; no `shared_preload_libraries`, no
extensions declared. So SCO uses no extension beyond what any image has, but
**its default major, 16, is not available from Red Hat without a login**.
⚠️ Not checked: whether any SCO tenant database already runs 16 with data
(which makes the move a major upgrade), and whether a product asks for
pgvector or pgaudit.

## Test: `stacks/cnpg-redhat-postgres`

A stack test (story E.1's harness, `scripts/stack-test.sh`): our
CloudNativePG, our plugin-barman-cloud and our SeaweedFS, built from this
checkout, on a throwaway kind cluster, with `hi/postgresql` as the operand.
`test.sh` deploys the operator and the plugin with their own smoke
`deploy.sh` scripts (cert-manager as a fixture), SeaweedFS as the S3 store,
in one namespace that enforces restricted pod security and cuts every pod off
from the internet (the smoke test's no-internet policy; PostgreSQL pods get
the label through `inheritedMetadata`). Then `test.bats` runs once per major
Red Hat ships without a login: 17 (17.11 then 17.12) and 18 (18.6 then 18.7),
pinned in `tools.env`. Each feature is its own case, in this order:

1. control: a pod in the namespace reaches the API server but not the internet;
2. control: a broken operand (UBI minimal through an `ImageCatalog`) never bootstraps;
3. bootstrap: three instances by `initdb`, from the previous minor, each pod started by our operator;
4. TLS: a client that checks the server's certificate (`verify-full`, the cluster's CA) writes through `-rw`;
5. control: the same client refuses the server under a name its certificate does not carry;
6. `-ro` reaches a replica, which has the row;
7. streaming replication: two streaming replicas, a row reaches both;
8. a declarative role (`managed.roles`) and a `Database` with an extension: the role logs in to its database;
9. `pg_stat_statements`: preloaded by the operator, records a query;
10. minor update: every instance rolls to the newest minor, data stays;
11. switchover: a chosen replica becomes primary, `-rw` follows, it takes writes;
12. failover: delete the primary pod, a replica is promoted, data survives, three instances again;
13. scale up to four (a new streaming replica with the data) and back to three;
14. backup: a `Backup` through our plugin to our SeaweedFS completes;
15. point-in-time recovery: a new cluster restored to a moment between two writes has the first and not the second;
16. logical import (`bootstrap.initdb.import`, microservice, over TLS checked against the source's CA): a new cluster on the next major (17 into 18; on 18, into 18) has every row;
17. known gap (SA-10306), last because it leaves the cluster mid-upgrade: an in-place major upgrade (CNPG 1.26+, change `imageName`) 17 to 18 stops where CNPG copies the old installation. The case passes while that is so and fails when it is not. For 18 there is no newer major, and the case says so as a skip (shown, never counted as a pass).

Not done here: PostgreSQL pods as an arbitrary UID. On Kubernetes CNPG sets
the pod's UID itself (`postgresUID`, default 26, which the bootstrap case
checks); on OpenShift it leaves it to the SCC, and `hi/postgresql` then fails
`initdb` for lack of a passwd entry unless the namespace's UID range is 999
or 26 (SA-10153; `images/cloudnative-pg/smoke/deploy.sh` sets 999 there).
Also not repeated here: the Pooler (PgBouncer), which
`images/cloudnative-pg/functional/test.bats` already runs with Red Hat's
`hi/pgbouncer` on `hi/postgresql` 18.

### Results

CI, `stack (stacks/cnpg-redhat-postgres)`, GitHub-hosted `ubuntu-24.04`
(amd64), kind, our three images built from this branch. Run
<https://github.com/stakater/hardened-images/actions/runs/49152338669>
(job 151203206213), 2026-12-13, and the re-run with diagnostics, <https://github.com/stakater/hardened-images/actions/runs/49157100838> (job 151218864863): the same 15 of 15 on both majors, and the cause below.

| # | Case | 17 (17.11 -> 17.12) | 18 (18.6 -> 18.7) |
|---|---|---|---|
| 1 | control: API server reachable, internet not | pass | pass |
| 2 | control: broken operand never bootstraps | pass | pass |
| 3 | bootstrap, 3 instances by `initdb`, our bootstrap-controller, UID 26 | pass | pass |
| 4 | TLS, `verify-full` against the cluster's CA, write through `-rw` | pass | pass |
| 5 | control: certificate refused under another name | pass | pass |
| 6 | `-ro` reaches a replica with the row | pass | pass |
| 7 | streaming replication, row reaches both replicas | pass | pass |
| 8 | declarative role + `Database` with an extension | pass | pass |
| 9 | `pg_stat_statements` preloaded and recording | pass | pass |
| 10 | minor update (rolling) | pass | pass |
| 11 | switchover | pass | pass |
| 12 | failover (primary pod deleted) | pass | pass |
| 13 | scale 3 -> 4 -> 3 | pass | pass |
| 14 | backup through our plugin to our SeaweedFS | pass | pass |
| 15 | point-in-time recovery | pass | pass |
| 16 | logical import (`bootstrap.initdb.import`) into a new cluster | pass (17 into 18) | pass (18 into 18) |
| 17 | known gap (SA-10306): in-place major upgrade stops at CNPG's copy of the old installation | holds (the case passes) | not applicable: no newer major (shown as skip) |

Under restricted pod security, with no route to the internet: every case
above. **15 of 15 applicable features pass on both majors; the in-place
major upgrade fails** (first runs, when it was still written as a feature).
After the decision (2026-12-14) the stack is green with the import case and
the known-gap case:
<https://github.com/stakater/hardened-images/actions/runs/49250386633>
(job 151519062640), 2026-12-14: 17 cases on 17 pass, 16 pass and 1 visible
skip on 18.

Why the major upgrade fails: CNPG's upgrade job first runs a "prepare" init container in the **old**
image, which asks `pg_config` for the binary, library and share directories
and copies them aside for `pg_upgrade`
([`internal/cmd/manager/instance/upgrade/prepare/cmd.go`](https://github.com/cloudnative-pg/cloudnative-pg/blob/30cca36d32328a78dc96c51db966ce629d5b72db/internal/cmd/manager/instance/upgrade/prepare/cmd.go)).
`hi/postgresql` ships no `pg_config` (checked in 17 and 18). From the run:
`failed to get the "bindir" parameter from pg_config: exec: "pg_config":
executable file not found in $PATH`. The cluster stays in "Upgrading
Postgres major version" and the data stays on 17. The image keeps its
binaries in `/usr/bin` (also `/usr/sbin`) and its libraries in
`/usr/lib64/pgsql`, the same paths in both majors.

**`pg_config` alone would not be enough** (SA-10304). The copy takes the
whole bindir, and here that is `/usr/bin`, the system's own, which holds
files UID 26 cannot read: `chfn` and `chsh` (`-rws--x--x`, root) and
`unix_update` (`-rwx------`, root). Checked 2026-12-14 in
`hi/postgresql` 17.12 as UID 26: those three are the unreadable files in
`/usr/bin`. So in-place upgrades need Red Hat to ship `pg_config` and keep
PostgreSQL's binaries in a directory of their own (as PGDG packages do,
`/usr/pgsql-<major>/bin`), or CNPG to copy only what `pg_upgrade` needs.
Recorded as SA-10306; the stack's known-gap case watches it.

Two things found on the way, both fixed in the stack and worth knowing for
anyone running this pairing:

- With CNPG's default UID 26 the OS user is `postgres_fedora`, so
  `kubectl exec ... psql` (no `-U`) tries to log in as a role
  `postgres_fedora` and fails. Use `psql -U postgres`. CNPG itself is not
  affected.
- Our SeaweedFS exits when a Service named `s3` is in its namespace: weed
  reads `S3_PORT=tcp://...` (a Kubernetes service link) as its `s3.port`
  flag. The stack sets `enableServiceLinks: false` on its pod.

Locally (arm64 Mac, our amd64 operator under emulation, a machine at load
200+): the two controls and `initdb` with UID 26 passed; the rest timed out
because the emulated operator and plugin restarted. Not evidence either way.

## Recommendation

**Use Red Hat's `hi/postgresql` as CloudNativePG's operand, majors 17 and 18.
Do not build a factory PostgreSQL now.** Evidence: 15 of 15 applicable
features pass on both majors with our operator, our backup plugin and our S3
store, under restricted pod security with no internet. The image pulls
without a login, passes our line under grype (ADR-002 rev 13), and Red Hat
patches it. Admission rule 1(a) says the same: Red Hat ships it.

What that choice does not give, and what each would cost:

| Gap | Effect | Without a factory image | With a factory image |
|---|---|---|---|
| In-place major upgrade (no `pg_config`; `/usr/bin` not readable as UID 26) | `imageName` 17 -> 18 does not complete | a major moves by logical import into a new cluster (`bootstrap.initdb.import`), which SCO needs anyway to leave the community image (different distribution); ask Red Hat for `pg_config` and a bindir of its own (SA-10306, human step) | `pg_config` and PostgreSQL in its own bindir |
| PostgreSQL 16 or older | not available without a login | SCO moves its default to 17 or 18 (by import, as above) | build 16 too |
| pgvector, pgaudit, PostGIS | not in the image | nothing asks for them today | build them in (C, plus RPM dependencies for PostGIS) |
| OpenShift arbitrary UID | `initdb` needs a passwd entry | namespace UID range 999 or 26 (SA-10153) | nss_wrapper or a writable passwd |

A factory operand would be PostgreSQL built from source on UBI (C, with
`readline`, `openssl`, `icu`, `lz4`, `zstd`, `libxml2` from UBI RPMs; the
`rpm` fetcher or a base that has them), `pg_config` included, each major as
its own image, plus any extensions SCO asks for. It would carry a permanent
patching commitment, a licence sign-off (PostgreSQL License, not on our
list) and a C build the factory has never done. None of the gaps above needs
it today. **Build it only if** SCO must have 16 without a login, must upgrade
majors in place rather than by import, or a product asks for an extension
Red Hat does not ship. Each of those is a decision for the owner, with the
table above as its cost.

## Governing constraints

- ADR-002 rule 1(a): a Red Hat image we are entitled to ship, that passes our
  CVE gate (rev 13, grype for `hi/` images), means we do not build. Rule 1(a)
  holds for `hi/postgresql` 17 and 18; it does not settle 16, which Red Hat
  does not ship without a login.
- ADR-002 rule 5 / memory "SCO on vanilla Kubernetes": every SCO image must
  pull without a Red Hat login; `registry.redhat.io` images are out for SCO.
- ADR-010: "works" means a functional test with controls passed; this stack
  is that test for the pairing. Never say "works on OpenShift": nothing here
  ran on OpenShift.
- ADR-002 rule 7: no invention. The stack copies story E.1's harness and the
  plugin's own functional test.

## Prior art

CNPG's own end-to-end suite runs the same feature list (switchover, failover,
scaling, backup and PITR, major upgrade) against its community images
(<https://github.com/cloudnative-pg/cloudnative-pg/tree/main/tests/e2e>).
EDB and Red Hat do not publish such a suite for `hi/postgresql`. Story E.1
(`docs/planning/e1-stack-test.md`) for running our images together.

## Design (approved)

- `stacks/cnpg-redhat-postgres` stays, and runs in CI on every pull request
  that touches its images or `tools.env` (so on every Renovate bump of
  `hi/postgresql`): the operand is re-proven for each new minor and major.
- `tools.env` pins one `hi/postgresql` per major Red Hat ships without a
  login (`POSTGRESQL_IMAGE` the newest, `POSTGRESQL_OLDER_MAJOR_IMAGE` the
  one before), and the minor before each (`*_PREVIOUS_IMAGE`) as the start of
  the minor-update case. `renovate.json` bumps no pin to a new major
  (SA-10307) and leaves the previous minors alone. A new major is a decision:
  it becomes `POSTGRESQL_IMAGE`, the older major moves down, and the import
  and known-gap cases move with them.
- `approved/images.yaml`: the `postgresql` entry's purpose names SCO's
  CloudNativePG operand, majors 17 and 18; `approved/in-use/sco.yaml` gets
  the operand as its own entry (`ghcr.io/cloudnative-pg/postgresql:16` ->
  `hi/postgresql`, group `redhat`), with the move off 16 as SCO's change.
- Operand settings a product must use with this image, written where SCO
  reads them (its composition): `imageName` by digest with a tag that starts
  with the major (or an `ImageCatalog`); `postgresUID`/`postgresGID` left at
  26 (the image's `postgres_fedora` user) on Kubernetes; on OpenShift the
  namespace's UID range set to the image's user (SA-10153).
- Not changing: the operator image, the plugin, the per-image functional
  tests (they keep `POSTGRESQL_IMAGE`).

## Checks (red first)

The stack itself is the check: each case above is red until the feature works
on that major. Its controls show it can fail: no internet, a broken operand,
a certificate that does not match. The known-gap case is red the other way
round: it fails when in-place upgrades start to work. `make verify` lints `test.sh`; the stack
runs in CI (`images.yaml`, job `stack`) on every pull request that touches
`stacks/cnpg-redhat-postgres`, any of its three images, or `tools.env`.

## Human steps and outward-facing actions

- The owner decided the operand and approved this story (2026-12-14).
- Asking Red Hat to ship `pg_config` and PostgreSQL's binaries in their own
  directory (SA-10306) is a person's step.
- The SCO team changes the composition's `imageName` (and its default major);
  that is a change in SCO's repository, made by SCO's team.
- If a factory PostgreSQL is chosen: its licence (PostgreSQL License) needs
  sign-off (`docs/licences.md`), and admission rule 1 must be argued against
  `hi/postgresql`.

## Out of scope

- `registry.redhat.io` images (`rhel9/postgresql-*`): not pullable without a
  login, and out for SCO; not run.
- OpenShift: not run. The OpenShift UID constraint (SA-10153) stands.
- pgvector, pgaudit, PostGIS: not in Red Hat's image; nothing in SCO asks for
  them today.
- The barman-cloud sidecar is upstream's (story Y.1).

## Done means

- The stack passes in CI for majors 17 and 18 (every case, the import case
  included, and the known-gap case holding), with its run linked here.
- `approved/images.yaml` and `approved/in-use/sco.yaml` updated as above;
  `make verify` green.
- ⚠️ still open, each a follow-up of its own: OpenShift (P.2-style level 2
  run of this stack), PostgreSQL 16 for SCO (no Red Hat image without a
  login), and pgvector/pgaudit if a product asks.
