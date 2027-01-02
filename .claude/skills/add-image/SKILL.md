---
name: add-image
description: Add a new upstream open-source project to the hardened-images factory. Use when asked to add, admit, onboard or scaffold an image, or to harden a new upstream component. Takes the image name, the upstream GitHub owner/repo and a release tag.
---

# Add an image to the factory

Arguments: `<name> <owner/repo> <tag>`, for example `dex dexidp/dex v2.45.0`.
If any is missing, ask for it. `<name>` is a lowercase slug.

Read `CLAUDE.md` first if you have not. Work on a feature branch. Do not merge.

## 1. Admission (ADR-002 rule 1) — before any file is written

All four must hold. Check each and state the evidence. If one fails, stop and
report; do not scaffold.

| Condition | How to check |
|---|---|
| (a) No Red Hat image we are entitled to ship as an operand | Search the Red Hat Ecosystem Catalog, and `registry.access.redhat.com/hi/<name>` first. An image licensed only as part of another Red Hat product does not count. If Red Hat ships one, the image is admitted only if the owner decided to build ours anyway (ADR-002 rev 22): record `admission.redHat` (`image`, `reason`, `owner`, `decided`) with the owner's words and date, from the ticket or the owner. Never decide it yourself |
| (b) Permissive licence (Apache-2.0, MIT, BSD) | Read `LICENSE` at the tag, and the licence of the directory you build: one repository can hold several. Anything else needs sign-off from a person, or is not admitted at all. `docs/licences.md` says which, and what each licence requires. An ask-first licence's sign-off, the owner's decision from the ticket or the owner, goes in `docs/licences/images/<name>.yaml` (`signoff`: `license`, `by`, `date`, `version`, `ticket`; from `scripts/templates/licence.yaml`), with what the image compiles in under other licences (`compiledIn`): rule 37 reads it there (story DX.6). Never write one the owner has not made, and never edit `docs/licences.yaml` or the two licence pages for one image. A licence choice upstream offers (one of them taken): `upstream.licenseChoice` (step 3) |
| (c) Upstream is maintained | A release in the last 6 months. If not, only the owner can grant an exception (ADR-002 rev 16): ask, and if granted record `admission.exception` in `image.yaml` with `reason`, `owner`, `decided` and `review` (at most 6 months ahead; check-image rule 28). An upstream with no release at all is pinned at a default-branch commit: pass the commit instead of a tag (below) |
| (d) A Stakater product deploys it | Ask which product if it was not stated. It goes in `consumers`. If none does, the image is admitted only if the owner decided to admit it to the catalogue as a product of its own (ADR-002 rev 22): record `admission.catalogue` (`reason`, `owner`, `decided`) from the ticket or the owner, and leave `consumers` empty. Never decide it yourself |

Also confirm upstream commits a lockfile (`go.sum` for Go). Without one the
image is not admitted (ADR-003).

Go, Rust and Python upstreams have a template (`scripts/templates/go/`, `rust/`, `python/`). For
a Rust upstream pass `rust` as a fourth argument to `new-image.sh`, and read
ADR-003 decision 13 and `images/vector`: the image builds with cargo-auditable
and ships upstream's `Cargo.lock` (check-image rule 25), and a build tool the
Rust image lacks is built from a pinned source.

