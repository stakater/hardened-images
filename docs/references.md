# Reference implementations (prior art)

Rule: **we copy proven patterns; we do not invent.** Every ADR in `docs/adr/` names the reference it follows. If a decision has no reference, say so explicitly in the ADR and treat it as a risk.

Status key: ✅ verified against the source (2026-11-25) · ⚠️ from experience, verify before relying on it.

## 1. Iron Bank (US DoD Platform One) — closest analogue
What it is: a public pipeline that rebuilds/hardens upstream OSS onto approved bases (incl. UBI) and publishes with a body of evidence.

| What we copy | Where | Used in |
|---|---|---|
| Per-image repo layout: one `Dockerfile` + `hardening_manifest.yaml` (sources, labels, maintainers) | docs-ironbank.dso.mil/hardening/manifest ✅ | ADR-002 `image.yaml` |
| `ARG BASE_REGISTRY / BASE_IMAGE / BASE_TAG` in every Containerfile so the pipeline can swap the base | docs-ironbank.dso.mil/hardening/dockerfile-requirements ✅ | ADR-004 |
| No network calls inside the build; sources declared up front | same page ✅ | ADR-003 |
| Product grouping label (`mil.dso.ironbank.product.name`) | manifest docs ✅ | `image.yaml consumers` |
| Only the hardening team merges to the publishing branch | docs-ironbank.dso.mil/quickstart/pipeline ✅ | ADR-002 governance (CODEOWNERS) |
| Findings justification tracker (VAT) | docs-ironbank.dso.mil/quickstart/components ✅ | ADR-008 (VEX exceptions) |

Read: https://repo1.dso.mil/dsop (real image repos), https://repo1.dso.mil/ironbank-tools/ironbank-pipeline (pipeline + manifest JSON schema).
Don't copy: GitLab-specific pipeline, DoD accreditation process.

## 2. OpenShift ART / ocp-build-data — how Red Hat rebuilds upstream
| What we copy | Where | Used in |
|---|---|---|
| Build metadata lives in a **separate repo** from source | github.com/openshift/ocp-build-data ✅ | ADR-002 (this repo) |
| Upstream repos carry a second build file (`Dockerfile.rhel`) for the productised build | docs.ci.openshift.org/architecture/images ✅ | ADR-006 (`Containerfile.ubi` in Stakater-owned repos) |
| Example repo shape | github.com/OpenShiftART/image-upstream-example ✅ | ADR-006 |

Don't copy: Brew/OSBS internals (Red Hat-only).

## 3. Konflux (Red Hat, Apache-2.0) — target build platform
| What we copy | Where | Used in |
|---|---|---|
| Tekton + Tekton Chains + Conforma + Hermeto + Quay; SLSA Build L3 provenance | redhat.com blog "zero CVEs symptom of a larger problem" ✅; konflux SLSA docs ✅ | ADR-007 |
| (GitHub, not Konflux) Build L3 route on GitHub Actions: artifact attestations generated inside a reusable workflow; verify with `gh attestation verify --signer-workflow` | docs.github.com "Using artifact attestations and reusable workflows to achieve SLSA v1 Build Level 3" ✅ (2026-11-25) | ADR-006, ADR-007 |
| Integration tests run the built image on a cluster before release. Konflux uses an ephemeral cluster per run; we use one fixed namespace on a long-lived cluster, which is our own difference | konflux-ci.dev integration tests docs ⚠️ cited from the planning doc, page not re-read on 2026-11-30 | `docs/planning/p2b-level2-openshift.md`, `scripts/smoke-openshift.sh` |
| A fresh project per test run, of which the requester alone is admin: OpenShift's self-provisioning (`ProjectRequest`, the `self-provisioner` role, the default project template binding `admin` to the requester) | OpenShift docs, "Configuring project creation" ⚠️ cited from memory on 2026-12-04, page not re-read; the first run with `deploy/openshift-runner/` applied is the check | `scripts/smoke-test.sh` (SMOKE_PROJECT_REQUEST), `deploy/openshift-runner/` |
| Hermetic build = prefetch with Hermeto, then build with network off | konflux-ci.dev prefetching docs ✅ | ADR-003 |
| Conforma (Enterprise Contract) policy gates before release | ⚠️ verify policy bundle names when we migrate | ADR-007/008 |

Docs: https://konflux-ci.dev · https://github.com/konflux-ci

