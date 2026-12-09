# L.1 — Rust as an image's main language, starting with Vector

Story: `docs/roadmap.md` L.1 (👍 approved by the owner 2026-12-04: "work on
#122 … and finish them end to end"). Driver: GitHub issue #122, Jira SA-9832.
SCO collects and ships its audit logs with Vector
(`docker.io/timberio/vector:0.61.0-distroless-libc` in SCO's `audit-vector`
chart). Owner, 2026-12-02: the factory builds Vector, for OpenShift and
vanilla Kubernetes alike; Red Hat's Vector is part of OpenShift Logging, for
another purpose, and cannot serve SCO's audit pipeline.

## Why (one paragraph)

Every image so far is a Go program (one with a Rust library as a second
source, function-kcl). Vector is Rust all the way, with C parts built by its
crates (vendored OpenSSL, librdkafka through cmake, protobuf code generated
by `protoc`). The factory's rules still hold: pinned commit, dependencies
prefetched by a typed Hermeto fetcher, no network in the build, every input
pinned by digest, two scanners that must see what was compiled in. Today two
of those are not met for Rust as a main language: there is no template or
rule set for it, and the scanners do not see Rust crates (ADR-003 decision
10, known gap). Shipping Vector without closing the second gap would make
"no fixable critical or high vulnerability" a claim nobody checked.

## Governing constraints

- ADR-002 rule 1 (admission): (a) owner's decision above; (b) **MPL-2.0 needs
  a person's sign-off**: the owner's decision of 2026-12-02 to build Vector,
  confirmed 2026-12-04, is recorded as that sign-off; MPL-2.0 obliges us to
  offer the source of MPL-covered files we ship, which the pinned commit in
  `image.yaml` and the label `com.stakater.upstream.commit` already do
  (`docs/licences.md`); (c) released 2026-11-30 (v0.63.0); (d) SCO.
- ADR-003: pinned commit; Hermeto `cargo` fetcher on upstream's committed
  `Cargo.lock`; `--network=none`; **no generic fetcher** (rule 6).
- ADR-004: every base and toolchain image pinned by digest; decision 9: the
  binary must run on the UBI runtime's glibc.
- ADR-008: two scanners; ADR-010: functional test with a control, re-run,
  mutation, upgrade test (Vector keeps no state SCO relies on across
  restarts beyond its buffer; see Design).

## Prior art

- **Red Hat OpenShift Logging** (read 2026-12-04, `ViaQ/vector` branch
  `v0.57.0-rh`, `Dockerfile`, `Dockerfile.art`, `Makefile`): a UBI 9 builder
  with `cmake`, `perl` and `gcc-c++` from RPMs and Rust from `rust-toolset`,
  `cargo build --release --offline` with **their own, smaller** feature list,
  and `protoc` **downloaded** by upstream's `install-protoc.sh`. No `.tekton/`
  in that repository. So it is no reference for `protoc` offline, nor for the
  features; it is for the UBI runtime and the offline cargo build
  (`docs/references.md` §15).
- **Chainguard/Wolfi** builds `vector` with `cargo-auditable`, so scanners
  read the crates from the binary. ⚠️ Not re-read: `wolfi-dev/os` has no
  `vector.yaml` at its root any more (404, 2026-12-04); finding the current
  file would resolve this.
- Vector's own release builds, confirmed 2026-12-04 in its `Makefile`
  (`target/%/vector`): `cross build --release --target
  x86_64-unknown-linux-gnu --no-default-features --features
  target-x86_64-unknown-linux-gnu`, `CFLAGS=-g0 -O3`, the release profile
  (fat LTO, one codegen unit), `protoc` 21.12, `cmake` from cross-rs' image.

## Design

**Step 0, spike (red first):** can Vector v0.63.0 build offline here?
Answers needed, each shown with a real build:
1. **Toolchain:** Rust 1.100 (upstream's `rust-toolchain.toml`), pinned by
   digest; Debian-based like function-kcl's, or UBI-based if `protoc`/`cmake`
   must come as RPMs.
2. **`protoc`, `cmake`, `perl`:** from the toolchain image if it has them;
   else Hermeto's **rpm** prefetch (a typed fetcher, allowed) on a UBI-based
   build stage, as Red Hat does; never the generic fetcher.
3. **Features:** exactly upstream's release feature set for x86_64 Linux,
   so the binary is upstream's product, not a cut-down one.
4. **glibc:** the binary passes decision 9's check on UBI 9.

**Then the image** (`images/vector/`, via the add-image skill and a new
`scripts/templates/rust/`):
- `image.yaml`: `prefetch: [{"type": "cargo", "path": "."}]` (plus `rpm` if
  step 0 needs it); `staging.visibility: public` (owner, 2026-12-04);
  consumers SCO.
- **The CVE gate sees the crates** (check-image rule 25): the binary is
  built with `cargo auditable`, and the image carries upstream's exact
  `Cargo.lock` at `/usr/share/vector/Cargo.lock`. Changed 2026-12-04 from
  "lockfile only": trivy 0.76.2 reads a `Cargo.lock` in an image (1,293
  crates) but syft 1.57.2, grype's cataloger, reads none (0), only the data
  cargo-auditable writes into a binary. cargo-auditable is therefore built
  from its pinned source (v0.7.8) in the tools stage, with its crates
  prefetched by `cargo`.
- **Functional test** (bats): SCO's own pipeline shape. An `http_server`
  source receives audit events, a VRL `remap` transforms them, a `filter`
  drops what SCO drops, an `aws_s3` sink writes to an S3-compatible store
  pinned in `tools.env`, and `prometheus_exporter` exposes
  `internal_metrics`. Control: the bucket is empty before; a filtered event
  never arrives. Re-runnable, and fails with the do-nothing stand-in.
- **Upgrade test:** Vector's disk buffer on a PVC: events accepted by the
  previous release while the sink is down are delivered by the new build
  after it takes over the volume.

**Not changing:** the pipeline's gates; Go images.

## Spike results (step 0), 2026-12-04: blocked on Hermeto

Update, 2026-12-04: unblocked by the owner's decision to run a patched
Hermeto (ADR-003 decision 12, `tools/hermeto/`, #225; `tools.env` pin #236).
The fix is offered upstream as hermetoproject/hermeto#1876; issue #221
tracks returning to upstream's release.

Evidence: PR #179, images workflow run 47296932742, job 144929569071 (the
`images/vector` job at commit 053e244), and the local checks named below.
Vector was built in CI only, because the local machine was shared and overloaded.

| Question | Answer | Evidence |
|---|---|---|
| Tag and commit | v0.63.0 = `62db166791160b8fc567e127fc2bd4de55cfe665`; fetch-source confirmed the tag in CI | `git ls-remote`; CI log "fetch-source: ... v0.63.0 @ 62db166" |
| 1. Toolchain | `docker.io/library/rust:1.100.0-bookworm@sha256:75d26c23...`, upstream's `rust-toolchain.toml` (1.100.0). It has gcc, g++, make, perl, autotools, git and python3. It has **no cmake and no protoc**, and no bison | `docker run ... which cmake protoc perl ...` |
| 2. protoc, cmake, perl | perl: in the Rust image (openssl-src needs it). cmake and protoc: built from pinned sources (`build.extraSources`) in a tools stage: protobuf v21.12, which is upstream's own protoc version, and CMake v3.31.12, the newest 3.x (CMake 4 refuses librdkafka's `cmake_minimum_required(3.2)`). Not rpm: UBI 9's repositories have `cmake` 3.31.8 but no `protobuf-compiler` and no bison. Not a crate that vendors protoc: none is in upstream's lockfile. Not generic. Which crates need them: cmake only `rdkafka-sys` (`cargo tree -i cmake`); protoc `prost-build` and `tonic-prost-build` (Vector, opentelemetry-proto, vector-api-client, databricks-zerobus-ingest-sdk). `krb5-src` builds only the libraries, which avoids yacc (its build.rs) | built in CI with the factory's patched Hermeto (PR #179, 2026-12-05) |
| 3. Features | Upstream's release set for x86_64 Linux: `--no-default-features --features target-x86_64-unknown-linux-gnu`. That is `target-base` (the api client, `rdkafka?/cmake_build` and dnstap), plus `tikv-jemallocator`, plus `vendored` (gssapi-vendored: libsasl2 and krb5 built from source). With the release profile (fat LTO, one codegen unit), `CFLAGS=-g0 -O3` and `--target x86_64-unknown-linux-gnu`, as in upstream's Makefile `target/%/vector` | Containerfile; built in CI (PR #179) |
| 4. glibc | The Containerfile checks that the newest glibc symbol is at most 2.34 and that the only shared libraries needed are ld-linux, libc, libm, libgcc_s and libz. All of them are in UBI 9 minimal (glibc 2.34, zlib 1.2.11, checked). The runtime stage then runs `vector --version` | the check passed in CI (PR #179) |
| Scanners see crates | trivy 0.76.2 reads a `Cargo.lock` in an image (1,293 crates); syft 1.57.2 (grype) reads none. So the image has both: cargo-auditable (v0.7.8, built from its pinned source, its crates prefetched with `cargo`) and the shipped lockfile. check-image rule 25 requires both | local scan of a UBI image holding Vector's Cargo.lock |
| Build time | About 46 minutes for the whole job, build and tests (PR #256, 2026-12-05). The job timeout stays at 240 minutes for `images/vector` only | run 47517430080 |

**Blocker (resolved 2026-12-04 by a patched Hermeto, ADR-003 decision 12; dropping it is #221, SA-9934).** The prefetch failed before any build:

    ValueError: Invalid purl: version argument must be a string: {'workspace': True}.

Hermeto's `cargo` fetcher (`_resolve_main_package` in
`hermeto/core/package_managers/cargo/resolver.py`) reads the version from
`[workspace.package]` only when `package.version` is missing. Vector's root
`Cargo.toml` has `version.workspace = true`, which TOML reads as a table,
and Hermeto puts that table into the purl. The same code is in 0.64.0 (our pin),
0.65.1 (the newest release) and main (a7c3a30, read 2026-12-04). Within
the factory's rules there is no way round it. Vector's `Cargo.toml` may not
be patched: patches may only bump dependencies or add lockfiles. The tool may
not be patched or unpinned, and the generic fetcher is not allowed. A
temporary rewrite of the file in `prefetch.sh` was tried (d9e52bb). It was
reverted because it changes the rules. Next, a person opens the issue and offers the fix drafted in
`l1-hermeto-cargo-workspace-version.patch`. Once a Hermeto release has the fix,
Renovate bumps `HERMETO_IMAGE` and the spike continues from the build.

## Checks (red first)

- `tests/run.sh`: check-image accepts `cargo` as the only prefetch type for
  `kind: container`; a Rust image without a shipped `Cargo.lock` (or
  auditable data) fails; the template scaffolds and passes once filled in.
- The spike's build log is the evidence for step 0.
- CI: the vector job green with the functional test (twice), mutation and
  upgrade lines; both scanners report the crates (a known-vulnerable crate in
  a fixture lockfile must be found).

## Human steps and outward-facing actions

- Merging (publishes): the owner (authorized for this story's PRs when green).
- Partner Connect component: later, by a person.

## Out of scope

- cargo-auditable (later improvement, above).
- Other Rust images.
- SCO's move from 0.61.0 to the factory's v0.63.0: SCO's chart change (SA-9832).

## Outcome (2026-12-06)

Done. `vector:v0.63.0-1` is published, signed and on the approved list
(`approved/images.yaml`); SCO's in-use entry moved to group `factory` (#265).
Evidence:
- PR build (#256): functional test twice, the do-nothing control, and the
  upgrade test from the published release (disk buffer handed over, events
  delivered), all green.
- Daily re-test on 2026-12-05: 16 of 16 on kind, 18 of 18 on the shared
  OpenShift cluster (Kubernetes v1.34.9), under restricted pod security with
  no route to the internet. That is "passes the smoke and functional test on
  OpenShift", not a production OpenShift install of SCO's audit pipeline.
- Kept open: #266, the re-test of 2026-12-06 failed on kind (Vector started
  but its metrics port refused the readiness probe), cause not yet known;
  the ⚠️ on Chainguard's file above (re-read it at the next bump); the
  patched Hermeto (#221); SCO's chart move (SA-9832).

## Done means

The spike answered with a real offline build; `images/vector` green in CI
with functional (twice), mutation and upgrade; both scanners see the crates;
published; on the approved list, SCO's in-use entry moved; ADR-003 revised
for Rust as a main language; this doc, the roadmap and `docs/testing.md`
updated; ⚠️ marks above resolved or kept with what would resolve them.