**C and C++** have no template but are covered (ADR-003 decisions 14 to 17):
every dependency is a pinned source (`build.extraSources`) or a UBI package from
`rpms.in.yaml` and its `rpms.lock.yaml` (`scripts/rpm-lock.sh`, decision 15); a
build tool UBI lacks comes from its signed release tarball (`build.buildTools`,
`artifacts.lock.yaml`, `keys/`, decision 16); headers of a UBI library come
from its source at the version UBI ships (decision 17). Copy the closest one:
`images/postgresql-17` (autotools, build tools, UBI packages, `prefetch: '[]'`),
`images/nfs-server-provisioner` (a C daemon next to a Go program, extra
sources, headers), `images/valkey` (C/C++ modules on Red Hat's Valkey).
**Java with Maven** is covered by decision 18: see `images/keycloak` and
`scripts/maven-lockfile.sh` (story L.3).
**Java with Gradle** is covered by decision 21 (story L.5,
`docs/planning/l5-gradle.md`): `build.gradle` in `image.yaml` (the record's
digest, the repositories, each build), Gradle as a signed build tool, the JDK a
pinned toolchain image, and a person runs `gradle-lockfile.yaml` to record it.

**Python applications** are covered by decision 19 (story Y.1): pass
`python` to `new-image.sh` (`scripts/templates/python/`). Every package is
built here from its sdist, offline, from a hashed lock in `images/<name>/pip/`
(`requirements.txt` and `requirements-build.txt`), which only
`scripts/pip-lock.sh` writes (or the manual workflow `pip-lock.yaml`):
`build.python.upstreamLock` when upstream commits a hashed lock (its file is
copied, and `fetch-source.sh` checks the copy), otherwise
`build.python.requires`, each `==` the version upstream's published image of
the same tag ships. What is ours is a `kind: lockfile` deviation with
`files:`. Never a wheel: a package whose sdist cannot be used comes from
upstream's release source archive, one sha256, recorded in
`build.python.replace` with the reason (cramjam, SA-10825); with neither,
stop. C compilers, `-devel` headers and Rust for sdists come from the image's
`rpms.lock.yaml` in the build stage. Each shipped package's licence is read
from its own sdist by `scripts/check-pip-licence.sh`; an ask-first one needs
the owner's sign-off under `packages` in `docs/licences/images/<name>.yaml`.
Check rule 40 with `scripts/check-image.sh images/<name>`.

For any other language or build system (Erlang/Elixir, Ruby, .NET, ...),
stop and say that a template and a Hermeto fetcher check are needed first;
that is a story.
A Go program with a web UI built with pnpm is covered (ADR-003 §8): see
`images/prometheus` for the extra build stage and the `pnpm` prefetch entries.
A web UI built with Yarn 4, whose Yarn program upstream fetches at build time
(corepack, `packageManager`), is covered too (ADR-003 §11): see `images/traefik`
for the lockfile of our own that brings Yarn, and the checksum check.

**Changing upstream's behaviour** is a deviation only in one case: a
`kind: script` deviation (ADR-002 rev 26, story B.1) changes an existing,
non-compiled upstream file (a shell script) that the owner has decided to
change, named file by file. Never write one the owner has not decided; stop
and ask. It needs `owner`, `decided`, `reason`, `files`, `offer` (`by`,
`where`, `aiPolicy`) and a DEP-3 header in the patch (check-image rule 41). If
upstream forbids AI-written contributions, write nothing for upstream: say in
the PR what a person could propose. Any other change to upstream's code is
still refused.

## 2. Scaffold

```
scripts/new-image.sh <name> <owner/repo> <tag> [go|rust|python]
```

It resolves the tag to its commit and writes `images/<name>/image.yaml` and
`images/<name>/Containerfile` from `scripts/templates/<language>/` (go by default).

An upstream with no release (ADR-002 rev 16), or none recent enough to build
from (rev 19, with the reason in `admission.exception`): pin a commit of the
default branch and give `new-image.sh` the full commit instead of a tag:

```
c=$(git ls-remote https://github.com/<owner/repo> HEAD | cut -f1)
scripts/new-image.sh <name> <owner/repo> "$c" [go|rust|python]
```

It names the commit by its **snapshot name** (rev 25),
`v<base>_git<YYYYMMDD>.<first 7 of the commit>`, e.g.
`v1.4.0_git20261215.1a27121`: the newest release tag that is an ancestor of the
commit (`0.0.0` if none is), the commit's committer date in UTC, and the
commit (`scripts/snapshot-version.sh <full clone> <commit>`). Do not write it
by hand, and do not use the older forms (pseudo-version, build version,
appVersion) for a new pin: they stay only on images not yet moved. If the
image already has a release from the same UTC day, the new pin takes the
day's count, `v<base>_git<YYYYMMDD>_<n>.<hash>`
(`scripts/snapshot-version.sh --seq`), so that it sorts after it.
`fetch-source.sh` checks every part, and that the commit is on the default
branch; rule 28 still needs `admission.exception`.

The renovate comment is `datasource=git-refs depName=<repo URL>` (new-image.sh
writes it); Renovate leaves every untagged form alone (`renovate.json`), so a
newer commit is a change made by hand.

## 3. Fill in every TODO

Look at upstream's own Dockerfile and `go.mod` at the pinned tag to answer these.

In `image.yaml`:
- `summary`, `description`.
- `upstream.license`: the SPDX identifier. If upstream offers a choice of
  licences (Redis 8: RSALv2, SSPLv1 or AGPLv3), it is the one we take, and
  `upstream.licenseChoice` lists every licence offered (`offers`, each in
  `docs/licences.yaml`) and the file that offers them (`statedIn`, e.g.
  `LICENSE.txt`); rule 38, story Q.2. The licence taken still needs its
  sign-off if it is ask-first (rule 37), in `docs/licences/images/<name>.yaml`. Never declare a choice upstream does
  not state.
- `upstream.image`: upstream's published image of the same version, as
  `<repository>:v{version}` (`{version}` stands for the pinned number), the
  one upstream's chart deploys by default; or `upstream.noImage: <why>` if
  there is none (rule 35). The image test compares ours with it (`scripts/check-parity.sh`):
  keep upstream's entrypoint, command and binary paths where you can, and
  record each difference that remains under `parity` with a reason.
- `charts` (rule 36, story T.3): the Helm charts that deploy the image, each
  pinned (an `oci://` chart, or an `https://` repository with `repoChart`, at
  a `version` and `digest`; or `source:` a path in the pinned upstream source,
  with its `version`), with `image` naming the values paths that set the
  image under test (`repository` and `tag`, or `reference`), and `helmTest`
  if the chart ships helm tests; optional `values` (a file in the image's
  directory) and `upgradeFrom`. The chart test installs each one
  (`docs/planning/t3-images-in-their-charts.md`). If no chart deploys it yet:
  `chartsWaiver` with a `reason` and an `until` at most 30 days ahead.
- `tags`: lowercase search terms for the catalog. They become `io.openshift.tags`.
- `build.prefetch`: `gomod` with the path of the module that holds `go.mod`.
- If upstream commits a `vendor/` directory and the prefetch rejects it
  ("vendor changed"), read which files it names. If they are only added
  files, set `build.dropVendor: true` and say in a comment what Hermeto
  reported (ADR-003 §7). If a file is modified, stop: upstream edited a
  vendored dependency, and that needs a person.
- `test.command`: arguments that make the binary start and exit 0 with no
  network and no config, usually `["--help"]` or `["version"]`.
- `smoke.port` and `smoke.path`: the port the image serves HTTP on and a path
  that answers 2xx when it is healthy. The smoke test runs the image as a pod
  with an arbitrary UID, a read-only root filesystem and no capabilities.
  `smoke.env` and `smoke.args` set what it needs to start.
- If it cannot start alone (it needs API access or a dependency), add fixtures
  in `images/<name>/smoke/*.yaml`. `__NAMESPACE__` is replaced with the test
  namespace, and `__RUN_AS_USER__` with the test's UID (the line is dropped on
  OpenShift, which assigns it): never write a fixed UID. See `images/opencost/smoke/` for RBAC and a stub Prometheus.
  Keep fixtures minimal: the test shows the image runs and serves, not that it
  does its job.
