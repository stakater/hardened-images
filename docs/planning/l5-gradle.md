# L.5 — Java (Gradle) as an image's main language

Story: `docs/roadmap.md` L.5 (👍 Approved by the owner 2026-12-26: "yes,
approve the Gradle story and build it fast"). Jira SA-10931. Driver: Kafka UI
(SA-10930, `kafbat/kafka-ui` v1.5.1) and OpenSearch (SA-10928, 3.10.1) build
with Gradle; the factory builds Java only through Maven (story L.3, ADR-003
decision 18). Decision: ADR-003 revision 20, decision 21. Prior art:
`docs/references.md` §38.

## Why (one paragraph)

Kafka UI and OpenSearch cannot be admitted: both build with Gradle, neither
commits a `gradle.lockfile` or `gradle/verification-metadata.xml` (checked
2026-12-26 at Kafka UI v1.5.1, commit `d769a0848f3b161ff3bcbcea7f3913df5f38160b`,
and OpenSearch 3.10.1, commit `8f41a7a09efd4fc25dfb52f8fa392a1bb930c260`), and
Hermeto, the only prefetcher the factory runs (ADR-003 decision 2), has no
Gradle fetcher (0.64.0; hermetoproject/hermeto#1561, open). Building them
anyway would mean a networked build (ADR-003 decision 3) or a mechanism with
no reference (ADR-002 rule 7). L.3 already solved the same problem for Maven
by recording one networked build in CI; this story does the same for Gradle,
so both images, and later Gradle projects, can follow.

## Governing constraints

- ADR-002 rule 2: built from source at the pinned commit; nothing upstream
  built is re-shipped. Every module of the project is compiled here.
- ADR-002 rule 7: the mechanism copies `docs/references.md` §38; what has no
  reference is named in ADR-003 decision 21 as a risk.
- ADR-003 decision 3: the image's build runs with `--network=none`. The only
  networked steps are the recording (a manual workflow, never in a build) and
  Hermeto's prefetch.
- ADR-003 decision 4: no `generic` download, except a decision 16 build tool
  (Gradle itself) and a decision 18 (f) recorded download (rule 33).
- ADR-003 decision 6: no patch to a build script. The repositories are
  replaced by an init script, which changes no file of upstream's.
- ADR-003 decision 16 and check-image rule 29: Gradle's zip and signature in
  `artifacts.lock.yaml`, the key committed, `gpgv` in the build, nothing of
  the zip shipped.
- ADR-003 decision 18 (c): the record's format, its OCI image, its pin by
  digest, and its `check` are L.3's, reused.
- ADR-004: the JDK is a toolchain image pinned by digest, the
  Containerfile's `ARG` default the single source of truth.
- CLAUDE.md boundaries: the workflow pushes to GHCR, so it is outward-facing;
  an agent never runs it. Workflows use only `stakater/actions` pinned by SHA
  (`docs/hardened-actions.md`).

## Prior art

`docs/references.md` §38, read 2026-12-26: Gradle's dependency verification
(`--write-verification-metadata sha256`, strict verification) and its init
script that removes every repository but one; Debian's gradle-debian-helper
(`gradle --offline` against one local Maven-layout repository for projects,
build scripts and plugins); Nixpkgs' Gradle setup hook (record one networked
build, refuse snapshots, build offline from the record); Hermeto's `x-maven`
source; L.3's `maven-lockfile.sh`. Fedora retired Gradle (no reference).
Konflux has no Gradle support (it is Hermeto's). gradle/gradle#37729: Gradle
does not record which repository a file came from.

Not found: a reference that records from Gradle's own cache and replays
through Hermeto. That is the risk decision 21 names.

## Design

### `image.yaml`

```yaml
build:
  prefetch: '[]'        # or the image's other fetchers (pnpm for a frontend)
  gradle:
    # The record (ADR-003 decision 21 a): from gradle-lockfile.yaml, run <id>.
    lockfiles: ghcr.io/stakater/lockfiles/<name>@sha256:<64 hex>
    # Only these, in this order; scripts/gradle-init.gradle replaces the rest.
    repositories:
      - https://maven-central.storage-download.googleapis.com/maven2
      - https://plugins.gradle.org/m2
    # Each Gradle build, in order, with one Gradle user home. A path is in the
    # source: "." or an extra source (OpenSearch's plugins).
    builds:
      - path: .
        args: [":api:bootJar", "-x", "test"]
  buildTools:
    - name: gradle
      version: 9.2.0                      # what the wrapper names
      tarball: gradle-9.2.0-bin.zip
      key: keys/gradle.asc
      fingerprint: 1BD97A6A154E7810EE0BC832E2F38302C8075E3D
      reason: >-
        Gradle runs the build; no typed fetcher or UBI repository has it, and
        its wrapper downloads it. Its signed distribution (decision 16, 21 c).
```

`artifacts.lock.yaml` lists `gradle-9.2.0-bin.zip` and
`gradle-9.2.0-bin.zip.sig` (the URL of the `.asc`), each by sha256.

### `scripts/gradle-init.gradle` (new)

Applied with `--init-script` in both the recording and the offline build.
Takes `-Dfactory.gradle.repositories=<url>[,<url>]`, removes every other
repository from `pluginManagement`, settings-level dependency resolution,
every `buildscript` and every project (when settings allow project
repositories), and adds the given ones as `factory0`, `factory1`, ... A local
`file:` repository (mavenLocal) is kept.

### `scripts/gradle-lockfile.sh` (new, copies `maven-lockfile.sh`)

- `images/<name> <out-dir>`: `fetch-source.sh`; Gradle's zip by the lock's
  sha256 (fails on another), unpacked, and its version must be the one each
  build's wrapper names; the JDK from `ARG JDK_IMAGE` and `ARG JDK_TAG` (by
  digest); then each build with `gradle --no-daemon --console=plain -g <home>
  --init-script ... --write-verification-metadata sha256
  -Dorg.gradle.java.installations.auto-download=false -Dmaven.repo.local=<m2>
  <args>`, on linux/amd64; then `record`; `maven-lockfile.sh check`; the
  summary; `PROVENANCE.json`; `pack`; with `GRADLE_LOCKFILE_PUSH`, the push.
- `record <gradle home> <name> <version> <repository>...`: every file of
  `caches/modules-2/files-2.1`, its SHA-1 checked against its directory,
  its URL the first repository whose `.sha1` matches (or whose file has the
  same sha256). Fails on an unknown file, a SNAPSHOT, a provisioned JDK.
- `unpack <tar> <src> <build path>...`: only `lockfile.json`,
  `PROVENANCE.json` and one `verification-metadata-<n>.xml` per build, plain
  files; the lockfile to `<src>/.hermeto-gradle/`, each verification file to
  `<src>/<path n>/gradle/verification-metadata.xml` (refused if upstream has
  one).

### `.github/workflows/gradle-lockfile.yaml` (new, copies `maven-lockfile.yaml`)

`workflow_dispatch` with `image`; `contents: read` at the top, `packages:
write` on the one job; `harden-runner`, `checkout` (no credentials),
`docker-login` to GHCR with `GITHUB_TOKEN`, the script with
`GRADLE_LOCKFILE_PUSH=ghcr.io/stakater/lockfiles/<image>`, the summary, the
artifact. Only `stakater/actions` at the SHA `maven-lockfile.yaml` pins.

### `scripts/prefetch.sh`

Reads `build.gradle.lockfiles` and the build paths with the same one `yq`
call; fetches the image by digest with `crane export`; `gradle-lockfile.sh
unpack`; adds `{"type": "x-maven", "path": ".hermeto-gradle"}`; copies
`scripts/gradle-init.gradle` to `<ctx>/gradle-init.gradle` for the
Containerfile to `COPY`.

### `scripts/check-image.sh` rule 43

`build.gradle.lockfiles` by digest; `repositories` non-empty, each `https://`;
`builds` non-empty, each with `path` and non-empty `args`; a `gradle` entry in
`build.buildTools`; not both `build.maven` and `build.gradle`; no `./gradlew`
in the Containerfile; each line that runs `gradle` has `--offline`,
`--init-script /tmp/gradle-init.gradle` and
`factory.gradle.repositories=file:///tmp/hermeto-output/deps/maven`.

### No template

L.3 added no Maven template to `scripts/templates/`, and `new-image.sh` has
no Java language; a Gradle image is written by hand from this plan, as
Keycloak and Operaton were. Its Containerfile has a `gradle-dist` stage
(`gpgv`, then unzip into `/opt/gradle`), a build stage on the JDK image that
copies Gradle from it and runs the offline build, and the runtime stage;
rule 29 then holds unchanged, because only `gradle-dist` reads
`deps/generic`.

### Not changing

`maven-lockfile.sh`, decision 18, rules 29, 33, 34, Hermeto, `new-image.sh`, `build-image.sh`
(the init script comes with the prefetch), `fetch-source.sh`.

### The two first users (what each image's own pull request needs)

- **Kafka UI** (SA-10930): Gradle 9.2.0 (`gradle-9.2.0-bin.zip`, no
  `distributionSha256Sum` upstream). The frontend (pnpm) in its own stage
  with Hermeto's `pnpm` fetcher and a pinned Node image (decision 8), the
  Gradle node plugin's tasks left out of the Gradle build's arguments; the
  generated API client: openapi-generator through Gradle (in the record) or
  openapi-generator-cli's JAR as a `build.downloads` entry (decision 18 f).
  ⚠️ To read in its build: which repositories it needs beyond Maven Central
  and the plugin portal (a Confluent repository for the schema registry
  client is likely), and its JDK version (`.java-version`).
- **OpenSearch** (SA-10928): Gradle 9.7.1 (upstream names `-all`; the image
  uses `-bin` and records the difference); its `runtime-jdk-provision.gradle`
  JDK pointed at the toolchain by upstream's own switch (⚠️ to confirm:
  `RUNTIME_JAVA_HOME`, or `-Druntime.java`); the bundled plugins as extra
  sources, each a `builds` entry after the core's, the core published to
  mavenLocal first (kept by the init script). ⚠️ To check: that OpenSearch's
  own build tooling (`build-tools`, an included build) resolves through the
  same init script.

