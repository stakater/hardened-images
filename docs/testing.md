# How the factory proves an image works

The factory's promise is an image a product can ship, not a rebuild that
starts and then fails in the product. This page says how that is proven
today, what each test does, where we are weaker than we should be, and how
story T.2 improves it. The decisions behind it are ADR-010 (how an image is
proven) and ADR-011 (the approved list); what other vendors do is in
`docs/references.md` §10 and §12.

## Today, in one picture

Every pull request that changes an image runs the whole chain below, and so
does every merge to `main` before it publishes. A failure anywhere stops it.
A pull request that changes only tests (an image's `functional/` or `smoke/`,
its test waivers, or a script that only tests an image) re-tests the newest
published release instead, with that change's tests: the image checks, the
smoke and functional tests, the chart test and the upgrade test, but no
rebuild, SBOM, CVE gate or preflight, which a test cannot change (story DX.4,
`retest-image.sh`). An image with no release of its current version is built.

```mermaid
flowchart LR
  A[pinned source<br/>+ Hermeto prefetch] --> B[offline build]
  B --> C[structure:<br/>labels, licences,<br/>user, preflight]
  C --> D[checks for every image:<br/>hygiene, version,<br/>bad config, shutdown]
  D --> E[smoke: restricted pod,<br/>arbitrary UID, read-only root,<br/>NO internet]
  E --> F[functional:<br/>the image's main jobs,<br/>with a control]
  F --> G[stack: images that only<br/>work together]
  G --> H[CVE gate:<br/>trivy AND grype]
  H --> I[publish, sign,<br/>attest the test result]
  I --> J[daily: re-test and<br/>re-scan the published digest]
```

## The factory's own gates

Besides testing images, the pipeline tests changes to itself: a changed check
is swept over every image, a fix needs a regression test, every build checks
the source's licences. `docs/method.md`, "Gates against agent mistakes", lists
them.

## The layers