- If it cannot be tested as one bare pod at all (it needs an init step, or
  several deployments), add an executable `images/<name>/smoke/deploy.sh`
  instead of `smoke.port` and `smoke.path`. It gets `TEST_NAMESPACE`,
  `TEST_IMAGE`, `TEST_TIMEOUT`, `TEST_RUN_AS_USER` and `TEST_SOURCE` (the
  pinned upstream source), must deploy the image under test into that
  namespace under restricted pod security, and exit 0 only when it is up.
  An optional `smoke/cleanup.sh` removes what it created outside the
  namespace. See `images/crossplane/smoke/`, which installs upstream's chart.
- Set `test.version` in `image.yaml`: the `command` (and `entrypoint`, if the
  image's own carries other arguments) that makes the binary print its
  version. The build fails unless the output names the pinned upstream
  version, which catches a build that compiled none in. If no flag prints it,
  set `test.version.none` to the reason, after trying.
- If the image takes a configuration file, set `test.badConfig`: a `command`
  that points it at one that does not exist, and the `message` it must give.
  The build fails unless it exits non-zero and says so.
- **Every image needs a functional test** (ADR-010, rule 21); "it starts" is
  not enough to publish. Add
  `images/<name>/functional/test.sh`: an executable that, given
  `TEST_NAMESPACE`, proves the image does its job and exits 0, using only
  `kubectl` in that namespace. Include a control case (the effect must NOT
  happen when it should not). Show it fails once by running it where the image
  is not present, and say so in the PR. Cover the image's main jobs, not one.
  If what it does needs something to talk to (a server, a second function),
  run one in the namespace, pinned in the image's own
  `images/<name>/test-pins.env` (the format of `tools.env`: a
  `# renovate:` comment, then `NAME_IMAGE=<repo>:<tag>@sha256:<digest>`; the
  test scripts load it, story DX.6). Only a pin another image's tests
  already use stays in, or moves to, `tools.env`. Only if the test truly
  cannot be written yet, set `test.functionalWaiver` in `image.yaml` with a
  reason and an `until` date at most 30 days ahead. See
  `images/kubectl/functional/test.sh`.
- `consumers`: the product(s) from admission (d).
- Never add `staging.visibility: public`: a factory image is private unless
  the owner has decided, for that image, that a shipped product pulls it
  without credentials (ADR-002 rev 29, `staging.public`, check-image rule 45),
  and customers get it from the distribution channel.
- No `redhat:` block: no image goes to Red Hat (ADR-002 rev 27; check-image rule 13 refuses one).

In the Containerfile:
- `GO_TAG`: a Go version that satisfies the `go` directive in upstream's
  `go.mod`, as `tag@sha256:digest`. Get the digest with
  `docker buildx imagetools inspect docker.io/library/golang:<version>`.
- The main package directory and any `-ldflags` upstream uses for its version.
- Keep `COPY src.git/ /src/.git/` and the check after `go build`: the binary
  must name the release as its main module's version (`go version -m`), or
  no scanner can match advisories against the project itself (story V.4).
  Where Go cannot (a tag without `v`, a `vN` tag on a module path without
  `/vN`, `go.mod` below the root), drop both and say why in `image.yaml`.
- Labels (ADR-009): `summary`, `description`, `io.openshift.tags` and
  `org.opencontainers.image.licenses` must equal `image.yaml`; the image test
  compares them. Leave the labels that use `${...}` build arguments alone: the
  build fills in the commit, date and base digest.
- `/licenses`: copy every licence and notice file upstream ships.
- Anything else upstream's image contains that the binary needs at run time
  (config files, templates). Do not add packages: the build has no network.
- Keep `ubi-minimal` unless the binary makes no outbound TLS connections;
  `ubi-micro` has no CA bundle (ADR-004).

## 4. Verify locally

```
make verify
```

It must pass. It rejects the scaffold until the TODOs are filled in.

Do not add the image to `README.md`: it lists no image, and `make verify`
fails if it gets a row (story DX.6). The catalogue site lists it from
`images/<name>/`. The pull request changes only `images/<name>/` and, for
an ask-first licence, `docs/licences/images/<name>.yaml`: never `README.md`,
`docs/licences.yaml` or the licence pages, and `tools.env` only to move a pin
another image's tests already use, so two admissions never conflict (check
with `git diff --name-only origin/main...`).

