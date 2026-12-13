# L.3 — Java (Maven) as an image's main language, starting with Keycloak

Story: `docs/roadmap.md` L.3 (👍 approved by the owner 2026-12-07). Driver:
the owner, 2026-12-06: "a Stakater build for Keycloak, like the Red Hat build
of Keycloak"; Jira SA-10081. Research for this doc was done on 2026-12-07
against Keycloak 26.8.2 and Hermeto 0.64.0 (the version our patched Hermeto
is built from, `tools.env` `HERMETO_IMAGE`).

## Why (one paragraph)

SCO runs the Red Hat build of Keycloak (RHBK) on OpenShift. RHBK's image
needs a Red Hat login: Red Hat's catalog API reports
`registry.access.redhat.com/rhbk/keycloak-rhel9` with `requires_terms: true`
(read 2026-12-07). Every SCO image on vanilla Kubernetes must pull without a
Red Hat login. Upstream's image (`quay.io/keycloak/keycloak`) is pulled by tag
from a public registry and is not rebuilt, scanned or patched by us. So SCO
on vanilla Kubernetes has no Keycloak it may ship. Keycloak is also the
factory's first Java program. Every image so far is Go, Rust, or a JavaScript
UI built in a stage of a Go image. Java brings things the factory has not
handled: a Maven build, a Maven dependency fetcher that Hermeto marks
experimental, and a JVM as the runtime. Without this story there is no hermetic
Keycloak, and no rule set for the next Java image.

## Governing constraints

- **ADR-002 rule 1 (admission).** (a) The owner decided on 2026-12-06. (b) The
  licence is Apache-2.0, which is ✅ Fine in `docs/licences-tldr.md` and needs
  no sign-off. The bundled libraries are another matter; see Human steps.
  (c) Maintained: 26.8.2 was released 2026-11-05. (d) The consumer is SCO.
- **ADR-002 rule 2 / invariant 1.** Build from source at the pinned commit.
  Never re-layer upstream's `keycloak-26.8.2.tar.gz`, which is what upstream's
  own Containerfile does (`ADD $KEYCLOAK_DIST`). The only allowed deviations
  are dependency-only patches and a lockfile of our own (ADR-003 decisions 6
  and 10a).
- **ADR-002 rule 7 / invariant 6.** No reference builds Keycloak offline with
  Hermeto (see Prior art). The ADR-003 revision must name that as a risk, and
  `docs/references.md` gets a new section.
- **ADR-003 decisions 1–4 / invariant 2.** Pinned commit, typed fetchers only,
  and `--network=none`. Maven's wrapper (`./mvnw` downloads Maven) and
  frontend-maven-plugin (downloads Node and pnpm) must not run.
- **ADR-003 decision 5.** No `microdnf install` in the build. Upstream's
  image installs `java-21-openjdk-headless` with `dnf` (`quarkus/container/ubi-null.sh`).
  We may not do that, so the JVM comes from the runtime base (ADR-004).
- **ADR-003 decisions 8 and 11 (revision 10 exception).** The admin console,
  account console and theme vendor bundle are built with pnpm in their own
  stage. pnpm comes from our own lockfile. Upstream names pnpm by version
  only (`js/package.json` `"packageManager": "pnpm@11.1.1"`, no hash), exactly
  the OpenBao case, so check-image rule 24 applies.
- **ADR-003 decision 10 (a).** Keycloak commits no Maven lockfile, so we add
  one through a `kind: lockfile` patch.
- **ADR-004 / invariant 3.** Every base and toolchain image is pinned by digest.
  The runtime is a UBI application image (revision 3 clause; see Design for
  the wording it needs).
- **ADR-008 / invariant 7.** Two scanners must pass. CVE exceptions are
  OpenVEX statements only.
- **ADR-009.** Labels as in every image. The display name is "Stakater build of
  Keycloak"; never imply Keycloak or Red Hat backs it (`docs/licences-tldr.md`).
- **ADR-010.** A functional test with a control, run twice, the do-nothing
  mutation, and the version and bad-config checks (rules 22 and 23). Plus an
  upgrade test, because SCO moves a live database onto this image.
- **ADR-011.** Once published, the image goes on the approved list and SCO's
  in-use file is updated.
- **Invariant 8 / CLAUDE.md.** Do not say "certified", "FIPS" or "works on
  OpenShift" beyond what the tests show.
- **Public repository.** Name no private repository. SCO's charts are cited
  by chart name only, as `approved/in-use/sco.yaml` does.

## Prior art

