# L.4 — Erlang and Elixir as an image's main language, starting with RabbitMQ

Story: `docs/roadmap.md` L.4 (👍 approved by the owner 2026-12-20: "add story
so, we can start on it"). Jira SA-10501, which blocks RabbitMQ's admission
(SA-10462). Driver: an agent stopped on SA-10462 because the factory cannot
build Erlang (`.claude/skills/add-image/SKILL.md`: "For any other language or
build system (Erlang/Elixir, ...), stop and say that a template and a Hermeto
fetcher check are needed"). This doc was first written 2026-12-20 as
`l4-erlang-rabbitmq.md`, and rewritten 2026-12-25 with the upstream facts
below read at the source. Facts are dated; ⚠️ marks what is not yet checked
and says what checks it.

## Why (one paragraph)

RabbitMQ is in the catalogue's backlog (SA-10462, admitted to the catalogue as
a product of its own by the owner on 2026-12-19, MPL-2.0 signed off on
2026-12-20). The factory has both RabbitMQ operators already
(`images/rabbitmq-cluster-operator`, `images/rabbitmq-messaging-topology-operator`),
and their smoke and functional tests run a broker from Red Hat's
`hi/rabbitmq` (`RABBITMQ_IMAGE` in `tools.env`), because ours does not exist.
Three things are missing: a way to build Erlang/OTP (UBI 9 ships no Erlang:
`dnf list --available 'erlang*'` in `ubi9/ubi` returned nothing, 2026-12-20);
a way to build Elixir, which RabbitMQ's command-line tools are written in; and
a way to supply an Erlang project's dependencies offline. Hermeto has no
fetcher for Hex, mix or rebar3 (decision 3 below). L.4 settles all three once,
for RabbitMQ and for later Erlang software.

## Governing constraints

- **ADR-002 rule 2 and CLAUDE.md invariant 1 (build from source at a pinned
  commit).** Erlang/OTP, Elixir and RabbitMQ are each pinned by tag and
  commit and compiled here. No `.beam` file from anyone else is shipped (the
  OTP bootstrap compiler question is decision 1 (c)).
- **ADR-003 decisions 2–4 (Hermeto, network off, typed fetchers only).** There
  is no typed fetcher for Erlang dependencies, so the plan needs an ADR-003
  decision of its own (decision 3 below), as Rust (13), C/C++ (14) and Java
  (18) did. `generic` is allowed only by such a decision (decision 4).
- **ADR-003 decision 15 and 16 (e) (UBI packages from a lock, also in build
  stages).** The C compiler, `openssl-devel`, `ncurses-devel`, `zlib-devel`,
  `make`, `perl`, `zip` and `rsync` come from `rpms.lock.yaml`, never from the
  network.
- **ADR-003 decision 16 (signed release tarball through `generic`).** The
  mechanism decision 3 reuses: `artifacts.lock.yaml`, a committed key and
  fingerprint, `gpgv` in the build. Decision 16 (c) says nothing of such a
  tarball ships; RabbitMQ's does, which is why decision 3 is a new decision.
- **ADR-004 (every input pinned by digest; the Containerfile `ARG` defaults
  are the single source of truth).** RabbitMQ's build and runtime base is the
  factory's Erlang image, pinned by digest.
- **ADR-008 (CVE gate, two scanners; revision 4, the compiled-in sources
  list).** Both scanners must see Erlang/OTP, the code OTP vendors, Elixir,
  and every Hex package compiled into RabbitMQ (decision 5).
- **ADR-010 (proving an image works).** Each new image has a functional test
  with a control, and fails against the do-nothing stand-in.
- **Q.1 gate 6 and `docs/licences.yaml` (rule 37).** Erlang/OTP and Elixir are
  Apache-2.0 (allowed). RabbitMQ is MPL-2.0: ask-first, signed off by the
  owner on SA-10462 (2026-12-20); the sign-off is recorded in
  `docs/licences/images/rabbitmq.yaml` (story DX.6 moved sign-offs there; the
  ticket's comment still names `docs/licences.yaml`).
- **CLAUDE.md invariant 5 (admission is deliberate).** `images/erlang` needs
  the owner's `admission.catalogue` decision (no product deploys Erlang by
  itself); an agent never writes one the owner has not decided (question 2).
- **CLAUDE.md, upstream contributions.** A patch to Hermeto would follow
  Hermeto's `AI_CONTRIBUTION_POLICY.md` (linked from its `CONTRIBUTING.md`,
  read 2026-12-25), and a person opens it. This plan proposes none.
- **CLAUDE.md, Testing.** Bash 3.2 and 5; one step, one script; a check that
  cannot run fails; a new rule starts as a failing case in `tests/run.sh`.

## Prior art