## Checks (red first)

All in `tests/run.sh`, unit level, written failing before the change:

- `gradle-lockfile record`, on a fixture Gradle cache and two fixture
  repositories served as `file://` (curl reads them): names each file at the
  first repository whose `.sha1` matches; a file whose `.sha1` differs is
  taken from the next repository; a repository with no `.sha1` is matched by
  sha256; a file no repository has fails, naming it; a SNAPSHOT fails; a cache
  directory that is not the file's SHA-1 fails; a provisioned JDK fails; an
  empty cache fails; the result passes `maven-lockfile.sh check`.
- `gradle-lockfile unpack`: places the lockfile and each verification file;
  refuses another file, a link, a missing or extra verification file, a
  lockfile without a checksum, an upstream verification file, a missing build
  path, a source that already has `.hermeto-gradle`.
- `gradle-init.gradle`: present, removes repositories with `remove`, keeps
  `file:` ones (a static check; it runs only in a Gradle build).
- check-image rule 43: a good fixture passes; each broken field fails with
  "rule 43".
- `gradle-lockfile.yaml`: only `stakater/actions` by SHA (the existing
  workflow checks), `contents: read` at the top and `packages: write` only on
  its job, actionlint and zizmor clean.

Manual, by a person after merge (outward-facing): run `gradle-lockfile.yaml`
for Kafka UI on its branch, pin the digest; Kafka UI's own pull request is
the end-to-end evidence (prefetch, offline build, scanners).

