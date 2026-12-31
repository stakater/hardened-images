# How it works

The whole pipeline, step by step. The README has the one-picture version; the decisions behind each step are in [docs/adr/](adr/README.md).

## The pieces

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
  GHCR["GHCR, private<br/>ghcr.io/stakater/ubi<br/>(later registry.stakater.io)"]
  OS["OpenShift test cluster"]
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
  WF -->|publish every build| GHCR
  WF -->|run the release| OS
  WF -->|sign, attest| SIG
  GHCR -->|image by digest, with its evidence| PROD
  PROD -->|mirrored by digest| CUST
```

Each image is data in `images/NAME/`. The pipeline is the same for every image: workflows call scripts, and scripts run tools from pinned container images.

## Life of an image, end to end

```mermaid
sequenceDiagram
  autonumber
  actor Dev as Contributor
  actor Team as Factory team
  participant GH as GitHub PR
  participant CI as Pipeline
  participant GHCR as GHCR (private)
  participant Prod as Stakater product
  participant Cust as Customer cluster

  Dev->>Dev: Check admission, ADR-002 rule 1
  Dev->>GH: PR adding images/NAME (scaffold, fill in TODOs)
  GH->>CI: Build and check, nothing published
  CI-->>GH: Build, image test, CVE gate, preflight dry run
  Team->>GH: Review and merge
  GH->>CI: Publish run on main
  CI->>GHCR: Push by digest, sign, attest, tag
  CI->>CI: Run the release on OpenShift, attest the result
  Prod->>GHCR: Reference the image by digest in relatedImages
  Cust->>GHCR: Mirror the digest with Stakater's credentials, install the product
```

## What a pull request runs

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
  WF->>PF: preflight-dry-run.sh, Red Hat's container checks, nothing submitted
  PF-->>WF: Pass or fail per check
  WF->>LR: publish-rehearsal.sh, release 1 then release 2
```

## What a merge to main runs

The same job as above, then the publish to GHCR, which needs only the workflow's own token, then an `openshift` job that runs the tagged release on a real OpenShift cluster (story P.2b level 2) for every image without `test.openshiftWaiver`, and an `openshift-result` job that attests its signed result. Nothing goes to Red Hat (ADR-002 revision 27, story DS.5).

```mermaid
sequenceDiagram
  autonumber
  participant PUB as publish workflow
  participant WF as build-certify workflow
  participant GH as GHCR (private)
  participant SIG as Sigstore
  participant OS as OpenShift test cluster

  PUB->>PUB: changed-images.sh, which images did the merge touch
  PUB->>WF: Call with publish true, for each image
  WF->>WF: publish-plan.sh, staging path, version, OpenShift or waived
  WF->>GH: Log in with the workflow token
  WF->>GH: list-tags.sh
  GH-->>WF: Existing tags
  WF->>WF: next-release.sh gives VERSION-N
  WF->>WF: Build with that release, then every PR check
  Note over WF,SIG: No tag before the signature (ADR-002 rule 3)
  WF->>GH: assert-tag-free.sh, then push-image.sh by digest, no tag
  GH-->>WF: Digest
  Note over WF,SIG: release job. If signing fails, no tag exists. Re-run the failed job, same digest
  WF->>SIG: sign-image.sh, cosign sign the digest, keyless
  WF->>GH: Attest both SBOMs, the test result and the build provenance
  WF->>GH: promote-image.sh tags VERSION-N, or resumes if it already holds the digest
  opt not waived
    WF->>OS: openshift job, the tagged release under restricted-v2
    OS-->>WF: Pass or fail, platform and version
    WF->>GH: openshift-result job attests the OpenShift test result
  end
```

## One job at a time on the OpenShift test cluster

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

## Staying on top of vulnerabilities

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

## How an image stays current

```mermaid
sequenceDiagram
  autonumber
  participant REN as Renovate
  participant GH as GitHub PR
  participant CI as Pipeline
  actor Team as Factory team
  participant GHCR as GHCR

  Note over REN,GHCR: New UBI base digest, usually an OS security fix
  REN->>GH: PR bumping BASE_TAG
  GH->>CI: Full PR checks
  CI-->>GH: Green
  GH->>GH: Automerge, the one exception to review
  GH->>CI: Publish run
  CI->>GHCR: Same version, next release number

  Note over REN,GHCR: New upstream release
  REN->>GH: PR bumping version and commit
  GH->>CI: Full PR checks
  Team->>GH: Review, re-check admission, drop obsolete patches
  Team->>GH: Merge
  GH->>CI: Publish run
  CI->>GHCR: New version, release 1

  Note over REN,GHCR: Vulnerability upstream has not fixed
  CI-->>GH: CVE gate fails
  Team->>GH: Dependency-only patch recorded as a deviation, or a VEX exception
  Team->>GH: Review and merge
  GH->>CI: Publish run
  CI->>GHCR: Same version, next release number
```

