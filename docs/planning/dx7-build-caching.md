# DX.7 — what a job downloads again comes from a cache it cannot poison

Story: `docs/roadmap.md` DX.7 (👍 raised and approved by the owner on
2026-12-25). Driver: Jira SA-10753 (no workflow caches anything), SA-10709
(Docker Hub refuses tool images to GitHub's runners), and the move to runners
of our own (DX.5 step 3, SA-10627), whose pods start with nothing.

## Why (one paragraph)

No workflow caches anything. Every image job downloads the trivy and grype
vulnerability databases again, pulls the same eight tool images by the same
digests, pulls the same toolchain and UBI images into the build, pulls the
kind node image, and has Hermeto fetch every dependency again when no lockfile
changed. Measured below, that is 132–188 seconds of a 7–19 minute job
(17–31 %), on every one of the thousands of image jobs a week (6,063 jobs in
the last 100 `images` runs alone). Docker Hub also refuses some of these
pulls outright (SA-10709), which fails a job and costs a whole re-run. On our
own runners (DX.5 step 3) each runner pod starts with an empty Docker, so
without a cache these downloads get slower, not faster. What a cache must
not do is give a pull-request job, which runs code from a public repository,
a way to change what another job, or a publish, reads.

## Measured (before)

GitHub-hosted `ubuntu-24.04` runners, the image job of a publish run (the same
job a pull request runs, plus push), read from the job's step timings
(`gh api repos/stakater/hardened-images/actions/jobs/<id>`) and its log's
timestamps (`.../jobs/<id>/logs`), 2026-12-25. The phases inside "Build" come
from the log: fetch is `make build` to the last `fetch-source:` line, prefetch
is the Hermeto image pulled to `prefetch: dependencies`, the base pulls are
`prefetch:` to the build's first step, and the offline build is the rest up
to `naming to localhost/`.

| Seconds | memcached (C) | kopia (Go + npm) | keycloak (Maven) | operaton (Maven + npm) |
|---|---|---|---|---|
| Job (job id, date) | 445 (159533907016, 12-24) | 543 (159695338682, 12-24) | 630 (154362232772, 12-17) | 1,112 (156361947026, 12-20) |
| 8 tool image pulls (Hermeto's alone) | 32 (15) | 22 (9) | 15 (9) | 31 (16) |
| fetch-source (git, pinned commit) | 2 | 3 | 6 | 12 |
| Prefetch (Hermeto downloads) | 5 | 17 | 36 | 58 |
| Toolchain and UBI image pulls in the build | 2 | 21 | 10 | 20 |
| Offline build (compile) | 16 | 54 | 122 | 500 |
| trivy database download | 7 | 5 | 5 | 5 |
| grype run, with its database download ⚠️ | 81 | 62 | 61 | 66 |
| kind node image (`Ensuring node image`) | 9 | 5 | 5 | 9 |
| Smoke and functional test step | 251 | 307 | 270 | 224 |
| **Downloaded again every run** (sum of the rows above other than fetch, compile and tests) | **136 (31 %)** | **132 (24 %)** | **132 (21 %)** | **188 (17 %)** |

⚠️ grype prints nothing while it downloads and loads its database, so the log
cannot split that from the scan. The scan of one image archive takes seconds
in `scripts/site-data.sh`'s runs, which load the database once and then set
`GRYPE_DB_AUTO_UPDATE=false`; step 1 measures the split, and the "after"
column records it.

How often: the last 100 `images` runs (2026-12-23 12:04 to 2026-12-25 06:02
UTC, 42 hours) had 6,063 jobs; since 2026-12-18 there were 413 `images` runs,
55 `publish` runs (859 jobs), 11 `rescan` runs (721 jobs, each scans) and 15
`retest` runs (1,239 jobs, each makes a kind cluster). At 100 seconds a job,
1,000 jobs are 28 runner-hours. With the cap of 6 jobs at once (DX.5 step 1),
a 100-image pull request finishes about 35 minutes sooner.

What a cache does **not** touch: the wait for a GitHub runner (20–43 minutes
measured by DX.5; DX.5 step 3 is the answer to that), the offline compile
(16–500 seconds; see "Out of scope"), and the tests themselves (224–307
seconds; images pulled inside kind for test fixtures are not in the log ⚠️,
and the pull-through cache covers them).

## Governing constraints

- **ADR-003, invariant 2:** builds run with `--network=none` after a Hermeto
  prefetch. A cache may make the prefetch faster; it never puts anything into
  the offline build that a lockfile does not verify.
- **ADR-004, invariant 3:** every image input is pinned by digest. That is
  what makes an image cache safe to share: the client asks for a digest and
  checks what it gets against it.
- **ADR-008:** the CVE gate's two scanners. A vulnerability database no
  lockfile verifies; a changed one could hide a CVE. So only a trusted job on
  `main` writes it, and every job records which one it used.
- **This repository is public, and a pull request's code runs on the
  runner.** Anything a pull-request job can write and another job reads must
  be verified on read (content-addressed), or written only by a job on
  `main`.
- **Only `stakater/actions`** in workflows, pinned by SHA (CLAUDE.md). It has
  no cache action. This plan needs none (step 1 uses a registry); if one is
  wanted later it is added there first, with its `/add-action`.
- **GHCR packages are private** (ADR-002 rev 23): a new package is private;
  jobs read it with `packages: read`, as they already read
  `ghcr.io/stakater/tools/hermeto`.
- **Secrets by reference:** no registry credential goes into a cache that
  every job can read (a pull-through cache with a login serves what that
  login can read).
- **ADR-007 rev 7 (DX.5, PR #816):** the build runners hold no secret and no
  RBAC; the caches below hold none either.
- **Human steps stay human:** an agent never applies anything to the cluster
  or to the organisation's runner configuration.

## Prior art

`docs/references.md` §34, read 2026-12-25:

- GitHub's dependency cache: a pull request's cache is saved under its merge
  ref and "cannot be restored by the base branch or other pull requests"; a
  run restores caches of its own branch, the base branch and the default
  branch ✅. The same rule we apply by hand: `main` writes, pull requests
  read.
- The CNCF registry (`distribution`) as a pull-through cache
  (`proxy.remoteurl`): one upstream per instance; the Docker daemon's
  `registry-mirrors` applies to Docker Hub only; a mirror configured with a
  login serves that login's private images ✅.
- trivy's air-gap guide: the vulnerability database is an OCI image, and can
  be hosted in a registry of one's own ✅. We already pull it from
  `mirror.gcr.io/aquasec/trivy-db:2` (the kopia log above).
- Our own `scripts/site-data.sh`: grype's database loaded once, then
  `GRYPE_DB_AUTO_UPDATE=false` for each scan ✅.
- Konflux builds hermetically with no build cache; its speed comes from the
  prefetch being an OCI artifact that later tasks read by digest ⚠️ (not
  re-read for this story).

No reference was found for scanner databases published as a signed OCI
artifact by one scheduled job and read by digest by every other; it is the
trivy guide's "host it yourself" done for both scanners. Named as a risk in
§34.

## Design

```mermaid
flowchart LR
  subgraph main["trusted: a job on main only"]
    S["scanner-db.yaml<br/>every 6 hours"]
  end
  S -->|push by digest| DB[("ghcr.io/stakater/tools/scanner-db<br/>private, OCI")]
  subgraph job["any job, a pull request's too"]
    P[prefetch] --> B["offline build<br/>--network=none"]
    B --> SC["scan: trivy + grype<br/>no database update"]
  end
  DB -->|pull by digest, age checked| SC
  subgraph cluster["test cluster, our runners only"]
    M["pull-through caches<br/>one per registry"]
    H["package caches<br/>Go, npm, PyPI, crates, RPM"]
  end
  M -->|"image by digest,<br/>checked by the client"| P
  M --> B
  H -->|"files checked by Hermeto<br/>against the lockfiles"| P
```

The candidates, ranked by measured saving:

| # | Cache | Saving a job | Risk if poisoned | How it is kept safe | Where |
|---|---|---|---|---|---|
| 1 | trivy and grype databases, one snapshot | 55–75 s (grype's ⚠️) + 5–7 s | A CVE hidden: the gate passes an image it should fail | Written only by `scanner-db.yaml` on `main`; read by digest; its age checked; its digest in the evidence | Both kinds of runner |
| 2 | Pull-through registry cache, for every image pulled by digest (tools, toolchains, UBI bases, kind node, test fixtures) | 23–60 s on GitHub's runners, more on ours; and no Docker Hub refusals (SA-10709) | None that a client accepts: the client checks each manifest and layer against the digest it asked for | Digest refs only (a tag is never rewritten to the cache); no login in the cache | Our runners (DX.5 step 3) |
| 3 | Package caches behind Hermeto | 4–50 s (most for Maven and npm) | None that Hermeto accepts: each file is checked against the lockfile's checksum | Hermeto still verifies; same SBOM with and without | Our runners |
| 4 | kind node image in the runner image | 5–9 s | As 2 | Not done separately: the runner pod's Docker storage is an empty volume, so an image baked into the runner image still has to be loaded; cache 2 serves it | — |
| 5 | Go module cache from a verified go.sum | Included in 3 | — | It is Hermeto's gomod output; cache 3 already feeds it | — |
| — | Compile caches (Go's build cache, BuildKit layers or cache mounts) | 16–500 s, the largest | A changed object file ends up in a published image, and nothing checks it | **Not done:** it feeds the offline build an input no lockfile verifies (ADR-003). Out of scope, SA-10765 | — |

### Step 1: one scanner database snapshot, for every job (works today)

- New workflow `.github/workflows/scanner-db.yaml`: `schedule` every 6 hours
  and `workflow_dispatch`, on `main` only (`if: github.ref ==
  'refs/heads/main'`), no `pull_request` trigger, `permissions: packages:
  write` on that job alone. It runs a new script.
- New script `scripts/scanner-db.sh`:
  - `pull <dir>`: with the pinned crane (`lib.sh`'s `crane`):
    resolves the newest snapshot tag, pulls it **by digest**, unpacks the
    trivy database into `<dir>/trivy` and grype's into `<dir>/grype`, and
    fails if the snapshot is older than `SCANNER_DB_MAX_AGE` (default 30
    hours: 6-hour refreshes, plus a missed one or two). It prints the digest.
  - `build <dir>`: what the scheduled job runs: `grype db update` and
    `trivy image --download-db-only`, each from its pinned image in
    `tools.env`, into a fresh directory; records each database's own build
    time; pushes one OCI image, `ghcr.io/stakater/tools/scanner-db:<UTC
    timestamp>`, with `crane append` (a new tag each time, never moved:
    ADR-002 rule 3 applied to a tool), and signs it with the job's identity
    like a tool image.
- `scripts/scan-image.sh` and `scripts/rescan-image.sh`: when
  `SCANNER_DB_DIR` is set, mount it read-only and run trivy with
  `--skip-db-update` and grype with `GRYPE_DB_AUTO_UPDATE=false`; record the
  snapshot digest and both databases' build times in the evidence
  (`evidence/scanner-db.txt`) and in the test result. When it is not set (a
  person's laptop), they download as today. When the snapshot cannot be
  pulled, or is too old, the step **fails**: it never falls back silently to
  a fresh download, which would make two jobs of one run scan against
  different databases without saying so. ⚠️ Owner to confirm: fail, or fall
  back and say so in the evidence; this plan fails (CLAUDE.md: "a check that
  cannot run must fail").
- `build-certify.yaml` and `rescan.yaml`: one step before the scan,
  `scripts/scanner-db.sh pull "$RUNNER_TEMP/scanner-db"`, with the existing
  `packages: read`. The daily re-scan starts after a refresh and uses the
  snapshot like every other job.
- What this adds besides time: every job of a run scans against the same
  databases, and the evidence says which.
- **Lands in two pull requests** (2026-12-25): a scan that reads the
  snapshot fails until one exists, and only a run of `scanner-db.yaml` on
  `main` can make one. So the first adds `scripts/scanner-db.sh` and
  `scanner-db.yaml` (no scan reads it yet; `scanner-db.sh` is listed in
  `pr-images.sh`'s `STATIC_SCRIPTS`, used by that workflow only), the owner
  merges it and starts the workflow once (`docs/setup.md` §1c), and the
  second makes `scan-image.sh`, `rescan-image.sh` and their workflows read
  it, and measures the "after" from its own CI run. trivy's Java database
  is not in the snapshot: trivy downloads it, only for an image with Java
  archives, as before (SA-10841).

### Step 2: pull-through caches on the test cluster (after DX.5 step 3's pilot)

- `deploy/build-cache/` in this repository (no secret in it; the cluster's
  owners apply it): namespace `hardened-images-build-cache`; one registry
  (`distribution`, pinned by digest in `tools.env`) per upstream we pull
  from, each with `proxy.remoteurl` set and **no login**:
  `registry-1.docker.io`, `quay.io`, `registry.access.redhat.com`,
  `registry.k8s.io`, `mirror.gcr.io`. Not `ghcr.io`: its packages are
  private, and a cache with a login would serve them to every job.
- Each on a ReadWriteOnce volume on the build nodes (start at 200 GiB, its
  garbage collection on), a Service, and a NetworkPolicy: reached only from
  the build runners' namespace, egress only to its upstream.
- The runner pod (in the organisation's runner configuration): the Docker
  sidecar's `daemon.json` `registry-mirrors` for Docker Hub; a BuildKit
  configuration with a `mirrors` entry per registry for the build's own
  pulls; and the environment variable `IMAGE_MIRRORS` (`host=cache-host`
  pairs).
- `scripts/lib.sh`: one function, `mirror_ref <ref>`, used by every tool
  `docker run` and by the kind node image. It rewrites only a reference
  pinned by digest, and only for a host in `IMAGE_MIRRORS`. A reference with
  a tag only is returned unchanged. On GitHub's runners `IMAGE_MIRRORS` is
  empty and nothing changes (SA-10709 may set `registry-1.docker.io=mirror.gcr.io`
  there with the same function).
- kind: `scripts/smoke-kind.sh` adds the mirrors to the cluster's containerd
  (`containerdConfigPatches`, `config_path` per registry), so images a test
  pulls inside kind come from the cache too.

### Step 3: Hermeto's downloads through package caches (our runners)

- `deploy/build-cache/` also runs one caching proxy per package ecosystem
  Hermeto fetches from: Go modules (`GOPROXY`), npm, PyPI, crates and the
  UBI RPM repositories. ⚠️ Which proxy: one that is itself an admitted
  image or a Red Hat one; chosen in the pilot, recorded in §34 before it is
  used.
- `scripts/prefetch.sh` passes the proxies to Hermeto's container from
  `PACKAGE_MIRRORS` (unset: as today). ⚠️ Not checked: that each Hermeto
  fetcher honours a proxy setting (`GOPROXY` for gomod; `HTTPS_PROXY` or an
  index URL for the others). The pilot checks each; a fetcher that does not
  is left as it is.
- Hermeto still checks every file against the lockfile (go.sum, the npm
  lockfile's integrity, pip hashes, Cargo.lock, `rpms.lock.yaml`,
  `artifacts.lock.yaml`), so a wrong file from the cache fails the prefetch;
  the Maven lockfile (L.3) is an OCI image pulled by digest, so cache 2 covers it.

### Step 4: measure after

Run the pilot workflow of DX.5 (`runner-pilot.yaml`) for memcached, kopia and
keycloak, with and without the caches, on the same runner kind, and fill the
"after" table below. Repeat on GitHub's runners for step 1 alone.

| Seconds, after | memcached | kopia | keycloak |
|---|---|---|---|
| Job, GitHub's runners, step 1 | — | — | — |
| grype run, database preloaded | — | — | — |
| Job, our runners, no cache | — | — | — |
| Job, our runners, steps 1–3 | — | — | — |

**Not changing:** what any job checks; the offline build; the signing and
publishing path; the scanners' versions; `tools.env` as the one place a tool
is pinned. The DX.5 plan's "shared read-mostly volume" for the scanner
databases is replaced by step 1's snapshot: one writer, read by digest, the
same on both kinds of runner. Its Hermeto row is step 3.

## Checks (red first)

- `tests/run.sh`, "scanner db": `scanner-db.sh pull` fails on a snapshot older
  than `SCANNER_DB_MAX_AGE`, on a digest that does not match the tag it
  resolved, and when the registry cannot be reached (fixtures, a local
  registry as `publish-rehearsal.sh` uses). It never exits 0 without a
  database.
- `tests/run.sh`, "scan uses the snapshot": with `SCANNER_DB_DIR` set,
  `scan-image.sh` passes `--skip-db-update` and `GRYPE_DB_AUTO_UPDATE=false`,
  mounts the directory read-only, and writes `evidence/scanner-db.txt` (a fake
  engine records the arguments, as other tests in `tests/run.sh` do).
- `tests/run.sh`, "a pull request cannot write a shared cache": no workflow
  with a `pull_request` trigger has `packages: write` or runs
  `scanner-db.sh build`; `scanner-db.yaml` has no `pull_request` trigger and
  its job checks `github.ref`. Fails on a fixture workflow that breaks each.
- `tests/run.sh`, "mirror only by digest": `mirror_ref` rewrites
  `docker.io/x@sha256:…` when `IMAGE_MIRRORS` names the host, and leaves a
  tag-only reference, an unknown host, and an empty `IMAGE_MIRRORS`
  unchanged.
- `tests/run.sh`, "no login in a cache": the files in `deploy/build-cache/`
  hold no `username`, `password` or Secret reference, and no cache for
  `ghcr.io`.
- Image level, in the pilot: a cached prefetch writes the same dependency
  SBOM as an uncached one, for each of the three images (compared with `jq
  -S`, timestamps removed); a module file changed in the Go cache makes the
  prefetch fail; `make test-hermetic` still passes on our runners with the
  caches on.
- Manual, by the cluster's owners after applying step 2: a push to a cache
  from a build runner pod is refused (⚠️ check that `distribution` in proxy
  mode refuses pushes; if not, a read-only route in front of it), and a pull
  of a private `ghcr.io` package through any cache fails.

## Human steps and outward-facing actions

What the cluster's owners and an organisation admin apply. Nothing here is
done by an agent.

| What | Where | Who | Step |
|---|---|---|---|
| Accept this plan (and the owner's answer on "fail or fall back") | this pull request | the owner | — |
| Merge step 1; start `scanner-db.yaml` once by hand, so a snapshot exists before the first scan that needs it | GitHub | the owner | 1 |
| Namespace `hardened-images-build-cache`, the registries, their volumes (200 GiB each to start, on the build nodes), Services and NetworkPolicies from `deploy/build-cache/` | the test cluster | the cluster's owners | 2 |
| The runner pod's Docker `registry-mirrors`, BuildKit mirrors, `IMAGE_MIRRORS` and `PACKAGE_MIRRORS` | the organisation's runner configuration | an organisation admin | 2, 3 |
| Egress from the cache namespace to the upstream registries and package indexes only | the cluster's network policy, or its egress firewall | the cluster's owners | 2, 3 |
| Decide whether a Docker Hub account is used for the Docker Hub cache (a read-only token of an account with no private repositories, as a Secret on the cluster), or anonymous pulls stay | the test cluster | the owner | 2 |
| Run the after-measurement and record it | `runner-pilot.yaml` | anyone, by hand | 4 |

## Out of scope

- **Compile caches** (Go's `GOCACHE`, BuildKit layer caches or cache mounts
  into the offline build): the largest phase (16–500 s), and the one a cache
  would speed most. It puts into the build an input no lockfile verifies, so
  it needs an ADR-003 revision and the owner's decision first. Filed as
  SA-10765; not proposed here.
- **The wait for a runner:** DX.5 step 3.
- **A `stakater/actions` cache action:** not needed by this plan. If GitHub's
  cache is wanted later, the action is added there first.
- **Moving tool images off Docker Hub** for GitHub's runners: SA-10709; it can
  use step 2's `mirror_ref`.

## Done means

- Steps 1–3 merged, each with its checks above green and `make verify` green
  in CI.
- The "after" table filled for memcached, kopia and keycloak, before and after
  on the same runner kind, and the grype database split measured.
- The ⚠️ marks above resolved or still open with what would resolve them.
- README "What a pull request runs", `docs/setup.md` (the scanner snapshot,
  and what the cluster's owners apply) and CLAUDE.md's layout
  (`scanner-db.sh`, `deploy/build-cache/`) updated.
- SA-10753 closed with the pull requests listed.
