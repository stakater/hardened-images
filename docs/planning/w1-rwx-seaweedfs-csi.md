# W.1 — ReadWriteMany volumes on SeaweedFS (spike)

Story: `docs/roadmap.md` W.1 (📝 Draft; it is not approved yet, so nothing
beyond the spike gets built). Driver: the owner, 2026-12-13: Stakater Cloud
runs on bare-metal OpenShift and needs ReadWriteMany (RWX) volumes; try the
SeaweedFS CSI driver on our SeaweedFS image. Jira: SA-10303 (this spike),
under the decision SA-10302.

## Why (one paragraph)

On bare metal, nothing gives RWX volumes out of the box: no cloud file
service, and Red Hat's answer is OpenShift Data Foundation (CephFS), which is
heavy and needs a subscription. We already rebuild SeaweedFS (`images/seaweedfs`)
for SCO's S3. If its CSI driver could provide RWX volumes on the same storage,
Stakater Cloud would need one storage system less. This spike checks whether
that is true and what it costs, before anyone commits to it.

## Governing constraints

- ADR-002 rule 1 (admission): Apache-2.0, maintained, no Red Hat image we may
  ship, a Stakater consumer. All four hold (`images/seaweedfs-csi-driver/image.yaml`).
- ADR-003 (hermetic): both Go modules are prefetched with Hermeto (gomod),
  the UBI packages through the `rpm` fetcher (story U.1, `rpms.lock.yaml`).
- ADR-004: every base and toolchain pinned by digest.
- ADR-010: a functional test with a control, which fails on a do-nothing image.
- ADR-007 rev 6 and `docs/testing.md`: a test deletes every cluster-scoped
  object it makes.
- CLAUDE.md "Claims match evidence": nothing here says "works on OpenShift"
  or "certified".

## Prior art

- Upstream's own images and Helm chart (`deploy/helm/seaweedfs-csi-driver` at
  the tag): the stack installs that chart, with our image.
- The Kubernetes CSI deployment guide (node plugin privileged, Bidirectional
  mount propagation): https://kubernetes-csi.github.io/docs/deploying.html
- Stacks (story E.1, `stacks/etcd`) for images that only work together.

## What was built

