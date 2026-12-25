# Y.1 — Python applications built from source, with Hermeto's pip prefetch and hashes

Story: `docs/roadmap.md` Y.1 (👍 Approved by the owner 2026-12-25: "approve
all four"). Driver: Jira SA-10623, raised while working SA-10332
(plugin-barman-cloud-sidecar, stopped 2026-12-21) and hit again by SA-10337
(provider-ansible, stopped 2026-12-23). Both images stop at the same place:
`/add-image` has no Python path (`.claude/skills/add-image/SKILL.md`: "For any
other language or build system (... Python ...), stop and say that a template
and a Hermeto fetcher check are needed"). The Python runtime itself is being
admitted separately (SA-10607, CPython built from source; no pull request yet
on 2026-12-25); Y.1's images build on it once it is published.

## Why (one paragraph)

Two images SCO runs in production are Python applications, and the factory
cannot build either: there is no image that uses Hermeto's `pip` fetcher, no
rule that makes a Python dependency pinned by hash, no Python template, and no
proof that the CVE gate and the licence gate see Python packages. Upstream's
own builds show what happens without these: plugin-barman-cloud's sidecar
installs a hashed lock but on Debian with `.deb` files fetched unpinned
(`containers/Dockerfile.sidecar`, v0.16.0), and provider-ansible runs
`pip wheel ansible ansible-runner distlib` with no versions, no hashes and no
requirements file at all (`cluster/images/provider-ansible/Dockerfile`,
v0.8.0). Y.1 builds the Python path once, as data plus scripts, so that every
later Python image is routine `/add-image` work.

## Governing constraints

- **ADR-002 rule 2 (build from source).** Every Python dependency is built
  here from its source distribution (sdist), offline. A wheel is a built
  artifact, someone else's binary, so wheels are not prefetched (decision 2
  below). A package that publishes no sdist is a reason to stop.
- **ADR-003 decision 2, 3, 4 (Hermeto, network off, typed fetchers).** The
  `pip` fetcher is the only way Python packages reach a build; the build runs
  with `--network=none`; no `generic` download.
- **ADR-003 decision 10 (a) (a lockfile of our own).** Where upstream commits
  no hashed lock, the factory writes one, records it as a `kind: lockfile`
  deviation, and says the versions are ours. ADR-003's consequence "an
  upstream without a committed lockfile is not admitted" was already narrowed
  by decision 10 (a) and decision 18 (c); Y.1's ADR revision says so for pip
  explicitly.
- **ADR-003 decision 15, 16 (e) (UBI packages from a lock).** C compilers,
  `-devel` headers and runtime libraries (libpq, ...) come from
  `rpms.lock.yaml`, in build stages too; never `microdnf install` from the
  network.
- **ADR-004 (every input pinned by digest).** The Python toolchain (the
  factory's own Python image, SA-10607) and the runtime base are pinned by
  digest in the Containerfile `ARG` defaults; the lock generator's image and
  its tools are pinned in `tools.env`.
- **ADR-007 (one step, one script).** The lock is written by one script,
  `scripts/pip-lock.sh`, run the same locally and by a manual workflow; the
  workflow only calls it.
- **ADR-008 (CVE gate, two scanners) and Q.1 gate 6 (licences).** Both
  scanners must see every Python package in the image, and every package's
  licence is checked from its own source.
- **Invariant 8 (claims match evidence).** Nothing in this plan is claimed
  until a check shows it; the ⚠️ items below are open until then.
- **CLAUDE.md, Boundaries.** Never merge, never push to `main`; the lock
  workflow never writes to `auto/*` branches; the licence sign-offs and the
  scope decision for provider-ansible are the owner's.

## Prior art

- **Hermeto's pip documentation and source, at 0.64.0** (the version our
  patched Hermeto, `tools.env` `HERMETO_IMAGE` `0.64.0-1`, is built from),
  `docs/pip.md` and `hermeto/core/package_managers/python/pip/`, read
  2026-12-25:
  - "only sdists are prefetched by default"; wheels only with a `binary`
    filter object ("No Binaries (default) ... source-only mode").
  - "Hermeto requires a fully resolved requirements-build.txt" for offline
    builds from sdists, "all the transitive build dependencies of each of your
    transitive runtime dependencies"; recommends `pybuild-deps` to write it.
  - Rust-based sdists: Hermeto finds the sdist's `Cargo.lock` and fetches its
    crates through its cargo backend (`rust.py`, `filter_packages_with_rust_code`,
    `find_and_fetch_rust_dependencies`); "a system which is to be used for
    building these extensions must have `rustc`, `cargo`, and all necessary C
    libraries installed". A sdist whose `Cargo.lock` does not match its
    `Cargo.toml` is rejected; Hermeto's workaround is `--mode permissive`
    (regenerates the lock), which we do not use (as for `dropVendor`,
    ADR-003 decision 7).
  - **Hashes are optional in Hermeto.** `main.py`: hashes are required only
    with `--require-hashes` or when at least one requirement has `--hash`;
    otherwise "No hash options used, will not require hashes". So the factory
    must enforce hashes itself (rule 40 and the prefetch guard below); Hermeto
    alone would accept an unhashed file.
  - Hermeto checks each download against the file's hashes and fails on a
    mismatch (`_checksum_must_match_or_path_unlink`).
  - `generate-env` writes `PIP_FIND_LINKS` and `PIP_NO_INDEX=true`.
- **Konflux, "Enabling prefetch builds for pip"**
  (konflux-ci.dev/docs/building/prefetching-dependencies, read 2026-12-25):
  requirements files are the lockfiles, every transitive dependency pinned;
  by default only sdists, "pip builds every dependency from source";
  `pybuild-deps` recommended for `requirements-build.txt`.
- **pip-tools' `pip-compile --generate-hashes`**: the tool upstream's own
  sidecar lock was written with (its header: `pip-compile --allow-unsafe
  --generate-hashes --output-file=sidecar-requirements.txt --strip-extras
  sidecar-requirements.in`, v0.16.0).
- **The factory's own lock writers**: `scripts/rpm-lock.sh` (ADR-003 decision
  15 b: generator pinned, networked, never in a build, run by
  `.github/workflows/rpm-lock.yaml`, story U.2) and `scripts/maven-lockfile.sh`
  (decision 18 c). `pip-lock.sh` copies their shape.