| Layer | What it proves | Where | Copied from |
|---|---|---|---|
| Structure | Labels match `image.yaml` and say what built the image; licences are in `/licenses`; the user is a number and not root; Red Hat's preflight checks pass | `scripts/test-image.sh`, `check-labels.sh`, `preflight-dry-run.sh` | Hummingbird global tests, Red Hat preflight |
| Checks for every image | `PATH` is safe; no password hashes; no setuid files beyond the base's; nothing left behind by the build; the binary reports the pinned version (rule 22); a configuration that does not exist is refused with a message (rule 23, where the image takes one) | `scripts/check-hygiene.sh`, `test-image.sh` | Docker Official Images `globalTests`, Hummingbird, dockle |
| Parity with upstream's image | Against upstream's published image of the same version (`upstream.image`): the same entrypoint and command, the same user (ours is 1001 by rule), and every path a chart may call (`/usr/local/bin`, top-level executables, the programs the entrypoint and command name, the project's binaries in `/bin` and `/usr/bin`) is there in ours. Each difference is recorded in `image.yaml` under `parity` with a reason, or the build fails (story T.2, SA-10157). When the registry does not know the tag of our version yet (upstream released it, its image is not out), it is compared with upstream's newest earlier patch of the same major.minor line, on a `WARN` line naming both versions, and the signed test result says `WARNED`; never another minor line, and any other failure to read upstream's image fails (SA-10738). Upstream's image is read from our mirror (`ghcr.io/stakater/mirror/<repository's last path element>`, private) when it holds the exact digest upstream's tag names, and the check says which it read; a copy with another digest fails; no copy, upstream's registry is read. The mirror is filled by hand, once per upstream version (workflow `mirror-upstream`), so a version bump reads upstream until it is run (story T.4, SA-10785) | `scripts/check-parity.sh`, run by `test-image.sh` | ⚠️ No vendor we read publishes such a check. Found the hard way: openbao-helm runs `/usr/local/bin/docker-entrypoint.sh`, which our image lacked (SA-10156) |
| Smoke | (An image with `test.securityProfile` runs under that profile instead, and every pod is checked for more: ADR-010 decision 12.) The image runs as a pod under **restricted** pod security, as an arbitrary UID in group 0 (as OpenShift runs it), with a read-only root filesystem and no capabilities, and **with no route to the internet**; it becomes Ready and answers; it stops within 15 seconds when deleted. A Crossplane package is installed by a real Crossplane instead, after the packages it depends on: each our published build, pinned in `tools.env`, from the test's own registry through an `ImageConfig`, as a customer's air gap does it (ADR-005 rule 4, story X.2) | `scripts/smoke-test.sh`, `smoke/deploy.sh` per image, `scripts/xpkg-smoke.sh` and `xpkg-deps.sh` for a package | Chainguard (restricted). No internet: ours, no vendor we read does it |
| Functional | What the image is for: its main jobs, each checked, and a **control** that would pass if the image did nothing | `images/<name>/functional/test.sh` (required, rule 21) | Hummingbird `tests-*.yml`, Docker `tests/<name>/run.sh` |
| Mutation | The functional test passes a second time on the image (it does not depend on a clean namespace), then **fails** when the image is replaced by one that does nothing | `scripts/smoke-test.sh` | Ours: mutation testing, and Kubernetes' rule that e2e tests are re-runnable |
| Upgrade | The newest published release runs with its data on a persistent volume, then this build takes over the same volume: the data and the API still work. Upgrading to an image that does nothing must fail | `images/<name>/functional/upgrade.bats`, run by `scripts/smoke-test.sh` (etcd-wrapper, openbao, dex, prometheus, netbird-management, vector) | OpenShift CI upgrade jobs |
| Chart upgrade | In the chart test, with `upgradeFrom` on the chart's entry (rule 36): the chart's earlier version is installed first, then `helm upgrade` to the one under test. A remote chart's earlier version is pinned by `upgradeFromDigest` and runs the previous published release. A chart the factory writes and publishes (`local:`) upgrades from its own published version, `upgradeFromChart` (`oci://ghcr.io/stakater/hardened/charts/<name>`) at `upgradeFromDigest`, which the registry must serve and `approved/charts.yaml` must hold; it runs the image under test, so an image with no earlier release still tests the chart's upgrade (story C.4 case 5). `upgradeData`, a script in the image's directory, runs with `write` after the earlier version is up and with `check` after the upgrade, and the deploy fails if the data is gone | `scripts/chart-deploy.sh`, `images/harbor-core/charts/ha-upgrade-data.sh` (push before, pull and digest after) | chart-testing's `ct install --upgrade` |
| A Crossplane package's chart test | A package is installed by Crossplane, not by a chart, so it cannot be a chart's image under test. Its `charts:` entry instead names another image's entry whose scenario installs it: `coveredBy: images/<image>#<entry>` (rule 36, kind xpkg only; the owner, 2027-01-02). check-image checks that entry exists and that its preInstall script, or the script it execs, names the package; chart-test.sh says the entry is covered and runs nothing for it | `scripts/check-image.sh` rule 36, `scripts/chart-test.sh` | The check is static: it shows the scenario names the package, not that a run of it passed; that run is the covering image's chart test |
| Stack | Images that only work together run with each other, not with upstream's builds of their peers | `stacks/<name>/test.sh` (etcd today) | OpenShift payload tests |
| CVE gate | No fixable critical or high vulnerability by **either** of two scanners; for C/C++ compiled into a shared object, in the sources list the image carries, by the sources a database knows (ADR-008 rev 4; `make test-gate` proves it fails on zlib v1.3). A temporary exception in the image's VEX file (`affected`, `under_investigation`: owner, expiry within 30 days) is set aside by the gate itself and named in its log, so a release that has one passed the gate with a known vulnerability; an expired one fails the gate (ADR-008 rev 5, with its ⚠️ limits) | `scripts/scan-image.sh`, `scripts/sources-sbom.sh`, `scripts/test-gate.sh` | Iron Bank, Chainguard, Bitnami |
| Hermetic build (the factory's, not one image's) | A build step cannot reach the network; a UBI package locked in `rpms.lock.yaml` is prefetched by Hermeto, listed in the dependency SBOM, and installs with the network off, and the same build without the prefetched repository fails (ADR-003 decision 15). The lock itself is checked by check-image rule 27 in `make verify` | `scripts/test-hermetic.sh` (`make test-hermetic`, every pull request), `tests/fixtures/network`, `tests/fixtures/rpm` | Iron Bank (no network), Konflux and Hermeto (`rpm` prefetch) |
| Evidence | What passed and on which platform, signed and attached to the published digest (in-toto `test-result`) | `scripts/test-result.sh` | Docker Hardened Images |
| History | Every publish and every daily re-test, kept with its platform (kind and its version, or OpenShift and its version; Kubernetes version; architecture) and each case passed or failed, on the branch `test-history`; the site shows when each image was last tested, its runs, and a grid of checks by run, with each run's platform, time and trigger, and why a check has no result in a run | `scripts/platform-info.sh`, `test-record.sh`, `history-push.sh`, `site-data.sh` | Kubernetes Prow and TestGrid |
| Re-test | Every day, the newest published release is tested again without rebuilding, one job per image on kind and one job per image on OpenShift (one at a time, story P.2f); a test still running after 20 minutes is stopped, prints the namespace's pods, events and logs, and fails; a failure opens an issue | `.github/workflows/retest.yaml`, `scripts/retest-image.sh`, `scripts/retest-openshift.sh` | Konflux periodic tests, Hummingbird `IMAGE_URL=` |

## How a test is written

A test is a bats file of named cases with bash bodies that use `kubectl` and
`jq`, on a throwaway kind cluster, in its own namespace (see "Two tiers"). This is a
deliberate copy: Red Hat's Hummingbird and Docker Official Images both
write their per-image tests as shell. Hummingbird names each case in a YAML
file whose body is bash; Docker has one `run.sh` per image.

A functional test:

1. gets `TEST_NAMESPACE`, `TEST_IMAGE`, `TEST_TIMEOUT` and the fixture pins
   of `tools.env` (Keycloak, etcd, PostgreSQL, cert-manager, ...) and of its
   own `test-pins.env` (a fixture only its tests use, story DX.6);
2. checks a **control first**: the effect must not exist before the image
   acts, or must not happen when it should not (a job without permissions
   is refused; an unlabelled object is left alone);
3. drives each of the image's main jobs and checks the outcome from outside
   (an HTTP answer, a row read back, a Kubernetes object changed);
4. prints `ok   - <what was proven>` per check, `FAIL - <why>` and a
   non-zero exit otherwise. The `ok` lines become the signed test result.

Every new test is shown to fail once, against a cluster where the image is
not doing its job, and that run is recorded in the pull request.

Examples worth reading: `images/cloudnative-pg/functional/test.sh`
(replication, failover in seconds, the old primary rejoining),
`images/function-kcl/functional/test.sh` (it proves the KCL engine loaded is
the one built here, by checksum, not upstream's prebuilt one),
`images/kubectl/functional/test.sh` (a real bash job under restricted pod
security, with two controls).

The factory's own scripts are tested the same way: `tests/run.sh` breaks
every rule once and checks that it fails (`make verify`, about 1,700 cases,
section by section in parallel: `tests/sections.sh`).

## Two tiers (ADR-010 decision 10, chosen 2026-12-03)

- **Per image: bats-core.** Every functional test is `functional/test.bats`,
  run by `functional/test.sh` through `scripts/bats.sh` (bats from the pinned
  `bats/bats` image). Named cases, assertions that show expected and actual,
  JUnit per run, `--abort` at the first failure. All 23 were converted on
  2026-12-03 (#158 to #161); pushgateway and cloudnative-pg were the first.
- **Payload and upgrade: Go with `sigs.k8s.io/e2e-framework`**, in
  `tests/e2e`, run by `make e2e` (`scripts/e2e.sh`: a throwaway kind cluster,
  `go test` in the pinned Go image) and nightly in CI (`e2e.yaml`). Images come
  from the approved list; each feature has named steps and waits with the
  framework's `wait` and `conditions`; shared helpers are in
  `tests/e2e/internal`. Each test is shown once to fail against a broken image
  (`E2E_IMAGE_<NAME>` overrides an approved image for that). First test:
  SCO's CloudNativePG upgrade, upstream 1.30.1 to the factory's 1.30.2. The
  factory's images are private: each node of the cluster pulls with the
  engine's GHCR login (plain auths; CI's docker login), as `smoke-kind.sh`
  does.
- **charts/redis's nightly suite** (story C.3 step 5): `make e2e-redis`
  (`E2E_WORKERS=4`: kind with four workers) and job `redis-chart` of
  `e2e.yaml`. The chart's defaults (Sentinel) with a writer running: the
  master's pod force-deleted, its node drained, the master partitioned
  (NetworkPolicy), every pod restarted, a full stop and start, and Redis 8.4
  to 8.12 by image. Lost acknowledged writes are measured
  (`tests/e2e/internal/redis/writes.go`, self-tested): none acknowledged by
  every replica, others only within the bound the chart's README states;
  `WAIT 1` is measured, not gated (it lost writes on 2026-12-28). Red runs:
  `E2E_REDIS_VALUES=tests/e2e/testdata/redis-red-*.yaml`, or Redis 8.12
  replaced by the do-nothing image (the workflow's inputs). `make e2e` runs
  everything else.
- Every functional test, whatever its tier, must fail when the image does
  nothing (decision 9): the smoke test checks it on every run.

## What we do not do yet (honest list, 2026-12-03)

- **Depth.** Most images have two to six checks around one main scenario.
  Hummingbird's etcd has 13 scenarios (a cluster of three, losing the
  leader, mutual TLS, snapshot and restore, authentication). Only
  Prometheus, Dex and NetBird management are shown to keep their data
  through a restart and a kill.
- **Upgrades.** Six images have a release-to-release upgrade test
  (`functional/upgrade.bats`: etcd-wrapper, openbao, dex, prometheus, NetBird
  management, vector). Vector's first ran in PR #256 (2026-12-05), from
  v0.63.0-1. Their previous releases are the same upstream version as the
  new build so far, so an upgrade across upstream versions is first proven at
  the next version bump. Product upgrades: CloudNativePG and NetBird, in
  `tests/e2e`.
- **Upstream's chart with our image.** Done for Crossplane only.
- **The product.** No SCO or MTO install has run end to end on our images
  (ADR-010 §6 planned it).
- **OpenShift.** Level 2 (story P.2b) runs the same tests on a real
  OpenShift cluster dedicated to these tests (ADR-007 rev 6): after every publish (every image
  without `test.openshiftWaiver`; nothing goes to Red Hat, ADR-002 rev 27),
  and daily on every published release, recorded next
  to the kind runs. We may say "passed on OpenShift <version> on <date>"
  exactly when the history holds that run (ADR-010 rev 4). The runner is
  cluster-admin there (`deploy/openshift-runner/`, applied by the cluster's
  owners), so every image is run there, the operators that install CRDs,
  webhooks and cluster roles and Crossplane and its packages included. Three
  checks keep a test to its own objects (SA-10054):
  1. **Never touch a cluster-scoped object the run did not create.** The
     cluster is listed before and after each run; a run fails if it leaves a
     new object, or if an object that was there before it was changed (any
     field but its status, resourceVersion and managed fields) or deleted.
     Extra manifests (`smoke/*.yaml`) that name an object the cluster already
     has are refused before anything is applied, and a cleanup deletes only
     what the run created, by name (`delete_run_objects`, `scripts/lib.sh`).
     A change undone before the run ends is not seen.
  2. **Never install a CRD the cluster already has.** An image whose test
     installs CRDs lists their API groups in `smoke/crd-groups.txt`. Before
     anything is deployed, a CRD of one of those groups (or a subgroup) that
     the cluster has and an earlier run of ours did not make fails the run:
     that image stays waived on that cluster. Every run, kind included, fails
     if a CRD appeared of a group the file does not list, so the list stays
     complete.
  3. **Never read a secret outside the test's own project.**
     `scripts/check-secret-reads.sh` (in `make verify`) refuses `kubectl get`
     or `describe` of secrets with `-A`, without `-n`, or with a namespace
     other than the test's, in every functional test, smoke script and stack
     test. It is a text check: what it cannot see is listed in the script.

  An image that cannot run on OpenShift carries `test.openshiftWaiver`
  (check-image rule 25): the daily OpenShift re-test says "not run on
  OpenShift" in that image's job and its summary, and opens no issue. One
  does today: traefik, which needs Gateway API v1.7.0 where OpenShift's
  Ingress Operator owns the Gateway API CRDs (rule 2). The daily OpenShift
  re-test is one job per image (story P.2f), run in parallel where they
  cannot collide (story P.2l, below). Every other job on the cluster (the
  janitor, cluster hygiene, build-certify's level 2) shares the concurrency
  group `openshift-smoke` and waits in line (`queue: max`), so a waiting job
  is never cancelled by the next. A concurrency group orders one repository's jobs only, and other
  repositories test on the same cluster, so each job also runs its cluster
  step through **the cluster lock** (story P.2h,
  `scripts/cluster-lock.sh run -- <cmd>`). A job that finds it held waits,
  printing who holds it and since when, for up to 120 minutes, then fails;
  an expired lease (its holder died) is taken over; a run whose lock was
  taken from it fails. **The contract every repository follows** (agreed
  with the other repository testing there, 2026-12-07; `docs/planning/p2h-openshift-cluster-lock.md`):

  1. One Lease: `openshift-test-cluster` in the fixed namespace
     `openshift-test-lock`, created if absent.
  2. The holder writes `holderIdentity` (`<repo>/<run id>/<attempt>/<job>`),
     `acquireTime`, `renewTime` and `leaseDurationSeconds` (600), and renews
     `renewTime` every third of the duration.
  3. Expired = now > (`renewTime`, or `acquireTime` if missing) +
     (`leaseDurationSeconds`, or 7200 s if missing). Only an expired lease
     may be taken over, with the observed `resourceVersion` as precondition.
  4. Release = delete, only while still the holder, with the observed
     `resourceVersion` as precondition.

  **Another repository adopts it** by running its cluster step through this
  script, from a pinned commit of this repository, rather than writing its
  own:

  ```bash
  git clone --filter=blob:none https://github.com/stakater/hardened-images "$RUNNER_TEMP/hi"
  git -C "$RUNNER_TEMP/hi" checkout <full commit sha>
  "$RUNNER_TEMP/hi/scripts/cluster-lock.sh" run -- <its test command>
  ```

  The script needs bash, jq and kubectl (from the pinned image in
  `tools.env` through docker if the runner has none); the Lease name and
  namespace are fixed in it, so every user shares one lock. Keep the job's
  `timeout-minutes` above the 120-minute wait plus the test.

  **Shared and group locks** (story P.2l, ADR-007 rev 8 rule 7):
  `cluster-lock.sh run --shared [--group <g>]... -- <cmd>`. `--shared` joins
  a session on the same Lease (holder `hardened-images/shared`, each member
  and its renewal in the annotation `stakater.com/lock-members`; a member not
  renewed within the duration is dropped; the last out deletes the Lease; no
  new member once the session is 45 minutes old). A whole-cluster taker sees
  the Lease held and waits, as before. `--group <g>` also takes the exclusive
  Lease `openshift-test-group-<g>`, in sorted order, after the session. The
  contract above is unchanged for a caller without options. The daily
  re-test's OpenShift jobs have no concurrency group: each runs through the
  lock with the options `scripts/test-scope.sh --locks` gives its image, at
  most `maxParallel` (`.github/openshift-runners.yaml`) at once, with
  `SMOKE_SCOPE` from `scripts/test-scope.sh`. The janitor, cluster hygiene
  and build-certify's level 2 keep the group and the whole-cluster lock. The command gets
  `CLUSTER_LOCK_MODE` (`exclusive`, `first` or `member`); a `member` never
  sweeps (`smoke-sweep.sh` skips), because the session's other members are
  running; the first member swept, and each job removes its own run.

  **What a parallel run checks** (ADR-007 rev 8 rule 6, `SMOKE_SCOPE` of
  `scripts/smoke-test.sh`, from `scripts/test-scope.sh`): `serial` keeps the
  whole-cluster before/after check; `namespaced` runs the deploy, the pod,
  the functional test and the cleanup as the project's ServiceAccount
  `smoke-tester`, bound to `admin` there only (impersonated with
  `kubectl --as`), fails unless it can create no cluster-scoped object, and
  checks only what carries the run label; `scoped` keeps the whole-cluster
  check of only what is attributable to the run (its run label, a name with
  its project's, a Helm release, a subject or service in its project, a CRD
  or custom resource of its groups).

  ⚠️ Not yet run on the cluster with cluster-admin: the first runs
  will show which images' tests need changes for restricted-v2, and which
  cluster-scoped objects OpenShift itself changes during a run (see
  `scripts/leftovers-allowed.txt`). What runs left before they labelled
  what they make, and webhook configurations whose service is gone, are
  listed by `scripts/cluster-hygiene.sh` (story P.2i, workflow
  `cluster-hygiene`, dispatched by hand, a dry run unless asked) and removed
  only once a person has read the list. Runs label what they make
  `stakater.com/smoke-run=<run>` and `stakater.com/test-owner=hardened-images`.

  **When a leftover is stuck deleting.** A delete is only a request: an
  object with a finalizer stays, "Terminating", until the controller that
  owns the finalizer releases it, and if that controller is gone it stays
  for good. Seen 2026-12-10: a provider's `ProviderConfig` kept its
  finalizer after the provider was removed, and held its CRD and its
  namespace; every run printed them as swept, and a day later the CRD
  failed the CRD guard of every Crossplane image (the finalizer was
  `in-use.crossplane.io`; the cluster's admin removed it by hand on
  2026-12-11). Since then the smoke test deletes what the functional test
  made of a package's kinds while the package still runs, before the
  mutation check replaces it, and the cleanup removes a finalizer only when
  nothing is left to release it (`crossplane_delete_resources`,
  `scripts/lib.sh`); the sweep waits for its deletes and prints
  `still terminating - <object> (finalizers: ...)` for what stays; the CRD
  guard fails a run whose test would install over such a CRD; and
  `cluster-hygiene` lists it with the finalizers, and lists a CRD of a
  group our tests install that something else manages as `person`, never
  as removable. Since story P.2l step 1 (ADR-007 rev 8 rule 4) the sweep,
  at the start of every OpenShift run and in the nightly janitor, frees
  what it can prove is ours: for a held CRD, and for each CRD a held
  `smoke-*` namespace names, it removes the finalizers of the custom
  resources in a `smoke-*` namespace, or cluster-scoped of a CRD with our
  run label, with no other test owner's label, while no pod is running or
  pending that could release them, and prints `cleared - <resource> ...`
  for each; it also deletes every webhook configuration whose service is in
  a `smoke-*` namespace (Kyverno registers them at run time, without our
  label). What it cannot prove ours stays `still terminating`, and a person
  with cluster-admin clears it, after reading what holds it:

  ```bash
  # 1. Read only: what is being deleted, and what holds it.
  kubectl get namespaces,customresourcedefinitions -o json | jq -r '.items[]
    | select(.metadata.deletionTimestamp != null)
    | "\(.kind)/\(.metadata.name)  since \(.metadata.deletionTimestamp)  "
      + ([.status.conditions[]? | select(.status == "True") | .message] | join("; "))'
  # 2. Read only: the custom resources of a stuck CRD, and their finalizers.
  #    Continue only if every one is in a smoke-* namespace.
  kubectl get <crd name> -A -o json | jq -r '.items[]
    | "\(.metadata.namespace // "-")/\(.metadata.name)  \(.metadata.finalizers // [] | join(","))"'
  # 3. Release each of them; its CRD and its namespace then finish on their own.
  kubectl -n <smoke-namespace> patch <crd name>/<name> --type=merge -p '{"metadata":{"finalizers":null}}'
  # 4. Read only: nothing is left (no output).
  kubectl get namespaces,customresourcedefinitions -o json | jq -r '.items[]
    | select(.metadata.deletionTimestamp != null) | .metadata.name'
  ```

  Never remove the finalizer of the CRD itself or of the namespace
  (`customresourcecleanup.apiextensions.k8s.io`, `kubernetes`): that leaves
  their content in etcd with nothing to serve it.
- **Pull-request runs are not in the history.** Only publish runs and
  daily re-tests of published releases are kept.
- **One architecture.** amd64 only.

## How it improves: story T.2

T.2 (`docs/roadmap.md`, plan in `docs/planning/t2-proven-images-next-level.md`)
takes the list above in order of value:

1. **Every functional test must fail against an image that does nothing**,
   checked in CI on every run, not once by hand.
2. **Upgrade tests**: the previous published release, then the new build,
   with data and API still working.
3. **A test harness with named cases and reports**, chosen by a spike
   (below), so each case passes or fails by name and the report feeds the
   signed result.
4. **Upstream charts with our image, and `helm test`**, for every image
   whose upstream ships a chart.
5. **Scenario parity with Hummingbird** for the images it also ships,
   starting with etcd.
6. **A product payload test**: a nightly SCO install on kind from approved
   images only, then SCO's own checks.
7. **OpenShift** for every image: make each image's test pass under
   restricted-v2 and leave nothing behind (P.2b level 2).

### Choosing the harness

Looked at on 2026-12-03 (`docs/references.md` §12):

| Option | What it is | For us |
|---|---|---|
| Keep plain bash | What we have | Cheapest, but no named cases, no reports, each script reinvents waits and asserts |
| **bats-core** (MIT, 6.4k stars, released 2026-07) | Bash test framework: named cases, setup and teardown, `--formatter junit` | Our tests are bash already; adds structure and reports without a rewrite. Hummingbird's model with a standard tool |
| Kyverno Chainsaw (Apache-2.0) | Declarative Kubernetes tests in YAML, assertions, cleanup, reports | **Dormant**: one commit since May 2026, last release 2026-05-06. Most of our checks (HTTP, SQL, exec) would be `script` steps anyway |
| KUTTL (Apache-2.0, released 2026-11-19, active) | Declarative Kubernetes steps and asserts, Chainsaw's predecessor | Asserts Kubernetes objects well; our functional checks are mostly not object state |
| sigs.k8s.io/e2e-framework, Ginkgo (Go) | `go test` suites for Kubernetes; OpenShift's own e2e is Ginkgo | Typed, parallel, JUnit. Worth it for the product payload and upgrade tests, too heavy for a per-image check |
| Chainguard terraform-provider-imagetest (MPL-2.0) | Chainguard's own harness, Terraform-driven | Self-described "work in progress", 5 stars: not for us |
| container-structure-test, goss | Structure checks of an image | We cover structure already |

**Proposal, to be decided by the spike:** per-image tests in **bats-core**
(named cases, JUnit, our helpers as a shared library), and the product
payload and upgrade tests in **Go with sigs.k8s.io/e2e-framework**. The
spike converts two images (pushgateway, simple; cloudnative-pg, complex)
and writes the first payload test, then the choice is recorded by revising
ADR-010.