⚠️ The hosted Renovate app and the automerge have not run on this repository yet; the last diagram shows the design. The config itself was run locally in report-only mode on 2026-11-28 and detects every pin (docs/setup.md, step 2).

## The steps, in order

On a pull request, per image:

1. **Fetch** the pinned commit. Fails if the tag points anywhere else.
2. **Patch**: apply `patches/*.patch`. Fails if a patch touches anything but dependency manifests and lockfiles.
3. **Prefetch** dependencies with Hermeto. This is the only step that uses the network.
4. **Build** with `--network=none`, for `linux/amd64`.
5. **Test** the image: labels follow the label policy (ADR-009) and match `image.yaml`, `/licenses` is populated, non-root, starts as an arbitrary UID.
6. **Smoke test**: run it as a pod on a throwaway local cluster that enforces restricted pod security, with an arbitrary UID, a read-only root filesystem and no capabilities. It must become Ready, answer on its declared port and path, and not restart. If the image ships a **functional test** (`images/<name>/functional/test.sh`), that runs next, against the running image: it tests what the image does, not just that it starts.
7. **Scan**: syft SBOM of the image, Hermeto SBOM of the inputs, trivy and grype gate on fixable CRITICAL and HIGH. An unexpired temporary exception in the image's VEX file is set aside by the gate itself and named in its log (ADR-008 §6).
8. **Preflight dry run**: Red Hat's container checks against a throwaway local registry, as a quality check. Nothing is submitted, and passing is not certification (ADR-002 revision 27).

Three separate jobs prove the checks can fail: a build step cannot reach the network, and a locked UBI package installs only from its prefetched repository (`make test-hermetic`), the smoke test rejects an image that writes to its root filesystem or never serves (`make test-smoke`), and the CVE gate fails an image whose compiled-in sources list holds a vulnerable zlib (`make test-gate`, ADR-008 rev 4).

On a merge to `main` that touches an image (`publish.yaml`), the same job continues. Then two more jobs: `openshift` runs the tagged release on a real OpenShift cluster under `restricted-v2` (`scripts/smoke-openshift.sh`, on a self-hosted runner inside the cluster), for every image without `test.openshiftWaiver`, and `openshift-result` attests its signed test result on the release if it passed. Needs no secret but the workflow's own token.

9. **Release number**: the next free `<upstream-version>-<release>` tag in the GHCR repository. The image is built with that release.
10. **Push** to `ghcr.io/stakater/ubi/<name>` by digest, with no tag. A tag that already exists is refused.
11. **Sign** the digest with cosign (keyless), **attest** both SBOMs, the test result and the build provenance, and only then **tag** it.
12. **OpenShift**: run the tagged release there, then attest that result.

Nothing goes to Red Hat (ADR-002 revision 27): no copy, no submission, no Red Hat secret.

**Then, the approved list.** The run's `approve` job adds each GHCR digest it published to `approved/images.yaml` with `scripts/approved-add.sh`, through `scripts/approved-pr.sh`: one rolling pull request on `auto/approved`, which later runs add to (each as a comment) until it is merged, never one per run. Each run merges `main` into the branch first, so an image admitted since the branch was cut is there for the list's lint. It starts `verify` on the branch, which reports as the status `verify (dispatched)`. A person reviews and merges it (ADR-011, story A.2, SA-9930).

To republish one image after a pipeline change, run the `publish` workflow by hand with the image name.

## Consuming an image

- **Is an image approved?** `scripts/approved.sh check <registry/repository:tag@sha256:...>`. `scripts/approved.sh report` shows what SCO runs today against the list (ADR-011).
- **Operators:** CSV `relatedImages` + `RELATED_IMAGE_<NAME>`, by digest. Never upstream tags.
- **Crossplane (SCO):** install `stakater/<provider>` packages by digest. Air-gapped customers add an `ImageConfig` with `rewriteImage.prefix` to their mirror (Crossplane ≥ 1.20). This path is Proposed (ADR-005).
