# C.2 — the hardened Valkey chart, the first chart the factory publishes

Story: `docs/roadmap.md` C.2 (👍 Approved by the owner 2026-12-20). Driver: the
owner's decision of 2026-12-20 to sell hardened images for components no
Stakater product deploys, starting with Valkey for a customer whose API
gateway's rate limiter needs it. Decision: `docs/adr/ADR-012-hardened-helm-charts.md`
revision 4 (Proposed, PR #582). Commercial side: ADR-S004, in the sales
repository, private. Jira: epic SA-10535, SA-10544 to SA-10553.

## Why (one paragraph)

A customer does not deploy an image; they deploy a chart, and the chart decides
which image runs. For every component a Stakater product deploys, ADR-012
revisions 2 and 3 put the hardening in the product's own wrapper chart. Valkey
is deployed by no product, so there is no wrapper to harden: today we would hand
the customer an approved digest and a paragraph, and they would write the chart
— selling the hard part and keeping the easy part. Revision 4 decided the
factory publishes the chart for this case. This story builds the first one.

## Governing constraints

- **ADR-012 rule 5:** upstream's chart pinned by version **and** by the archive's
  SHA-256; a changed archive under the same version fails.
- **ADR-012 rule 6:** every image an approved digest and **the chart's default**,
  because oc-mirror, Zarf and Hauler read defaults only. No values overlay.
- **ADR-012 rules 7 and 8:** one digest-only image list per chart, checked both
  ways. Valkey's three images are all `render`; it exercises no `hook`,
  `argument` or `runtime` path.
- **ADR-012 rule 10:** offline Kyverno gate, fail closed, including our OpenShift
  rule: no fixed `runAsUser`, `runAsGroup` or `fsGroup` in the defaults.
- **ADR-012 rule 12:** no forks. In order: a value upstream offers, a template we
  add, a recorded post-render patch, then a fork as a dated exception. Everything
  this story needs is in the first option.
- **ADR-012 rules 21–27 (revision 4):** `charts/valkey/` with the wrapper under
  `charts/valkey/chart/`, the `chart.yaml` ledger beside it; the chart is public
  and carries no entitlement; the image declares the chart and the chart declares
  the image.
- **ADR-011 decision 6:** `scripts/approved.sh check <ref>` is the one answer to
  "is this image approved?". No second copy of the list in a policy.
- **ADR-001:** revision 4 is Proposed. **This story's PR must not merge before
  PR #582 does.**
- **CLAUDE.md:** secrets by reference only — no password inline in any values
  file. A check that cannot run fails. This repository is public: no private
  repository is named. Docs move with the change.

## Prior art

`docs/references.md` §25, read for revision 1: Big Bang's passthrough chart and
its per-package ledger, Carvel's ImagesLock (digests only), HIP-0015
(`helm.sh/images`), `helm/chart-testing`, the Kyverno policy library. New here:
**story T.3's own harness in this repository** (`scripts/chart-test.sh`,
`scripts/chart-deploy.sh`, `charts:` in `image.yaml`), with `images/openbao` as
the worked example of an image declaring its chart.

## Design

### What upstream is, and its pin

`valkey-io/valkey-helm`, chart `valkey`, **version 1.1.1**, appVersion 9.2.2,
BSD-3-Clause, verified publisher. Its appVersion is exactly the version
`images/valkey` builds.

```
version: 1.1.1
digest:  sha256:89b798eca9e9aac3a7cd5e168bd4c79131210fbcffb10a8548f8ac46665bf106
url:     https://github.com/valkey-io/valkey-helm/releases/download/valkey-1.1.1/valkey-1.1.1.tgz
```

⚠️ **Fetch from the release URL the repository index names, not from the chart
repository path.** `https://valkey.io/valkey-helm/valkey-1.1.1.tgz` answers
**HTTP 200 with an HTML page**, which hashes to `b620507312c5e…`. Rule 5's
checksum is what catches it; a fetch step that trusts the path ships an HTML
file as a chart.

Upstream is a strong chart and most of this story is *not* re-doing its work. It
already ships a NetworkPolicy, a PodDisruptionBudget, a ServiceMonitor, a
PodMonitor, a PrometheusRule and a `values.schema.json`, and it fails closed on
misconfiguration (it refuses replication without persistence, auth with no user,
sentinel without a password, HAProxy without sentinel).

