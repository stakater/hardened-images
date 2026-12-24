# hardened-images

Hardened images of the upstream open-source software that Stakater products (MTO, SCO, Reloader Enterprise) ship. Each is rebuilt from source on Red Hat UBI and published with SBOMs, a signature, build provenance and a signed record of the tests it passed. Some are also certified by Red Hat; the Status table says which, and no other is called certified.

## What "hardened" means here

"Hardened" has no standard definition, so this is ours. Every image published from this repository:

- is **rebuilt from source** at a pinned upstream commit, with the network off during the build, on a digest-pinned Red Hat UBI base, or on Red Hat's hardened image of the same product when the image is that product plus our additions (`valkey`; ADR-003, ADR-004);
- has **no fixable critical or high vulnerability** according to two scanners, trivy and grype, or a dated exception that its named owner accepted and that runs out within 30 days; such an image ships a known vulnerability until then (ADR-008 §6);
- **runs as a non-root, arbitrary user** with a read-only root filesystem, no capabilities and no route to the internet, and passes its smoke test that way under restricted pod security (on kind; not yet on OpenShift);
- passes **checks applied to every image**: a numeric user, a safe `PATH`, no password hashes, no setuid files beyond the base image's, nothing left behind by the build, the pinned version, a clean stop when asked (ADR-010);
- **does its job**: a functional test of what it is for, with a control, or a dated waiver that runs out within 30 days (ADR-010);
- is **tested again every day as published**, and scanned again every day;
- is **signed**, with two SBOMs, build provenance and a signed list of the tests it passed attached.

The repository was called `certified-images` until 2026-12-01. It was renamed because only images Red Hat lists are certified, and most are not yet.

**We build on existing, proven implementations rather than inventing our own:** Iron Bank, OpenShift ART, Konflux/Hermeto, Chainguard, Crossplane packaging. See [docs/references.md](docs/references.md).

## Decisions
| ADR | Decision |
|---|---|
| [001](docs/adr/ADR-001-record-architecture-decisions.md) | How we record decisions: ADR format, revise or supersede, ⚠️ for unverified claims |
| [002](docs/adr/ADR-002-certified-ubi-rebuilds.md) | Umbrella: one factory, admission, allowed deviations, versions, patch SLA, governance |
| [003](docs/adr/ADR-003-hermetic-builds.md) | Commit-pinned source, Hermeto prefetch, `--network=none`, dependency-only patches |
| [004](docs/adr/ADR-004-base-images.md) | `BASE_REGISTRY/BASE_IMAGE/BASE_TAG`, digest-pinned UBI (or `hi/<name>`, rev 4) and toolchain, Renovate |
| [005](docs/adr/ADR-005-artifact-kinds-crossplane.md) | `kind: container / xpkg`; SCO Crossplane wrappers (Proposed) |
| [006](docs/adr/ADR-006-stakater-owned-upstreams.md) | Our own repos carry `Containerfile.ubi` + call the reusable workflow (Proposed) |
| [007](docs/adr/ADR-007-build-platform.md) | GitHub Actions; Konflux re-evaluated when a trigger fires |
| [009](docs/adr/ADR-009-image-labels.md) | Image labels: what built it, what is inside, what it is based on (Proposed) |
| [008](docs/adr/ADR-008-supply-chain-evidence.md) | SBOMs, cosign, provenance, CVE gate + daily re-scan, OpenVEX exceptions |
| [010](docs/adr/ADR-010-proving-an-image-works.md) | How an image is proven to work: functional tests, checks for every image, daily re-test (Proposed) |
| [011](docs/adr/ADR-011-approved-image-list.md) | One approved list of image digests for Stakater products, read by every check. Revision 2 is proposed and not built: the list moves to a private repository (story A.3) |
| [012](docs/adr/ADR-012-hardened-helm-charts.md) | Hardened Helm charts, in three cases: a chart a product wraps is hardened in the product's own wrapper, one pull request per chart, with the images, the approved list and the checks from the factory; a chart no product wraps is wrapped and published by the factory (revision 4); where no upstream chart passes the bar, the factory writes one from scratch (revision 6). Factory charts are private (revision 5) (Proposed revision 6) |

## Status
**Pull requests build and check, end to end, every image they can affect (every image when they touch a script, a workflow or `tools.env`; story DX.3). Staging to GHCR works: the first image is staged, signed and attested. Nothing is published to Red Hat or certified yet.**

