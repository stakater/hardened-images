# P.2h — one lock on the OpenShift test cluster, for every repository

Story: `docs/roadmap.md` P.2h (👍 approved by the owner 2026-12-07; Jira
SA-10148). Driver: a second repository (the catalogue repository) now runs
its tests on the same dedicated OpenShift test cluster as this one.

## Why (one paragraph)

Every job on the OpenShift test cluster must run alone: a run lists the
cluster's cluster-scoped objects before and after itself and fails if one it
did not create changed or disappeared (ADR-007 rev 6 rule 1), and it sweeps
what earlier runs left before it starts. Today "alone" comes from the GitHub
concurrency group `openshift-smoke` with `queue: max` (story P.2f). A
concurrency group is per repository: a job of another repository in a group
of the same name is not ordered against ours. So a job of the catalogue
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
well inside the duration; on release clear the holder rather than delete.
What differs: we compare `renewTime` with our own clock (client-go uses the
time it last saw the record change), so clock skew between two runners counts
against the 600-second duration; both runners are pods on the same cluster.

## Design

`scripts/cluster-lock.sh run -- <cmd...>`: takes the lock, runs the command,
always releases (EXIT, INT and TERM traps), exits with the command's status.

- **Lease** `openshift-test-cluster` in namespace
  `stakater-actions-runner-controller`. That namespace exists (the runner
  runs there, ADR-007) and the runner, being cluster-admin, may write it. A
  dedicated namespace was considered and rejected: whichever job first
  created it would add a cluster-scoped object while another repository's
  unlocked run was listing the cluster, failing that run (rule 1), and it is
  one more object for the cluster's owners. ⚠️ Assumed: the other
  repository's runner is cluster-admin too (or may write Leases there);
  otherwise its owners grant `get,create,update` on `leases` in that
  namespace.
- **Holder** `<GITHUB_REPOSITORY>/<GITHUB_RUN_ID>/<GITHUB_RUN_ATTEMPT>/<GITHUB_JOB>/<RUNNER_NAME>`
  (`local/<pid>/...` off GitHub). The runner name is added because matrix
  jobs of one run share the job id; each ARC runner pod has its own name.
- **Duration** 600 s (`CLUSTER_LOCK_DURATION`), renewed every third of it by
  a background loop that stops with the command, and stops itself if the
  script dies (it checks its parent). A lock that is lost while the command
  runs (someone else took it over) fails the run after the command ends.
- **Take:** read the Lease. Absent: `kubectl create` (fails if it exists).
  Present with no holder, our holder, or `renewTime + duration < now`:
  `kubectl replace` carrying the observed `resourceVersion`. A create that
  finds it exists, or a replace that conflicts, means another taker won: read
  again. Held and valid: wait, printing the holder and since when, polling
  from 10 s (`CLUSTER_LOCK_POLL`) doubling to 60 s, for at most 7200 s
  (`CLUSTER_LOCK_WAIT`), then fail. Any other kubectl error fails at once.
  The Lease is never deleted.
- **Release:** read; only if we still hold it, `kubectl replace` without a
  holder, with the observed `resourceVersion` (retried on conflict).
  Otherwise say who holds it and leave it alone.
- **Wired in** to every job on the OpenShift runner, around its one cluster
  step: `build-certify.yaml` `openshift` (the smoke test), `retest.yaml`
  `openshift` (each image's re-test), `openshift-janitor.yaml` (the sweep).
  Each job's `timeout-minutes` grows by the 120 minutes it may wait.
  `tests/run.sh` requires every self-hosted job to call it.
- **Another repository adopts it** by fetching `scripts/cluster-lock.sh` and
  `scripts/lib.sh` + `tools.env` from a pinned commit of this repository and
  running its cluster step as `scripts/cluster-lock.sh run -- <step>`. Same
  Lease name and namespace, fixed in the script.

Not changing: the concurrency groups, the sweep, the before/after listing,
the RBAC file.

## Checks (red first)

`tests/run.sh`, section "cluster-lock.sh", with a stub kubectl that keeps the
Lease in a file and implements create (AlreadyExists) and replace
(resourceVersion Conflict):

- a free lease is taken, the command runs, and the lease is released after;
- the command's exit status is returned, and the lock released when it fails;
- a second taker waits while the first runs (and renews past one duration),
  then takes it after the release;
- an expired lease of another holder is taken over;
- a lost create race (another holder appears) and a lost replace race
  (conflict) are re-read, not taken: the other holder keeps it;
- a valid lease of another holder: wait up to the limit, then fail clearly,
  the lease untouched;
- a lease taken over by someone else during the run is not released by us,
  and the run fails;
- a kubectl error that is neither fails at once;
- every self-hosted job runs its cluster step through the lock (workflow rule).

## Human steps and outward-facing actions

- None to build it. Nothing is applied to a cluster and no workflow is
  dispatched on the self-hosted runner by this change.
- ⚠️ The first scheduled run after merge is the first use on the cluster: the
  owner reads its log for "took the cluster lock".
- The catalogue repository's owners wire their own jobs (Jira SA-10148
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