### Layout

```
charts/valkey/chart.yaml          the ledger (ADR-012 rule 21): upstream pin, every
                                  override with its reason, the image list, exceptions
charts/valkey/chart/Chart.yaml    the wrapper: one dependency, valkey 1.1.1, no alias
charts/valkey/chart/values.yaml   our overrides, which become the chart's DEFAULTS
```

`chart/` is a directory of its own because `chart.yaml` and Helm's `Chart.yaml`
collide on a case-insensitive file system (macOS). **No dependency alias**
(rule 2): our values sit under the upstream chart's own name, `valkey:`.

### The overrides, and why each one

| Value | Set to | Why |
|---|---|---|
| `image.registry` / `.repository` | `ghcr.io` / `stakater/ubi/valkey` | Rule 6: our image, as the chart's default |
| `image.tag` | `9.2.2-2@sha256:6f25be…21fc` | The approved digest. Upstream's helper prints `registry/repository:tag`, so a pure `repo@digest` is not expressible; `tag@digest` is a valid reference and the digest is authoritative. Upstream intends this — its version label does `mustRegexReplaceAllLiteral "@sha.*"` on the tag |
| `podSecurityContext.{runAsUser,runAsGroup,fsGroup}` | `null` | Rule 10, OpenShift: `restricted-v2` assigns them and refuses a UID outside the namespace's range |
| `securityContext.runAsUser` | `null` | Same, at container level |
| `haproxy.podSecurityContext.*` | `null` | Same; HAProxy's block uses 99 |
| `extraConfig` | two `loadmodule` lines | **SA-10546.** The chart sets `command` and `args`, replacing our `ENTRYPOINT` and `CMD`, so the modules the image loads by default are lost. `valkey.conf` takes `loadmodule`, so this is rule 12's first option. JSON **before** search: search indexes JSON documents |
| `auth.enabled` | `true` | Upstream ships `false`, and its own values file calls that "a security risk" |
| `auth.usersExistingSecret` | `{{ .Release.Name }}-valkey-users` | Secrets by reference. Upstream documents templating here |
| `auth.aclUsers.default.permissions` | `~* &* +@all` | `auth.enabled` renders only if a user is defined, and the `default` user must be one. **No password here** — it comes from the secret, keyed by username |
| `metrics.enabled` | `false` | Its exporter image is not built (SA-10549). Rule 6 has no silent fourth option, so the part that starts it is off in the defaults and recorded here |
| `haproxy.enabled` | `false` | Same: `docker.io/haproxy` is not built. Also needs sentinel, so it is not a default anyway |

**Not changed, because upstream already has it right:** `readOnlyRootFilesystem`,
`allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`, `runAsNonRoot`,
`seccompProfile: RuntimeDefault`. Recording an upstream default as our override
would hide what we actually change at the next bump (rule 7 of revision 1).

### The image list

Three images, all `render`. Only `valkey` is ours and only it is in the default
render; the other two are reachable only with components this chart turns off.
As `helm.sh/images` in the wrapper's `Chart.yaml` (HIP-0015 ⚠️ still a draft).

### What is NOT changing

`images/valkey` itself — no Containerfile, `image.yaml` or test change in this
story. Its `chartsWaiver` runs to 2027-01-18 and is removed by the follow-up that
declares this chart in `charts:` once it is published (rule 23). SCO's wrapper
charts. The other 60 images. `scripts/chart-deploy.sh` — see "Out of scope".

## Checks (red first)

1. **Static, `scripts/check-chart.sh` (new), with its failing cases in
   `tests/run.sh` first.** Per chart: the ledger parses and names a version and a
   `sha256:<64 hex>`; every `overrides` path is set in `values.yaml` and every
   value set in `values.yaml` is in `overrides` (neither direction may be
   silent); every image in the list is `sha256`-pinned and passes
   `scripts/approved.sh check`; the `helm.sh/images` annotation and the ledger
   agree. Each rule gets a broken-input case that must fail.
2. **Render equals upstream's render with the same values** (rule 2), proving no
   alias and no accidental object change.
3. **The fixed UID lines are gone**: the default render contains no
   `runAsUser`, `runAsGroup` or `fsGroup`, and still contains
   `runAsNonRoot: true`. Verified by hand on Helm 3.15.2 on 2026-12-20; this
   makes it a check. ⚠️ Helm 4 unverified (SA-9540).
