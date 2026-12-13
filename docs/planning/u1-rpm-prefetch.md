# U.1 — UBI packages installed from a lockfile, with the network off

Story: `docs/roadmap.md` U.1 (👍 Approved by the owner 2026-12-12, Jira
SA-10277). Driver: Argo CD (story B, Jira SA-10278) needs `git-core`,
`openssh-clients` and `git-lfs` in its image; a spike installed all three into
`ubi9/ubi-minimal` from UBI 9's repositories. The barman-cloud sidecar (story
Y.1) needs libpq, lz4 and snappy the same way. Decision: ADR-003 revision 12,
decision 15.

## Why (one paragraph)

The factory builds every image with `--network=none` (ADR-003 §3), so a
Containerfile cannot `microdnf install` anything: there is no repository to
reach. ADR-003 decision 5 has said since revision 1 that adding RPMs means
Hermeto's `rpm` fetcher with an `rpms.lock.yaml`, and nothing has done it. The
first image that needs a package its base lacks (Argo CD) is blocked on it.
This story builds the mechanism once, with its rules, and proves it on a test
fixture, so story B only has to add its packages.

## Governing constraints

- **ADR-003 §2, §3, §4:** the only networked step is the Hermeto prefetch; the
  build runs with the network off; typed fetchers only. The `rpm` fetcher is
  typed: each package is named by URL with a checksum.
