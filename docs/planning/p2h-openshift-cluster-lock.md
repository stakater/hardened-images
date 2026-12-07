# P.2h — one lock on the OpenShift test cluster, for every repository

Story: `docs/roadmap.md` P.2h (👍 approved by the owner 2026-12-07; Jira
SA-10148). Driver: a second Stakater repository now runs
its tests on the same dedicated OpenShift test cluster as this one.

## Why (one paragraph)

Every job on the OpenShift test cluster must run alone: a run lists the
cluster's cluster-scoped objects before and after itself and fails if one it
did not create changed or disappeared (ADR-007 rev 6 rule 1), and it sweeps
what earlier runs left before it starts. Today "alone" comes from the GitHub
concurrency group `openshift-smoke` with `queue: max` (story P.2f). A
concurrency group is per repository: a job of another repository in a group
of the same name is not ordered against ours. So a job of the other
repository and one of ours can run at the same time, install or remove CRDs
and operators under each other, and each fails the other's before/after
check. The lock has to live where both can see it: on the cluster.

## Governing constraints

- ADR-007 rev 6: one job at a time on the cluster; the runner is
  cluster-admin there; the self-hosted jobs hold no secret and only a read
  token. The lock adds no secret and no RBAC: the runner's identity already
  may write Leases in its own namespace.
- ADR-007 rev 6 rule 1: a run must not change a cluster-scoped object it did
  not create. The lock is a namespaced object, in a namespace that already
  exists, so taking it changes nothing the before/after listing sees.
- ADR-002 rule 7: the pattern is copied (below), not invented.
- CLAUDE.md: one step, one script; bash 3.2 and 5; kubectl from the pinned
  image where the runner has none (`pinned_kubectl`); a check that cannot run
  fails; only `stakater/actions` in workflows.
- The concurrency groups stay: they still keep this repository's own jobs in
  line without burning a runner pod on waiting.

## Prior art

Kubernetes Leases (`coordination.k8s.io/v1`) and client-go's leader election
(`k8s.io/client-go/tools/leaderelection`, `resourcelock.LeaseLock`):
`docs/references.md` §20. Copied: one Lease object as the lock;
`holderIdentity`, `acquireTime`, `renewTime`, `leaseDurationSeconds`,
`leaseTransitions`; take it by create, or by update when it is expired, with
the observed `resourceVersion`, so of two takers one loses on conflict; renew
well inside the duration; release on exit rather than let it expire.
What differs: we release by deleting the Lease (with a `resourceVersion`
precondition), as another repository's first lock did,
where client-go clears the holder; and we compare `renewTime` with our own
clock (client-go uses the time it last saw the record change), so clock skew
between two runners counts against the 600-second duration; both runners are
pods on the same cluster.

## The contract (every repository follows it)

Agreed 2026-12-07 with the other repository, whose own Lease lock in
review used another name and namespace, no renewal, a
2-hour abandonment rule and release by delete. Two locks under different
names coordinate nothing, and different expiry rules let one side take over
the other's live lease. So there is one contract, implemented once in
`scripts/cluster-lock.sh`, which other repositories call from a pinned
commit of this one:

1. **One Lease:** name `openshift-test-cluster`, in the fixed namespace
   `openshift-test-lock`, created if absent (both runners are cluster-admin).
   Not a runner's own namespace: the repositories' runners may live in
   different namespaces.
2. **The holder writes** `holderIdentity` (`<repo>/<run id>/<attempt>/<job>`),
   `acquireTime`, `renewTime` and `leaseDurationSeconds`, and renews
   `renewTime` every third of the duration.
3. **Expired** = now > (`renewTime`, or `acquireTime` if `renewTime` is
   missing) + (`leaseDurationSeconds`, or 7200 s if missing). The 7200 s
   default keeps a lease written by the other repository's first lock (no
   `renewTime`, no duration) safe for its 2 hours. Only an expired lease (or
   one with no holder) may be taken over, by an update carrying the observed
   `resourceVersion`.
4. **Release** = delete, only while still the holder, with the observed
   `resourceVersion` as precondition.

## Design

`scripts/cluster-lock.sh run -- <cmd...>`: takes the lock, runs the command,
always releases (EXIT, INT and TERM traps), exits with the command's status.

- **Namespace** `openshift-test-lock`, made with `kubectl create namespace`
  when `kubectl get namespace` finds none; a create that finds it made by
  another job is fine. ⚠️ It is a cluster-scoped object: the first job that
  makes it does so before it lists the cluster, but a run of another
  repository that is not yet using the lock could see it appear and fail its
  before/after check, once. Afterwards it is always there.
