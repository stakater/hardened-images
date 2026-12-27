# DX.5 step 3 — the factory's own runners, on the OpenShift test cluster

Story: `docs/roadmap.md` DX.5 (👍 Approved by the owner 2026-12-22), its
"Later" step: a hard cap for the whole repository, on runners of its own.
Driver: Jira SA-10627 and SA-10626; the owner's decision of 2026-12-24 to run
the runners as pods on the OpenShift test cluster, with a privileged SCC.

## Why (one paragraph)

Pull-request jobs wait 20–43 minutes for a GitHub runner, then run 10–30
minutes (measured 2026-12-24 on the `images` runs of #800 and #798 and of the
admission branches). We share 20 concurrent GitHub-hosted jobs with every
Stakater repository, so we cap ourselves at 6 parallel jobs per matrix (DX.5
step 1), and a 100-job run takes about 100 minutes. Larger GitHub runners are
billed per minute, even for a public repository, and the owner prefers our
own capacity. Runners of our own, on our own nodes, end the wait, give the
other repositories their GitHub runners back, and let us raise the cap.

## Governing constraints

- **ADR-007:** builds run on GitHub Actions; one self-hosted runner
  (`openshift-smoke`) exists, with **cluster-admin** on this cluster (rev 6).
  Running builds there is a new decision: **ADR-007 revision 7** comes first
  and is accepted by review before any runner is created.
- **This repository is public.** A pull request's code runs on the runner. A
  privileged container is root on its node. So a build runner must never be
  able to reach the cluster-admin runner's token, and must hold no secret.
- **ADR-003, invariant 2:** builds still run with `--network=none`; a runner
  of our own changes where a job runs, not what it may reach.
- **P.2h, `scripts/cluster-lock.sh`:** OpenShift tests take one lock on the
  cluster. Build runners never take it and never create objects outside their
  own namespace, so they cannot disturb a test or count as its leftovers.
- **P.2i, `scripts/smoke-sweep.sh` and `scripts/cluster-hygiene.sh`:** they
  must ignore the runners' namespace (`scripts/leftovers-allowed.txt`, with
  the reason).
- **Only `stakater/actions`** in workflows, pinned by SHA (CLAUDE.md).
- **Human steps stay human:** an agent never applies anything to the cluster
  (ADR-007; the cluster's owners apply `deploy/` files, when the runner is
  idle).

## Prior art

GitHub's Actions Runner Controller (runner scale sets) is GitHub's supported
way to run ephemeral runners on Kubernetes, and it already runs this
repository's `openshift-smoke` runner, with a Docker sidecar under the
privileged SCC (ADR-007 rev 6, decision table). ⚠️ Not checked yet: running
kind inside that Docker on OpenShift (CRI-O, cgroup v2, SELinux). The pilot
(step 2) checks it; if it fails, see "Fallback".

## Design

**Step 0: ADR-007 revision 7.** Copy the current ADR to
`docs/adr/archive/ADR-007-build-platform.v6.md`, then add the decision: build
runners on this cluster, isolated from the cluster-admin runner as below. The
owner accepts it by review.

**Step 1: the build runners' place on the cluster.** *Changed 2026-12-24
(owner): the organisation already manages its GitHub runners as code, in its
runner configuration outside this repository (the Actions Runner Controller
chart and a runner-instance chart of runner deployments, Docker included).
The build runners are defined there, by its owners; this repository holds no
manifest for them.* What this repository holds: the runner image
(`tools/build-runner`), the label and the maximum (`.github/build-runners.yaml`),
the pilot, and the workflow checks. What the runner configuration must provide
is the next section.

### What the runner configuration must provide

For a person to apply in the organisation's runner configuration, on the
OpenShift test cluster. Each line is a requirement of ADR-007 revision 7.