4. **Every image in the default render is `@sha256:`-pinned** and on the approved
   list.
5. **The modules load (SA-10546).** The install test asserts `MODULE LIST`
   contains `json` and `search`, then a `JSON.SET` followed by `FT.CREATE` and
   `FT.SEARCH` over it. **No render can catch this**, so the install test is the
   only gate; a chart that renders perfectly can still have no modules.
6. **The negative case for 5:** the same test against the chart *without* the
   `extraConfig` override must fail. Without it, check 5 proves nothing.
7. **Install under restricted pod security with no route to the internet**, on
   kind and on OpenShift under `restricted-v2`, then the upgrade (rule 11),
   through T.3's harness - which now reaches this chart, because `charts:` takes
   a `local:` form (SA-10572). The users secret its defaults need is created by
   `images/valkey/charts/valkey.pre-install.sh`, so the test installs the chart's
   **real** defaults instead of a copy with authentication turned off.
8. **The functional test must talk to the chart's pod, not one of its own.**
   `images/valkey/functional/test.bats` started a pod with the image's default
   command, which loads the modules, so it would have passed even with the chart
   dropping them - the exact failure of SA-10546. It now uses `TEST_POD` when the
   chart test provides one, and authenticates through the environment the chart
   gives the container, so no password is ever an argument or in a log.

## Human steps and outward-facing actions

- **Merging PR #582** (ADR-012 revision 4). This story's PR may not merge first.
- **Publishing the chart**, wherever ADR-012 open question 9 lands, and the
  owner's answer to that question.
- **The owner's decision on SA-10553** (whether the defaults load the search
  module at all, given it needs an AVX2 CPU). This story loads both modules, to
  match the image's own default; if the owner decides otherwise it is one values
  line.
- **The customer's Lua script** (SA-10552), which only they can hand over.

## Out of scope

- **`scripts/check-chart.sh` and the Kyverno gate** — SA-10550. This story
  creates the chart and the ledger; the two checks ADR-012 records as "planned,
  not written" are that ticket, and are what make this chart's gate real.
- ~~A local chart source for the T.3 harness.~~ **Fixed here (SA-10572).**
  `charts:` took an `oci://` or `https://` chart pinned by digest, or a `source:`
  path inside the *upstream* source, and had no way to name a chart **this
  repository builds** - so the harness could not install `charts/valkey/chart`
  until it was published, which would have made the first publish of every chart
  the one nobody tested. `charts:` now takes a third form, `local:`, and
  `images/valkey` declares this chart with it, so the chart is installed and
  tested in every pipeline before it is ever published.
- **Redis 8** — a service with no upstream chart, ADR-012's undecided third case.
- **Valkey's operator** (`valkey-operator`, `valkey-resources`) — ADR-012 open
  question 11.
- **The overlap with the observability chart** Stakater already publishes for
  this exporter: upstream's chart ships its own ServiceMonitor, PodMonitor and
  PrometheusRule. Which owns the alerts is SA-10549's to settle; `metrics` is
  off in our defaults meanwhile, so nothing is installed twice today.

## Done means

`charts/valkey/` exists with its ledger and wrapper; the default render runs our
image by approved digest, carries no fixed UID, GID or fsGroup, and enables
authentication with the password by reference; the module assertions and their
negative case are written; `scripts/check-public.sh` and `make verify` green;
`docs/roadmap.md` story C.2 and the README's status updated.

**Reached on 2026-12-22** (commit 933f45d, the `images/valkey` job): the chart
installs with the image under test under restricted pod security with no route to
the internet, every pod Ready, the chart's own `helm test` passes, and the
functional test runs against **the chart's pod** — `MODULE LIST`, JSON and both
`FT.SEARCH` cases — with the do-nothing stand-in failing it, so the test is not
vacuous.

⚠️ **kind only.** A pull-request job runs no OpenShift leg, so under ADR-010
nothing here may be claimed of OpenShift. The permitted claim is "passes the
chart test on kind under restricted pod security with no route to the internet".

**Still not done:** published (open question 9); the two checks of SA-10550, so
nothing yet enforces the ledger against the values or the rendered chart against
a policy; an OpenShift run (a publishing or daily run, not a PR).
