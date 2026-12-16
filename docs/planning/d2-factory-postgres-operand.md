# D.2 — a factory-built PostgreSQL operand for CloudNativePG

Story: `docs/roadmap.md` D.2 (👍 Approved by the owner 2026-12-15).
Driver: the owner, 2026-12-15 (Jira SA-10360): Red Hat's `hi/postgresql`
moves on Red Hat's agenda. It has no `pg_config` and keeps PostgreSQL in the
shared `/usr/bin`, which blocks CloudNativePG's in-place major upgrade
(SA-10304, SA-10306); it has no pgvector and no pgaudit; and major 16 needs a
Red Hat login. SCO sells databases, so the operand is part of the product.

**Status (2026-12-15):** the spike first stopped on two build tools UBI does
not carry, Bison and Flex (facts below). The owner then decided: (1) option
(a), both from their signed release tarballs through Hermeto's `generic`
fetcher, recorded as ADR-003 revision 13, decision 16, enforced by
check-image rule 29; (2) the PostgreSQL License is signed off (SA-10362,
`docs/licences.md`); (3) the story is approved. The design below is what was
built.

## Why (one paragraph)

Story D.1 proved our CloudNativePG runs `hi/postgresql` 17 and 18 for every
feature SCO uses, except one: an in-place major upgrade (change `imageName`
to the next major) stops at CNPG's first step, because the image has no
`pg_config` and its bindir is the system's `/usr/bin`. SCO's tenants will
also ask for pgvector (vector search) and pgaudit (audit logging), which
Red Hat's image does not ship, and Red Hat decides when either changes. A
factory-built operand puts that under our control: PostgreSQL in a directory
of its own with `pg_config`, the extensions SCO sells, on UBI, rebuilt from
source and gated like every other image.

## Facts (checked 2026-12-15)

### What CNPG's operand images are, upstream

`cloudnative-pg/postgres-containers` at `eddb05cd` (2026-12-14), `Dockerfile`
and `docker-bake.hcl` (`docs/references.md` §30):

- Debian (`trixie-slim`, `bookworm-slim`) plus PGDG's apt packages,
  `postgresql-<major>`, pinned by version; majors 15, 16, 17.12, 18.7, 19.0.
- Three targets: **minimal** (the server packages only), **standard**
  (+ `locales-all`, **pgaudit**, **pgvector**, pg-failover-slots for majors
  up to 18), **system** (+ Barman Cloud, deprecated now that backups go
  through the plugin).
- `PATH` gets `/usr/lib/postgresql/<major>/bin`: PostgreSQL's programs, each
  major in its own directory (Debian's layout).
- `usermod -u 26 postgres` and `USER 26`: CNPG's default `postgresUID`.
- No entrypoint: CNPG replaces it with its instance manager.
- One image per major and flavour, tagged `<major>-<flavour>-<distro>` and
  `<major>.<minor>-<flavour>-<distro>`; the tag starts with the major, which
  CNPG requires.

CNPG's "Container Image Requirements" (D.1 has the list at the commit our
operator pins): `initdb`, `postgres`, `pg_ctl`, `pg_controldata`,
`pg_basebackup` on the `PATH`; proper locales; optionally pgaudit and `du`.

CNPG's in-place upgrade
(`internal/cmd/manager/instance/upgrade/prepare/cmd.go` at our pinned
`30cca36d`): an init container in the **old** image runs `pg_config` for
`bindir`, `pkglibdir` and `sharedir`, `cp -a`s each to
`<dest>/<that path>` on the volume, and writes `<dest>/bindir.txt`; the new
image then runs `pg_upgrade` with that copy as the old bindir. So the old
image needs `pg_config`, and those three directories must hold PostgreSQL
only, readable by UID 26.

### How Red Hat builds PostgreSQL

CentOS Stream 9's `postgresql.spec` (Red Hat's own build) and Fedora's
`postgresql18.spec`: `Source0` is the release tarball from
`ftp.postgresql.org`; `BuildRequires: ... bison flex ... readline-devel`.
Those come from RHEL's full repositories.