- **Red Hat hermetic notebook images** (`docs/references.md` §1, "prefer typed
  fetchers (gomod, pip, npm, rpm)").
- ⚠️ **Not found:** a public reference that builds a Python application
  hermetically on UBI with every wheel built from sdist, including Rust
  extensions (cryptography, cramjam). Red Hat builds `python3-cryptography`
  from source as an RPM, which is the nearest. That is the risk step 0 tests.

## Design

### Decisions

1. **The lock is two hashed requirements files in the image's directory.**
   `images/<name>/pip/requirements.txt` (runtime) and
   `images/<name>/pip/requirements-build.txt` (every transitive PEP 517 build
   dependency), each with `--require-hashes` on its first non-comment line and
   at least one `--hash=sha256:` on every requirement. They are written only
   by `scripts/pip-lock.sh` (decision 4), never by hand, like `rpms.lock.yaml`.
   `scripts/prefetch.sh` copies them into the source checkout at
   `.hermeto-pip/` (as it does `.hermeto-rpm`) and adds one entry
   `{"type": "pip", "path": ".hermeto-pip", "requirements_files":
   ["requirements.txt"], "requirements_build_files":
   ["requirements-build.txt"]}` to the one `hermeto fetch-deps` call, so there
   is one dependency SBOM. Upstream's tree is not patched. Hermeto generates a
   project name for a directory with no metadata ("it will generate a name
   based on the git repository origin url"); ⚠️ check in step 0 that the SBOM
   is still usable (the app's own purl comes from `image.yaml`, not from it).
2. **Sdists only. No wheel is ever prefetched.** A `pip` entry with a `binary`
   key is refused (rule 40); Hermeto's default is source-only, so the factory
   adds nothing but the refusal. Reasons: ADR-002 rule 2 (a wheel is a built
   binary, and a compiled one, `manylinux`, carries its own copies of C
   libraries the scanners cannot see); Hermeto's own words, building from
   source "gives you an important guarantee which using pre-built wheels does
   not: what you installed matches the source code". Even pure-Python
   (`py3-none-any`) wheels are refused: one rule, no judgement per package,
   and a pure-Python sdist builds in seconds. When a package publishes no
   sdist, the order is: (a) Hermeto's documented workaround, an `https` URL to
   upstream's release source archive with exactly one `--hash` (it is source,
   so rule 2 holds); else (b) stop and file it. A `binary` exception would be
   an ADR decision of its own, not part of Y.1. Cost, accepted: longer builds
   and a Rust toolchain in the build stage for cryptography and cramjam.
3. **Where the lock's top-level versions come from.**
   - Upstream commits a hashed lock (barman sidecar,
     `containers/sidecar-requirements.txt`, 41 packages, 724 hashes, v0.16.0):
     `images/<name>/pip/requirements.txt` is a byte copy of it, and
     `build.python.upstreamLock: containers/sidecar-requirements.txt` in
     `image.yaml` makes `scripts/fetch-source.sh` fail unless the copy equals
     upstream's file at the pinned commit. No deviation: these are upstream's
     versions. Only `requirements-build.txt` is ours (a `kind: lockfile`
     deviation, decision 5).
   - Upstream pins nothing (provider-ansible): `build.python.requires` in
     `image.yaml` lists the top-level requirements, each `==` the version in
     **upstream's published image of the same tag** (read from its
     `site-packages` `*.dist-info`, which `scripts/check-parity.sh` already
     pulls), so what we ship matches what upstream shipped; the transitive
     tree is resolved by `pip-compile`. Both files are ours: a `kind:
     lockfile` deviation, and a `parity` entry if a version differs from
     upstream's image.
4. **`scripts/pip-lock.sh images/<name>` writes both files, networked, never
   in a build.** It runs in the factory's Python image at the version the
   Containerfile's build stage pins (so environment markers resolve for the
   Python that will install them), with `pip-tools` and `pybuild-deps`
   installed from `tools/pip-lock/requirements.txt` (pinned by version and
   hash, `--require-hashes`, a tool's own lock, never shipped, as
   `rpm-lock.sh` installs `dockerfile-parse`). It runs
   `pip-compile --generate-hashes --allow-unsafe --strip-extras` (runtime;
   skipped when `upstreamLock` is set, which it copies instead) and
   `pybuild-deps compile --generate-hashes` (build), prepends
   `--require-hashes`, and writes a header with the generator versions, the
   Python image digest and the date. Until SA-10607 is published, it may run
   on Red Hat's `ubi9/python-312` pinned in `tools.env` (`GIT_SERVER_IMAGE`'s
   repository, its own variable `PIP_LOCK_PYTHON_IMAGE`); the first image's PR
   moves it to ours. It is run by a manual workflow
   `.github/workflows/pip-lock.yaml`, a copy of U.2's `rpm-lock.yaml` (same
   guard script, generalised: `scripts/rpm-lock-guard.sh` → `lock-guard.sh`
   with a `--kind rpm|pip` argument, or a twin `pip-lock-guard.sh` if the
   generalisation makes U.2's tests unreadable; decided in step 2 by reading
   U.2's guard).