| Requirement | Value |
|---|---|
| Label (`runs-on`) | `hardened-images-build`, and no other label shared with another repository's runners |
| Repository | `stakater/hardened-images` only. Preferred: an organisation runner group `hardened-images-build` that only this repository may use, with public repositories allowed, so the registering credential needs no Administration right on the repository (§39) |
| Ephemeral | Yes: one job per runner pod, then the pod is deleted (`ephemeral: true` in a runner deployment; the controller's default, ⚠️ to confirm in the configuration) |
| Replicas | None idle when no job waits, if the controller autoscales (a HorizontalRunnerAutoscaler with `minReplicas: 0`); at most **4** at once (`maxReplicas`, or `replicas` without an autoscaler). The same number as `maxRunners` in `.github/build-runners.yaml`: change both together |
| Runner image | `tools/build-runner`, published by `tools.yaml`, by digest (`BUILD_RUNNER_IMAGE` in `tools.env` once published). The controller's default runner image lacks make, gawk, column, kind and kubectl (below) |
| Namespace | `hardened-images-build-runners`, for these runners only, pod security `privileged`; it is in `scripts/leftovers-allowed.txt` |
| ServiceAccount | `hardened-images-build-runner`: no Role, ClusterRole or binding, `automountServiceAccountToken: false` |
| SCC | `system:openshift:scc:privileged` for that ServiceAccount only, by a RoleBinding in that namespace, for the Docker sidecar |
| Docker | A privileged Docker sidecar (`docker:dind`); the runner container itself not privileged. Docker's storage (`/var/lib/docker`) on an `emptyDir` on the node's local disk, never a network volume. The workspace (`/home/runner/_work`) and `/tmp` shared between runner and Docker: the scripts bind-mount directories under both into tool containers, and the daemon resolves those paths in its own filesystem |
| Nodes | Node selector `hardened-images/build-runner: "true"`; toleration `hardened-images/build-runner=true:NoSchedule`. The cluster's owners label and taint the build nodes (a MachineSet, or nodes by hand); nothing else of ours tolerates the taint |
| Resources per pod | 4 CPU, 16 GiB memory, 100 GiB ephemeral storage, requests equal to limits, most of it on the Docker sidecar, where builds, scans and kind run (start: 3.5 CPU / 14 GiB / 95 GiB there, 0.5 CPU / 2 GiB / 5 GiB on the runner). Revised from the pilot's timings |
| Network | A NetworkPolicy in the namespace: no ingress; egress to the cluster's DNS (`openshift-dns`, ports 53 and 5353) and to `0.0.0.0/0` except 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10, 169.254.0.0/16 and 127.0.0.0/8. ⚠️ The cluster's machine network and any egress proxy are assumed inside those ranges: check |
| Credentials | The registering credential (a GitHub App) is a secret on the cluster, never in this repository. No other secret, no registry login and no cloud credential in the pod |
| Cache | Optional, later: a ReadWriteMany volume for the scanners' databases, mounted **read-only** in the pods (a job that could write it could poison another pull request's CVE gate). Nothing fills it yet |

### What the jobs call on the runner itself

Read from the scripts the build and smoke jobs call (2026-12-24); everything
else runs in a container from an image `tools.env` pins:

- bash (3.2 or newer), coreutils (`mktemp`, `sha256sum`, `date`), `sed`, `grep`, `awk` (gawk on GitHub's runners), `tar`, `gzip`,
  `diff`, `cmp`, `column`, `curl`, `git`, `jq`, GNU `make`;
- the Docker CLI, talking to the sidecar (`DOCKER_HOST`);
- `kind` and `kubectl` (`scripts/smoke-kind.sh` requires both on `PATH`);
  `helm` is taken from `HELM_IMAGE` when missing;
- `sudo` for one best-effort `chown` of evidence files (`|| true`).

The controller's default runner image has bash, coreutils, curl, git, jq,
sudo, tar, unzip and the Docker CLI (its Dockerfile, read 2026-12-24), but
not make, gawk, `column`, kind or kubectl. ⚠️ That the organisation's
configuration uses the default image was read from its values, which set none;
not confirmed with its owners. `tools/build-runner` adds those five.

**Step 2: the pilot.** One workflow, `runner-pilot.yaml`, started by hand
(`workflow_dispatch`), runs on `runs-on: hardened-images-build`:
1. `make verify`;
2. one heavy image's full pull-request job (prefetch, offline build, SBOM, CVE
   gate, preflight dry run, kind smoke test, functional test, mutation
   control); first a Go image (provider-family-aws), then a C image
   (memcached);
3. `make test-hermetic` (proves builds still cannot reach the network);
4. the same jobs on `ubuntu-24.04`, for the timing comparison.
It records each step's duration in the run summary. Nothing in the pilot
pushes or signs.

