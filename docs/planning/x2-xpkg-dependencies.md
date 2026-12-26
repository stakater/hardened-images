# X.2 — a package's smoke test installs its dependencies

Story: `docs/roadmap.md` X.2 (👍 approved by the owner 2026-12-23: "approve
SA-10594"). Jira SA-10594. Driver: #606 (provider-aws-s3, SA-10347), whose
smoke test stops at "Installed" because Crossplane cannot resolve its
dependency, our `provider-family-aws`.

## Why (one paragraph)

Every member of crossplane-contrib/provider-upjet-aws except the family's own
provider declares `dependsOn: provider-family-aws`, which holds the
ProviderConfig kinds (`aws.upbound.io`, `aws.m.upbound.io`, five CRDs) that
every member's resources reference. Our build rewrites the dependency to
`ghcr.io/stakater/ubi/provider-family-aws` (ADR-005 rule 3). But
`scripts/xpkg-smoke.sh` pushes only the package under test into the test
namespace's registry; the factory's packages are private (ADR-002 rev 23), so
Crossplane in the test cluster cannot pull the dependency from GHCR without a
credential; and the test is meant to need no route to the internet. So no
member can pass its smoke test, and six members are waiting (s3, ec2, iam,
kms, organizations, route53: SA-10347, SA-10342 to SA-10346). Our
`provider-family-aws` was merged on 2026-12-23 (#610) and is published as
`v2.10.0-1` (`sha256:0d2eb1aef714a71dbcaa5c5468b2d9ade4985094d5f0d09ff662121572029be0`,
`approved/images.yaml`).

## Governing constraints

- **ADR-005 rule 3:** a package's dependencies name our packages; the test
  must install **our** published build of the dependency, never upstream's.
- **ADR-005 rule 4 (air gap):** a customer mirrors our packages and sets a
  Crossplane `ImageConfig` (`matchImages` prefix → `rewriteImage.prefix`).
  The smoke test should resolve dependencies the same way, so it exercises
  the customer's path. Needs Crossplane ≥ 1.20; the smoke test runs our
  Crossplane v2.5.0 (`CROSSPLANE_IMAGE`, `tools.env`).
- **ADR-004 / CLAUDE.md invariant 3:** every input is pinned by digest. A
  dependency is a pin in `tools.env`, tracked by Renovate, like
  `FUNCTION_KCL_IMAGE` for `functional-helper-function.sh`.
- **ADR-010:** the do-nothing stand-in must still fail the functional test.
  The stand-in replaces only the image under test; the dependency stays.
- **ADR-002 rev 23 / DS.3:** packages are private. CI already logs in to GHCR
  with `packages: read` in the image jobs; the dependency is pulled there and
  pushed into the test's own registry, so Crossplane needs no credential.
- **CLAUDE.md "A check that cannot run must fail":** a dependency with no pin
  in `tools.env` fails the smoke test, with its name; it is never skipped.
- **Leftovers (`scripts/leftovers-allowed.txt`, P.2):** everything
  cluster-scoped this creates (the dependency's Provider, its
  DeploymentRuntimeConfig, the ImageConfig) is removed by
  `scripts/xpkg-smoke-cleanup.sh`: the OpenShift test cluster outlives the run.

## Prior art

- `scripts/functional-helper-function.sh`: installs one of our published
  Crossplane functions, pinned by digest in `tools.env`, under the same
  restrictions as the package under test. X.2 does the same for a provider
  that the package under test depends on.
- ADR-005's spike (2026-11): Crossplane fetched a dependency by itself from
  where `dependsOn` named it, `ghcr.io/stakater/ubi/function-kcl`, when that
  package was public. X.2 keeps that resolution, pointed at the test's own
  registry by an `ImageConfig`.
- Crossplane's documented air-gap setup (`ImageConfig` with
  `rewriteImage`), the same reference ADR-005 rule 4 copies.

## Design

### 1. A pin per dependency (`tools.env`)

```
# renovate: datasource=docker depName=ghcr.io/stakater/ubi/provider-family-aws
PROVIDER_FAMILY_AWS_IMAGE=ghcr.io/stakater/ubi/provider-family-aws:v2.10.0-1@sha256:0d2eb1aef714a71dbcaa5c5468b2d9ade4985094d5f0d09ff662121572029be0
```

The variable name is the dependency's last path element, upper-cased, `-` to
`_`, plus `_IMAGE`. `pr-images.sh` already lists the images that name a pin
when it moves, so a bump of this pin re-tests the members.

### 2. `scripts/xpkg-deps.sh` (new): what to install, as data

```
scripts/xpkg-deps.sh <package.yaml>   ->   one line per dependency:
<package name in dependsOn> <pinned reference from tools.env> <kind: provider|function>
```

Reads `spec.dependsOn` of the package's `/package.yaml` (the built image's,
extracted by `xpkg-smoke.sh` as it already reads the image). It fails if a
dependency is not one of ours (`ghcr.io/stakater/ubi/`, rule 3), or has no
pin. Kept separate from `xpkg-smoke.sh` so that `tests/run.sh` can test it
without a cluster.