- **ADR-003 §5:** OS updates come through base-digest bumps, not in-build
  updates. This story installs *new* packages only; it never upgrades one the
  base has (the generator resolves against the base's own RPM database).
- **ADR-004:** the runtime base stays `ubi<N>/<name>`, pinned by digest; it is
  the single source of truth for the base, so the lock must name the same one.
- **ADR-002 rule 8:** `linux/amd64` only, so the lock is `x86_64` only.
- **CLAUDE.md invariant 3:** every tool is pinned in `tools.env`; the lock
  generator too.
- **CLAUDE.md "one step, one script":** writing a lock is its own script,
  `scripts/rpm-lock.sh`; the prefetch stays in `scripts/prefetch.sh`.
- **ADR-008:** the dependency SBOM comes from Hermeto; the locked RPMs must be
  in it. The image scanners read the installed RPMs from the image's RPM
  database, so the CVE gate covers them with no change.

## Prior art

`docs/references.md` §27: Konflux's `rpms.in.yaml` → `rpm-lockfile-prototype
--image $BASE_IMAGE` → `rpms.lock.yaml` → Hermeto `rpm` fetcher → install with
the network off; Hermeto's RPM documentation for the lockfile format and the
generated `hermeto.repo`. Copied as is, with two differences, both stated in
ADR-003 decision 15: the generator runs on a pinned UBI 9 image from its own
recipe (it has no published image), and the build points `microdnf` at the
prefetched repositories with `--setopt=reposdir` instead of mounting over
`/etc/yum.repos.d` (`docker build` has no volumes).

Spike, 2026-12-12 (all on this machine, linux/amd64 under emulation):

1. In `registry.access.redhat.com/ubi9/ubi@sha256:b53a0888…`, `dnf install
   python3-pip python3-dnf skopeo rpm git-core`, the tool from its repository
   at `v0.31.0` (`f00029d350e0960f09764d9ba1687546cad64325`), then
   `rpm-lockfile-prototype --image registry.access.redhat.com/ubi9/ubi-minimal:latest@sha256:969c614c…
   --outfile rpms.lock.yaml rpms.in.yaml` with `packages: [jq]`: a lock with
   `jq-1.6-21.el9_9` (baseos) and `oniguruma-6.9.6-1.el9.5` (appstream), each
   with URL, sha256 and size. "No sources found" warnings: source RPMs are not
   in the binary repositories.
2. Our pinned Hermeto (`HERMETO_IMAGE`), `fetch-deps` with
   `[{"type":"rpm","path":".hermeto-rpm"}]` on a git checkout holding the lock
   (untracked) at `.hermeto-rpm/rpms.lock.yaml`, then `generate-env` (empty for
   rpm) and `inject-files`: `hermeto-output/deps/rpm/x86_64/<repoid>/` with the
   RPMs and `repodata/`, and `deps/rpm/x86_64/repos.d/hermeto.repo` with
   `baseurl = file:///tmp/hermeto-output/deps/rpm/x86_64/<repoid>` and
   `gpgcheck = 1`.
3. `docker build --network=none` of `FROM ubi9/ubi-minimal@…` with
   `RUN --mount=type=bind,source=hermeto-output,target=/tmp/hermeto-output,rw
   microdnf install -y --nodocs --setopt=install_weak_deps=0
   --setopt=reposdir=/tmp/hermeto-output/deps/rpm/x86_64/repos.d jq`: both
   packages installed, `jq --version` ran. Without `,rw` it fails: librhsm
   writes `redhat.repo` into the repos directory. hadolint reports DL3041
   (no version in the install line): the lock is the version pin, so an image
   ignores DL3041 on that line with the reason.

## Design

### Files an image adds

```
images/<name>/rpms.in.yaml     written by a person
images/<name>/rpms.lock.yaml   written by scripts/rpm-lock.sh only
```

`rpms.in.yaml` (rpm-lockfile-prototype's input format):

```yaml
contentOrigin:
  repos:
    - repoid: ubi-9-baseos-rpms
      baseurl: https://cdn-ubi.redhat.com/content/public/ubi/dist/ubi9/9/$basearch/baseos/os
    - repoid: ubi-9-appstream-rpms
      baseurl: https://cdn-ubi.redhat.com/content/public/ubi/dist/ubi9/9/$basearch/appstream/os
packages: [jq]
arches: [x86_64]
```

`rpms.lock.yaml` is the generator's output, with a header `rpm-lock.sh`
writes:

```yaml
# Written by scripts/rpm-lock.sh from rpms.in.yaml; do not edit (ADR-003 decision 15).
# base: registry.access.redhat.com/ubi9/ubi-minimal:latest@sha256:<digest>
# generator: rpm-lockfile-prototype v0.31.0
---
lockfileVersion: 1
lockfileVendor: redhat
arches:
- arch: x86_64
  packages:
  - url: https://cdn-ubi.redhat.com/content/public/ubi/dist/ubi9/9/x86_64/baseos/os/Packages/j/jq-1.6-21.el9_9.x86_64.rpm
    repoid: ubi-9-baseos-rpms
    size: 197415
    checksum: sha256:bbf3a251…
    ...
```

No `image.yaml` field: an image prefetches RPMs exactly when it has a lock.

### The install line (runtime stage)

```dockerfile
# Versions are pinned by rpms.lock.yaml (ADR-003 decision 15).
# hadolint ignore=DL3041
RUN --mount=type=bind,source=hermeto-output,target=/tmp/hermeto-output,rw \
    microdnf install -y --nodocs --setopt=install_weak_deps=0 \
      --setopt=reposdir=/tmp/hermeto-output/deps/rpm/x86_64/repos.d jq && \
    microdnf clean all
```

The bind mount keeps the RPMs out of the image. `build-image.sh` already puts
`hermeto-output/` in the build context and builds with `--network=none`; it
does not change.

### Scripts

- **`scripts/rpm-lock.sh images/<name>`** (new; networked; maintenance, never
  in a build). Reads the runtime base from the Containerfile's
  `BASE_REGISTRY`, `BASE_IMAGE`, `BASE_TAG`; runs, in `UBI_IMAGE`:
  `dnf install python3-pip python3-dnf python3-pyyaml python3-requests
  python3-jsonschema python3-productmd skopeo rpm git-core`; `pip install
  --no-deps --only-binary=:all: --require-hashes` of `dockerfile-parse==2.0.1`
  and `setuptools==80.9.0` (their wheels' sha256 in the script; UBI lacks the
  first and has setuptools 53, the tool needs 61 or newer); clones the tool's
  repository, checks the tag `RPM_LOCKFILE_VERSION` dereferences to
  `RPM_LOCKFILE_COMMIT`, checks out the commit, installs it with `--no-deps
  --no-build-isolation` (build isolation would download an unpinned
  setuptools; and it must be installed: it finds its content origins through
  package entry points, so running it from the checkout fails with
  `KeyError: 'rpm_lockfile.content_origins'`, seen 2026-12-12), and runs it
  with `--image <base>`. Writes the
  header and the output to `rpms.lock.yaml`. Fails if the generator writes
  nothing.
- **`scripts/prefetch.sh`**: when `$DIR/rpms.lock.yaml` exists, copy it to
  `$CTX/src/.hermeto-rpm/rpms.lock.yaml` (fail if that path exists upstream)
  and append `{"type": "rpm", "path": ".hermeto-rpm"}` to `build.prefetch`
  (an object becomes a one-element array). Done before the `'[]'` shortcut, so
  an image with only RPMs to fetch still runs Hermeto.
- **`scripts/bump-base.sh`**: after the base check, when the image has a lock,
  run `scripts/rpm-lock.sh` whether or not the base moved (a fixed RPM can be
  published before the base that carries it), and report `changed=true` if the
  Containerfile or the lock changed. `auto-fix.sh` already calls `bump-base.sh`
  for an `os` finding, so the daily re-scan's fix branch relocks.
- **`scripts/check-image.sh` rule 27** (static, `make verify`):
  - `rpms.in.yaml` without `rpms.lock.yaml`, or the reverse, fails;
  - a `dnf`/`microdnf`/`yum install` in the Containerfile without a lock fails;
  - every such install must carry
    `--setopt=reposdir=/tmp/hermeto-output/deps/rpm/x86_64/repos.d`, and none
    may say `--nogpgcheck`, `gpgcheck=0`/`gpgcheck=False` or `--enablerepo`;
  - an image with a lock must have a UBI runtime base (`ubi<N>/<name>`);
  - the lock: `lockfileVersion: 1`, `lockfileVendor: redhat`, arches exactly
    `[x86_64]`, at least one package, every `url` (packages and sources) under
    `https://cdn-ubi.redhat.com/content/public/ubi/dist/ubi<N>/` where `<N>` is
    the base's major version, every checksum `sha256:<64 hex>`, every size a
    positive integer;
  - the header's `# base:` equals the Containerfile's
    `BASE_REGISTRY/BASE_IMAGE:BASE_TAG`.
- **`tools.env`**: `UBI_IMAGE` (`registry.access.redhat.com/ubi9/ubi`, by
  digest, Renovate comment) and the generator's tag and commit:

  ```
  # renovate: datasource=github-tags depName=konflux-ci/rpm-lockfile-prototype
  RPM_LOCKFILE_VERSION=v0.31.0
  RPM_LOCKFILE_COMMIT=f00029d350e0960f09764d9ba1687546cad64325
  ```

  `tests/run.sh`'s "tools.env shape" check learns this pair (a tag, then a
  40-hex commit, under a `github-tags` Renovate comment), and `renovate.json`
  gets a regex manager for it, the same shape as `image.yaml`'s
  `version`/`commit`.

### The end-to-end proof (`make test-hermetic`, the `hermetic` job of `images.yaml`)

`scripts/test-hermetic.sh` gains a second part, with the fixture
`tests/fixtures/rpm/` (`image.yaml` with `build.prefetch: '[]'`,
`rpms.in.yaml`, `rpms.lock.yaml` for `jq`, `Containerfile`):

1. a throwaway git checkout as the source, then `scripts/prefetch.sh
   tests/fixtures/rpm <ctx>` (network);
2. the dependency SBOM lists `pkg:rpm/redhat/jq@`;
3. build the fixture with `--network=none`: it installs `jq` and runs `jq
   --version` and `rpm -q jq`: must pass;
4. control: the same build with an empty prefetched repository: must fail, so
   the package is neither in the base nor reachable any other way.

`images.yaml`'s `paths` gains `tests/fixtures/rpm/**`.

### Not changing

`build-image.sh`, `build-certify.yaml`, the scanners, preflight, every existing
image. No image gets a lock in this story.

## Checks (red first)

All in `tests/run.sh` (unit level), written and seen failing before the code:

1. check-image rule 27, on copies of `tests/fixtures/image-good` given the
   fixture lock, input and an install line, and a base digest equal to the
   lock's header: passes as a whole; then fails each of: lock without input;
   input without lock; install without a lock; install without the reposdir
   option; install with `--nogpgcheck`; install with `--enablerepo`; a package
   from a non-UBI URL; a UBI 8 URL on a UBI 9 base; a checksum that is not
   sha256; no size; an `aarch64` arch; a lock whose header names another base
   digest; a lock on an `hi/` base.
2. `tools.env` shape: the generator's tag and commit pair is accepted, a
   short commit is not.
3. `scripts/rpm-lock.sh` against a fake engine that writes the generator's
   output: the lock gets the header with the Containerfile's base and the
   generator's version; a generator that writes nothing fails; an image with no
   `rpms.in.yaml` fails.
4. `scripts/bump-base.sh` on an image with a lock: relocks (header names the
   new digest) and says `changed=true`; relocks even when the base did not
   move; fails when relocking fails.
5. `scripts/prefetch.sh` is exercised end to end by `make test-hermetic`
   (needs the network and Hermeto); no unit case.

End to end: `make test-hermetic` locally and the PR's `hermetic` job.

## Human steps and outward-facing actions

None for the mechanism. Merging is the owner's. No component ID, secret or
visibility changes. Story B (Argo CD) is a separate pull request.

## Out of scope

- The Argo CD image (story B, SA-10278) and the barman-cloud sidecar (Y.1).
- A Renovate post-upgrade task that relocks on Renovate's base bumps: until
  then such a bump fails rule 27 and a person runs `scripts/rpm-lock.sh` on
  the pull request (follow-up).
- A published, signed image of the generator (like `tools/hermeto`), which
  would remove the in-container installs from `rpm-lock.sh` (follow-up).
- Source RPMs in the lock; RPM modules; `aarch64`; non-UBI repositories.
- Proving that `microdnf` refuses an unsigned package from the prefetched
  repository (⚠️ in ADR-003 decision 15 d).
- Preflight's `HasModifiedFiles` and `check-hygiene.sh`'s setuid rule on an
  image with added RPMs: seen first on story B's image.

## Done means

The roadmap Done line: the rule 27, `rpm-lock.sh` and `bump-base.sh` cases
pass in `ENGINE=docker make verify`; `make test-hermetic` passes locally and
in the PR's `hermetic` job (prefetch, SBOM, offline install, control);
ADR-003 revision 12 is accepted on the pull request. Docs moved: README
status, `CLAUDE.md` layout (`scripts/rpm-lock.sh`, the two files),
`docs/testing.md` (what `make test-hermetic` proves), `docs/references.md`
§27.
