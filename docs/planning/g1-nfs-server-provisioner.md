# G.1: nfs-server-provisioner, NFS-Ganesha and its RPC daemons built here, tested as root under a declared profile

Story: `docs/roadmap.md` G.1 (👍 Approved by the owner 2026-12-15). Driver:
Jira SA-10293. The image was admitted by ADR-002 revision 16 rule 1(c) (story
A.4) and then blocked on what UBI lacks. On 2026-12-15 the owner decided to
build it: "I want to have our own nfs-server-provisioner image because we have
been using it for quite some time and it does work". The same day the owner
answered the questions this doc depends on: **ship rpcbind and rpc.statd
built from source**; **test the image under a declared security profile**;
**pin the default branch** (`b8617cac`, Ganesha V6.5), which widens ADR-002
rule 1(c); **allow `git://`** for an extra source whose host serves no https;
and the **licences are signed off** (LGPL-3.0, LGPL-2.1, AFL-2.1/GPL-2.0,
GPL-2.0).

## Why (one paragraph)

A Stakater product uses kubernetes-sigs' nfs-server-provisioner for
ReadWriteMany volumes. Upstream's image is Fedora 41 with NFS-Ganesha V6.5
built inside it, pulled by tag from a public registry: it is not patched by us,
not UBI, and cannot be installed air-gapped from an address we control. The
alternatives looked at do not replace it yet. ODF CephFS is a separate product
with its own subscription. Our SeaweedFS CSI spike lost data when two clients
wrote the same file (PR #425, story W.1). JuiceFS is on hold (SA-10302). The
owner's call is that the provisioner has worked for us for a long time, so we
build it ourselves and accept what it costs to patch.

## Facts (checked 2026-12-15)

**Upstream.** At `b8617cac` (default branch, 2026-11-06), the top-level
`Dockerfile` is `FROM ghcr.io/kubernetes-sigs/nfs-ganesha:V6.5` plus the Go
binary. `deploy/base/Dockerfile` builds Ganesha `V6.5` (`c448bfe9`) with
`-DBUILD_CONFIG=vfs_only -DUSE_FSAL_GLUSTER=OFF -DUSE_FSAL_RGW=OFF
-DUSE_RADOS_RECOV=OFF -DRADOS_URLS=OFF -DUSE_SYSTEM_NTIRPC=OFF`, so libntirpc
comes from Ganesha's git submodule. It then `sed`s the recovery directory to
`/export`. At run time, `pkg/server/server.go:78-95` runs `/usr/sbin/rpcinfo`,
`rpcbind -w`, `rpc.statd --port 662` and `dbus-daemon --system`, and fails
without any of them. `pkg/volume/export.go` adds and removes exports over
D-Bus. The chart (`charts/nfs-server-provisioner/values.yaml:99-103`) runs the
container as the image's user, root, with `DAC_READ_SEARCH` and `SYS_RESOURCE`
added.

**UBI.** Queried with `dnf repoquery` on `ubi9/ubi:latest` and
`ubi10/ubi:latest` (BaseOS, AppStream and CodeReady Builder) on 2026-12-15:

| Needed | UBI 9 | UBI 10 |
|---|---|---|
| gcc, gcc-c++, cmake, krb5-devel, libblkid-devel, libuuid-devel | ✅ | ✅ |
| runtime `userspace-rcu` | 0.12.1-6.el9 | 0.14.0-7.el10 |
| runtime `dbus-libs`, `dbus-daemon` | 1.12.20-10.el9_9.1 | 1.14.10-6.el10_3.1 |
| runtime `libtirpc` | 1.3.3-9.el9 | 1.3.5-1.el10 |
| `userspace-rcu-devel`, `dbus-devel`, `libtirpc-devel` | ❌ | ❌ |
| `rpcbind`, `nfs-utils` (rpc.statd), `libnfsidmap` | ❌ | ❌ |
| `jemalloc`, `libacl-devel`, `libnsl2-devel`, `bison`, `flex` | ❌ | ❌ |

**Sources.**

| Source | Where | Pin |
|---|---|---|
| nfs-ganesha | `https://github.com/nfs-ganesha/nfs-ganesha` | `V6.5` = `c448bfe9badf6a5c4fe236898c73470763a459df` |
| userspace-rcu | `https://github.com/urcu/userspace-rcu` | `v0.12.1` = `8e646c14ffd6cc5b06f57313c779f595ece20580` |
| dbus | `https://gitlab.freedesktop.org/dbus/dbus.git` | `dbus-1.12.20` = `51c117ca7d2b7f2a3e13df7becb154ddc17c89e6` |
| libtirpc | `git://git.linux-nfs.org/projects/steved/libtirpc.git` (https returns 403) | `libtirpc-1-3-3` = `0fb94eef5062d2657d75eee686fa47238fafa312` |
| rpcbind | `git://git.linux-nfs.org/projects/steved/rpcbind.git` (https returns 403) | ⚠️ choose: newest is `rpcbind-1_3_1` = `8a41cfeb…` |
| nfs-utils | `git://git.linux-nfs.org/projects/steved/nfs-utils.git` | ⚠️ choose: newest is `nfs-utils-2-9-2` = `81e08ab1…` |

**Licences** (`docs/licences-tldr.md`: LGPL and GPL are "ask first"). The
licences are NFS-Ganesha LGPL-3.0, ntirpc BSD-3-Clause (⚠️ not read),
userspace-rcu LGPL-2.1, dbus AFL-2.1 or GPL-2.0, libtirpc BSD-3-Clause,
rpcbind BSD-3-Clause and nfs-utils GPL-2.0. **Signed off by the owner on
2026-12-15**; record this in `docs/licences.md` in the image's pull request.
⚠️ ntirpc's licence is still to be read.

**Trial build (2026-12-16, `ubi9/ubi-minimal`, natively on arm64, network on).**
Ganesha V6.5, rpcbind 1.3.1 and nfs-utils 2.8.7's `rpc.statd` and `sm-notify`
compile, and load only their own libraries and UBI's. ⚠️ Not yet built for
x86_64 or offline, and never run. What it took:

- **A fourth header source: acl v2.4.0** (`3589787c`,
  `https://git.savannah.nongnu.org/git/acl.git`), for UBI's libacl 2.4.0.
  Ganesha compiles its ACL code on every Linux build. Its installer replaces
  the word `EXPORT` in `acl.h` and `libacl.h` by `extern`; copying them must
  too. ⚠️ Savannah stalled once during a clone.
- **Link UBI's own libraries:** in the build stage only, symlinks
  `/usr/lib64/lib{urcu-bp,urcu,dbus-1,tirpc,acl}.so` to the packages' `.so.N`.
  With the linker names elsewhere, Ganesha's check for libacl fails.
- **D-Bus headers come from its CMake build** (`dbus/cmake`, target `dbus-1`,
  which makes `dbus-arch-deps.h`): its Autotools build needs
  autoconf-archive, not in UBI. Ganesha finds it through a `dbus-1.pc`
  written by hand.
- **libtirpc headers with `--enable-gssapi`**, as UBI's is built: nfs-utils
  needs `rpc/rpcsec_gss.h`.
- **nfs-utils 2.8.7** (`0d82d252`), not 2.9.2, which needs libnl3's headers
  for a helper library; UBI has none. `--with-rpcgen=internal`
  `--disable-nfsdctl`, then build `tools/rpcgen`, `support` and `utils/statd`
  only. Checked 2026-12-16 in its git log: no commit from 2.8.7 to 2.9.2 touches `utils/statd` or `support/nsm`, and the one memory fix (`7acc8b94`) is in nfsd, which is not shipped.
- **Ganesha's flags** beyond upstream's: `-DALLOCATOR=libc
  -DUSE_NFSIDMAP=OFF -DUSE_GUI_ADMIN_TOOLS=OFF -DUSE_NFS_RDMA=OFF
  -DUSE_UNWIND=OFF -DNSL_LIBRARY=/usr/lib64/libresolv.so` (ntirpc names
  libnsl but calls nothing in it), and the source without `.git`.
- **userspace-rcu and dbus tags are annotated:** the commits to pin are
  `d5277e807192178ddb79f56ecbbd5ac3c4994f60` and
  `ab88811768f750777d1a8b9d9ab12f13390bfd3a`, not the tag objects in the table
  above.
- **The provisioner is Go 1.12-era code** (client-go of 2019). It builds
  unchanged with Go 1.27.3. Its vulnerable modules need bumping (a recorded
  deviation); whether the bumped code builds and passes the CVE gate was being
  tried.

**First run (2026-12-16, kind on arm64, programs of the trial build).** The
functional test passes: ReadWriteMany between two pods, a hundred alternating
changes to one file, a root client, deletion. kind's node image has an NFS
client, so this runs in every pull request. Capabilities, tried one by one
with real clients: without DAC_READ_SEARCH no client can use a volume;
without FOWNER a root client cannot chmod a file it gave away; without
SETPCAP rpc.statd does not start. SYS_RESOURCE was not missed, so the image
declares eight, not nine. ntirpc is BSD-3-Clause. Upstream's provisioner had
41 fixable HIGH findings by trivy; after the module bumps, none is expected.

## Governing constraints

- **ADR-002 rule 1(c), revision 16.** The admission exception is already
  recorded for this upstream. `admission.exception` goes in `image.yaml`, and
  rule 28 checks it.
- **ADR-002 rule 2, ADR-003 decision 6.** The provisioner's Go code and
  Ganesha are built unpatched. Upstream's `sed` of the recovery directory is
  upstream's own build step, so we copy it, and it is not a deviation.
- **ADR-003 decision 14.** C is the main language and every dependency is a
  pinned source. Shipped sources are marked `compiledIn: true` and scanned by
  both scanners through the sources SBOM. This covers Ganesha, ntirpc,
  rpcbind and nfs-utils.
- **ADR-003 decision 15/16 (e).** UBI packages come from `rpms.lock.yaml`, in
  build stages and in the runtime stage.
- **ADR-003 rule 4 and `check-image.sh` rule 20.** An extra source must use
  `https://`. libtirpc, rpcbind and nfs-utils are served only over `git://`.
  **This needs a decision: Design step 1.**
- **ADR-010.** A functional test with a control is required, and it must fail
  against the UBI-minimal stand-in. Every claim made about the image must
  name the profile it ran under (decision step 2 below).
- **Invariant 8, claims match evidence.** The image never says "restricted
  pod security". It says "passes the smoke test as root with DAC_READ_SEARCH
  and SYS_RESOURCE, no route to the internet".
- **Preflight (Red Hat).** The image's `USER` must be non-root. The chart
  sets `runAsUser: 0`. ⚠️ This passes preflight's `RunAsNonRoot` check
  because the check reads the image config, not the pod. That is the
  documented pattern for certified node agents, but it has not been tried
  here.

## Prior art

- **Upstream's own `deploy/base/Dockerfile`** gives the cmake flags and the
  runtime package list.
- **Red Hat / Fedora's `nfs-ganesha.spec`, `rpcbind.spec` and
  `nfs-utils.spec`** show how each is configured from release sources.
  ⚠️ Add them to `docs/references.md` §(next).
- **Iron Bank** grants a root image's capabilities per image with a recorded
  justification. ⚠️ Check that Iron Bank's hardening manifest really carries
  this, and cite it. If it does not, ADR-010's revision names the missing
  reference as a risk (ADR-002 rule 7).

## Design

### Step 1: ADR-003 revision 14 (Proposed, owner accepts by PR review)

Two decisions:

- **(a) Headers of a UBI library come from that library's source at the exact
  version UBI ships.** userspace-rcu, dbus and libtirpc are linked at run time
  against UBI's packages, which Red Hat patches. Their `-devel` headers come
  from a `build.extraSources` entry at the tag of the same upstream version
  (`v0.12.1`, `dbus-1.12.20`, `libtirpc-1-3-3` for UBI 9). They are
  configured and installed to a build-only prefix, and nothing from that
  prefix is copied into the shipped stage. A new rule (30) fails the build if
  the tag's version differs from the version of the UBI package in
  `rpms.lock.yaml`, so a base bump that moves the library breaks the build
  and does not drift. userspace-rcu's headers are mostly inline code that ends
  up in Ganesha, so that entry is `compiledIn: true`.
- **(b) `git://` is allowed for an extra source only when its host serves no
  https**, recorded per entry as `noHttps: <the reason>`. The commit
  SHA is the pin, and `fetch-source.sh` already fails if the fetched commit is
  not the pinned one. ⚠️ The ADR revision records why that is enough:
  content-addressed and checked after fetch. It also records the risk: no
  transport authentication, so a man-in-the-middle could deny service but
  could not substitute content without a SHA-1 collision, which git's
  collision-detecting SHA-1 rejects. The alternative was the release
  tarballs. libtirpc and rpcbind publish no signature (⚠️ check
  SourceForge), and nfs-utils' tarballs on kernel.org are signed. Taking
  tarballs means widening decision 16 to shipped content, which is a bigger
  change than (b). **Decided by the owner on 2026-12-15: (b).**

`scripts/check-image.sh` rule 20 accepts `git://` only with `noHttps`.
`scripts/fetch-source.sh` needs no change: a fetch by commit over `git://`
from git.linux-nfs.org was tried on 2026-12-15 and works. A header source is
marked `headersFor: <UBI package>` (rule 30). Done in PR 2.

### Step 2: ADR-010 revision 5: a declared security profile

`image.yaml`:

```yaml
test:
  securityProfile:
    runAsUser: 0
    capabilities: [CHOWN, DAC_OVERRIDE, DAC_READ_SEARCH, FOWNER, NET_BIND_SERVICE, SETGID, SETPCAP, SETUID, SYS_RESOURCE]
    reason: >-
      NFS-Ganesha's VFS FSAL uses open_by_handle_at (CAP_DAC_READ_SEARCH) and
      setfsuid per client request; upstream's chart runs it so (values.yaml:99-103).
    decided: 2026-12-15   # owner
```

**Nine capabilities, decided by the owner on 2026-12-15**, after the two first
approved turned out not to be enough (tried that day). Upstream's chart adds the
two to the runtime's default set; this profile drops that set. Upstream's
image (`nfs-provisioner:v4.0.8`, in Docker, with `no-new-privileges`) was
started with everything dropped but the two: rpcbind, rpc.statd and Ganesha
all failed. With nine, all start. Leaving out one at a time:

| Left out | What fails |
|---|---|
| `DAC_OVERRIDE` | rpcbind, rpc.statd, Ganesha |
| `SETUID`, or `SETGID` | rpcinfo, rpc.statd, Ganesha |
| `SETPCAP`, or `NET_BIND_SERVICE` | rpc.statd |
| `CHOWN` | changing a file's owner on the export |
| `FOWNER`, `DAC_READ_SEARCH`, or `SYS_RESOURCE` | nothing at start-up |

Only start-up was tried, with Ganesha 4.0.8, not V6.5, and no client. The last
three are kept until client reads and writes pass without them:
`DAC_READ_SEARCH` is for `open_by_handle_at`. All but `DAC_READ_SEARCH` and
`SYS_RESOURCE` are in the container runtime's default set.

**Built in PR 3** (2026-12-16), differently from the first plan in three ways:

- Only an image with its own `smoke/deploy.sh` may have a profile; the
  generic pod is always restricted. The deploy script gets the profile as
  `TEST_SECURITY_PROFILE` and must set it on its container: `runAsUser`, the
  capabilities added to `drop: [ALL]`, `allowPrivilegeEscalation: false`,
  `readOnlyRootFilesystem: true`.
- The smoke test does not grant the profile, it checks it: after the deploy,
  every pod in the namespace is read back (`smoke-test.sh --check-profile`).
  So the two `test-smoke.sh` cases became unit cases in `tests/run.sh`.
- The per-run SCC is named after the run (`smoke-<image>-<time>`), and only
  the image's pods may be under it. ⚠️ No run on OpenShift has made one yet:
  the image's pull request is the first. The runner is cluster-admin there
  (ADR-007 rev 6), so it should need no new right.

### Step 3: the image `images/nfs-server-provisioner/`

Scaffold it with `/add-image` (`scripts/new-image.sh`).

- **`image.yaml`.** `upstream`: kubernetes-sigs/nfs-ganesha-server-and-external-provisioner
  plus `admission.exception`. ⚠️ **Which commit is open.** The last release,
  `nfs-server-provisioner-1.8.0` (`5225a85c`, 2023-03-07), builds Ganesha
  4.0.8 on Fedora 36. The default branch at `b8617cac` (2026-11-06) builds
  Ganesha V6.5. ADR-002 rule 1(c) allows a pseudo-version only for an
  upstream with **no** release at all, so pinning the default branch here
  needs that rule widened to cover "a release exists but is older than the
  commit the product needs". **Decided by the owner on 2026-12-15: the
  default branch.** ADR-002 revision 19 widens rule 1(c) in PR 2. `build.prefetch`: Go modules
  (Hermeto `gomod`). Upstream commits `vendor/`, so decide `dropVendor` per
  `docs/adr/ADR-003` consequences. `build.extraSources`: nfs-ganesha
  (`compiledIn`), ntirpc as `submoduleOf: _sources/nfs-ganesha`
  (`compiledIn`), userspace-rcu (`compiledIn`, headers), dbus (headers),
  libtirpc (headers), rpcbind (`compiledIn`), nfs-utils (`compiledIn`, only
  `rpc.statd` and `sm-notify` shipped). `rpms.in.yaml`: the build stage gets
  gcc, gcc-c++, cmake, krb5-devel, libblkid-devel, libuuid-devel, autoconf,
  automake, libtool, pkgconf and libcap-devel; the runtime stage gets
  userspace-rcu, dbus-daemon, dbus-libs, libtirpc, krb5-libs, libblkid,
  libuuid and hostname. Bison and Flex use decision 16, the same keys and
  tarballs as `images/postgresql-17/` (copy its `buildTools` and
  `keys/`).
- **`Containerfile` stages.** These are: tools (bison and flex, decision 16);
  headers (urcu, dbus, libtirpc into `/opt/hdr`); ganesha (cmake with
  upstream's flags plus `-DALLOCATOR=libc`, because jemalloc is not in UBI,
  `-DUSE_NFSIDMAP=OFF`, because libnfsidmap is not in UBI, and `-DUSE_ACL`
  or equivalent off if `libacl-devel` is required; ⚠️ each `OFF` is a
  difference from upstream's image and is recorded under "Differences from
  upstream's image, on purpose" in `image.yaml`); rpc (rpcbind and rpcinfo,
  then nfs-utils with NFSv4 and gss support disabled and only statd and
  sm-notify built; ⚠️ settle the exact configure flags in the spike); go (the provisioner,
  `CGO_ENABLED=0`, decision 9 not needed); runtime (UBI minimal digest from
  ARGs, the RPMs from the lock, the D-Bus policy
  `org.ganesha.nfsd.conf`, `/export`, `USER 65534`, upstream's ports).
- **`functional/test.sh`** has three jobs plus a control:
  1. A PVC on the provisioner's StorageClass becomes Bound, and its PV is NFS
     with the provisioner's address.
  2. `rpcinfo -p <svc>` from a client pod running our own image lists nfs v4,
     mountd and status. This proves rpcbind and statd are real.
  3. RWX data path: two pods mount the PVC, one writes and the other reads
     the same bytes. ⚠️ kind nodes may lack `mount.nfs`, and if so this job
     runs only on OpenShift (RHCOS has it) and the kind run records "data
     path not tested". The spike settles that. Do not install anything on
     kind nodes to make it pass.
  - Control: deleting the PVC removes the export, so `rpcinfo` still answers
    but the D-Bus export list no longer has it.
  - The stand-in (UBI minimal) fails at job 1.
  - `smoke/cleanup.sh` deletes the StorageClass and any PVs, which are
    cluster-scoped.
- **Smoke.** `smoke/deploy.sh` deploys upstream's chart with our image by
  digest (ADR-010 layer 5), with a `Service` for the ports.

### Not changing

Restricted remains the default for every other image. No other image gains a
profile. No upstream patch. No Partner Connect component ID: whether this
image goes to Red Hat is a later decision, and the privileged profile may
affect certification. ⚠️ Ask Red Hat before submitting it.

## Checks (red first)

All of these go in `tests/run.sh` (unit/static), before the rule:

- **Rule 20.** A `git://` source without `noHttps` fails. With it, it
  passes. `noHttps` on an https source fails. `http://` always fails.
- **Rule 30.** A header source whose version differs from its UBI package in
  `rpms.lock.yaml` fails. A matching one passes. A header source with no
  matching locked package fails.
- **Rule 31.** A profile without a reason fails. One without `decided` fails.
  `SYS_ADMIN` or `ALL` fails. `privileged: true` fails. A valid profile
  passes.
- **Smoke-test rendering** (a unit case on the generated pod spec, if
  `smoke-test.sh` can render without a cluster; ⚠️ check it): the profile's
  capabilities, and only those, are added, and `drop: [ALL]` stays.
- **`test-smoke.sh`** (kind, CI): the under-granted case fails.
- **Image level** (CI): `test-image.sh`, `check-hygiene.sh` (the setuid check:
  rpc.statd must not be setuid; ⚠️ check `make install`), both scanners on the
  sources SBOM with the compiled-in sources listed, and the preflight dry run.

## Human steps and outward-facing actions

- **Owner.** Accept ADR-003 revision 14 and ADR-010 revision 5 by reviewing
  their pull request.
- **Owner.** Approve the per-run SCC on the OpenShift test cluster (and any
  RBAC change in `deploy/openshift-runner/`, applied by the cluster's owners).
- **Owner.** Merge. Merging publishes to `ghcr.io/stakater/ubi/nfs-server-provisioner`,
  private unless `staging.visibility: public` is asked for.
- No component ID and no Red Hat submission in this story.

## Out of scope

- Red Hat certification of this image: a follow-up once the profile question
  is asked of Red Hat.
- Replacing the product's chart or values. That is an image-swap PR in the
  product's repository (memory: image swaps only) with e2e and a runbook.
- UBI 10. The runtime base follows the factory's default (ADR-004), and rule
  30 makes a move to UBI 10 re-pin the header sources.
- XFS quotas (`-enable-xfs-quota`, needs `xfs_quota`, not in UBI). It is off
  by default upstream. Record it as not built.
- NFS Kerberos (gss). It is not built, and is recorded.

## Pull requests (one logical change each)

1. This doc and the roadmap story.
2. ADR-003 rev 14 + rules 20/30 (red first), and the ADR-002 rule 1(c)
   wording for the commit pin if the owner chooses the default branch.
3. ADR-010 rev 5 + rule 31 + smoke-test/smoke-openshift/test-result/site
   changes (red first).
4. The image (spike findings recorded first in this doc's Facts).

## Done means

Rules 20, 30 and 31 pass their red-first cases in `make verify`. ADR-003
revision 14 and ADR-010 revision 5 are accepted. The image's pull request
passes its pipeline, with the functional test passing and failing against the
stand-in, both scanners clean, and the preflight dry run green. It also passes
a run on OpenShift under the per-run SCC, with nothing left on the cluster.
The licences are signed off, and README "Status", `docs/licences.md` and
`docs/testing.md` are updated. Each ⚠️ above is resolved or still open with a
Jira key.
