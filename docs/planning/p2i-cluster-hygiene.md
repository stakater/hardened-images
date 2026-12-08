# P.2i — a reviewed, automated cleanup of the OpenShift test cluster

Story: `docs/roadmap.md` P.2i (👍 approved by the owner 2026-12-07, Jira
SA-10168). Driver: SA-10123 (5 images blocked by cert-manager CRDs already on
the cluster) and SA-10152 (7 Crossplane packages blocked by a mutating
admission webhook that times out after 13 s).

## Why (one paragraph)

The dedicated OpenShift test cluster holds cluster-scoped objects that stop
12 images from being tested there: cert-manager's six CRDs
(`certificates`, `issuers`, `clusterissuers`, `certificaterequests`,
`challenges.acme`, `orders.acme` `.cert-manager.io`), which the CRD guard
(ADR-007 rev 6 rule 2) refuses to adopt, and a mutating webhook whose calls
time out. Most likely both are leftovers of our own early runs, made before
runs labelled what they create (#293 added `stakater.com/smoke-run`). The
guard rules are right to stop a *test* from touching an unmarked object. What
is missing is a separate, reviewed way to find such leftovers, say why each
is believed to be ours or dead, and remove exactly those.

## Governing constraints

- ADR-007 rev 6, rule 1: a test never touches a cluster-scoped object it did
  not create. Unchanged: the hygiene tool is not a test, it is a separate,
  manually dispatched job whose list a person reads before any `--apply`.
- ADR-007 rev 6, rule 2: a test never installs a CRD the cluster already has.
  Unchanged; the tool removes leftovers so the guard passes honestly.
- ADR-007 rev 6, rule 3: no secret is read outside a test's namespace. The
  tool reads no Secret: a Helm release is taken to still exist while its
  namespace exists (Helm keeps the release in a Secret there), which is
  conservative.
- The runner's own RBAC (`runner_protected`, `scripts/lib.sh`) and
  `scripts/leftovers-allowed.txt` are never listed or touched; nor is
  OpenShift's own (a name starting `system:` or `openshift`, or a
  `release.openshift.io/` / `include.release.openshift.io/` annotation).
- Self-hosted jobs (tests/run.sh): no pull-request trigger and an `if:` that
  refuses one, `contents: read` only, no secret, concurrency group
  `openshift-smoke` with `queue: max`. Only `stakater/actions/*@<sha>`.
- The log is public: one line per object, kubectl name and reason, namespace
  names only; never a spec, never data.
- The cluster lock (P.2h, SA-10148, `scripts/cluster-lock.sh`) was not on
  `main` when this was built: the workflow keeps the concurrency group; it
  should run under the lock once that lands (another repository tests on the
  same cluster).

## Prior art

`docs/references.md` §21: kube-janitor (rules with an `id` used in its log,
and a dry-run mode used "as a safety flag to prevent any deletion"), Boskos's
janitor (cleans what a test leaves before the resource is reused), and the
ownership markers Kubernetes tools already set (OLM's `operators.coreos.com/`
labels, `ownerReferences`, Helm's `meta.helm.sh/release-*` annotations).
**What we add:** dry run is the default and the only scheduled mode (there is
no schedule: a person dispatches), every candidate says why, and a CRD with
custom resources outside test namespaces is never removable.

## Design

1. **Owner label.** `scripts/smoke-test.sh` labels the run's namespace and,
   before cleanup, every cluster-scoped object that appeared during the run,
   with `stakater.com/smoke-run=<run>` **and**
   `stakater.com/test-owner=hardened-images`. Sweep and cleanup still select by
   the run label.
2. **`scripts/cluster-hygiene.sh [--apply]`** prints one line per candidate:
   `remove - <kind.group/name>: <reason>` or
   `person - <kind.group/name>: <reason>` (needs a person; never deleted),
   then a count. Candidates:
   - (a) objects labelled `stakater.com/test-owner=hardened-images` or
     `stakater.com/smoke-run` (no test runs while this job holds the
     `openshift-smoke` group, so none is held by a running test). An object
     whose `test-owner` is another value is not ours and is skipped.
   - (b) unmarked objects that match what one of our tests installs: a CRD
     of a group in any `images/*/smoke/crd-groups.txt` (not the `unserved`
     ones, which the cluster serves itself), or a webhook configuration,
     ClusterRole or ClusterRoleBinding matching a pattern in
     `scripts/hygiene-ours.txt` (one ERE per line with a reason, reviewed like
     `leftovers-allowed.txt`). Only if nothing else manages it: no OLM label
     (`operators.coreos.com/*`, `olm.*`), no `ownerReferences`, no Helm
     release annotation whose namespace still exists. A webhook configuration
     of ours whose service still runs outside a `smoke-*` namespace, and a
     ClusterRoleBinding of ours that binds a service account in a live
     non-`smoke-*` namespace, need a person.
   - (c) mutating and validating webhook configurations every one of whose
     webhooks calls a Service that does not exist (the API server waits for
     it until its timeout): removable whatever the name, saying whether it
     also matches ours; partly dead, or managed by OLM or an owner: a person.
   For every CRD candidate the tool counts its custom resources (namespace
   names only). Any outside a `smoke-*` namespace, any cluster-scoped one, or
   a list that fails: `person` ("in use: needs a person").
   Without `--apply`: print, exit 0. With `--apply`: delete the `remove`
   lines by name, webhooks first, then CRDs, then RBAC, then the rest
   (namespaces through the project API on OpenShift); then get each again
   and fail if any remains.
3. **`.github/workflows/cluster-hygiene.yaml`**: `workflow_dispatch` only,
   input `apply` (boolean, default false), on `[self-hosted, openshift-smoke]`,
   group `openshift-smoke`, `queue: max`, `contents: read`, checkout without
   persisted credentials, the list in the job summary.

Not changing: `smoke-sweep.sh`, the janitor, the guard rules, any image's
deploy or cleanup.

## Checks (red first)

`tests/run.sh`, unit level, stub kubectl playing a cluster from fixture JSON:
- the run label and the owner label are both set on new objects and the
  namespace (smoke-test);
- an OLM-managed cert-manager CRD is not listed; an unmarked cert-manager CRD
  with no custom resources is `remove`; one with a resource in a non-`smoke-*`
  namespace is `person` and names that namespace;
- a webhook whose service is missing is `remove` and names the service; one
  whose service exists and does not match ours is not listed;
- a labelled leftover ClusterRole is `remove`; one labelled with another
  owner is not; the runner's ClusterRole and binding never appear; a
  `leftovers-allowed.txt` match never appears;
- dry run deletes nothing; `--apply` deletes exactly the `remove` lines,
  webhooks before CRDs before RBAC, and fails when one remains;
- the workflow: dispatch only, self-hosted rules (existing check), and the
  expected list of self-hosted workflows includes it.

## Human steps and outward-facing actions

The parent session (with the owner) dispatches the dry run after merge, shows
the owner the list, and only then dispatches with `apply: true`. No agent
dispatches or runs anything against the cluster for this story.

## Out of scope

- A schedule: this stays manual until a few dry runs have been read.
- Namespaced leftovers outside `smoke-*` namespaces.
- Webhooks whose Service exists but has no ready endpoints (also time out):
  listed only if a later dry run shows a need.
- The cluster lock (P.2h): adopted by this workflow once it is on `main`.

## Done means

Unit cases green, `make verify` green, README and CLAUDE.md layout list the
new script and workflow, references §21 added; after merge, a dry run is read
by the owner; SA-10123 and SA-10152 are revisited with its output.
