# B — Argo CD on UBI, with our Valkey

Story: `docs/roadmap.md` B (👍 Approved by the owner 2026-12-12/13, Jira
SA-10278). Driver: SCO deploys itself with Argo CD, a back-office tool, not
customer-facing (Flux is SCO's customer-facing GitOps; owner, 2026-12-13).
Needs story U.1 (UBI packages from a lockfile, merged as PR #410).

## Why (one paragraph)

Upstream's image (`quay.io/argoproj/argocd`) is Ubuntu 26.04 with Helm,
Kustomize and Git LFS downloaded as release binaries at build time, and
upstream's install runs Redis 8 for the cache (RSALv2, SSPLv1 or AGPLv3; under
AGPLv3 it would need the owner's sign-off, `docs/licences.md`). Valkey (BSD),
already built here, does the job with no conditions. SCO must install in air-gapped
clusters, OpenShift and vanilla Kubernetes, from images the factory patches.
A spike on 2026-12-12 showed that upstream's `install.yaml` with only the
Redis image swapped for our Valkey syncs an Application from a git server in
the namespace, with Valkey holding the cache. So: one `argocd` image, rebuilt
from source on UBI, and our Valkey as its cache.

## Governing constraints

- **ADR-002 rule 1:** admission (a) Red Hat's Argo CD
  (`openshift-gitops-1/argocd-rhel9`) is licensed only as part of OpenShift
  GitOps; (b) Apache-2.0 (Helm, Kustomize Apache-2.0; tini MIT; argo-ui
  Apache-2.0); (c) v3.6.6 released 2026-12-10; (d) SCO.
- **ADR-002 rule 2, ADR-003 decisions 1, 8, 10, 13 b, 15:** pinned commit;
  Go modules, the UI's pnpm packages and the RPMs prefetched by Hermeto's
  typed fetchers; no network in the build; build tools and shipped tools that
  upstream downloads as binaries are built from pinned extra sources.
- **ADR-003 decision 8:** pnpm stays on 11.x (12 refuses the lockfile Hermeto
  rewrites); upstream names pnpm 12.3.4.
- **ADR-003 decision 15 (U.1):** git-core, openssh-clients, git-lfs from
  `rpms.in.yaml`/`rpms.lock.yaml`, check-image rule 27.
- **ADR-004:** ubi9/ubi-minimal by digest; every toolchain image by digest.
- **ADR-010:** a functional test with controls; the mutation check; the
  re-run rule.
- **ADR-007 rev 6, `docs/testing.md`:** the test installs Argo CD's CRDs
  (`smoke/crd-groups.txt`: `argoproj.io`) and deletes them afterwards
  (`smoke/cleanup.sh`); everything else is namespaced (upstream's
  `namespace-install.yaml`); only kubectl and the test's namespace.
- **`docs/licences.md`:** Valkey, never Redis.

## Prior art

- Images in this repository: `images/prometheus` (Go binary with a pnpm UI
  built in a stage of its own), `images/traefik` (a build input upstream does
  not checksum, checked against something upstream does pin),
  `images/vector` and `images/valkey` (build tools from pinned extra sources;
  CMake from source in the gcc image), `images/external-secrets` and
  `images/cloudnative-pg` (upstream's own manifests from the pinned source,
  rendered with the image under test).
- `docs/references.md` §27 (Konflux RPM lockfiles), as used by U.1.
- Removing setuid and setgid bits from programs an image does not need:
  Iron Bank's hardening guidance (`docs/references.md` §1), dockle
  CIS-DI-0008 (what `check-hygiene.sh` copies).

## Design

### `images/argocd/image.yaml`

- `upstream`: argoproj/argo-cd v3.6.6 at
  `3d73af9026d331c8f939192cf76d7114dd39d8b7` (re-confirmed with
  `git ls-remote` on 2026-12-13).
- `build.prefetch`: `gomod .` (gitops-engine is a local replace in the same
  module graph), `pnpm ui`, `gomod _sources/helm`,
  `gomod _sources/kustomize/kustomize`.
- `build.extraSources`, each at the version upstream's image ships
  (`hack/tool-versions.sh` at the pinned commit):
  - helm v4.3.3 (`cd79a894…`), built;
  - kustomize `kustomize/v5.8.3` (`6e4452f7…`), built from its own module
    with `GOWORK=off`;
  - tini v0.19.0 (`de40ad00…`, Ubuntu's tini), built;
  - CMake v3.31.12, to build tini, not shipped (as Valkey's build);
  - argo-ui at `f941b0a3…`, `untagged` (argo-ui has no release tags; it is
    the commit `ui/package.json` names): only compared, never built.
- `staging.visibility: public` (owner, 2026-12-13); `consumers: SCO`;
  `redhat.componentId` the placeholder.
- `test.command`: `argocd version --client`; `test.version`: the same with
  `--short` (`argocd: v3.6.6+3d73af9`). No `badConfig`: Argo CD reads its
  configuration from the Kubernetes API, not a file.

### `images/argocd/Containerfile`

- **ui** (node 24.17.0, pnpm 11.29.0, both by digest): first the argo-ui
  check: exactly one `*argo-ui*` archive in the pnpm prefetch; unpacked, it
  holds only regular files and directories, and every file is byte for byte
  the file of the pinned commit `fetch-source.sh` fetched by git. Then
  `pnpm install --frozen-lockfile` offline and upstream's `pnpm build`
  (`NODE_ENV=production NODE_ONLINE_ENV=online`, 8 GB heap) into
  `ui/dist/app`.
- **tools** (gcc 14-bookworm by digest): CMake bootstrapped from its source;
  tini's dynamically linked target, checked to need only `libc.so.6` and no
  glibc symbol newer than 2.34 (ADR-003 decision 9).
- **build** (golang 1.27.5 by digest): `go build ./cmd` with upstream's
  Makefile flags (version, commit, tree state, tag, kubectl version; no build
  date) and the `timetzdata` tag; Helm with its Makefile's flags; Kustomize
  with `create-release.sh`'s flags; both print the pinned version.
- **runtime** (ubi9/ubi-minimal by digest), one RUN: `microdnf install` of
  git-core, openssh-clients and git-lfs from the prefetched repositories;
  setuid and setgid bits removed from the files the install added (openssh
  needs util-linux, which brings `su`, `mount` and others); user and group
  `argocd` 999, home writable by group 0; `git lfs install --system`; a link
  per component to `/usr/local/bin/argocd`; upstream's `/app/config` layout
  and wrappers. `ENTRYPOINT ["/usr/bin/tini", "--"]`, `USER 999`, as
  upstream.

`rpms.lock.yaml` (written by `scripts/rpm-lock.sh`, 2026-12-13): git-core
2.52.1, git-lfs 3.7.1, openssh(-clients) 9.9p1, and what they need that the
base lacks: cracklib, cracklib-dicts, expat, gzip, less, libcbor, libdb,
libeconf, libedit, libfdisk, libfido2, libpwquality, libutempter, openssl,
pam, util-linux, util-linux-core.

### The smoke test (`smoke/deploy.sh`, `cleanup.sh`, `crd-groups.txt`)

Upstream's `manifests/namespace-install.yaml` and `manifests/crds/` from the
pinned source (`TEST_SOURCE`): every `quay.io/argoproj/argocd` container
becomes `TEST_IMAGE`, the Redis container `VALKEY_IMAGE` (our published
Valkey, by digest, `tools.env`), Dex's Deployment is left out; restricted pod
security, arbitrary UID, no route to the internet; a cluster secret for this
cluster limited to the namespace. A git server pod (`GIT_SERVER_IMAGE`, Red
Hat's `ubi9/python-312`, which has git) serves `apps.git` with
`git http-backend` under Python's CGI server. Passes when the five workloads
are available, each Argo CD container runs the image under test, and nothing
restarted. The cleanup deletes the three `argoproj.io` CRDs this run made.

### The functional test (`functional/test.bats`)

Per run, names prefixed with a run number (the re-run rule):

1. control: an Application whose path is not in git gets a
   `ComparisonError` naming the path, creates no ConfigMap, is not Synced;
2. plain manifests: the ConfigMap appears, the Application is Synced and
   Healthy, the object carries Argo CD's instance label;
3. a change committed to git (hard refresh) is applied, and the
   Application's revision is the new commit;
4. a Kustomize directory (`namePrefix` shows Kustomize ran);
5. a Helm chart (`.Release.Name`, `.Values` show Helm ran);
6. an ApplicationSet's list generator makes an Application, owned by it,
   which syncs;
7. Valkey (`INFO server` says `valkey_version`) holds `mfst|` keys (the repo
   server's manifests) and `app|resources-tree|<this run's app>` (the
   controller's);
8. the API server serves the UI page, its main bundle (over 100 kB), and
   `/api/version` equal to the image's version.

The smoke test's mutation check replaces every Argo CD container with UBI
minimal: nothing syncs and the test fails.

### Not changing

The pipeline, every other image, ADRs (no new decision: each part has a
reference above).

## Checks (red first)

- Static: `make verify` (check-image rules 14, 17, 20, 21, 22, 27 on the new
  directory; hadolint; shellcheck of the new scripts; `tools.env` shape for
  `VALKEY_IMAGE` and `GIT_SERVER_IMAGE`; `check-secret-reads.sh`: the test
  reads `argocd-redis` with `-n "$NS"`).
- Red: the functional test against an empty namespace fails (no git server,
  no Argo CD); the smoke test's mutation check proves it fails with the
  image replaced.
- Image and end to end: the PR's `images` workflow (build, image test,
  hygiene, CVE gate, preflight, smoke on kind). The Apple Silicon machine
  is too slow for the image build under emulation, so the CI run is the
  image-level evidence. The deploy script and functional test were first run
  on a local kind cluster with upstream's own multi-arch image as
  `TEST_IMAGE`, which proves the test, not our image.

## Human steps and outward-facing actions

- Merging is the owner's; it publishes `ghcr.io/stakater/ubi/argocd`.
- Partner Connect component, export questionnaire, `rh-argocd` environment:
  a person, if and when the owner wants it at Red Hat.

## Out of scope

- Dex (`images/dex`) running with Argo CD's wrapper: the test leaves Dex out.
- SSH repositories: openssh-clients is installed but the test uses HTTP. As
  upstream's image, ssh needs the running UID in `/etc/passwd` (999 is); an
  arbitrary OpenShift UID is not.
- connect-proxy (upstream installs it from Ubuntu; UBI has no package).
- The licence texts of the JavaScript packages bundled into the UI (the same
  ⚠️ as Prometheus).
- SCO's chart switching to this image and to Valkey (SCO's repository).
- OpenShift level 2: runs on the first publish and the daily re-test; if the
  cluster has OpenShift GitOps' `argoproj.io` CRDs, the CRD guard stops the
  run there and the image needs `test.openshiftWaiver` (follow-up).

## Done means

The roadmap Done line: the PR's CI builds `argocd`, passes the image test,
hygiene, CVE gate, preflight, and the smoke and functional tests on kind with
the mutation check; `make verify` passes; README status row and this plan
committed. ⚠️ Open until seen: preflight's `HasModifiedFiles` with the
setuid change and `useradd` in the same layer as the install.
