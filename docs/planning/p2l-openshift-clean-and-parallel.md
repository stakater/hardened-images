# P.2l — the OpenShift test runs clear their own leftovers, and run in parallel where they cannot collide

Story: `docs/roadmap.md` P.2l (👍 approved by the owner 2026-12-31). Driver:
the daily re-test of 2026-12-31 (run 52911277492) took about 15 hours and
failed 26 images on four CRDs and two namespaces of ours stuck terminating
(janitor run 52893476773: "6 still terminating (a finalizer holds each: a
person must clear them)"). The owner, the same day: "this is horrible! 15
hrs ... we need to be smarter here as I believe 90% of these can be run in
parallel! its just that we need to have some sensible mechanism to define if
there is something which can collide with someone else! otherwise go in
parallel and finish!" and "i hate this that we have to involve someone to fix
this! before next run the first thing should be that it runs and does the
cleanup". Decision: ADR-007 revision 8, rules 4 to 7.

## Why (one paragraph)

Two separate faults made one bad day. A test whose controller puts a
finalizer on its own custom resources (Crossplane's `in-use.crossplane.io`,
Grafana operator's `operator.grafana.com/finalizer`) leaves them stuck when
the controller goes first; the namespace and the CRD then never finish
deleting, the CRD guard refuses every later test of that group, and the
only fix was a person with cluster-admin (`docs/testing.md`, "When a
leftover is stuck deleting"). Separately, every OpenShift job waits for
every other one, although most tests touch nothing outside their own
project: 146 jobs at about six minutes each is 15 hours.

## Governing constraints

- ADR-007 rev 6 rules 1 to 3 stay: never touch an object the run did not
  create; never install a CRD the cluster already has; never read a secret
  outside the test's project. Rev 8 adds rules 4 to 7 (clear our own stuck
  leftovers; declare the scope; enforce it; one shared-or-exclusive lock).
- ADR-007 rev 3/6: the `openshift-smoke` runner runs only code merged to
  `main` or dispatched by a maintainer, never a pull request; `tests/run.sh`
  checks every self-hosted job's `if:` and permissions.
- P.2h's lock contract (`docs/testing.md`) is kept: other repositories take
  the one Lease `openshift-test-cluster` in `openshift-test-lock` and are
  not changed by this story.
- CLAUDE.md: a check that cannot run fails; never weaken a check (the
  leftover check and the CRD guard stay, scoped); workflows use only
  `stakater/actions` by SHA; bash 3.2 and 5.

## Prior art

`docs/references.md` §44: the Kubernetes e2e suite's `[Serial]` and
`[Disruptive]` labels and its parallel and serial jobs; Ginkgo's parallel
processes, `Serial` specs run on process 1 after the others, and a
namespace per process; Kubernetes' finalizer guidance. Not found: per-group
locks on a cluster shared by several repositories (listed under Gaps).

## Design

### Step 1: automatic cleanup (rule 4)

`scripts/smoke-sweep.sh`, after its delete-and-wait loop, for every object it
deleted that is still terminating, and for every terminating CRD of a group
some `images/*/smoke/crd-groups.txt` declares that nothing else manages (no
OLM label, no owner reference, no other test owner's label):

1. Finds the custom resources that hold it: for a `smoke-*` namespace, every
   object of a namespaced CRD kind in it that has finalizers (the namespace's
   status names the kinds: "Some resources are remaining: <crd> has N
   resource instances"; the sweep lists each CRD kind named there); for a
   CRD, every object of its kind.
2. Keeps only ours: in a `smoke-*` namespace; or cluster-scoped and of a CRD
   that carries `stakater.com/smoke-run`. Never one whose
   `stakater.com/test-owner` is another owner's.
3. Keeps only those whose controller is gone: no pod in phase `Running` or
   `Pending` in the resource's namespace, or, for a cluster-scoped one, in
   the namespace the CRD's run label names (absent counts as none).
4. Removes their finalizers (`kubectl patch --type=merge -p
   '{"metadata":{"finalizers":null}}'`), prints `cleared - <kind>/<name> in
   <namespace> (finalizers: …): <reason>`, and waits again
   (`SMOKE_SWEEP_TIMEOUT`).
5. Prints `swept` or `still terminating` as before; the summary line says
   how many were cleared. A finalizer of a built-in kind is never touched.

The janitor (`openshift-janitor.yaml`) already runs the sweep; it gains
nothing but the summary. `docs/testing.md` "When a leftover is stuck
deleting" says the sweep now does it, and what a person still does for an
object without our mark.

### Step 2: parallel runs (rules 5 to 7)

- **Declaration.** Derived, not written 148 times (a change to every
  `image.yaml` would rebuild and republish every image):
  `scripts/test-scope.sh <dir>` prints `scoped` for an image with
  `smoke/crd-groups.txt`, `kind: xpkg`, `charts:`, or a cluster-scoped kind
  named in `smoke/*.yaml`, `smoke/deploy.sh`, `smoke/cleanup.sh` or
  `functional/`, and `namespaced` otherwise. `image.yaml` may declare
  `test.cluster: serial` (with `test.clusterReason`) or `scoped`, never a
  value less careful than the derived one: check-image rule 44.
- **Namespaced runs.** `scripts/smoke-test.sh` with `SMOKE_SCOPE=namespaced`
  makes the project and labels it as today (runner identity), then a
  ServiceAccount `smoke-tester` in it, a RoleBinding to the ClusterRole
  `admin` in it, a token (`kubectl create token`, one hour), and a
  kubeconfig with that token only; the deploy, functional test, cleanup and
  pod apply run with it (`KUBECONFIG`). The before/after check covers the
  objects labelled with the run id (the project and the SCC the harness
  makes), and the run fails if `kubectl auth can-i create
  clusterroles` says yes for the tester (the enforcement must hold).
- **Scoped runs.** `SMOKE_SCOPE=scoped`: the snapshot keeps only objects
  attributable to the run (ADR-007 rule 6's list); mark_new labels only
  those; what no run's marks explain is left to the janitor and
  `cluster-hygiene.sh`.
- **Locks.** `scripts/cluster-lock.sh run [--shared] [--group <g>]... --
  <cmd>`. Without options: the P.2h contract, unchanged (exclusive).
  `--shared`: joins the session on the same Lease (holder
  `hardened-images/shared`, members in the annotation
  `stakater.com/lock-members` as `{"<id>": "<renewTime>"}`, every write with
  the resourceVersion read; a member not renewed within the lease duration
  is dropped by the next writer; the last member deletes the Lease; no join
  once `acquireTime` is 45 minutes old). `--group <g>`: also one Lease
  `openshift-test-group-<g>` per group, exclusive, taken in sorted order
  after the session. `scripts/test-scope.sh --locks <dir>` gives the lock
  names: each declared group reduced to the shortest group declared by any
  image that it equals or ends with `.<that group>`.
- **The sweep in a session** (decided 2027-01-01, the main session's
  default, reversible; ADR-007 rev 8 clarification): it runs only in a job
  that takes the whole-cluster Lease exclusively or starts a new shared
  session (the first member); a job joining a live session skips it
  (`CLUSTER_LOCK_MODE=member`, exported by `cluster-lock.sh`); every job still
  removes its own run by its run label. The simplest rule that can never
  delete a live member's objects. Check: `tests/run.sh` "a job that joined a
  live shared session deletes nothing".
- **Workflows.** `retest.yaml` and `build-certify.yaml` `openshift` jobs:
  the job-level `openshift-smoke` concurrency group goes; `max-parallel`
  from `.github/openshift-runners.yaml` (the runner scale set's maximum,
  written here as `.github/build-runners.yaml` is); the step calls
  `cluster-lock.sh` with the options `test-scope.sh` prints for the image.
  The janitor keeps the exclusive lock. `tests/run.sh` keeps its checks of
  the self-hosted jobs.

Not changing: the RBAC the cluster's owners apply
(`deploy/openshift-runner/rbac.yaml`), the leftovers list, the CRD guard's
rule, other repositories' jobs.

## Checks (red first)

`tests/run.sh`, section "smoke-test.sh on a long-lived cluster" (its stub
kubectl) and "cluster-lock.sh":

- a terminating `smoke-*` namespace held by a custom resource of ours with
  no pod left: the finalizers are removed, `cleared - …` printed;
- the same with a pod still running in the namespace: not cleared;
- a terminating CRD with our run label, its cluster-scoped custom resource:
  cleared; a custom resource of it in a namespace not named `smoke-*`: not;
- a custom resource whose test-owner label is someone else's: not cleared;
- a terminating CRD with no mark and no declared group: nothing patched;
- never a patch of a namespace or a CRD itself;
- locks: two `--shared` holders at once; an exclusive taker waits for a
  session and a `--shared` taker waits for an exclusive holder; a stale
  member is dropped; the last member deletes the Lease; overlapping
  `--group`s exclude each other, others do not; no join after 45 minutes;
- check-image rule 44 fails each refused combination (fixtures);
- a namespaced run uses the tester kubeconfig for the deploy and the test,
  and fails if the tester can create a ClusterRole.

## Human steps and outward-facing actions

- Merging each pull request (the owner authorized merging green ones).
- `gh workflow run openshift-janitor.yaml --ref main` after step 1 merges;
  it waits for the `openshift-smoke` group, so behind a running re-test.
- The runner scale set's maximum (the organisation's runner configuration,
  outside this repository) sets how many OpenShift jobs run at once; if it
  is 1, nothing runs in parallel until its owners raise it. ⚠️ Not read.
- A manual re-test (`gh workflow run retest.yaml --ref main`) to measure.

## Out of scope

- Other repositories adopting `--shared` or `--group` (they may; the
  contract is unchanged for them).
- Several OpenShift versions (P.2e).
- Removing the runner's cluster-admin (ADR-007 rev 6).

## Done means

The roadmap Done line; `make verify` green; `docs/testing.md` (stuck
leftovers, the lock, parallel runs), README "Status" and CLAUDE.md layout
lines for `test-scope.sh` updated; the janitor's log shows the four CRDs and
two namespaces cleared; the re-test's duration before and after recorded
here.