| Source | What it does | What we copy |
|---|---|---|
| RabbitMQ's own packaging, release v4.4.2: `rabbitmq-server-4.4.2-1.el8.src.rpm` (`rabbitmq-server.spec`) and `rabbitmq-server_4.4.2-1.debian.tar.xz` (`debian/rules`, `debian/control`) ✅ read 2026-12-25 | Both build from the release's source archive (`Source: .../rabbitmq-server-%{upstream_version}.tar.xz`), with `make dist manpages` (`env -u DEPS_DIR`), `BuildRequires: erlang, elixir, zip, rsync`; Debian's control lists the OTP applications needed (base, crypto, eldap, inets, mnesia, os_mon, parsetools, public-key, runtime-tools, ssl, syntax-tools, tools, xmerl, ..., `>= 1:27.0`, `<< 1:30.0`) | The source archive as the input; `make dist`; the install layout of the spec's `make install` and `install-bin`; the OTP range 27–29 |
| RabbitMQ's `deps/rabbitmq_cli/mix.exs` at v4.4.2 ✅ 2026-12-25 | "we have some Makefile code to put dependencies from Hex.pm in RabbitMQ source archive (the source archive must be self-contained and RabbitMQ must be buildable offline)"; the CLI's deps are `path:` deps into `DEPS_DIR`; `elixir: ">= 1.17.0 and < 1.21.0"` | That the archive is meant for offline builds; Elixir 1.20.x |
| Fedora `rpms/rabbitmq-server` and `rpms/erlang` (src.fedoraproject.org, rawhide) ✅ 2026-12-25 | RabbitMQ from the same archive (`_orig.tar.xz`), `make PROJECT_VERSION=... V=1`, built offline in Koji; Erlang from the git archive of the `OTP-<version>` tag, `--enable-shared-zlib` (the system zlib); some configurations go without wx, jinterface, debugger, et, megaco, observer, reltool, common_test | Erlang from the tag's tree; zlib from the system (UBI's) |
| Docker's official image, `docker-library/rabbitmq` `4.4/ubuntu/Dockerfile` (master) ✅ 2026-12-25 | OpenSSL 3.5.10 and OTP 29.2.1 built from source, `--enable-jit`, `--disable-hipe`, `--without-` common_test, debugger, dialyzer, diameter, edoc, erl_docgen, et, eunit, ftp, hipe, jinterface, megaco, observer, odbc, reltool, snmp, ssh, tftp, wx; removes `src`, `include`, `examples`; a `crypto:supports()`/`ssl:versions()` check; then RabbitMQ from the prebuilt `generic-unix` archive | The configure set (it is what RabbitMQ's users run), the crypto check. Not the prebuilt RabbitMQ: we build it |
| Red Hat's `hi/rabbitmq` (Project Hummingbird) ✅ labels read 2026-12-25 | RabbitMQ 4.4.2, user 65532, `ENTRYPOINT ["/usr/bin/rabbitmq-server"]`, ports 4369 5671 5672 25672, volume `/var/lib/rabbitmq`; no login (`registry.access.redhat.com`) | The runtime contract to compare with (parity); see question 1 |
| Erlang/OTP `OTP-29.2.1` (tag object `e36daf68`, commit `6c3c93a67d57d665c2fe204fcf587cb22eaf328f`, 2026-12-21) ✅ tree read 2026-12-25 | Commits its `configure` scripts and `otp_build`; vendors pcre2 10.48 (modified), zstd v1.5.7, zlib 1.3.2, asmjit, ryu, each with a machine-readable `vendor.info` (SPDX fields, purl); commits 262 `bootstrap/**/*.beam` (the bootstrap compiler); publishes `bom.spdx.json` and sigstore bundles per release | The tag's tree; `vendor.info` as the source of the compiled-in list (decision 5) |
| Elixir `v1.20.5` (commit `4a28692668bef879029291b7ff329a84a1f933bb`, 2026-10-29) ✅ 2026-12-25 | Builds with `make` on an installed Erlang; no `.beam` in its tree (two test fixtures only); supports OTP 27–29 (`compatibility-and-deprecations.md`) | The tag's tree, built in a stage |
| `images/postgresql-17` and `images/python-3-15` (PR #850) in this repository | C from source on UBI with locked RPMs; decision 16's signed tarball, `gpgv` in the build; a language runtime admitted as a catalogue image | The Containerfile shape and the admission precedent |

**What we add (no reference does it):** before the offline build, every byte
of RabbitMQ's source archive is checked against its origin: RabbitMQ's own
files against the pinned commit's tree, each bundled Hex package against
hex.pm at the checksum the archive's own lock records, each bundled git
dependency against its commit (decision 3 (c)). Distributions trust the
archive's signature alone. ⚠️ This is the risk ADR-002 rule 7 asks us to
name: the comparison's allowed differences are found in step 0, not known.

## Design

### Decisions

1. **Erlang/OTP is a factory image, `images/erlang`, built from its tag with
   the network off; it is RabbitMQ's toolchain and runtime base.**
   (a) *Why an image and not a stage of RabbitMQ's Containerfile:* the CI
   build job's limit is 60 minutes (`.github/workflows/build-certify.yaml`,
   job `build`, `timeout-minutes`; 240 only for `images/vector` and
   `images/valkey`, by name). OTP, Elixir and RabbitMQ in one job, plus the
   tests run twice and the stand-in, risk it (⚠️ timings: step 0). An image
   also lets an OTP security fix reach every Erlang image through one digest
   bump, and matches how the factory admits language runtimes (CPython,
   PR #850; OpenJDK, PRs #852 and #853). It is routine `/add-image` work
   (C, decisions 14–16), not new ADR ground.
   (b) *Build:* `upstream.repo: erlang/otp`, `version: OTP-29.2.1`, `commit:
   6c3c93a67d57d665c2fe204fcf587cb22eaf328f` (or the newest OTP 29 patch at
   the time). Build stage on UBI 9 with `gcc`, `gcc-c++` (asmjit, the JIT),
   `make`, `perl-interpreter`, `openssl-devel`, `ncurses-devel`,
   `zlib-devel` from `rpms.lock.yaml`. All available in UBI 9's repositories
   (✅ `dnf list --available` in `ubi9/ubi` at `UBI_IMAGE`'s digest,
   2026-12-25: openssl-devel 3.5.10-1.el9_9, the same OpenSSL Docker's image
   builds; ncurses-devel 6.2; zlib-devel 1.2.11; gcc 11.5.0; zip 3.0;
   rsync 3.2.7). `./configure --enable-jit --disable-hipe --disable-sctp
   --enable-shared-zlib` with Docker's `--without-` list above (so no ssh, no
   wx, no odbc), then `make` and `make install DESTDIR=` into a prefix the
   runtime stage copies. System zlib, as Fedora: UBI patches it, and the
   scanners see it as an RPM. `ERL_TOP` set, `--network=none`, no Hermeto
   (`build.prefetch: '[]'`, decision 14). ⚠️ That the committed `configure`
   needs no `otp_build autoconf` at this tag: step 0.
   (c) *The bootstrap compiler.* OTP's tree commits `bootstrap/` (262 `.beam`
   files): a prebuilt Erlang compiler that compiles the compiler. Every
   distribution builds with it (Fedora builds from the tag's archive). The
   build compiles OTP's compiler from source with it, then every shipped
   module with that new compiler; nothing under `bootstrap/` is installed. A
   check in the Containerfile fails if any installed `.beam` is
   byte-identical to one in `bootstrap/` (⚠️ that this holds: step 0). This
   is the same trust as the Go and Rust toolchain images (upstream's
   binaries, used to build, not shipped), and is recorded in `image.yaml`.
   The owner confirms it (question 3).
   (d) *Runtime:* UBI 9 minimal, `openssl-libs`, `ncurses-libs` and `zlib`
   from the base (✅ present in `ubi9/ubi`; ⚠️ check in `ubi9/ubi-minimal`),
   OTP under `/usr/local/lib/erlang` with `erl`, `erlc`, `escript` on `PATH`.
   `include/` is kept (RabbitMQ's build compiles against it); `src/` and
   `examples/` are removed, as Docker's image does. Numeric non-root user.
   (e) *Tests:* the crypto check Docker's image runs (`crypto:supports()`,
   `ssl:versions()`); functional: an Erlang node in the pod serves TLS (an
   `ssl:listen` with a key from a Secret), a client pod connects and gets an
   answer the node computed; controls: a node started with the wrong cookie
   is refused, and the stand-in has no `erl`.
2. **Elixir is an extra source of the image that needs it, built in a stage,
   compiled in, and not an image of its own.** RabbitMQ needs Elixir only to
   build its CLI (`rabbitmqctl` and friends are escripts). `build.extraSources`
   entry `elixir-lang/elixir` `v1.20.5` at
   `4a28692668bef879029291b7ff329a84a1f933bb`, built with `make` in a stage
   `FROM` the Erlang image, with the network off; the build stage puts its
   `bin/` on `PATH` and sets `MIX_ENV=prod`, `HEX_OFFLINE=1`. It is
   `compiledIn: true` with `purl: pkg:github/elixir-lang/elixir@v1.20.5` and
   `cpe: cpe:2.3:a:elixir-lang:elixir:1.20.5:*:*:*:*:*:*:*` (⚠️ NVD's CPE
   name: check), because the escripts embed Elixir's standard library (⚠️
   `unzip -l` of the built escript: step 0). An `images/elixir` waits until a
   product deploys an Elixir application (out of scope).