What a reader should know about the image that no other field says (what
its functional test proves, who deploys it, a caveat) goes in `image.yaml`
`notes:`, free text (rule 39). Not in `description`: that is an image label,
so changing it rebuilds and releases the image; a change to `notes` alone
does neither (SA-10730). Write only what is true at the pinned version.

## 5. Open a PR and read the CI run

**An image that installs UBI packages** (`rpms.in.yaml`) needs its
`rpms.lock.yaml` before rules 6 and 27 pass. Do not leave the branch without
it, and do not write it by hand. Once the branch is pushed, start the
`rpm-lock` workflow (story U.2). It runs `scripts/rpm-lock.sh` on a GitHub
runner, commits only that file to the branch, and starts `verify` and
`images` on it:

```
gh workflow run rpm-lock.yaml -f image=<name> -f branch=<branch>
```

Run it again whenever `rpms.in.yaml` or the runtime base changes. It refuses
`main` and `auto/*` branches. If the branch moved while it ran, the push
fails: start it again. Running `scripts/rpm-lock.sh images/<name>` locally
also works, when your container engine reaches the network.

The `images` workflow builds and checks the new image. Read each stage:

| Stage fails | What it means | What to do |
|---|---|---|
| Fetch | The tag does not point at the pinned commit | Re-check the tag; do not edit the commit to make it pass |
| Prefetch | Hermeto cannot resolve the dependencies | Check `build.prefetch` and that upstream has a lockfile |
| Build | Wrong package path, or a Go version older than `go.mod` needs | Fix the Containerfile. The build cannot download a toolchain |
| Image test | A label, licence file or the start-up command is wrong. Each wrong label is named with the expected value | Fix the Containerfile or `image.yaml` so they agree |
| Functional test | The image starts but does not do its job | Read the test's own message. This is a real defect in the image or its fixtures, not a flaky check |
| Smoke test | The pod was rejected, did not become Ready, or did not answer. The log shows the pod's events and output | If it writes to a path, that path needs a volume in real deployments: say so in the PR. If it needs a dependency, add a fixture. Do not relax the pod's security settings |
| CVE gate | Fixable CRITICAL or HIGH vulnerabilities | Use the `fix-cve` skill |
| Preflight | The image fails one of Red Hat's container checks (a dry run, a quality check; nothing is submitted) | Read the failed check's name; fix the Containerfile |

Do not weaken a check to get a green run.

## 6. Hand over the human steps

State these plainly in the PR description. An agent does not do them.

1. Any sign-off the admission needs (a licence, `admission.*`): the owner.
2. A factory-team member reviews and merges. The merge publishes to GHCR.

Nothing is created in Red Hat Partner Connect: no image is distributed or
certified through Red Hat (ADR-002 rev 27, story DS.5).

## 7. Report

Say what admission evidence you found, what the CI run showed stage by stage,
which deviations or exceptions were needed, and which human steps remain.
