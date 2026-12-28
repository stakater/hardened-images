# C.3 — a Redis chart written by the factory, on our own Redis image, proven at every level

Story: `docs/roadmap.md` C.3 (👍 Approved by the owner 2026-12-23). Driver: the
owner's decision of 2026-12-23 — "we need to build Redis! some customers want
Redis and that's it! all approved and get it built! i want redis helm chart
which is battle tested and which works perfectly and has tons of automated tests
on different levels … you should look into existing implementations; find their
short comings; and then build on top the best possible helm chart" — and his
decision of the same day that a chart the factory publishes is **private, the
same as the packages** (ADR-012 revision 5, PR #790). Jira: epic SA-10535; the
Redis image SA-10461 (owner's decisions recorded there 2026-12-23: why Redis,
`admission.catalogue`, AGPL-3.0-only signed off); the exporter image SA-10696
(filed with this plan); HAProxy SA-10618; the shared chart checks SA-10550.

Evidence base: a survey of every Redis chart with more than a handful of users,
done on 2026-12-23 from each chart's own source (default branch, shallow clone),
its issues (ranked by reactions and comments), Artifact Hub and Docker Hub. Its
findings are summarised under "Prior art" with their links, and each design
requirement below (R1 to R16) cites the shortcoming it answers. **No chart was
installed in that survey**: every behaviour claim about another chart comes from
its source, issues and docs, not from a run.

## Why (one paragraph)

Some customers want Redis itself, not Valkey (owner, SA-10461), and a customer
does not deploy an image, they deploy a chart, which decides which image runs.
For Redis there is no chart worth wrapping. Redis Ltd publishes none for Redis
Open Source. Since 2025, Bitnami's free chart defaults to `:latest` images, its
public tests were deleted (2025-10-01), its `redis-cluster` image has no tags,
and the published 24.x–28.x charts have no matching public source that the
survey found. The community charts either ship authentication off, fix the UID
(which OpenShift's `restricted-v2` refuses), co-locate Sentinel with the data it
votes about, or have one maintainer and open bugs of the "never comes back after
a full stop" kind. **None of the seven charts studied tests failover,
durability, upgrade or OpenShift in public CI.** The gap is not a feature list;
it is evidence. So the factory writes the chart, on its own image, and the tests
are the larger half of the work.

## Governing constraints

- **ADR-012 revision 6 (written in step 1, must be accepted before step 2
  merges).** Revision 4 left the third case, "a service with no upstream chart
  at all", undecided, named Redis 8 as its first instance, and noted that rules
  5 and 12 depend on an upstream to wrap. Revision 6 decides it: the factory may
  write a chart from scratch, as `charts/<name>/`, when no upstream chart passes
  the bar this plan sets out, with rule 5 (upstream pin) replaced by "the chart's
  source is this repository at the tag of its release", rule 12 (no forks) moot,
  and the ledger recording design choices and their reasons instead of
  overrides. Revision 6 builds on revision 5 (PR #790), so **step 1's PR merges
  after #790**.
- **ADR-012 rule 6:** every image the chart can run is an approved digest and
  the chart's **default**. An image the factory does not build has its part off
  in the defaults, recorded in the ledger. No `:latest`, no tag-only reference.
- **ADR-012 rules 7 and 8:** one digest-only image list (`helm.sh/images` in
  `Chart.yaml`), each entry `render` or `hook`, checked both ways against the
  render (SA-10550).
- **ADR-012 rule 10:** the offline policy gate on the rendered chart, fail
  closed: restricted pod security, read-only root filesystem, no tag-only image,
  no service-account token where the API is not used, **no fixed `runAsUser`,
  `runAsGroup` or `fsGroup` in the defaults** (SA-10550).
- **ADR-012 rule 11:** install and upgrade with no route to the internet, on
  kind and on OpenShift under `restricted-v2`.
- **ADR-012 rule 14:** no Red Hat chart certification is attempted here (see
  "Out of scope").
- **ADR-012 rule 15 / ADR-002 rule 8:** `linux/amd64` only.
- **ADR-012 rule 23:** the image declares the chart (`charts:` in the Redis
  image's `image.yaml`, a `local:` entry per scenario, the form SA-10572 added in
  PR #586), so `scripts/chart-test.sh` installs it in every pipeline of that
  image.
- **ADR-012 rule 25 (revision 5):** published private on GHCR as an OCI chart,
  never `staging.visibility: public`; customers get it from the distribution
  channel with its images (story DS). The catalogue site may list it with no pull
  address.
- **ADR-012 rule 22:** the chart carries no entitlement and no licence check.
- **ADR-010:** every claim follows from a recorded run: "passes the chart test on
  kind under restricted pod security with no route to the internet", or "passed
  on OpenShift <version> on <date>" for a digest whose history holds that run.
  Never "works", "battle tested" or "certified" in any file, release note or
  catalogue text — the owner's goal is the test evidence, and the evidence is
  what we may say.
- **ADR-010 decision 10:** per-scenario functional tests in **bats** (the pinned
  `BATS_IMAGE`, `scripts/bats.sh`); failover, chaos and durability scenarios in
  **Go with `sigs.k8s.io/e2e-framework`** in `tests/e2e`. Chainsaw and KUTTL were
  declined there (`docs/testing.md`, "Choosing the harness") and are not
  reintroduced here, although the OT operator uses Chainsaw.
- **ADR-010, the do-nothing stand-in:** every functional test must fail with the
  Redis image replaced by UBI minimal, and pass twice in a row on the real one.
- **ADR-002 rev 22 / SA-10461:** Redis is in the catalogue as a product of its
  own (`admission.catalogue`), AGPL-3.0-only signed off by the owner on
  2026-12-23. The chart contains no Redis source; its own licence is open
  question 1.
- **CLAUDE.md invariants 4, 6, 8; boundaries:** digests only; no invention (each
  pattern below has a reference, or is named as a risk); claims match evidence;
  secrets by reference only — no password in a values file, an argument, a
  ConfigMap or a log; merging to `main` publishes; this repository is public, so
  no customer and no private repository is named.
- **CLAUDE.md, CI:** the organisation's runners are shared and capped at 6 jobs
  per run (`max-parallel: 6`, DX.5), and CI runs only what a change affects
  (`scripts/pr-images.sh`).

## Prior art

New section **`docs/references.md` §32, "Redis charts and what they lack"**,
written in step 1 from the survey of 2026-12-23. Its content, in short (counts
as returned that day):

| Chart | What we copy | Shortcoming we answer |
|---|---|---|
| [bitnami/redis](https://github.com/bitnami/charts/tree/main/bitnami/redis) (Apache-2.0; 507 Artifact Hub stars) | Feature breadth: auth on by default with `existingSecret` and ACL users, NetworkPolicy on by default, client and replication TLS. Its **deleted** tests as the model for ours: goss (set a key on the master, read it on every replica; `ROLE`; disabled commands; UID not the default) and Ginkgo (write, `rollout restart`, key survives) at [.vib/redis e7fd69ab](https://github.com/bitnami/charts/tree/e7fd69ab/.vib/redis) | Free tier `tag: latest`, `digest: ""` ([#35164](https://github.com/bitnami/charts/issues/35164)); tests removed ([#36275](https://github.com/bitnami/charts/pull/36275)); old versions pruned from the index ([#10539](https://github.com/bitnami/charts/issues/10539), 237 reactions); Sentinel as a sidecar with IP identity and shell bootstrap — [#3700](https://github.com/bitnami/charts/issues/3700) stale IP, [#5347](https://github.com/bitnami/charts/issues/5347) all pods master at install, [#6165](https://github.com/bitnami/charts/issues/6165) no new master, [#9689](https://github.com/bitnami/charts/issues/9689) TILT, [#7283](https://github.com/bitnami/charts/issues/7283) crash loop after eviction, [#5181](https://github.com/bitnami/charts/issues/5181) no recovery after all nodes reboot; Cluster that never forms ([#12901](https://github.com/bitnami/charts/issues/12901), 74 comments); Sentinel + ACL probes NOAUTH ([#36237](https://github.com/bitnami/charts/issues/36237), closed not planned); OpenShift UID handling that only works when the API server is reachable at render; a `kubectl` image and pod-patch RBAC in the Sentinel path |
| [dandydev/redis-ha](https://github.com/DandyDeveloper/charts/tree/master/charts/redis-ha) (Apache-2.0; embedded in Argo CD's HA install) | HAProxy in front of Sentinel so plain clients reach the master; `ct install` on two kind versions | Auth off by default; no `readOnlyRootFilesystem`; no digest field; a split-brain "fix" sidecar that exists because split brain happened ([#283](https://github.com/DandyDeveloper/charts/issues/283), [#121](https://github.com/DandyDeveloper/charts/issues/121)); Sentinel 100 % CPU after rolling update ([#389](https://github.com/DandyDeveloper/charts/issues/389)); replica never returns after resilience testing ([#399](https://github.com/DandyDeveloper/charts/issues/399)); `helm test` only runs `INFO`; bus factor 1 |
| [OT-CONTAINER-KIT/redis-operator](https://github.com/OT-CONTAINER-KIT/redis-operator) (Apache-2.0) | The best open-source **scenario list**: setup per topology, ACL user, Sentinel TLS, Sentinel read-only root, Cluster restart, unreadable `nodes.conf`, scaling, version compatibility; Grafana dashboards | Failover leaving no master ([#1403](https://github.com/OT-CONTAINER-KIT/redis-operator/issues/1403)), old master stuck Terminating ([#1544](https://github.com/OT-CONTAINER-KIT/redis-operator/issues/1544)); patching lag on a CVSS 10 ([#1556](https://github.com/OT-CONTAINER-KIT/redis-operator/issues/1556)); backup requested since 2024 ([#1017](https://github.com/OT-CONTAINER-KIT/redis-operator/issues/1017)); CRDs and a cluster-scoped controller |
| [valkey-io/valkey-helm](https://github.com/valkey-io/valkey-helm) (BSD-3-Clause; we wrap it in C.2) | `values.schema.json`; fail-closed `fail` on bad combinations; **helm-unittest at scale (493 cases)**; `UPGRADE.md` per major | Auth off by default; fixed UID 1000; no install on any cluster in CI; Valkey, not Redis |
| [CloudPirates redis](https://github.com/CloudPirates-io/helm-charts/tree/main/charts/redis) (Apache-2.0) | **Images by digest by default**; all four topologies in one chart; install scenarios with `*.verify.yaml` checks | Full Cluster stop never recovers ([#1924](https://github.com/CloudPirates-io/helm-charts/issues/1924), open); TLS readiness and discovery bugs ([#876](https://github.com/CloudPirates-io/helm-charts/issues/876), [#1115](https://github.com/CloudPirates-io/helm-charts/issues/1115)); no failover, chaos or upgrade tests; 0.x, bus factor about 1 |
| groundhog2k redis (MIT) | — | No auth values; `ct lint` only |
| Chainguard and Docker Hardened Images Redis charts (commercial) | The market we sell into: hardened images inside a chart | ⚠️ Both look derived from Bitnami's chart (resource names, `kubectl`/`os-shell` images); neither page says. Verify by pulling each chart before any comparison is published |

And for the tests:

- **Redis's own docs**: Sentinel needs at least three instances in independent
  failure domains; hostnames through `resolve-hostnames` and
  `announce-hostnames` (since 6.2); Sentinel "does not guarantee that
  acknowledged writes are retained during failures"
  ([Sentinel](https://redis.io/docs/latest/operate/oss_and_stack/management/sentinel/));
  a master with persistence off that restarts empties every replica
  ([replication](https://redis.io/docs/latest/operate/oss_and_stack/management/replication/));
  `cluster-announce-hostname` and `cluster-preferred-endpoint-type` (redis.conf
  of 8.12.2).
- **Jepsen's method** for measuring lost acknowledged writes under partition
  ([Redis, 2013](https://aphyr.com/posts/283-call-me-maybe-redis);
  [Redis-Raft, 2020](https://jepsen.io/analyses/redis-raft-1b3fbf6)).
- **CloudNativePG's e2e failover suite**
  ([tests/e2e](https://github.com/cloudnative-pg/cloudnative-pg/tree/main/tests/e2e))
  as the model of a data store's failover tests on kind; Redis's own Sentinel
  test suite ([tests/sentinel](https://github.com/redis/redis/blob/unstable/tests/sentinel)).
- **helm-unittest** ([helm-unittest](https://github.com/helm-unittest/helm-unittest)),
  **kubeconform** ([kubeconform](https://github.com/yannh/kubeconform)),
  `promtool test rules` (Prometheus), `redis-benchmark` (ships with Redis).
- **This repository**: story T.3's harness (`scripts/chart-test.sh`,
  `chart-deploy.sh`, `chart-postrender.sh`, `charts:` with `local:`), the
  Valkey chart of C.2 (PR #586) as the worked example of a factory chart and its
  ledger, `tests/e2e` (e2e-framework, `make e2e`, nightly `e2e.yaml`),
  `scripts/smoke-openshift.sh` and the daily re-test.

**Gaps with no reference, named as risks (ADR-002 rule 7):** the bootstrap
rule of R5 is ours (the references describe the failure, not a chart that gets
it right); so is the render-time refusal of persistence off with replicas
(valkey-helm refuses the same thing, which is the nearest reference).

## Design

### Decision 1: written from scratch, not wrapped

Wrapping needs an upstream that is right on the things a wrapper cannot change.
A wrapper can change values; it cannot change where Sentinel runs, how a node
decides who is master, or what the tests are. The survey's candidates:

| Candidate | Why not wrapped |
|---|---|
| Bitnami | Its HA design (Sentinel sidecar, IP identity, shell bootstrap, `kubectl` labelling) is the root of the failover bugs above, and no value changes it; the source of the published 28.x chart could not be found; Broadcom's direction since 2025 makes it a dependency we cannot plan on |
| redis-ha | Sentinel sidecar; no Cluster; bus factor 1; read-only root not offered |
| CloudPirates | Closest on paper (digests, four topologies), but 0.x, one maintainer, and the open full-stop bug is in its Cluster design |
| valkey-helm | Valkey's chart: calls `valkey-server` and `valkey-cli`, no Cluster |
| OT operator | An operator (CRDs, cluster-scoped controller); a product shipping Redis as a dependency may not be allowed to install one. Out of scope, see below |

So the chart is ours, **ADR-012's third case**, and step 1 writes revision 6
for it. A chart rather than an operator: no CRDs, nothing cluster-scoped, it
installs in a namespace an ordinary tenant owns, and Sentinel (or Cluster's own
gossip) is already the controller that reacts to failures. What a chart cannot
do between reconciles is done by init containers and `preStop` hooks, and every
one of them is a tested scenario below.

### Layout

```
charts/redis/chart.yaml              the ledger (ADR-012 rule 21, revision 6 form):
                                     kind: chart, source: stakater (no upstream),
                                     the image list, every design choice with the
                                     shortcoming it answers (R1..R16), policy exceptions
charts/redis/chart/Chart.yaml        name redis ⚠️ (open question 2), version 0.1.0,
                                     appVersion = the Redis version of the default image,
                                     annotation helm.sh/images (rule 7), no dependencies
charts/redis/chart/values.yaml       the defaults: our digests, the secure posture
charts/redis/chart/values.schema.json strict (additionalProperties: false), every value typed
charts/redis/chart/templates/        one file per object kind and topology
charts/redis/chart/files/            the scripts the pods run (POSIX sh, shellcheck'd)
charts/redis/chart/templates/tests/  helm test pods (run by customers and by chart-test.sh)
charts/redis/chart/ci/<scenario>-values.yaml   the install scenarios (below)
charts/redis/tests/unit/*_test.yaml  helm-unittest suites (not packaged: .helmignore)
charts/redis/tests/functional/<scenario>.bats  per-scenario functional tests
charts/redis/tests/rules/*.yaml      promtool tests of the shipped alert rules
charts/redis/README.md, UPGRADE.md   what a customer reads; UPGRADE.md per major
tests/e2e/redis_*_test.go            the nightly failover, chaos and durability suite
```

`chart/` is its own directory for the same reason as Valkey's (`chart.yaml` and
`Chart.yaml` collide on macOS). The chart has **no dependencies**, so
`chart-deploy.sh`'s dependency pin check has nothing to fetch.

### The images (ADR-012 rule 6)

| Image | Used for | Factory image | State on 2026-12-23 |
|---|---|---|---|
| Redis server | `redis-server`, every data pod; `helm test` pods; the backup CronJob (`redis-cli --rdb`); the Cluster create hook (`redis-cli --cluster create`) | `ghcr.io/stakater/ubi/redis-8-12` ⚠️ **name to be confirmed** by SA-10461's pull request | Not built; SA-10461 has the owner's decisions, no pull request yet. **Blocks step 2** |
| Sentinel | `redis-sentinel` (or `redis-server --sentinel`) | the same image | as above |
| Metrics exporter | sidecar `/metrics` | `ghcr.io/stakater/ubi/redis-exporter`, admitted by the owner as `admission.catalogue` (SA-10696, PR #840, merged 2026-12-25) | Published 2026-12-25 as `v1.100.0-1` (`sha256:17d5975a12ea594d2a505cc8c3ee82ae34b542d0a100fc3a0597d19837d838db`); ⚠️ not yet in `approved/images.yaml`: its entry waits in the rolling approved-list pull request (#832, open on 2026-12-25). Until it is approved, and step 8 decides, metrics stay off in the defaults, recorded in the ledger. Earlier, on 2026-12-23: not built. |
| HAProxy | optional master-only endpoint for Sentinel-unaware clients | `images/haproxy`, **SA-10618** (agent-ready) | Not built. Off in the defaults until it is |
| rclone | optional upload of backups to S3-compatible storage | `images/rclone` | ⚠️ check it is published and approved before step 10 |

**Not used, deliberately:** `kubectl`, `busybox`, `os-shell`, any init image
that runs as root (`volumePermissions`), any image that downloads at run time.
Every script runs in the Redis image itself.

**What this requires of the Redis image (comment added to SA-10461):** it ships
`redis-server`, `redis-sentinel`, `redis-cli`, `redis-check-aof`,
`redis-check-rdb` and `redis-benchmark`, and a POSIX `/bin/sh` (the chart's
scripts and probes need it); it runs as an arbitrary UID in group 0 with its
data directory group-writable. If the image's pull request chooses otherwise,
this plan changes before step 2, not around it.

Other Redis lines (8.4, 8.2, 7.2: SA-10541 to SA-10543) run on the same chart by
setting the image; the nightly suite gains one matrix entry per line once each
is published. The chart's defaults follow the newest line only.

### Topologies, and their order

```mermaid
flowchart LR
  subgraph ns[customer namespace]
    C[client] -->|Sentinel-aware| S[(Sentinel StatefulSet x3)]
    C -->|plain client, optional| H[HAProxy Deployment x2]
    H -->|role:master check| R0
    S -. monitors .-> R0[redis-0 master]
    S -. monitors .-> R1[redis-1 replica]
    S -. monitors .-> R2[redis-2 replica]
    R0 -->|replication, hostnames| R1
    R0 -->|replication, hostnames| R2
    B[backup CronJob] -->|redis-cli --rdb from a replica| PVC[(backup PVC / S3 via rclone)]
  end
```

`architecture` is one of `standalone` (the default ⚠️ open question 3),
`replication`, `sentinel`, `cluster`. Changing it on an existing release is
refused (R3). Built in this order, one step each, because each builds on the
last and Sentinel is the HA most users ask for: standalone → primary/replica →
Sentinel → Cluster.

### Requirements, each traced to a shortcoming

**Images and supply chain**

- **R1. Factory images only, by digest, as defaults.** `image.registry`,
  `.repository`, `.digest` (required, `sha256:` pattern in the schema) and an
  informational `.tag`; the reference rendered is `registry/repository@digest`.
  `global.imageRegistry` rewrites the registry for a mirror. → Bitnami's free
  `:latest`; redis-ha, valkey-helm and groundhog2k have no digest field; Bitnami
  and Chainguard need a `kubectl` image.
- **R2. Published, signed, never deleted.** The chart's OCI artifact is built
  from this repository at its release tag, signed with cosign, with the
  test-result attestation of the run that published it, private (rule 25). A
  published version is never removed or re-pushed (ADR-002 rule 3). → Bitnami's
  unclear published source ([#36274](https://github.com/bitnami/charts/pull/36274)),
  index pruning ([#10539](https://github.com/bitnami/charts/issues/10539)).

**Topology and HA**

- **R3. Four explicit topologies, one chart; a topology change is refused.**
  The topology is stamped in a ConfigMap; a `lookup` at render compares it and
  `fail`s on a change. ⚠️ `lookup` returns nothing under `helm template` and in
  Argo CD, so the guard only works for `helm upgrade`; the resource names also
  differ per topology, so a change cannot silently reuse another topology's
  volumes. → split Bitnami charts; no Cluster in redis-ha or valkey-helm.
- **R4. Sentinel is its own StatefulSet**, three by default, with
  `topologySpreadConstraints` across nodes (hard, `DoNotSchedule`, and
  zone-spread when the cluster labels zones), its own PDB (`maxUnavailable: 1`),
  its own small PVC for `sentinel.conf` (Sentinel rewrites it; it must outlive a
  restart). Hostnames throughout: `resolve-hostnames yes`,
  `announce-hostnames yes`, `replica-announce-ip` set to the pod's headless-DNS
  name, `sentinel announce-hostnames`. → Sentinel sidecars and IP identity behind
  Bitnami #3700, #6165, #7283 and redis-ha #283, #121.
- **R5. A bootstrap that cannot elect two masters.** Each Redis pod's init
  script, before `redis-server` starts:

  ```mermaid
  sequenceDiagram
    participant P as redis-N init
    participant S as Sentinels (headless DNS)
    participant Q as peers redis-0..n
    P->>S: SENTINEL get-master-addr-by-name <set>
    alt a majority of reachable Sentinels name the same master M
      P->>P: replicaof M (or start as master if M is this pod)
    else no Sentinel knows a master
      P->>Q: ROLE on every reachable peer
      alt a peer reports role master
        P->>P: replicaof that peer
      else none, and this is ordinal 0 with no data, or the reachable member with the highest replication offset
        P->>P: start as master; Sentinels are configured to monitor it
      else
        P->>P: wait and retry (bounded), never self-promote
      end
    end
  ```

  The rule is written in `charts/redis/chart/files/bootstrap.sh`, documented in
  the README, and each branch is a unit-tested script case (bats against stubbed
  `redis-cli`) and an e2e scenario. → all pods master at install
  ([#5347](https://github.com/bitnami/charts/issues/5347)), split brain
  ([redis-ha #283](https://github.com/DandyDeveloper/charts/issues/283)), no
  master after failover ([OT #1403](https://github.com/OT-CONTAINER-KIT/redis-operator/issues/1403)).
  ⚠️ Our own design (no reference implements it correctly); the e2e suite is its
  evidence.

  **Owner's decision, 2026-12-25: "accept ordinal 0 for the Redis chart".**
  The branch "ordinal 0 with no data, or the reachable member with the
  highest replication offset" is built as "ordinal 0" (step 4, as built
  below). Caveat, stated in the chart's docs: after a full stop of every pod
  with no Sentinel state to go by, pod 0 becomes primary even if another pod
  had newer data, so writes pod 0 never received are lost. A later step may
  choose the pod with the highest offset from its data on disk.
- **R6. Cluster mode by hostname.** `cluster-announce-hostname` set to the pod's
  headless-DNS name, `cluster-preferred-endpoint-type hostname`, `nodes.conf` on
  the PVC; the cluster is created once by a post-install hook Job
  (`redis-cli --cluster create`, image list kind `hook`), which is idempotent and
  does nothing if `cluster_state:ok`. Shards and replicas per shard are fixed per
  release in this story (resharding is documented as a manual procedure). → full
  stop never recovers ([CloudPirates #1924](https://github.com/CloudPirates-io/helm-charts/issues/1924),
  [Bitnami #5181](https://github.com/bitnami/charts/issues/5181)), never forms
  ([#12901](https://github.com/bitnami/charts/issues/12901)).
- **R7. Clients find the master.** Sentinel-aware clients get a Sentinel Service
  and a documented connection example per common client library (in the README,
  not tested per library). Plain clients get the optional HAProxy (step 9), which
  checks `role:master` and serves one master-only Service. Without HAProxy there
  is **no** "master" Service: a readiness probe cannot select the master without
  making every replica unready, and labelling the master pod needs a `kubectl`
  image and pod-patch RBAC, which R1 rules out. → [#4082](https://github.com/bitnami/charts/issues/4082)
  (66 comments), [redis-ha #57](https://github.com/DandyDeveloper/charts/issues/57)
  (`READONLY` through a Service that includes replicas).
- **R8. Durability guards.** Defaults: persistence on (PVC), `appendonly yes`,
  `appendfsync everysec`, RDB snapshots on; in `replication`, `sentinel` and
  `cluster`, `min-replicas-to-write 1` and `min-replicas-max-lag 10`. Persistence
  off with any replica `fail`s at render unless
  `persistence.acknowledgeDataLoss: true` is set, and the message quotes Redis's
  own warning. The README states the lost-write bound the e2e suite measures.
  → [Redis replication docs](https://redis.io/docs/latest/operate/oss_and_stack/management/replication/),
  [Sentinel's acknowledged-write caveat](https://redis.io/docs/latest/operate/oss_and_stack/management/sentinel/),
  [Jepsen 2013](https://aphyr.com/posts/283-call-me-maybe-redis).

**Security**

- **R9. Authentication on by default, ACL users per job, secrets by reference.**
  The `default` user is `off`. Users: `admin` (all), `app` (all keys, no
  dangerous commands: `-@dangerous`), `replication` (`+psync +replconf +ping`),
  `sentinel` (the commands Sentinel needs), `probe` (`+ping +info +role`),
  `exporter` (read-only info commands). Passwords come only from a Secret: either
  `auth.existingSecret` (one key per user), or one the chart generates on first
  install and keeps on upgrade (`lookup` plus `helm.sh/resource-policy: keep`).
  ⚠️ `lookup` returns nothing in `helm template` and Argo CD, so a generated
  secret would be regenerated on every render there: the schema and README say
  `existingSecret` is required for any tool that renders without a cluster, and a
  unit test pins that the generated Secret is never re-rendered with a different
  value when one exists. The ACL file is assembled by the init container from the
  mounted Secret into an `emptyDir`; probes and the exporter read
  `REDISCLI_AUTH` from the Secret by environment. No password in args,
  ConfigMaps, annotations or logs. → auth off by default in redis-ha,
  valkey-helm, groundhog2k; Sentinel + ACL NOAUTH in probes
  ([#36237](https://github.com/bitnami/charts/issues/36237)).
- **R10. No UID, restricted everywhere, no detection logic.** Pod level:
  `runAsNonRoot: true`, `seccompProfile: RuntimeDefault`, **no `runAsUser`,
  `runAsGroup` or `fsGroup`**; container level: `readOnlyRootFilesystem: true`,
  `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`;
  `automountServiceAccountToken: false` (nothing calls the API). `runAsNonRoot`
  at **pod** level is a lesson from C.2 (a pod-level context that carries nothing
  let the chart test's own init container be rejected; CI, 2026-12-21).
  `podSecurityContext.fsGroup` is an opt-in value for vanilla Kubernetes storage
  that mounts volumes root-owned (⚠️ risk 2); OpenShift's `restricted-v2` assigns
  one itself. → fixed UIDs in redis-ha (1000), valkey-helm (1000), groundhog2k
  (999), OT (1000); Bitnami's detection that fails under `helm template`.
- **R11. TLS everywhere it can be, as a matrix.** Client, replication
  (`tls-replication`), Sentinel, Cluster bus (`tls-cluster`); certificates from
  an existing Secret, or a cert-manager `Certificate` the chart renders when
  `tls.certManager.issuerRef` is set (the CRD is the customer's). Probes, the
  exporter, `helm test`, bootstrap and the backup Job all speak TLS when it is
  on; `tls.disablePlaintext: true` by default once TLS is on. → TLS probe and
  discovery bugs (Bitnami 23.1.1; [CloudPirates #876](https://github.com/CloudPirates-io/helm-charts/issues/876),
  [#1115](https://github.com/CloudPirates-io/helm-charts/issues/1115)).
- **R12. NetworkPolicy on by default.** Redis port from pods labelled
  `<release>-redis-client: "true"` and from the chart's own pods; Sentinel and
  Cluster-bus ports only between members; metrics port from a configurable
  namespace selector. → off by default in valkey-helm, CloudPirates, redis-ha.

**Operations**

- **R13. Upgrades that fail over first.** PDBs for Redis and Sentinel;
  StatefulSet `RollingUpdate`; a `preStop` hook on a Redis pod that, if it is the
  master, runs `SENTINEL FAILOVER` (Sentinel) or asks a replica for
  `CLUSTER FAILOVER` (Cluster) and waits, within
  `terminationGracePeriodSeconds`, until it is no longer master;
  `persistentVolumeClaimRetentionPolicy` exposed (default `Retain`); `UPGRADE.md`
  per major. → "Fix automatic sentinel failover not triggering on graceful
  shutdown" (Bitnami 23.0.4, 2025-10-24); redis-ha #121, #389.
- **R14. Metrics with alerts that are not empty.** Exporter sidecar (step 8,
  needs SA-10696), `ServiceMonitor`, `PrometheusRule` with default rules: no
  master, more than one master, replication link down, replica lag, memory above
  90 % of `maxmemory`, evictions, AOF or RDB write errors, Sentinel quorum lost,
  Cluster state not ok; a Grafana dashboard ConfigMap. Both CRD objects are
  rendered only when their CRDs exist or are asked for. ⚠️ An observability
  chart Stakater already publishes scrapes this exporter too (SA-10549); which
  one owns the alerts is settled in step 8 before both can be installed. → every
  chart studied ships empty rules; only OT ships dashboards.
- **R15. Backup and restore.** An optional CronJob that takes `redis-cli --rdb`
  from a replica (from the master in standalone) onto a backup PVC, optionally
  uploads with rclone to S3-compatible storage (credentials by Secret
  reference), and keeps N copies; restore is `restore.fromPVC` / `restore.fromS3`
  on a **fresh** release, an init step that loads `dump.rdb` only into an empty
  data directory and refuses otherwise. Cluster backup is per shard and
  documented, restore of Cluster is out of scope. → none of the charts has one
  ([OT #1017](https://github.com/OT-CONTAINER-KIT/redis-operator/issues/1017)).
- **R16. The tests, in public CI, attached to each release.** The pyramid
  below; the published chart carries the test-result attestation of its run.
  → Bitnami removed its tests; valkey-helm never installs; no chart tests
  failover, upgrade or OpenShift.

### The test pyramid

Each level: what it proves, the tool (pinned by digest in `tools.env`), where it
runs, and the prior art.

| Level | What it proves | Tool | Runs | Prior art |
|---|---|---|---|---|
| **Static** | `helm lint --strict`; the schema is strict and every default validates; the render of every `ci/` scenario is valid for Kubernetes 1.34–1.36 and for OpenShift's API (Route-free; `security.openshift.io` not needed); shellcheck on `files/*.sh`; the ledger and image list both ways, digest-only, each image `approved.sh check` (SA-10550's `check-chart.sh`); the offline Kyverno gate of rule 10 | `helm` (`HELM_IMAGE`), kubeconform with pinned schemas (`KUBECONFORM_IMAGE`, new pin), shellcheck (pinned), `scripts/check-chart.sh`, Kyverno CLI | `make verify`: every PR | valkey-helm's multi-version `helm template`; Bitnami's remaining CI (no tag-only image); ADR-012 rules 7, 8, 10 |
| **Unit (template)** | Each value does what it says, **table-driven**: topology × auth × TLS × persistence × metrics. Every forbidden combination fails with its message (persistence off with replicas, topology change, auth off without `auth.acknowledgeNoAuth`, Sentinel with fewer than 3, TLS with no certificate source). Every pod has the R10 context and no UID; every image is a digest; no password string appears anywhere in the render; NetworkPolicy present by default | helm-unittest (`HELM_UNITTEST_IMAGE`, new pin) | `make verify`: every PR | valkey-helm (493 cases), CloudPirates (24 suites, `openshift_test.yaml`) |
| **Script unit** | `bootstrap.sh`, `prestop.sh`, `backup.sh` against a stubbed `redis-cli`: each branch of R5's diagram, failover waits and gives up within the grace period | bats (`BATS_IMAGE`) | `make verify`: every PR | `tests/run.sh` fixture style |
| **Rules unit** | Every shipped alert fires on its series and stays silent on a healthy one | `promtool test rules`, from the factory's `images/prometheus` ⚠️ (check `promtool` is in it; else pin upstream's for the test only) | `make verify` | Prometheus docs |
| **Install, restricted, no internet (kind)** | Each PR scenario installs **from the chart's defaults plus the scenario's values**, under Pod Security `restricted` with the no-internet policy, every pod Ready and on the image under test, `helm test` passes, the functional test passes twice, then fails with the do-nothing stand-in | `scripts/chart-test.sh` (T.3), the image's `charts:` entries (`local: charts/redis/chart`, `values: …/ci/<scenario>-values.yaml`) | The Redis image's PR job, on every PR that touches `charts/redis/` or the image (`pr-images.sh` maps `charts/redis/**` to the images whose `charts:` use it) | `ct install` (redis-ha, CloudPirates); T.3 |
| **Functional per topology** | standalone: write, restart the pod, read; ACL: `app` cannot `CONFIG`, `probe` cannot `GET`, `default` is off. replication: write on master, read on every replica (`WAIT`), replicas refuse writes (`READONLY`). sentinel: every Sentinel names the same master, `SENTINEL FAILOVER` moves it and a write succeeds through the new one, then **one forced master-pod deletion** gives exactly one master within the bound. cluster: `cluster_state:ok`, all 16384 slots covered, a key on each shard via `-c`. TLS: a plain client is refused. The `helm test` pods do the first check of each, so a customer can run them | bats (`charts/redis/tests/functional/<scenario>.bats`), `helm test` pods in the Redis image | With the install, every PR | Bitnami's deleted goss suite (master/replica read, `ROLE`, disabled commands) |
| **Do-nothing stand-in** | The suite fails when Redis is replaced by UBI minimal | `scripts/smoke-test.sh`'s mutation step | Every PR, every scenario | ADR-010 |
| **Failover and chaos (kind, 4 nodes)** | For `sentinel` and `cluster`: kill the master pod; `delete --force --grace-period=0`; master pod stuck Terminating (a finalizer held, OT #1544); stop the master's kind node (`docker stop`); cordon and drain; partition the master from the Sentinel majority and the replicas while a client still reaches it (NetworkPolicy, which the kind cluster already enforces for the no-internet test); 200 ms latency on replication. Each asserts: exactly one master within `down-after-milliseconds + failover-timeout + 10 s`; Sentinel-aware and HAProxy clients reconnect; **no split brain after the old master returns** (every node's `ROLE` agrees, one master); and **lost acknowledged writes are measured** by a writer that logs each acknowledged `SET seq:n` and a checker that reads them back: with `WAIT 1` the loss must be zero, without it the count is recorded in the run's report against the bound R8 documents | Go, `sigs.k8s.io/e2e-framework` (`tests/e2e/redis_failover_test.go`, `redis_partition_test.go`), a writer and checker in the same package; multi-node kind config | **Nightly** (`e2e.yaml`), and on a PR that changes `tests/e2e/redis_*` or `files/bootstrap.sh` / `prestop.sh` | CloudNativePG's e2e; Jepsen's write-loss checker; Redis's `tests/sentinel`; OT's restart suites |
| **Durability** | Data written with AOF `everysec` survives: pod restart, rolling restart, node drain, **full stop and start** (scale to 0 and back; Bitnami #5181, CloudPirates #1924), **every kind node restarted at once**, a Redis patch upgrade and a line upgrade (once two lines are published). Compared by `DBSIZE` and `DEBUG DIGEST`. Backup then restore into a fresh release gives the same `DEBUG DIGEST` | e2e-framework (`redis_durability_test.go`, `redis_backup_test.go`) | Nightly | Bitnami's deleted Ginkgo "rollout restart" test |
| **Upgrade** | `helm upgrade` from the previous published chart version with data and a writer running: no write error beyond one failover window, no PVC or Secret regenerated, data identical | chart-test's `upgradeFrom` (every PR, from the first publish on); e2e-framework from the previous **major** (nightly) | PR and nightly | T.3 `upgradeFrom`; `ct install --upgrade` |
| **OpenShift level 2** | The PR scenarios on the published digest under `restricted-v2`, arbitrary UID, nothing left behind | `scripts/smoke-openshift.sh` / chart-test | Publishing run (gates promotion), daily re-test | ADR-010 rev 4, P.2f |
| **Performance smoke** | Per topology, `redis-benchmark -t set,get -n 100000 -q` from a pod; fails if throughput falls below half of the baseline recorded for the same runner class and the same scenario. Catches configuration mistakes (`appendfsync always`, diskless sync off, a debug log level), never publishes numbers | `redis-benchmark` from the Redis image | Nightly | memtier / redis-benchmark (Redis Ltd) |
| **Observability** | The exporter scrapes with the `exporter` ACL user and with TLS; killing the master makes the "no master" rule fire in a real Prometheus | chart-test scenario (PR), e2e with the factory's Prometheus (nightly) | PR and nightly, from step 8 | redis_exporter; `promtool` |

**What CI runs, and when (6 jobs at most per run):**

- **Every PR touching the chart or the Redis image:** `make verify` (static,
  unit, script unit, rules unit) in `verify.yaml`, plus **one** image job in
  `images.yaml` for the Redis image, whose chart test runs at most **four**
  scenarios in sequence: `default` (standalone, the chart's own defaults),
  `replication` (from step 3), `sentinel` (ACL, and TLS from step 6),
  `cluster` (from step 7). Target: the
  chart part of that job under 15 minutes; if it grows past 20, a scenario moves
  to nightly rather than the job splitting.
- **Nightly:** `e2e.yaml` gains one job `redis-chart` (multi-node kind):
  failover, partition, durability, backup, upgrade from the previous major,
  performance smoke, for `sentinel` and `cluster`, under a 60-minute timeout;
  one matrix entry per published Redis line, capped at 3 so `e2e.yaml` stays at
  or under 6 jobs.
- **Daily re-test and publishing runs:** the PR scenarios on OpenShift (P.2f's
  one-job-per-image shape: the Redis image's job runs them in sequence).

### Steps (one pull request each, in order)

Each step is red first: its checks are written and seen failing before the
chart change. Each ends with `scripts/check-public.sh` and `make verify` green
and the PR's own pipeline green.

1. **ADR-012 revision 6, and the prior art.** Revision 6 (copy revision 5 to
   `docs/adr/archive/ADR-012-hardened-helm-charts.v5.md` first, ADR-001):
   decides the third case — a chart written here when no upstream passes; the
   ledger form for it (`source: stakater`, design choices with their reasons, the
   image list, exceptions); rule 5 replaced by "built from this repository at the
   release tag"; rule 12 moot; the chart's version scheme (semver of its own,
   `appVersion` the Redis version of the default image); everything else (6 to
   11, 14 to 16, 21 to 27) applies unchanged. Remove the "Not doing" line that
   excludes Redis and update the cases table. Add `docs/references.md` §32 from
   "Prior art" above. Add the chart's licence row to `docs/licences.md`, "Helm
   charts", once the owner answers open question 1. Docs only. **Merges after
   PR #790.**
2. **The skeleton: standalone, static and unit harness.** Needs SA-10461's image
   published and approved (its digest is the default). `charts/redis/` with the
   ledger, `Chart.yaml` (image list), `values.yaml`, strict schema, standalone
   templates (StatefulSet of 1, headless and client Services, ConfigMap,
   Secret, NetworkPolicy, PDB off for 1), R1, R8 (standalone part), R9, R10,
   R12; `helm test` pod. New pins in `tools.env`: `HELM_UNITTEST_IMAGE`,
   `KUBECONFORM_IMAGE` (and its schema source pinned at a commit ⚠️ offline
   availability to check). `make verify` gains a `charts` target: lint,
   schema, kubeconform, unit, shellcheck, and SA-10550's `check-chart.sh` if it
   has merged — otherwise this step writes the rules it needs (ledger parses,
   image list both ways, digest only, `approved.sh check`), red first in
   `tests/run.sh`, and SA-10550 extends them. The Redis image's `image.yaml`
   gains `charts:` with the `default` scenario (and loses its `chartsWaiver`).
   *As built (2026-12-24, SA-10535):* `scripts/check-chart.sh` (the rules,
   red first in `tests/run.sh`; SA-10550 had not merged), `make check-charts`
   in `make verify`; pins `HELM_UNITTEST_IMAGE` (the newest Helm 3 image,
   3.21) and `KUBECONFORM_IMAGE`; kubeconform reads yannh/kubernetes-json-schema
   at a pinned commit over the network, which has schemas up to 1.34 only, so
   it checks 1.34.12 and that commit's `master` (⚠️ no 1.35 or 1.36 schemas
   of their own). Users `admin`, `app`, `probe` (the others come with their
   topologies); the ACL file is written by `files/acl.sh` with each password's
   SHA-256. The chart test runs a pull request's build, which kind loads by
   tag only, so the chart has `image.allowTagOnly` (off by default) and the
   scenario's values live in `images/redis-8-12/charts/default-values.yaml`
   (rule 36 keeps values files in the image directory). Built on PR #586's
   local-chart support of `chart-deploy.sh`, merged into the branch until
   #586 merges.
3. **Primary/replica.** `architecture: replication`; R8's render-time guard and
   `min-replicas-*`; the `replication` ACL user; read-only replicas; PDB.
   PR scenario `replication`, functional `replication.bats`; unit cases for the
   guard.
   *As built (2026-12-25, SA-10535):* one StatefulSet, ordinal 0 the master
   and `replication.replicas` (2) replicas of it by its headless-DNS name;
   `files/replication.sh` (an init container) writes each pod's `replicaof`,
   `masteruser replication` and `masterauth` into the in-memory file
   `redis.conf` includes (Redis must send the password, so it is in that file
   and nowhere else). With no failover in this topology the master is always
   ordinal 0, so the client Service selects it by
   `statefulset.kubernetes.io/pod-name` and `<fullname>-read` selects every
   pod; Sentinel (step 4) has no master Service, as R7 says. A replica is
   ready only with `master_link_status:up` (`files/probe.sh`), so the read
   Service and `helm test` wait for the sync. A soft spread over nodes by
   default (a hard one would refuse a one-node cluster). The R8 refusal quotes
   Redis's replication docs (read 2026-12-25 from `redis/docs`,
   `content/operate/oss_and_stack/management/replication.md`); the replication
   user's three commands are Redis's ACL docs' (`security/acl.md`).
   **One harness change, against "What is NOT changing":** the do-nothing
   stand-in could not replace a StatefulSet of several pods, because a
   rolling update stops at the first stand-in pod (never Ready) and leaves
   the others on the image under test, so `wait_until_replaced` timed out.
   `scripts/smoke-test.sh` now switches a replaced StatefulSet to `OnDelete`
   (as it switches a Deployment to `Recreate`) and deletes its pods that run
   the image; red first in `tests/run.sh`. It changes a script every image's
   test runs, so this step's pull request runs every image once.
4. **Sentinel.** R4, R5, R7 (Sentinel-aware part), R13 (Sentinel `preStop`). The
   `bootstrap.sh` and `prestop.sh` script-unit cases come first. PR scenario
   `sentinel` with the one forced failover.
   *As built (2026-12-25, SA-10535):* `architecture: sentinel` is now the
   default (open question 3). Redis pods start in parallel (`Parallel`), each
   deciding its role in `files/bootstrap.sh`; one deviation from R5's
   diagram: "ordinal 0 with no data, or the member with the highest
   replication offset" became "ordinal 0". Before any server runs no
   member's offset can be asked, and in a full stop with no Sentinel state
   every other ordinal waits in its bootstrap, so the offset rule would
   deadlock. Sentinel state on its volume (`files/sentinel.sh`) is what
   normally decides after a full stop. Redis's configuration is assembled
   into a writable in-memory file because Sentinel runs `CONFIG REWRITE` on
   the pods it reconfigures. Authentication on Sentinel too: its default
   user off, `admin` and `sentinel` superusers, `app` with the
   client-discovery commands Redis's Sentinel docs list
   (`content/operate/oss_and_stack/management/sentinel.md`, read
   2026-12-25), `probe`. The Redis-side `sentinel` user has exactly the
   commands Redis's ACL docs list. ⚠️ The `sentinel` password is in
   `sentinel.conf` on the Sentinels' volumes (Sentinel must send it). The
   functional test (`sentinel.bats`) fails over four ways: `SENTINEL
   FAILOVER`, a master paused past `down-after-milliseconds` (`CLIENT
   PAUSE`), a graceful delete (the preStop hand-over) and a forced
   delete. ⚠️ Check 5's negative run (the forced failover with one Sentinel)
   needs a cluster and is not recorded yet.
5. **The nightly suite.** Multi-node kind config for e2e, `tests/e2e/redis_*`:
   failover, partition, lost-write measurement, durability, performance smoke;
   the `redis-chart` job in `e2e.yaml`. Red first: each scenario run once against
   a deliberately broken chart (Sentinel quorum 1 with two Sentinels; persistence
   off with `acknowledgeDataLoss`) and seen failing, recorded in the PR.
   *As built (2026-12-28, SA-10535):* `make e2e-redis` (`scripts/e2e.sh`
   with `E2E_WORKERS=4`: a control plane and four workers on the pinned
   `KIND_NODE_IMAGE`, the GHCR login mounted into each node) and job
   `redis-chart` of `e2e.yaml`; `make e2e` now skips `TestRedis*`. The
   chart is rendered by `scripts/e2e.sh` with the pinned Helm, once per
   test namespace, from its defaults plus `auth.existingSecret` (the tests
   make the Secret, so a second render keeps the passwords), and the tests
   create the render's objects (no Helm in the Go image; the upgrade sets
   the StatefulSets' image, as `helm upgrade` with a new `image.digest`
   does). Four tests: `TestRedisFailover` (forced delete of the master pod;
   drain of its node), `TestRedisPartition` (the master cut off by
   NetworkPolicy from Sentinels and replicas, the writer still reaching
   it; the old master must answer `NOREPLICAS`, and be a replica after the
   heal), `TestRedisDurability` (2000 keys through a rolling restart and a
   full stop and start), `TestRedisUpgrade` (Redis 8.4 to 8.12, the
   approved `redis-8-4` and `redis-8-12`: a line upgrade; the chart-version
   upgrade starts with the first publish). A writer pod on the control
   plane logs every acknowledged write three ways: with `WAIT` for every
   replica, with `WAIT 1`, and without. The checker
   (`internal/redis/writes.go`, self-tested, check 6) requires no loss of
   a write every replica acknowledged and, without `WAIT`, losses only from
   1 s before a fault to `min-replicas-max-lag` + 2 s after (the bound now
   in the chart's
   `README.md`). Red: the plan's "quorum 1 with two Sentinels" is refused by
   the schema, so the failover and partition red is `architecture:
   replication` (`tests/e2e/testdata/redis-red-no-sentinel.yaml`, nothing
   fails over), durability's is `redis-red-no-persistence.yaml`, and the
   upgrade's is Redis 8.12 replaced by the do-nothing image; all three are
   inputs of `e2e.yaml`'s manual run. Not in this step: the kind node
   stopped (`docker stop`) and every node restarted (the Go tests have no
   engine; they need one more harness change), 200 ms replication latency,
   the performance smoke (no baseline recorded yet), the Cluster cases
   (step 7) and HAProxy clients (step 9).
   **Finding, against this plan's "with `WAIT 1` the loss must be zero":**
   the first run (`e2e.yaml` run 52286564729, 2026-12-28) lost writes a
   replica had acknowledged with `WAIT 1`: 173 of 8429 in the partition,
   168 of 8985 in the upgrade, about the last second before the master
   changed. With two replicas, Sentinel may promote the one that had not
   acknowledged them. The suite now gates on `WAIT <replicas>` and measures
   `WAIT 1` without gating, and the README says `WAIT 1` is not safe.
6. **TLS.** R11 for client, replication, Sentinel; the unit matrix with ACL; the
   PR `sentinel` scenario turns TLS on (certificates from a Secret the test's
   `preInstall` makes with `openssl` on the runner). Cluster bus TLS lands in
   step 7.
7. **Redis Cluster.** R6, R13 (Cluster `preStop`), the create hook; PR scenario
   `cluster`; nightly Cluster failover, full stop/start and node-restart cases.
8. **Metrics.** Needs SA-10696 published. R14: exporter sidecar, ServiceMonitor,
   PrometheusRule, dashboard, `promtool` tests; settle SA-10549's ownership
   question first.
9. **HAProxy for Sentinel-unaware clients.** Needs SA-10618 published. R7's
   second half; nightly clients through HAProxy in every failover case.
10. **Backup and restore.** R15, with the factory's rclone; nightly backup →
    restore `DEBUG DIGEST` case to a PVC; S3 only when an S3-compatible server
    the factory builds or approves exists for the test (⚠️ none today).
11. **First publish.** The chart's publish job (revision 1 rules 19 to 22 as
    revision 6 amends them; private per rule 25), signature and attestation,
    `upgradeFrom` turned on for the next version, OpenShift level 2 in the
    publishing run and the daily re-test, `README.md` (status, catalogue list),
    the chart's `README.md` and `UPGRADE.md`, the catalogue site entry with no
    pull address. **A person merges; the merge publishes.**

Steps 3 to 7 are sequential; 8, 9 and 10 may go in any order once their image
exists; 11 may follow step 4 for a first release with standalone, replication
and Sentinel only, if the owner wants something sellable sooner (open
question 4).

### What is NOT changing

`images/valkey` and the Valkey chart (C.2); SCO's wrapper charts (ADR-012
revisions 2 and 3); the T.3 harness, except what step 2 needs to run several
scenarios of one local chart (if `charts:` cannot already take two entries with
the same `local:` and different `values:`, that is a change to
`chart-deploy.sh` in step 2, red first); `scripts/smoke-test.sh`; the other
images.

## Checks (red first)

Each is written and seen failing before the change that makes it pass.

1. **`tests/run.sh`, unit:** `check-chart.sh` cases for a from-scratch chart — a
   ledger without `source: stakater` and without an upstream pin fails; an image
   in the render missing from `helm.sh/images` fails; a list entry not in the
   render fails; a tag-only image fails; an image not on the approved list fails.
   (Step 2, unless SA-10550 has them.)
2. **helm-unittest, `charts/redis/tests/unit/`** (step 2 onwards, one suite per
   template, cases table-driven): the R10 security context on every pod and no
   `runAsUser`/`runAsGroup`/`fsGroup` anywhere in the default render; every
   image rendered as `@sha256:`; no Secret value, password or `requirepass` in
   any ConfigMap, arg or env literal; the `default` ACL user is `off`;
   NetworkPolicy exists by default; each forbidden combination `fail`s with its
   message (persistence off with replicas; fewer than 3 Sentinels; TLS with no
   source; auth off without acknowledgement); a topology change fails when the
   stamped ConfigMap differs (with `lookup` mocked).
3. **bats script cases, `charts/redis/tests/scripts/`:** every branch of R5,
   including "no Sentinel knows a master and a peer reports master" → replica,
   and "no quorum, not ordinal 0, empty data" → waits, never promotes; `preStop`
   on a replica does nothing, on a master triggers failover and gives up within
   the grace period.
4. **Install scenarios** (`ci/default-values.yaml`, `ci/replication-values.yaml`,
   `ci/sentinel-values.yaml`, `ci/cluster-values.yaml`) through chart-test on kind; each scenario's bats
   file must **fail against the do-nothing stand-in** — that is the negative
   control, run by the harness, not optional.
5. **Negative cases for the guards that only a cluster can show:** the
   `sentinel` scenario's forced failover must fail when the chart is installed
   with one Sentinel (quorum impossible) — run once in step 4's PR and recorded;
   the durability "full stop and start" case must fail with persistence off and
   `acknowledgeDataLoss: true` — run once in step 5's PR and recorded.
6. **Lost-write checker self-test** (step 5): fed a log with a missing
   acknowledged key it must report it; fed a complete log it must report zero.
   Without this, a zero from the checker proves nothing.
7. **promtool rule tests** (step 8), each rule with a firing and a silent case.
8. **Manual, by a person, once:** reading the rendered chart of each scenario
   for anything the checks do not express (labels, names, README examples), in
   each step's review. Said as such in the PR.

## Human steps and outward-facing actions

- **The owner:** open questions 1 to 4 below. Accepting ADR-012 revision 6 (its
  PR's review).
- **Merging**, every step's PR; **step 11's merge publishes** the chart
  (private, rule 25). Agents never merge.
- **SA-10461's image** must be built, merged and published first (a person
  merges it); this plan cannot start step 2 without its digest.
- **SA-10696** (exporter): the owner decided its admission on 2026-12-25
  (`admission.catalogue`); PR #840 merged and published it the same day.
  Step 8 still needs its digest approved (the rolling approved-list pull
  request, #832) and a decision on whether the chart turns metrics on;
  **SA-10618** (HAProxy) is already agent-ready.
- **Distribution channel:** serving the chart to customers from the channel
  (story DS) is that story's human steps, not this one's.
- None of: Partner Connect, export questionnaire, repository secrets (the chart
  needs no new secret: it publishes with the same GHCR credentials as images).

## Out of scope

- **An operator** (CRDs, a controller). A chart is what was asked for and what
  installs in a tenant's namespace; an operator is a later decision if customers
  need automated resharding or scaling Cluster.
- **Resharding and scaling a running Cluster** — documented as a manual
  procedure (`redis-cli --cluster reshard`), not automated or tested beyond the
  docs.
- **Restore of a Cluster** from backup — per-shard backup only.
- **Redis Stack / modules** (JSON, search) on Redis — Redis 8 ships some modules
  in its own build; whether our image builds them is SA-10461's, and the chart
  adds module-loading tests only if the image ships them.
- **Red Hat Helm chart certification** (ADR-012 rule 14): this chart ships no
  CRDs, so the rule's first reason does not apply, but its others do (PGP
  provenance only, no OCI, every image at Red Hat's address). Revisit after
  ADR-012's questions 6 to 8 are answered.
- **Valkey on this chart.** Valkey has C.2's chart; running Valkey on this one is
  possible later (the commands are compatible) and is not tested here.
- **Helm 4.** Tested with the pinned Helm 3 (`HELM_IMAGE`); Helm 4 is SA-9540's.
- **Arm64** (ADR-002 rule 8).
- **Publishing benchmark numbers or comparisons with other charts.** The
  performance smoke catches regressions; it is not marketing evidence.

## Risks and open questions

Answered by the owner on 2026-12-24 ("yes to both"):

1. **The chart's own licence: Apache-2.0.** The Redis it deploys stays
   AGPL-3.0-only (SA-10461). Step 1 adds the licence row.
2. **The name "redis":** read Redis Ltd's trademark policy before step 11
   publishes, and use `stakater-redis` if the policy does not allow `redis`.
   ⚠️ Not read yet.
3. **The default topology: `sentinel`** (HA by default; three schedulable
   nodes). `standalone` stays one value away (`architecture: standalone`) and
   is what the single-node install scenarios set explicitly. The values,
   schema and unit tests of step 2 must default to `sentinel` once step 4 lands
   Sentinel; until then step 2's skeleton refuses an unset architecture rather
   than default to a topology that does not exist yet.
4. **The first release after step 5:** standalone, replication and Sentinel,
   with the nightly failover suite (step 5) proven green first — not before
   failover is tested. Cluster, TLS, metrics, HAProxy and backup follow in
   later releases.

Risks (⚠️ until checked):

1. ⚠️ The Redis image's name, contents (`redis-sentinel`, `redis-benchmark`, a
   shell) and group-0 permissions are assumed from SA-10461, not seen.
2. ⚠️ With no `fsGroup`, a CSI volume mounted root-owned on vanilla Kubernetes
   is not writable by an arbitrary non-root UID. OpenShift sets one; kind's
   local-path volumes are world-writable, so kind will not show the problem.
   Mitigation: the opt-in `fsGroup` value, a unit case for it, and a README
   section; a test on a root-owned volume is not possible on kind as configured.
3. ⚠️ R5's bootstrap is our design; no reference implements it. The nightly
   suite is its evidence, and the README describes the rule exactly.
4. ⚠️ `lookup`-based guards (R3, generated secret in R9) do nothing in
   `helm template` and Argo CD.
5. ⚠️ The kind cluster's NetworkPolicy enforcement is what makes the partition
   cases possible; if a kind upgrade changes it, the no-internet init container
   already fails loudly, so the partition tests cannot pass silently.
6. ⚠️ The OpenShift test cluster is shared by every job; node-level chaos (stop,
   drain) runs on kind only, never there.

## Done means

The roadmap's Done line for C.3: every topology installs from the chart's
defaults on kind under `restricted` with no route to the internet, passes its
`helm test` and its functional test, and fails them with the image replaced by
one that does nothing, in the pull request's pipeline; the nightly suite's
failover, partition, durability and upgrade scenarios pass, with lost
acknowledged writes measured and within the bound the chart documents; it
passes on OpenShift under `restricted-v2` in a publishing run; it is published
private and signed with its test results; ADR-012 revision 6 is accepted.

Mechanically: `scripts/check-public.sh` and `make verify` green on every step;
the Redis image's `chartsWaiver` removed; `docs/references.md` §32,
`docs/licences.md` ("Helm charts"), `README.md` (status and catalogue), the
chart's `README.md` and `UPGRADE.md`, and `docs/testing.md` (the chart levels)
updated; roadmap C.3 moved to ✅ with this doc linked. ⚠️ items above either
resolved with a date or still listed. What may be claimed is only what ADR-010
allows: "passes the chart test on kind under restricted pod security with no
route to the internet", and "passed on OpenShift <version> on <date>" for a
digest whose test history holds that run.