Done locally before the pull request, as step 0 (evidence, not a check): the
init script and the record on a small Gradle 9.2.0 project with a plugin
from the plugin portal and a dependency from Maven Central, then the offline
build against the replayed repository (results in the pull request).

## Human steps and outward-facing actions

- Review and merge PR 1 (this plan, ADR-003 revision 20, references §38)
  before PR 2 (the mechanism) merges.
- After PR 2 merges: a person runs
  `gh workflow run gradle-lockfile.yaml --ref <Kafka UI's branch> -f image=kafka-ui`
  and pins the digest the summary names. An agent never runs it (it pushes
  to GHCR).
- The `ghcr.io/stakater/lockfiles/<image>` package is created by the first
  push (as for Maven); nothing to set up.

## Out of scope

- Admitting Kafka UI (SA-10930) or OpenSearch (SA-10928): each in its own
  pull request, by `/add-image`.
- A Hermeto Gradle fetcher (hermetoproject/hermeto#1561): when it ships, a
  follow-up moves Gradle images to it.
- Gradle's dependency locking (`gradle.lockfile`): it pins versions, not
  files and checksums, and does not cover plugins or build scripts.
- Signature verification of dependencies (`sha256,pgp`): Maven Central's
  signatures are not uniformly present; checksums only, as L.3.
- `new-image.sh` support for a `gradle` language, and a template (none for
  Maven either).

## Done means

The roadmap's Done line, and: `make verify` and the full `tests/run.sh`
green; shellcheck (with `scripts/lib.sh`), actionlint and zizmor clean on the
new files; CLAUDE.md's Layout and Testing tables, the README's script list and
`/add-image` name the Gradle mechanism; SA-10930 has a note of what Kafka UI
then needs.