| Stage | State |
|---|---|
| Checks on the repo itself (`make verify`) | Runs on every PR |
| Pinned source → Hermeto prefetch → offline build | Runs on every PR |
| Start-up test, SBOMs, CVE gate, preflight dry run | Runs on every PR |
| **Smoke test as a pod** on a local cluster under restricted pod security | Runs on every PR. An approximation of OpenShift, **not OpenShift** |
| Smoke test on a real OpenShift cluster (level 2), gating promotion to Red Hat, and daily on every published release | The runner exists, inside a cluster the owner states is **dedicated** to these tests (ADR-007 rev 6), and has passed level 2 by hand in one namespace (dex, prometheus, netbird-management, 2026-12-04). From 2026-12-07 it is cluster-admin there (`deploy/openshift-runner/`, applied by the cluster's owners while the runner is idle), so every image is run on OpenShift, except traefik, which is vanilla-only by design. Three checks keep a test to its own objects: it may not change or delete a cluster-scoped object it did not create, install a CRD the cluster already has, or read a secret outside its own project (`docs/testing.md`, SA-10054). ⚠️ Not yet run with cluster-admin: the first daily re-test will show which images need changes (story P.2b, level 2) |
| Release numbering, push, promotion by digest | Rehearsed on every PR against a throwaway local registry |
| **Staging to GHCR**: push, cosign signature, SBOM attestations, provenance | Works. First run 2026-11-26. Provenance verified from outside CI with `gh attestation verify`; the `cosign verify` commands have not been run yet |
| **Red Hat, when Red Hat lists and we host** (setup B): submit the GHCR image | Submission and certification work (first on 2026-11-27). ❌ The certified image is not yet pullable from Red Hat's address, so the route is **not proven end to end** |
| **Red Hat, when Red Hat hosts** (setup A): login, copy by digest, signing, submit | Works. First run 2026-11-27 with OpenCost: logged in, copied the same digest, signed, submitted. Publication waits on Red Hat's export approval, so a pull from Red Hat's address is **not yet seen** |
| **Daily re-scan** of published images, one issue per image, automatic fix pull request | Built. The re-scan was run by hand against the three published images (no findings). The scheduled run, the issue and the automatic pull request have **not run yet** |
| **UBI packages in an image, from a lockfile** (ADR-003 decision 15, story U.1) | Built, ⚠️ not yet used by an image: `make test-hermetic` (every PR) prefetches a test fixture's locked UBI package with Hermeto's `rpm` fetcher and installs it with the network off. Argo CD (story B) is the first image to use it. A Renovate base bump of an image with a lock fails check-image rule 27 until `scripts/rpm-lock.sh` is run on it |
| **Patched Hermeto** (ADR-003 decision 12, for Vector, issue #221) | Published 2026-12-04, public and signed: `ghcr.io/stakater/tools/hermeto:0.64.0-1`, pinned by digest in `tools.env`; every build prefetches with it |
| `CODEOWNERS`, branch protection, Renovate app | Not set up. They need a repository admin |

**Licences:** [one page](docs/licences-tldr.md) on what each licence lets us do; [the full guide](docs/licences.md) for the detail.

**Catalogue site:** https://stakater.github.io/hardened-images/, titled **Stakater Hardened Artifacts** since 2026-12-23, lists every image with its releases, evidence and Red Hat status, generated from this repository (story S.1). **Charts** (`charts.html`, owner 2026-12-23): the Helm charts the factory builds (`charts/<name>/`, ADR-012 revision 4), each with its version, the upstream chart it wraps, the images it runs and its chart test; private, as the packages are, so no pull or install command is shown, and "No charts published yet" while there is none. ⚠️ Not live until its pull request merges. Since ADR-002 revision 24 (2026-12-21) that includes private images: browsable and searchable like the rest, with no address that pulls without credentials; their pages say they are available to customers through Stakater. ⚠️ Live from the first generation after its pull request merges. Live since 2026-11-28; each image has a page with its container details, releases, signed SBOM, verify commands, a full vulnerability scan and the image's CVE exceptions (since 2026-12-11: a release that ships a vulnerability under a temporary exception says so, with its date; every image is scanned with both of the gate's scanners, trivy and grype, and the two results are merged the way the gate decides: a finding is fixable if either scanner says a fix exists and has the higher of the two severities, and each finding says which scanner found it; an image only one scanner can read says which, and one no scanner can read is "not assessed"). ⚠️ The both-scanner scan is live from the first generation after its pull request merges. ⚠️ Test history (when each image was last tested and on which platform, every run since): built in T.2 step 6, shown once the first runs after its merge are recorded. **Daily tests** (`daily.html`, story N.2): the newest daily re-test and a 30-day grid of every image by day and platform, with the failing stage; the same run posts one message to Slack. ⚠️ Not live until its pull request merges; no Slack message sent yet.

**Tested:** every image has a functional test of what it does, run before it is published, or a dated waiver (ADR-010). On 2026-12-05: 35 of 37 have one; `netbird-signal` and `netbird-relay` are waived until 2026-12-29. "Passes checks" below means: starts, runs under restricted pod security, does the jobs its test names, and has no fixable critical or high vulnerability by two scanners. It does not mean it ran on OpenShift.

Images:

| Image | Upstream | Builds and passes checks | Staging (GHCR) | Red Hat (certified) |
|---|---|---|---|---|
| `openbao` | openbao/openbao (server and command line, with its web UI built from source) | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/openbao`, public by declaration; nothing published yet | No component yet |
| `openbao-plugin-kms-aws` | openbao/openbao-plugins, `kms/aws` (MPL-2.0): OpenBao 2.7's AWS KMS seal plugin, for an init container to copy into OpenBao's plugin directory (SA-9920). From `-2` its copy overwrites (`cp -f`), so a restarted init container no longer fails on the read-only copy it left (SA-10000) | Yes | `ghcr.io/stakater/ubi/openbao-plugin-kms-aws`, public by declaration; `kms-aws-v0.1.1-1` published 2026-12-05 | No component yet |
| `valkey` | valkey-io/valkey 9.2.2 (BSD-3-Clause): Red Hat's Valkey (`hi/valkey`, the base, ADR-004 rev 4) with valkey-json 1.1.0 and valkey-search 1.3.0 built from source and loaded by default; tagged by the server's version (story L.2a). Replaces the retired `valkey-json` and `valkey-search` module images | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/valkey`, public by declaration (owner, 2026-12-09); nothing published yet | No component yet |
| `netbird-signal` | netbirdio/netbird, signal server (AGPL-3.0) | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/netbird-signal`, public by declaration; nothing published yet | No component yet |
| `netbird-relay` | netbirdio/netbird, relay server (AGPL-3.0) | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/netbird-relay`, public by declaration; nothing published yet | No component yet |
| `netbird-management` | netbirdio/netbird, management server (AGPL-3.0; built with cgo) | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/netbird-management`, public by declaration; nothing published yet | No component yet |
| `netbird-dashboard` | netbirdio/dashboard, the web UI (AGPL-3.0; JavaScript only, built with npm, served by Red Hat's `ubi9/nginx-126`; story J.1). Without the prebuilt IronRDP bundle, so no RDP in the browser | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/netbird-dashboard`, public by declaration (owner, 2026-12-05); nothing published yet | No component yet |
| `netbird` | netbirdio/netbird, the client (BSD-3-Clause; nothing from the AGPL-3.0 server directories is compiled in). Upstream's rootless settings: userspace networking, so a pod needs no TUN device and no privileges (SA-10330) | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/netbird`, private (ADR-002 rev 23); nothing published yet | No component yet |
| `netbird-crossplane-provider` | netbirdio/netbird-crossplane-provider v0.4.5 (Apache-2.0; links only the BSD-3-Clause `shared/` packages of netbirdio/netbird), a Crossplane provider for NetBird (**Crossplane package**, `kind: xpkg`; SCO deploys it, SA-10331). Tested against our own `netbird-management` in the test namespace: an NbGroup and an NbSetupKey in it are created in NetBird and deleted with their resources, and (control) an NbGroup under a ProviderConfig with a wrong token is never Ready and makes no group | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/netbird-crossplane-provider`, private; nothing published yet | No component yet |
| `provider-kubernetes` | crossplane-contrib/provider-kubernetes, a **Crossplane package** (`kind: xpkg`) | Yes, on its pull request (2026-11-29): installed by Crossplane 2.5.0, both scanners clean, preflight dry run passed | `ghcr.io/stakater/ubi/provider-kubernetes`, public by declaration; nothing published yet | No component yet. ⚠️ Not known whether Red Hat accepts a Crossplane package as an operand |
| `function-auto-ready` | crossplane-contrib/function-auto-ready, a Crossplane function (**Crossplane package**, `kind: xpkg`) | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/function-auto-ready`, public by declaration; nothing published yet | No component yet |
| `function-environment-configs` | crossplane-contrib/function-environment-configs, a Crossplane function (**Crossplane package**, `kind: xpkg`) | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/function-environment-configs`, public by declaration; nothing published yet | No component yet |
| `provider-keycloak` | crossplane-contrib/provider-keycloak, a Crossplane provider (**Crossplane package**, `kind: xpkg`) | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/provider-keycloak`, public by declaration; nothing published yet | No component yet |
| `provider-helm` | crossplane-contrib/provider-helm, a Crossplane provider (**Crossplane package**, `kind: xpkg`) | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/provider-helm`, public by declaration; nothing published yet | No component yet |
| `provider-vault` | upbound/provider-vault, a Crossplane provider for Vault and OpenBao (**Crossplane package**, `kind: xpkg`) | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/provider-vault`, public by declaration; nothing published yet | No component yet |
| `provider-http` | crossplane-contrib/provider-http v1.0.16 (Apache-2.0), a Crossplane provider for HTTP APIs (**Crossplane package**, `kind: xpkg`; SCO deploys it, SA-10349). Tested against an HTTP server in the test namespace: a Request creates, reads back and deletes an item, a DisposableRequest is sent once, and (control) one to a host that does not exist is an error, never Ready | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/provider-http`, private; nothing published yet | No component yet |
| `provider-family-aws` | crossplane-contrib/provider-upjet-aws v2.10.0 (Apache-2.0, MPL-2.0 Terraform libraries compiled in): the family provider of Crossplane's AWS provider family (**Crossplane package**, `kind: xpkg`), built from `cmd/provider/config` with the 5 CRDs of `aws.upbound.io` and `aws.m.upbound.io`; every other member depends on it. The ticket's name for it is provider-aws-config. Tested with kubectl only: each kind of ProviderConfig gets its finalizer, usages are counted, an orphaned usage is acted on (Crossplane's RBAC refuses the provider the delete, and it says so), and a ProviderConfig in use is held until its user is gone (SA-10341) | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/provider-family-aws`, private (default); nothing published yet | No component yet |
| `vector` | vectordotdev/vector (Rust, MPL-2.0; upstream's x86_64 release features; story L.1) | Yes, on its pull request (#179) with the factory's patched Hermeto (ADR-003 decision 12); upgrade test from v0.63.0-1 in #256. Passed the daily re-test on kind and on the shared OpenShift cluster on 2026-12-05; ⚠️ the re-test on kind failed on 2026-12-06 (#266) | `ghcr.io/stakater/ubi/vector`, public by declaration; `v0.63.0-1` published 2026-12-05 | No component yet |
| `function-kcl` | crossplane-contrib/function-kcl **and** kcl-lang/kcl: the function (Go) and its KCL engine (Rust), both built here (**Crossplane package**, `kind: xpkg`; story K.1) | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/function-kcl`, public by declaration; nothing published yet | No component yet |
| `function-go-templating` | crossplane-contrib/function-go-templating, a Crossplane function (**Crossplane package**, `kind: xpkg`) | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/function-go-templating`, public by declaration; nothing published yet | No component yet |
| `function-patch-and-transform` | crossplane-contrib/function-patch-and-transform, a Crossplane function (**Crossplane package**, `kind: xpkg`) | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/function-patch-and-transform`, public by declaration; nothing published yet | No component yet |
| `function-extra-resources` | crossplane-contrib/function-extra-resources, a Crossplane function (**Crossplane package**, `kind: xpkg`). Tested next to our own `function-kcl` | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/function-extra-resources`, public by declaration; nothing published yet | No component yet |
| `seaweedfs` | seaweedfs/seaweedfs (`weed`, one Go binary): an S3-compatible object store. Tested making buckets, putting, reading back and listing objects, and Object Lock (COMPLIANCE retention and legal hold refuse a delete) | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/seaweedfs`, private; nothing published yet | No component yet |
| `mimir` | grafana/mimir 3.2.7 (AGPL-3.0, signed off by the owner): one binary, tested as a single process (`-target=all`) with filesystem storage. Admitted to the catalogue with no product deploying it, by the owner's decision (ADR-002 revision 22, SA-10467). Tested writing samples with OTLP and with Prometheus remote write from our Prometheus, querying them back with PromQL (values, a sum, a count, label values), and what it stored after a restart and after being killed | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/mimir`, private; nothing published yet | No component yet |
| `loki` | grafana/loki 3.7.11 (AGPL-3.0, signed off by the owner): one binary, tested as a single process (`-target=all`) with filesystem storage. Built although Red Hat ships `hi/loki`, and admitted to the catalogue with no product deploying it, both by the owner's decision (ADR-002 revision 22, SA-10464). Tested pushing log lines and querying them back by label, a line filter, a count, label values, and what it stored after a restart and after being killed | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/loki`, private; nothing published yet | No component yet |
| `tempo` | grafana/tempo 3.1.2 (AGPL-3.0, signed off by the owner): one binary, tested as a single process (`-target=all`) with local storage. Built although Red Hat ships `hi/tempo`, and admitted to the catalogue with no product deploying it, both by the owner's decision (ADR-002 revision 22, SA-10465). Tested sending spans over OTLP/HTTP and Zipkin, reading the traces back by ID, finding them with TraceQL, and what it stored after a restart and after being killed | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/tempo`, private; nothing published yet | No component yet |
| `argocd` | argoproj/argo-cd: every Argo CD component in one image, the web UI built from source, git and ssh from UBI's packages (`rpms.lock.yaml`, the first image to use story U.1), Helm, Kustomize, Git LFS and tini built from pinned sources; SCO's back-office deployer (story B). Tested syncing Applications (plain, Kustomize, Helm, ApplicationSet) from a git server in the namespace, a change in git applied, and its cache in our Valkey, never Redis | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/argocd`, public by declaration (owner, 2026-12-13); nothing published yet | No component yet |
| `postgresql-16`, `postgresql-17`, `postgresql-18` | postgres/postgres 16.16, 17.12 and 18.7 (PostgreSQL License): CloudNativePG's operand, with contrib, pgvector 1.0.0 and pgaudit, in `/usr/pgsql-<major>` with `pg_config` so CloudNativePG can upgrade to a later major in place; Bison and Flex from their signed release tarballs, built and not shipped (ADR-003 decision 16; story D.2). Proven with our CloudNativePG by `stacks/cnpg-factory-postgres` | ⚠️ Not yet seen: first build is the pull request that adds them | `ghcr.io/stakater/ubi/postgresql-16`, `-17` and `-18`, public by declaration (owner, 2026-12-15); nothing published yet | No component yet |
| `redis-8-12` | redis/redis 8.12.2 (C; Redis 8 offers RSALv2, SSPLv1 or AGPLv3, and we take AGPL-3.0, signed off by the owner; story Q.2): the server only, built from source on UBI with TLS, replication compression and the vector sets 8.12 builds in; without the four modules upstream's image adds (RediSearch, RedisJSON, RedisTimeSeries, RedisBloom). Admitted to the catalogue with no product deploying it, by the owner's decision (ADR-002 revision 22, SA-10461). Tested storing and reading values with a password, refusing a missing and a wrong one, what it stored after a restart and after being killed (append-only file), a replica following it, and vector similarity search | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/redis-8-12`, private; nothing published yet | No component yet |
| `pgbouncer` | pgbouncer/pgbouncer 1.26.2 (ISC): the connection pooler CloudNativePG runs for a Pooler, with TLS, and c-ares linked in (Jira SA-10382; ADR-012 rule 19) | Yes | `ghcr.io/stakater/ubi/pgbouncer`, public (owner, 2026-12-16); `1.26.2-1` published 2026-12-16 | No component yet |
| `pushgateway` | prometheus/pushgateway | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/pushgateway`, public by declaration; nothing published yet | No component yet |
| `memcached` | memcached/memcached 1.6.47 (C, BSD-3-Clause): the server, built from source on UBI with extstore, SASL and TLS, libevent from UBI's packages (`rpms.lock.yaml`); without the proxy upstream's image enables, which needs Lua from a second repository (SA-10716). Built although Red Hat ships `hi/memcached` (1.6.41), and admitted to the catalogue with no product deploying it, by the owner's decisions (ADR-002 revision 22, SA-10469). Tested from a client pod over the text protocol: set and get with flags and several keys, incr and decr, delete, a key that expires, its version and the memory limit it is given, and extstore on a volume; (controls) a key never set misses, add and replace refuse, and without ext_path it has no external storage. TLS and SASL are not tested yet (SA-10718) | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/memcached`, private; nothing published yet | No component yet |
| `memcached-exporter` | prometheus/memcached_exporter v0.18.0 (Apache-2.0): Prometheus metrics from a memcached server's statistics. Tested against Red Hat's hardened memcached (`hi/memcached`, a test fixture): up, its version, counters that move when a key is stored and read, and `/scrape` of a given address; (control) an address with no memcached is reported down. Admitted to the catalogue by the owner's decision, no product deploys it yet (ADR-002 rev 22, SA-10466) | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/memcached-exporter`, private; nothing published yet | No component yet |
| `blackbox-exporter` | prometheus/blackbox_exporter v0.30.0 (Apache-2.0): probes endpoints and reports the results as Prometheus metrics; SCO deploys it. Built although Red Hat ships `hi/prometheus-blackbox-exporter`, by the owner's decision (ADR-002 revision 22, SA-10338). Tested probing targets in its namespace only: an HTTP probe of a page that answers 200 and a TCP probe of a listening port succeed; (control) an HTTP probe of a page that answers 400 and a TCP probe of a closed port report `probe_success 0`, and an unknown module is refused | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/blackbox-exporter`, private; nothing published yet | No component yet |
| `rclone` | rclone/rclone v1.76.1 (MIT): copies, syncs and checks files between local disk and cloud storage. Its web GUI (`rclone gui`, rclone/rclone-web 1.2.3) is built here from source, not taken from the prebuilt `dist.zip` upstream commits. Tested against our own SeaweedFS over S3 (a test fixture), in its namespace only, with the remote configured from the environment: `copy` of a directory, `ls`, `check`, a copy back with the same content, and `sync` of a change, an addition and a deletion (the deleted file is removed from S3); (control) the wrong secret is refused, and `check` reports a difference when one exists. `rclone mount` is not tested (FUSE). Admitted to the catalogue by the owner's decision, no product deploys it yet (ADR-002 rev 22, SA-10614) | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/rclone`, private; nothing published yet | No component yet |
| `kopia` | kopia/kopia v0.23.1 (Apache-2.0): the backup program, and its repository server with the web UI (kopia/htmlui e9f6ace7), built here from source, not taken from the prebuilt `htmluibuild` Go module upstream compiles in. Dependency bumps for fixable vulnerabilities, recorded as a deviation. Tested against our own SeaweedFS over S3 (a test fixture), in its namespace only: `repository create`, a snapshot restored with the same content, `snapshot verify`, a second snapshot and `diff`, a client's snapshot through the repository server over TLS as a repository user, and the web UI; (controls) the wrong repository password, no login or a wrong one, and a repository user's wrong password are refused, and a snapshot that does not exist restores nothing. `kopia mount` is not tested (FUSE), and there is no `rclone` in the image. Upstream has not released since 2026-06-16: admitted by the owner's exception (review 2027-03-31), and to the catalogue by the owner's decision, no product deploys it yet (ADR-002 revs 16 and 22, SA-10613) | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/kopia`, private; nothing published yet | No component yet |
| `nats` | nats-io/nats-server v2.15.4 (Apache-2.0): the NATS messaging server, with JetStream. Its default configuration is upstream's without the cluster block and its fixed route password. Tested through the running server and in upstream's chart (nats-io/k8s 2.15.4, without its reloader and nats-box): a message published on a subject reaches its subscriber; JetStream keeps a message in a file stream across a pod restart on its volume; (controls) a subscriber on another subject receives nothing, and a wrong password is refused. Built although Red Hat ships `hi/nats`, and admitted to the catalogue with no product deploying it, both by the owner's decision (ADR-002 revision 22, SA-10603) | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/nats`, private; nothing published yet | No component yet |
| `prometheus-config-reloader` | prometheus-operator/prometheus-operator (`cmd/prometheus-config-reloader`, the reload sidecar of MTO's Prometheus). Tested next to our own `prometheus` | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/prometheus-config-reloader`, public by declaration; nothing published yet | No component yet |
| `opencost` | opencost/opencost | Yes | `ghcr.io/stakater/ubi/opencost`, public by declaration | Submitted 2026-11-27: `v1.121.5-6` is on Red Hat's registry, signed, certification in progress. Not published until export approval; then `registry.connect.redhat.com/stakater/opencost` |
| `dex` | dexidp/dex | Yes | `ghcr.io/stakater/ubi/dex`, public by declaration | No component yet |
| `keycloak` | keycloak/keycloak 26.6.9-redhat2 (Apache-2.0): the source of Red Hat's 26.6 stream, with dependencies aligned to Red Hat's builds (story L.3, SA-10081). Tested against PostgreSQL: realm, client and user, tokens, refused passwords, a restart, the admin console | Yes | `ghcr.io/stakater/ubi/keycloak`, public (owner, 2026-12-13); `26.6.9-redhat2-1` published 2026-12-17, passed on OpenShift 4.21.32 that day | Component set 2026-12-17; not submitted yet |
| `operaton` | operaton/operaton v2.2.3 (Apache-2.0): Operaton Run, the Spring Boot distribution of the Apache-2.0 continuation of Camunda 7 CE, with its two web UIs built from source and tini built from a pinned source; admitted to the catalogue by the owner's decision, no product deploys it yet (SA-10470). Maven, not aligned to Red Hat's builds (Red Hat builds no Operaton). Tested through its REST API: a BPMN process with a user task and a gateway, a DMN decision | ⚠️ Not yet: Maven lockfile recorded (run 50658477195, 2026-12-20); the PR's offline build is the evidence still pending | `ghcr.io/stakater/ubi/operaton`, private (default); nothing published yet | No component yet |
| `mariadb-operator` | mariadb-operator/mariadb-operator 26.10.2 (MIT): the operator, one Go binary (`cmd/controller`, also the agent, init and backup commands it runs in the pods it makes); admitted to the catalogue by the owner's decision, no product deploys it yet (SA-10533). Tested with upstream's chart in its namespaced mode, running Docker's official MariaDB 12.3.3 pinned by digest (the factory's own MariaDB is SA-10534): a MariaDB becomes Ready, a Database, User and Grant appear in the server, the user signs in over the Service, and a User for a missing MariaDB is never Ready | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/mariadb-operator`, private (default); nothing published yet | No component yet |
| `rabbitmq-cluster-operator` | rabbitmq/cluster-operator v2.23.3 (MPL-2.0, signed off by the owner 2026-12-21): the RabbitMQ Cluster Operator, one Go binary (`cmd`, at upstream's path `/manager`), with two Go modules bumped for vulnerabilities; admitted to the catalogue by the owner's decision, no product deploys it yet (SA-10601). Tested from upstream's own manifests, watching only its namespace with a Role and no webhook, running Red Hat's hi/rabbitmq 4.4.2 pinned by digest (the factory's own RabbitMQ is story L.4, SA-10501): a RabbitmqCluster becomes Ready, a message published to a queue is consumed as the default user the operator made, a wrong password is refused, and a cluster with a broken spec is reported and never Ready | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/rabbitmq-cluster-operator`, private (default); nothing published yet | No component yet |
| `kube-state-metrics` | kubernetes/kube-state-metrics | Yes | `ghcr.io/stakater/ubi/kube-state-metrics`, public by declaration | No component yet |
| `prometheus` | prometheus/prometheus (server with its web UI built from source, and promtool) | Yes, on its pull request (2026-11-28); not merged | `ghcr.io/stakater/ubi/prometheus`, public by declaration; nothing published yet | No component yet |
| `crossplane` | crossplane/crossplane (the core and its RBAC manager, not a provider) | Yes | `ghcr.io/stakater/ubi/crossplane`, public by declaration | No component yet |
| `etcd-druid` | gardener/etcd-druid (the operator only; the etcd pods it creates use three other images, not built here) | Yes | `ghcr.io/stakater/ubi/etcd-druid`, public by declaration | No component yet |
| `etcd-wrapper` | gardener/etcd-wrapper (the etcd container of etcd-druid's pods) | Yes | `ghcr.io/stakater/ubi/etcd-wrapper`, public by declaration | No component yet |
| `etcd-backup-restore` | gardener/etcd-backup-restore (`etcdbrctl`, the sidecar of etcd-druid's pods) | Yes | `ghcr.io/stakater/ubi/etcd-backup-restore`, public by declaration | No component yet |
| `kcp` | kcp-dev/kcp (server, front proxy, virtual workspaces, cache server; no kubectl) | Yes | `ghcr.io/stakater/ubi/kcp`, public by declaration | No component yet |
| `kcp-operator` | kcp-dev/kcp-operator: deploys kcp (our `kcp` image) from RootShard resources. ⚠️ The kcp pods it makes do not meet restricted pod security (see its `image.yaml`) | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/kcp-operator`, public by declaration | No component yet |
| `api-syncagent` | kcp-dev/api-syncagent: the kcp API sync agent, which publishes a cluster's CRDs as APIs in a kcp workspace and syncs their objects both ways. Tested publishing a CRD into our own `kcp` and syncing an object down and its status up | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/api-syncagent`, private; nothing published yet | No component yet |
| `cloudnative-pg` | cloudnative-pg/cloudnative-pg: the PostgreSQL operator. Tested running Red Hat's hardened PostgreSQL 18.7 | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/cloudnative-pg`, public by declaration; nothing published yet | No component yet |
| `plugin-barman-cloud` | cloudnative-pg/plugin-barman-cloud: the plugin's operator-side image (Go). Tested backing up and restoring a database on our CloudNativePG. **Not built: its sidecar image** (Python), which comes from upstream until story Y.1 | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/plugin-barman-cloud`, public by declaration; nothing published yet | No component yet |
| `kubectl` | kubernetes/kubernetes: kubectl with bash and the usual text tools, for SCO's jobs (in place of `oc`, which needs a Red Hat login) | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/kubectl`, public by declaration; nothing published yet | No component yet |
| `kube-rbac-proxy` | kube-rbac-proxy/kube-rbac-proxy: the RBAC-checking HTTPS proxy SCO runs as the metrics sidecar of group-sync-operator (in place of Red Hat's, which needs a login) | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/kube-rbac-proxy`, public by declaration; nothing published yet | No component yet |
| `cert-manager-controller` | cert-manager/cert-manager, the controller. For SCO on vanilla Kubernetes; on OpenShift SCO uses Red Hat's cert-manager Operator | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/cert-manager-controller`, public by declaration; nothing published yet | No component yet |
| `cert-manager-cainjector` | cert-manager/cert-manager, the CA injector (same commit as the controller) | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/cert-manager-cainjector`, public by declaration; nothing published yet | No component yet |
| `cert-manager-webhook` | cert-manager/cert-manager, the admission webhook (same commit as the controller) | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/cert-manager-webhook`, public by declaration; nothing published yet | No component yet |
| `cert-manager-acmesolver` | cert-manager/cert-manager, the ACME HTTP-01 solver (same commit as the controller). The chart hands its reference to the controller, which starts it as a pod for each HTTP-01 challenge | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/cert-manager-acmesolver`, public by declaration; nothing published yet | No component yet |
| `external-secrets` | external-secrets/external-secrets: External Secrets Operator (controller, webhook and cert-controller in one image). For SCO on vanilla Kubernetes; on OpenShift SCO is proposed to use Red Hat's operator (⚠️ owner to confirm) | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/external-secrets`, private; nothing published yet | No component yet |
| `external-dns` | kubernetes-sigs/external-dns: keeps DNS records for the hostnames of Services and Ingresses. Tested with the CoreDNS provider against an etcd in the test namespace: records created, updated and deleted, owned through TXT records. Consumer: SCO (owner, 2026-12-12) | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/external-dns`, public by declaration; nothing published yet | No component yet |
| `amazon-eks-pod-identity-webhook` | aws/amazon-eks-pod-identity-webhook: the mutating admission webhook that gives pods AWS IAM roles (IRSA). Tested registering it for the test's own pods: a pod whose service account names a role gets `AWS_ROLE_ARN`, `AWS_WEB_IDENTITY_TOKEN_FILE` and a projected token for `sts.amazonaws.com`; (control) a pod whose service account names none is not changed. Consumer: ⚠️ SCO assumed, owner to confirm | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/amazon-eks-pod-identity-webhook`, public by declaration; nothing published yet | No component yet |
| `stunner-gateway-operator` | l7mp/stunner-gateway-operator 2.x: configures STUNner (a TURN media gateway) from Gateway API resources and runs `stunnerd` for each Gateway. Tested relaying UDP through a Gateway once a UDPRoute allows it; with our `stunnerd` in the `stunner` stack. SCO runs 1.2.1 | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/stunner-gateway-operator`, public by declaration; nothing published yet | No component yet |
| `stunnerd` | l7mp/stunner (`cmd/stunnerd`) 2.x: STUNner's TURN dataplane. Tested relaying UDP only to the backend its configuration allows. SCO runs 1.2.1 | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/stunnerd`, public by declaration; nothing published yet | No component yet |
| `traefik` | traefik/traefik: the Gateway API controller and proxy for SCO, with its web dashboard built from source (Yarn 4, from a lockfile of our own checked against upstream's checksum: ADR-003 decision 11). Needs the Gateway API v1.7.0 CRDs: OpenShift 4.21 serves v1.2.1 (⚠️ from release notes, not yet read from the cluster) and its Ingress Operator refuses changes, so its OpenShift run stops at deploy, naming what is missing (run 47387933236, issue #235) | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/traefik`, public by declaration; nothing published yet | Not for Red Hat: vanilla Kubernetes only (`redhat.none`, owner 2026-12-12, SA-10274) |
| `flux-source-controller` | fluxcd/source-controller, the source controller: fetches Git repositories (with go-git; the image has no git binary), Helm charts and OCI artifacts and serves them as artifacts. For SCO's headless GitOps; the four run together in the `flux` stack, at the versions Flux v2.10.2 runs | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/flux-source-controller`, public by declaration (owner, 2026-12-13); nothing published yet | No component yet |
| `flux-kustomize-controller` | fluxcd/kustomize-controller, the kustomize controller: applies Kustomize overlays from a source and prunes what was removed. Kustomize remote bases do not work (no git binary in the image); SOPS with PGP runs UBI's gpg. For SCO's headless GitOps; the four run together in the `flux` stack, at the versions Flux v2.10.2 runs | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/flux-kustomize-controller`, public by declaration (owner, 2026-12-13); nothing published yet | No component yet |
| `flux-helm-controller` | fluxcd/helm-controller, the helm controller: installs and upgrades the Helm releases declared as HelmRelease objects. For SCO's headless GitOps; the four run together in the `flux` stack, at the versions Flux v2.10.2 runs | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/flux-helm-controller`, public by declaration (owner, 2026-12-13); nothing published yet | No component yet |
| `flux-notification-controller` | fluxcd/notification-controller, the notification controller: forwards Flux's events to webhook and chat providers, and receives webhooks. For SCO's headless GitOps; the four run together in the `flux` stack, at the versions Flux v2.10.2 runs | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/flux-notification-controller`, public by declaration (owner, 2026-12-13); nothing published yet | No component yet |
| `patch-operator` | redhat-cop/patch-operator v0.1.11 (Apache-2.0): applies declared patches to Kubernetes objects and keeps them applied. Admitted by an exception to ADR-002 rule 1(c), last release 2024-05-10 (owner, 2026-12-13); its old Go modules bumped by a dependency patch. Consumer ⚠️ assumed SCO, owner to confirm | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/patch-operator`, public by declaration (owner, 2026-12-13); nothing published yet | No component yet |
| `nfs-server-provisioner` | kubernetes-sigs/nfs-ganesha-server-and-external-provisioner at a default-branch commit (Apache-2.0): ReadWriteMany volumes over NFS, with NFS-Ganesha 6.5 (LGPL-3.0), rpcbind and rpc.statd (GPL-2.0) built from source (story G.1). Runs as root with eight named capabilities, never restricted (ADR-010 decision 12) | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/nfs-server-provisioner`, public by declaration (owner, 2026-12-16); nothing published yet | No component ID yet |
| `ratelimit` | envoyproxy/ratelimit (Apache-2.0): Envoy's global rate limit service, its counters in Redis or Valkey, with upstream's configuration checker and gRPC client. No release since 2020: pinned at a default-branch commit, version `v1.4.0_git20261215.1a27121` (snapshot name: the last release v1.4.0, the commit's UTC date and its short hash; ADR-002 rev 25), admitted by an exception to ADR-002 rule 1(c) (owner, 2026-12-19). In the catalogue as a product of its own; no Stakater product deploys it yet (ADR-002 rev 22; Jira SA-10463). Tested counting and refusing requests over HTTP and gRPC, next to our Valkey | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/ratelimit`, private; nothing published yet | No component yet |
| `rbac-permissions-operator` | openshift/rbac-permissions-operator (Apache-2.0): binds a ClusterRole to a subject in the namespaces a SubjectPermission selects. Never released: pinned at a default-branch commit, version `v0.1.679-gcd638fa` (Go pseudo-version), admitted by an exception to ADR-002 rule 1(c) (owner, 2026-12-13). For SCO | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/rbac-permissions-operator`, public by declaration (owner, 2026-12-13); nothing published yet | No component yet |
| `provider-azuread` | crossplane-contrib/provider-upjet-azuread v2.5.0 (Apache-2.0, with HashiCorp's Terraform provider for Azure AD, in Upbound's copy, and HashiCorp's plugin libraries and go-azure-sdk, MPL-2.0, compiled in unchanged), the Crossplane provider for Microsoft Entra ID (Azure AD) (**Crossplane package**, `kind: xpkg`). SCO deploys it (SA-10348). No Terraform program in the image. Tested against a stub of Microsoft's login, metadata and Graph endpoints in the test namespace, never Microsoft: creating a group and deleting it, that a ProviderConfig with a wrong client secret makes nothing, and that the CRDs' conversion webhook turns a Group written at v1beta1 into v1beta2 | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/provider-azuread`, private; nothing published yet | No component yet |
| `provider-grafana` | grafana/crossplane-provider-grafana v2.21.0 (Apache-2.0, with Grafana's Terraform provider and HashiCorp's plugin libraries, MPL-2.0, compiled in unchanged), a Crossplane provider (**Crossplane package**, `kind: xpkg`). SCO deploys it (SA-10336). No Terraform program in the image. Tested creating a folder in a Grafana in the test namespace and deleting it, and that a ProviderConfig with a wrong login makes nothing | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/provider-grafana`, private; nothing published yet | No component yet |
| `provider-upjet-github` | crossplane-contrib/provider-upjet-github v0.24.0 (Apache-2.0, with GitHub's Terraform provider, MIT, and HashiCorp's plugin libraries, MPL-2.0, compiled in unchanged), a Crossplane provider (**Crossplane package**, `kind: xpkg`). SCO deploys it (SA-10351). No Terraform program in the image. Tested against a stand-in for GitHub's REST API in the test namespace (GitHub Enterprise Server mode, nothing reaches GitHub): creating a team and deleting it, and that a ProviderConfig with a wrong token makes nothing | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/provider-upjet-github`, private; nothing published yet | No component yet |
| `csi-provisioner` | kubernetes-csi/external-provisioner v6.4.1 (Apache-2.0): the CSI sidecar that provisions and deletes volumes through a CSI driver for its StorageClass's claims; SCO's SeaweedFS CSI driver runs it, and must pull it without a Red Hat login, which Red Hat's `ose-csi-external-provisioner` needs (SA-10617). `golang.org/x/net` bumped to v0.64.0 (CVE-2026-97044, CVE-2026-97047). Tested as the provisioner sidecar of the CSI hostpath driver, under restricted pod security: a claim of the driver's class is Bound to a volume it made through the driver, and deleting the claim deletes the volume; (control) a claim of a class whose provisioner does not exist stays Pending | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/csi-provisioner`, private; nothing published yet | No component yet |
| `velero` | velero-io/velero v1.19.0 (Apache-2.0; formerly vmware-tanzu/velero): the server, node agent and data-mover helpers in one image, Kopia compiled in, at upstream's paths. SCO backs up with it (SA-10608, SA-10571). Tested in its own namespace with upstream's velero-plugin-for-aws (a fixture until SA-10609) and our SeaweedFS as the S3 store: a backup of a ConfigMap and a Secret completes and is in the bucket, and after both are deleted a restore brings them back with their data; control: a restore from a backup that does not exist fails validation | ⚠️ Not yet seen: first build is the pull request that adds it | `ghcr.io/stakater/ubi/velero`, private; nothing published yet | No component yet |

For how an image reaches a customer through Red Hat, the three ways a component can be set up, and what is proven about each, see [docs/red-hat-distribution.md](docs/red-hat-distribution.md).

### Where images live

| Address | What it is |
|---|---|
| `ghcr.io/stakater/ubi/<name>` | Our registry. Every build that passes the checks, signed, with SBOMs. Private by default; an image may declare itself public (open-source rebuilds only) |
| `registry.connect.redhat.com/stakater/<name>` | Red Hat's address for the certified image. This is what customers and certified operator bundles reference |

For most images Red Hat serves that address **from our GHCR**: we host, Red Hat lists. Being on GHCR does not make an image certified; being submitted and accepted does. A tag that Red Hat lists must never be deleted from GHCR.

How we work: [docs/method.md](docs/method.md).

## How it works

### The pieces

```mermaid
flowchart LR
  subgraph repo["this repository"]
    IMG["images/NAME/<br/>image.yaml, Containerfile,<br/>patches, VEX"]
    SCR["scripts/<br/>one script per step"]
    TOOLS["tools.env<br/>tool images by digest"]
    WF["workflows<br/>verify, images, publish,<br/>build-certify"]
    REN["renovate.json"]
  end
  UP["Upstream project<br/>on GitHub"]
  UBI["Red Hat UBI<br/>base image"]
  GHCR["GHCR staging<br/>ghcr.io/stakater/ubi"]
  RH["Red Hat partner registry<br/>and Partner Connect"]
  SIG["Sigstore<br/>signature log"]
  PROD["Stakater product<br/>MTO, SCO, Reloader"]
  CUST["Customer cluster<br/>often air-gapped"]

  UP -->|pinned commit| WF
  UBI -->|pinned digest| WF
  IMG --> WF
  SCR --> WF
  TOOLS --> SCR
  REN -.->|opens bump PRs| IMG
  REN -.->|opens bump PRs| TOOLS
  WF -->|stage every build| GHCR
  GHCR -->|same digest, when ready| RH
  GHCR -.->|testing only| PROD
  WF -->|sign, attest| SIG
  RH -->|certified image by digest| PROD
  PROD -->|mirrored by digest| CUST
```

Each image is data in `images/NAME/`. The pipeline is the same for every image: workflows call scripts, and scripts run tools from pinned container images.

### Life of an image, end to end

```mermaid
sequenceDiagram
  autonumber
  actor Dev as Contributor
  actor Team as Factory team
  participant GH as GitHub PR
  participant CI as Pipeline
  participant RH as Red Hat registry and Partner Connect
  participant Prod as Stakater product
  participant Cust as Customer cluster

  Dev->>Dev: Check admission, ADR-002 rule 1
  Dev->>GH: PR adding images/NAME (scaffold, fill in TODOs)
  GH->>CI: Build and check, nothing published
  CI-->>GH: Build, image test, CVE gate, preflight dry run
  Team->>RH: Create component, export questionnaire
  Team->>GH: Add secrets, set component ID in image.yaml
  Team->>GH: Review and merge
  GH->>CI: Publish run on main
  CI->>RH: Push, sign, attest, submit
  RH-->>RH: Certify and publish to the catalog
  Prod->>RH: Reference the image by digest in relatedImages
  Cust->>RH: Mirror the digest, install the product
```

### What a pull request runs

Nothing here needs a secret, and nothing leaves the runner except downloads.

```mermaid
sequenceDiagram
  autonumber
  participant WF as build-certify workflow
  participant UP as Upstream repo
  participant HE as Hermeto
  participant BLD as Container build
  participant IMG as Built image
  participant SC as syft and trivy
  participant PF as preflight
  participant LR as Local throwaway registry

  WF->>WF: check-image.sh, the image.yaml and Containerfile rules
  WF->>UP: fetch-source.sh fetches the pinned commit
  UP-->>WF: Source. Fails if the tag points elsewhere
  WF->>WF: Apply patches, dependency files only
  WF->>HE: prefetch.sh, the only networked build step
  HE-->>WF: Dependencies and their SBOM
  WF->>BLD: build-image.sh with the network off
  BLD-->>IMG: linux/amd64 image
  WF->>IMG: test-image.sh checks labels, licences, non-root, starts
  WF->>IMG: smoke-kind.sh runs it as a pod under restricted pod security
  WF->>SC: scan-image.sh
  SC-->>WF: Image SBOM. Fails on fixable CRITICAL or HIGH
  WF->>LR: Push a copy for the dry run
  WF->>PF: preflight-dry-run.sh, Red Hat's checks, nothing submitted
  PF-->>WF: Pass or fail per check
  WF->>LR: publish-rehearsal.sh, release 1 then release 2
```

### What a merge to main runs

The same job as above, then two stages. Staging needs no secrets. The Red Hat stage runs only when the image has a component ID and its secrets exist, and it is a separate job: between the two, an `openshift` job runs the staged digest on a real OpenShift cluster, and Red Hat is not reached unless that passes (story P.2b level 2; written, not yet run).

```mermaid
sequenceDiagram
  autonumber
  participant PUB as publish workflow
  participant WF as build-certify workflow
  participant GH as GHCR staging registry
  participant SIG as Sigstore
  participant Q as Red Hat partner registry
  participant PC as Partner Connect
  participant CAT as Red Hat catalog

  PUB->>PUB: changed-images.sh, which images did the merge touch
  PUB->>WF: Call with publish true, for each image
  WF->>WF: publish-plan.sh, staging path and Red Hat readiness
  WF->>GH: Log in with the workflow token
  WF->>GH: list-tags.sh
  GH-->>WF: Existing tags
  WF->>WF: next-release.sh gives VERSION-N
  WF->>WF: Build with that release, then every PR check
  Note over WF,SIG: Stage 1, every image. No tag before the signature (ADR-002 rule 3)
  WF->>GH: assert-tag-free.sh, then push-image.sh by digest, no tag
  GH-->>WF: Digest
  Note over WF,SIG: release job. If signing fails, no tag exists; re-run the failed job, same digest
  WF->>SIG: sign-image.sh, cosign sign the digest, keyless
  WF->>GH: Attest both SBOMs, the test result and the build provenance
  WF->>GH: promote-image.sh tags VERSION-N, or resumes if it already holds the digest
  alt no component ID, or Red Hat secrets missing
    WF-->>PUB: Staged only, report what is missing
  else ready for Red Hat
    Note over WF,CAT: Stage 2, the same digest, after the OpenShift run
    WF->>Q: Log in with the image's registry secrets
    WF->>Q: copy-image.sh copies the staged digest, by digest, no tag
    Q-->>WF: Same digest, or the step fails
    WF->>SIG: sign-image.sh on that reference
    WF->>Q: Attest both SBOMs, both test results and the build provenance
    WF->>Q: promote-image.sh tags VERSION-N there
    WF->>PC: preflight-submit.sh with the shared API key
    PC-->>CAT: Certified image published
  end
```

### One job at a time on the OpenShift test cluster

Every job that tests on the OpenShift test cluster (the `openshift` jobs of `build-certify.yaml` and `retest.yaml`, and the nightly janitor) must run alone: each run lists the cluster before and after itself and fails if something it did not make changed. Within this repository the concurrency group `openshift-smoke` (with `queue: max`) keeps them in line. Other repositories test on the same cluster, and a concurrency group does not reach across repositories, so each job also runs its cluster step through `scripts/cluster-lock.sh`: a Kubernetes Lease on the cluster itself, by one contract every repository follows (story P.2h, `docs/testing.md`).

```mermaid
sequenceDiagram
  autonumber
  participant A as job A (any repository)
  participant L as Lease openshift-test-cluster<br/>in openshift-test-lock
  participant B as job B (any repository)

  A->>L: create (or replace an expired one, with its resourceVersion)
  L-->>A: taken, holder A
  B->>L: read
  L-->>B: held by A since T
  loop every 10 s, doubling to 60 s, at most 120 min
    B->>L: read
  end
  loop every 200 s while A's test runs
    A->>L: renew (renewTime, with its resourceVersion)
  end
  A->>L: release: delete, only if still A, with its resourceVersion
  B->>L: create
  L-->>B: taken, holder B
  Note over A,B: Two takers at once: one gets AlreadyExists or Conflict and reads again
```

### Staying on top of vulnerabilities

Every day `rescan.yaml` looks at what is actually published, not at what was true when it was built:

```mermaid
sequenceDiagram
  autonumber
  participant RS as rescan workflow (daily)
  participant GH as GHCR
  participant DB as Vulnerability database
  participant IS as GitHub issue
  participant PR as Fix pull request
  participant CI as Pipeline
  actor Team as Factory team

  RS->>GH: Newest published release of each image
  RS->>DB: Scan it, fixable CRITICAL and HIGH, VEX applied
  alt nothing found
    RS->>IS: Close the image's issue if one is open
  else something found
    RS->>IS: Open or update one issue for the image. Its date starts the SLA clock
    RS->>RS: auto-fix.sh. UBI package: bump the base digest. Go module: regenerate the dependency patch
    RS->>PR: Push branch auto/fix-NAME, open the pull request
    RS->>CI: Start verify and images on that branch
    CI-->>PR: Patched image builds, smoke and functional tests
    Team->>PR: Review and merge
    PR->>CI: Merge publishes the fixed release
  end
```

Nobody learns of a vulnerability before it is disclosed. What this buys is the time from disclosure to a tested fix waiting for review: hours, not whenever someone next rebuilds. It does not merge. Go standard-library findings are reported but not fixed automatically yet.

### How an image stays current

```mermaid
sequenceDiagram
  autonumber
  participant REN as Renovate
  participant GH as GitHub PR
  participant CI as Pipeline
  actor Team as Factory team
  participant RH as Red Hat registry

  Note over REN,RH: New UBI base digest, usually an OS security fix
  REN->>GH: PR bumping BASE_TAG
  GH->>CI: Full PR checks
  CI-->>GH: Green
  GH->>GH: Automerge, the one exception to review
  GH->>CI: Publish run
  CI->>RH: Same version, next release number

  Note over REN,RH: New upstream release
  REN->>GH: PR bumping version and commit
  GH->>CI: Full PR checks
  Team->>GH: Review, re-check admission, drop obsolete patches
  Team->>GH: Merge
  GH->>CI: Publish run
  CI->>RH: New version, release 1

  Note over REN,RH: Vulnerability upstream has not fixed
  CI-->>GH: CVE gate fails
  Team->>GH: Dependency-only patch recorded as a deviation, or a VEX exception
  Team->>GH: Review and merge
  GH->>CI: Publish run
  CI->>RH: Same version, next release number
```

⚠️ The hosted Renovate app and the automerge have not run on this repository yet; the last diagram shows the design. The config itself was run locally in report-only mode on 2026-11-28 and detects every pin (docs/setup.md, step 2).

## Layout
```
images/<name>/image.yaml        # kind, upstream repo+tag+commit, prefetch input, deviations, test command, Partner Connect ID
images/<name>/Containerfile     # hermetic build stage + parameterised, digest-pinned UBI (or hi/<name>, ADR-004 rev 4) runtime stage
images/<name>/patches/*.patch   # optional dependency-only patches, each listed under deviations (ADR-002 rule 2)
images/<name>/vex.openvex.json  # optional CVE exceptions (ADR-008)
images/<name>/rpms.in.yaml      # optional: UBI packages the image installs; rpms.lock.yaml, written by scripts/rpm-lock.sh, pins them (ADR-003 decision 15)
images/<name>/smoke/*.yaml      # optional fixtures the smoke test deploys first
images/<name>/smoke/deploy.sh   # optional: the image deploys itself for the smoke test, when one bare pod is not enough
images/<name>/functional/test.sh # optional test of what the image does, run after the smoke test
stacks/<name>/                  # images that only work together: the list, and a test that runs them with each other
site/                           # the public catalogue site's pages; scripts/site-data.sh generates its data
approved/images.yaml            # the approved list: which image digests Stakater products may use (ADR-011)
approved/in-use/<product>.yaml  # what a product runs today, and the approved entry each image moves to
scripts/approved-add.sh         # adds a published factory digest to the list; publish.yaml's approve job opens the PR (story A.2)
scripts/                        # one script per pipeline step; the same scripts run locally and in CI
scripts/templates/              # what new-image.sh scaffolds from
.claude/skills/                 # add-image and fix-cve procedures for Claude Code
Makefile                        # make verify (checks on the repo), make image (build + check one image)
tools.env                       # every tool image, pinned by digest; the only place a tool is pinned
tools/hermeto/                  # a patched Hermeto, while its fix waits upstream (ADR-003 decision 12, issue #221): Containerfile, patches, self-test
tests/                          # tests for the scripts and the checks
.github/workflows/build-certify.yaml  # the pipeline, as a reusable workflow (ADR-006)
.github/workflows/images.yaml         # calls it on pull requests for the images the change can affect (pr-images.sh; read-only)
.github/workflows/publish.yaml        # calls it with publish=true on merges to main: stage to GHCR, then Red Hat when ready
.github/workflows/verify.yaml         # make verify on pull requests
.github/workflows/rescan.yaml         # daily: scan published images, keep an issue per image, open a fix pull request
.github/workflows/retest.yaml         # daily: test the newest published release of every image again, one job per image on kind and on OpenShift; an issue per image that fails
.github/workflows/pyxis-probe.yaml    # manual: what Red Hat's API returns for a component, names only
.github/workflows/rh-submit.yaml      # manual, OUTWARD-FACING: submit a tag already on GHCR to Red Hat (setup B)
.github/workflows/rh-login-check.yaml # manual: log in to Red Hat's registry with one image's key, push nothing
.github/workflows/tools.yaml          # builds tools/hermeto on pull requests; on merge, OUTWARD-FACING: pushes and signs ghcr.io/stakater/tools/hermeto
renovate.json                   # upstream tag+commit, UBI digest, toolchain digest, tool images
docs/                           # vision, method, roadmap, planning docs, ADRs, references
```

## Pipeline
On a pull request, per image:

1. **Fetch** the pinned commit. Fails if the tag points anywhere else.
2. **Patch**: apply `patches/*.patch`. Fails if a patch touches anything but dependency manifests and lockfiles.
3. **Prefetch** dependencies with Hermeto. This is the only step that uses the network.
4. **Build** with `--network=none`, for `linux/amd64`.
5. **Test** the image: labels follow the label policy (ADR-009) and match `image.yaml`, `/licenses` is populated, non-root, starts as an arbitrary UID.
6. **Smoke test**: run it as a pod on a throwaway local cluster that enforces restricted pod security, with an arbitrary UID, a read-only root filesystem and no capabilities. It must become Ready, answer on its declared port and path, and not restart. If the image ships a **functional test** (`images/<name>/functional/test.sh`), that runs next, against the running image: it tests what the image does, not just that it starts.
7. **Scan**: syft SBOM of the image, Hermeto SBOM of the inputs, trivy and grype gate on fixable CRITICAL and HIGH. An unexpired temporary exception in the image's VEX file is set aside by the gate itself and named in its log (ADR-008 §6).
8. **Preflight dry run**: Red Hat's certification checks against a throwaway local registry. Nothing is submitted.

Three separate jobs prove the checks can fail: a build step cannot reach the network, and a locked UBI package installs only from its prefetched repository (`make test-hermetic`), the smoke test rejects an image that writes to its root filesystem or never serves (`make test-smoke`), and the CVE gate fails an image whose compiled-in sources list holds a vulnerable zlib (`make test-gate`, ADR-008 rev 4).

On a merge to `main` that touches an image (`publish.yaml`), the same job continues with stage 1. For an image that goes to Red Hat, two more jobs follow: `openshift` runs the staged digest on a real OpenShift cluster under `restricted-v2` (`scripts/smoke-openshift.sh`, on a self-hosted runner inside the cluster), and `redhat` runs stage 2 only if that passed.

**Stage 1, every image: GHCR.** Needs no secrets.

9. **Release number**: the next free `<upstream-version>-<release>` tag in the staging repository. The image is built with that release.
10. **Push** to `ghcr.io/stakater/ubi/<name>`. A tag that already exists is refused.
11. **Sign** the digest with cosign (keyless), and **attest** both SBOMs and the build provenance.

**Stage 2, when the image has a Partner Connect component ID: Red Hat.** The pipeline asks Red Hat how the component is distributed and follows that.

*Red Hat lists it, we host it (setup B, the default):*

12. **Submit** the GHCR image to Red Hat with `preflight --submit`. Red Hat certifies it and lists it under `registry.connect.redhat.com`. Needs only `RH_PYXIS_TOKEN`: no login, no push, no copy.

*Red Hat hosts it (setup A):*

12. **Copy the same digest** to `quay.io/redhat-isv-containers/<componentId>`, using that component's registry key. The copy fails unless the digest arrives unchanged.
13. **Sign and attest** that reference, then **submit**.

If `RH_PYXIS_TOKEN` is missing, or a setup A component has no registry key, the run says what is missing and stops after stage 1.

**Then, the approved list.** The run's `approve` job adds each GHCR digest it published to `approved/images.yaml` with `scripts/approved-add.sh`, through `scripts/approved-pr.sh`: one rolling pull request on `auto/approved`, which later runs add to (each as a comment) until it is merged, never one per run. Each run merges `main` into the branch first, so an image admitted since the branch was cut is there for the list's lint. It starts `verify` on the branch, which reports as the status `verify (dispatched)`. A person reviews and merges it (ADR-011, story A.2, SA-9930).

To republish one image after a pipeline change, run the `publish` workflow by hand with the image name.

### Setup and secrets
Pushing to GHCR needs no secrets. Red Hat needs **one repository secret**. No repository secret is named per image:

| Secret | Needed for | What |
|---|---|---|
| `RH_PYXIS_TOKEN` | Every component | Partner Connect API key. Submits certification results, reads how a component is distributed, and gives the component's registry login |

New components are created Red Hat-hosted, which is the route that has been seen to deliver. The other route, where Red Hat lists an image that stays on GHCR, needs no registry login but is not proven: see [docs/red-hat-distribution.md](docs/red-hat-distribution.md).

**[docs/setup.md](docs/setup.md) is the step-by-step guide**: where each value comes from, where it goes in GitHub, the order to do things in, and what to check after the first publish. In short: add `RH_PYXIS_TOKEN` once; then per image, create the component and merge the PR that sets its ID. Only a Red Hat-hosted component also needs an entry in `RH_REGISTRY_KEYS`. That merge is the publish.

## Run it locally
You need docker or podman, `make`, `git` and `jq`. Every other tool runs from a container image pinned by digest.

```
make verify                  # checks on the repo: lint, image.yaml rules, script tests
make image IMAGE=opencost    # build, test, scan and dry-run certify one image
make test-hermetic           # prove a build step cannot reach the network, and a locked UBI package installs offline
scripts/rpm-lock.sh images/<name>  # write the image's rpms.lock.yaml from rpms.in.yaml (network; ADR-003 decision 15)
scripts/maven-lockfile.sh images/<name> <out>  # record a Maven image's lockfile from one build, one OCI image on GHCR when pushed (network; run by the manual workflow maven-lockfile.yaml, story L.3)
make test-gate               # prove the CVE gate sees compiled-in C/C++ (real scanners)
make smoke IMAGE=opencost    # run a built image as a pod on a local kind cluster (needs kind and kubectl)
make test-smoke              # prove the smoke test rejects broken images
# make smoke also runs the image's functional test, if it has one
make publish-rehearsal IMAGE=opencost   # release numbering + push against a local registry (needs a built image)
```

On an Apple Silicon Mac, `make image` compiles under amd64 emulation and is very slow. CI takes about four minutes.

## Add an image
With Claude Code: `/add-image <name> <owner/repo> <tag>`. By hand, the same steps:

1. **Admission** (ADR-002 rule 1). All four must hold: no Red Hat image we may ship, a permissive licence, a maintained upstream, and a Stakater product that deploys it. The owner may except an upstream that does not release from the third, in its `image.yaml`, until a review date (revision 16).
2. **Scaffold:** `scripts/new-image.sh <name> <owner/repo> <tag>`. It pins the tag's commit and writes `images/<name>/` from a template. Only Go upstreams have a template today.
3. **Fill in every `TODO`** in `image.yaml` and the Containerfile: licence, tags, start-up test command, smoke test (port and health path), Go version, main package path, labels, licence files. If the image needs something to start (API access, a dependency), add test fixtures in `images/<name>/smoke/`. To test what the image does, add `images/<name>/functional/test.sh`.
4. **`make verify`** until it passes. It rejects the scaffold as generated.
5. **Open a PR.** CI builds the image offline, tests it, scans it and runs Red Hat's checks as a dry run. If the CVE gate fails, see `.claude/skills/fix-cve/SKILL.md`.
6. **Human steps for certification:** create the Partner Connect component (Container image, **UBI**, **Red Hat Container Registry**), put its ID in `image.yaml`, submit the export questionnaire, add the repository secrets.
7. **A factory-team member merges.** The merge stages the image to GHCR. If the component ID and secrets are in place it also publishes to Red Hat and submits for certification; steps 6 and 7 can happen in either order.
8. **The consuming product pins the published digest** in its CSV `relatedImages`.

The full procedure, with what each CI failure means, is in `.claude/skills/add-image/SKILL.md`.

## Consuming
- **Is an image approved?** `scripts/approved.sh check <registry/repository:tag@sha256:...>`. `scripts/approved.sh report` shows what SCO runs today against the list (ADR-011).
- **Operators:** CSV `relatedImages` + `RELATED_IMAGE_<NAME>`, by digest. Never upstream tags.
- **Crossplane (SCO):** install `stakater/<provider>` packages by digest. Air-gapped customers add an `ImageConfig` with `rewriteImage.prefix` to their mirror (Crossplane ≥ 1.20). This path is Proposed (ADR-005).

## Verify (customers)
Run from outside CI on 2026-11-28 for the seven images published that week: signatures, SBOM attestations and provenance all verify, and an unsigned release correctly fails. **cosign 3 or newer is needed.** The pipeline signs with cosign 3, and cosign 2 reports "no signatures found" for a correctly signed image. The catalogue site shows these commands filled in for each image.

```
REF=<registry>/<repository>@sha256:<digest>   # staging: ghcr.io/stakater/ubi/<name>@sha256:...  (log in first if the image's staging is private)
# The repository was called certified-images until 2026-12-01; releases signed
# before then carry that name, so both are accepted.
ID='^https://github.com/stakater/(hardened|certified)-images/\.github/workflows/build-certify\.yaml@refs/heads/main$'
ISSUER=https://token.actions.githubusercontent.com

cosign verify "$REF" --certificate-identity-regexp "$ID" --certificate-oidc-issuer "$ISSUER"
cosign verify-attestation --type spdxjson "$REF" --certificate-identity-regexp "$ID" --certificate-oidc-issuer "$ISSUER"
# For a release signed before 2026-12-01, use certified-images in both places.
gh attestation verify "oci://$REF" --repo stakater/hardened-images \
  --signer-workflow stakater/hardened-images/.github/workflows/build-certify.yaml
```

Open questions this run answers (ADR-008): whether the signature and attestations are reachable from Red Hat's public registry, and what provenance level we can claim (ADR-007).

## What has been settled by running it, and what is still unverified
Checked by running it (2026-11-25):
- Hermeto's `gomod` prefetch works with upstream's `go 1.27.3` directive and its local `replace` modules. It needs the source to be a git repository.
- Hermeto's dependency SBOM is `hermeto-output/bom.json`. It is CycloneDX by default; we ask for SPDX.
- preflight 1.23.0 uses `--certification-component-id`. A dry run needs a registry, so the pipeline starts a local one.
- `ubi9/ubi-minimal` ships a CA bundle. `ubi9/ubi-micro` does not, so OpenCost stays on `ubi-minimal` (ADR-004).
- All tool images and GitHub actions are pinned by digest or commit.
- **Red Hat images our products use instead of a build from this factory** (ADR-002 rule 1) are in `site/external.json`, by digest, and are scanned each time the catalogue site is generated. One of our build gate's two scanners, trivy, cannot read their packages, so the result is grype's, which the site says. PostgreSQL is no longer one of them: the factory builds it (`postgresql-16`, `-17`, `-18`; story D.2, owner 2026-12-15). ⚠️ `registry.access.redhat.com/hi/postgresql` is still on the approved list and in two tests until the products have moved (Jira SA-10381).
- **What the smoke test found about OpenCost** (2026-11-26). It runs as an arbitrary UID with a read-only root filesystem and no capabilities. Inside a cluster it exits at start-up unless it has read access to the Kubernetes API and a Prometheus that already reports a running scrape job. It tries to create `/var/configs` and falls back to memory when it cannot. A product deploying it needs RBAC, a reachable Prometheus, and a writable volume at `/var/configs` if that state should persist.
- Staging to GHCR (2026-11-26): the workflow token can create `ghcr.io/stakater/ubi/<name>`; push, keyless signing, SBOM attestations and provenance all ran. `gh attestation verify` from outside CI confirms the provenance was signed by `build-certify.yaml` on `main`.
- **A package created by this public repository is public by default.** Each image declares its staging visibility (private unless stated), and the pipeline fails if a package is more open than declared.

Still unverified:
- [ ] **That an image works on OpenShift itself.** The smoke test runs on a local Kubernetes cluster with restricted pod security, which approximates OpenShift's `restricted-v2`. It does not exercise OpenShift's SCC admission, its UID ranges, SELinux or FIPS mode. Level 2 of story P.2b runs the same tests on a real OpenShift cluster, where every pod must be admitted under `restricted-v2` with a UID the cluster assigns. An image may be described as "passed on OpenShift <version> on <date>" only when its test history holds that run (ADR-010 rev 4). SELinux and FIPS mode are whatever that cluster has, and are not asserted.
- [ ] That OpenCost does its job. It has no functional test: producing cost data needs real metrics, which is story P.3. Reloader has one (a ConfigMap change rolls the workload, an unrelated one does not), so far run only on a local cluster, not on OpenShift.
- [ ] That a Red Hat-hosted image pulls from `registry.connect.redhat.com` once published. The pipeline's part ran on 2026-11-27 (login, copy by digest, signing, submission); publication waits on export approval.
- [x] `cosign verify` and `cosign verify-attestation` against published images from outside CI (2026-11-28, cosign 3.1.5): pass for seven images; cosign 2.6.1 cannot see the signatures.
- [ ] trivy applies an OpenVEX file passed with `--vex` (marked experimental in trivy 0.76). `valkey` has had a VEX file since 2026-12-10, and trivy 0.76.2 and grype v0.122.1 ran with it without rejecting it, but it holds only an `affected` statement, which no scanner applies: the gate sets it aside itself (ADR-008 rev 5). A `not_affected` statement applied by a scanner on a real image has not run.
- [ ] That a temporary CVE exception is visible wherever the image is shown. The catalogue site shows it (2026-12-11, generated data checked by hand for `valkey`; ⚠️ the live page is to be looked at after the first generation on `main`). The daily re-scan and the signed evidence do not show it, and its expiry is checked only when the image is built (ADR-008 §6, known limits).
- [ ] Renovate keeps current: the UBI and toolchain digests, the upstream tag and commit (in `image.yaml` and the Containerfile together), and the tool images in `tools.env`. The config validates, but the Renovate app has not run on this repo.
- [ ] OpenCost's outbound TLS to cloud pricing APIs works in a cluster. The CA bundle is present; no request has been made.