| Source (read 2026-12-07) | What it does | What we copy |
|---|---|---|
| Keycloak `docs/building.md` at 26.8.2 | "To build only the server: `./mvnw -pl quarkus/deployment,quarkus/dist -am -DskipTests clean install`"; output in `quarkus/dist/target` (`assembly.xml` writes `zip` and `tar.gz`) | The module selection and the output. **Not** `clean`: `js/pom.xml` cleans `apps/*/target`, which is where pnpm writes the UIs |
| Keycloak `quarkus/container/Dockerfile` at 26.8.2 | Downloads the release tarball, `dnf`-installs `java-21-openjdk-headless glibc-langpack-en findutils` into a ubi9-micro rootfs, `/opt/keycloak` owned `1000:0` and `chmod -R g+rwX`, `mkdir data`, `USER 1000`, `LANG=en_US.UTF-8`, `KC_RUN_IN_CONTAINER=true`, ports 8080/8443/9000, entrypoint `/opt/keycloak/bin/kc.sh`. It does not run `kc.sh build` | The layout, user, env, ports and entrypoint, exactly. Not the download and not the in-build `dnf` |
| Keycloak `js/pom.xml` at 26.8.2 | frontend-maven-plugin 1.15.0 `install-node-and-pnpm` (Node `v24.9.0`, pnpm `11.1.1`), then `pnpm install --prefer-offline --frozen-lockfile --ignore-scripts`, then `pnpm build` (wireit). Vite writes into `js/apps/*/target/classes/theme/...` and `js/themes-vendor/target/classes/...`, which the modules' jars pick up | The same two pnpm commands in a UI stage. Maven then runs with `-Dskip.installnodepnpm=true -Dskip.pnpm=true` (property names read in the plugin's `InstallNodeAndPnpmMojo`/`PnpmMojo` at tag `frontend-plugins-1.15.0`) |
| RHBK, Red Hat's catalog API (Pyxis) for `rhbk/keycloak-rhel9`, image `26.6-26` and `26.4-31` | Description: "Red Hat Build of Keycloak on OpenJDK … based on the Red Hat Universal Base Image 9 Micro". Entrypoint user `1000`; env `LANG=en_US.UTF-8`, `KC_RUN_IN_CONTAINER=true`. 44 RPMs, including `java-21-openjdk-headless-21.0.13.1.2`. Streams `26.0`, `26.2`, `26.4`, `26.6` | Proof that RHBK is upstream's container shape. "Like RHBK" therefore means: UBI 9, Red Hat's OpenJDK 21 RPM, user 1000, the same env and entrypoint |
| Red Hat, "Red Hat build of Keycloak Component Details" (access.redhat.com/articles/7027683) | 26.6.z = Keycloak 26.6.2, Quarkus 3.33.1; 26.4.z = Keycloak 26.4.12, Quarkus 3.27.3 | That RHBK trails upstream by a minor (26.6 against upstream's 26.8) |
| Chainguard / Wolfi `keycloak-26.3.yaml` (wolfi-dev/os at `917e0d5`, 2025-10-01; removed from that repository 2025-10-03, so it is the last public version) | Builds from a pinned commit with `./mvnw clean install -DskipTests -Dmaven.test.skip=true -DskipITs -DskipProtoLock=true -Pdistribution`, **with network**. Bumps vulnerable dependencies with `maven/pombump` (`pombump-deps.yaml` and `pombump-properties.yaml`). OpenJDK 21. Tests `kc.sh --version` and `start` in production mode | `-DskipProtoLock=true` (Keycloak's own docs say the proto-lock check can fail behind proxies). pombump as the reference for a Java CVE patch (ADR-003 revision, point 5). Not the networked build |
| Hermeto 0.64.0 `x-maven` (`hermeto/core/package_managers/maven/`) and its e2e scenario `tests/integration/maven/scenarios/maven_e2e` | Reads `<path>/lockfile.json`, in the format of chains-project/maven-lockfile (the scenario's lockfile was made by maven-lockfile 5.16.0). Downloads every `resolved` URL, plus the `.pom` beside every `.jar`, and checks each against the lockfile's checksum. Writes a `settings.xml` with `<offline>true</offline>`, a `mirrorOf *` file mirror and `maven.test.skip=true`, and sets `MAVEN_ARGS=-s …/settings.xml`. The scenario builds with `maven:3.9-eclipse-temurin-21` and `mvn package` | The prefetch type and the lockfile format |
| chains-project/maven-lockfile README (latest v5.19.1, 2026-11-27) | `mvn io.github.chains-project:maven-lockfile:generate` writes one `lockfile.json` **per module**. `includeMavenPlugins` and `includeMavenExtensions` default to true. `hermetic=true` (**experimental**) also records artifacts that are resolved dynamically during a real build, which a POM does not declare | The generator for our lockfile |

**Not found:** any public offline (hermetic) build of Keycloak. Not in Konflux, not
in Hermeto's examples, and the last public Chainguard build used the network.
Red Hat's productised build of RHBK is not public. Bitnami was not read. That
gap is the risk the ADR-003 revision accepts (ADR-002 rule 7).

## Design

### Step 0: spike (red first). Can Keycloak 26.8.2 build offline here?

Each answer comes from a real build, recorded in this doc as L.1 did, before
`images/keycloak` is opened for review:

1. **Lockfile.** Run maven-lockfile `generate`, pinned to an exact version, at
   commit `e514445f…` with `-pl quarkus/deployment,quarkus/dist -am`. Record how
   many module `lockfile.json` files it writes and how big they are. Try with
   and without `-Dhermetic=true`. ⚠️ Unknown: the module count, which sets the
   number of `x-maven` prefetch entries; and whether a patch of that size is
   acceptable in the repository.
2. **Quarkus' build-time resolution.** `quarkus/server` runs
   `quarkus-maven-plugin:build`, which resolves each extension's `-deployment`
   artifacts itself. ⚠️ It is not known whether these are all in the
   lockfile, either because `quarkus/deployment` declares them or through
   `hermetic=true`. The offline build answers it. If anything is missing and
   cannot be recorded by maven-lockfile, **stop**: do not add a `generic`
   fetch or a hand-made repository.
3. **Core extension.** Upstream's `.mvn/extensions.xml` loads
   `org.apache.maven.extensions:maven-build-cache-extension:1.2.0`. Hermeto
   0.64.0 does not download a lockfile's `mavenExtensions` (no such field in
   `models.py`, also not on main as of 2026-12-07). ⚠️ It is unknown whether
   Maven, offline, stops or only warns when that extension is missing. If it
   stops, the extension's artifacts go into our lockfile as entries Hermeto does
   fetch. `.mvn/` is not edited.
4. **Non-jar artifacts.** Hermeto fetches a `.pom` only for `.jar` artifacts.
   ⚠️ Unknown whether the build resolves any `zip`/`tar.gz`-typed dependency
   whose POM would then be missing offline.
5. **Maven version.** The toolchain's Maven is 3.9.9 (RPM in `ubi9/openjdk-21`),
   but upstream's wrapper names 3.9.16. There is no enforcer rule in
   `pom.xml`. ⚠️ Not yet built with 3.9.9.
6. **UI.** Hermeto's `pnpm` fetcher on `js/pnpm-lock.yaml` (1,004 packages,
   with `esbuild` and `@swc/core` native optional packages). pnpm 11.1.1 is
   under ADR-003 decision 8's 11.x ceiling. `pnpm install --frozen-lockfile
   --ignore-scripts` then `pnpm build`, offline.
7. **The antrun step.** `js/pom.xml` runs `maven-antrun-plugin` to `chmod`
   `js/node/node_modules/pnpm/bin/pnpm.cjs` in `initialize`. With the plugin
   skipped, that file does not exist. ⚠️ Unknown whether Ant's `chmod` fails on
   a missing file. If it does, the UI stage leaves pnpm at that path; we do not
   use `-Dmaven.antrun.skip`, which would skip every antrun execution.
8. **Time, memory and disk** of the Maven and pnpm stages on a GitHub runner.
   ⚠️ Unknown. The job timeout is 45 minutes unless raised by name, as for
   Vector (ADR-003 decision 13 d).

### The image: `images/keycloak/`

Scaffold it with the add-image skill. There is no Java template: one image does
not make a pattern (P.1b precedent).

**`image.yaml`** (fields that differ from the usual):

```yaml
kind: container
name: keycloak
displayName: Stakater build of Keycloak
upstream:
  repo: https://github.com/keycloak/keycloak
  # renovate: datasource=github-tags depName=keycloak/keycloak
  version: 26.8.2                                      # upstream tags have no "v"
  commit: e514445f9dcdabc5bdcf67cab56c1e49655de067    # lightweight tag, read via the GitHub API 2026-12-07
  license: Apache-2.0
build:
  # One x-maven entry per module lockfile the spike records (step 0.1); the
  # UI's pnpm packages; pnpm itself from our lockfile (ADR-003 rev 10).
  prefetch: '[{"type": "x-maven", "path": "."}, … , {"type": "pnpm", "path": "js"}, {"type": "npm", "path": "_tools/pnpm"}]'
deviations:
  - patch: patches/0001-add-maven-lockfiles.patch
    kind: lockfile
    reason: Keycloak commits no Maven lockfile; generated by maven-lockfile <version> at the pinned commit (scripts/maven-lockfile.sh)
    upstreamPR: none; …
  - patch: patches/0002-add-pnpm-tool-lockfile.patch
    kind: lockfile
    tool: "pnpm@11.1.1"
    checksum: npm-registry-integrity
    upstreamPR: none; …
test:
  command: ["--version"]
  version: { command: ["--version"] }                 # prints "Keycloak 26.8.2" (⚠️ exact text not yet seen from our build)
  badConfig: { command: ["start", "--db=nosuchdb"], message: "…" }   # ⚠️ message to be read from the first build
smoke: …                                              # see Tests; smoke/deploy.sh does the deploying
redhat:
  componentId: "TODO-PARTNER-CONNECT-COMPONENT-ID"
consumers: [stakater-cloud-orchestrator]
```

`staging.visibility` is **not** set. Making the image public is the owner's
decision (Human steps).

**`Containerfile`**, three stages:

1. **`ui`**: `docker.io/library/node:24.<latest>-bookworm@sha256:…`. Upstream
   pins Node `v24.9.0` in `js/pom.xml`; we use the newest 24.x, as Prometheus
   does, and record the difference in `image.yaml`. Install pnpm 11.1.1 offline
   from `_tools/pnpm` and check its version against `packageManager`
   (copy OpenBao's block). Then `pnpm install --frozen-lockfile --ignore-scripts`
   and `pnpm build` in `/src/js`. Fail unless
   `js/apps/admin-ui/target/classes/theme/keycloak.v2/admin/resources` and the
   `account-ui` equivalent exist.
2. **`build`**: `registry.access.redhat.com/ubi9/openjdk-21:<tag>@sha256:…`
   (Red Hat's JDK 21.0.13 and Maven 3.9.9, user 185; the stage runs as `USER 0`).
   Copy `/src` with the UI's `target/` directories from stage 1, then:
   `. /tmp/hermeto.env && mvn -B -pl quarkus/deployment,quarkus/dist -am
   -DskipTests -DskipProtoLock=true -Dskip.installnodepnpm=true -Dskip.pnpm=true install`.
   That is system `mvn`, never `./mvnw`, and no `clean`. `MAVEN_ARGS` from
   hermeto.env points at Hermeto's offline `settings.xml`. Unpack
   `quarkus/dist/target/keycloak-26.8.2.tar.gz` to `/opt/keycloak`, then
   `mkdir data` and `chmod -R g+rwX`, as upstream does.
3. **Runtime**: `ARG BASE_IMAGE=ubi9/openjdk-21-runtime`, from
   `registry.access.redhat.com` (no login: `requires_terms: false`, read
   2026-12-07). It has 131 RPMs, including the same
   `java-21-openjdk-headless-21.0.13.1.2` RHBK ships, and its user is 185.
   Copy `/opt/keycloak` with `--chown=1000:0`. Copy `LICENSE.txt` to
   `/licenses/`. Set `ENV LANG=en_US.UTF-8 KC_RUN_IN_CONTAINER=true` and
   `USER 1000` (upstream's and RHBK's UID; it also runs as any UID in group 0).
   Expose 8080 8443 9000. Entrypoint `["/opt/keycloak/bin/kc.sh"]`. The labels
   override the base's misleading ones (`usage`, s2i), as in J.1.

**Not pre-augmented.** As upstream and RHBK do, the image does not run
`kc.sh build`. A consumer either starts it unoptimised (Keycloak builds at
start, into `/opt/keycloak/lib/quarkus`), or builds its own optimised image
`FROM` ours, which is upstream's documented pattern (`docs/guides/server/containers.adoc`).
Note: the Keycloak operator assumes a custom `spec.image` is optimised unless
`startOptimized: false` (`KeycloakDeploymentDependentResource.java:353`).
That is SCO's decision when it switches (out of scope).

**Why not ubi-micro with the JDK RPM, like RHBK (44 RPMs).** That needs
Hermeto's `rpm` fetcher and an `rpms.lock.yaml`, which no image here uses yet.
It is a follow-up (Out of scope). The cost of the larger base is named in
ADR-004's terms: 131 RPMs, including python3 and microdnf, all ours to patch
through base bumps.

### Pipeline changes (small)

- `scripts/fetch-source.sh` `allowed()`: add `lockfile.json` (maven-lockfile's
  file name), and `pom.xml` under the version-only check below (decided by
  the owner 2026-12-07, point 5).
- `scripts/check-image.sh`:
  - rule 6 accepts `x-maven` and refuses every other `x-` type (experimental
    fetchers are admitted one by one).
  - new rule 26: an image with an `x-maven` prefetch must (a) have every
    `x-maven` path's `lockfile.json` added by a `kind: lockfile` deviation patch,
    and (b) not call `./mvnw` in its Containerfile (the wrapper downloads Maven).
- `scripts/maven-lockfile.sh images/<name>` (new, networked, run by a person
  and never by the build): runs the pinned maven-lockfile in the pinned JDK
  image at the pinned commit and writes the patch. One step, one script (ADR-007).
- `renovate.json`: the `keycloak/keycloak` regex manager ignores tags that are
  not releases (upstream has a `nightly` release; Chainguard ignores it). The
  JDK and runtime bases get digest pins.
- **Not changing:** `prefetch.sh`, `build-image.sh`, the scanners. trivy and
  grype both read jars (`pom.properties`/manifests) natively, so unlike Rust
  (rule 25) no extra evidence is shipped. ⚠️ Confirm on the first build that
  both list Keycloak's jars under `/opt/keycloak/lib`.

### ADR-003 revision 11 (decision 14: Java as an image's main language), in brief

1. Java (Maven) may be an image's main language. Keycloak is the first.
2. Dependencies come from Hermeto's `x-maven` fetcher. It is **experimental**
   in Hermeto (marked `x-`; "maven (experimental)" in its README). The ADR names
   that risk: its input or behaviour may change in a Hermeto release, and
   Renovate's Hermeto bump must rebuild the Java image before it merges.
3. The lockfile is our own (decision 10 a): `lockfile.json` per module, from
   chains-project/maven-lockfile at a pinned version, regenerated on every
   upstream bump by `scripts/maven-lockfile.sh`. It is a `kind: lockfile`
   deviation, so our versions are upstream's resolved versions as they stood
   when we generated it.
4. The JS stage follows decisions 8 and 11. Upstream's frontend-maven-plugin
   downloads are skipped by property, not by editing a POM.
5. CVE fixes in a Java dependency (decision 6): **decided by the owner
   2026-12-07 (Jira SA-10100): version-only `pom.xml` patches are allowed** to
   fix a vulnerability. Every changed line of such a patch is a `<version>`
   value or a `*.version` property, nothing else (enforced by fetch-source,
   modelled on Chainguard's pombump); the lockfile is regenerated in the same
   patch set; each is recorded under `deviations` and offered upstream, like a
   Go module bump. `fix-cve` gains the Java case. VEX stays for what a bump
   cannot fix.
6. The runtime base is Red Hat's `ubi9/openjdk-21-runtime`. That applies
   ADR-004 revision 3, whose wording says "a server the factory cannot build".
   A JVM is a runtime rather than a server, so ADR-004 revision 4 adds one
   sentence to cover it.
7. **Risk named (ADR-002 rule 7):** no reference builds Keycloak, or a Quarkus
   application, offline with Hermeto. `hermetic=true` in maven-lockfile is
   experimental.

Revision 10 is copied to `archive/ADR-003-hermetic-builds.v10.md` first
(ADR-001). If L.2 takes revision 11 first, this becomes 12.

### Tests (ADR-010)

- **Smoke** (`smoke/deploy.sh`, as the cert-manager and etcd images do): it
  deploys a PostgreSQL pod and Service from `POSTGRESQL_IMAGE`
  (`registry.access.redhat.com/hi/postgresql`, in `tools.env`) into
  `TEST_NAMESPACE`. ⚠️ Not yet tried: whether `hi/postgresql` runs as a bare
  pod without CloudNativePG, which is the only way it is used here today. If it
  cannot, deploy.sh installs CloudNativePG as `tests/e2e` does, or the test uses
  the factory's own `cloudnative-pg`. Keycloak then runs as `start --db=postgres
  --http-enabled=true --hostname-strict=false --health-enabled=true`,
  bootstrap admin from env, readiness on `:9000/health/ready`. It runs under
  restricted pod security, arbitrary UID (`SMOKE_RUN_AS_USER` 1000680000),
  read-only root, and no route to the internet.
  **Writable directories (emptyDir):** `/opt/keycloak/data`,
  `/opt/keycloak/lib/quarkus` (start-time augmentation writes there) and
  `/tmp`. ⚠️ This list is inferred, not seen. The spike runs it read-only and
  records the real list. Also unverified: whether an empty
  `lib/quarkus` lets Keycloak re-augment.
- **Functional** (`functional/test.bats`, with only kubectl and a curl client
  pod from `scripts/functional-lib.sh`):
  1. An admin token (master realm, `admin-cli`, password grant).
  2. Create realm `t`, a confidential client with service accounts and direct
     grants, and a user, through the admin REST API.
  3. **OIDC.** A client-credentials token, and a password-grant token for the
     user. Each is accepted by `/protocol/openid-connect/userinfo` (the user's
     `preferred_username`) and by introspection (`"active": true`).
  4. **Controls.** A wrong password gives `401 invalid_grant`. A wrong client
     secret gives `401`. Userinfo without a token is refused.
  5. **PostgreSQL is the store.** The realm is in PostgreSQL's tables
     (`kubectl exec` psql), and it survives a pod restart (functional-lib
     restart).
  6. **The UI built here is inside.** `GET /admin/master/console/` returns the
     page, and one of its scripts is served (as P.1b does).
  - The test is re-runnable in the same namespace (realm creation tolerates
    "exists" or deletes first). The smoke test's do-nothing (UBI minimal)
    mutation must make it fail.
- **Upgrade** (`tests/e2e`, Go): on one PostgreSQL, upstream's
  `quay.io/keycloak/keycloak:26.6.x` (the Keycloak version RHBK 26.6 is based on)
  creates a realm, client and user. The factory's 26.8.2 takes over the
  database, and the user can still log in. RHBK itself cannot be pulled in CI
  (it needs a login). ⚠️ It is assumed, not verified, that RHBK 26.6's
  database schema is upstream 26.6.2's.
- **SCO's login theme** on top: ⚠️ how SCO's chart loads it (a provider JAR
  needs a re-build; a theme directory does not) was not checked. That is
  checked when SCO switches (Out of scope).

## Spike results (step 0), 2026-12-07: stopped before the offline build

**Result: no offline build yet; step 0 stopped at the lockfile.** Two things
stopped it. Neither proves Keycloak cannot build offline here, and neither
could be worked round inside the factory's rules:

1. **The lockfiles as generated cannot be prefetched.** maven-lockfile 5.19.1
   wrote `"resolved": ""` for three artifacts in `rest/admin-ui-ext/lockfile.json`
   (`org.jsoup:jsoup:1.10.2`, `org.apache.maven:maven-artifact:3.0`,
   `org.apache.maven.doxia:doxia-skin-model:1.11.1`, all in the tree of
   `maven-site-plugin:3.12.1`, which `install` never runs). maven-lockfile's
   README says it writes an empty string when it cannot resolve a URL.
   Hermeto 0.64.0 (our pin) then stops: `FetchError: Could not download `
   (empty URL; exit 15), reproduced with a one-entry lockfile and
   `--network=none`. Editing the generated lockfile by hand would make it a
   hand-made repository, which this plan rules out.
2. **Maven Central throttled the machine that generated them.** After the
   plain generation (about 2 GB of downloads) and a second, hermetic run in
   parallel, every request to `repo.maven.apache.org` answered `404` with
   `retry-after: 86331` (about 24 hours) from 10:38 CET. That stopped the
   hermetic run (`Could not find artifact
   org.hibernate.validator:hibernate-validator:jar:9.1.5.Final`, an artifact
   whose POM the same machine had downloaded an hour before) and the local
   Hermeto prefetch. Nothing more could be generated or fetched that day.

So no lockfile patch was committed, `images/keycloak` was not opened, and CI
has built nothing. The drafts the next attempt starts from are kept in
`docs/planning/l3-keycloak-spike/` (`Containerfile.draft`, `image.yaml.draft`,
`0002-add-pnpm-tool-lockfile.patch.draft`; renamed so that hadolint, Renovate
and check-image do not read them). The pipeline change step 1 needs first is
there too, `fetch-source-lockfile-json.patch.draft`: `scripts/fetch-source.sh`
`allowed()` accepts `lockfile.json`, with its `tests/run.sh` case. It was
seen red (`patch ... touches lockfile.json`) and then green on 2026-12-07,
and held back so that a spike with no lockfile to apply does not rebuild
every image in CI.

Setup: Keycloak 26.8.2 at `e514445f9dcdabc5bdcf67cab56c1e49655de067`
(lightweight tag, `git ls-remote`, 2026-12-07);
`registry.access.redhat.com/ubi9/openjdk-21@sha256:a82382ed…bbd0` (Maven 3.9.9
Red Hat 3.9.9-13, OpenJDK 21.0.13.1), natively on arm64 with the network on,
a fresh local repository; `mvn -B io.github.chains-project:maven-lockfile:5.19.1:generate
-pl quarkus/deployment,quarkus/dist -am -DskipProtoLock=true
-Dskip.installnodepnpm=true -Dskip.pnpm=true`.

| Question | Answer | Evidence |
|---|---|---|
| 1. Lockfile | **53 `lockfile.json` files, one per reactor module, 89 MB in all** (5.6 MB gzipped). The largest are `quarkus/server` 6.1 MB, `quarkus/dist` 5.9 MB, `quarkus/deployment` 5.6 MB. They name 1,724 distinct URLs (1,122 jars, 600 POMs, 1 zip) and 3 empty ones (above). Most of the size is the same plugin trees repeated in every module (`maven-site-plugin` alone resolves 401 artifacts per module). Generation took 1 h 33 min. So the prefetch needs **53 `x-maven` entries**, and Hermeto downloads per entry, not once per URL. ⚠️ A single 89 MB patch is near GitHub's 100 MB file limit and over its 50 MB warning; whether the repository takes it, or a `-Dreduced=true` / per-module split, is the owner's call (Jira ticket to file). **With `-Dhermetic=true`: not answered**: the run (plugin registered as a core extension in a throwaway copy of `.mvn/extensions.xml`, then `install` and `generate` in one session) stopped at module 20 of 53 on the Central throttling, after 1 h 6 min | local runs, logs `gen.log` and `genh.log` (not kept in the repository) |
| — Keycloak's own artifacts | The lockfiles also name **41 `org.keycloak` artifacts at 26.8.2, resolved from Maven Central**: upstream's released jars, plus `keycloak-client-cli-dist-26.8.2.zip`. Every one of them is a module of this reactor, so the build should take ours, but Hermeto would download upstream's. The draft Containerfile deletes `org/keycloak` from the prefetched repository before Maven runs, so a build that needed an upstream Keycloak jar would fail instead of shipping it (invariant 1) | comparison of the lockfiles' artifact IDs with the reactor's |
| 2. Quarkus' build-time resolution | **Not answered.** The plain lockfile of `quarkus/deployment` names 42 `quarkus-*-deployment` artifacts, so the declared graph covers at least those; whether `quarkus-maven-plugin:build` in `quarkus/server` needs more needs the offline build | lockfile |
| 3. Core extension | **Partly.** maven-lockfile 5.19.1 wrote `"mavenExtensions": []` in the root lockfile although `.mvn/extensions.xml` loads `maven-build-cache-extension:1.2.0`, and Hermeto 0.64.0 does not read that field anyway. No lockfile names the extension, so offline Maven will not find it. Whether Maven then stops or warns is still unknown. The draft passes `-Dmaven.build.cache.enabled=false` | root `lockfile.json`; `grep` over all 53 |
| 4. Non-jar artifacts | In the declared graph, the only non-jar, non-POM artifact is `keycloak-client-cli-dist-26.8.2.zip`, a module of the reactor. No third-party zip or tar.gz. Dynamically resolved ones: unknown until the offline build | lockfiles |
| 5. Maven 3.9.9 | Maven 3.9.9 ran the reactor and `generate` without complaint (no enforcer). Whether it builds offline: not answered | `gen.log`: BUILD SUCCESS |
| 6. UI | Not run. Prepared: pnpm 11.1.1's lockfile (`0002-add-pnpm-tool-lockfile.patch.draft`, made by `npm install --package-lock-only` in `node:24.23.0-bookworm`; registry integrity `sha512-0f319zxh…TXvfmg==`, `bin/pnpm.mjs`, engines `node >=22.13`). `js/pnpm-lock.yaml` is lockfile version 9.0, 1,004 packages | registry; `js/` |
| 7. The antrun step | Not answered (the networked `install` stopped before `js/`). pnpm 11.1.1 ships `bin/pnpm.mjs` and no `pnpm.cjs`, so the `chmod` target never exists, with or without upstream's plugin | npm registry metadata |
| 8. Time, memory, disk | Not measured on a runner. Locally: 306 MB local repository after `generate` (POMs and some jars), 1 h 33 min with the network on | `du` |

**Read the code, as asked.** Hermeto 0.64.0's `x-maven`
(`hermeto/core/package_managers/maven/{main,models}.py` in our pinned
image) reads `<path>/lockfile.json` and needs `groupId`, `artifactId`,
`version`, `pom`, `dependencies` and `mavenPlugins` (5.19.1's files have all
of them). It downloads every `resolved` URL and checks it against the
lockfile's checksum, then downloads the `.pom` beside every `.jar` **without
checking it** (no checksum for those). It writes `_remote.repositories` naming
the mirror `hermeto-local`, and a `settings.xml` with `offline`, the
`mirrorOf *` file mirror, `localRepository` set to the prefetch, and
`maven.test.skip=true`. ⚠️ The unchecked POMs are a gap to name in the ADR
revision.

**What the next attempt needs (owner decisions first, then a re-run):**

- A lockfile Hermeto can fetch. Options: regenerate with
  `-DchecksumMode=local` (what maven-lockfile's own Hermeto demo,
  `algomaster99/maven-hermeto-demo`, does) and see whether the empty URLs go;
  or `-Dreduced=true`, which also shrinks the files; or a fix in
  maven-lockfile or Hermeto (Hermeto could skip or refuse an empty URL with a
  clear message), offered upstream. Never by hand.
- Generation that Maven Central tolerates: one run at a time, not two in
  parallel, and a regeneration script (`scripts/maven-lockfile.sh`) that
  reuses one local repository. ⚠️ The CI prefetch, 53 entries each
  downloading its own copy of the shared plugin trees, may hit the same
  throttling on a GitHub runner; unknown until tried.
- The owner's call on the patch size (89 MB as generated).

## Checks (red first)

- `tests/run.sh` (unit), written before the change, each shown to fail first:
  - fetch-source accepts a `pom.xml` hunk that changes only `<version>`
    values or `*.version` properties, and refuses any other `pom.xml` change
    (point 5; the accept case fails today). It accepts a patch adding
    `lockfile.json` (fails today).
  - check-image rule 6: `x-maven` accepted, `x-uv` refused.
  - Rule 26: an `x-maven` path without a `lockfile.json` in a `kind: lockfile`
    patch fails; a Containerfile calling `./mvnw` fails; the good fixture passes.
- Spike (step 0): the offline build log is the evidence. A build with one
  lockfile entry removed must fail offline, which shows the build really is
  offline.
- Static: `make verify` (hadolint, rules 6/10/24/26, Renovate config).
- Image and end to end: the PR's CI run (the first full build; under emulation
  locally it is too slow: say so). Both scanners green or VEX'd per ADR-008;
  preflight dry run.
- Cluster and functional on kind in the PR; on OpenShift by the per-image
  re-test (P.2f).

## Human steps and outward-facing actions

- **Owner decision: where ours runs.** (a) OpenShift keeps RHBK (certified,
  included with OpenShift) and vanilla Kubernetes uses ours, like cert-manager;
  or (b) ours on both. Proposed: (a). Record the answer in the roadmap entry
  and in `approved/in-use/sco.yaml`.
- **Owner decision: how SCO deploys Keycloak on vanilla Kubernetes.** The
  `rhbk` and `rhbk-instance` charts suggest RHBK's operator (⚠️ not checked).
  On vanilla Kubernetes that means upstream's Keycloak operator, which is
  another image (`quay.io/keycloak/keycloak-operator`, not in the factory), or
  a plain Deployment. This decides whether "no operator" holds.
- **Owner decision:** the Java CVE patch rule (ADR revision point 5) and
  ADR-004 revision 4. Both are accepted by PR review before the image merges
  (ADR-001).
- **Owner decision:** `staging.visibility: public` for `keycloak` (vanilla SCO
  pulls it). The agent does not set it unasked.
- **Licences:** Keycloak is Apache-2.0 ✅. The distribution bundles libraries
  under other licences, for example H2 (`quarkus-jdbc-h2` in
  `quarkus/runtime/pom.xml`) and Eclipse Angus Mail (`angus-mail`). ⚠️ Their
  licences (believed MPL-2.0/EPL-1.0 and EPL-2.0 or GPL-2.0 with classpath
  exception) must be read from the built distribution. A person decides
  whether any needs sign-off under `docs/licences-tldr.md`, and the
  third-party notices must be in `/licenses` before a Red Hat submission.
- **Merging to `main` publishes** to GHCR: the owner authorises it.
- **Partner Connect component:** later, by a person. Never set `componentId`
  unasked.

## Out of scope

- The Keycloak operator (ours or upstream's): a story if the deployment
  decision above needs it.
- FIPS mode: the factory claims no FIPS (invariant 8).
- SCO's chart switch: `startOptimized`, the theme, the image reference by
  digest. That is SCO's change, tracked from SA-10081.
- ubi-micro plus the JDK RPM via Hermeto's `rpm` fetcher, to match RHBK's
  44-RPM footprint: a follow-up story (the first `rpm` prefetch in the factory).
- Following RHBK's even-minor streams (26.4, 26.6). We follow upstream's latest
  release, because upstream fixes only its latest minor ⚠️ (Keycloak's support
  policy, not re-read).
- RHBK features we cannot match: Red Hat support, its productised
  dependencies built in Red Hat's build system, backports to older streams,
  its supported and tech-preview list (the release notes refused automated
  access, 403, 2026-12-07), and its branding.
- A `new-image.sh` Java template; `auto-fix.sh` for Maven dependencies.

## Done means

The roadmap Done line holds. `images/keycloak` is published, signed and
attested. It passes on kind and on OpenShift (per-image re-test) with the
functional test (realm, client, OIDC login, controls), run twice, plus the
do-nothing mutation and the upgrade test. It is on `approved/images.yaml`.
In `approved/in-use/sco.yaml`, the RHBK image is **added** as an entry (it is
missing today: the capture could not see operator-started images, and the
file's own header says so), with group and target per the owner's decision.
Mechanically:
- The spike's answers are recorded in this doc.
- `make verify` is green.
- ADR-003 revision 11 and ADR-004 revision 4 are accepted, with the old
  revisions archived.
- `docs/references.md` gets §20 "Java (Maven) as an image's main language".
- README Status and image table are updated, and so are `docs/testing.md` and
  CLAUDE.md's Layout (rule 26, `maven-lockfile.sh`).
- Every ⚠️ above is resolved with a date, or kept with what would resolve it.