### 3. `scripts/xpkg-smoke.sh`: install them first

After the registry is up and before the package under test is applied:

1. For each dependency from `xpkg-deps.sh`: pull the pinned reference (CI is
   logged in to GHCR), push it into the test registry as
   `stakater/ubi/<name>:<tag>`, the same way the image under test is pushed
   today (crane, copied in, never bind-mounted: SA-10174), and make the image
   available to the node as the image under test is (`kind load` on kind;
   ⚠️ on OpenShift, see question 1 below).
2. One `ImageConfig` named `xpkg-smoke-mirror`: `matchImages` prefix
   `ghcr.io/stakater/ubi/` → `rewriteImage.prefix`
   `<registry cluster IP>:5000/stakater/ubi/` — the customer's air-gap path.
3. Each dependency as a Provider (or Function) installed by the test itself,
   before the package under test: `spec.package` is the dependency's own
   name, `ghcr.io/stakater/ubi/<name>:<tag>`, so that Crossplane's lock
   records the same source the package's `dependsOn` names and resolves it
   as already installed; pulled through the `ImageConfig`; with a
   `DeploymentRuntimeConfig` of its own that runs its pod under the same
   restrictions as the package under test (arbitrary UID in group 0,
   read-only root, no capabilities, no route to the internet) and pins the
   pod's image to the node-loaded reference. Wait for it Installed and
   Healthy.
4. Then the package under test, as today. Its `dependsOn` is satisfied by
   the installed dependency, so Crossplane installs nothing more.

### 4. The image's own files

- `images/provider-aws-s3/smoke/crd-groups.txt` lists `aws.upbound.io` and
  `aws.m.upbound.io` too: the functional test needs the ProviderConfig kinds.
- No new field in `image.yaml`: the dependencies come from the package itself
  (one source of truth).

### 5. Cleanup

`scripts/xpkg-smoke-cleanup.sh` removes, while Crossplane still runs: the
package under test, then each dependency's Provider and runtime config, then
the `ImageConfig`. Nothing new goes into `leftovers-allowed.txt`.

### What is NOT changing

The member's own build and its `dependsOn` rewrite; the publish path;
`functional-helper-function.sh`; packages without dependencies (their smoke
test runs exactly as today: `xpkg-deps.sh` prints nothing).

## Step 0: a spike, before the implementation

Crossplane's dependency manager decides whether an installed package
satisfies a dependency by its lock entry. Confirm, on a kind cluster with
our Crossplane v2.5.0, by hand, and record the result here:

1. A Provider installed with `spec.package: ghcr.io/stakater/ubi/provider-family-aws:v2.10.0-1`,
   pulled through the `ImageConfig` rewrite, satisfies provider-aws-s3's
   `dependsOn` (`>= 0.0.0-0` on that name), and Crossplane creates no second
   Provider for it.
2. Its `DeploymentRuntimeConfig`'s pod image override holds (the pod runs the
   node-loaded reference).
3. If (1) fails: the fallback is to let Crossplane create the dependency's
   Provider itself and apply our runtime config to it through Crossplane's
   `default` DeploymentRuntimeConfig — note the cost (it would also apply to
   any other package without a runtime config) before choosing it.

**Result (2026-12-23, by hand on kind, upstream Crossplane v2.5.0 and
upstream provider-upjet-aws v2.10.0 mirrored into a registry in the cluster
behind an `ImageConfig`, `matchImages` prefix → `rewriteImage.prefix`):**

1. ✅ A Provider the test installs itself, with `spec.package` the
   dependency's own name (`<registry>/provider-family-aws:<tag>`, pulled
   through the rewrite), satisfies the member's `dependsOn`: Crossplane
   installed no second copy, and the Lock records the member's dependency as
   that source. The fallback (3) is not needed.
2. ✅ The dependency's `DeploymentRuntimeConfig` pod-image override holds;
   the `ImageConfig` does not rewrite it.