- **Holder** `<GITHUB_REPOSITORY>/<GITHUB_RUN_ID>/<GITHUB_RUN_ATTEMPT>/<job>`,
  `<job>` being `CLUSTER_LOCK_JOB` if set, else `GITHUB_JOB` (`local/<pid>/...`
  off GitHub). Matrix jobs of one run share `GITHUB_JOB`, so the re-test sets
  `CLUSTER_LOCK_JOB=openshift-<image>`: the waiting message then names the
  image. Even with equal names nothing breaks: only an expired lease is
  taken over, whoever wrote it.
- **Duration** 600 s (`CLUSTER_LOCK_DURATION`), renewed every third of it by
  a background loop that stops with the command, and stops itself if the
  script dies (it checks its parent). A lock that is lost while the command
  runs (someone else took it over) fails the run after the command ends.
- **Take:** read the Lease. Absent: `kubectl create` (fails if it exists).
  No holder, or expired by rule 3: `kubectl replace` carrying the observed
  `resourceVersion`. A create that finds it exists, or a replace that
  conflicts, means another taker won: read again. Held and not expired:
  wait, printing the holder and since when, polling from 10 s
  (`CLUSTER_LOCK_POLL`) doubling to 60 s, for at most 7200 s
  (`CLUSTER_LOCK_WAIT`), then fail. Any other kubectl error fails at once.
- **Release:** read; only if we still hold it, `kubectl delete --raw
  /apis/coordination.k8s.io/v1/namespaces/openshift-test-lock/leases/openshift-test-cluster -f -`
  with `DeleteOptions` `preconditions.resourceVersion` (retried on
  conflict). Otherwise say who holds it, leave it alone, and fail the run.
  ⚠️ Not run against a real API server: that kubectl reports a failed
  precondition as `Error from server (Conflict)`; kubectl's `RawDelete` does
  send the `-f` body (read in kubectl's `pkg/rawhttp/raw.go`, 2026-12-07).
- **Wired in** to every job on the OpenShift runner, around its one cluster
  step: `build-certify.yaml` `openshift` (the smoke test), `retest.yaml`
  `openshift` (each image's re-test), `openshift-janitor.yaml` (the sweep).
  Each job's `timeout-minutes` grows by the 120 minutes it may wait.
  `tests/run.sh` requires every self-hosted job to call it.
- **Another repository adopts it** by checking out this repository at a
  pinned commit and running its cluster step as
  `<checkout>/scripts/cluster-lock.sh run -- <step>` (it needs
  `scripts/lib.sh` and `tools.env` beside it). Name and namespace are fixed
  in the script.

Not changing: the concurrency groups, the sweep, the before/after listing,
the RBAC file.

## Checks (red first)

`tests/run.sh`, section "cluster-lock.sh", with a stub kubectl that keeps the
Lease in a file and implements create (AlreadyExists), replace and delete
with a precondition (resourceVersion Conflict):

- a free lease is taken, the command runs, and the lease is released after;
- the command's exit status is returned, and the lock released when it fails;
- a second taker waits while the first runs (and renews past one duration),
  then takes it after the release;
- an expired lease of another holder is taken over;
- a lease in the other repository's first lock's shape (no `renewTime`, no
  `leaseDurationSeconds`) under 2 hours old is not taken over; over 2 hours
  old it is;
- the namespace is made when absent, and only then;
- a lost create race (another holder appears) and a lost replace race
  (conflict) are re-read, not taken: the other holder keeps it;
- a valid lease of another holder: wait up to the limit, then fail clearly,
  the lease untouched;
- a lease taken over by someone else during the run is not deleted by us,
  and the run fails;
- a kubectl error that is neither fails at once;
- every self-hosted job runs its cluster step through the lock (workflow rule).

## Human steps and outward-facing actions

- None to build it. Nothing is applied to a cluster and no workflow is
  dispatched on the self-hosted runner by this change.
- ⚠️ The first scheduled run after merge is the first use on the cluster: the
  owner reads its log for "took the cluster lock".
- The other repository's owners wire their own jobs (Jira SA-10148
  follow-up), from a pinned commit.

## Out of scope

- A lock per cluster for several clusters (P.2e): the Lease name would carry
  the cluster; one cluster today.
- Fair ordering between repositories: whoever polls first after a release
  wins; a waiter can starve only if the other repository runs back to back
  for more than two hours.

## Done means

The checks above green in `make verify`; the three self-hosted jobs run
through the lock; `docs/testing.md`, README "How it works", CLAUDE.md layout
and `docs/references.md` §20 updated; a PR open, not merged.