5. **Recorded deviations.** A lock we write is a `kind: lockfile` deviation
   with `files:` (the files it adds) instead of `patch:`, a reason, and no
   `fixes`; `check-image.sh` rule 12 accepts `files:` only for `kind:
   lockfile` and only under `images/<name>/pip/`. A later CVE fix in a Python
   dependency is a re-lock with the bumped `==` in `build.python.requires` or
   a `build.python.overrides` entry (`<package>==<version>`, `fixes: [CVE]`),
   so `fix-cve` has one place to edit; `scripts/fix-python-deps.sh` (the
   analogue of `fix-go-deps.sh`) is out of scope (decision 10).
6. **The toolchain and the runtime.** Build stage: the factory's Python image
   (SA-10607), pinned by digest, plus `gcc`, `make`, the `-devel` packages a
   sdist needs (libpq-devel for psycopg2, libffi-devel for cffi) and, for
   Rust sdists, UBI's `rust` and `cargo` packages, all from the image's
   `rpms.lock.yaml` (ADR-003 decision 16 e). ⚠️ UBI 9's Rust version is not
   checked against cryptography 50.0.2's and cramjam 2.14.0's minimum
   (step 0); if it is too old, the Rust toolchain image the factory already
   pins for Rust images is used instead (decision 13), and the plan says so.
   The application is installed into a virtual environment `/opt/<name>/venv`
   created `--without-pip` (upstream's sidecar does the same: "No pip in the
   venv: its vendored libraries would ship in the final image"), by the build
   Python's pip with `--python /opt/<name>/venv/bin/python --no-index
   --require-hashes --no-binary :all: -r requirements.txt`, after `.
   /tmp/hermeto.env`. pip itself comes from the factory's Python image
   (CPython's own `ensurepip`, part of the pinned CPython source); ⚠️ check in
   step 0 that its bundled wheel is acceptable under rule 2, or build pip from
   its sdist in `requirements-build.txt`. Runtime stage: **the factory's
   Python image as the base** (it is UBI minimal plus our CPython), with the
   venv copied in. Its runtime libraries (libpq) come from `rpms.lock.yaml`.
   That needs `check-image.sh` rule 27's "runtime base is a UBI image" to also
   accept a factory image built on UBI (`ghcr.io/stakater/ubi/<name>`, whose
   own base is recorded in its labels); `rpm-lock.sh --image` resolves against
   any base with an RPM database, so the lock still lists only what the base
   lacks. ⚠️ Not tried: step 0.
7. **The CVE gate sees every Python package.** trivy (`python-pkg`) and syft
   (grype's `python-installed-package` cataloger) both read
   `*.dist-info/METADATA` under `site-packages`, a virtual environment's
   included. ⚠️ Not tried here: `make test-gate` gains a Python case (checks
   below) that proves both report a package with a known vulnerability in a
   venv; if one does not, the image also ships `requirements.txt` at
   `/usr/share/<name>/requirements.txt` (as Rust images ship `Cargo.lock`,
   ADR-003 13 (a)) and the case is repeated. **C code vendored inside an
   sdist** (lz4 ships liblz4, zstandard ships zstd, ⚠️ to confirm per package
   at step 7) is invisible to both scanners: each such library is listed in
   the image's sources SBOM as a `compiledIn` entry with its `purl` and `cpe`
   (ADR-003 decision 14, ADR-008 revision 4), found by a check that fails on
   an sdist with a known vendored library not listed. Until that check
   exists, the gap is named in the image's `image.yaml`, not hidden.
8. **The licence of every package, from its own source** (Q.1 gate 6).
   `scripts/check-source-licence.sh` already scans the fetched upstream source
   with trivy offline. It gains a second pass: every sdist in
   `hermeto-output/deps/pip/` (runtime, not build-only) is unpacked into a
   scratch tree and scanned the same way, and each package's licence (from its
   `LICENSE` files and its `PKG-INFO` `License-Expression`, `License` and
   classifiers, ⚠️ which trivy reads from source files is to be checked) is
   compared with `docs/licences.yaml`: `never` fails, `ask-first` fails unless
   the image's sign-off in `docs/licences.yaml` names that licence (rule 37's
   data), unknown fails. The report lists package, version, licence, file.
   Build-only packages are listed but not gated (they are not shipped); ⚠️ the
   owner may want them gated too (open question 3).
9. **A Python template.** `scripts/templates/python/Containerfile` and
   `build.yaml`, and `scripts/new-image.sh <name> <repo> <tag> python`: an
   `image.yaml` `build:` block with `prefetch: '[]'` plus the pip entry
   `prefetch.sh` adds, `build.python` (`requires` or `upstreamLock`,
   `venv`), and a Containerfile with three stages: `deps` (the build Python,
   locked compilers, `pip install` into the venv offline), an optional Go
   stage for an image that also ships a Go binary (both Y.1 images do; the Go
   template's stage, unchanged), and the runtime. `/add-image`'s stop for
   Python is replaced by a Python section.
10. **ADR-003 revision 17, decision 19: Python applications**, proposed in
    the same pull request as step 1 and accepted by its review: decisions 1 to
    8 above in brief, the consequences (build time; a Rust toolchain in build
    stages; one more lock per image refreshed on a bump; vendored C in sdists
    as a named gap until listed), and the not-doing list below. The
    consequence line about upstreams without a lockfile is revised to name
    decision 10 (a), 18 (c) and 19 as the ways a lock of our own is admitted.
    `docs/references.md` gains §35 "Python applications built from sdists"
    with the sources in *Prior art*.

### Steps, in order (one pull request each unless noted)

0. **Spike, nothing merged except findings in this doc.** On a branch, by
   hand: `images/plugin-barman-cloud-sidecar` draft with upstream's lock and a
   `pybuild-deps` build lock; `scripts/prefetch.sh` with the pip entry;
   offline build on Red Hat's `ubi9/python-312` (SA-10607's image may not be
   there yet; the spike is about Hermeto and the sdists, not the base). Record
   per package whether it built offline, and every ⚠️ above that it answers:
   cryptography and cramjam (Rust) offline; maturin and setuptools-rust from
   sdist; protobuf 7.36.2's C extension; psycopg2 against UBI's libpq-devel
   (⚠️ not checked that UBI 9's repositories carry `libpq-devel`; if not, the
   headers come from the factory's postgresql source as a `headersFor` extra
   source, decision 17 a); google-crc32c without libcrc32c; whether lz4,
   python-snappy (0.7 uses cramjam) and zstandard still need the runtime
   libraries upstream installs (`liblz4-1`, `libsnappy1v5`), or bundle them;
   both scanners on the venv; the build time. **Stop rule:** a sdist that
   cannot build offline without `--mode permissive` or a wheel stops the step
   and goes to the owner with the evidence, before any pipeline change.
1. **Rule 40 and the prefetch guard** (red first), ADR-003 revision 17,
   `docs/references.md` §35.
2. **`scripts/pip-lock.sh`, `tools/pip-lock/requirements.txt`, the
   `tools.env` pins and `.github/workflows/pip-lock.yaml`.**
3. **The offline-build fixture** in `make test-hermetic` (part 3) and the
   gate case in `make test-gate`.
4. **The licence pass** of `check-source-licence.sh`.
5. **The template**, `new-image.sh python`, `/add-image`'s Python section,
   `README.md` Status and `CLAUDE.md`'s Layout and Testing table.
6. **plugin-barman-cloud-sidecar** (SA-10332), first image. Chosen first
   because upstream already commits a hashed lock (so only the build lock is
   ours and there is no version decision), its consumer test already exists
   (`images/plugin-barman-cloud/functional/test.sh` runs upstream's sidecar
   from `BARMAN_CLOUD_SIDECAR_IMAGE` in `test-pins.env`, which it then
   replaces), and its Go part is the binary `images/plugin-barman-cloud`
   already builds. Harder in native code (eight compiled packages), which is
   exactly what step 0 de-risks. Needs: the owner's licence sign-off (open
   question 1), SA-10607 published. Done when the image builds hermetically,
   passes both scanners and preflight, and the plugin's functional test runs
   on it with the fixture pin removed.
7. **provider-ansible** (SA-10337), second. Later because nothing about it is
   pinned upstream (the lock generator, decision 3's parity rule, is exercised
   here for the first time on a real image), it is a Crossplane package (story
   X.1's `kind: xpkg` path, its smoke test is a real Crossplane), its runtime
   needs `openssh-clients`, `git-core`, `sshpass` and `dumb-init` (⚠️ not
   checked that UBI 9 ships `sshpass` or `dumb-init`; if not, a parity
   difference or a build from source), and its scope is the owner's decision
   (open question 2). Air-gap note from SA-10337: the provider runs
   `ansible-galaxy` at reconcile time for collections a resource needs that
   are not in the image; the functional test must run with no route to the
   internet anyway (the smoke test's rule), so it will show which collections
   must be in the image.

### Not changing

`build-certify.yaml`, `images.yaml`, `publish.yaml` (the pip entry is added by
`prefetch.sh`, which they already call); Hermeto itself (no patch is expected:
step 0 decides; a crash would follow decision 12); every existing image:
`prefetch.sh` changes nothing for an image with no `pip/` directory, which a
unit test pins. Steps 1 to 5 touch shared scripts, so `pr-images.sh` may
select every image for them; each PR says what it selected and why.

## Checks (red first)

Each is written and seen to fail before the change that makes it pass.

- **Static, `tests/run.sh`, rule 40** (`scripts/check-image.sh`): fails on
  (a) `pip/requirements.txt` without `requirements-build.txt` and the
  reverse; (b) a requirements file without `--require-hashes`; (c) a
  requirement with no `--hash`; (d) a requirement not pinned `==` (or an
  `https` URL with exactly one hash); (e) a `git+` requirement (pip cannot
  hash it); (f) a `--index-url`, `--extra-index-url`, `--trusted-host` or
  `--find-links` line; (g) a pip entry in `build.prefetch` with a `binary`
  key, or any pip entry at all in `build.prefetch` (it comes from `pip/`
  only); (h) `build.python.upstreamLock` and `requires` both set or both
  absent when `pip/` exists; (i) a lock we wrote with no `kind: lockfile`
  deviation naming its files; (j) a lock header whose Python image digest is
  not the Containerfile build stage's (a stale lock, as rule 27 does for RPMs).
  Each case is a fixture under `tests/fixtures/bad/` with the expected
  message; one good fixture passes.
- **Unit, `tests/run.sh`, `scripts/prefetch.sh`**: with a stubbed engine,
  an image with `pip/` gets exactly one pip entry with the two files and the
  files are copied to `src/.hermeto-pip/`; an image without it gets none
  (unchanged JSON, the guard that no existing image moves); a source that
  already has `.hermeto-pip` fails; a requirements file with one unhashed line
  fails the prefetch before Hermeto runs (Hermeto itself would accept it:
  *Prior art*).
- **Unit, `tests/run.sh`, `scripts/fetch-source.sh`**: `upstreamLock` whose
  copy differs from upstream's file by one byte fails; equal passes.
- **Unit, `tests/run.sh`, `scripts/pip-lock.sh`** (engine stubbed, as
  `rpm-lock.sh`'s cases): the header records generator versions and the image
  digest; `--require-hashes` is first; `upstreamLock` is copied, not
  compiled; the script refuses an image without `build.python`; no build
  script (`build-image.sh`, `prefetch.sh`) calls it (a grep case); the tool
  lock `tools/pip-lock/requirements.txt` is installed with `--require-hashes`.
  The workflow's guard cases copy U.2's (`tests/run.sh` rpm-lock workflow
  cases): only `workflow_dispatch`, never `main` or `auto/*`, only the lock
  files change.
- **Image level, `make test-hermetic` part 3**, `tests/fixtures/pip/`: a
  fixture app whose lock has one sdist runtime dependency with C code
  (MarkupSafe, whose optional speedups compile, ⚠️ version chosen in step 3)
  and its build dependency (setuptools) in `requirements-build.txt`:
  (1) `prefetch.sh` fetches it and the dependency SBOM lists
  `pkg:pypi/markupsafe@<version>`; (2) it builds with `--network=none` and
  imports `markupsafe._speedups` (proves it was compiled here, from the
  sdist); (3) **the same fixture with one character of the sha256 changed
  fails the prefetch** (Hermeto's checksum mismatch), and the test fails if it
  does not; (4) the fixture built with the network but without the prefetch
  fails offline (control: the prefetch is what makes it work).
- **Image level, `make test-gate`, a Python case**: a fixture venv with a
  package at a version with a published CVE (⚠️ chosen in step 3 so the case
  is stable: an old release of a pure-Python package, never shipped); both
  trivy and grype must report it, each on its own; the test fails if either
  does not (as the compiled-in sources case does today).
- **Unit, `tests/run.sh`, the licence pass**: a fixture sdist directory with
  one MIT package passes; one GPL-3.0 package fails as ask-first without a
  sign-off and passes with one; an AGPL-only package with no sign-off fails;
  a package whose licence trivy cannot find fails ("unknown"), never passes.
- **End to end**: the template is proven by the first image's PR run
  (prefetch → offline build → SBOM → CVE gate → preflight → publish
  rehearsal), and its functional test with the do-nothing stand-in control
  (T.2).

## Human steps and outward-facing actions

- **The owner:** licence sign-offs (open questions 1 and 2) before steps 6 and
  7; provider-ansible's scope (open question 2); review and merge of every
  pull request (merging an image publishes it).
- **A person:** run `.github/workflows/pip-lock.yaml` for an image (it commits
  to the feature branch only); a Partner Connect component for either image,
  if the owner asks for one (never set by an agent); an upstream issue or pull
  request (e.g. a mismatched `Cargo.lock` in a sdist, or asking
  provider-ansible to commit a hashed lock) is opened by a person, after
  reading that project's contribution and AI policy.
- No new repository secret. The lock workflow uses `github.token` only, as
  U.2's.

## Out of scope

- **Wheels of any kind** (decision 2). A package with no sdist and no source
  archive is a stop, and an exception would be its own ADR decision.
- **Python itself** (SA-10607): Y.1 consumes it.
- **Other Python package managers** (Poetry, PDM, uv lockfiles, conda):
  Hermeto has typed fetchers for some (⚠️ not read); each would be its own
  story. pip requirements files are the one input in Y.1.
- **`scripts/fix-python-deps.sh`**, the re-scan's automatic fix for a
  Python dependency (V.2's analogue of `fix-go-deps.sh`): a follow-up story,
  filed as a ticket under the factory epic when step 6 merges; until then a
  Python CVE fix is a re-lock by `fix-cve` by hand (decision 5).
- **Other architectures** (ADR-002 rule 8: `x86_64`).
- **A Renovate rule for `build.python.requires`**: follow-up with the
  re-scan's fix.
- **Ansible collections bundled with the community `ansible` package**: their
  licences and CVEs are reached through open question 2, not decided here.

## Open questions for the owner

1. **barman sidecar licences** (SA-10332): barman 3.20.1 is GPL-3.0-only
   (`pyproject.toml` at `release/3.20.1`, read 2026-12-21), psycopg2 2.9.13
   "LGPL with exceptions" and certifi MPL-2.0 (PyPI metadata), all
   `ask-first` in `docs/licences.yaml`. Sign-off needed before step 6. The
   pipeline steps 0 to 5 do not wait on it.
2. **provider-ansible scope and licences** (SA-10337): (a) the full community
   `ansible` package (ansible-core plus about 100 collections, as upstream
   ships, parity) or (b) `ansible-core` plus a pinned list of the collections
   SCO uses (smaller, fewer licences and CVEs, a recorded parity difference);
   and the GPL-3.0-or-later sign-off for ansible-core (and GPL-2.0-or-later
   for `sshpass`, or dropping it as a parity difference). Needed before
   step 7.
3. **Build-only Python packages' licences**: listed but not gated (they are
   not shipped), as the Maven and Go build tools are today. Say if they
   should be gated too.

## Done means

- The roadmap Done line holds: `images/plugin-barman-cloud-sidecar` builds
  hermetically, passes both scanners and preflight, and replaces upstream's
  sidecar in the plugin's functional test, with `BARMAN_CLOUD_SIDECAR_IMAGE`
  removed from `test-pins.env`; provider-ansible is admitted the same way,
  or its stop is recorded with the owner's decision.
- Rule 40, the prefetch guard, `pip-lock.sh` and its workflow, the fixture
  and gate cases, and the licence pass are in `make verify`, `make
  test-hermetic` and `make test-gate`, each shown red first.
- ADR-003 revision 17 accepted; `docs/references.md` §35;
  `scripts/templates/python/`; `/add-image`'s Python section; `README.md`
  Status; `CLAUDE.md` Layout and Testing table; `docs/licences.md` if a
  sign-off is recorded.
- Every ⚠️ in this doc resolved with a date, or still marked with what would
  verify it.
- SA-10623 closed; SA-10332 and SA-10337 unblocked (their `needs-owner-decision`
  labels are the owner's to remove).