### What UBI has (queried 2026-12-15)

All three UBI 9 repositories (`baseos`, `appstream`, `codeready-builder`)
from our pinned `UBI_IMAGE`, with `dnf repoquery`:

| Needed for | In UBI 9 | Not in UBI 9 |
|---|---|---|
| compile | gcc 11.5, make 4.3, perl 5.32 + perl-FindBin, pkgconf | **bison**, **flex** |
| libraries (devel + runtime) | openssl 3.5, libxml2 2.9.13, libxslt, lz4 1.9.3, libzstd 1.5.5, libicu 67.1, zlib 1.2.11, krb5, openldap, libuuid, libselinux, systemd, **libedit** 3.1 | **readline-devel** (readline itself is in baseos) |
| runtime | glibc-langpack-en | |
| tools that might bootstrap bison/flex | m4 1.4.19, autoconf **2.69**, automake 1.16.2, libtool, gettext | gperf, help2man, texinfo |

UBI 10 (`ubi10/ubi`, three repositories): no bison, no flex, no
readline-devel either.

- **readline is not a blocker.** PostgreSQL supports libedit
  (`--with-libedit-preferred`), which UBI has; `psql` keeps line editing,
  and CNPG does not use it interactively. A difference from PGDG and Red Hat,
  which use readline, stated in `image.yaml` when built.
