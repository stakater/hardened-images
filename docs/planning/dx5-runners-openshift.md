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

**Step 1: the build runners' place on the cluster** (`deploy/build-runners/`,
applied by the cluster's owners):
- Their own namespace, `hardened-images-build-runners`, and their own
  ServiceAccount with **no RBAC at all** (no role, no binding). A job never
  needs the Kubernetes API of this cluster: kind gives each job its own.
- `system:openshift:scc:privileged` for that ServiceAccount only, for the
  Docker sidecar.
- **Their own nodes:** a MachineSet (or labelled nodes) with a taint
  `hardened-images/build-runner=true:NoSchedule`, which only the build
  runners tolerate, and a node selector so they run nowhere else. The
  cluster-admin runner and the OpenShift tests never schedule there. So a
  build job that escapes to its node finds no other pod's token on it.
- A NetworkPolicy: the runner pods may reach GitHub, the registries the
  prefetch step and the tools use, and nothing inside the cluster.
- A runner scale set (Actions Runner Controller), scoped to this repository,
  name `hardened-images-build`, `minRunners: 0`, `maxRunners` set by the
  owner (start at 4 for the pilot), each runner **ephemeral** (one job, then
  the pod is deleted).
- Pod shape: the runner container and a Docker sidecar. Docker's storage
  (`/var/lib/docker`) on an `emptyDir` on the node's local disk, never a
  network volume. Caches that are safe to share go on one ReadWriteMany
  volume mounted read-mostly: the trivy and grype databases, and Hermeto's
  download cache if the pilot shows it is reused. Requests and limits per pod
  from the pilot's measurements (start: 4 CPU, 16 GiB, 100 GiB ephemeral
  storage, like a GitHub runner).
- The runner image: built by this factory like any tool image (`tools/`,
  ADR-003 decision 12 pattern), pinned by digest in `tools.env`, with what
  the jobs call on the host: bash, git, jq, kind, kubectl, the Docker CLI.
  Step 2 lists exactly what is missing.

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

- `tests/run.sh`, "build runners": `deploy/build-runners/` binds no role to
  the build ServiceAccount, grants the privileged SCC to it only, and every
  pod template has the node selector, the toleration and the ephemeral
  setting. A file that binds anything fails.
- `tests/run.sh`, "no secrets on our runners": no job with `runs-on:
  hardened-images-build` has `id-token: write`, reads a `secrets.` value, or
  logs in to a registry. Fails on a fixture workflow that does.
- `tests/run.sh`: `max-parallel` of every matrix is at most the runner set's
  `maxRunners` (one number, read from one place).
- The pilot itself (step 2) is the image-level check: it must pass, and
  `make test-hermetic` must pass on our runners.
- Manual, by the cluster's owners after applying step 1: a pod in the build
  namespace cannot list pods (`kubectl auth can-i --list` shows nothing), and
  no other pod is scheduled on the build nodes.

## Human steps and outward-facing actions

- The owner accepts ADR-007 revision 7.
- The cluster's owners: create the build nodes (MachineSet and taint), apply
  `deploy/build-runners/`, install the runner scale set with a GitHub App or
  token of the organisation (a secret on the cluster, never in this
  repository), and set `maxRunners`.
- An organisation admin: require approval to run workflows for outside
  contributors' fork pull requests, and limit the runner group to this
  repository.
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