| Path | What |
|---|---|
| `images/seaweedfs-csi-driver/` | The image: `seaweedfs-csi-driver` v1.4.42 (`ac82c6426e503929cddbe5e644cefd09a101419c`), `seaweedfs-mount`, and `weed` |
| `images/seaweedfs-csi-driver/rpms.in.yaml`, `rpms.lock.yaml` | `fuse3` (fusermount3) and `util-linux-core` (mount, umount) from UBI 9 |
| `images/seaweedfs-csi-driver/smoke/` | The controller under restricted pod security, with a filer (`weed mini` from the same image) and upstream's external provisioner |
| `images/seaweedfs-csi-driver/functional/test.bats` | A RWX claim is provisioned as a directory on the filer with its capacity; deleting it deletes both. Control: a claim on a class nobody serves stays Pending |
| `stacks/seaweedfs-rwx/` | Our seaweedfs and our CSI driver (upstream's chart) on two kind nodes; `kind.yaml` |
| `scripts/stack-test.sh` | An optional `stacks/<name>/kind.yaml` (a stack may need more than one node) |
| `tools.env` | The CSI sidecars, upstream's: csi-provisioner v6.4.1, csi-resizer v2.3.1, csi-node-driver-registrar v2.18.1, livenessprobe v2.20.1 |

**The FUSE client is built here**, from SeaweedFS at
`7ccf7edddc94ae5a5a86ba8fa34acefbb8a706e1` (4.57): the commit the driver's
`go.mod` requires (`v0.0.0-20261207200242-7ccf7edddc94`), the one upstream's
`seaweedfs-mount` Dockerfile clones, and the one `images/seaweedfs` is pinned
to. It is a `build.extraSources` entry with its own gomod prefetch, built with
the same toolchain and flags as `images/seaweedfs`. Not copied from our
published seaweedfs image: that would make this build depend on another
image's release, and no pattern here does that. The cost: the two pins must
move together (noted in `image.yaml`).

**One image, not two.** Upstream ships `seaweedfs-csi-driver` and
`seaweedfs-mount`. Here one image holds both binaries and `weed`; the mount
service runs it with command `/seaweedfs-mount`. One component to patch and
certify. The cost: upstream's chart cannot be used unchanged (next point).

**Found: our image needs two changes to upstream's chart.** The image runs
as UID 1001 (Red Hat's preflight requires non-root). The node plugin and the
mount service need root: as 1001 they failed with
`listen unix /var/lib/seaweedfs-mount/seaweedfs-mount.sock: bind: permission denied`.
Upstream's Alpine images are root, so the chart never sets it. The stack sets
`runAsUser: 0` on those two containers and the mount service's command, by
post-processing the chart (`stacks/seaweedfs-rwx/test.sh`, `render`).

## Results

Local runs on two kind nodes (Kubernetes v1.36.4, Docker Desktop, Apple
Silicon) with arm64 builds of the same source (the pinned images are amd64;
CI runs the hermetic amd64 builds, see the pull request). ⚠️ Local runs are
evidence of behaviour, not of the published image.

| Check | Result |
|---|---|
| Control: a claim naming another StorageClass | stays Pending (ok) |
| A RWX claim on the driver's class | binds (ok) |
| Two pods on different nodes mount it | ok |
| 16 MiB written on node A, read on node B | same sha256 (ok) |
| Each pod appends to its own file in the volume, at once | both pods see all 300 + 300 lines (ok, asserted) |
| Both pods append to **one** file at once (300 lines each) | **Lines lost, every run.** Default class, kept of 600: 349, 300, 301, 412, 309. With `dlm: "true"`: 474 (477 lines, 3 torn), 506, 363, 510. `-dlm` was in effect: one of the two weed mount processes on each node had it on its command line (run 9) |
| flock between nodes | **Not seen across nodes**, default and with `-dlm`: a lock held on node A, node B takes it at once (runs 8 and 9). On the same node, a second flock was refused in one run and taken in the other: not reliable either |
| fcntl (POSIX) lock between nodes | **Not seen across nodes**, default and with `-dlm` (run 9: "taken"; run 8 with `-dlm` inconclusive, the API call timed out) |
| Quota: 200 MiB into a 64Mi claim | Enforced, harshly: `dd` gets `No space left on device` when it closes the file and the file is left **empty** (0 MiB), `df` shows 64 MiB. Writing past the quota loses the whole file, not only the excess |
| dd 64 MiB, indicative only | SeaweedFS write/read 17/38 MB/s (run 8), 79/443 MB/s (run 9); emptyDir 156/456 and 352/171 MB/s. Kind on one loaded laptop: the spread says it is noise; only "several times slower to write than local disk" is worth keeping |
| A restarted workload pod reads the same data | same sha256 (ok) |
| A restarted SeaweedFS: an existing mount reads the same data, a new file crosses nodes | ok, both: the mount in use recovered on its own, and a file written afterwards on node A was read on node B |
| Cleanup: no CSIDriver, StorageClass, ClusterRole, PV left | ok (checked after every local run) |

**What the append result means.** SeaweedFS's mount is close-to-open per
client, without coordination of concurrent writers unless `-dlm` is on
(SeaweedFS wiki, [FUSE-Mount](https://github.com/seaweedfs/seaweedfs/wiki/FUSE-Mount),
[Distributed POSIX Locks](https://github.com/seaweedfs/seaweedfs/wiki/Distributed-POSIX-Locks)),
and even with `-dlm` in effect the spike lost lines in every run, and locks
were not seen across nodes. ⚠️ The wiki says `-dlm` makes locks
cluster-wide; we saw otherwise. Either a defect upstream or something our
setup misses: worth an upstream issue with this test as the reproducer
before the result is taken as final. So: two nodes writing **the same file** at once
is not safe, and applications cannot fix it with flock or fcntl. Workloads that write separate files, or one
writer and many readers, are what this volume suits. A workload that appends
to a shared log from several replicas (some CMS uploads, shared session
files, SQLite) must not use it.

**The do-nothing control.** `STACK_MUTANT=1` replaces the driver's image with
UBI minimal; the test must fail. ⚠️ Run once by hand (2026-12-14): with UBI minimal in place of the driver, the test fails ("deployment/seaweedfs-csi-controller of our CSI driver did not become Ready"), and leaves nothing behind. The stack runner itself
has no mutation step (`scripts/stack-test.sh`); the per-image smoke test does
it for the controller on every run.

**Per-image smoke test (restricted).** Locally (2026-12-14, arm64 build,
`scripts/smoke-test.sh` on kind): deployed and up under restricted pod
security with no route to the internet; the control and both provisioning
cases pass; the test passes a second time; with the image replaced by UBI
minimal it fails; nothing cluster-scoped left behind. The hermetic amd64 build
is the pull request's `images` run. Found on the way: weed reads its flags
from the environment, so a Service named `filer` (giving `FILER_PORT=tcp://...`)
makes `weed mini` exit with "invalid value ... for environment variable
filer.port"; the smoke deploy turns service links off. The node plugin and mount service cannot (privileged, root,
hostPath, `/dev/fuse`, Bidirectional propagation). Proposed for the owner
rather than a weaker check: keep the smoke test to the controller, and record
in `image.yaml` that the node part is tested only by the stack (done). When
the image goes to OpenShift, add `test.openshiftWaiver` *only if* the
OpenShift level cannot grant the privileged SCC to a test namespace; the
proposed wording is: "The node plugin and mount service need the privileged
SCC (FUSE, Bidirectional mount propagation); the per-image test covers the
controller under restricted-v2, and the node part runs in
stacks/seaweedfs-rwx until a privileged OpenShift job exists. Owner, <date>."

## Comparison for bare-metal OpenShift

| | SeaweedFS CSI (this spike) | ODF, CephFS | JuiceFS on SeaweedFS S3 + Valkey or PostgreSQL |
|---|---|---|---|
| Support | Community (one main maintainer); we patch it | Red Hat-supported | Community edition (Apache-2.0, [repo](https://github.com/juicedata/juicefs)); CSI Apache-2.0 ([repo](https://github.com/juicedata/juicefs-csi-driver)) |
| Subscription | None | ODF Essentials is in OpenShift Platform Plus; ODF Advanced extra ([subscription guide](https://access.redhat.com/system/files/openshift_data_foundation_subscription_guide_4.pdf)) ⚠️ read from a search excerpt | None |
| Footprint | Our SeaweedFS + a node DaemonSet and a mount DaemonSet | ≥3 nodes with local disks; 24 CPU / 72 GiB for the base services in 4.18 ([planning](https://docs.redhat.com/en/documentation/red_hat_openshift_data_foundation/4.18/html/planning_your_deployment/infrastructure-requirements_rhodf)) ⚠️ search excerpt | SeaweedFS S3 + a metadata engine (Valkey or CNPG) + mount pods |
| Concurrent writers, one file | Lost lines in this spike, with and without `-dlm` | CephFS is a POSIX file system with coherent caps across clients (not tested here) | Close-to-open; flock and fcntl supported ([POSIX](https://juicefs.com/docs/community/posix_compatibility)); not tested here |
| Locks across nodes | **No**: flock and fcntl locks held on one node were taken on the other, default and with `-dlm` | Yes (CephFS; not tested here) | flock and fcntl, OFD locks not ([docs](https://juicefs.com/docs/community/posix_compatibility)) |
| Privileged node part | Yes (two DaemonSets) | Yes: ODF ships its own SCCs (`rook-ceph`, `rook-ceph-csi`) ([bug 2280637](https://bugzilla.redhat.com/show_bug.cgi?id=2280637)) | Yes: the plugin and mount pods run privileged ([troubleshooting](https://juicefs.com/docs/csi/troubleshooting-cases)) |
| Images we would build | 1 (this) | 0 (Red Hat's) | JuiceFS + its CSI (2 more), Valkey or CNPG already here |

**A privileged CSI node plugin on OpenShift.** It needs the `privileged` SCC
(or a custom one with `allowPrivilegedContainer`, `hostPath`, `hostPID`)
granted to the node service account. The Kubernetes CSI guide says the node
plugin needs host access and Bidirectional propagation
(https://kubernetes-csi.github.io/docs/deploying.html); NetApp's Trident node
pod runs privileged and as `spc_t` on OpenShift
(https://docs.netapp.com/us-en/trident-2502/trident-reference/pod-security.html).
⚠️ A Red Hat sentence naming the SCC for third-party CSI drivers was not
found.

**Red Hat certification of a privileged image.** Red Hat's policy is that a
certified container runs unprivileged "unless approved by Red Hat during the
certification process", and the privileges must be declared for review
([workflow guide](https://docs.redhat.com/en/documentation/red_hat_software_certification/8.64/html/red_hat_software_certification_workflow_guide/assembly_working-with-containers_configuring-the-system-and-running-tests-by-using-cockpit-for-non-containerized-application),
[KB "Certifying Privileged Containers"](https://access.redhat.com/solutions/6984352),
⚠️ both read from search excerpts; the procedure is behind a login). CSI
certification is a badge on a certified operator whose every container is
certified ([CSI certification](https://docs.redhat.com/en/documentation/red_hat_software_certification/2025/html/red_hat_software_certification_workflow_guide/con_csi-certification_openshift-sw-cert-workflow-working-with-container-network-interface)).
Privileged CSI drivers are certified today: Dell CSM, Portworx, HPE, NetApp
Trident are in the catalog (e.g. https://catalog.redhat.com/en/software/containers/portworx/portworx-certified-bundle/5f74e83fecb524508951280a).
So: certifiable, by review, not by the automated checks alone. Our image as
built passes preflight's RunAsNonRoot (USER 1001); whether Red Hat accepts it
when its manifests run it as root and privileged is a question for the
component's review.

## Recommendation

Do not make SeaweedFS CSI the general RWX storage of Stakater Cloud yet. It
works for the common case (provisioning, cross-node read after write, one
writer per file, restarts), but two nodes writing one file lose data even with
its lock manager, flock and fcntl locks do not work across nodes, and writing
past a claim's size empties the file, and it is a privileged FUSE driver with one main maintainer
that we would patch ourselves. Options, for the owner:

1. **Workloads we control** (one writer per file, or readers only): SeaweedFS
   CSI with `dlm: "true"` as the only class, documented as "not for
   concurrent writers of one file". Cheapest; no new storage system.
2. **General-purpose RWX for customer workloads:** ODF CephFS (supported,
   POSIX-coherent; needs ≥3 storage nodes with disks and ODF Essentials,
   which OpenShift Platform Plus includes). ⚠️ Confirm Stakater Cloud's
   subscription.
3. **JuiceFS on our SeaweedFS S3 + Valkey or CNPG:** claims flock and fcntl
   and passes pjdfstest; would need a spike of its own with the same stack
   test, before it is compared on evidence rather than claims.

## Checks (red first)

- Image: `scripts/check-image.sh` rules (labels, rule 20 extra source, rule 27
  lock), the hygiene check (setuid bits removed), version check (`-version`
  names v1.4.42), preflight, CVE gate: the pull request's `images` run.
- Functional: the control first; shown to fail by the smoke test's mutation
  step (UBI minimal in place of both pods).
- Stack: `make stack STACK_DIR=stacks/seaweedfs-rwx`, red first: it failed
  until the node plugin and mount service ran as root (above).

## Human steps and outward-facing actions

- Partner Connect component, export questionnaire, `rh-seaweedfs-csi-driver`
  environment: not now; only if W.1 is approved and the image is to go to Red
  Hat. A person does them.
- Merging publishes the image (public on GHCR, decided by the owner).

## Out of scope

- Running the node plugin on OpenShift (needs a privileged SCC on the test
  cluster: the owner's decision).
- Red Hat's own CSI sidecars (`ose-csi-*`) in place of upstream's.
- Snapshots, expansion, topology, TLS between mount and filer.
- A JuiceFS spike.

## Follow-ups filed (Jira, under SA-9843)

- SA-10310: concurrent appends to one file from two nodes lose data, even with `-dlm`.
- SA-10311: flock and fcntl locks are not seen across nodes, even with `-dlm`.
- SA-10312: writing past a claim's quota leaves the file empty.
- SA-10313: upstream's chart needs `runAsUser: 0` and the mount command with our image (or split the image).
- SA-10314: the privileged SCC on OpenShift, and a privileged OpenShift test job (owner decision).
- SA-10315: upstream CSI sidecars or Red Hat's `ose-csi-*`.
- SA-10316: a JuiceFS spike with the same stack cases.
- SA-10317: weed reads flags from the environment; a Service named `filer` breaks it.

## Done means (for the spike)

The image builds hermetically and passes its pipeline in CI; the stack runs
in CI; the results above are filled from real runs; ⚠️ marks stay where a
fact was read from a search excerpt and not the page.