## 4. Hermeto (ex-Cachi2) — dependency prefetch
| What we copy | Where | Used in |
|---|---|---|
| `fetch-deps` → `generate-env` → `inject-files` → build with `--network none` | hermetoproject.github.io/hermeto/latest ✅ | ADR-003, workflow |
| Distributed as container `ghcr.io/hermetoproject/hermeto` (not on PyPI) | same ✅ (checked: no PyPI package) | workflow |
| Prefetch also emits an SBOM of dependencies | Konflux docs ✅ | ADR-008 |
| Prefer typed fetchers (gomod, pip, npm, rpm) over `generic` URL downloads | Red Hat Developer, hermetic notebook images ✅ | ADR-003 |
| Yarn (v3, v4) projects build offline only if the Yarn program is in the repository (`yarnPath`, `.yarn/releases/yarn-<version>.cjs`); the `yarn` fetcher does not fetch Yarn itself. We supply the equivalent as an npm package, from a lockfile of our own, checked against upstream's `packageManager` checksum | Hermeto's Yarn documentation and design notes ⚠️ (read 2026-12-04, not re-verified against Hermeto 0.64.0's source) | ADR-003 decision 11, `images/traefik` |

Using Hermeto now, in GitHub Actions, means the Konflux migration (ADR-007) does not change how dependencies are fetched.

## 5. Chainguard (melange/apko) — cadence and SBOM quality
| What we copy | Where | Used in |
|---|---|---|
| Rebuild continuously on upstream/base updates, not on a schedule | github.com/chainguard-dev/apko ✅ | ADR-002 patch SLA, Renovate |
| SBOM produced by the build, not by a later scan | chainguard.dev "Super SBOMs" ✅ | ADR-008 |
| Every image signed (Sigstore) with SBOM + SLSA provenance attestations | edu.chainguard.dev retrieve-image-sboms ✅ | ADR-008 |
| Go binaries built in the release checkout with its tag, so Go stamps the release as the main module's version (`v0.22.1+dirty`, `vcs.revision` the upstream commit) | observed with `go version -m` on `cgr.dev/chainguard/crane:latest` and `cosign:latest` ✅ (2026-12-25); Red Hat's `hi/dex` and `hi/oauth2-proxy` say `(devel)` and rely on upstream's `-X …version` flag instead | story V.4, `scripts/prefetch.sh` (`keep_vcs`), `scripts/templates/go/Containerfile` |

Don't copy: apko/Wolfi as the runtime base. Red Hat certification needs UBI.

## 6. Crossplane packaging (for SCO wrappers)
| What we copy | Where | Used in |
|---|---|---|
| Provider = xpkg (OCI) containing `package.yaml`; Crossplane installs CRDs then a Deployment from the controller image | github.com/crossplane/crossplane issue #2671 ✅ | ADR-005 |
| `crossplane xpkg build --embed-runtime-image(-tarball)` embeds our UBI controller image in the package | docs.crossplane.io/v2.1/cli/command-reference ✅ (flags exist). The provider pod runs the xpkg itself ✅ (observed 2026-11-27 with Crossplane 2.5.0 and provider-nop v0.6.0; ADR-005) | ADR-005 |
| `package.yaml` in the root of the image's filesystem is a valid package; an annotated layer is preferred but optional | crossplane/crossplane `contributing/specifications/xpkg.md` ✅; crossplane-runtime v2.5.0 `pkg/xpkg/client.go` `ExtractPackageYAML` ✅ (read 2026-11-29); tried 2026-11-29 with provider-kubernetes v1.4.1 on Crossplane 2.5.0 | ADR-005, story X.1 |
| Official reusable GitHub workflow for publishing provider/function packages | docs.crossplane.io/v2.4/guides/extensions-release-process ✅ | ADR-005 |
| `ImageConfig` (`pkg.crossplane.io/v1beta1`): prefix match, pull secrets, signature verification, `rewriteImage.prefix` for mirrors | docs.crossplane.io/v2.x/packages/image-configs ✅ (rewrite since 1.20; ImageConfig since 1.18, backported 1.16.4/1.17.3) | ADR-005 air-gap |
| `DeploymentRuntimeConfig` to override controller Deployment settings | crossplane design one-pager package-runtime-config ✅ | ADR-005 |
| Upbound UXP as a commercial Crossplane distribution | upbound.io blog "UXP 2.0" ✅ | positioning only |

⚠️ Check: SCO's Crossplane version is ≥ 1.20 (needed for `rewriteImage`). Check whether Upbound providers' licences or terms limit redistributing rebuilt packages (crossplane-contrib providers are Apache-2.0; verify per provider).

## 7. Red Hat certification sources (our constraints)
- OpenShift Software Certification Policy Guide: docs.redhat.com/en/documentation/red_hat_software_certification ✅
- Preflight: github.com/redhat-openshift-ecosystem/openshift-preflight ⚠️ verify the `--certification-component-id` flag name on the pinned preflight version (older releases used `--certification-project-id`).

## 8. Staging and promotion, and running the image (added 2026-11-26)
| What we copy | Where | Used in |
|---|---|---|
| Build once, then **promote the same digest** between registries by copying the manifest, never by rebuilding | Common release practice; `crane copy` / `skopeo copy`. ⚠️ No single source cited: Konflux's release pipelines and Iron Bank's staging-to-production promotion work this way, from experience | ADR-002 rev 5, `scripts/copy-image.sh` |
| Push to GHCR from a workflow with `GITHUB_TOKEN` and `packages: write` | GitHub Packages docs ✅ (ran 2026-11-26) | ADR-002 rev 5 |
| Kubernetes **Pod Security Standards, `restricted`**, enforced by a namespace label, as the portable stand-in for OpenShift's `restricted-v2` SCC | kubernetes.io Pod Security Standards ⚠️ equivalence is close, not exact: SCC UID ranges and SELinux are not covered | `scripts/smoke-test.sh` |
| kind for a throwaway cluster in CI | kind.sigs.k8s.io ✅ (ran 2026-11-26) | `scripts/smoke-kind.sh` |
| A check must be shown to fail: negative fixtures beside every gate | Our own rule (docs/method.md), not copied | `tests/`, `make test-hermetic`, `make test-smoke` |

## 9. Image labels (added 2026-11-26)
| What we copy | Where | Used in |
|---|---|---|
| The 14 pre-defined keys and their meanings. `source` is the "URL to get source code for building the image" | OCI image-spec `annotations.md` ✅ | ADR-009 |
| Required labels `name`, `vendor`, `version`, `release`, `summary`, `description`, `maintainer`; trademark check on `name`, `vendor`, `maintainer` | preflight `has_required_labels.go`, `has_prohibited_labels.go` ✅ (source read) | ADR-009 §1 |
| `build-date`, `vcs-ref`, `vcs-type`, `url`, `io.k8s.*`, `io.openshift.tags`, and `org.opencontainers.image.revision` equal to `vcs-ref` | Labels on `registry.access.redhat.com/ubi9/go-toolset` ✅ (inspected) | ADR-009 §2, §5 |
| `source` pointing at the directory that builds the image; `created`, `title`, `url`, `vendor`, `authors` | Labels on `cgr.dev/chainguard/static` ✅ (inspected) | ADR-009 §2, §5 |

Not readable: Red Hat's partner labelling guidance (docs.redhat.com refused automated access) and Iron Bank's label requirements (site unreachable). ⚠️ ADR-009 §6 depends on the first.

## 10. Proving a rebuilt image works (added 2026-11-29)
Looked up on 2026-11-29 for ADR-010. ✅ = the primary source was read that day; ⚠️ = not verified.

| What we copy | Where | Used in |
|---|---|---|
| Per image, a container test file and a Kubernetes test file of hand-written scenarios; tests shared across version streams; tests applied to every image; the same runner can test a published image (`IMAGE_URL=`) | gitlab.com/redhat/hummingbird/containers: `images/<name>/tests-container.yml`, `tests-k8s.yml`, `ci/shared-tests/`, `ci/default-tests/`, `ci/global-tests/`, `ci/run_tests_k8s.sh`, `documentation/contributing/testing-images.md` ✅ | ADR-010 §2, §3, §4, §7 |
| A small functional test per image, global tests for all images, tests reused across similar images | github.com/docker-library/official-images `test/` (`run.sh`, `config.sh`, `tests/<name>/run.sh`) ✅ | ADR-010 §3, §4 |
| Package-level tests before the image exists; functional tests after build and before tagging; apps deployed with "the accepted Helm chart" on a throwaway cluster | chainguard.dev docs "How we build and test: images testing" ✅; wolfi-dev/os package files (`test:` blocks) ✅; `terraform-provider-imagetest` ✅. Chainguard's per-image tests are no longer public | ADR-010 §5 |
| The consumer's end-to-end suite runs with the rebuilt image swapped in; blocking jobs reject a bad payload | docs.ci.openshift.org (ci-operator architecture; payload testing) ✅; `openshift/release` config for `openshift/prometheus` ✅ | ADR-010 §6 |
| Integration tests run against each build and can be required before promotion | konflux-ci.dev/docs/testing/integration ✅ | ADR-010 §7 |
| Test results published as a signed attestation | docs.docker.com/dhi/explore/test ✅ (docs only; no test source is public) | ADR-010 §8 |
| Red Hat's certification tool checks structure only, nothing functional | github.com/redhat-openshift-ecosystem/openshift-preflight `internal/policy/container` ✅ | ADR-010 context |
| Deploy each chart and run health, API and UI tests (goss, cypress, ginkgo) | bitnami/charts `TESTING.md` at commit `24a59d6` ✅; removed from `main` on 2025-10-01 | ADR-010 §5, historical |

**The concrete checks others run** (second look, 2026-11-29; every line read in the source that day unless marked ⚠️):

| Check | Who, and where | Our state |
|---|---|---|
| For every image: the entrypoint passes an arbitrary command through; the timezone is UTC; no password hashes or empty root password in `/etc/passwd`, `/etc/shadow` | Docker Official Images `test/config.sh` `globalTests`: `override-cmd`, `utc`, `no-hard-coded-passwords` | Not done |
| For every image: `PATH` has no `.`, empty or relative entry; required labels are set and the description labels agree; more than one layer; OS release files consistent | Hummingbird `ci/global-tests/tests-container.yml`: `root-path-no-dot`, `labels-metadata`, `chunkah-layers`, `system-release` | Labels done (ADR-009); the rest not |
| For every runtime image: no RPM database; the working directory is writable for the default user | Hummingbird `ci/default-tests/tests-container.yml` | Not applicable as is: we build on UBI minimal, which has one |
| For every image: non-root, no extra capabilities, read-only root filesystem | Chainguard, images-testing page | Done (smoke test) |
| Per image, `image-metadata`: exposed ports, numeric USER, entrypoint, working directory, HOME, volumes | Hummingbird etcd, dex, kube-state-metrics `tests-container.yml` | Partly (labels, user) |
| Per image, `version`: every shipped binary reports the pinned version | Hummingbird `versions` | Not done |
| Per image, `arbitrary-uid` with a writable volume (`--user 12345:0`) | Hummingbird, 13 images | Done (smoke test), without a volume for most |
| Per image, `shutdown`: stops within 10 seconds of SIGTERM with exit code 0 | Hummingbird etcd `shutdown`; k6, pgbouncer | Not done |
| Stateful images, `persistence`: data survives a stop and start, and a SIGKILL | Hummingbird prometheus, etcd, dex; Docker `redis-basics-persistent` | Not done |
| A negative path: a bad configuration gives a non-zero exit and a message | Hummingbird kube-state-metrics `exit-on-invalid-kubeconfig` | Not done |
| The bundled default configuration passes the tool's own checker | Hummingbird prometheus `cli-and-default-config` (`promtool check config`) | Not done |
| Several scenarios per image: etcd has 13 (cluster of three, leader stop, mutual TLS, snapshot and restore, authentication); prometheus 7 (reload, TLS and basic auth, persistence); dex 6; kube-state-metrics 6 | Hummingbird `images/<name>/tests-container.yml`, `ci/shared-tests/` | One scenario each |
| Setuid and setgid files; stray files (`.git`, caches) | dockle `CIS-DI-0008`, `DKL-LI-0003` | Not done |
| Chart install, then the chart's own tests, with the image overridden | `ct install --helm-extra-set-args` and `helm test` (helm.sh docs; helm/chart-testing) | Crossplane only, without `helm test` |
| The published image tested again on a schedule, nothing rebuilt | Konflux periodic integration tests (a CronJob labels the latest snapshot); Hummingbird `IMAGE_URL=` | Not done |
| Results as a signed attestation | in-toto `https://in-toto.io/attestation/test-result/v0.1` (`result`, `configuration`, `passedTests`, `failedTests`, `url`); attached with `cosign attest --type <URI>` or `actions/attest` `predicate-type`. Docker Hardened Images uses its own type with a CTRF report. A SLSA verification summary is for policy decisions, not test results | Not done |

Nobody we read tests behaviour with **no network** at run time. For an air-gapped product that is ours to add: since 2026-11-29 the smoke test gives the image no route to the internet (a network policy, and an init container that waits until it has taken hold). ⚠️ Not verified: OpenShift's image guidelines and Red Hat's certification policy guide (both refused automated access); Iron Bank. Chainguard's and Wolfi's per-image tests for the software we build are no longer public; Hummingbird has no image, and so no tests, for Keycloak, Crossplane, OpenCost or OpenBao.

Not found at any vendor: running upstream's full end-to-end suite against each rebuilt image. ⚠️ Not verified: Iron Bank's `testing_manifest.yaml` (its sites refused connections), Fedora CI, whether Chainguard runs upstream suites, and how Rancher tests its hardened images (`rancher/image-build-etcd` has no image test).

**Update, 2026-12-03:** the "Our state" column above was written on 2026-11-29. Built since (ADR-010, story T.1): password hashes and `PATH` (`check-hygiene.sh`); setuid and setgid files and stray files (`check-hygiene.sh`); `version` (rule 22, every image); `shutdown` (the smoke test, 15 seconds); `persistence` (Prometheus, Dex, NetBird management); a negative path for a bad configuration (rule 23, where the image takes one); the published image tested again daily (`retest.yaml`); results as a signed in-toto test-result attestation. Still not done: override-cmd and UTC; layer count; image-metadata beyond labels and user; the tool's own config check; several scenarios per image; chart install with `helm test` beyond Crossplane. What comes next is story T.2 (`docs/testing.md`).

## 11. An approved list of images (added 2026-12-02, ADR-011)
- **Kubernetes image promoter** (`kubernetes/k8s.io`, source read ✅ 2026-12-02). What may be served from `registry.k8s.io` is a YAML file per project, `registry.k8s.io/images/<project>/images.yaml`: one entry per image `name`, with a `dmap` from digest to the tags it carries. An `OWNERS` file beside it names who may approve a change. The promoter copies only what the file lists. **Copied:** the file per entry with a digest map, digests as the thing approved, changes by reviewed PR.
- **Iron Bank** (§1): images are allowed on Platform One only once they are in its registry, after review. **Copied:** one place that is the answer to "is this allowed", which every consumer reads.
- **Not copied:** the promoter's copying of images. Our list approves addresses that already exist (Red Hat's, the factory's, Stakater's own); mirroring is SA-9626.
- **`kpromo pr`** (the promoter's tools, `kubernetes-sigs/promo-tools`; ⚠️ known, not re-read on 2026-12-04: read `cmd/kpromo/cmd/pr` to verify): opens the pull request that adds a new image digest to a project's `images.yaml`, which `OWNERS` then approve. **Copied (story A.2):** a tool writes the new digest into the list and a reviewed pull request approves it; ours is `scripts/approved-add.sh`, run by the publish workflow.

## 12. Test harnesses, compared (added 2026-12-03, story T.2)
Read on 2026-12-03 (GitHub API: licence, stars, last push and release; source or docs read where marked ✅).

| Harness | Licence | Activity | What it is | Who uses it for this |
|---|---|---|---|---|
| Hummingbird's own runner | (Red Hat, GitLab) | active | Named cases in `tests-container.yml` / `tests-k8s.yml`, bodies in bash with helpers (`test_fail`, `test_engine_run`); `ci/run_tests_k8s.sh` runs them with kubectl, also on OpenShift, writes JSON results, can re-run the tests of images that use a changed one ✅ | Red Hat Hardened Images |
| Docker Official Images `test/` | Apache-2.0 | active | `run.sh`, global tests in `config.sh`, `tests/<name>/run.sh` per image ✅ (§10) | Docker |
| bats-core | MIT | 6.4k stars; v1.14.0, 2026-07-21; pushed 2026-12-02 | Bash test framework: named `@test` cases, setup/teardown, `--formatter junit` and `--report-formatter` ✅ (docs/usage) | many shell projects |
| Kyverno Chainsaw | Apache-2.0 | 636 stars; v0.2.15, 2026-05-06; **one commit since 2026-05-25** (2026-09-03) | Declarative Kubernetes tests in YAML: apply, assert (JMESPath), script, cleanup, reports ✅ (testdata example) | Kyverno |
| KUTTL | Apache-2.0 | 829 stars; v0.29.0, 2026-11-19; 34 commits since 2026-09-01 | Declarative Kubernetes test steps and asserts; has a report package ✅ (source tree) | operators |
| sigs.k8s.io/e2e-framework | Apache-2.0 | 673 stars; v0.7.0, 2026-04-21; pushed 2026-12-01 | `go test` framework for Kubernetes end-to-end suites ✅ (README) | Kubernetes SIGs |
| Ginkgo / Gomega | MIT | 9.1k stars; v2.35.0, 2026-12-01 | Go BDD test framework, JUnit; ⚠️ OpenShift's e2e (`openshift-tests`) is built on it (known, not re-read today) | Kubernetes, OpenShift |
| Terratest | Apache-2.0 | 8.0k stars; core v2.0.0, 2026-09-23 | Go library for testing infrastructure, with Kubernetes and Helm modules | infrastructure teams |
| chainguard-dev/terraform-provider-imagetest | MPL-2.0 | 5 stars; v0.11.4, 2026-11-30 | Terraform provider that runs image tests on docker, k3s-in-docker or EKS; README: "This is a work in progress" ✅ | Chainguard |
| container-structure-test | Apache-2.0 | 2.5k stars; v1.22.1, 2025-12-16 | Checks of an image's files, metadata and commands | Google |
| goss | Apache-2.0 | 6.0k stars; v0.4.10, 2026-07-26 | Server and container validation from YAML | Bitnami (historical, §10) |
| helm/chart-testing | Apache-2.0 | 1.7k stars; v3.15.0, 2026-10-06 | `ct install`: install a chart and run `helm test` | chart repositories |

**Copied for T.2 (proposal, decided by its spike):** Hummingbird's model of named cases with bash bodies, using bats-core as the standard runner instead of a runner of our own; Go with sigs.k8s.io/e2e-framework for the product payload and upgrade tests, where OpenShift's own e2e uses Go. **Not copied:** Chainsaw (dormant since mid-2026), Chainguard's harness (work in progress, Terraform).

## 13. Test results kept over time (added 2026-12-03, T.2 step 6)
Read on 2026-12-03.

| Source | What it does | What we copy |
|---|---|---|
| Kubernetes Prow, "Understanding Started.json and Finished.json" (docs.prow.k8s.io/docs/metadata-artifacts/) ✅ | Every run stores `started.json` (`timestamp`, repos) and `finished.json` (`timestamp`, `passed`, `result` SUCCESS/FAILURE/ABORTED, `revision`, a free-form `metadata` map) beside its results. The page says there is no single authoritative field list; TestGrid's `metadata/job.go` is the de facto one | One record per run with these two files and these field names; the platform goes in `metadata` |
| TestGrid, `config.md` "Column headers" and `metadata/README.md` ✅ | Shows history as a grid of runs (columns) by test cases (rows); a key in a run's metadata can be shown as a column header (`configuration_value`, example `node_os_image`) | The grid view on the site, and platform and Kubernetes version shown per run |
| Hummingbird's runner (§12) | Writes JSON results per run | Plain JSON, one case per test line |
| Docker Hardened Images (§10) | A signed test attestation per release, shown in the catalogue | Already copied (`test-result.sh`); now also carries the platform |

⚠️ Not verified: where Prow puts JUnit files (`artifacts/junit_*.xml` is common usage, not read in these pages). We keep cases as JSON from the test lines and leave JUnit in the run's evidence artifact.

**What we add:** the published digest's daily re-tests in the same history as its publish run, and the platform of every run on the public catalogue.

## 14. Hardened Actions (added 2026-12-04, Jira SA-9816)
Read on 2026-12-04. What each rule enforces: `docs/hardened-actions.md`.

| Source | What it says | What we copy |
|---|---|---|
| zizmor, "Audit Rules" (docs.zizmor.sh/audits/) ✅ | Static audits of workflows; `--offline` runs those that need no GitHub API; inline `# zizmor: ignore[<audit>]`; the `self-repository` audit asks for GitHub's `$/` syntax (July 2026) | `make lint-workflows-security` with `--offline`, default persona; ignores only with a reason on the line |
| ossf/scorecard-action README, and the `scorecard-analysis.yml` workflow in ossf/scorecard ✅ | Weekly and on push to the default branch; `permissions: read-all` at the top; the job gets `security-events: write` and `id-token: write`; `publish_results: true`; SARIF to code scanning | `.github/workflows/scorecard.yaml`, split in two jobs since SA-9969 (Scorecard alone, then the upload to code scanning) |
| ossf/scorecard-action's own `zizmor.yml` ✅ | harden-runner first with `egress-policy: audit`, checkout with `persist-credentials: false`, zizmor failing the job on findings | The step order of every job here |
| step-security/harden-runner README ⚠️ (release v2.24.0 and its commit read with `gh api`; the README's advice to start in audit and move to block is from memory, not re-read today) | First step of a job; `audit` records egress, `block` enforces `allowed-endpoints` | `audit` everywhere first; `block` is a later story |
| GitHub, "Security hardening for GitHub Actions" ⚠️ (not re-read today) | Pin actions by full SHA; least-privilege `GITHUB_TOKEN` | The pin and permissions rules in `tests/run.sh` |
| stakater/actions v0.1.0 to v0.3.0 (README, ADR-002, CHANGELOG, each used action's README) and its `docs/migrating.md` ✅ (read 2026-12-05, SA-9969) | Stakater workflows use only `stakater/actions/<name>@<sha> # vX.Y.Z` and `stakater/.github` reusable workflows; a table of what replaces each third-party action and what changes for the caller; push-only workflows must be watched on their first real run | The owner rule in `tests/run.sh`, the replacements in every workflow, the exceptions table in `docs/hardened-actions.md` |
| ossf/scorecard-action README, "Workflow Restrictions" ✅ (read 2026-12-05) | With `publish_results`, the Scorecard API accepts results only if the job's steps are `actions/checkout`, `actions/upload-artifact`, `github/codeql-action/upload-sarif`, `ossf/scorecard-action`, `step-security/harden-runner` | Why the Scorecard job keeps `ossf/scorecard-action` and `actions/upload-artifact`, and nothing else; scorecard-action's `options/options.go` (read the same day) for why it needs no checkout on push and schedule (SA-9977) |

**What we add:** each rule is a check in `make verify` with a fixture that breaks it, so a later workflow cannot quietly drop below the bar.

## 15. Testing only what a change can affect (added 2026-12-04, story DX.3)

| Source | What it says | What we copy |
|---|---|---|
| Kubernetes Prow, presubmit `run_if_changed` ⚠️ (known, not re-read today: read `kubernetes-sigs/prow` docs on job triggering to verify) | A presubmit job runs only when a changed file matches its pattern | A pull request builds only the images whose files it changed |
| Wolfi (`wolfi-dev/os`) pull request CI ⚠️ (known, not re-read today: read its build workflow to verify) | A pull request builds only the packages whose definitions it changed | The same, one image directory per package |

**What we add:** any file the rule does not know tests everything, never nothing; and the images whose tests use a changed image are found from their own files, so the mapping cannot drift from the tests.

## 16. Running a patched build of a tool (added 2026-12-04, ADR-003 decision 12)

| Source | What it says | What we copy |
|---|---|---|
| Debian DEP-3, "Patch Tagging Guidelines" (dep-team.pages.debian.net/deps/dep3/) ✅ read 2026-12-04 | A patch carries a header: `Description`, `Origin` (`upstream`, `backport`, `vendor`), `Bug` (upstream bug), `Bug-<Vendor>`, and `Forwarded` (a URL once sent upstream; `no` means not yet, `not-needed` means never) | The header of every patch in `tools/<name>/patches/`; `Bug-Stakater` is the issue that drops it. `scripts/check-tool.sh` requires `Forwarded` (a URL) and `Bug-Stakater` |
| Fedora packaging guidelines, "Patch Upstream Status" ⚠️ (known, not re-read: the page refused an automated read on 2026-12-04) | Every patch in a spec file has a comment saying its upstream status; upstream first | The same rule, enforced rather than asked for |

**Not found:** a public example of Konflux, or Red Hat, running a patched Hermeto in a pipeline. ⚠️ We believe Konflux runs upstream's releases; not verified (read Konflux's build-definitions prefetch task to check). That is the risk ADR-003 decision 12 names.

**What we add:** a self-test in the tool's own build, offline, of what the patch fixes, so the patched image cannot exist without the fix; and a check in `make verify` that no patch lacks its upstream link or its tracking issue.

## 17. Rust as an image's main language (added 2026-12-04, story L.1, ADR-003 decision 13)

| Source | What it does | What we copy |
|---|---|---|
| Red Hat OpenShift Logging's Vector (`ViaQ/vector`, branch `v0.57.0-rh`: `Dockerfile`, `Dockerfile.art`, `Makefile` target `build-offline`), read 2026-12-04 | UBI 9 builder with `cmake`, `perl`, `gcc-c++` and `cyrus-sasl-devel` from RPMs; Rust from `rust-toolset` or rustup; `cargo build --release --offline` with their own, smaller feature list; `protoc` from upstream's `scripts/environment/install-protoc.sh`, which **downloads** it | The UBI runtime and the offline cargo build. Not the feature cut (we build upstream's x86_64 release features) and not the `protoc` download (no network, no generic fetcher). Their Konflux pipeline is not in that repository (no `.tekton/` on the branches looked at) |
| Vector's own release build (`Makefile` `target/%/vector`, `scripts/cross/Dockerfile`, `Cargo.toml` `target-x86_64-unknown-linux-gnu`) at v0.63.0 | `cross build --release --no-default-features --features target-x86_64-unknown-linux-gnu`, `CFLAGS=-g0 -O3`, fat LTO; `protoc` 21.12; `cmake` from cross-rs' Ubuntu image | The features, profile, flags and `protoc` version, exactly |
| Chainguard / Wolfi `vector.yaml` (⚠️ not re-read for this story; from the plan) | Builds with `cargo auditable` so scanners read the crates from the binary | cargo-auditable, built here from its pinned source |
| trivy and syft, tried 2026-12-04 on an image holding Vector's `Cargo.lock` | trivy reads a `Cargo.lock` in an image (1,293 crates); syft's image catalogers do not (0), only cargo-auditable data in binaries | Both: the shipped lockfile and cargo-auditable (check-image rule 24) |

**What we add:** `protoc` and `cmake` built from pinned sources inside the offline build (ADR-003 decision 13 b; ⚠️ no reference does exactly this).

## 18. A static web UI on Red Hat's nginx (added 2026-12-04, story J.1)

| Source | What it says | What we copy |
|---|---|---|
| NetBird's `docker/Dockerfile.ubi` and `docker/Dockerfile.rootless` (netbirdio/dashboard v2.100.0, read 2026-12-04) | The dashboard's static export, served by nginx on UBI 9 as UID 10001 in group 0, port 8080, temp paths in `/tmp/nginx`; the start-up script as entrypoint, nginx as command; nginx's configuration in new files, not RPM-owned ones | The layout, the port, the temp paths, new files for the configuration. Not the in-build `microdnf install` (no network in our build) |
| Red Hat's `ubi9/nginx-126` (sclorg `nginx-container`), Red Hat Ecosystem Catalog, read 2026-12-04 | A UBI 9 image of nginx 1.26, runs as UID 1001, listens on 8080, documented as a base for serving static content | The runtime base (ADR-004 rev 3) |

**What we add:** the site and nginx's per-site files are read-only in the image and copied to `/tmp` at each start, so the root filesystem stays read-only while upstream's script still edits them; the start-up script, the licence texts of every bundled package, and the source pointer AGPL needs.

## 19. One job per image, and one cluster at a time (added 2026-12-06, story P.2f)
Read on 2026-12-06.

| Source | What it does | What we copy |
|---|---|---|
| Kubernetes Prow, "ProwJobs" (docs.prow.k8s.io/docs/jobs/) ✅ | A periodic is its own named job (`name`, `interval`, `decorate`), scheduled by horologium; each run is its own ProwJob with its own result | One re-test job per image on OpenShift, each with its own result and log, as the kind re-test already is |
| Kubernetes Prow, "entrypoint" (docs.prow.k8s.io/docs/components/pod-utilities/entrypoint/) ✅ | Wraps the test process, records its output and exit code, and takes a `timeout` and a `grace_period` | `run_with_limit` (`scripts/lib.sh`): a time limit, then a grace period for the test's own cleanup. ⚠️ The page does not say which signal is sent at the limit; TERM then KILL after the grace is our reading, not verified in Prow's docs |
| GitHub, "Control the concurrency of workflows and jobs" (docs.github.com) ✅ | One running and, by default, one pending job per concurrency group: a new waiting job cancels the one already waiting. `queue: max` keeps up to 100 waiting, first in, first out (order not guaranteed) | Every job on the shared OpenShift cluster shares `group: openshift-smoke` with `queue: max`. Shown by experiment run 47650168127 (2026-12-06): four jobs in one group, two cancelled with the default, none with `queue: max` |

⚠️ Not read: how TestGrid groups many periodic jobs on one dashboard. Our site's grid is per image already (§13), so nothing here depends on it.

**What we add:** a hang ends at its limit and prints the namespace's pods, events and logs (`scripts/smoke-test.sh`'s dump, run from its TERM trap) before cleanup, so the job log says where it stopped.

## 20. One lock on a shared test cluster (added 2026-12-07, story P.2h)
Read on 2026-12-07.

| Source | What it does | What we copy |
|---|---|---|
| Kubernetes API reference, "Lease v1 coordination.k8s.io" (kubernetes.io/docs/reference/kubernetes-api/cluster-resources/lease-v1/) ✅ | A namespaced object whose spec holds `holderIdentity`, `acquireTime`, `renewTime` (MicroTime), `leaseDurationSeconds` and `leaseTransitions`; candidates wait `leaseDurationSeconds`, measured from the last observed `renewTime`, before forcing it | One Lease, `openshift-test-cluster`, is the lock on the cluster; the same fields, with the same meaning |
| client-go `tools/leaderelection` (pkg.go.dev/k8s.io/client-go/tools/leaderelection) ✅ | Leader election on a Lease: non-leaders wait `LeaseDuration` (core clients 15 s) before forcing a takeover; the leader renews, retrying for `RenewDeadline` (10 s) every `RetryPeriod` (2 s); with `ReleaseOnCancel` the leader releases the lock when it stops, so the next one need not wait out the lease. Expiry is judged by the client's own time of the last observed change, so clocks need not agree | Take over only an expired lease, renew well inside the duration, release on exit rather than let it expire. A lease with no duration counts as 7200 s, so a lease written without one (the other repository's first lock) is safe for its 2 hours. Our durations are longer (600 s, renewed every 200 s): a test runs for minutes, not a controller for its life |
| Kubernetes API conventions, optimistic concurrency ⚠️ (known behaviour, not re-read 2026-12-07: the API concepts page's text was cut before that section) | An update carrying a `metadata.resourceVersion` that is no longer current fails with 409 `Conflict`; a create of a name that exists fails with 409 `AlreadyExists` | The take is a create, or a replace carrying the observed `resourceVersion`, so of two takers one loses and reads again. The release is a delete with the observed `resourceVersion` as precondition, only by the holder |

**What differs:** client-go clears the holder on release; we delete the Lease (with a precondition), the contract agreed with the other repository, whose first lock released by delete. client-go judges expiry by the local time it last saw the record change, so clocks need not agree; we compare the Lease's `renewTime` with our own clock, so skew between two runners counts against the 600 s. Both runners are pods on the same cluster. ⚠️ Not measured: their clock skew.

**What we add:** the lock wraps one command (`scripts/cluster-lock.sh run -- <cmd>`) and fails a run that lost the lock while it ran; any repository uses it from a pinned commit of this one.

## 21. Cleaning a shared test cluster (added 2026-12-07, story P.2i)
Read on 2026-12-07. (§20 is the cluster lock, story P.2h.)

| Source | What it does | What we copy |
|---|---|---|
| kube-janitor (codeberg.org/hjacobs/kube-janitor) ✅ | Deletes objects past a TTL, set by annotation or by rules matched in a rules file; each rule has an `id` "used to refer to the rule in log output"; `--dry-run` is "a safety flag to prevent any deletion" | A file of reviewed rules (`scripts/hygiene-ours.txt`), each with its reason, named in every line of the log; dry run as the default, deletion only with `--apply` |
| Kubernetes Boskos (github.com/kubernetes-sigs/boskos) ✅ | Its janitor "looks for dirty resources from boskos, and will kick off sub-janitor process to clean up the resource", before it is handed to the next test | Cleaning what tests left is a separate job from the tests, run while no test holds the cluster (`openshift-smoke` group) |
| OLM, Kubernetes garbage collection, Helm | Mark what they manage: `operators.coreos.com/*` and `olm.*` labels, `ownerReferences`, `meta.helm.sh/release-name` and `-namespace` annotations | Any of these, for a Helm release whose namespace still exists, means "not ours to remove" |

**What we add:** no TTL and no schedule: a person reads each dry run before an apply. A CRD with custom resources outside test namespaces, one whose group a live webhook checks, or one whose resources cannot be listed is never removable. A webhook configuration whose every service is missing is removable whatever its name (the API server waits for it until it times out).

## 22. One credential per deployment target (added 2026-12-08, story P.2j)
Checked on 2026-12-08.

| Source | What it does | What we copy |
|---|---|---|
| GitHub Actions environments (docs.github.com, "Managing environments for deployment") ✅ | A secret stored in an environment is available only to a job that names that environment; "deployment branches and tags" limit which branches may use it; required reviewers can gate it. GitHub limits a secret to 48 KB | One environment per Red Hat-hosted component, `rh-<image>`, holding one secret of the same name in each, `RH_REGISTRY_KEY`, limited to `main` |
| zizmor's `overprovisioned-secrets` audit (docs.zizmor.sh) ✅ (seen with the pinned 1.33.1) | Flags `secrets[...]` indexed by an expression: it "injects the entire secrets context into the runner" | Never read a secret by a computed name; that rules out a repository secret per image |

**What we add:** a dispatch-only workflow that logs in to Red Hat's registry with one component's key and pushes nothing, so a key is proven before a publish needs it.

## 23. A list of compiled-in sources inside the image (added 2026-12-07, story L.2, ADR-008 rev 4)

| Source | What it does | What we copy |
|---|---|---|
| Bitnami's containers: each image carries an SPDX file per component it built from source (`/opt/bitnami/<component>/.spdx-<component>.spdx`), and trivy reads those files in the image ⚠️ (from memory of Bitnami's images and trivy's documentation; not re-read on 2026-12-07: read one Bitnami image and trivy's "SBOM in container images" page to verify) | Software no package manager installed is still seen by the scanner, through an SBOM file in the image | An SPDX document in the image, `/usr/share/<name>/sources.spdx.json`, one package per compiled-in source |
| trivy 0.76.2 and grype v0.122.1 (our pins), tried 2026-12-07 (L.2 step 0, question 6) ✅ | trivy reads an SPDX file inside the image and matches `pkg:conan` purls; grype ignores it in an image, but `grype sbom:<file>` matches its CPEs | Conan purls for trivy, CPEs and a second grype run for grype |

**What we add:** the list is generated from `image.yaml`, the same pins the build uses, and rule 20 keeps each purl and CPE at the pinned version; the gate fails an image that should carry the list and does not; `make test-gate` proves with the real scanners that a vulnerable zlib in the list fails the gate.

## 24. A server with its modules, on Red Hat's hardened image (added 2026-12-09, story L.2a, ADR-004 rev 4)

| Source | What it says | What we copy |
|---|---|---|
| Upstream's `valkey-io/valkey-bundle` (`9.2/debian/Dockerfile`, read 2026-12-07) | One image: Valkey's server with its modules in `/usr/lib/valkey/`, each loaded with `--loadmodule`; tagged by the server's version | One image, the modules loaded by default, the server's version as the tag. Not its entrypoint script (we keep Red Hat's entrypoint) |
| Red Hat's `registry.access.redhat.com/hi/valkey:9.2.1` (inspected 2026-12-09) | `/usr/bin/valkey-server` as entrypoint, no command, UID 65532, `/data` as working directory and volume, an empty `/usr/lib64/valkey/modules/`; preflight 1.23.0 on it: `BasedOnUbi` and `HasSupportedRedHatBaseImage` pass | The runtime base, unchanged; the modules in its module directory |

**What we add:** the modules built from source at pinned commits (story L.2); the build checks the modules' shared libraries and glibc version against the base itself, and that the base's server is the pinned version; `/licenses` and our labels, which the bare base lacks for certification.

## 25. Hardening the upstream Helm charts a product deploys (read 2026-12-10 and 2026-12-11, story C.1, ADR-012)
Read by three research passes on 2026-12-10. ✅ read; ⚠️ inferred or unreachable. Platform One's own sites (repo1.dso.mil, docs-ironbank.dso.mil, p1docs.dso.mil) timed out from here, so Big Bang was read from its GitHub mirrors (github.com/DoD-Platform-One, which may lag) and Iron Bank's labels from a 2024 third-party mirror of its pipeline.

| Source | What it does | What we copy |
|---|---|---|
| Big Bang, ADR-0005 "passthrough chart" (github.com/DoD-Platform-One/bigbang `docs/community/adrs/0005-passthrough-chart.md`) ✅ | A package is a thin chart whose dependency (`alias: upstream`) is the **unmodified** upstream chart, its `.tgz` committed "so packages install in an air-gap"; our overrides sit under `upstream:`; upstream defaults are never copied; what values cannot express becomes a post-renderer, not a fork | The shape of a hardened chart: wrapper + unmodified upstream `.tgz` + overrides as its defaults; a post-renderer patch before a fork |
| Big Bang `docs/DEVELOPMENT_MAINTENANCE.md` per package (DoD-Platform-One/Kyverno) ✅ | Lists every modification to the upstream chart, how to update, how to test | A per-chart ledger: every overridden value and patch with its reason, each checked by a test (as `image.yaml` deviations) |
| Big Bang ADR-0008 and the `helm.sh/images` annotation (HIP-0015, draft, co-authored by Red Hat and Defense Unicorns) ✅ | Each package declares its full image list in Chart.yaml; the release image list is built from the annotations (release pipeline 4h40m → 19m) | One explicit, digest-only image list per chart, checked against the render and against `approved/images.yaml` |
| oc-mirror v2 (github.com/openshift/oc-mirror, `internal/pkg/helm/local_stored_collector.go`) ✅ | Renders a chart with **default values only** (no values file: RFE-8435), reads Pod image fields, drops hook images; writes ImageDigestMirrorSet for digest-pinned images | Our hardened values must be the wrapper chart's **defaults**, not a separate overlay, or OpenShift customers mirror upstream's images; digests let IDMS redirect pulls with no chart change |
| Zarf, Hauler, Carvel imgpkg/kbld ✅ | Air-gap transfer of charts + images; imgpkg's ImagesLock forbids tags; digests never change on relocation; Zarf/Hauler find images by rendering and miss operator-started ones | Emit the per-chart image list in the forms each tool reads (HIP-0015 annotation, ImagesLock, oc-mirror ImageSetConfiguration, Hauler manifest); never rely on rendering alone |
| Big Bang air-gap (`docs/installation/environments/airgap-hauler.md`) ✅ | Each release ships one Hauler bundle of charts + images with signatures, attestations and SBOMs, a flat image list and checksums | A release bundle per product, built from the approved digests |
| `helm/chart-testing` v3.15 ✅ | `ct lint`, `ct install` per `ci/*-values.yaml`, `--upgrade` from the previous revision, changed charts only | Wrap it for lint/install/upgrade on kind; run the same on OpenShift |
| Big Bang package CI (`docs/community/development/ci-workflow.md`) ✅ | install → upgrade from the default branch → `helm test`; on merge, sign, publish, and **open a PR bumping the umbrella** | The same order; after a chart is published, a PR bumps its pin in the consuming product |
| Kyverno CLI and policy library (`pod-security-vpol/restricted`, `require-ro-rootfs`, `restrict-image-registries`, `disallow-latest-tag`) ✅; Big Bang's Kyverno-Policies set (Enforce, per-package exceptions with a reason) ✅ | Declarative, tested policies run offline on rendered YAML, exit 1 on failure; the same rules work as admission policy | The fail-closed gate on `helm template` output, plus our own rule "every image digest is approved"; exceptions per chart with a reason |
| kubescape NSA framework (github.com/kubescape/regolibrary) ✅; NSA/CISA Kubernetes Hardening Guidance v1.2 ⚠️ (PDF 403) | Score-based checks mapped to the NSA guidance | Evidence for "hardened" against a published definition; not the gate |
| Red Hat chart-verifier 1.16 (github.com/redhat-certification/chart-verifier) ✅ | Partner profile: chart test passes on OpenShift, values schema, kubeVersion, images certified (Pyxis), **no CRDs** ("CRDs should be defined using operators"), PGP `.prov` only, no OCI input | Run it as evidence; a chart that ships CRDs (most of ours) cannot be Red Hat-certified as a chart: Red Hat's route for those is an operator |
| Bitnami charts (`common/templates/_errors.tpl`, `_images.tpl`) ✅; Bitnami catalogue change 2025-08-28 ✅ | `image.digest` wins over tag; restricted security defaults; OpenShift `adaptSecurityContext`; **refuses to render with replaced images unless `global.security.allowInsecureImages: true`** | Expect those keys upstream; setting `allowInsecureImages` is a recorded deviation |
| Helm OCI + cosign (helm.sh/docs/topics/registries, docs.sigstore.dev) ✅ | Charts as OCI artifacts, installed by digest; cosign signs them like images | Sign and attest the chart digest with the image pipeline |
| Iron Bank labels (`qdzlug/ironbank-pipeline` 2024 mirror, `schema/hardening_manifest.schema.json`, `build.py`) ✅ (unofficial) | Nine allowed manifest labels (`additionalProperties: false`), plus pipeline-injected `revision`, `source`, `created` and `mil.dso.ironbank.image.parent` (base digest) | Compare with ADR-009; the base-digest label is the one we may lack |
| Iron Bank `testing_manifest.yaml` ⚠️ (search snippets only) | "command → expected output" checks in the image, and a generated pod on KIND | A cheap declarative first check before the functional test, if its schema can be read |
| HIP-0015, "Annotation for Images used by Helm Charts" (github.com/helm/community `hips/hip-0015.md`) ✅ read 2026-12-11 | Status **draft**, created 2021-10-07. `annotations: helm.sh/images: \|` holds a YAML list of `name` and `image`, with an optional `dependency` naming the subchart an image belongs to; a parent chart may list a dependency's images when the dependency does not | The annotation's format (ADR-012 rule 10). Because it is a draft, it is one of four emitted forms, not the only one |
| Helm 4 overview (github.com/helm/helm-www `docs/overview.md`) ✅ read 2026-12-11 | "Post-renderers are implemented as plugins": an executable can no longer be passed to `--post-renderer`, a plugin name must be | A post-render patch is the last resort before a fork, and each way of applying one is tried under Helm 4 before it is relied on (ADR-012 risk 1). Our pinned Helm is 3.22.1 |
| Kyverno policy library (github.com/kyverno/policies at commit `39ad3ce`, 2026-11-27) ✅ directory names read 2026-12-11; ⚠️ the policies' bodies were not | `pod-security-vpol/{baseline,restricted}`, `best-practices-vpol/{disallow-latest-tag,require-ro-rootfs,restrict-image-registries}`, `other-vpol/restrict-sa-automount-sa-token` | The policy set of ADR-012 rule 11, copied unchanged at a recorded commit. Which form the CLI applies offline is the plan's step 0 |

**Where we already go further (do not copy down):** digests, where Iron Bank tags are rebuilt nightly and Big Bang turns digest verification off; tests with no route to the internet, where Big Bang's Cypress tests need internet and its infra tests run on a connected cluster; a functional test that must fail when the image does nothing (no equivalent found); OpenShift `restricted-v2` runs that fail the build, where Big Bang's conftest only warns; `--network=none` builds where Iron Bank builds through a proxy.

**The first two charts (read and rendered 2026-12-11 with Helm 3.15.2; nothing installed).** The full findings, with each command, are in `docs/planning/c1-hardened-charts.md`.

| Source | What it does | What we copy |
|---|---|---|
| cert-manager's chart v1.21.3 (`https://charts.jetstack.io/charts/cert-manager-v1.21.3.tgz`, SHA-256 `9ec67938…bb373a17`; also `oci://quay.io/jetstack/charts/cert-manager:v1.21.3`, the same archive) ✅ `values.yaml`, `values.schema.json`, `templates/_helpers.tpl`, `templates/deployment.yaml`, the CRD templates | Five images (controller, webhook, cainjector, ACME solver, start-up check), each with `image.repository`, `image.tag` and `image.digest`; a digest alone renders `<repository>@sha256:…`, the solver's `--acme-http01-solver-image` argument included. Restricted security contexts by default, no fixed UID. Six templated CRDs behind `crds.enabled` (default off), kept on uninstall by `crds.keep` | Digest values exist for every image, so no patch is needed for images. The solver is an image in an argument and the start-up check an image in a hook: the two cases a render-reading tool misses |
| CloudNativePG's chart 0.29.2, application version 1.30.2 (`https://github.com/cloudnative-pg/charts/releases/download/cloudnative-pg-v0.29.2/cloudnative-pg-0.29.2.tgz`, SHA-256 `9df3f074…87655960`; also `oci://ghcr.io/cloudnative-pg/charts/cloudnative-pg:0.29.2`) ✅ `values.yaml`, `values.schema.json`, `templates/deployment.yaml`, `templates/config.yaml`, `templates/crds/crds.yaml` | The operator only. `image.repository` and `image.tag`, **no digest value**; the same string goes into `OPERATOR_IMAGE_NAME`. `containerSecurityContext` fixes `runAsUser: 10001`. Eleven templated CRDs behind `crds.create` (default on), always kept. `config.data` becomes the operator's configuration | A tag of the form `<tag>@sha256:…` renders a digest reference; a real `image.digest` is to be offered upstream. The fixed UID must go for OpenShift |
| CloudNativePG's source at the commit `images/cloudnative-pg` pins (`pkg/versions/versions.go`, `internal/configuration/configuration.go`) ✅ | The operator's compiled-in defaults: PostgreSQL `ghcr.io/cloudnative-pg/postgresql:18.7-system-trixie`, PgBouncer `ghcr.io/cloudnative-pg/pgbouncer:1.26.1`; overridden by `POSTGRES_IMAGE_NAME` and `PGBOUNCER_IMAGE_NAME` | Operator-started images are named through `config.data` in our defaults, listed as `runtime`, and shown by a test |
| A wrapper chart, tried ✅ | With the dependency under upstream's own name, the wrapper's render has no line different from upstream's under the same values, for both charts; with Big Bang's `alias: upstream`, 760 lines differ for cert-manager (object names and labels). `helm package` stores the dependency unpacked | No alias (ADR-012 rule 2), a difference from Big Bang; "unmodified" is checked file by file |
| GHCR, Stakater's organisation ✅ / ⚠️ | `ghcr.io/stakater/charts/reloader` is Stakater's own chart, public. `ghcr.io/stakater/charts/cert-manager` answers "denied" where an unused name answers "name unknown" ⚠️ (so a private package probably exists; an organisation owner can list them) | Hardened upstream charts get a path of their own, `ghcr.io/stakater/hardened-charts/<name>` |

## 26. A private approved list, approval by signer, and upstream charts on the list (read 2026-12-11, story A.3, ADR-011 rev 2)
Read on 2026-12-11. §11 (the Kubernetes image promoter) stays the reference for the list's shape and for approving third-party artifacts digest by digest.

| Source | What it does | What we copy |
|---|---|---|
| sigstore policy-controller, `ClusterImagePolicy` (docs.sigstore.dev, "Policy Controller" overview) ✅ | A policy names images by `glob` and, under `authorities`, a `keyless` authority with `identities`: an `issuer` and a `subject` (or `issuerRegExp`, `subjectRegExp`) that "must contain ... the `subject` matching the certificate used to sign". No digest is listed. It "also resolves the image tags to ensure the image being ran is not different from when it was admitted" | Option (b) of ADR-011 rule 8: an entry for Stakater's own artifacts is a repository prefix and a signer identity, not digests |
| Kyverno `verifyImages`, keyless attestors (Kyverno 1.18 docs, "Sigstore") ✅ | A rule names `imageReferences` (globs allowed) and `attestors` with a `keyless` entry: `subject`, `issuer`, and the transparency log (`rekor`). "The subject and issuer used in the policy must match the identity information provided during signing." With `mutateDigest` (the default) it adds the digest to a reference that has none | The same shape, from a second admission controller: the generated admission policy (SA-9811) for own artifacts can be written for either |
| Chainguard, "Verifying Chainguard images and metadata signatures with cosign" (chainguard.dev docs) ✅ | Customers verify any image of the public catalogue with one command: one `--certificate-identity` (a release workflow on `main`) and one `--certificate-oidc-issuer`. A private catalogue has two identities per organisation. No list of digests is published | A vendor approves its own builds by who signed them. Our factory images are verified the same way before they are listed (rule 6) |
| Flux image automation (fluxcd.io, "Automate image updates to Git") ✅ | An `ImageRepository` scans a registry for new tags; an `ImagePolicy` picks one; an `ImageUpdateAutomation` commits the change, and it can "push the image updates to different branch than the one used for checkout" so that a pull request lets a person "manually approve the image updates" | Rule 6: the repository that holds the list reads the registry and proposes the change; the publisher holds no credential for it |
| Helm, `internal/resolver`, `HashReq` (source ✅) | `Chart.lock`'s `digest` is the SHA-256 of the JSON of the required and the locked dependency lists ("generates a hash of the dependencies"). The chart archive's bytes are not in it | The reason a `chart` entry pins the archive's SHA-256 |
| GitHub, "Allowing access to components in a private repository" (docs.github.com) ✅ | A private repository's Actions setting "Access" lets workflows in other private repositories of the same organisation use its actions and reusable workflows | A candidate for the read credential that needs no secret. ⚠️ Not tried: whether a file beside the action (the list) is on the caller's runner. Verify: one composite action that prints a file of its own repository, called from another private repository |
| GitHub, "Making authenticated API requests with a GitHub App in a GitHub Actions workflow" (docs.github.com) ✅ | The app's client ID is a configuration variable, its private key a secret; a step mints a short-lived installation token; the app is installed on "any repositories that you want your workflow to access" | The other candidate. ⚠️ `stakater/actions` has no token-minting action (listed 2026-12-11); one must be added there first (`docs/hardened-actions.md`) |

- **Not read:** how Red Hat decides which images its own products may ship (its product pipelines are not public). ⚠️ No claim is made about it.
- **Not copied:** admission-time enforcement itself. This story decides what the list says; SA-9811 enforces it on a cluster.
- **What we add:** one file that approves third-party artifacts by digest and own artifacts by signer; upstream chart archives and their licences beside the images; a check script that answers for all of them.

## 27. UBI packages from a lockfile, installed offline (added 2026-12-12, story U.1, ADR-003 decision 15)

| Source | What it says | What we copy |
|---|---|---|
| Konflux, "Prefetching dependencies", section "Enabling prefetch builds for `rpm`" (konflux-ci.dev/docs/building/prefetching-dependencies/) ✅ read 2026-12-12 | Commit an `rpms.in.yaml`; resolve it with `rpm-lockfile-prototype --image $BASE_IMAGE rpms.in.yaml` into `rpms.lock.yaml`; the lockfile omits RPMs already installed in the base image; Hermeto fetches the locked RPMs so the build installs them without the network | The two files, their names, and resolving against the runtime base by `--image` |
| `konflux-ci/rpm-lockfile-prototype` v0.31.0 (commit `f00029d3`, README, `Containerfile`, `pyproject.toml`) ✅ read 2026-12-12 | `rpms.in.yaml` keys (`contentOrigin.repos`, `packages`, `arches`); copies the base image's rpmdb and resolves against it with DNF; no published image: its `Containerfile` installs `python3-dnf`, `skopeo`, `rpm`, git and the tool with pip on Fedora | The tool, at a pinned tag and commit, and its own recipe, on UBI 9 instead of Fedora, with Red Hat's RPMs for its Python dependencies |
| Hermeto, "RPM" (hermetoproject.github.io/hermeto/latest/rpm/) ✅ read 2026-12-12 | Lockfile format v1 (`lockfileVendor: redhat`, `arches[].packages[]` with `url`, `repoid`, `checksum`, `size`); `fetch-deps` checks checksums and sizes; `inject-files` runs `createrepo_c` and writes `repos.d/hermeto.repo` with `file://` URLs; the build points DNF at those repositories with the network off; "the RPM backend is best-effort" | All of it; the build reads the repositories through `--setopt=reposdir` instead of mounting over `/etc/yum.repos.d`, because `docker build` has no volumes |
| Red Hat Jira tickets on Konflux builds (issues.redhat.com, found by search 2026-12-12) ⚠️ not read in full | The RPM lockfile must be updated every time a parent image is updated | Rule 27: the lock records the base it was resolved against, and a base bump fails until it is regenerated |

**Tried 2026-12-12:** the generator ran in `ubi9/ubi` and locked `jq` with its dependency `oniguruma` against `ubi9/ubi-minimal`; our pinned Hermeto prefetched them; `microdnf` installed both with `--network=none` and `gpgcheck = 1`.

**What we add:** a check that every locked package comes from UBI's repositories of the base's major version, with a checksum; the lock's header names its base, so a stale lock fails `make verify`; the base-bump fix relocks.

## 28. Packaging an upstream that has no release (read 2026-12-13, story A.4, ADR-002 rev 16)
Every major distribution packages projects that never tag, or stopped tagging, and names the build after the commit and its date. We copy Go's form, because the images it is first used for are Go programs and because Go also defines the checks.

| Source | What it does | What we copy |
|---|---|---|
| Go Modules Reference, "Pseudo-versions" (go.dev/ref/mod) ✅ 2026-12-13 | `vX.0.0-yyyymmddhhmmss-abcdefabcdef` "when there is no known base version"; the timestamp is "the UTC time the revision was created. In Git, this is the commit time, not the author time"; the identifier is "a 12-character prefix of the commit hash". The go command checks that "the timestamp must match the revision's timestamp" and that "the revision must be an ancestor of one of the module repository's branches or tags. This prevents attackers from referring to unapproved changes or pull requests" | The form, `v0.0.0-<time>-<12>`, derived from the commit and never chosen; both checks, in `fetch-source.sh` (we require the default branch, which is stricter than "one of the branches") |
| Debian, `dh-make-golang` (`version.go`, github.com/Debian/dh-make-golang) ✅ 2026-12-13; Debian Policy §5.6.12, "Version" ✅ 2026-12-13 | A package of an untagged upstream gets `0.0~git<yyyymmdd>.<short hash>`, from the committer date in UTC; with a release before it, `<release>+git…`. Policy: "a tilde sorts before anything", so the snapshot sorts before any real release | The same three facts (no release, the commit's date in UTC, the commit); and that a later real release must sort after the snapshot, which a Go pseudo-version also does |
| Fedora Packaging Guidelines, "Versioning", snapshots ⚠️ from memory: the page refused an automated fetch on 2026-12-13 | A snapshot of an upstream with no release is `0^<yyyymmdd>git<short hash>`; the caret sorts after the base version and before the next one | Corroboration only. Verify by reading the page in a browser |
| Alpine, APKBUILD reference, `pkgver` suffixes ⚠️ from memory: the wiki answered 403 to an automated fetch on 2026-12-13 | `_git<yyyymmdd>` as a version suffix, for example `0_git20231211` | Corroboration only. Verify the same way |

**Revision 25 (2026-12-21, stories R.1 and R.2):** the form moves to `v<base>_git<YYYYMMDD>[_<n>].<hash7>`, taking the base (an ancestor release) from Go and Nixpkgs, `_git` from Alpine and Chainguard's image of envoyproxy/ratelimit, the UTC date from Go, the same-day sequence number from Debian, and the short hash from Debian and Fedora. The sources, read on 2026-12-21, and what each gives, are in `docs/planning/r2-readable-versions-and-changes.md`, "Prior art 1". **What we add:** the sequence number is derived (that day's commits among the commit's ancestors) and follows `_`, because Debian's `.` does not sort after the day's first pin; no base is `0.0.0`, because `0` sorts after a later `0.1.0`.

- **What we add:** the admission exception itself. Distributions package whatever their maintainers choose and have no "maintained" rule to except. The exception's fields (reason, owner, decided, review) are copied from our own waivers (`test.functionalWaiver`, VEX `x-stakater-expires`), with the window of rule 1(c), 6 months.
## 31. Java (Maven), aligned to Red Hat's from-source builds (added 2026-12-13, story L.3, ADR-003 decision 18)

| Source | What it says or does | What we copy |
|---|---|---|
| Red Hat's public Maven repository, `https://maven.repository.redhat.com/ga` ✅ read 2026-12-13 (no login) | `org.keycloak:keycloak-parent:26.6.9.redhat-00002` (lastUpdated 2026-12-07) and the other module POMs and `-sources.jar`s of Red Hat's build; `com.redhat.quarkus.platform:quarkus-bom:3.33.4.SP3-redhat-00001` (2,283 managed artifacts, 1,274 Red Hat builds) | The dependency versions Red Hat built, as a generated patch (`scripts/maven-align.sh`); never `keycloak-quarkus-dist` or any `keycloak-*` jar |
| Keycloak tag `26.6.9-redhat2` (`e5e003e1`) against Red Hat's `keycloak-services-26.6.9.redhat-00002-sources.jar` ✅ compared 2026-12-13 | 1,512 of 1,513 `.java` files identical; the other is annotation-processor output | The tag we build |
| release-engineering/pom-manipulation-ext (PME), main at 2026-12-09, Apache-2.0 ✅ read 2026-12-13 | Red Hat's alignment tool: rewrites versions, adds managed entries, can align against a published BOM (`-DdependencyManagement=G:A:V`, `DependencyState.java:115`) | What an alignment is made of (versions, the BOM, added managed entries). We do not run PME; our generator takes its output from Red Hat's published POM |
| chains-project/maven-lockfile v5.19.2 (commit `7ae3711f`), README and `RemoteChecksumCalculator.java` ✅ read 2026-12-13 | One `lockfile.json` per module; `-Dreduced=false` for tools that prefetch; an empty `resolved` when no repository answers | The generator and its flags; we refuse empty URLs instead of editing them |
| Hermeto 0.64.0 `x-maven` (experimental), code in our pinned image ✅ read 2026-12-07 | Reads `lockfile.json`, downloads each `resolved` URL with its checksum and the POM beside each jar, writes an offline `settings.xml` | The prefetch |
| Google's public mirror of Maven Central (`maven-central.storage-download.googleapis.com/maven2`) ✅ used 2026-12-16 | Every Central file of Keycloak's lockfiles (871) and the POM beside each jar (1,439 files in all) was there, and all 871 matched the sha256 recorded from Central | The prefetch reads Central's files from it (ADR-003 decision 18 c) |
| Nixpkgs `maven.buildMavenPackage` (`pkgs/by-name/ma/maven/build-maven-package.nix`) ⚠️ from memory, not re-read | Runs the project's own `mvn package` once with the network, keeps the local repository it filled as a fixed-output input, then builds offline from it | `scripts/maven-lockfile.sh` records a build the same way (ADR-003 decision 18 c); ours lists each file with its URL and sha256, so Hermeto can fetch and check them |

**Gap (ADR-002 rule 7):** no public reference builds a Red Hat-aligned Java project offline outside Red Hat's own PNC. ADR-003 decision 18 names it as a risk.

## 29. Sign by digest first, tag last (read 2026-12-13, story P.2k, ADR-002 rev 17)
Read on 2026-12-13, after publish run 48767719087 (2026-12-11) left public release tags whose image Sigstore never signed.

| Source | What it does | What we copy |
|---|---|---|
| OCI distribution spec, "Pushing Manifests" (github.com/opencontainers/distribution-spec, `spec.md`) ✅ | `PUT /v2/<name>/manifests/<reference>`, where the reference "MUST be either a) a digest or b) a tag" | A manifest is pushed by its digest, with no tag (`scripts/push-image.sh`) |
| go-containerregistry `crane` (cmd/crane docs and source) ✅, tried 2026-12-13 | `crane digest --tarball` gives the digest of a saved image; `crane push <tarball> <repo>@sha256:…` writes the manifest by that digest. Tried with the pinned crane against the pinned local registry: the repository then lists no tag, the digest pulls, a second push of the same tarball is "existing manifest", and a second `docker save` of the same image gives the same digest | The push step, and why a re-run of it is a no-op |
| cosign, `internal/ui/warnings.go` and PR sigstore/cosign#2313 (merged 2022-10-14) ✅ | Signing by tag warns "uses a tag, not a digest", because "signing by tag can lead to race conditions … signing images other than those intended"; the README says "always sign images based on their digest" | We already signed by digest; now nothing is tagged until that signature exists |
| Docker, multi-platform builds across runners (docs.docker.com, version of 2025-11-14 in the docker/docs repository) ✅ | Each runner pushes with `push-by-digest=true` ("push image without name"); a later job runs `docker buildx imagetools create -t …` on the digests | Push by digest in one job, tag in a later one |
| Chainguard, `terraform-publisher-apko` and `terraform-provider-oci` (github.com/chainguard-dev) ✅ | `apko_build` pushes to `repo@sha256:…` with no tag; `cosign_sign` and `cosign_attest` act on that digest; `oci_tag` "tags an existing image by digest" in a separate resource. ⚠️ We found no public statement that the tag waits for the signature; Chainguard's production pipeline is private | The same three steps, with the order made explicit |
| Konflux, trust model and `push-to-external-registry` release pipeline (konflux-ci.dev; konflux-ci/release-service-catalog) ✅ | Tekton Chains signs and attests what the build pushed; at release, `verify-conforma` checks those signatures and attestations and "blocks the entire release and publishes nothing" on failure, before `push-snapshot` applies the release tags. The copy at the destination is signed after that push | The gate before the tag. We go further at the destination: the copy at Red Hat's registry is signed before it is tagged there |
| Quay, `endpoints/v2/manifest.py` (github.com/quay/quay) ✅ | A manifest pushed by digest is kept under a hidden temporary tag that expires (`PUSH_TEMP_TAG_EXPIRATION_SEC`, 6 hours by default; 1 hour reported in PROJQUAY-12886), then garbage-collected. Untagged images are not a feature (PROJQUAY-3887, open) | Red Hat's partner registry is on quay.io: there the digest must be tagged within the same job, minutes after the copy. ⚠️ quay.io's actual expiry, and whether `quay.io/redhat-isv-containers` accepts a push by digest at all, are not verified: the first setup A publish shows it |

- **Not read:** Red Hat's certification workflow guide (docs.redhat.com answered 403 on 2026-12-13). ⚠️ Whether a tag in `quay.io/redhat-isv-containers` is visible to customers before Red Hat publishes the image is not confirmed; what we have seen (`docs/red-hat-distribution.md`) is that customers pull from `registry.connect.redhat.com` after the submission.
- **What we add:** the order is checked (`tests/run.sh` reads the workflow), and rehearsed: `scripts/publish-rehearsal.sh` makes signing fail against a local registry, sees no tag, then re-runs with the same digest and tags it.

## 30. PostgreSQL as CloudNativePG's operand, built from source (read 2026-12-15, story D.2)

| Source | What it does | What we copy |
|---|---|---|
| `cloudnative-pg/postgres-containers` at `eddb05cd` (`Dockerfile`, `docker-bake.hcl`) ✅ 2026-12-15 | Debian plus PGDG's `postgresql-<major>` packages; one image per major and flavour (minimal; standard with `locales-all`, pgaudit, pgvector, pg-failover-slots; system with Barman Cloud); `PATH` gets `/usr/lib/postgresql/<major>/bin`; `usermod -u 26 postgres`, `USER 26`; no entrypoint; tags start with the major | One image per major; UID 26; no entrypoint CNPG depends on; pgvector and pgaudit as the "standard" extensions; each major's programs in a directory of its own |
| CloudNativePG, "Container Image Requirements" and `internal/cmd/manager/instance/upgrade/prepare/cmd.go`, at `30cca36d` ✅ 2026-12-13 and 2026-12-15 | The five programs on the `PATH`, locales, optional pgaudit and `du`; the in-place upgrade copies `pg_config`'s `bindir`, `pkglibdir` and `sharedir` from the old image to the volume and runs `pg_upgrade` from the copy | `pg_config` shipped, and those three directories holding PostgreSQL only |
| CentOS Stream 9 `postgresql.spec` (gitlab.com/redhat/centos-stream/rpms/postgresql, branch c9s) and Fedora `postgresql18.spec` (src.fedoraproject.org) ✅ 2026-12-15 | Build from the release tarball (`Source0`, ftp.postgresql.org) with `BuildRequires: bison flex readline-devel` from the distribution's full repositories | That Red Hat itself builds PostgreSQL with Bison and Flex from outside UBI; the library list |
| PGDG's RHEL packages (`pgrpms`, `postgresql-18.spec`) ⚠️ from memory: git.postgresql.org returned nothing to an automated fetch on 2026-12-15 | Prefix `/usr/pgsql-<major>`, `pg_config` in it, majors side by side | The prefix. Verify by reading the spec in a browser |
| PostgreSQL `doc/src/sgml/installation.sgml` and `release-17.sgml` (REL_17_STABLE) ✅ 2026-12-15; `postgresql-18.7.tar.bz2` listed ✅ | "Flex 2.5.35 or later and Bison 2.3 or later are required. Other lex and yacc programs cannot be used"; 17 removed `distprep`; the 18.7 tarball has `gram.y`, `scan.l` and no `gram.c`, `scan.c` | Why Bison and Flex are needed whatever the source |
| flex `INSTALL.md`; bison `README-hacking.md` (GitHub mirrors) ✅ 2026-12-15 | Flex from git needs an existing flex; `tools/bootstrap-flex` downloads a release tarball checked by hash and the release key's signature. Bison from git needs Flex, the latest Autoconf, gperf, help2man, Texinfo, and has bootstrapping issues | Option (a) of D.2's decision copies `bootstrap-flex`: a signed release tarball, pinned by hash |

| Red Hat's sclorg `postgresql-container` (`root/usr/share/container-scripts/postgresql/common.sh`, `generate_passwd_file`) ⚠️ from memory, not re-read 2026-12-15 | Under an arbitrary UID, writes a passwd file and preloads `libnss_wrapper.so`, because `initdb` needs a passwd entry | `nss_wrapper-libs` in the image; the per-image test pods do the same |

- **What we add:** a relative rpath (`$ORIGIN/../lib`) so the old major's programs run from CNPG's copy in the new image; neither PGDG (majors side by side) nor Debian (system `libpq`) needs one. Tried natively (arm64, UBI 9) on 2026-12-15: the 17 installation copied elsewhere, the original removed, `pg_upgrade` from 18 with the copy as the old bindir, data and pgvector intact.

## 32. Redis charts and what they lack (read 2026-12-23, story C.3, ADR-012 rev 6)

A survey of every Redis chart with more than a handful of users, read from each chart's own source (a shallow clone of its default branch), its issues (ranked by reactions and comments), Artifact Hub and Docker Hub, all on 2026-12-23; counts are as returned that day. ✅ read; ⚠️ inferred or not verified. **No chart was installed**: every behaviour claim below comes from source, issues and documents, not from a run, and no comparison with another chart is published until that chart has been installed (C.3's plan, "Out of scope"). Redis Ltd publishes no chart for Redis Open Source, only the Redis Enterprise operator's ⚠️ (Artifact Hub and a web search; confirm on github.com/redis). It is the "pay Redis Ltd" option, in trial mode without a licence key, and not a chart to wrap.

| Source | What it does | What we copy | What we avoid (the shortcoming the chart answers, C.3 R1 to R16) |
|---|---|---|---|
| [bitnami/redis](https://github.com/bitnami/charts/tree/main/bitnami/redis) (Apache-2.0; 507 Artifact Hub stars; source 23.1.3, published 28.3.20) ✅ | Standalone or replication, Sentinel as a sidecar in each Redis pod; Cluster in a separate chart, `redis-cluster`. Auth on with `existingSecret` and ACL users; client and replication TLS; NetworkPolicy on; OpenShift UID stripping only when `security.openshift.io/v1` is visible at render ([_compatibility.tpl](https://github.com/bitnami/charts/blob/main/bitnami/common/templates/_compatibility.tpl)); a `kubectl` image and pod-patch RBAC label the master | The feature breadth and its secure defaults (auth on, `existingSecret`, ACL, NetworkPolicy on). Its **deleted** tests as the model for ours: goss (a key set on the master read on every replica; `ROLE`; disabled commands; the UID is not the default) and Ginkgo (write, `rollout restart`, the key survives) at [.vib/redis e7fd69ab](https://github.com/bitnami/charts/tree/e7fd69ab/.vib/redis) | Free tier `tag: latest`, `digest: ""` since 2025-08-28 ([#35164](https://github.com/bitnami/charts/issues/35164)); tests removed on 2025-10-01 ([#36275](https://github.com/bitnami/charts/pull/36275), [#36274](https://github.com/bitnami/charts/pull/36274)); ⚠️ no public source found for the published 24.x to 28.x charts; old versions pruned from the index ([#10539](https://github.com/bitnami/charts/issues/10539), 237 reactions); `redis-cluster` image with no tags. Sentinel sidecar, IP identity and shell bootstrap: [#3700](https://github.com/bitnami/charts/issues/3700) stale IP, [#5347](https://github.com/bitnami/charts/issues/5347) every pod master at install, [#6165](https://github.com/bitnami/charts/issues/6165) no new master, [#9689](https://github.com/bitnami/charts/issues/9689) TILT, [#7283](https://github.com/bitnami/charts/issues/7283) crash loop after eviction, [#5181](https://github.com/bitnami/charts/issues/5181) no recovery after every node reboots; Cluster that never forms ([#12901](https://github.com/bitnami/charts/issues/12901), 74 comments); Sentinel with ACL gives probes NOAUTH ([#36237](https://github.com/bitnami/charts/issues/36237), closed not planned); clients cannot find the master ([#4082](https://github.com/bitnami/charts/issues/4082), 66 comments); UID detection that fails under `helm template` |
| [dandydev/redis-ha](https://github.com/DandyDeveloper/charts/tree/master/charts/redis-ha) (Apache-2.0; 4.53.0; embedded in Argo CD's HA install) ✅ | One StatefulSet with Redis and Sentinel in each pod, optional HAProxy that health-checks for the master; no Cluster; `ct lint` and `ct install` on kind 1.31 and 1.34 ([test.yaml](https://github.com/DandyDeveloper/charts/blob/master/.github/workflows/test.yaml)) | HAProxy in front of Sentinel so plain clients reach the master (C.3 step 9); `ct install` on more than one Kubernetes version | Auth off by default; no `readOnlyRootFilesystem`; fixed UID 1000; tags, no digest field; a split-brain "fix" sidecar that exists because split brain happened ([#283](https://github.com/DandyDeveloper/charts/issues/283), [#121](https://github.com/DandyDeveloper/charts/issues/121)); Sentinel 100 % CPU after a rolling update ([#389](https://github.com/DandyDeveloper/charts/issues/389)); a replica that never returns after resilience testing ([#399](https://github.com/DandyDeveloper/charts/issues/399)); a Service that sends clients to read-only replicas ([#57](https://github.com/DandyDeveloper/charts/issues/57)); `helm test` runs only `INFO`; one maintainer (105 of the commits, the next contributor 5) |
| [OT-CONTAINER-KIT/redis-operator](https://github.com/OT-CONTAINER-KIT/redis-operator) (Apache-2.0; v0.28.1) ✅ | An operator: CRDs per topology and a cluster-scoped controller; Chainsaw e2e suites on kind ([tests/e2e-chainsaw/v1beta2](https://github.com/OT-CONTAINER-KIT/redis-operator/tree/main/tests/e2e-chainsaw/v1beta2)); Grafana [dashboards](https://github.com/OT-CONTAINER-KIT/redis-operator/tree/main/dashboards) | The best open-source **scenario list**: setup per topology, ACL user, Sentinel TLS, Sentinel read-only root, Cluster restart, an unreadable `nodes.conf`, scaling, version compatibility; dashboards. Not Chainsaw itself, which ADR-010 declined | Failover leaving no master ([#1403](https://github.com/OT-CONTAINER-KIT/redis-operator/issues/1403)); the new master not labelled while the old one is stuck Terminating ([#1544](https://github.com/OT-CONTAINER-KIT/redis-operator/issues/1544)); images lagging a CVSS 10 fix ([#1556](https://github.com/OT-CONTAINER-KIT/redis-operator/issues/1556)); backup requested since 2024 ([#1017](https://github.com/OT-CONTAINER-KIT/redis-operator/issues/1017)); fixed UID 1000; CRDs a tenant may not be allowed to install (ADR-012 rule 39) |
| [valkey-io/valkey-helm](https://github.com/valkey-io/valkey-helm) (BSD-3-Clause; 1.1.1; wrapped by story C.2) ✅ | Standalone or primary/replica, Sentinel as its own StatefulSet, optional HAProxy; no Cluster; helm-unittest, `helm lint` and `helm template` against several Kubernetes versions; no install in CI ([workflows](https://github.com/valkey-io/valkey-helm/tree/main/.github/workflows)) | `values.schema.json`; `fail` on bad combinations (it refuses replication without persistence: the nearest reference for C.3's R8); **helm-unittest at scale (493 cases in 20 suites)**; `helm template` per Kubernetes version; `UPGRADE.md` per major | Auth off by default; fixed UID 1000; no digest field; no install on any cluster in CI; Valkey's commands, not Redis's |
| [CloudPirates redis](https://github.com/CloudPirates-io/helm-charts/tree/main/charts/redis) (Apache-2.0; 0.42.11) ✅ | Standalone, replication, Sentinel and Cluster in one chart; installs each changed chart on kind ([pull-request.yaml](https://github.com/CloudPirates-io/helm-charts/blob/main/.github/workflows/pull-request.yaml)) | **Images by digest by default** (the only chart studied that does it); all four topologies in one chart; install scenarios in `ci/` with a check per scenario; an `openshift_test.yaml` unit suite | A fully stopped Cluster never comes up again ([#1924](https://github.com/CloudPirates-io/helm-charts/issues/1924), open: `nodes.conf` holds pod IPs); TLS readiness and master discovery bugs ([#876](https://github.com/CloudPirates-io/helm-charts/issues/876), [#1115](https://github.com/CloudPirates-io/helm-charts/issues/1115)); busybox and `kubectl` images; fixed UID 999; no failover, chaos or upgrade tests; 0.x, one human contributor |
| [groundhog2k redis](https://github.com/groundhog2k/helm-charts/tree/master/charts/redis) (MIT; 2.5.6) ✅ | Standalone, or Sentinel in `haMode`; `ct lint` only ([verify.yml](https://github.com/groundhog2k/helm-charts/blob/master/.github/workflows/verify.yml)) | — | No auth values at all ⚠️ (read from `values.yaml`, not rendered); fixed UID 999; no digest field; no install test; one maintainer |
| [spotahome/redis-operator](https://github.com/spotahome/redis-operator) (Apache-2.0) ✅ | Archived; last push 2024-07-01, tested against Kubernetes 1.25 to 1.27 and Redis 6 | — | Not maintained; its users are looking for a replacement |
| Chainguard's `redis` and `redis-cluster` charts ([directory](https://images.chainguard.dev/directory/chart/redis/overview)); Docker Hardened Images' `oci://dhi.io/redis-chart` ([guide](https://hub.docker.com/hardened-images/catalog/dhi/redis-chart/guides)) (commercial) | Hardened images inside a chart, sold by registry access | The market this chart is sold into | ⚠️ Both look derived from Bitnami's chart (resource names, `kubectl` and `os-shell` images); neither page says. Verify by pulling each chart before any comparison is published |

**For the tests** (C.3's test pyramid):

| Source | What it does | What we copy |
|---|---|---|
| Redis's own documents: [Sentinel](https://redis.io/docs/latest/operate/oss_and_stack/management/sentinel/), [replication](https://redis.io/docs/latest/operate/oss_and_stack/management/replication/), redis.conf of 8.12.2 ✅ | Sentinel needs at least three instances in independent failure domains; hostnames through `resolve-hostnames` and `announce-hostnames` (since 6.2); Sentinel "does not guarantee that acknowledged writes are retained during failures"; a master with persistence off that restarts empties every replica; `cluster-announce-hostname` and `cluster-preferred-endpoint-type` | Sentinel as its own StatefulSet of three, spread across nodes; hostnames everywhere; Cluster by hostname; the render-time refusal of persistence off with replicas, quoting Redis's own warning; the lost-write bound stated in the README |
| Jepsen: [Redis, 2013](https://aphyr.com/posts/283-call-me-maybe-redis); [Redis-Raft, 2020](https://jepsen.io/analyses/redis-raft-1b3fbf6) ✅ | Measures acknowledged writes lost under partition | The writer that logs each acknowledged write and the checker that reads them back; the checker is tested on a log with a missing write first |
| CloudNativePG's [e2e suite](https://github.com/cloudnative-pg/cloudnative-pg/tree/main/tests/e2e); Redis's own [tests/sentinel](https://github.com/redis/redis/blob/unstable/tests/sentinel) ✅ | A data store's failover tests on kind; Redis's Sentinel failover cases | The shape of the nightly failover suite (Go, `sigs.k8s.io/e2e-framework`, as `tests/e2e` already is) |
| [helm-unittest](https://github.com/helm-unittest/helm-unittest), [kubeconform](https://github.com/yannh/kubeconform), `promtool test rules`, `redis-benchmark` ✅ | Template unit tests; schema validation of rendered objects per Kubernetes version; alert-rule tests; a throughput smoke | Each pinned by digest in `tools.env` when the step that uses it lands |

**Where we go further (do not copy down):** none of the seven charts tests failover, durability, upgrade or OpenShift in public CI; none ships non-empty alert rules by default; none has backup and restore. C.3's plan traces each of its requirements R1 to R16 to one of the shortcomings above.

## 33. One directory per package, and no hand-kept list (read 2026-12-24, story DX.6, SA-10697)

Read with the GitHub API on 2026-12-24 (default branches; the repositories' own READMEs and top-level listings). ✅ read; ⚠️ not checked.

| Source | What it does | What we copy |
|---|---|---|
| [Homebrew/homebrew-core](https://github.com/Homebrew/homebrew-core) ✅ | One file per formula, under `Formula/<first letter>/`. Its README lists no formula: it says how to install them and links elsewhere | The README lists no image (DX.6 step 1); each image is `images/<name>/` |
| [Homebrew/formulae.brew.sh](https://github.com/Homebrew/formulae.brew.sh) ✅ (README) | The package browser for homebrew-core and homebrew-cask, and its JSON API; its README says a GitHub Action run periodically "pulls changes from each tap and deploys the site to GitHub Pages". ⚠️ The workflow itself (`tests.yml`) was not read | The catalogue site (story S.1) is the list, generated from the repository, not written by hand |
| [chainguard-images/images](https://github.com/chainguard-images/images) ✅ | `images/<name>/` per image (`locked_config.json`, `metadata.yaml`, its own `README.md`, tests); the repository README lists no image and sends readers to the catalogue at images.chainguard.dev. It does keep hand-kept files at the top level for withdrawn and reinstated images (`withdrawn-images.txt`, `reinstated-images.txt`). ⚠️ How images.chainguard.dev is generated, and from what, was not checked: it is not in this repository | The same split: per-image directory, README without a list, the catalogue elsewhere |

Both hold as the DX.6 plan described them, except that how Chainguard's catalogue is built is not visible from its repository.

## 34. Caches between CI jobs that a pull request cannot poison (read 2026-12-25, story DX.7, SA-10753)

✅ read on 2026-12-25; ⚠️ not re-read.

| Source | What it does | What we copy |
|---|---|---|
| GitHub, [dependency caching reference](https://docs.github.com/en/actions/reference/workflows-and-actions/dependency-caching) ✅ | A run restores caches of its own branch, the base branch and the default branch; a pull request's cache is saved under its merge ref and "cannot be restored by the base branch or other pull requests targeting that base branch"; 10 GB per repository, unused entries removed after 7 days | The rule: `main` writes what others read, a pull request writes only for itself. Not the action (only `stakater/actions` may be used, and it has none) |
| CNCF Distribution, [registry as a pull-through cache](https://distribution.github.io/distribution/recipes/mirror/) ✅ | `proxy.remoteurl`; one upstream per instance; the Docker daemon's `registry-mirrors` covers Docker Hub only, other registries are addressed explicitly; a mirror given a login serves that login's private images | One cache per upstream registry, no login, and our images pulled by digest so the client checks what the cache returns (DX.7 step 2) |
| trivy, [air-gapped environments](https://trivy.dev/latest/docs/advanced/air-gap/) ✅ | The vulnerability database is an OCI image in public registries (`mirror.gcr.io`, `ghcr.io`); host it in a registry of one's own | The databases as one OCI image of ours, read by digest (DX.7 step 1) |
| This repository, `scripts/site-data.sh` ✅ | Loads grype's database once, then scans with `GRYPE_DB_AUTO_UPDATE=false` | The same for every scan |
| Konflux ⚠️ | Hermetic builds with no build cache; later tasks read the prefetch and the image as OCI artifacts by digest | Nothing new: our builds stay cache-free (SA-10765) |

**Not found:** a reference that publishes both scanners' databases as one
signed OCI artifact from a single scheduled job, read by digest by every
other job. It is trivy's "host it yourself" applied to both; listed under
Gaps.
## 35. Python applications built from sdists (read 2026-12-25, story Y.1, SA-10623, ADR-003 decision 19)

✅ read on 2026-12-25; ⚠️ not re-read.

| Source | What it does | What we copy |
|---|---|---|
| Hermeto 0.64.0, `docs/pip.md` and `hermeto/core/package_managers/python/pip/` (the version `tools.env` `HERMETO_IMAGE` is built from) ✅ | Only sdists by default ("No Binaries (default) ... source-only mode"); a fully resolved `requirements-build.txt` for offline builds; Rust sdists' crates through its cargo backend; a stale `Cargo.lock` refused unless `--mode permissive`; hashes required only with `--require-hashes` or a `--hash`; an https URL with one hash for a package with no sdist; `generate-env` sets `PIP_FIND_LINKS` and `PIP_NO_INDEX` | One `pip` entry with both files, no `binary` filter; the https archive for an unusable sdist; hashes made our own rule (`pip-req-check.sh`), since Hermeto alone would accept a file without them |
| Konflux, [prefetching pip dependencies](https://konflux-ci.dev/docs/building/prefetching-dependencies/) ✅ | Requirements files are the lockfiles, every transitive dependency pinned; only sdists by default, "pip builds every dependency from source"; `pybuild-deps` for `requirements-build.txt` | The same files and the same generator |
| pip-tools, `pip-compile --generate-hashes` ✅ | Resolves and hashes a requirements file; upstream's barman-cloud sidecar lock was written with it (its header, plugin-barman-cloud v0.16.0) | `pip-lock.sh` runs it for a lock of our own |
| This repository, `scripts/rpm-lock.sh` and `rpm-lock.yaml` (ADR-003 decision 15, story U.2) ✅ | A pinned generator, networked, never in a build; a header naming what it resolved against; a manual workflow with guards | `pip-lock.sh` and `pip-lock.yaml` copy their shape; the guard is shared (`lock-guard.sh`) |

**Not found:** a public reference that builds a Python application
hermetically on UBI with every package from sdist, Rust extensions
included (Red Hat builds `python3-cryptography` from source as an RPM, the
nearest). The plan's step 0 is the evidence so far; listed under Gaps.

## 36. A downstream change to an upstream script (read 2026-12-25, story B.1, ADR-002 rev 26)

| Source | What it gives | What we copy |
|---|---|---|
| Debian DEP-3, "Patch Tagging Guidelines" (dep-team.pages.debian.net/deps/dep3/, State: ACCEPTED, 2009-11-26; page last edited 2025-11-29) ✅ read 2026-12-25 | The header starts on the patch's first non-empty line and ends at the first empty line. `Description` (or `Subject`) is the only field always required; `Origin` is required unless `Author` (or `From`) is present; `Forwarded`, `Bug`, `Bug-<Vendor>`, `Last-Update`, `Applied-Upstream` are optional. `Forwarded: no` means not sent upstream yet, `not-needed` means vendor-specific and never to be sent, any other value (ideally a URL) means sent | The header of every `kind: script` patch, checked by rule 41, stricter than DEP-3: `Description`, `Author` or `Origin`, `Forwarded` required and never `not-needed` (ADR-002 rule 2 requires the offer upstream), and `Bug-Stakater`, the ticket that drops it (as §16 does for a patched tool) |
| Fedora packaging guidelines, "Patch Upstream Status" ⚠️ (known, not re-read: the page refused an automated read on 2026-12-25, as on 2026-12-04, §16) | Each patch in a spec file carries a comment with its upstream status; upstream first | The rule that every downstream patch is offered upstream, here enforced (`offer`, `Forwarded`) rather than asked for. Verify by reading the page in a browser |

**What we add:** a distribution patches whatever its maintainers decide; we allow a behaviour patch only to files that are not compiled, named one by one, by a recorded decision of the owner, and the build refuses any other file (`scripts/fetch-source.sh`). ⚠️ No reference limits downstream patches by file type this way: the denylist of compiled sources is our own, listed under Gaps.

## 37. Erlang/OTP, Elixir and RabbitMQ from source (read 2026-12-25, story L.4, ADR-003 decision 20, ADR-008 rev 6)

| Source | What it gives | What we copy |
|---|---|---|
| RabbitMQ's own packaging at v4.4.2: `rabbitmq-server-4.4.2-1.el8.src.rpm` (`rabbitmq-server.spec`) and `rabbitmq-server_4.4.2-1.debian.tar.xz` (`debian/rules`, `debian/control`) ✅ read 2026-12-25 | Both build from the release's signed source archive with `env -u DEPS_DIR make dist`, then `make install install-bin`; `BuildRequires: erlang, elixir, zip, rsync`; Debian lists the OTP applications needed (eunit among them), OTP `>= 27`, `< 30` | The archive as the input; the commands; the install layout; OTP 27–29 |
| RabbitMQ's `deps/rabbitmq_cli/mix.exs` at v4.4.2 ✅ 2026-12-25 | "the source archive must be self-contained and RabbitMQ must be buildable offline"; the CLI's dependencies are `path:` dependencies; `elixir: ">= 1.17.0 and < 1.21.0"` | That the archive is meant for offline builds (confirmed by step 0's offline build); Elixir 1.20.x |
| Fedora `rpms/rabbitmq-server` and `rpms/erlang` (src.fedoraproject.org, rawhide) ✅ 2026-12-25 | RabbitMQ from the same archive, built offline in Koji; Erlang from the `OTP-<version>` tag's tree with the system zlib (`--enable-shared-zlib`) and the committed bootstrap compiler | Erlang from the tag's tree; zlib from UBI; the bootstrap compiler used, not shipped |
| Docker's official image, `docker-library/rabbitmq` `4.4/ubuntu/Dockerfile` ✅ 2026-12-25 | OTP built from source with `--enable-jit`, `--disable-hipe` and a `--without-` list (ssh, wx, odbc, ...); `src`, `include` and `examples` removed; a `crypto:supports()` and `ssl:versions()` check | The configure set, except eunit, which RabbitMQ's build needs; the crypto check. Not its prebuilt RabbitMQ |
| Erlang/OTP `OTP-29.2.1` tree ✅ 2026-12-25 | `vendor.info` files (SPDX fields, purl) for the code it vendors; a committed `configure`; 262 committed `bootstrap/` beams | `vendor.info` as an input of the compiled-in sources list (ADR-008 rev 6) |
| erlang.mk (the copy in the v4.4.2 archive, `erlang.mk` and its autopatch rules) ✅ 2026-12-25 | How a bundled dependency is changed: `ebin/` removed, `.app.src` rewritten, a `Makefile` generated for a rebar package, the `include` line and a `mix.exs` line rewritten (erlang.mk:2360) | The list of differences `check-source-dist.sh` allows, each by name |

**What we add:** distributions trust the archive's signature alone. We also check every file of it against the pinned commit, each bundled Hex package against repo.hex.pm at the sha256 the archive's own `lock.mk` records, and each git dependency against its commit (`scripts/check-source-dist.sh`). ⚠️ No reference does this; it is listed under Gaps.

## 38. Gradle builds offline, from a record of one build (read 2026-12-26, story L.5, SA-10931, ADR-003 decision 21)

✅ read on 2026-12-26; ⚠️ not re-read.

| Source | What it does | What we copy |
|---|---|---|
| Gradle user manual 9.9.4, "Securing dependencies" (`docs.gradle.org/9.9.4/userguide/securing_dependencies.html`, where `dependency_verification.html` redirects) ✅ | `--write-verification-metadata sha256` "scans all the dependencies", computes each one's SHA-256 and writes `gradle/verification-metadata.xml`; with `<verify-metadata>true</verify-metadata>` Gradle then verifies every artifact and metadata file it resolves against it; `--dry-run` writes a preview without running tasks | The recording runs the real tasks with `--write-verification-metadata sha256`; each build's file goes with the lockfile and into the source before the offline build, so Gradle itself refuses any file not recorded. Not `--dry-run`: files resolved only while tasks run would be missed (the lesson of L.3's 214 files) |
| Gradle user manual 9.9.4, "Initialization scripts", the enterprise repository example (`init_scripts.html`) ✅ | An init script that, in `allprojects { repositories { all { ... remove repo } } }`, removes every repository not pointing at the enterprise URL and adds that one | `scripts/gradle-init.gradle`: the same `all { remove }`, applied also to `pluginManagement`, settings-level `dependencyResolutionManagement` and every `buildscript`, with the image's listed repositories instead of one URL; a local `file:` repository (mavenLocal) kept |
| gradle/gradle#37729, "Expose API to get provenance metadata for downloaded dependencies" (open, opened 2026-04-28) ✅ | Gradle's lock and verification files do not record the repository a file came from | Why the recorder names each URL itself: the first listed repository whose published `.sha1` equals the file's SHA-1 (or whose file has the same sha256) |
| Hermeto, hermetoproject/hermeto#1561 "Gradle Package Manager" (open, opened 2026-05-12) and Hermeto 0.64.0's fetchers (the `tools.env` `HERMETO_IMAGE`: bundler, cargo, generic, gomod, javascript, maven, python, rpm) ✅ | No Gradle fetcher; the issue proposes guessing the repository from the build's `repositories` configuration, because of #37729 | Not waited for: the record uses Hermeto's `x-maven` (decision 18 c), which lays out any file by group, artifact, version and the URL's file name, checks its sha256, and lists it in the SBOM as `pkg:maven` (its source, `hermeto/core/package_managers/maven/main.py` and `models.py`) |
| Konflux documentation, prefetching dependencies ⚠️ no Gradle page found | Konflux's prefetch is Hermeto's, so it has no Gradle support either (follows from #1561) | Nothing |
| Nixpkgs, Gradle setup hook README (`pkgs/development/tools/build-managers/gradle/README.md`, master) ✅ | Runs the Gradle build with the network once and records every file it fetched (with `mitm-cache`, an intercepting proxy), because "Gradle doesn't offer a way to export the list of dependency URLs and hashes"; warns that snapshots are "horrible for reproducibility"; then builds offline from the record | The same idea: record one networked build, build offline from the record; refuse SNAPSHOTs. Not the proxy: it needs TLS interception with a CA the JVM trusts, one more tool to pin; Gradle's own cache already holds every downloaded file under its SHA-1 |
| Debian, `java-team/gradle-debian-helper` (salsa.debian.org, master: `gradle.pm`, `DebianHelperPlugin.java`) ✅ | Runs `gradle --offline --no-daemon --console plain --gradle-user-home .gradle`; its plugin adds the local repository `file:/usr/share/maven-repo/` first to every project, every `buildscript` and `pluginManagement` | `--offline`, `--no-daemon`, `--console=plain`, a Gradle user home of the build's own, one local Maven-layout repository for projects, build scripts and plugins: Hermeto's `deps/maven` |
| Fedora, `rpms/gradle` (src.fedoraproject.org, `dead.package` on rawhide) ✅ | Gradle was retired from Fedora: "out of date, broken, fails to build, basically unmaintainable" | Nothing: Fedora no longer packages Gradle |
| Gradle distributions, `services.gradle.org/distributions/` ✅ | Each `gradle-<v>-bin.zip` has a `.sha256` and an OpenPGP `.asc`. 9.2.0: sha256 `df67a32e…5444` (the downloaded file's too); signed 2025-12-04 by `1BD97A6A154E7810EE0BC832E2F38302C8075E3D` (Gradle Inc.), a key revoked on 2026-08-08 with reason 0x01, "superseded"; `gpgv` still reports VALIDSIG (with status REVKEYSIG). 9.9.4 (current) is signed by subkey `51FBF517CE6D6B80` of `EA96F38569C044AAEF7FCF732887F479B0B9771A` (Gradle Inc., created 2026-08-14) | Gradle as a decision 16 build tool: the zip and its signature in `artifacts.lock.yaml` by sha256, the key committed, `gpgv` in the build. The revoked key's signatures are trusted as made before its revocation, which says "superseded", not "compromised" |
| This repository, `scripts/maven-lockfile.sh` and `maven-lockfile.yaml` (story L.3, ADR-003 decision 18 c) ✅ | A manual workflow on linux/amd64 records one networked build, lists every downloaded file with URL and sha256 in x-maven's `lockfile.json`, refuses an unknown repository, and pushes the record as one OCI image pinned by digest | `gradle-lockfile.sh` and `gradle-lockfile.yaml` copy its shape, its pack and push, and its `check` |

**Not found:** a public reference that records a Gradle build's downloads
from Gradle's own cache and replays them through Hermeto. Nixpkgs records
the same set with a proxy; ours is that idea with Gradle's cache instead.
Listed under Gaps.

## 39. Ephemeral build runners on Kubernetes, for a public repository (read 2026-12-24, story DX.5 step 3, ADR-007 rev 7)

Read on 2026-12-24. ✅ read; ⚠️ not checked.

| Source | What it does | What we copy |
|---|---|---|
| GitHub, Actions Runner Controller: `gha-runner-scale-set` chart 0.15.1, its `values.yaml` ✅ | A runner scale set: `githubConfigUrl` (a repository, an organisation or an enterprise), `minRunners`, `maxRunners`, and a pod `template`. Its documented Docker-in-Docker template: an init container copying the runner's externals, a privileged `dind` sidecar (`restartPolicy: Always`) serving `/var/run/docker.sock`, the runner with `DOCKER_HOST` and `RUNNER_WAIT_FOR_DOCKER_IN_SECONDS`, `emptyDir` volumes | The pod shape the planning doc asks of the organisation's runner configuration: a privileged Docker sidecar, the runner unprivileged, Docker's storage on `emptyDir` |
| GitHub Docs, "Authenticating ARC to the GitHub API" ✅ | A GitHub App for repository-level runners needs Administration read and write and Metadata read on the repository, and Self-hosted runners read and write on the organisation | Prefer a runner group at the organisation limited to this repository, so the App holds no Administration right on the repository (ADR-007 rev 7) |
| GitHub Docs, "Secure use reference", self-hosted runners ✅ | "Self-hosted runners should almost never be used for public repositories"; just-in-time runners "perform at most one job before being automatically removed"; re-used hardware "can risk exposing information from the environment"; runner groups as boundaries | ADR-007 rev 7 assumes hostile code: one pod per job (ARC's runners are just-in-time), nodes of their own, no RBAC, no secret, publishing elsewhere |
| GitHub, `actions/runner` `images/Dockerfile` ✅ | The runner image ARC uses: .NET runtime-deps on Ubuntu 24.04, sudo, curl, jq, unzip, git, the Docker CLI and buildx, user `runner` (1001) in group `docker` (123) | `tools/build-runner/`: that image by digest, plus what the factory's scripts call on the host (make, gawk, kind, kubectl) |

⚠️ Not checked: Docker-in-Docker and kind inside a pod on OpenShift (CRI-O, cgroup v2, SELinux). The pilot checks it (`docs/planning/dx5-runners-openshift.md`, step 2).

## 40. A copy of upstream's reference image, by digest (read 2026-12-26, story T.4, SA-10785)

✅ read on 2026-12-26; ⚠️ not re-read.

| Source | What it does | What we copy |
|---|---|---|
| Kubernetes, [image promotion](https://github.com/kubernetes-sigs/promo-tools/blob/main/docs/image-promotion.md) (promo-tools, the process behind registry.k8s.io) ✅ | Its manifests list images by `sha256:` digest; it copies with `crane.Copy`, which "forwards the original manifest and layer bytes unchanged, so the digest is preserved"; attestations "about other digests never count" | Copy by digest with crane, so the copy has upstream's digest; a copy is good only for the digest it holds |
| go-containerregistry, [`crane copy`](https://github.com/google/go-containerregistry/blob/main/cmd/crane/doc/crane_copy.md) ✅ | "Efficiently copy a remote image from src to dst while retaining the digest value"; `--platform` defaults to all | `scripts/mirror-upstream.sh`: `crane copy <upstream>@<digest> <mirror>@<digest>`, every platform; the digest checked after the copy |
| AWS, [Amazon ECR Public service quotas](https://docs.aws.amazon.com/AmazonECR/latest/public/public-service-quotas.html) ✅ | "For unauthenticated customers, Amazon ECR Public supports up to 500GB of data per month. This is the max amount of data supported and isn't adjustable"; unauthenticated pulls 1 per second | The cause: GitHub's shared runners share source IPs, so the allowance is used up by others; asking a tag's digest (a HEAD request, no data) still answered in the failed runs, the downloads did not |
| CNCF Distribution, [registry as a pull-through cache](https://distribution.github.io/distribution/recipes/mirror/) (§34) ⚠️ not re-read | A cache that fetches on first pull | Not copied: a cache still reads upstream on a miss, from our shared IP; a copy made once, by hand, does not |
| This repository, `scripts/push-image.sh` and `maven-lockfile.yaml` ✅ | A push by digest with no tag; a manual workflow with `packages: write` that pushes one private package | The workflow `mirror-upstream.yaml`, and no tag on the copy |

**Not found:** a reference that reads a comparison image (not a base or a
dependency) from a mirror and checks its digest against upstream's tag at
each use. It is the promoter's "by digest" applied to a read; small, and
listed under Gaps.

## 41. One organisation, images and charts side by side (read 2026-12-29, story DS.6, ADR-013)

✅ read in the registries on 2026-12-29 (`crane manifest`, each media type checked); ⚠️ not re-read.

| Source | What it does | What we copy |
|---|---|---|
| CloudNativePG ✅ | The operator image is `ghcr.io/cloudnative-pg/cloudnative-pg` (an OCI image index), and its Helm chart is `ghcr.io/cloudnative-pg/charts/cloudnative-pg` (config `application/vnd.cncf.helm.config.v1+json`): one organisation, charts in a `charts/` path of their own, and **the same name** for the image and the chart that deploys it | ADR-013 decisions 2 and 3: `hardened/images/<name>` and `hardened/charts/<name>`, a name unique within its kind and the same across kinds on purpose (valkey, redis) |
| Jetstack, cert-manager ✅ | Images `quay.io/jetstack/cert-manager-controller` and its siblings, chart `quay.io/jetstack/charts/cert-manager` (Helm config media type): the same split, charts under `charts/` | The same split |
| This organisation ✅ | Paths three levels deep already exist: `ghcr.io/stakater/registry/images/<name>`, `ghcr.io/stakater/saap-catalog/images/<name>` (named in this repository) | That GHCR holds `hardened/images/<name>`; whether this repository's workflow may create one is DS.6's first check (ADR-013 ⚠️) |
| ADR-002 rule 3 (this repository) | A release tag is never changed or removed | ADR-013 decision 5: `ubi/` is frozen, not moved or copied |

**Not found:** a factory that moved its publishing path while keeping its
old releases where they were and continuing each image's release numbers
across the two addresses (ADR-013 decision 6). Small, and listed under Gaps.

## 42. Harbor in production: high availability and upgrade (read 2026-12-30, story C.4, SA-11101)

✅ read at the source on 2026-12-30 (goharbor/harbor-helm at tag v1.20.0); ⚠️ not re-read.

| Source | What it does | What we copy |
|---|---|---|
| goharbor/harbor-helm, [`docs/High Availability.md`](https://github.com/goharbor/harbor-helm/blob/v1.20.0/docs/High%20Availability.md) ✅ | Most parts are stateless; `portal`, `core`, `jobservice`, `registry` scaled to two or more; a highly available ingress, PostgreSQL and Redis brought by the user ("Harbor does not handle the deployment of HA" of either); images on storage shared across nodes or on object storage, then job logs in the database; external Redis Sentinel (`redis.external.addr` as Sentinels, `sentinelMasterSet`); four databases created by hand | `charts/harbor`'s defaults (C.4 plan, "values"); `charts/harbor-config` brings the HA database (CloudNativePG) and cache (Sentinel) |
| goharbor/harbor-helm, [`docs/Upgrade.md`](https://github.com/goharbor/harbor-helm/blob/v1.20.0/docs/Upgrade.md) ✅ | Back the database up before an upgrade; the schema migrates and cannot be downgraded, so `helm rollback` is not supported; a chart-generated TLS certificate is replaced at upgrade | The nightly upgrade test with data; certificates from `harbor-config`, never generated by the wrapper |
| goharbor/harbor-helm `values.yaml` at v1.20.0 ✅ | Per part: `replicas`, `podDisruptionBudget`, `topologySpreadConstraints`; `metrics.enabled` and an `exporter`; `trivy` as a part; `persistence.imageChartStorage.type` (`filesystem` default) | The values the wrapper sets |
| [goharbor/harbor-helm#1818](https://github.com/goharbor/harbor-helm/pull/1818), [#1819](https://github.com/goharbor/harbor-helm/pull/1819), [#2380](https://github.com/goharbor/harbor-helm/issues/2380), [#2367](https://github.com/goharbor/harbor-helm/pull/2367) ✅ (read 2026-12-31) | #1819 (pod-level security contexts as values) closed 2024-09-09 by maintainer MinerYang: "we don't have any plan to expose this as a configuration anymore. Please kindly use the container-level security contexts"; #1818, the same change, closed for a missing DCO; issue #2380 (OpenShift restricted SCC, hard-coded UID/GID 10000) open since 2026-06-18; #2367 switched the bundled cache to valkey-photon | ADR-012 rule 44's record for Harbor: why no upstream chart passes (rule 10), and why the factory writes `charts/harbor` (C.4, the owner's decision of 2026-12-31); Valkey as the cache |

**Not found:** a published test suite that kills each Harbor part under load
and gates on failed pulls; upstream's own e2e tests run one install. The
nightly suite is ours (listed under Gaps).

## 43. Release tags: a counter per upstream version (read 2026-12-31, story R.3, ADR-014)

✅ read at the source on 2026-12-31 unless marked; ⚠️ where the first-choice page refused an automated read and another primary source was read instead.

| Source | What it does | What we copy |
|---|---|---|
| RPM, [spec file manual](https://rpm.org/docs/4.20.x/manual/spec.html) ✅; Fedora's [`%autorelease`](https://fedora-infra.github.io/rpmautospec-docs/autorelease.html) ✅ | "Release — Package release, used for distinguishing between different builds of the same software version"; `%autorelease`: "when the version changes, the release will be reset to 1". ⚠️ Fedora's Versioning guideline page refused the read (bot protection) | The counter, its start at 1 and its reset on a new upstream version (ADR-014 decisions 1, 2) |
| Debian Policy [5.6.12](https://www.debian.org/doc/debian-policy/ch-controlfields.html) ✅ | `debian_revision`: "the version of the Debian package based on the upstream version"; "conventional to restart the `debian_revision` at `1` each time the `upstream_version` is increased"; written `upstream-N` | The `-` separator and the reset |
| Alpine, [abuild's `APKBUILD(5)`](https://gitlab.alpinelinux.org/alpine/abuild/-/raw/master/APKBUILD.5.scd) ✅ | `pkgrel`: "indicates when a APKBUILD has changed without a corresponding change in version … The first release … is always 0"; packages are `pkgver-rN`. ⚠️ The Alpine wiki's APKBUILD reference refused the read | Considered as `-rN`, not chosen (ADR-014, it orders as text in semver tools) |
| Wolfi, [melange `BUILD-FILE.md`](https://github.com/chainguard-dev/melange/blob/main/docs/BUILD-FILE.md) ✅; Chainguard, [epoch tags](https://www.chainguard.dev/docs/chainguard/containers/concepts/lifecycle-and-eol/versions.md) ✅ and [unique tags](https://www.chainguard.dev/docs/chainguard/containers/reference/unique-tags) ✅ | `epoch`: "Monotonically increasing value … same version of the package, but with changes"; image tags `1.21.3-r2`, then `-r3`; separately, timestamped unique tags `1.2.3-20260218175623` | Confirms the pattern for images, not only packages; `-rN` and stamps considered, not chosen |
| Bitnami / Tanzu Application Catalog, [rolling and immutable tags](https://techdocs.broadcom.com/us/en/vmware-tanzu/application-catalog/tanzu-application-catalog/services/tac-doc/apps-tutorials-understand-rolling-tags-containers-index.html) ✅ | An immutable tag per revision; "The suffix revision number (rXX) is incremented every time Bitnami releases an updated version", "always using revision 0" for a new application version | An immutable tag per rebuild; not their rolling tags (ADR-014, "Not doing") |
| Red Hat: [preflight's required labels](https://github.com/redhat-openshift-ecosystem/openshift-preflight/blob/main/internal/policy/container/has_required_labels.go) ✅; `registry.access.redhat.com/v2/ubi9/ubi-minimal/tags/list` ✅ | Certification requires `version` and `release` labels; UBI is tagged `<version>-<release>` (`9.9-1797957508`) beside floating `9.9` and `latest`. ⚠️ Red Hat's written tagging guidelines refused the read; today's release values are large, timestamp-like numbers, not a small counter | `<version>-<release>` (ADR-002 rule 3 already names it); a small counter, not a stamp |
| OCI [distribution spec](https://github.com/opencontainers/distribution-spec/blob/main/spec.md) ✅ | A tag "MUST match … `[a-zA-Z0-9_][a-zA-Z0-9._-]{0,127}`" | Why `+N` is impossible |
| [Semantic Versioning 2.0.0](https://semver.org/spec/v2.0.0.html) ✅ | A hyphen starts a pre-release, lower than the release; "Identifiers consisting of only digits are compared numerically"; build metadata "MUST be ignored when determining version precedence" | Why `-N` orders numerically in semver tools, why `-rN` would not, and why `+N` cannot order |
| Renovate, [docker versioning](https://docs.renovatebot.com/modules/versioning/docker/) ✅ and [regex versioning](https://docs.renovatebot.com/modules/versioning/regex/) ✅; source of 44.263.3 (`dist/modules/versioning/docker/index.js`, `regex/index.js`) ✅ | Docker versioning "treats the text after the first hyphen as a type of platform/compatibility indicator", and `isCompatible` requires the same suffix and number of parts; regex versioning's `build` (4th) and `revision` (5th) parts | The preset's two regexes (ADR-014 limitation 2) |
| Flux, [ImagePolicy](https://github.com/fluxcd/image-reflector-controller/blob/main/docs/spec/v1/imagepolicies.md) ✅ | `semver` with a `-0` range for pre-releases (`'^1.x-0'`); `numerical`; `filterTags.pattern` and `extract`; `digestReflectionPolicy`, `IfNotPresent` "the safest option to track immutable tags" | The guide's Flux settings |
| Argo CD Image Updater v1.5.1, [`update-strategies.md`](https://github.com/argoproj-labs/argocd-image-updater/blob/v1.5.1/docs/basics/update-strategies.md) and [`images.md`](https://github.com/argoproj-labs/argocd-image-updater/blob/v1.5.1/docs/configuration/images.md) ✅ | `semver` default; pre-releases "must be explicitly allowed" with `-0`; `allowTags` `regexp:`; configuration in an `ImageUpdater` resource, annotations behind `useAnnotations` | The guide's Argo CD settings |
| Dependabot, [`docker/tag.rb`](https://github.com/dependabot/dependabot-core/blob/main/docker/lib/dependabot/docker/tag.rb) and the [options reference](https://docs.github.com/en/code-security/dependabot/working-with-dependabot/dependabot-options-reference) ✅ | A numeric `-N` is part of the version; a suffix starts with a letter; candidates have the same prefix, suffix, format and precision; `versioning-strategy` is not offered for docker | The guide: Dependabot needs no setting |

**Not found:** a distribution that documents how consumers' updaters should
read its image tags. Bitnami and Chainguard publish floating tags beside the
immutable ones and point users at those; the factory publishes none, so the
guide and the preset are ours (listed under Gaps).

## 44. Parallel tests on one cluster, and stuck finalizers (read 2026-12-31, story P.2l, ADR-007 rev 8)

✅ read at the source on 2026-12-31.

| Source | What it does | What we copy |
|---|---|---|
| Kubernetes, [`contributors/devel/sig-testing/e2e-tests.md`](https://github.com/kubernetes/community/blob/master/contributors/devel/sig-testing/e2e-tests.md) ✅ | `[Serial]`: tests that "cannot be run in parallel with other tests", run "as part of a separate suite"; "Any `[Disruptive]` test is also assumed to qualify for the `[Serial]` label"; "If a test has no labels, it is expected to … be able to be run in parallel"; the parallel job runs everything but `[Serial]` and `[Disruptive]` (`--ginkgo.label-filter=!Serial`), the serial job runs those | A label per test saying whether it may share the cluster, and two schedules from it (ADR-007 rule 5). Turned round: our default is `serial`, because a test here installs operators, and "parallel" must be declared and is enforced (rule 6) |
| Ginkgo v2, [docs, "Serial Specs" and "Discovering Which Parallel Process a Spec is Running On"](https://github.com/onsi/ginkgo/blob/master/docs/index.md) ✅ | `ginkgo -p` "distributes **all** your specs across those processes. As such, any spec must be able to run in parallel with any other spec"; `Serial` specs "will never run in parallel with other specs": "process #1 will wait for all other processes to exit before running the `Serial` specs"; `GinkgoParallelProcess()` lets specs that share an external resource use "a specific shard, namespace, or instance of the resource so as to avoid spec pollution" | A serial test waits until no parallel test holds the cluster (the shared session of rule 7); each parallel test in its own project, the namespace-per-process pattern |
| Kubernetes, [Finalizers](https://kubernetes.io/docs/concepts/overview/working-with-objects/finalizers/) ✅ | "The target object remains in a terminating state while the control plane, or other components, take the actions defined by the finalizers"; "avoid manually removing finalizers … This should only be done when the purpose of the finalizer is understood and is accomplished in another way" | The condition under which the sweep clears one (rule 4): only a test controller's finalizer on our own custom resources, once no pod is left to release it, and never a built-in kind's |

**Not found:** a test framework that shares one long-lived cluster between
parallel jobs of several repositories with per-API-group locks. Kubernetes e2e
runs the parallel and serial suites as separate jobs on their own clusters;
the shared Lease with members and named group Leases are ours (listed under
Gaps).

## 45. A product page per artifact, for people, crawlers and AI assistants (read 2026-12-31, story S.2)

✅ read at the source on 2026-12-31 unless marked.

| Source | What it does | What we copy |
|---|---|---|
| Chainguard, [image directory, postgres](https://images.chainguard.dev/directory/image/postgres/overview) ✅ | One page per product, title "postgres Secure-by-Default Container Image"; tabs Tags, Overview, Comparison, Provenance, Specifications, SBOM, Vulnerabilities, Advisories; on the overview "Download this Container Image", "Compatibility Notes" (against the Docker Hub image), "Migrating to the Chainguard postgresql container image", "Licenses", "Compliance", "Related images", a category | A product page with a pull section, compatibility and migration notes against upstream's image, the licence and related products |
| Docker Hardened Images, [Docker Hub's catalogue](https://docs.docker.com/dhi/tools/hub/) ✅ | Repository tabs Overview, Guides (including migrating an application) and Images (Tags for a Helm chart); a variant table with image version, support lifecycle, compliance, user, last pushed, vulnerabilities by severity; a variant page with Packages, Specifications (source, commit, entrypoint, user, platform), Vulnerabilities, Attestations. ⚠️ the catalogue page itself is rendered by JavaScript and was read only through this documentation | The versions table (version, user, last built, vulnerabilities) and the attestations section; images and charts in one catalogue |
| Bitnami Secure Images, [product page](https://bitnami.com/stack/postgresql) ✅ | Redirects to one marketing page: "350+ Container Images and 140+ Helm Charts", "Air-Gap Ready", a FAQ on update cadence; no per-product versions on it | Images and Helm charts side by side; air-gapped installs as a stated property. Not copied: a product page without per-version facts |
| [llmstxt.org](https://llmstxt.org/) ✅ | `/llms.txt`: an H1 (the only required part), a blockquote summary, then H2 sections of `[name](url): notes` links; "a clean markdown version of each page", `index.md` for a directory, discoverable by `rel="alternate" type="text/markdown"` | `llms.txt` and `products/<id>/index.md`, linked from each page |
| [sitemaps.org protocol](https://www.sitemaps.org/protocol.html), [schema.org SoftwareApplication](https://schema.org/SoftwareApplication) ⚠️ (from their published specifications, not re-read on 2026-12-31) | A `urlset` of `url`/`loc`/`lastmod`; a `SoftwareApplication` with `name`, `applicationCategory`, `operatingSystem`, `softwareVersion`, `license`, `publisher`, `isBasedOn` | `sitemap.xml`, and JSON-LD per product page with only fields we can back (no `offers`, no rating) |

**What we add:** the platform section comes only from recorded test runs
("passed on OpenShift <version> on <date>"), never a support claim; every
section that has no data says "not yet available" instead of being left out.

## 46. Helm charts in an OCI registry, signed by digest (read 2027-01-01, story DS.6, ADR-013, ADR-012 rule 25)

✅ read at the source on 2027-01-01; the push path run locally the same day (below).

| Source | What it does | What we copy |
|---|---|---|
| Helm, "Use OCI-based registries" ([helm.sh/docs/topics/registries](https://helm.sh/docs/topics/registries/)) ✅ | `helm push` names the repository after the chart ("The registry reference basename is inferred from the chart's name") and the tag after its version ("the tag is inferred from the chart's semantic version"); config `application/vnd.cncf.helm.config.v1+json`, content `application/vnd.cncf.helm.chart.content.v1.tar+gzip`; `helm pull` / `helm install oci://… --version`; a digest is "more secure than a tag because digests are immutable" | The tag is the chart's `version`, and `Chart.yaml`'s name is the directory's (ADR-013's `<name>`); Helm's own artifact, not a manifest we build (`scripts/publish-chart.sh`) |
| Sigstore, cosign, "Signing other types" ([docs.sigstore.dev/cosign/signing/other_types](https://docs.sigstore.dev/cosign/signing/other_types/)) ✅ | "Cosign can sign anything in a registry. This includes Helm Charts …"; its example signs and verifies the artifact's `@sha256:` reference | `scripts/sign-chart.sh`: `cosign sign` and `cosign attest` (the test result) on the chart's digest, as `sign-image.sh` does for an image |
| crane `push` (go-containerregistry v0.22.1, the pinned `CRANE_IMAGE`, `crane push --help`) ✅ | "If the PATH is a directory, it will be read as an OCI image layout"; pushes to `<repo>@sha256:…` with no tag | The push to GHCR by digest, with no tag, as `push-image.sh` does for an image |
| This repository: `promote-image.sh`, `assert-visibility.sh`, `stakater/actions/attest` | The tag last, resumable, never overwritten; a new package no more open than declared; build provenance | The same three steps for a chart |

Run locally, 2027-01-01: `helm package charts/harbor/chart` (Helm 3.22.1), `helm push` to a local `registry:3.1.2`, `crane pull --format=oci` of that digest, `crane push` of the layout to a second repository by digest: the same digest (`sha256:3c034d0e…`), Helm's config media type and `helm.sh/images` annotation kept, no tag written. `helm package` stamps `org.opencontainers.image.created`, so two packages of the same commit have two digests: a re-run is a new digest, and only the one that is signed is tagged.

**Not found:** Helm has no push without a tag; pushing Helm's artifact to a registry of the run's own and copying it by digest is ours (listed under Gaps).

## Gaps: decisions with no reference (flagged as risk)
- A Helm chart pushed with no tag (DS.6, §46): Helm always tags on push; the chart is pushed to a registry of the run's own and copied to GHCR by digest. The copy is crane's, the bytes Helm's.
- A signed source archive checked byte for byte against the pinned commit and each bundled dependency against its origin (ADR-003 decision 20, story L.4). Distributions trust the signature alone (§37). The allowed differences are erlang.mk's, found on one release (step 0), not a list upstream documents.
- A behaviour change limited to named, non-compiled files (ADR-002 rev 26, story B.1): DEP-3 gives the record (§36), not the limit. The extension denylist (`script_file_problem`, `scripts/lib.sh`) is ours and can miss an unusual compiled language.
- A Gradle build recorded from Gradle's own download cache, each file's URL found by its published checksum, and replayed through Hermeto's `x-maven` (ADR-003 decision 21, §38): Nixpkgs records the same set with a proxy; Gradle and Hermeto document neither.
- Python applications built entirely from sdists on UBI, Rust extensions included, and a package taken from its release archive where its sdist cannot be used (ADR-003 decision 19, §35): Hermeto and Konflux document the mechanism, not a build of this size on UBI.
- Scanner databases as one snapshot of our own (story DX.7): one job on `main` builds both, every scan reads it by digest and checks its age. trivy's guide covers its own database only (§34).
- The approved list (ADR-011 rev 2): approving by digest and by signer in one file, and listing upstream chart archives beside images, is our own combination (§26 has a reference for each half, none for the whole). The private repository's update workflow reading a public registry on a schedule is Flux's idea done with a GitHub workflow, not Flux.
- A chart the factory writes (ADR-012 rev 6, story C.3): for Redis, the bootstrap rule that cannot elect two masters (C.3 R5) is our own design; §32 describes the failures, not a chart that gets it right. The render-time refusal of persistence off with replicas (R8) has only a near reference (valkey-helm refuses the same combination). The nightly failover suite is the evidence for both.
- Parallel tests on the one OpenShift test cluster (ADR-007 rev 8, §44): a whole-cluster Lease held by a session of members, one Lease per CRD API group, and attribution of cluster-scoped objects to a run. Kubernetes e2e and Ginkgo give the serial/parallel split, not the locks.
- Partner Connect component per image, and export questionnaire batching. Red Hat process; no public prior art.
- Using one `image.yaml` for container and xpkg kinds is our own schema.
- Hardened charts (ADR-012): checking a declared image list against the render both ways, classing images by how they are started, and the do-nothing-image control run through a chart value. Big Bang declares and enforces; none of the references checks these. (Revision 2 of ADR-012 applies them in the product's own wrapper charts; the factory publishes none.)
- The release counter (`next-release.sh`) reads the staging registry's tags. Modelled on the RPM release field (§43, ADR-014); the mechanism is ours.
- Consumer settings for the release tags (ADR-014, `docs/consuming-releases.md`): no distribution we read documents how an updater should read its tags (§43). Ours, proven by the runs in the guide's appendix.
- Release numbers continued across two publishing addresses, the old frozen and the new live (ADR-013 decision 6, §41): the counter reads both. Ours.
- A failover, replication-with-signatures, backup and soak suite for Harbor (C.4, §42): upstream documents HA, but tests one install. Ours.
- The pipeline is shell scripts called from GitHub Actions, not Konflux's Tekton tasks. Deliberate (ADR-007), and the part of the factory with the least prior art behind it.
- OpenVEX with our own `x-stakater-owner` and `x-stakater-expires` fields.
- The admission exception (ADR-002 rev 16): no reference has a "maintained" rule to except (§28).
- A build tool from a lockfile of our own (ADR-003 decision 11): Hermeto expects the Yarn program committed upstream; we add it through a dependency-only patch and check it against upstream's own checksum. The check is ours.
- Reading the parity check's comparison image from our mirror, its digest checked against upstream's tag at each use (§40, story T.4): the promoter copies by digest, nobody we read applies it to a comparison read.
- **Things the reference systems do that we do not yet:** continuous re-scan of published images (Iron Bank, Chainguard); a policy gate on release (Konflux's Conforma); building with Red Hat's own Go toolchain (`ubi9/go-toolset`) as Red Hat does; a label policy (see Red Hat's container image guidelines), where today we inherit several of UBI's labels unchanged. Keep it close to Iron Bank's manifest fields to limit invention.
