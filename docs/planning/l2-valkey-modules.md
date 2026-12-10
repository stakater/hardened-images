# L.2 — C++ with pinned submodules, starting with Valkey's search and JSON modules

Story: `docs/roadmap.md` L.2 (👍 approved by the owner 2026-12-07). Driver:
Jira SA-10080 (why: SA-10078). Reloader Enterprise's gateway stores its data
in Dragonfly, which the factory may not build (BSL 1.1 for v1.29.0, the
Dragonfly Source-Available License from v2.1; `docs/licences-tldr.md`:
never build source-available). Valkey with valkey-search and valkey-json
(all BSD-3-Clause) does the same job: with a decoder change in the gateway
(the Reloader team's pull request in its own repository), the gateway's
repository tests pass on upstream's `valkey/valkey-bundle` 9.2.0.

## Why (one paragraph)

The gateway needs Redis-compatible search (`FT.CREATE` with `SORTABLE`,
`FT.INFO`, `FT.SEARCH`) over JSON documents (`JSON.SET`, `JSON.GET`). Red
Hat's certified Valkey (`registry.access.redhat.com/hi/valkey`, 9.2.1) has
neither module: its `/usr/lib64/valkey/modules/` is empty (checked
2026-12-06 and 2026-12-07). Upstream's bundle has both, but it is a Debian
image that clones its modules' dependencies from git at build time, by tag
and by branch. The factory has never built C++ whose dependencies come from
git: valkey-search builds gRPC (with five of gRPC's own submodules),
GoogleTest and HighwayHash from git; valkey-json fetches rapidjson with CMake
`FetchContent` and Valkey's module header from git. None is a package Hermeto
can prefetch. This story turns each into a pinned source, builds the two
modules offline, and ships them in a way that keeps the server Red Hat's
certified build.

## Governing constraints

- **ADR-002 rule 1 (admission).** (a) No Red Hat image: `hi/valkey` ships no
  modules; Fedora packages neither (src.fedoraproject.org lists only `valkey`
  and `python-valkey`, 2026-12-07). (b) BSD-3-Clause for both modules and for
  Valkey's header: ✅ Fine in `docs/licences-tldr.md`, no sign-off needed.
  Compiled-in third-party code: Apache-2.0 (gRPC, Abseil, HighwayHash, hnswlib,
  SimSIMD), BSD-3 (protobuf, re2, GoogleTest, Snowball), MIT (c-ares,
  rapidjson), all ✅ Fine; **three licences were not on the tl;dr's lists (classified ✅ Fine by the owner, 2026-12-09):**
  the ICU/Unicode-3.0 licence (ICU 76.1, vendored in valkey-search), the zlib
  licence (gRPC's zlib) and CC0-1.0/BSD-2 (HdrHistogram_c, vendored). All
  three are permissive; a person classifies them (Human steps). rapidjson's
  JSON-licensed files are `bin/jsonchecker/` only, which is not compiled
  (its `license.txt` at the pinned commit says so). (c) Maintained:
  valkey-search 1.3.0 released 2026-11-18, valkey-json 1.1.0 2026-11-13.
  (d) Reloader Enterprise deploys them (SA-10080).
- **ADR-002 rule 2 / CLAUDE.md invariant 1.** Built from source at pinned
  commits; never upstream's `.so` files from `valkey-bundle`.
- **ADR-003 decision 1, 10 / invariant 1.** Every source, including every
  git submodule and FetchContent dependency, is pinned by commit and checked
  (tag points at the commit; or `untagged` with the reason).
- **ADR-003 decisions 2–4 / invariant 2.** No network in the build. No
  `generic` fetcher. Hermeto has no fetcher for git submodules, CMake
  `FetchContent` or C/C++ (below), so the dependencies are pinned sources,
  not prefetched packages.
- **ADR-003 decision 6.** No source patches. Every change from upstream's
  build is a CMake cache variable or a linker flag passed on the command
  line, recorded in `image.yaml`.
- **ADR-003 decision 9 (by analogy).** The modules are not static: the build
  checks which shared libraries and which glibc symbol versions each needs,
  against the server that will load it (Red Hat's `hi/valkey`), not UBI 9.
- **ADR-003 decision 13 (b).** A build tool missing from the toolchain image
  (CMake) is built from its own pinned source and not shipped, exactly as
  Vector does (CMake v3.31.12).
- **ADR-004 / invariant 3.** The toolchain image, the UBI runtime base and the
  Valkey server used in tests are pinned by digest; `ARG` defaults are the
  source of truth.
- **ADR-008 / invariant 8.** Two scanners gate the image. A C++ shared
  library carries no package list, so neither scanner sees gRPC, protobuf,
  zlib or ICU inside it. "No fixable critical or high" may not be claimed
  for code the gate cannot see (step 0, question 6).
- **ADR-010.** A functional test of what each image does, with a control; the
  smoke test's do-nothing mutation must make it fail.
- **ADR-002 rule 7 / invariant 6.** Each new pattern below names its
  reference, or names the gap as a risk.
- **A change to the pipeline or the rules needs an ADR** (CLAUDE.md,
  Workflow): this story revises ADR-003 (revision 11, decision 14) before the
  implementing change merges.

## Prior art

- **Upstream's own image, `valkey-io/valkey-bundle`** (`9.2/debian/Dockerfile`
  on `mainline`, read 2026-12-07; generated from `Dockerfile.template`). Build
  stage `FROM valkey/valkey:9.2.0-trixie`, `apt-get install` of build-essential,
  cmake, ninja, libssl-dev, libgtest-dev and more; `git clone --depth 1 --branch
  1.1.0 valkey-json` and `--branch 1.3.0 valkey-search`; `SERVER_VERSION=9.2
  ./build.sh --release` for JSON (clones Valkey's `9.2` **branch** for its
  header); `./build.sh` for search (clones gRPC v1.70.1 with
  `--recurse-submodules`, HighwayHash `master` and GoogleTest `main`, both
  **branches**). Runtime: copies `libjson.so` and `libsearch.so` to
  `/usr/lib/valkey/`; `bundle-docker-entrypoint.sh` appends `--loadmodule` for
  every `.so` there. We copy: the build commands and flags, the module paths,
  loading with `--loadmodule`. We improve: every dependency pinned by commit,
  no network, Red Hat's server instead of Debian's.
- **valkey-search's own offline path.** `-DWITH_SUBMODULES_SYSTEM=ON` makes its
  CMake use dependencies installed beforehand instead of cloning them;
  `build.sh` turns it on when `/opt/valkey-search-deps/bin/grpc_cpp_plugin`
  exists, and `submodules/package-submodules.sh` is upstream's script that
  builds exactly those dependencies into that prefix (its devcontainer
  installs them as a `.deb` from release 1.0.0-rc1). We build the same
  prefix, in a stage, from pinned sources.
- **valkey-json's own offline path.** `VALKEY_MODULE_H_PATH` (in
  `CMakeLists.txt` and `README.md` at 1.1.0: "to build offline"): with it, and
  integration tests off, the build does not clone Valkey. rapidjson is a
  standard `FetchContent_Declare(rapidjson ...)`, which CMake points at a local
  copy with `FETCHCONTENT_SOURCE_DIR_RAPIDJSON` and
  `FETCHCONTENT_FULLY_DISCONNECTED=ON` (CMake's documented offline switches).
- **Konflux** (`docs/references.md` §3) clones the source with its git
  submodules (the `git-clone` task's `submodules` parameter) before Hermeto
  runs; Hermeto then treats initialised submodules as part of the source
  (`hermeto/core/scm.py`, `get_repo_for_path`, read at tag 0.64.0). So in the
  reference platform, submodules are a **source** concern, not a prefetch:
  the same split as our `fetch-source.sh` / `prefetch.sh`. ⚠️ The `git-clone`
  task's parameters were not re-read for this doc; reading Konflux's
  build-definitions `task/git-clone` would verify it.
- **The factory's init-container pattern:** `images/openbao-plugin-kms-aws`
  (a UBI-minimal image whose entrypoint `cp -f` copies the plugin into a
  volume the server reads). The same pattern, for Valkey modules.
- **Hermeto 0.64.0** (our pin, `HERMETO_IMAGE`): package managers `bundler`,
  `cargo`, `generic`, `gomod`, `javascript` (npm, yarn, pnpm), `maven`, `pip`,
  `rpm` (`hermeto/core/package_managers/` at tag 0.64.0, read 2026-12-07). No
  git, submodule, CMake or C/C++ fetcher.
- **Not found:** Wolfi has no `valkey-search.yaml` or `valkey-json.yaml` at the
  root of `wolfi-dev/os` (404, 2026-12-07; it has `valkey-9.2.yaml`). ⚠️ Not
  searched further (Chainguard's private images, other paths). No reference
  found for: making a C++ shared library's compiled-in sources visible to the
  CVE gate (step 0, question 6) — a named risk; and an extra source that is a
  submodule of another extra source — copied from Konflux's split above, the
  check is ours.

## Design

### Shape: two modules-only images, loaded by Red Hat's Valkey

**Decision:** `images/valkey-json` and `images/valkey-search`, each an
init-container image as `openbao-plugin-kms-aws` is; the server is Red Hat's
`registry.access.redhat.com/hi/valkey`, unchanged. Not a factory Valkey.

Why, checked 2026-12-07 on `hi/valkey:9.2.1`
(`sha256:f3cf0ad3626eb8de90481695ecfecc2d761f27c0b68cd19527d27fe26fdb4f59`,
linux/amd64 under emulation on Apple Silicon):
- Upstream's `libsearch.so` (from `valkey/valkey-bundle:9.2.0`) **loads** into
  it with `--loadmodule`: "Module 'search' loaded ... (version 66304)",
  `MODULE LIST` shows it. valkey-search 1.3.0 requires Valkey ≥ 9.1.0 (its
  `README.md` and release notes); 9.2.1 qualifies.
- Upstream's `libjson.so` **does not**: "libstdc++.so.6: cannot open shared
  object file". `hi/valkey` has no `libstdc++.so.6` (and no `libgomp`). Its
  `/usr/lib64` has `libc.so.6` (glibc 2.43), `libm`, `libgcc_s.so.1` (GCC 16),
  `libssl.so.3`/`libcrypto.so.3` (OpenSSL 3.5.10), `libsystemd.so.0`,
  `libz.so.1`, `ld-linux-x86-64.so.2`. Upstream's `libsearch.so` needs only
  these (it links libstdc++ statically, on purpose, `src/CMakeLists.txt`);
  upstream's `libjson.so` needs `libstdc++.so.6` (`GLIBCXX_3.4.32`).
  So our valkey-json is linked with `-static-libstdc++ -static-libgcc
  -Wl,--exclude-libs,ALL`, the way valkey-search links itself (it explains
  why `--exclude-libs` is needed: two modules' libstdc++ copies must not
  share symbols). valkey-json replaces no global `operator new` (only
  `JDocument`'s class-level one, `src/json/dom.h`), so the allocator hazard
  valkey-search describes does not apply. ⚠️ A build-flag difference from
  upstream; offered upstream as an issue (Human steps).
- Load order matters: loaded without the JSON module before it, valkey-search logs
  "Json not supported!". `--loadmodule libjson.so` comes first.
- `hi/valkey` runs `/usr/bin/valkey-server` as UID 65532 with no
  configuration file; arguments are passed straight to the server. Its
  `/etc/valkey/valkey.conf` has `include /etc/valkey/modules/*.conf`, unused
  when no file is given.

Two images, not one: two upstream repositories with their own versions,
release dates and licences files; `image.yaml` has one `upstream`, and an
extra source is for a part of the image, not a second product. valkey-json
alone is useful (JSON without search); search can index HASH without JSON.
What only works together is tested as a stack (`stacks/valkey-modules`).

A factory Valkey is the fallback only if step 0 shows a module cannot be
made to load into `hi/valkey`. It would make the server our permanent
patching commitment (ADR-002 rule 5) for no gain.

How a product runs it (what the tests do, and what the Reloader chart will
do): pod with an `emptyDir` `modules`; init containers `valkey-json` then
`valkey-search` (default arguments copy into `/modules/`); container
`hi/valkey` with the volume at `/usr/lib64/valkey/modules` (read-only) and
arguments `--loadmodule /usr/lib64/valkey/modules/libjson.so --loadmodule
/usr/lib64/valkey/modules/libsearch.so`, plus an `emptyDir` for its data
directory (read-only root filesystem).

### Step 0, spike (red first): build both offline, prove each answer

Each answer recorded in this doc with its evidence (CI run or command), as
L.1 did:

1. **Toolchain.** Candidate: `docker.io/library/gcc:14-bookworm@sha256:5e927c284bf55a7dc796262e311a0703344f62f41f5621eb56843111b1d37e15`.
   Checked 2026-12-07 (amd64 manifest
   `sha256:a689e29bc3adf4663ef9a141d23081252764d1319c63f591a027bd6fd676f4c1`,
   under emulation; the arm64 one agrees): GCC 14.3.0 (valkey-search needs
   ≥ 12), glibc 2.36 (≤ the server's 2.43), make, git, python3, perl,
   `libssl-dev` 3.0.16 (≤ the server's 3.5; OpenSSL 3 keeps its ABI across
   3.x), `zlib1g-dev`; **no cmake, no ninja**. A test C++ shared library
   (iostreams and locale) linked there with `-static-libstdc++ -static-libgcc
   -Wl,--exclude-libs,ALL` links and needs only `libm`, `libc` and
   `ld-linux-x86-64.so.2`, so this GCC's `libstdc++.a` is usable in a shared
   object. Fallback, if the real build disagrees: UBI 9 with `gcc-toolset-14`
   and `openssl-devel` from Hermeto's `rpm` fetcher (a typed fetcher; ⚠️
   whether UBI's repositories carry `gcc-toolset-14` and a static libstdc++ is
   unchecked).
2. **CMake** from `_sources/cmake` (v3.31.12, Vector's pin), in a tools
   stage. valkey-search needs ≥ 3.16, valkey-json ≥ 3.17, gRPC ≥ 3.16. Make,
   not Ninja (both CMake projects accept either).
3. **gRPC v1.70.1 offline** with only five of its 16 submodules:
   `third_party/abseil-cpp`, `third_party/protobuf`, `third_party/re2`,
   `third_party/cares/cares`, `third_party/zlib` (the five `module` providers in
   gRPC's `CMakeLists.txt`; SSL is `package`; tests, benchmark and the
   OpenTelemetry plugin are off by default). ⚠️ To prove: that protobuf v29.0's
   own submodules (googletest, abseil-cpp, jsoncpp) are not needed when gRPC
   has already added Abseil's targets, and that no target reads the empty
   `envoy-api`, `googleapis`, `xds`, `opencensus-proto` or
   `protoc-gen-validate` directories. `-DgRPC_DOWNLOAD_ARCHIVES=OFF` so a
   missing one fails at configure time instead of trying the network.
4. **The modules' shared-library needs**, checked in the Containerfile (below).
5. **Build time and size.** ⚠️ Unknown: gRPC, ICU and valkey-search's
   link-time-optimised link. Upstream's `libsearch.so` is 243 MB (DWARF 5
   debug info); `libjson.so` 6.2 MB. If the build passes 45 minutes, the
   job's timeout is raised for `images/valkey-search` by name, as for Vector
   (ADR-003 decision 13 (d)), and the PR says how long it took.
6. **The CVE gate sees the compiled-in sources.** Neither scanner reads a C++
   `.so`. Proposed: the image carries an SPDX document,
   `/usr/share/<name>/sources.spdx.json`, generated from `image.yaml` by a new
   `scripts/sources-sbom.sh`: one package per compiled-in source (each
   `extraSources` entry with `compiledIn: true`, and each `sbom.vendored`
   entry), with a purl (`pkg:github/<owner>/<repo>@<tag>`) and, where one
   exists, a CPE (`cpe:2.3:a:grpc:grpc:1.70.1:...`). ⚠️ To prove before
   relying on it: that grype (syft's SBOM cataloger) and trivy read an SPDX file
   inside an image, and that each **finds a known CVE** from it: zlib v1.3 is
   reported for CVE-2023-45853 (fixed in 1.3.1; it is in minizip, which gRPC
   does not compile, so this is the gate's test fixture, not our finding). If
   neither scanner matches C/C++ components this way, the gate is blind to
   them: stop and put the choice to the owner (accept a named, recorded gap as
   ADR-003 decision 9 does for SQLite, or do not ship). Nothing may claim "no
   fixable critical or high" for those components meanwhile (invariant 8).
7. **CPU baseline.** valkey-search compiles with `-mavx2 -mfma -msse4.2 -mpclmul
   -maes -mcx16` on x86_64 (`cmake/Modules/valkey_search.cmake`): it needs an
   x86-64-v3 (Haswell or later) CPU and will crash with SIGILL on an older one.
   Kept, because that is upstream's product. ⚠️ Whether every customer node
   has AVX2 is unknown; the image's description says it.

### `fetch-source.sh`: an extra source inside another one (a git submodule)

Today an `extraSources` path must not exist in the source tree. A submodule's
path does exist: `git checkout` leaves an empty directory for each gitlink.
New optional field `submoduleOf: <path of another extraSources entry, or ".">`:
- before removing a source's `.git`, `fetch-source.sh` records its gitlinks
  (`git ls-tree -r HEAD` entries of type `commit`);
- an entry with `submoduleOf` may (and must) land on an **empty** directory
  that is a gitlink of that parent, and its `commit` must equal the commit the
  parent records there; otherwise "submodule <path> of <parent> is pinned at
  <x>, image.yaml says <y>. Do not build.";
- the existing tag check still applies (each of the five has a tag at that
  commit, below), so the entry is checked twice: against its own tag and
  against the parent's pin;
- entries are fetched in file order, so a parent comes before its submodules
  (a submodule listed before its parent fails).

The parent's commit already fixes every gitlink (they are part of its tree
hash). Listing them explicitly anyway costs five entries but gives the SBOM
its names and versions, and a gRPC bump fails until a person moves them.

`check-image.sh` rule 20 gains: `submoduleOf` names an earlier entry's path
(or `.`), and the entry's path is inside it. New field `compiledIn: true|false`
(default false): whether the source ends up in the shipped artifact, for the
SBOM (step 0, question 6).

### An image with nothing to prefetch

Rule 6 and `prefetch.sh` require `build.prefetch`. These two images have no
package-manager dependencies: every input is a pinned source. New: `build.prefetch:
'[]'` is allowed only when `build.extraSources` is not empty; `prefetch.sh` then
does not run Hermeto, writes an SPDX document with no packages as
`hermeto-output/bom.json` (so the dependency-SBOM step downstream still finds
one), writes an empty `hermeto.env`, and removes `src/.git` as today. ⚠️ Whether
Hermeto itself accepts `[]` was not tried; if it does, run it instead (fewer
special cases). Rule 6 still refuses `generic`.

### `images/valkey-json/`

`image.yaml` (abridged; comments as in other images):
```yaml
kind: container
name: valkey-json
displayName: Stakater build of Valkey JSON
summary: "Valkey's JSON module, rebuilt from source on Red Hat UBI, for an init container to copy into Red Hat's Valkey"
upstream:
  repo: https://github.com/valkey-io/valkey-json
  # renovate: datasource=github-tags depName=valkey-io/valkey-json
  version: 1.1.0
  commit: b6644b78a8ae7fa62f70d4c8f750a388c0c2ca83   # lightweight tag, checked 2026-12-07
  license: BSD-3-Clause
build:
  prefetch: '[]'
  extraSources:
    - path: _sources/cmake            # build tool, not shipped (ADR-003 13b)
      repo: https://github.com/Kitware/CMake
      version: v3.31.12
      commit: 6acf7153156bb45038be62e79a32ed5a6ea2d00e
    - path: _sources/valkey           # valkeymodule.h only: the server we load into is 9.2.1
      repo: https://github.com/valkey-io/valkey
      version: 9.2.1
      commit: d1a551720f5feb1a2ff5b9a7b5e22520ae77eeef
      compiledIn: true
    - path: _sources/rapidjson        # upstream's FetchContent GIT_TAG at 1.1.0
      repo: https://github.com/Tencent/rapidjson
      commit: ebd87cb468fb4cb060b37e579718c4a4125416c1
      untagged: >-
        valkey-json 1.1.0's CMakeLists.txt pins this commit (2024-12-02, "Increase
        CMake minimum version to 3.5"); rapidjson's last tag, v1.1.0, is from 2016
      compiledIn: true
test:
  command: ["/tmp/"]                  # the copy's destination, as openbao-plugin-kms-aws
  version:
    none: >-
      A module has no command line. The functional test checks MODULE LIST
      reports the module's version.
consumers:
  - reloader-enterprise   # SA-10080
redhat:
  componentId: "TODO-PARTNER-CONNECT-COMPONENT-ID"
```
No `staging.visibility` until the owner decides (Human steps).
Upstream builds against Valkey's `9.2` branch header; we pin the 9.2.1 tag,
which is that branch's head today and the version of the server it loads
into. A Renovate bump of the server pin (`VALKEY_IMAGE`) does not move this
header by itself; the re-test against the new server is what tells us.

`Containerfile` stages:
1. `tools` (`gcc:14-bookworm`, digest-pinned `ARG GCC_TAG`): CMake bootstrap from
   `src/_sources/cmake`, `cmake --version` must equal 3.31.12 (Vector's lines).
2. `build`: `cmake -S /src -B /src/build -DCMAKE_BUILD_TYPE=Release
   -DVALKEY_VERSION=9.2.1 -DBUILD_RELEASE=ON -DENABLE_UNIT_TESTS=OFF
   -DENABLE_INTEGRATION_TESTS=OFF
   -DVALKEY_MODULE_H_PATH=/src/_sources/valkey/src/valkeymodule.h
   -DFETCHCONTENT_SOURCE_DIR_RAPIDJSON=/src/_sources/rapidjson
   -DFETCHCONTENT_FULLY_DISCONNECTED=ON
   -DCMAKE_SHARED_LINKER_FLAGS="-static-libstdc++ -static-libgcc -Wl,--exclude-libs,ALL"`,
   then `cmake --build /src/build --target json -j"$(nproc)"`
   (upstream's `build.sh --release` is the same configure without the
   offline variables; its CFLAGS default `-g -O3 ... -march=nehalem` is kept).
   Then the checks, failing the build: `libjson.so` needs no library outside
   `ld-linux-x86-64.so.2 libc.so.6 libm.so.6 libgcc_s.so.1`; no `GLIBCXX_`
   or `CXXABI_` symbol is undefined; the newest `GLIBC_` version is ≤ 2.43
   (`ARG VALKEY_GLIBC_MAX=2.43`, the server's glibc, read from `hi/valkey`
   9.2.1's `libc.so.6`); `strip --strip-debug`.
3. Runtime: `ubi9/ubi-minimal` (digest-pinned, for `cp`), labels (ADR-009),
   `/licenses/`: valkey-json's `LICENSE`, rapidjson's `license.txt`, Valkey's
   `COPYING`; `/usr/share/valkey-json/sources.spdx.json`; the module at
   `/usr/lib64/valkey/modules/libjson.so` (`--chown=1001:0 --chmod=0555`, the
   directory Red Hat's image uses); `USER 1001`; `ENTRYPOINT ["/usr/bin/cp",
   "-f", "/usr/lib64/valkey/modules/libjson.so"]`, `CMD ["/modules/"]`.

Differences from upstream's image, recorded in `image.yaml`: Red Hat's
Valkey 9.2.1 instead of Debian's 9.2.0; static libstdc++; the header from the
9.2.1 tag instead of the 9.2 branch; debug info stripped; init-container
image instead of a server image.

### `images/valkey-search/`

`image.yaml` `upstream`: `valkey-io/valkey-search`, `1.3.0`,
`e2f980371afd0b3cb68aab5beefcf714f8c744f4` (lightweight tag), BSD-3-Clause.
`build.prefetch: '[]'`. `build.extraSources`, in this order (commits read
2026-12-07: tags with `git ls-remote`, gitlinks with the GitHub contents API
at gRPC's tag):

| path | repo | version | commit | why |
|---|---|---|---|---|
| `_sources/cmake` | Kitware/CMake | v3.31.12 | `6acf7153…a6ea2d00e` | build tool, not shipped |
| `_sources/grpc` | grpc/grpc | v1.70.1 | `5e099002c1600c580ebe1e6741f8ff8b182ffea4` | `submodules/CMakeLists.txt` clones this tag; `compiledIn` |
| `_sources/grpc/third_party/abseil-cpp` | abseil/abseil-cpp | 20240722.0 | `4447c7562e3bc702ade25105912dce503f0c4010` | `submoduleOf: _sources/grpc`; `compiledIn` |
| `_sources/grpc/third_party/protobuf` | protocolbuffers/protobuf | v29.0 | `2d4414f384dc499af113b5991ce3eaa9df6dd931` | same |
| `_sources/grpc/third_party/re2` | google/re2 | 2022-04-01 | `0c5616df9c0aaa44c9440d87422012423d91c7d1` | same |
| `_sources/grpc/third_party/cares/cares` | c-ares/c-ares | cares-1_19_1 | `6360e96b5cf8e5980c887ce58ef727e53d77243a` | same |
| `_sources/grpc/third_party/zlib` | madler/zlib | v1.3 | `09155eaa2f9270dc4ed1fa13e2b4b2613e6e4851` | same |
| `_sources/googletest` | google/googletest | v1.18.0 | `063de7e9578f82b369302001269680b4b1553359` | upstream clones branch `main`; linked into the module for `gtest_prod.h` (`GTest::gtest`, PRIVATE); `compiledIn` |
| `_sources/highwayhash` | google/highwayhash | — | `f8381f3331d9c56a9792f9b4a35f61c41108c39e` | `untagged`: upstream clones branch `master`, which has no tags and whose head is this commit (2024-04-18, unchanged on 2026-12-07); `compiledIn` |

Not fetched: Google Benchmark v1.8.3 (needed only when the environment
variable `SAN_BUILD` is `no`, which upstream's `build.sh` exports and we do
not); gRPC's other eleven submodules. Upstream floats GoogleTest and
HighwayHash on branches; pinning them is ours, and their choice is the newest
release (GoogleTest) and the branch head (HighwayHash) — recorded, reviewed,
and bumped by hand (no Renovate comment on the submodules: they follow gRPC).

`sbom.vendored` (compiled in from valkey-search's own tree, for
`sources-sbom.sh`): ICU 76.1 (`third_party/icu/VERSION`), hnswlib, SimSIMD,
Snowball, HdrHistogram_c, with versions read from their trees in step 0 (⚠️
not yet read), each checked by the build against the file it came from.

`Containerfile` stages:
1. `tools`: CMake, as valkey-json.
2. `deps` (not shipped): upstream's `package-submodules.sh` and
   `submodules/CMakeLists.txt`, offline, into `/opt/valkey-search-deps`
   (upstream's own prefix): gRPC with upstream's `GRPC_CMAKE_ARGS`
   (`-DCMAKE_BUILD_TYPE=Release -DCMAKE_POSITION_INDEPENDENT_CODE=ON
   -DCMAKE_CXX_STANDARD=20 -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DSKIP_INSTALL_ALL=ON
   -DgRPC_INSTALL=ON -DgRPC_BUILD_TESTS=OFF -DgRPC_SSL_PROVIDER=package`, and
   upstream's `CXXFLAGS`) plus ours, `-DgRPC_DOWNLOAD_ARCHIVES=OFF
   -DgRPC_USE_SYSTEMD=OFF` (no `libsystemd.so.0` dependency; upstream's bundle
   has one because its builder has `libsystemd-dev`); GoogleTest with the common
   arguments; HighwayHash built and its `libhighwayhash.a` and headers copied
   in, as `package-submodules.sh` does.
3. `build`: ICU from `third_party/icu/source` with `build.sh`'s exact
   `configure` flags into `.build-release/icu/install`; then `cmake -S /src -B
   /src/.build-release -DCMAKE_BUILD_TYPE=Release -DCMAKE_POLICY_VERSION_MINIMUM=3.5
   -DBUILD_UNIT_TESTS=OFF -DWITH_SUBMODULES_SYSTEM=ON` with
   `CMAKE_PREFIX_PATH` as `build.sh` sets it for `/opt/valkey-search-deps`,
   and `cmake --build ... --target libsearch` (what `build.sh` builds for
   integration tests). Upstream's own post-build check (static-init deferral,
   allocator) runs as part of the target. Then our checks: `libsearch.so`
   needs nothing outside `ld-linux-x86-64.so.2 libc.so.6 libm.so.6
   libgcc_s.so.1 libssl.so.3 libcrypto.so.3`; no undefined `GLIBCXX_`; newest
   `GLIBC_` ≤ 2.43; `strip --strip-debug`.
4. Runtime: as valkey-json, with `/usr/lib64/valkey/modules/libsearch.so`,
   `/licenses/` (valkey-search `LICENSE` and `THIRD_PARTY_NOTICES`, and the
   licence file of every `compiledIn` source and vendored component),
   `/usr/share/valkey-search/sources.spdx.json`.

Differences from upstream's image: as valkey-json, plus `BUILD_UNIT_TESTS=OFF`
(upstream's `build.sh` builds the tests; nothing of them is shipped), no
systemd, pinned GoogleTest and HighwayHash.

### `tools.env`

`VALKEY_IMAGE=registry.access.redhat.com/hi/valkey:9.2.1@sha256:f3cf0ad3626eb8de90481695ecfecc2d761f27c0b68cd19527d27fe26fdb4f59`
with a Renovate comment: the server the modules are tested against. Its bump
reruns both images' tests.

### Tests

- `images/valkey-json/smoke/deploy.sh`, `images/valkey-search/smoke/deploy.sh`:
  the pod above under restricted pod security (arbitrary UID, group 0,
  read-only root, no capabilities, `TEST_NO_INTERNET_INIT`, label
  `stakater.com/no-internet`), Ready when `valkey-cli PING` answers.
  valkey-search's pod loads only `libsearch.so`.
- `images/valkey-json/functional/test.bats`: `MODULE LIST` has `json` at
  version 1.1.0 (⚠️ its encoded number, from the first run); `JSON.SET doc $
  '{"a":[1,2]}'`, `JSON.GET doc $.a` returns `[[1,2]]`; `JSON.ARRAPPEND`.
  Control: the same commands on `VALKEY_IMAGE` without the init container
  fail with "unknown command".
- `images/valkey-search/functional/test.bats`: `MODULE LIST` has `search` at
  66304 (1.3.0, seen 2026-12-07 with upstream's build); `FT.CREATE idx ON HASH
  PREFIX 1 item: SCHEMA name TAG score NUMERIC SORTABLE`, three `HSET`s,
  `FT.SEARCH idx '@score:[0 +inf]' SORTBY score DESC` returns them in score
  order; `FT.INFO idx` reports three documents. Control: without the module,
  `FT.CREATE` is an unknown command; a document outside the prefix is not
  returned.
- `stacks/valkey-modules/` (`images`: `valkey-json`, `valkey-search`;
  `test.sh`): the gateway's use, both of our builds in one pod, JSON first:
  `FT.CREATE idx ON JSON PREFIX 1 doc: SCHEMA $.name AS name TAG $.ts AS ts
  NUMERIC SORTABLE`, three `JSON.SET`s, `FT.SEARCH idx '*' SORTBY ts ASC`
  returns them in `ts` order, `FT.INFO` counts three, `JSON.GET` of one.
  Control: with only `libsearch.so` loaded, `FT.CREATE ... ON JSON` fails
  (search logs "Json not supported!" at load).
- Every pod and key carries a per-run suffix, so the smoke test's second run
  passes; its do-nothing mutation (UBI minimal in place of the init
  container) leaves no module, so the test fails, as it must.

### Not changing

The server image (Red Hat's, untouched); the pipeline's gates; Go and Rust
images; `fetch-source.sh`'s behaviour for every existing entry (no
`submoduleOf`, same checks); Hermeto and its pin.

## Spike results (step 0), 2026-12-07

Branch `feat/l2-valkey-modules-spike`, draft PR (link in the roadmap's L.2
entry once open). Built in CI only (`images.yaml`); the local machine is an
Apple Silicon Mac and the gRPC build is far too slow under emulation. Local
work: `make verify`, `scripts/fetch-source.sh` for both images, the scanner
fixtures below, and the module check on upstream's `libjson.so`.

Evidence: PR #291, images workflow run
[47820796117](https://github.com/stakater/hardened-images/actions/runs/47820796117);
valkey-json job
[146634664483](https://github.com/stakater/hardened-images/actions/runs/47820796117/job/146634664483),
valkey-search job
[146634664786](https://github.com/stakater/hardened-images/actions/runs/47820796117/job/146634664786).

| Question | Answer | Evidence |
|---|---|---|
| 1. Toolchain | `gcc:14-bookworm` (pinned digest) builds valkey-json offline, and its `libstdc++.a` works in a shared object: with `-static-libstdc++ -static-libgcc -Wl,--exclude-libs,ALL` the module needs only `ld-linux-x86-64.so.2 libc.so.6 libm.so.6`, no `GLIBCXX_`/`CXXABI_` symbol undefined, newest glibc `GLIBC_2.36` (≤ the server's 2.43). UBI fallback not needed for valkey-json | json job: "shared libraries needed: …", "newest glibc symbol version needed: GLIBC_2.36" |
| 2. CMake | v3.31.12 from `_sources/cmake`, bootstrapped in the tools stage in 494 s (8 min) on the 4-core runner; `cmake --version` checked | json job, step `#11 DONE 494.3s` |
| 4. Shared-library needs, and loading | valkey-json: as row 1. Red Hat's Valkey 9.2.1, as the smoke pod's container (restricted pod security, UID 1000680000, read-only root, no internet), loads it from the init container's copy: "Module 'json' loaded from /usr/lib64/valkey/modules/libjson.so (version 10100)"; `MODULE LIST` shows `json` 10100 (so 1.1.0 encodes as 10100) | json job, smoke step |
| 5. Time and size (valkey-json) | Whole job 13 min (12:38–12:51), of which CMake 8 min and the module about 10 s. `libjson.so` 7.85 MB built, 2.1 MB stripped (upstream's 6.2 MB). The image is UBI minimal plus that file | json job |

Upstream's `rapidjson` and Valkey header switches work as documented: the
configure log says "Offline build: skipping Valkey source clone", and the
build had `--network=none`. `test-image`, the smoke test, preflight's
checks and the scan ran green for valkey-json; the scan's pass covers UBI's
packages only (question 6).

valkey-search, same run (job 146634664786, green, 12:44–13:51):

| Question | Answer | Evidence |
|---|---|---|
| 1. Toolchain | The same `gcc:14-bookworm` builds gRPC, GoogleTest, HighwayHash, ICU and the module offline; `libssl-dev` 3.0 links. UBI fallback not needed | search job, build step |
| 2. CMake | Same pin, 661 s to bootstrap on that runner | `#11 DONE 660.9s` |
| 3. gRPC with five submodules | **Yes.** gRPC v1.70.1 configured and installed with only abseil-cpp, protobuf, re2, c-ares and zlib fetched (each checked against gRPC's gitlink by `fetch-source.sh`), `-DgRPC_DOWNLOAD_ARCHIVES=OFF`, under `--network=none`. protobuf v29.0's own submodules were not needed; no target read the empty `envoy-api`, `googleapis`, `xds`, `opencensus-proto` or `protoc-gen-validate` (the ⚠️ in the design resolved). `grpc_cpp_plugin` and `protoc` installed into `/opt/valkey-search-deps`, and upstream's `-DWITH_SUBMODULES_SYSTEM=ON` path found them | "gRPC built in 2360s", "dependencies built in 2381s" |
| 4. Shared-library needs, and loading | `libsearch.so` needs `ld-linux-x86-64.so.2 libc.so.6 libcrypto.so.3 libgcc_s.so.1 libm.so.6 libssl.so.3`, newest `GLIBC_2.36`, no libstdc++ symbol undefined (no `libsystemd.so.0`, unlike upstream's). Upstream's own post-build check passed ("371 static initializers deferred, 1 left at load time", "check_module_allocators: OK"). Red Hat's Valkey loads it alone: "Module 'search' loaded … (version 66304)"; `MODULE LIST` shows `search` 66304 | search job, build and smoke steps |
| 5. Time and size | Whole job **67 min** on a 4-core runner (CMake 11, gRPC and deps 40, ICU 2.7, module with its LTO link 9.3), so the 45-minute default would not do: the 240-minute timeout for `images/valkey-search` by name stays (ADR-003 decision 13 (d)). `libsearch.so` 245 MB built (DWARF 5, as upstream's 243 MB), **59.5 MB** stripped of debug information | search job timestamps; `ls -l` in the build step |

Smoke under restricted pod security with no route to the internet passed for
both. Not yet shown: the two modules together (the stack test), JSON
documents in search, the functional tests and their controls (story L.2's
next steps); any OpenShift run.


### Question 6: the CVE gate does not see compiled-in C/C++. Decided: option 1 below, built

**Decision (owner, 2026-12-07, Jira SA-10104): option 2 of the list below**
(numbered "option 1" in the owner's message: make the gate see it). Built
on this branch and recorded as ADR-008 proposed revision 4 (decision 8); the
evidence and what is still not seen are under "Built" at the end of this
section. The findings that led to it, as they stood before the decision:

What was tried, 2026-12-07, with
the pinned scanners (`tools.env`: syft v1.57.2, grype v0.122.1, trivy
0.76.2), on a UBI-minimal image (the pinned `UBI_MINIMAL_IMAGE`) carrying one
SPDX 2.3 file at `/usr/share/q6/sources.spdx.json` with zlib 1.3:

| Fixture package | `trivy image` as `scan-image.sh` runs it | `grype docker-archive:` as `scan-image.sh` runs it |
|---|---|---|
| zlib 1.3, purl `pkg:github/madler/zlib@v1.3`, CPE `cpe:2.3:a:zlib:zlib:1.3:…` | not read ("Number of language-specific files num=0"); no zlib 1.3 finding | not read: syft's default catalogers for an image skip SBOM files (`foundBy` lists only `rpm-db-cataloger`); exit 0 |
| zlib 1.3, purl `pkg:conan/zlib@1.3` | **read** (target `usr/share/q6/sources.spdx.json`, type conan) and **gate fails**, exit 2: CVE-2026-22184 HIGH (fixed 1.3.2), CVE-2026-85091 HIGH (fixed 1.4) | not read; exit 0 |

And outside the gate's commands:
- `syft scan --select-catalogers +sbom-cataloger` does read the file
  (`foundBy: sbom-cataloger`, `UnknownPackage`, with the CPE), and
  `grype sbom:<file>` matches it by CPE: only CVE-2026-27171, Medium (fixed
  1.3.2). Grype's configuration has no switch for that cataloger
  (`grype config`, v0.122.1), so the gate would need a second grype run on
  the extracted file (a change to `scan-image.sh`).
- **CVE-2023-45853 is reported by neither scanner, in any form**, and it is
  not a fault of the method: grype's database (`grype db search --vuln
  CVE-2023-45853`) attributes it to `cpe:2.3:a:zlib:minizip`,
  `madler:minizip` and `minizip_project:minizip` (`< 1.3.1`) and to distro
  packages, not to `zlib:zlib`; trivy's conan data (GitLab's advisories)
  does not list it for zlib. The fixture the plan chose is the wrong one:
  minizip is not zlib, as the plan itself says.

What this means: trivy can see C/C++ dependencies through an SBOM in the
image, but only those with a `pkg:conan` purl, and only advisories GitLab
records for Conan packages (⚠️ which of gRPC, Abseil, protobuf, re2, c-ares,
GoogleTest, HighwayHash, ICU have Conan advisories at all was not checked);
grype sees none of them unless the pipeline changes. The two scanners also
disagree on zlib 1.3 itself (trivy two HIGH, grype one Medium), so "either
scanner fails the gate" would rest on trivy alone for C/C++.

**For the owner (stopped here, nothing weakened):**
1. Accept a recorded gap, as ADR-003 decision 9 does for SQLite: the CVE
   gate does not cover the modules' compiled-in sources; the daily re-scan
   neither. Something else must (for example, a pinned-versions check
   against the projects' own security advisories, by hand at each bump).
2. Or let the design change, then build it: `sources-sbom.sh` writes
   `pkg:conan` purls (trivy reads them in the image, unchanged gate) and a CPE
   per source, and `scan-image.sh` adds a grype run on that file
   (`grype sbom:`), so both scanners gate it; the gate test uses zlib 1.3 and
   CVE-2026-22184 (trivy) and CVE-2026-27171 (grype) instead of
   CVE-2023-45853. Still a partial view: Conan advisories and NVD CPEs cover
   only some of these projects.
3. Or do not ship the modules.

Until the owner decides, both images build and run in CI, and the gate's
"no fixable CRITICAL or HIGH" line in their logs covers the UBI packages
only.

#### Built (2026-12-07)

- `scripts/sources-sbom.sh` writes `/usr/share/<name>/sources.spdx.json`
  from `image.yaml`: one SPDX package per `compiledIn: true` extra source,
  with the entry's `purl` (Conan) and `cpe` (one or a list), or else its
  GitHub purl at the commit. `build-image.sh` runs it; each module's
  Containerfile copies it into the image.
- `check-image.sh` rule 20: `purl` and `cpe` only on a compiled-in, tagged
  source, well formed, and at the entry's version.
- `scan-image.sh`: an image with compiled-in sources must carry the list (or
  the gate fails); the list is copied out of the image and given to grype
  (`grype sbom:`, `--only-fixed --fail-on high`, with the VEX file);
  trivy reads it in the image as before. Either scanner fails the gate.
- The gate test (SA-10138): `make test-gate` (`scripts/test-gate.sh`,
  `tests/fixtures/gate-zlib/`), also a job in the images workflow, scans two
  UBI-minimal images that carry only a list: zlib v1.3 must fail with trivy
  naming CVE-2026-22184 (a fixable HIGH filed under zlib itself, not
  minizip), zlib v1.4 must pass. Results, images workflow run
  [47913413840](https://github.com/stakater/hardened-images/actions/runs/47913413840),
  job [146956692117](https://github.com/stakater/hardened-images/actions/runs/47913413840/job/146956692117):
  "zlib v1.3 in the compiled-in sources fails the gate (trivy:
  CVE-2026-22184)", grype on the list "CVE-2026-27171 Medium" (not
  failing on its own: the two databases still disagree on zlib v1.3), "zlib
  v1.4 in the compiled-in sources passes the gate". Locally, trivy reported
  CVE-2026-22184 and CVE-2026-85091 (both HIGH, fixed in 1.3.2 and 1.4) for
  the list, as in step 0.
- valkey-search's zlib: gRPC v1.70.1's submodule v1.3 replaced by v1.4 from
  its own pinned source (`_sources/zlib`), given to gRPC's build with gRPC's
  own `ZLIB_ROOT_DIR` switch; a security deviation in `image.yaml`
  (invariant 1). The first build with the gate then failed on two more,
  both found by grype only: Abseil 20240722.0 (CVE-2025-0838, CRITICAL) and
  c-ares 1.19.1 (CVE-2026-69184, HIGH). Bumped the same way to Abseil
  20250127.2 (`ABSL_ROOT_DIR`) and c-ares v1.34.9 (`CARES_ROOT_DIR`), three
  security deviations in all, each version checked from its header.

Purls and CPEs, looked up 2026-12-07 (Conan Center's recipe list; grype's
database for NVD CPEs):

| Image | Source | purl | CPE | Seen by |
|---|---|---|---|---|
| valkey-json | Valkey 9.2.1 (module header only) | none (no Conan package) | `lfprojects`, `linuxfoundation`, `valkey-io` `:valkey:9.2.1` | grype |
| valkey-json | rapidjson (untagged commit) | GitHub purl only | none | **neither** |
| valkey-search | gRPC v1.70.1 | `pkg:conan/grpc@1.70.1` | `grpc:grpc:1.70.1` | both |
| valkey-search | Abseil 20250127.2 (bumped) | `pkg:conan/abseil@20250127.2` | `abseil:common_libraries:20250127.2` | both |
| valkey-search | protobuf v29.0 | `pkg:conan/protobuf@5.29.0` | `google:protobuf:29.0` | both |
| valkey-search | re2 2022-04-01 | `pkg:conan/re2@20220401` | none in NVD | trivy |
| valkey-search | c-ares v1.34.9 (bumped) | `pkg:conan/c-ares@1.34.9` | `c-ares:c-ares`, `c-ares_project:c-ares` `:1.34.9` | both |
| valkey-search | zlib v1.4 (bumped) | `pkg:conan/zlib@1.4` | `zlib:zlib:1.4` | both |
| valkey-search | GoogleTest v1.18.0 | `pkg:conan/gtest@1.18.0` | none in NVD | trivy |
| valkey-search | HighwayHash (untagged commit) | GitHub purl only | none | **neither** |
| valkey-search | vendored in upstream's tree: ICU 76.1, hnswlib, SimSIMD, Snowball, HdrHistogram_c | not listed | not listed | **neither** (⚠️ follow-up SA-10170: `sbom.vendored`) |

"Seen by" means a database can match it, not that it has advisories:
⚠️ whether GitLab's Conan advisories cover gRPC, Abseil, protobuf, re2,
c-ares or GoogleTest at all was not checked.

CI, images workflow:
- run [47913413840](https://github.com/stakater/hardened-images/actions/runs/47913413840) (zlib v1.4 only): gate self-test
  [green](https://github.com/stakater/hardened-images/actions/runs/47913413840/job/146956692117); valkey-json
  [green](https://github.com/stakater/hardened-images/actions/runs/47913413840/job/146956861630), its gate line "no fixable
  CRITICAL or HIGH vulnerabilities, by trivy and by grype, in the image and
  in its compiled-in sources list"; valkey-search
  [failed the gate](https://github.com/stakater/hardened-images/actions/runs/47913413840/job/146956860128): trivy 0 findings in
  the list (zlib fixed), grype CVE-2025-0838 (Abseil, Critical) and
  CVE-2026-69184 (c-ares, High). zlib v1.4 built and linked with gRPC
  offline ("gRPC built in 1850s").
- run [47926810421](https://github.com/stakater/hardened-images/actions/runs/47926810421) (with the Abseil and c-ares bumps):
  gate self-test [green](https://github.com/stakater/hardened-images/actions/runs/47926810421/job/147004245809); valkey-json
  [green](https://github.com/stakater/hardened-images/actions/runs/47926810421/job/147004425001); valkey-search
  [green](https://github.com/stakater/hardened-images/actions/runs/47926810421/job/147004424738): gRPC built offline in 1480 s
  with all three bumps, the module needs the same libraries and GLIBC_2.36,
  Red Hat's Valkey loads it ("Module 'search' loaded ... version 66304"),
  and the gate passes by both scanners, list included.

Still not seen by the gate (follow-ups): the vendored code above
(SA-10170); whether grype applies VEX to a finding from the list
(SA-10171); the daily re-scan's grype on the list (SA-10172).

### Hermeto and `prefetch: '[]'`

Hermeto 0.64.0 (our pin) refuses an empty list: "InvalidInput: … at least
one package must be defined, got an empty list" (`hermeto fetch-deps
--source ./src … '[]'` on an empty git repository, 2026-12-07). So
`prefetch.sh` does not run it for `[]` (the design above, and the ⚠️ there
resolved): it writes an SPDX document with no packages as
`hermeto-output/bom.json`, an empty `hermeto.env`, and removes `src/.git`.
Rule 6 accepts `[]` only with `build.extraSources`.

### The module check fails on a bad module (red)

The shared-library checks of `images/valkey-json/Containerfile`, run by hand
in the pinned gcc image (amd64) against upstream's own `libjson.so` from
`valkey/valkey-bundle:9.2.0`: "shared libraries needed: ld-linux-x86-64.so.2
libc.so.6 libgcc_s.so.1 libm.so.6 libstdc++.so.6", then "needs
libstdc++.so.6, which Red Hat's Valkey does not have", exit 1. Our build adds
`-static-libstdc++ -static-libgcc -Wl,--exclude-libs,ALL` and passes (CI,
above).

### Proposed ADR-003 revision 11 (not yet in the ADR)

Decision 14, as the spike leaves it (accepted by PR review before the
implementing change merges, CLAUDE.md):

> 14. **C and C++ may be an image's main language, with every dependency a
> pinned source.** The first are Valkey's JSON and search modules (story
> L.2). When upstream fetches its dependencies from git at build time
> (submodules, CMake `FetchContent`, clones in its build scripts), each is a
> `build.extraSources` entry at a pinned commit, checked against its tag or
> marked `untagged` with the reason, and upstream's own offline switches
> point the build at it; nothing is patched (decision 6). A git submodule of
> another source is an entry with `submoduleOf: <parent path>` (or `.`), and
> `fetch-source.sh` fails unless its commit is the one the parent's tree
> records. An image with no package-manager dependencies declares
> `build.prefetch: '[]'` (only with extra sources); Hermeto does not run and
> the dependency SBOM is empty. A build tool missing from the toolchain image
> is built from its own pinned source and not shipped (13 (b)). The build
> checks the module's shared libraries and glibc symbol versions against the
> server it loads into, not UBI (decision 9). `compiledIn: true` marks a
> source that ends up in the shipped artifact, and is listed, with its
> `purl` and `cpe`, in the sources SBOM the image carries, which the CVE
> gate scans with both scanners (ADR-008 revision 4, decision 8; the
> owner's decision of 2026-12-07 on question 6).

## Checks (red first)

Static and unit (`make verify`, `tests/run.sh`), each written first and
seen failing:
- `fetch-source.sh` with fixture repositories (local bare repos, as existing
  cases do): a `submoduleOf` entry at the parent's gitlink commit passes; at
  another commit fails with the "Do not build" message; on a path that is not
  a gitlink of the parent fails; listed before its parent fails; an entry
  without `submoduleOf` on an existing path still fails (unchanged).
- `check-image.sh` rule 20: `submoduleOf` naming no earlier entry, or a path
  outside it, fails; `compiledIn` not a boolean fails.
- `check-image.sh` rule 6: `prefetch: '[]'` with `extraSources` passes;
  without fails; `generic` still fails.
- `prefetch.sh` with `[]`: produces `hermeto-output/bom.json` and
  `hermeto.env`, runs no container (stub engine), removes `src/.git`.
- `scripts/sources-sbom.sh`: a fixture `image.yaml` gives one SPDX package per
  `compiledIn` source and vendored entry, with purl and CPE; none for CMake.
  **Gate test** (`make test-gate`, SA-10138): an image carrying a list with
  zlib v1.3 fails the gate, trivy naming CVE-2026-22184; one with v1.4
  passes. Not CVE-2023-45853: that one is minizip's, and no database files
  it under zlib (question 6).
- `check-image.sh` passes on both new image directories.

Image and end to end (CI, `images.yaml`): both images build with the network
off (`make test-hermetic` unchanged); the shared-library checks in each
Containerfile fail on a deliberate bad input during step 0 (link one against
`libstdc++.so` and see the build fail), recorded with the run; smoke and
functional tests twice, and the mutation; the stack test; both scanners.

Manual, by whoever runs step 0: the five gRPC submodules suffice (the build
proves it); build time recorded; ⚠️ items above resolved or kept with what
would resolve them.

OpenShift: the daily re-test runs both images on the shared OpenShift
cluster; until it has passed there, say "passes the smoke test under
restricted pod security", not "works on OpenShift".

## Human steps and outward-facing actions

- **Licence classification:** done, owner 2026-12-09: ICU/Unicode-3.0, Zlib
  and CC0-1.0/BSD-2 are ✅ Fine (`docs/licences-tldr.md`). The modules' own
  BSD-3-Clause needs no sign-off.
- **GHCR visibility:** done, owner 2026-12-09: `staging.visibility: public`
  for both images.
- **Upstream issues** (a person opens them; read valkey-io's CONTRIBUTING and
  AI policy first): valkey-json, link libstdc++ statically as valkey-search
  does, so it loads into servers without libstdc++ (Red Hat's); valkey-search,
  pin GoogleTest and HighwayHash by commit instead of branch.
- **ADR-003 revision 11** (decision 14) and **ADR-008 revision 4**
  (decision 8): accepted by the owner 2026-12-09, written into the ADRs.
- **Merging** (publishes): the owner.
- **Partner Connect components** for both images: later, by a person; the
  `componentId` stays the placeholder until then.

## One image: valkey (story L.2a, owner's decision 2026-12-09)

The two init-container images above are replaced by one image, `valkey`:
Red Hat's Valkey as the runtime base plus our two modules, loaded by
default. The design sections above stay as the record of how the modules
are built; the build itself moves unchanged into `images/valkey`.

### Why

- **One Red Hat component instead of two.** Each published image is a
  Partner Connect component, an export questionnaire, a registry key and a
  GitHub environment (ADR-002 rev 15). Two module images doubled all of it
  for what a product uses as one thing.
- **One container.** A product runs one image with no init containers and no
  shared `emptyDir` for modules; the pod shape no longer has to be copied
  into every chart.
- **Upstream precedent.** Upstream ships exactly this: `valkey/valkey-bundle`
  is the server with its modules, tagged by the server's version (read
  2026-12-07, Prior art above).
- **Red Hat's base passes preflight's base checks.** Preflight 1.23.0 (our
  pin) run on `hi/valkey:9.2.1` itself, 2026-12-09: `BasedOnUbi`,
  `HasSupportedRedHatBaseImage`, `RunAsNonRoot`, `HasRequiredLabel` pass;
  only `HasLicense` (no `/licenses`) and `HasNoProhibitedLabels` (Red Hat's
  `name`, `vendor`, `maintainer`) fail, and both are ours to fix in our
  layer. `hi/valkey` is a Hummingbird image (`ID=hummingbird`,
  `ID_LIKE="fedora rhel"`), its licence label points at the UBI EULA
  (redistributable).

### What changes

- **Base:** `ARG BASE_REGISTRY=registry.access.redhat.com`,
  `ARG BASE_IMAGE=hi/valkey`, `ARG BASE_TAG=9.2.1@sha256:f3cf0ad3…` (the
  digest `VALKEY_IMAGE` pinned in `tools.env`, which is removed: nothing
  else uses it). ADR-004 revision 4 allows a Red Hat hardened image (`hi/`)
  as the runtime base when the image is that product plus our additions
  built from source; `check-image.sh` rule 26 enforces it.
- **`image.yaml` modelling:** `upstream` is Valkey itself
  (`valkey-io/valkey` 9.2.1, `d1a5517…`, BSD-3-Clause), the server the image
  is. That is the version on every label and in the tag, and
  `test.version` checks `valkey-server --version` names it; the build also
  fails unless the base's server is that version. The source at that commit
  is fetched as the main source: it gives the JSON module its
  `valkeymodule.h` (the `_sources/valkey` entry before) and `/licenses` its
  `COPYING`. The two modules are `extraSources` entries
  (`_sources/valkey-json`, `_sources/valkey-search`, `compiledIn: true`),
  followed by every source they compile in, exactly as the two images had
  them (CMake, rapidjson, gRPC and its submodules, Abseil, c-ares, zlib,
  GoogleTest, HighwayHash), and the three security deviations. Rejected:
  valkey-search as `upstream` (the tag would be `1.3.0-N`, and the version
  check would test a module, not what the image runs).
- **Containerfile:** the JSON build stage and the search `deps` and `build`
  stages, unchanged but for their source paths; one `tools` stage for CMake.
  The modules' shared-library checks stay in the build stages, and are
  repeated in the runtime stage against the real base (its `libc.so.6`
  version, and every library the modules need present in `/usr/lib64`):
  `hi/valkey` has bash, so the check runs on the base itself.
- **Default command:** `hi/valkey`'s entrypoint (`/usr/bin/valkey-server`),
  user (65532), working directory and volume (`/data`) are kept. Its command
  is empty; ours is `--loadmodule /usr/lib64/valkey/modules/libjson.so
  --loadmodule /usr/lib64/valkey/modules/libsearch.so`, JSON first (search
  needs it loaded to index JSON). A product that passes its own arguments
  replaces the command and must repeat the two `--loadmodule` arguments;
  the image's description says so. Not an entrypoint script, as upstream's
  bundle has: it would change Red Hat's entrypoint, and `valkey-server
  --version` (the start-up test) must stay the first argument.
- **Labels:** `name`, `vendor`, `maintainer` and the rest are ours
  (ADR-009, `check-labels.sh`), so `HasNoProhibitedLabels` passes.
- **`/licenses`:** Valkey's `COPYING`, both modules' `LICENSE` (and
  valkey-search's `THIRD_PARTY_NOTICES`), and the licence of every
  compiled-in source.
- **Tests:** `smoke/deploy.sh` runs the image as one pod with its own
  default command (no arguments), an `emptyDir` at `/data`, under
  restricted pod security with no route to the internet; Ready when
  `valkey-cli PING` answers; `MODULE LIST` must name both modules.
  `functional/test.bats` starts its own pod from `TEST_IMAGE` (so the smoke
  test's mutation replaces it) and checks: `MODULE LIST` has `json` 10100
  and `search` 66304; `JSON.SET`/`JSON.GET`/`JSON.ARRAPPEND`; `FT.CREATE ON
  HASH` + `FT.SEARCH` in score order, a key outside the prefix not returned;
  `FT.CREATE ON JSON` + `FT.SEARCH` in timestamp order + `JSON.GET` (the
  stack test's case). Control inside the test: the same image started
  without its default command (no `--loadmodule`) answers `unknown command`
  to `JSON.SET` and `FT.CREATE`, so the commands come from our modules.
  `scripts/functional-lib.sh`'s `valkey_pod` now starts a given Valkey image
  with given arguments instead of copying modules in.
- **Retired:** `images/valkey-json`, `images/valkey-search`,
  `stacks/valkey-modules` (its case is in the functional test now), their
  CI timeouts by name (moved to `images/valkey`). Their GHCR tags stay;
  nothing is deleted from GHCR. Neither was on the approved list.

### The CVE gate on a Hummingbird base (⚠️ open, 2026-12-09)

Scanned locally with the pinned scanners, `hi/valkey:9.2.1` by digest:
trivy 0.76.2 says "Detected OS family=none", "Unsupported os" and scans no
package of the base (exit 0, "Not scanned"); grype v0.122.1 detects
`hummingbird` 20251124 (`idLike` fedora, redhat), matches 7 vulnerabilities
in `filesystem`, `glibc`, `glibc-common`, none fixed, so `--only-fixed
--fail-on high` passes. The gate is unchanged, but for this image's base
only grype looks; both still look at the modules' compiled-in sources. Not
fixed here (it is a change to `scan-image.sh` for every `hi/` base, a
decision for the owner): the options are to fail the gate when a scanner
cannot identify the OS, to accept grype alone for `hi/` bases in ADR-008, or
to wait for trivy to support Hummingbird.

### Trade-offs, accepted by the owner

- One tag for three versions: `9.2.1-<release>` says the server's; the
  modules' versions are in `image.yaml`, in `MODULE LIST`, and checked by
  the functional test.
- A JSON bump rebuilds search too: the image takes about 70 minutes to
  build, every time.
- The server is Red Hat's: a Valkey CVE is fixed by Red Hat's base, through
  a Renovate digest bump, not by us. A Renovate bump of `upstream.version`
  alone fails the build until the base moves to that version too.

### Human steps

- A Partner Connect component for `valkey`, then `redhat.componentId`.
- A GitHub environment `rh-valkey` with `RH_REGISTRY_KEY`, limited to
  `main`, then `rh-login-check` (ADR-002 rev 15, `docs/setup.md`).

## Out of scope

- The Reloader chart's switch from Dragonfly to Valkey: the Reloader team's
  PR, in its repository; and the gateway's decoder change (theirs too).
- `approved/in-use/reloader-enterprise.yaml` (what Reloader runs today):
  follow-up with the Reloader team once the chart switches.
- valkey-bloom and valkey-ldap (in upstream's bundle; the gateway needs
  neither).
- A factory build of the Valkey server (only if step 0 rules out `hi/valkey`).
- arm64 builds (the factory builds amd64 only).
- Other C/C++ images: decision 14 is written for them, but none is admitted
  here.

## Done means

The roadmap's Done line: both module images published, passing on
OpenShift (the daily re-test on the shared OpenShift cluster), on the approved
list; the gateway's repository tests pass against Red Hat's `hi/valkey` with
our two modules (run by the Reloader team, result linked from SA-10080); the
Reloader chart's switch is the Reloader team's PR. Plus:
- step 0 answered with real offline builds, the answers and evidence in this
  doc;
- `make verify` green with the new `tests/run.sh` cases; CI green for both
  images and the stack, functional twice and the mutation;
- the CVE gate shown to see the compiled-in sources, or the owner's recorded
  acceptance of the gap in ADR-003 decision 14 — never a silent pass;
- ADR-003 revision 11 accepted; `docs/references.md` entry 20 (upstream's
  bundle, valkey-search's and valkey-json's offline switches, Konflux's
  submodule clone) and its gap list updated; `README.md` Status,
  `docs/testing.md`, `CLAUDE.md` Layout (new fields `submoduleOf`,
  `compiledIn`, `sbom.vendored`, `scripts/sources-sbom.sh`), the roadmap, and
  `docs/licences-tldr.md` updated;
- every ⚠️ above resolved with its date, or kept with what would resolve it.