**Step 3: move the jobs.** In `.github/workflows/build-certify.yaml` and the
other workflows' build and test jobs, `runs-on: hardened-images-build`
(jobs that need no container engine may stay on `ubuntu-24.04`). Raise
`max-parallel` from 6 to the runner set's maximum. The publish jobs that
sign and push (`id-token: write`, registry logins) **stay on GitHub's
runners**: no secret or signing identity ever reaches our runners.
`stakater/actions/harden-runner` works differently on self-hosted runners:
check its documentation and keep it, or record why it is set aside.

**Not changing:** the `openshift-smoke` runner, its rights and its lock; what
any job does; the signing and publishing path.

## Checks (red first)

- The runner definition (no RBAC, the SCC for the ServiceAccount only, node
  selector, toleration, ephemeral) lives in the organisation's runner
  configuration, so its checks belong there, not in this repository's
  `tests/run.sh` (changed 2026-12-24).
- `tests/run.sh`, "no secrets on our runners": no job with `runs-on:
  hardened-images-build` has `id-token: write`, reads a `secrets.` value, or
  logs in to a registry. Fails on a fixture workflow that does.
- `tests/run.sh`: `max-parallel` of every matrix on the label is at most
  `maxRunners` in `.github/build-runners.yaml` (one number, read from one
  place, kept equal to the runner configuration's maximum by whoever changes
  it).
- The pilot itself (step 2) is the image-level check: it must pass, and
  `make test-hermetic` must pass on our runners.
- Manual, by the runner configuration's owners after applying it: a pod in the build
  namespace cannot list pods (`kubectl auth can-i --list` shows nothing), and
  no other pod is scheduled on the build nodes.

## Human steps and outward-facing actions

- The owner accepts ADR-007 revision 7.
- The cluster's owners: create the build nodes (MachineSet and taint) and
  the namespace, ServiceAccount, SCC binding and NetworkPolicy above.
- The runner configuration's owners: add the runner definition ("What the
  runner configuration must provide"), with the published runner image, and
  its registering credential (a secret on the cluster, never in this
  repository).
- The owner: pin the published runner image in `tools.env` by a pull request
  once `tools.yaml` has published it, and start `runner-pilot`.
- An organisation admin: require approval to run workflows for outside
  contributors' fork pull requests (its strictest setting), create the runner
  group limited to this repository with public repositories allowed, and set
  the visibility of the `tools/build-runner` package (public, as
  `tools/hermeto`, or a pull secret for the cluster).
- The owner merges each step.

## Out of scope

- Moving signing and publishing off GitHub's runners (they stay there).
- Fixed names that would collide if two jobs shared one Docker (SA-10722):
  each runner pod has its own Docker, so they do not. SA-10722 removed them
  anyway, for local runs in parallel and any runner that does share an
  engine: each kind cluster, local registry (and its network and host port)
  and self-test tag is the run's own (`run_name` in `scripts/lib.sh`), and a
  cleanup deletes only what its run made. Still shared: the build's own tag,
  `localhost/stakater/<name>:build`, which `build-certify.yaml`, the Makefile
  and the stack test hand on between steps; two jobs building the same image
  on one engine at once would still overwrite it (SA-10834). And a run
  killed before its cleanup leaves its cluster or registry behind, which
  nothing reclaims on a long-lived engine any more (SA-10835).
- Autoscaling the cluster's nodes: `maxRunners` is bounded by the build
  nodes the owners provide.

## Fallback

If kind will not run in the runner pod on OpenShift, run the build steps on
our runners and the kind smoke test on GitHub's, and decide with the owner
between VMs (OpenShift Virtualization, or plain VMs) and running the
pull-request smoke test in a namespace of a real cluster.

## Done means

- ADR-007 revision 7 accepted; the checks above green; `make verify` green.
- The pilot passed both heavy images and `make test-hermetic` on our runners,
  with the timing comparison recorded in this doc.
- Build and test jobs run on `hardened-images-build`, `max-parallel` raised,
  and no job waits for a GitHub runner except the publish jobs.
- README "What a pull request runs", `docs/setup.md` and CLAUDE.md updated.
- SA-10627 and SA-10626 closed with the pull requests listed.