- **Bison and Flex are the blocker.** PostgreSQL requires GNU Bison 2.3+ and
  Flex 2.5.35+: "Other lex and yacc programs cannot be used"
  (`doc/src/sgml/installation.sgml`). Since PostgreSQL 17 ("Remove
  distprep", commit 721856ff2) the release tarball no longer carries the
  generated parsers either: `postgresql-18.7.tar.bz2` has `gram.y` and
  `scan.l` and no `gram.c` or `scan.c` (checked). So no source, git or
  tarball, builds without both.
- **They cannot be built from a pinned git source** (ADR-003 13 (b)): flex's
  `INSTALL.md` says a build from git needs an existing flex (its own
  `tools/bootstrap-flex` downloads a release tarball, checked by hash and by
  the flex release key's signature); bison's `README-hacking.md` says a build
  from git needs Flex, the latest Autoconf (UBI has 2.69), gperf, help2man and
  Texinfo, and has "bootstrapping issues" of its own. Circular, and most of it
  is not in UBI.
- **No pinned toolchain image has them:** not `gcc:14-bookworm` (the C
  toolchain the factory uses), `rust`, `node`, nor Red Hat's
  `hi/postgresql:18.7-builder` (Hummingbird, no compiler at all).
- `scripts/check-image.sh` rule 27 accepts only UBI's own repository URLs in
  `rpms.lock.yaml`, so the `rpm` fetcher cannot bring them in as things stand.

## Decision (owner, 2026-12-15): option (a), licence signed off

1. **How Bison and Flex reach the build stage.** Both are build tools: they
   turn `gram.y` and `scan.l` into C, and nothing of them is shipped. Options:

   | Option | What it is | Rule it changes | Cost and risk |
   |---|---|---|---|
   | **(a) recommended** | Bison 3.8.2 and Flex 2.6.4 from their release tarballs (GNU's `ftp.gnu.org`, flex's GitHub release), through Hermeto's `generic` fetcher with sha256 pins, signatures checked against each project's release key, built with UBI's gcc and m4 in a tools stage | ADR-003 decision 4 (`generic` needs an ADR-level exception): a revision admitting signed release tarballs of a build tool that cannot be built from git | Two more pinned inputs to follow by hand. It is what flex's own `tools/bootstrap-flex` does, and what Red Hat does (its bison and flex RPMs are built from those tarballs) |
   | (b) | bison and flex RPMs from CentOS Stream 9 for the build stage only, through the `rpm` fetcher | ADR-003 decision 15 and rule 27 (UBI's repositories only) | Packages signed by CentOS, not Red Hat, in a build; Stream moves ahead of RHEL |
   | (c) | Ask Red Hat to carry bison and flex in UBI's CodeReady Builder | none | A person's request to Red Hat; no date |

2. **Licence sign-off.** PostgreSQL, pgvector and pgaudit are under the
   PostgreSQL License, "Ask first" in `docs/licences.md`. Flex's generated
   scanner is under flex's BSD-style licence; Bison's generated parser
   carries Bison's exception to the GPL, so neither licence reaches the
   image.
3. **Admission rule 1(a)** is argued against `hi/postgresql`: Red Hat's image
   exists, but cannot do an in-place major upgrade and lacks the extensions
   SCO sells (D.1's table). The owner's brief of 2026-12-15 is that argument;
   it is recorded in `image.yaml` when the images are written.

## Governing constraints

- ADR-002 rule 1: admission (above); rule 2: build from the pinned commit of
  `postgres/postgres`, never re-layer PGDG's or Red Hat's binaries.
- ADR-003 §3: the build runs with `--network=none`; decision 14: C as the
  main language, every source pinned; decision 15 and rule 27: UBI packages
  from `rpms.lock.yaml` only; decision 4: `generic` needs an exception (the
  decision above).
- ADR-004: the build stage and the runtime stage are both
  `ubi9/ubi-minimal` at the digest the other images use, so the binaries
  link against the very libraries they run with; the Containerfile `ARG`s are
  the source of truth.
- ADR-010: per-image functional test with a control; the stack is the
  feature test.
- CLAUDE.md: never say "works on OpenShift"; nothing here runs on OpenShift.

## Prior art

`docs/references.md` §30 (CloudNativePG's operand images and their
requirements, CNPG's upgrade copy, Red Hat's and Fedora's PostgreSQL builds,
PGDG's RHEL layout, flex's and bison's bootstrap instructions), §27 (UBI
packages from a lockfile), and ADR-003 decision 14 / `images/valkey` (a C
build from pinned sources).

## Design (once the decision is made)

### Images: one per major

`images/postgresql-17` and `images/postgresql-18`, each its own `image.yaml`
and Containerfile, as upstream publishes one image per major and as the
factory publishes one package per image. Why not one image with major tags:
`upstream.version`, the release counter and `test.version` are per image; a
major is a separate product line with its own end of life, and a CNPG cluster
pins one. A new major is a new directory (a decision, as SA-10307 already
has for `hi/postgresql`). Tags come from `upstream.version` (`18.7-<n>`), so
they start with the major as CNPG needs.

### Build tools (ADR-003 decision 16)

Bison 3.8.2 (GNU's release, from kernel.org's GNU mirror because `ftp.gnu.org` refused connections on 2026-12-15; signed by Akim Demaille,
`7DF84374B1EE1F9764BBE25D0DDCAA3278D5264E`) and Flex 2.6.4 (flex's GitHub
release, signed by Will Estes, `56C67868E93390AA1039AD1CE4B29C8D64885307`;
the version RHEL 9 and Fedora ship; the 2.7 line had three releases in the
week before, too new for a build tool). Tarball, signature and sha256 in
`artifacts.lock.yaml`; keys in `keys/`; both signatures checked by hand on
2026-12-15 and by `gpgv` in every build.

### Pins (newest on 2026-12-15)

| Source | Tag | Commit |
|---|---|---|
| `postgres/postgres` (17) | `REL_17_12` | `702b3dc86d35bcc08c8e23cffa3c4d9fe9d32c85` |
| `postgres/postgres` (18) | `REL_18_7` | `f5c41f6681c910b3f69951bf6fb97c6d74605d25` |
| `pgvector/pgvector` (both) | `v1.0.0` | `5ffa949c3f286ec8fe3b37ec4c17dd24d2522afc` |
| `pgaudit/pgaudit` (17) | `17.2` | `0ba8e31123ee511850c78ab678de7f7706ba79dd` |
| `pgaudit/pgaudit` (18) | `18.1` | `91b7db030d44c1b5585f851de1923eeec1b2d625` |

⚠️ Each tag's commit read with `git ls-remote` on 2026-12-15; that each
pgaudit tag supports its major (pgaudit branches per major) is from its
README, not built. `upstream.version` is `17.12` / `18.7`;
`upstream.tag` (new, optional) names the tag `REL_<major>_<minor>` for
`fetch-source.sh`, red-first in `tests/run.sh`.

### Layout: why CNPG's in-place upgrade works with it

- Prefix `/usr/pgsql-<major>`, as PGDG's RHEL packages: `bin/`, `lib/`
  (shared libraries and extension modules: PostgreSQL drops the
  `/postgresql` suffix when the prefix names it), `share/`, `include/`.
  `pg_config` reports exactly these; nothing of PostgreSQL is in `/usr/bin`.
- `PATH=/usr/pgsql-<major>/bin:$PATH`.
- CNPG's prepare step then copies `/usr/pgsql-17/{bin,lib,share}` (PostgreSQL
  only, all readable by UID 26) into the volume. In the 18 image the old
  binaries run from that copy, under another path. Two things make them run:
  PostgreSQL finds its `share` and `lib` relative to its own binary
  (relocatable installs); and a program that links `libpq` (`psql`,
  `pg_dump`; in 17 and 18 `pg_ctl` does not) must find the copied `lib/` too,
  so the build sets `rpathdir='$ORIGIN/../lib'` instead of the absolute
  `/usr/pgsql-17/lib`. Tried natively (arm64, UBI 9) on 2026-12-15: 17 and
  18 built this way, the 17 installation copied elsewhere and the original
  removed, `pg_upgrade` from 18 with the copy as the old bindir. The stack's
  upgrade case is the proof under CloudNativePG.
- Data checksums: PostgreSQL 18's `initdb` turns them on by default, and
  `pg_upgrade` refuses two clusters that differ. CloudNativePG handles it:
  its upgrade job reads the old cluster's `pg_controldata` and gives the new
  `initdb` `--no-data-checksums` when the old one has none
  (`internal/cmd/manager/instance/upgrade/execute/cmd.go`,
  `tryAddDataChecksums`, at our pinned `30cca36d`; read 2026-12-15). So a 17
  cluster made without checksums upgrades as it is, and stays without them;
  the stack's 17 cluster is made that way on purpose (CNPG's default).
- Both majors are built on the same base digest with the same
  `rpms.lock.yaml` packages, so the old binaries find the same system
  libraries (ICU 67 in particular) in the new image.

### Build (Containerfile, per major)

1. `tools` stage (`ubi9/ubi-minimal`, gcc and m4 from the lock): Bison and
   Flex from the source the decision allows, installed into `/opt/tools`,
   not shipped.
2. `build` stage (`ubi9/ubi-minimal`): `microdnf install` from the prefetched
   repositories (rule 27) of `gcc make` Perl (the interpreter and the
   modules PostgreSQL's build scripts use: `perl-lib`, `perl-FindBin`,
   `perl-Getopt-Long` and others) `pkgconf-pkg-config libedit-devel openssl-devel libxml2-devel
   libxslt-devel lz4-devel libzstd-devel libicu-devel zlib-devel
   libuuid-devel`; then
   `./configure --prefix=/usr/pgsql-<major> --with-libedit-preferred
   --with-openssl --with-icu --with-lz4 --with-zstd --with-libxml
   --with-libxslt --with-uuid=e2fs --without-llvm`, `make world-bin` (server,
   client programs and contrib, no documentation) with
   `rpathdir='$ORIGIN/../lib'`, `make install-world-bin`. No LLVM (JIT): UBI
   has LLVM, but it is optional, large, and nothing asks for it.
   pgvector: `make USE_PGXS=1 PG_CONFIG=... OPTFLAGS=""` (its default is
   `-march=native`, which would tie the image to the build machine's CPU);
   pgaudit: `make USE_PGXS=1 PG_CONFIG=...`; both installed into the same
   prefix. A check in the stage, as valkey's: every `NEEDED` library of every
   ELF file under the prefix is either PostgreSQL's own or in the runtime
   package list.
3. Runtime stage (`ubi9/ubi-minimal`): `microdnf install` from the lock of
   the runtime libraries only (`libedit openssl-libs libxml2 libxslt lz4-libs
   libzstd libicu zlib libuuid glibc-langpack-en`; most are already in the
   base), `COPY` the prefix, a `postgres` user and group with UID/GID 26 and
   home `/var/lib/postgresql` (appended to `/etc/passwd` and `/etc/group`:
   ubi-minimal has no `useradd`), `USER 26`,
   `ENTRYPOINT ["/usr/pgsql-<major>/bin/postgres"]` (CNPG replaces it).
   `/licenses`: PostgreSQL's `COPYRIGHT`, pgvector's and pgaudit's `LICENSE`.
4. `rpms.in.yaml`: UBI 9 baseos, appstream and codeready-builder; the
   packages above; `scripts/rpm-lock.sh` writes the lock.

`image.yaml`: `kind: container`, `upstream` (repo, version, commit,
`license: PostgreSQL`), `build.prefetch: '[]'` plus the lock, `extraSources`
for pgvector and pgaudit (`compiledIn: true`, purls `pkg:github/...`), and
Bison/Flex as the decision allows; `test.command: ["--version"]`,
`test.version.command: ["--version"]` (prints `postgres (PostgreSQL) 18.7`),
`test.badConfig: {command: ["--config-file=/nonexistent/postgresql.conf"],
message: "could not access the server configuration file"}`; deviations:
none (libedit instead of readline is a build option, stated in the
differences comment); `redhat.componentId: TODO`; `staging.visibility:
public` ("decided by the owner on 2026-12-15: a rebuild of
PostgreSQL-licensed software on UBI"); `consumers: [sco]`.

### Tests

- **Per image** (ADR-010): `smoke/deploy.sh` starts one pod under restricted
  pod security, `initdb` into an `emptyDir`, then `postgres`, Ready when
  `pg_isready` answers. `functional/test.sh`: `CREATE EXTENSION vector` and a
  nearest-neighbour query returns the expected row; `pgaudit` in
  `shared_preload_libraries` logs `AUDIT: SESSION` for a DDL statement and
  does not for a plain `SELECT` with `pgaudit.log = 'ddl'` (the control);
  `pg_stat_statements` records a query; `pg_config --bindir` is under
  `/usr/pgsql-<major>`. The do-nothing control (UBI minimal in its place)
  fails it.
- **Stack** `stacks/cnpg-factory-postgres` (`images`: cloudnative-pg,
  plugin-barman-cloud, seaweedfs, postgresql-17, postgresql-18): its
  `test.sh` is `stacks/cnpg-redhat-postgres/test.sh` with our images, and
  `test.bats` is D.1's, parameterised by one variable (`PG_OPERAND=factory`)
  rather than copied:
  - every D.1 case, unchanged;
  - the minor-update case is a visible skip (one minor per major is built
    from a checkout) until a published previous release exists to start from;
  - pgvector: `CREATE EXTENSION vector`, three rows, the nearest neighbour of
    a query vector is the expected row (and stays so through the import and
    the upgrade);
  - pgaudit: `pgaudit.log: ddl` in the Cluster's parameters, CNPG adds it to
    `shared_preload_libraries` and rolls the instances; a DDL statement shows
    in the log as `AUDIT: SESSION`;
  - **the in-place major upgrade 17 → 18 must pass**: change `imageName` to
    the 18 image; the cluster becomes healthy on 18, `server_version_num`
    says 18, every row and the vector data are there. This replaces D.1's
    known-gap case for this operand; D.1's stack keeps its own.
  - Image tags: `stack-test.sh` tags builds `:build`, which CNPG refuses (the
    tag must start with the major). `test.sh` re-tags them on the kind node
    (`<major>.<minor>`) before the cases run.

## Checks (red first)

- `tests/run.sh`: any change to `fetch-source.sh` (tag vs version) and the
  ADR-003 change for Bison/Flex (rule 27 or a new rule) start as failing
  cases.
- `make verify` (static rules on both images); the stack in CI is red until
  each case passes; the upgrade case is red today with `hi/postgresql` (D.1's
  run shows it) and must be green here.

## Human steps and outward-facing actions

- The owner: the Bison/Flex decision and its ADR-003 revision; the licence
  sign-off; approving this story.
- Partner Connect components for both images, if they go to Red Hat (leave
  `componentId` TODO).
- SCO's team: the composition's `imageName` (or an `ImageCatalog`), in SCO's
  repository.

## Extension: PostgreSQL 16 (owner, 2026-12-15)

16 is SCO's default major. The owner's route for existing clusters: our 16
first, then in-place upgrades between our images. An upgrade straight from the
community's image would run its Debian programs, from CNPG's copy, inside our
UBI image (⚠️ expected to fail on library versions, not tried).

- **Image:** `images/postgresql-16`, the 17 recipe with PostgreSQL 16.16,
  pgaudit 16.2 and pgvector 1.0.0 (its README: 15 and later); the same RPM and
  build tool locks.
- **Stack:** every case on 16, after 17 and 18 have finished. Its cluster of
  three upgrades 16 → 18, and a cluster of one 16 → 17.
- **Before a cluster swaps the community's 16 for ours** (SCO's runbook, in
  SCO's repository): it is a rolling restart, but glibc and ICU change under
  the data. `stacks/cnpg-community-swap/preflight.sql`, read-only, run in
  every database, lists what to deal with: what would break (an extension, a
  preloaded library or a locale ours lacks; a text range partition), the
  indexes to rebuild, and the extensions 17 removed. No line: nothing to do.
- **The swap is tested** by `stacks/cnpg-community-swap`, from the community's
  16 on Debian 11 (where its plain `16` tag stopped, at 16.15) and on
  Debian 13: a cluster of two with every extension the community offers rolls
  to ours, keeps every row, has the indexes preflight named rebuilt, and
  upgrades in place to 18. Preflight must name each problem beforehand; a
  database in `sv_SE.UTF-8` must fail to open, as it says: ours has only `C`
  and English locales, and such a database moves by logical import.
  Tried first in Docker on 2026-12-15, with the same result from both.
  **18 as well (owner, 2026-12-16):** the same cases from the community's 18
  (what SCO's NetBird database runs), ending in a failover instead of an
  upgrade; and `official.bats`, without CloudNativePG, from Docker's official
  18.2 (what MTO runs a copy of), whose databases are in `en_US.utf8`, so
  every text index is rebuilt.
  ⚠️ Not yet run on a real SCO cluster. Not covered by preflight: text
  ordered into check constraints or materialised views.

## Out of scope

- PostGIS (needs GEOS, PROJ, GDAL: not checked against UBI).
- OpenShift's arbitrary UID: `initdb` needs a passwd entry for the running
  UID (SA-10153 has the same gap for `hi/postgresql`).
- LLVM/JIT; pg-failover-slots (upstream's standard image has it up to 18;
  nothing asks for it).
- Barman Cloud in the image (backups go through the plugin).

## Done means

- The decision above is recorded (ADR-003 revision) and the licence signed
  off.
- Both images build offline in CI, pass both scanners' CVE gate and the
  preflight dry run, and their functional tests pass with the do-nothing
  control failing.
- `stacks/cnpg-factory-postgres` passes in CI on both majors, every D.1 case
  plus pgvector, pgaudit and the in-place upgrade 17 → 18.
- Image sizes compared with `hi/postgresql`; the patching cost (two images,
  two extensions, the base, the lock, the build tools) stated in this doc.