3. **RabbitMQ's main source is upstream's signed source archive, checked
   against the pinned commit and against each dependency's origin. No Hex
   fetcher, no patched Hermeto.** (ADR-003 decision 20, a new decision.)
   (a) *Why not Hermeto.* Hermeto 0.66.0 (2026-12-15, the newest release) and
   its `main` on 2026-12-25 have no Hex, mix or rebar3 fetcher: its
   `hermeto/core/package_managers/` holds `bundler`, `cargo`, `generic`,
   `gomod`, `javascript`, `maven`, `python`, `rpm`; its `docs/` and
   `docs/design/` have nothing on Erlang; no issue or pull request names Hex,
   Erlang, Elixir, mix or rebar (GitHub search, 2026-12-25). A fetcher would
   be a whole new package manager in our patched Hermeto (decision 12) and,
   per Hermeto's own design rules ("Always use fully resolved lockfiles"),
   would read `mix.lock` or `rebar.lock`. RabbitMQ has neither: it builds
   with erlang.mk, and its git tree pins only its direct Hex dependencies,
   by version and without checksums (`rabbitmq-components.mk`, e.g.
   `dep_ranch = hex 2.5.0`); transitive ones (aten, seshat, horus, enough,
   ...) come from each dependency's own build files. Its only complete lock
   is `lock.mk`, which erlang.mk writes into the source archive and which is
   not committed. So a Hex fetcher would not serve RabbitMQ without a
   lockfile format Hermeto would not take upstream.
   (b) *What the archive is.* `rabbitmq-server-4.4.2.tar.xz` (3,739,852
   bytes, sha256 `aea17011c22c2bcb09266c7ac9295ac1c0a35ceebb947d9649f13addcb8d5d64`)
   with `.asc`. ✅ 2026-12-25: `gpg --verify` with RabbitMQ's release key
   (`rabbitmq/signing-keys` release 3.0, `rabbitmq-release-signing-key.asc`)
   reports a good signature by `0A9AF2115F4687BD29803A206B73A36E6026DFCA`.
   It holds no `.beam`, `.ez`, `.so` or `.o` file (8 minified JavaScript
   files of the management UI, all also in the git tree). Compared with the
   tag's tree (commit `9ece0b3d054e805f36f769de1b0412b94cdc7244`): every
   RabbitMQ file is identical; it lacks tests, `.github`, `packaging/` and
   the test-helper deps; it adds `lock.mk`, `git-revisions.txt`, the
   `LICENSE-*` texts of bundled code, a regenerated `LICENSE` and
   `plugins.mk` (the tier-1 plugin list), and 30 third-party dependencies
   under `deps/`. `lock.mk` lists 31 entries: Hex packages by version and
   sha256, and four git ones by commit (osiris, syslog, elvis_mk, hex_core).
   ✅ For `ranch` 2.5.0: `lock.mk`'s checksum is the sha256 of
   `https://repo.hex.pm/tarballs/ranch-2.5.0.tar`, and `deps/ranch` equals
   that package's `contents.tar.gz` except `ebin/ranch.app{,up}` (absent),
   `hex_metadata.config` (equal to the package's `metadata.config`) and one
   `Makefile` line erlang.mk rewrites (`include erlang.mk` →
   `include $(if $(ERLANG_MK_FILENAME),...)`). The other 29: step 0.
   (c) *How it is fetched and checked.* `image.yaml` keeps `upstream.version`
   and `upstream.commit` (decision 1 of ADR-003 is unchanged: the tag is
   cloned and checked as today) and adds:
   ```yaml
   upstream:
     sourceDist:                       # ADR-003 decision 20, rule 42
       file: rabbitmq-server-4.4.2.tar.xz
       key: keys/rabbitmq-release.asc   # committed, as decision 16
       fingerprint: 0A9AF2115F4687BD29803A206B73A36E6026DFCA
       lock: lock.mk                    # erlang.mk's lock inside the archive
       generated:                       # files the archive may add or change, each with why
         - {path: lock.mk, reason: erlang.mk's dependency lock, written by make source-dist}
         - {path: git-revisions.txt, reason: ...}
         - {path: plugins.mk, reason: the release pipeline's tier-1 plugin list}
         - {path: LICENSE, reason: ...}
         - {path: 'LICENSE-*', reason: licence texts of bundled code}
   build:
     prefetch: '[]'
   ```
   The archive and its `.asc` are in `images/rabbitmq/artifacts.lock.yaml`
   (sha256, the release URL), prefetched by Hermeto's `generic` fetcher
   exactly as decision 16 does (`scripts/prefetch.sh` already adds it).
   A new script, `scripts/check-source-dist.sh <image dir> <checkout>
   <prefetched archive>`, runs in `scripts/build-image.sh` after the prefetch
   and before the offline build. It is networked only to download the Hex
   packages it compares against; nothing it downloads enters the build. It
   fails unless: the signature verifies with the committed key and the
   signer is the declared fingerprint (`gpgv` in an image pinned in
   `tools.env`, never a host tool); every file of the archive outside `deps/<a
   lock.mk entry>/` is byte-identical to the commit's tree, or is a
   `generated` path; every `generated` path exists (a stale declaration
   fails); every directory under `deps/` is in the commit's tree or in
   `lock.mk`, and every `lock.mk` entry has its directory; for each Hex
   entry, the downloaded package's sha256 equals `lock.mk`'s checksum and its
   contents equal the directory, apart from the differences step 0 finds and
   the script names one by one (expected: `ebin/*.app`, `ebin/*.appup`,
   `hex_metadata.config` = `metadata.config`, erlang.mk's `include` line);
   for each git entry, the directory equals the commit's tree under the same
   rules. It writes what it compared to the evidence (`check-source-dist.txt`).
   **As built (step 3, 2026-12-26):** rather than name erlang.mk's changes one
   by one, the script has the archive's own `erlang.mk` fetch every lock entry
   again (from the checked Hex packages and the git commits, in a pinned
   Elixir image) and compares byte for byte. On RabbitMQ 4.4.2 every file of
   the 30 lock directories matched; erlang.mk's result had only `.git*`,
   `test/`, `doc/` and `Makefile.bak` more, which upstream's source-dist rsync
   leaves out. Those four are the only allowed differences (ADR-003 decision
   20 (c)).
   (d) *The build.* The Containerfile's build stage runs `gpgv` on the
   archive again (offline, decision 16 (b), so the build itself refuses an
   unsigned archive), unpacks it, and runs upstream's packaging commands:
   `env -u DEPS_DIR make dist PROJECT_VERSION=4.4.2 V=1`, then
   `make install install-bin PREFIX=/usr RMQ_ROOTDIR=/usr/lib/rabbitmq
   DESTDIR=/out` (the RPM spec's), with `--network=none`. ⚠️ That `make dist`
   runs offline in a UBI stage, that mix asks for no Hex archive
   (`deps/rabbitmq_cli/Makefile` mentions writing `y` to install Hex), and
   which OTP applications it needs (Debian also lists `edoc`, `eunit`,
   `erl-docgen`; Docker's runtime drops them): step 0. If mix needs Hex, Hex
   itself is built from its pinned source (`hexpm/hex`, Apache-2.0) as an
   extra source (decision 13 (b)), never downloaded.
   (e) *What rule 29 changes.* Decision 16 (c) forbids the shipped stage
   from copying from a stage that reads `deps/generic`. It now allows it for
   the stage that unpacks the declared `upstream.sourceDist` archive, and for
   nothing else; build tools from tarballs still never ship.
   (f) *Not chosen.* (i) A Hex fetcher in our patched Hermeto: see (a);
   offered later for `mix.lock`/`rebar.lock` projects (SA-10826, out of
   scope). (ii) The tag's tree plus Hex tarballs through `generic` with an
   `artifacts.lock.yaml` generated from `lock.mk`, filling erlang.mk's Hex
   cache (`CACHE_DIR/hex/`, which erlang.mk checks against `lock.mk`'s
   checksums): the same bytes as (c), but a build layout no distribution
   uses, and erlang.mk's offline cache path is not something upstream
   documents. (iii) The prebuilt `generic-unix` archive, as Docker's image:
   someone else's binaries (ADR-002 rule 2).
4. **RabbitMQ's image.** `images/rabbitmq` through `/add-image`, with the
   decision 3 pattern. Build stage and runtime base: the factory's Erlang
   image by digest (`ARG` defaults, ADR-004), plus `make`, `zip`, `rsync`,
   `xz` from `rpms.lock.yaml` in the build stage. ⚠️ That needs
   `check-image.sh` rule 27's "runtime base is a UBI image" to accept a
   factory image built on UBI; story Y.1 decision 6 needs the same change
   for Python. Whichever lands first makes it, the other reuses it. Runtime:
   the installed tree, `RABBITMQ_*` directories under a writable volume
   (`/var/lib/rabbitmq`, as Red Hat's), numeric user, runs as an arbitrary
   UID with a read-only root (the cookie file and `enabled_plugins` under
   the volume; ⚠️ the Erlang cookie's permission check under an arbitrary
   UID: step 0). Every tier-1 plugin built, as `make dist` does. Parity
   against `docker.io/library/rabbitmq:4.4.2` (`upstream.image`), with
   `hi/rabbitmq` noted. Smoke: `rabbitmq-diagnostics -q ping` and the
   management port's `/api/health/checks/alarms`. Functional: publish a
   message to a queue over AMQP 0-9-1 from a client pod and consume it back
   (the client is the `perf-test` image or a client of ours, chosen in
   step 4); controls: a queue nobody published to returns nothing, and wrong
   credentials are refused; the stand-in fails. Charts: the two operators
   deploy it (`charts`/`chartsWaiver` decided in step 4). After it
   publishes, `RABBITMQ_IMAGE` in `tools.env` moves from Red Hat's
   `hi/rabbitmq` to ours, in its own pull request, so both operators' tests
   run our broker (the operators' stack, `stacks/`, if they must be tested
   together; decided then).
5. **The CVE gate sees Erlang, OTP's vendored C, Elixir and every Hex
   package, from upstream's own manifests, not from a hand list.** Neither
   scanner reads a package list out of a `.beam` file. What they read today
   (✅ source read 2026-12-25 on each project's default branch, not at the
   versions `tools.env` pins, syft 1.57.2 and trivy 0.76.2): syft has an
   `erlang-otp-application-cataloger` (`**/*.app`), a `rebar.lock` cataloger
   and a `mix.lock` cataloger; trivy's language analyzers include `elixir`
   (`mix.lock`) and no Erlang.
   RabbitMQ ships `.app` files and no lock. So the compiled-in sources list
   (ADR-008 revision 4, `scripts/sources-sbom.sh`), which both scanners scan,
   gains three inputs, each read from the pinned source:
   (a) the main source itself: `upstream.purl` and `upstream.cpe` in
   `image.yaml` (for OTP `pkg:github/erlang/otp@OTP-29.2.1` and
   `cpe:2.3:a:erlang:erlang\/otp:29.2.1`; for RabbitMQ
   `cpe:2.3:a:vmware:rabbitmq:4.4.2` or the vendor NVD uses now, ⚠️ check
   NVD's CPE dictionary for both). This is the gap SA-10699 names for Redis
   and PostgreSQL; L.4 builds it for every image.
   (b) `vendor.info` files: for an image that declares
   `build.sourcesSbom.vendorInfo: [<path>, ...]`, every `vendor.info` the build
   compiles in (OTP: `erts/emulator/{pcre,zstd,asmjit,ryu}`; not `zlib`,
   which comes from UBI by decision 1 (b)) becomes an entry with its own
   `name`, `versionInfo`, `purl` and licence. That is the mechanism SA-10170
   asks for (code vendored in upstream's tree), for the one upstream that
   publishes a machine-readable list; SA-10170's hand-written `sbom.vendored`
   stays its own work.
   (c) `lock.mk`: for an image with `upstream.sourceDist.lock`, every Hex
   entry becomes `pkg:hex/<name>@<version>` and every git entry
   `pkg:github/<owner>/<repo>@<commit>`.
   ⚠️ Which of these purls and CPEs each scanner matches to advisories is
   not known: grype's matching of `pkg:hex` and `pkg:otp`, trivy's of
   `pkg:hex` in an SPDX file. `make test-gate` gains an Erlang case (checks
   below) that must fail the gate for a known-vulnerable Hex package and for
   a known-vulnerable OTP version, with each scanner alone. If one scanner
   matches neither, the plan stops and says so: the gate is two scanners
   (ADR-008), and one blind scanner is a finding for the owner, not a pass.
6. **Licences.** `upstream.license: Apache-2.0` for Erlang (`LICENSE.txt` at
   OTP-29.2.1, read 2026-12-25; OTP's `bom.spdx.json` also names
   `Apache-2.0 OR LGPL-2.1-or-later` for some applications, a choice, and
   `LicenseRef-scancode-wxwindows-free-doc-3` and `SGI-B-2.0` for wx and
   OpenGL sources, which are not built). `MPL-2.0` for RabbitMQ (`LICENSE`
   at v4.4.2: "RabbitMQ server and its tier 1 (core) plugins source code is
   licensed under the MPL 2.0"; some OCF files Apache-2.0; the archive's
   `LICENSE` adds MIT, BSD, ISC and Apache-2.0 texts for bundled code). The
   source-licence gate (`scripts/check-source-licence.sh`) scans the
   unpacked archive, `deps/` included, not just the tag's tree. ⚠️ What
   trivy reports for OTP's tree (wx docs, LGPL choices) and for the archive:
   step 0; anything in `never` stops the image, and `licenseChoice` (Q.2) is
   used if OTP's dual licences need it.
7. **Order of work, one pull request each** (below), with the ADR revision
   accepted before the first implementing change merges (ADR-001).

```mermaid
flowchart LR
  T[tag + commit<br/>fetch-source.sh] --> L[licence gate<br/>tag tree]
  A[signed source archive<br/>artifacts.lock.yaml, generic] --> C[check-source-dist.sh<br/>signature, tree = commit,<br/>deps = hex.pm / git]
  T --> C
  H[(repo.hex.pm<br/>compare only)] -.-> C
  C --> L2[licence gate<br/>archive incl. deps/]
  L2 --> B[offline build<br/>gpgv again, make dist]
  E[images/erlang<br/>by digest] --> B
  X[Elixir extra source] --> B
  B --> S[sources SBOM: OTP, vendor.info,<br/>Elixir, lock.mk] --> G[CVE gate<br/>trivy + grype]
```

### Steps, in order

0. **Spike (nothing merges; results written back here).** On a branch, with a
   draft pull request so CI's runners give the timings:
   1. `images/erlang` built as decision 1 describes, offline; record the
      build time on CI's runner, the image size, whether `configure` needs
      regenerating, the bootstrap check of 1 (c), and what trivy and grype
      report on it (and syft's OTP cataloger's packages).
   2. Elixir built from its tag in a stage `FROM` it, offline; time.
   3. RabbitMQ's archive: `check-source-dist.sh` by hand over all 31
      `lock.mk` entries; record every difference class. Then `make dist`
      offline in a UBI stage; record what it tried to reach (run once with
      the network on and `strace -f -e trace=connect` or a logging proxy,
      then with it off), which OTP applications it loads, whether mix wants
      Hex, and the time.
   4. Both scanners on the result with a hand-written sources SBOM of
      decision 5; record which entries each matched, against a known CVE.
   5. trivy's licence scan of OTP's tree and of the archive.
   6. Decide, with numbers: whether OTP fits the 60-minute job (else raise it
      by name, ADR-003 13 (d)); the runtime's OTP application list; the
      allowed differences of 3 (c).
   Stop and write to the owner if: the archive does not build offline;
   any bundled dependency differs from its origin beyond mechanical
   erlang.mk changes; a scanner matches none of the Erlang entries.
1. **ADR-003 revision 19, decision 20** (revision 17 is story B.1's, PR #855; revision 18 and decision 19 are story Y.1's, PR #873; numbers are fixed at merge) (Erlang and Elixir; a signed source
   archive as a main source, checked against the commit and against each
   dependency's origin; rule 29's change), **ADR-008 revision** (the three
   sources-SBOM inputs of decision 5), and `docs/references.md` §37 (the
   prior art table above). Archive the previous revisions
   (`docs/adr/archive/`). Docs only; accepted by review.
2. **`images/erlang`** (Jira SA-10827) through `/add-image` (C, decisions 14–16):
   `rpms.in.yaml`, `rpms.lock.yaml` (`scripts/rpm-lock.sh`), Containerfile,
   functional test, `upstream.purl`/`cpe` and `build.sourcesSbom.vendorInfo`
   once step 3 has landed (or a ⚠️ in `image.yaml` naming the gap until it
   has). Needs the owner's `admission.catalogue` (question 2).
3. **The pipeline:** red first, then `scripts/check-source-dist.sh`, the
   `upstream.sourceDist` rule (called 42 here: after B.1's 40 and Y.1's 41,
   which both claim 40 today; take the next free one at merge), rule 29's change,
   `build-image.sh`'s new step, `check-source-licence.sh` over the archive,
   `sources-sbom.sh`'s three inputs (rule 42 here, likewise), `make test-gate`'s Erlang case.
   Swept over every image by Q.1 gate 1 (the changed checks must lose no
   finding).
4. **`images/rabbitmq`** through `/add-image` with the step 3 pattern; the
   licence file `docs/licences/images/rabbitmq.yaml` with the owner's
   sign-off of 2026-12-20; `/add-image`'s skill names RabbitMQ as the
   Erlang precedent and drops "Erlang/Elixir" from its stop list.
5. **The operators' fixture:** `RABBITMQ_IMAGE` in `tools.env` to our
   published digest (its own pull request, after step 4 publishes).

### Not changing

- ADR-003 decision 1: the tag is still cloned and checked against the commit;
  the archive is checked against that tree, never trusted instead of it.
- No Hermeto patch; `tools/hermeto/` is untouched.
- No `generic` download that is not a signed archive or decision 16's tool.
- No FIPS mode (`--enable-fips` is not used; the factory claims no FIPS).
- Other images, other languages; Elixir is not an image.

## Step 0 results (2026-12-25)

These were measured locally: arm64, native, 10 cores, a loaded machine. CI's x86_64 timings come from step 2's and step 4's pull requests. Each build stage ran with `RUN --network=none`. UBI packages came from UBI's repositories in an earlier, networked stage (the spike's stand-in for `rpms.lock.yaml`).

1. **Erlang/OTP 29.2.1 builds offline from the tag's tree.** ✅
   - The committed `configure` works; no `otp_build autoconf` is needed.
   - Times: configure 20 s, `make -j10` about 150 s, install 4 s. The install is 117 MB before `src/` and `examples/` are removed.
   - `crypto:supports()` lists the full set (with ML-KEM and ML-DSA) on UBI's OpenSSL 3.5.10.
   - Two changes to decision 1 (b):
     - `perl-interpreter` alone is not enough. `erts/emulator/utils/make_compiler_flags` needs `File::Copy`; the lock takes UBI's split Perl modules, settled by `rpm-lock.sh` in step 2.
     - **eunit is kept.** RabbitMQ's `stdout_formatter` includes `eunit/include/eunit.hrl`, so an OTP built `--without-eunit` cannot build RabbitMQ. Debian lists eunit too.
   - Bootstrap check (1 (c)): **0 of 641 installed `.beam` files are byte-identical to the 262 committed `bootstrap/` files.** But 142 are identical to files the build writes into `bootstrap/` itself (the secondary bootstrap of asn1, parsetools, public_key, runtime_tools, sasl, syntax_tools and xmerl, compiled from source during the build). So the check must hash the committed files before `make`, never `bootstrap/` after it.
2. **Elixir v1.20.5 builds offline** in a stage from that OTP: 41 s. ✅
3. **RabbitMQ 4.4.2's archive.** ✅
   - **All 27 Hex entries of `lock.mk` have the sha256 of their `repo.hex.pm` tarball.** Each difference between a package's `contents.tar.gz` and its `deps/` directory falls into one class, all erlang.mk's:
     - `ebin/` removed (ranch, cowlib, cowboy, gun);
     - cowboy's `doc/` removed;
     - `hex_metadata.config` added, equal to the package's `metadata.config` (all 27);
     - a `Makefile` added, the one erlang.mk's autopatch generates for a rebar package (23);
     - erlang.mk's `include` line rewritten (ranch, cowlib, cowboy, gun);
     - the `Code.compiler_options(on_undefined_variable: :warn)` block erlang.mk's sed inserts into `mix.exs` (`erlang.mk:2360`; csv, jose);
     - `.app.src` rewritten (recon, redbug, observer_cli, cuttlefish, gen_batch_server, aten, base64url). Each is **equal as Erlang terms** once `modules` and an empty `registered` are ignored, checked with `file:consult` in the built OTP.
   - The three git entries (osiris, syslog, elvis_mk) equal their commit's tree apart from the same classes, with `test/`, `.github/` and `.gitignore` removed. syslog's and osiris's `.app.src` are rewritten, and are term-equal.
   - **`hex_core` is in `lock.mk` but not under `deps/`.** It is erlang.mk's own Hex client, needed only to download, so the check names it as the one lock entry that may be absent.
   - Outside `deps/`, the archive differs from the tag's tree only in `LICENSE`, `LICENSE-APACHE2`, the added `LICENSE-*` texts, `plugins.mk`, `lock.mk` and `git-revisions.txt`, plus the removals (tests, `.github`, `packaging/`).
   - **`make dist` and `make install install-bin` ran with the network off**: 216 s and 21 s, 82 plugins, 40 MB installed. mix asked for no Hex. One change: erlang.mk zips the escripts with `7z` by default, which UBI lacks, so the build sets `ESCRIPT_ZIP="zip -q -r -9"`. The escripts embed Elixir's `ebin` (`deps/rabbitmq_cli/Makefile` line 65), so Elixir is `compiledIn` (decision 2).
   - Not done: an `strace` of a networked run. The offline run passing is the evidence that nothing is fetched.
4. **Scanners** (trivy 0.76.2 and grype v0.122.1, a hand-written SPDX list):
   - Hex packages by `pkg:hex` purl: both scanners. trivy reported cowboy 2.0.0 HIGH CVE-2026-8466, hackney 1.20.0 HIGH CVE-2026-47071 and plug 1.3.0 HIGH CVE-2017-1000052; grype reported GHSA-jfc2-q6qh-g5x8, GHSA-gp9c-pm5m-5cxr and GHSA-5v4m-c73v-c7gq.
   - Erlang/OTP by the CPE `erlang:erlang\/otp`: grype only (27.3.2: CVE-2025-32433 CRITICAL, and about 40 more). RabbitMQ by `vmware:rabbitmq`: grype only (a `broadcom:rabbitmq_server` CPE matched nothing). Elixir by `elixir-lang:elixir`: grype only.
   - **trivy matched none of the OTP or RabbitMQ entries**, by any purl tried (`pkg:github`, `pkg:otp`, `pkg:hex/otp`, `pkg:hex/erlang`, `pkg:hex/ssh`, `pkg:generic`, `pkg:hex/rabbit`, `pkg:hex/rabbitmq_server`), and it reads no CPE.
   - OTP 29.2.1, RabbitMQ 4.4.2, pcre2 10.48 and zstd 1.5.7 had no findings in grype.
   - Stop rule: trivy does match the Hex entries, so it is not blind to every Erlang entry. But for OTP, RabbitMQ and Elixir the gate rests on grype alone. This is recorded in ADR-008 rev 6 and raised to the owner as SA-10845. The `make test-gate` Erlang case therefore expects the OTP case to fail by grype and checks that trivy still reports nothing for it (a canary).
5. **Licences** (`check-source-licence.sh`): OTP's tree carries Apache-2.0 (1,316 files), BSD-3-Clause, Zlib, MIT, BSD-2-Clause, W3C, Unlicense, Unicode-DFS-2016 and SGI-B-2.0 (the wx/OpenGL source, not built). No LGPL was found, so no `licenseChoice` is needed. The archive carries MPL-2.0, MIT, Apache-2.0, ISC, BSD-3-Clause and BSD-2-Clause. Both have nothing in `never`.
6. **Decisions with numbers:**
   - OTP, Elixir and RabbitMQ together took about 7 minutes of build here. Even at 4× on CI, that is far under the 60-minute job, so no `timeout-minutes` change is needed. The image split stays, by the owner's decision (`images/erlang` is a catalogue image).
   - The runtime's OTP application list is Docker's `--without-` set minus eunit.
   - The allowed differences of 3 (c) are the classes in 3 above, each named in `check-source-dist.sh`. The generated `Makefile` is checked by generating it again with erlang.mk's autopatch, not just allowed.

**Owner decisions of 2026-12-25** (on SA-10462, SA-10501 and SA-10827), answering the open questions below:
1. Build our own RabbitMQ (`admission.redHat`).
2. RabbitMQ in the catalogue as a product of its own (`admission.catalogue`, `consumers: []`), and `images/erlang` a catalogue image.
3. The bootstrap compiler is accepted.
4. Erlang trimmed like Docker's image.
5. The signed archive is checked by `scripts/check-source-dist.sh`, not a Hex fetcher.

## Checks (red first)

Static and unit, in `tests/run.sh`, each written failing before its code:

- **`check-source-dist.sh`** (fixtures under `tests/fixtures/source-dist/`: a
  tiny "archive" tree, a checkout, two fake Hex packages, a throwaway key
  pair as `tests/fixtures/generic/keys/` already has, and a Hex download
  stubbed by a local directory so the tests run offline): fails on a bad
  signature; on a good signature by a key whose fingerprint is not the
  declared one; on an archive sha256 that is not the lock's; on a RabbitMQ
  file that differs from the commit's; on a `generated` path the archive
  lacks; on a `deps/` directory in neither the tree nor `lock.mk`; on a
  `lock.mk` entry with no directory; on a Hex package whose sha256 is not
  `lock.mk`'s checksum; on a Hex dependency whose contents differ from its
  package outside the named differences; on a git dependency that differs
  from its commit; and on a Hex package it cannot download (a check that
  cannot run fails). Passes on the good fixture.
- **`check-image.sh` rule 42** (`upstream.sourceDist`): every field present;
  `file` is the asset name of `upstream.version`'s release; the key file
  exists; the fingerprint is 40 hex digits; `artifacts.lock.yaml` holds the
  file and its `.asc`; `build.prefetch` is `'[]'`; the Containerfile runs
  `gpgv` on the archive; each `generated` entry has a reason.
- **Rule 29's change:** the shipped stage may copy from the stage that
  unpacks the `sourceDist` archive, and still fails for a build tool's.
- **`sources-sbom.sh`** and rule 42: `upstream.purl`/`cpe` appear as an
  entry; a `vendor.info` fixture yields its entry with its version and
  purl; a `lock.mk` fixture yields one `pkg:hex` entry per Hex line and one
  `pkg:github` per git line; a listed `vendorInfo` path with no `vendor.info` in the
  source fails.
- **`make test-gate`, Erlang case:** an image whose sources list holds a Hex
  package at a version with a published advisory, and one holding an
  Erlang/OTP version with one, fail the gate with trivy alone and with grype
  alone (step 0 picks the advisories; ⚠️ that each scanner can is decision
  5's open point).
- **Q.1 gate 1** sweeps the changed `check-image.sh` over every image.

Image, cluster and end to end, in each image's pull request's CI run (the
image-level evidence; `make image` under emulation is too slow here):

- `images/erlang`: labels, `/licenses`, non-root, arbitrary UID; the crypto
  check; the functional test and its controls; the stand-in fails.
- `images/rabbitmq`: the same, plus the publish/consume functional test, its
  controls, the second run on the same image, and the stand-in; the offline
  build proves no network; `make test-hermetic` unchanged.

## Human steps and outward-facing actions

- **The owner:** the decisions under "Open questions" below.
- **A person:** Partner Connect components for `erlang` and `rabbitmq`, if
  the owner wants them at Red Hat, and the export questionnaire; then
  `redhat.componentId` on request only.
- **A person:** merging each pull request (a merge that touches an image
  publishes it). Agents never merge.
- None upstream: no Hermeto patch is proposed. If one ever is, a person
  opens it under Hermeto's AI contribution policy.

## Out of scope

- A Hex fetcher in Hermeto for `mix.lock`/`rebar.lock` projects: the typed
  route for later Elixir or rebar3 applications (follow-up SA-10826, filed
  with this doc). RabbitMQ does not need it (decision 3 (a)).
- `images/elixir`: when a product deploys an Elixir application.
- Community plugins (delayed-message exchange, ...): each its own source and
  decision, if a product asks.
- RabbitMQ's management UI JavaScript is upstream's committed minified files
  (jQuery 3.5.1, Flot, Sammy, EJS); no scanner reads a version out of a
  minified file. ⚠️ Named in `images/rabbitmq/image.yaml` as a known gap;
  listing them by hand is SA-10170's `sbom.vendored` work.
- arm64 (ADR-002 rule 8, x86_64 only).
- SA-10170's and SA-10699's other images (valkey-search, Redis, PostgreSQL,
  java): they reuse decision 5 (a) and the sources-SBOM inputs, in their own
  tickets.

## Open questions for the owner

1. **Do we build RabbitMQ at all, given Red Hat's `hi/rabbitmq`?** Red Hat
   ships `registry.access.redhat.com/hi/rabbitmq` (4.4.2, no login, labels
   read 2026-12-25), and both RabbitMQ operators' tests already run it
   (`RABBITMQ_IMAGE` in `tools.env`). ADR-002 rule 1 (a) says use Red Hat's
   unless the owner records `admission.redHat` (raised on SA-10462,
   2026-12-19, not answered there). If ours is wanted (the owner's default of
   2026-12-21 for catalogue batches is to build ours), please record the
   decision on SA-10462. If not, L.4 shrinks to `images/erlang` and the
   pipeline, or waits for another Erlang upstream.
2. **`images/erlang` as a catalogue image:** `admission.catalogue` (no
   product deploys Erlang by itself; Red Hat ships none: `hi/erlang` and
   `ubi9/erlang` return 404, 2026-12-25), as for Python (SA-10607). Or keep
   it unpublished, a stage of RabbitMQ's build, at the cost of the 60-minute
   limit and one OTP build per Erlang image.
3. **OTP's committed bootstrap compiler** (262 `.beam` files in
   `bootstrap/`), used to compile the compiler and not shipped (decision 1
   (c)): accept, as every distribution does?
4. **The trimmed OTP** (Docker's `--without-` list: no ssh, wx, odbc,
   debugger, observer, ...): fine for a catalogue image sold separately, or
   should `erlang` be complete and RabbitMQ's runtime trim it?
5. **A signed source archive as a main source** (decision 3, ADR-003
   decision 20), with every byte checked against the commit and against
   hex.pm, rather than a Hex fetcher of our own in Hermeto: agree?
6. **Which product deploys it?** SA-10462 suggests SCO's managed RabbitMQ
   (SA-9880), unconfirmed; it is admitted to the catalogue as a product of
   its own either way (2026-12-19).

## Done means

The roadmap's Done line: ADR-003 revised for the language (decision 20) and
ADR-008 for the sources-list inputs, both accepted; `images/erlang` and
`images/rabbitmq` pass their pull requests' pipelines with the network off,
each with a functional test and controls that fail against the stand-in;
`/add-image` names RabbitMQ as the Erlang precedent. Plus: `make verify`
green in CI; Q.1 gate 1's sweep clean; the step 0 results written into this
doc and every ⚠️ above either resolved (with the date) or carried into
`image.yaml` as a named gap; `docs/references.md` §37 added; the operators'
`RABBITMQ_IMAGE` on our digest; SA-10501 and SA-10462 closed with links.