3. Found on the way: a package **without** a runtime config gets its pod
   image rewritten to the registry in the cluster too, which the kind node
   cannot pull (plain HTTP). So every package the test installs, the
   dependency and the package under test (as today), has a runtime config
   that pins its pod image to a reference the node can get: on kind, the
   pinned image loaded onto the node by tag (`kind load`, as `smoke-kind.sh`
   loads the image under test; it exports `SMOKE_KIND_CLUSTER`); elsewhere,
   the pinned reference by digest, pulled by the node (question 1).

As built: the dependency's package is named by its tag
(`ghcr.io/stakater/ubi/<name>:<tag>`, the pin without its digest): the copy
in the test's registry is re-saved by the engine, so its digest is not the
pin's, and the lock matches the name, not the digest. Its content is the
pin's. The cleanup also deletes what the test made of the packages' kinds
first (`crossplane_delete_resources`), while every package still runs.

Found after (2026-12-25, SA-10741): with the dependency installed, a member
(ec2, kms, iam, organizations) never reconciled a resource: no condition, no
event, nothing in its log. Crossplane's RBAC manager grants a member of a
provider family the family's kinds (the ProviderConfig and its usages) only
when both packages are named in the same registry and the same first path
segment (`roles.OrgDiffer`, `internal/controller/rbac/provider/roles`,
Crossplane v2.5.0). The member was named by the registry's IP
(`10.96.x.x:5000/stakater/<name>`), the family `ghcr.io/stakater/ubi/...`, so
the member was refused the ProviderConfig. upjet reads it before the
managed reconciler runs (`reconciliationpolicy.Reconciler.setRateLimiter`,
`clients.ReconciliationPolicy`), and controller-runtime's error is not
logged without `--debug`. So with a dependency the package under test is
named `ghcr.io/stakater/ubi/<name>:<version>` too, pushed to the test
registry at `stakater/ubi/<name>:<version>` and reached through the same
`ImageConfig`; and `xpkg-smoke.sh` asks, as the member's service account,
whether it may get a CRD of each provider dependency, so this fails at the
smoke step, with a reason, and not as a silent functional-test timeout.

## Checks (red first)

1. `tests/run.sh`, `xpkg-deps.sh`, on fixture `package.yaml` files:
   no `dependsOn` prints nothing; one dependency of ours with a pin prints
   its name, pinned reference and kind; one without a pin fails naming it;
   upstream's name (`xpkg.crossplane.io/crossplane-contrib/provider-family-aws`)
   fails citing ADR-005 rule 3; two dependencies print two lines.
2. `tests/run.sh`, the manifests `xpkg-smoke.sh` would apply, rendered
   without a cluster (an `XPKG_SMOKE_RENDER=1` mode that prints them and
   stops): the `ImageConfig` with the right prefixes; the dependency's
   Provider with its own name as `spec.package` and a runtime config with
   the restricted security context and the no-internet label.
3. `tests/run.sh`: the cleanup removes the `ImageConfig` and the
   dependency's Provider and runtime config (the existing cleanup tests'
   pattern).
4. CI, the image level: #606 (provider-aws-s3) passes its smoke and
   functional tests; the do-nothing stand-in still fails; nothing is left on
   the OpenShift cluster after its level-2 run.

## Human steps and outward-facing actions

- ⚠️ Question 1, for the owner or whoever runs the OpenShift test cluster: on
  OpenShift the node pulls the dependency's pod image from GHCR by digest.
  Does the test cluster hold a GHCR read credential for private packages
  (DS.3 precondition)? If not, the level-2 run of a member fails until it
  does; the kind run is unaffected.
- Merging (the owner). None of: secrets, Partner Connect, Red Hat.

## Out of scope

- A stack (`stacks/aws-family`) that builds the family provider and a member
  from one checkout: not needed while each member pins our published family
  provider; reconsider if a member and the family must change together.
- Dependencies that are not ours: refused (ADR-005 rule 3), not supported.
- Functions as dependencies: `xpkg-deps.sh` reports the kind; installing a
  function dependency reuses `functional-helper-function.sh`'s manifest. Only
  providers are needed now; a function dependency is tested when one exists.

## Done means

- `docs/roadmap.md` X.2 ✅ with a Done line.
- All checks above green; `make verify` green; #606's CI green with the
  dependency installed from the test registry.
- Docs: `CLAUDE.md` (layout line for `xpkg-deps.sh`, and `xpkg-smoke.sh`'s
  line), ADR-005 (rule 4 now also describes the test; a reference to this
  story), `docs/testing.md` (a package's dependencies in the smoke test).
- Jira SA-10594 Done; the six members' tickets unblocked.
