# T.2 — proven images, the next level

Story: `docs/roadmap.md` T.2 (👍 approved by the owner on 2026-12-03; step 1 first, then step 0).
Driver: the owner, 2026-12-03: the value of the factory is that its images
are tested and proven, not repackaged and then not working; e2e and
synthetic tests are the key; copy what OpenShift ART, Hummingbird, Chainguard
and others do, then go further. Builds on T.1 (ADR-010,
`docs/planning/t1-proven-images.md`). How we test today: `docs/testing.md`.

## Why (one paragraph)

T.1 made a functional test with a control mandatory and added checks for
every image, a no-internet smoke test, a daily re-test and a signed test
result. What it did not do: tests are shallow (two to six checks, one main
scenario), nothing tests an upgrade, only Crossplane is installed with
upstream's chart, no product has run on our images, every test's control was
shown to work once by hand and never again, and results are log lines with
no per-case report. Each of those is a way an image can be "proven" and
still fail a customer.

## Governing constraints

- ADR-010: layers, cheapest first; every layer names who it is copied from;
  "passes checks" never means "works on OpenShift".
- ADR-002 rule 7, no invention: each step below names its reference
  (`docs/references.md` §10, §12); where none exists the step says so.
- CLAUDE.md: a check that cannot run must fail; never weaken a check for a
  green run; tests use `kubectl` and their own namespace; every tool is
  pinned by digest in `tools.env`; scripts run on bash 3.2 and 5.
- SA-9816 (Hardened GitHub Actions): any new or changed workflow pins actions
  by SHA, declares per-job permissions, is zizmor-clean and runs
  harden-runner.

## Prior art

`docs/references.md` §10 (vendors' tests) and §12 (test harnesses, compared
2026-12-03). Hummingbird: named cases in YAML with bash bodies, its own
runner, JSON results, reverse-dependency tests. OpenShift CI: payload and
upgrade jobs, Ginkgo. Chainguard: charts on a throwaway cluster, its own
Terraform harness. Docker: global tests plus `run.sh` per image.

## Design, in steps. Each step is one or more pull requests and ends demo-able.

**Step 0. Choose the harness (spike).** Convert pushgateway (simple) and
cloudnative-pg (complex) to bats-core with a shared helper library
(`tests/lib/`: wait-for, assert HTTP, assert object, run job), JUnit output;
write the first product payload test skeleton in Go with
sigs.k8s.io/e2e-framework. Compare with the bash versions on: readability
(a reviewer reads the test as the list of jobs the image does), runtime,
report (named cases in JUnit), how a failure is shown. Record the choice by
revising ADR-010. Pin bats (and bats-assert, bats-support) in `tools.env` as
a container image. Not chosen up front: Chainsaw is dormant (one commit
since May 2026), Chainguard's harness is a self-described work in progress.

**Step 0 result (2026-12-03, branch `spike/t2-harness`; for the owner to
decide):**

| | bash (today) | bats-core | Go, sigs.k8s.io/e2e-framework |
|---|---|---|---|
| Tried on | every image | pushgateway, cloudnative-pg (same scenarios) | SCO's CloudNativePG upgrade: upstream 1.30.1 to the factory's 1.30.2 |
| Size | pushgateway 78 lines, cloudnative-pg 131 | 64 and 97 | 266 |
| Case names | `ok   -` lines we print by hand | `@test "<name>"`: named, timed, one JUnit case each | `Assess("<name>")`: named, `go test -json`/JUnit |
| On failure | the message we wrote (cloudnative-pg has 16 hand-written `FAIL` lines) | the failed assertion with expected and actual, file and line, no message to write (9 `assert_` calls replace them) | `t.Fatalf` with our message, file and line |
| Cascades | stops at the first failure (`set -e`) | `--abort` stops at the first failed case | each `Assess` stops at its first `Fatal` |
| Traps seen | `printf \| grep -q` race (fixed in 12 places); quoting | the same bash traps: a `$(…)` inside a retry was evaluated once, caught in review | none seen; types and the compiler caught the one slip (a helper named like a package) |
| Fits today's pipeline | yes | yes: `scripts/bats.sh` prints the same `ok`/`FAIL` lines, so the mutation check, the signed test result and the re-test work unchanged (shown on kind) | separate: a `go test` step; its results need mapping into the attestation |
| Tooling | none | bats files copied out of the pinned `bats/bats` image (`BATS_IMAGE`), run on the host | Go modules (`go.sum`); run in the pinned golang image in CI |
| Result | passes | both pass on kind, and both fail under the mutation check | passes on kind in 149 s: the upgrade keeps the cluster healthy and its data, takes a new write, and the pods end up bootstrapped by the factory's image |

**Recommendation:** two tiers, as proposed.
- **Per-image functional tests in bats-core.** It keeps what works (bash,
  kubectl, the same output lines and pipeline) and adds named cases, real
  assertions with expected-and-actual on failure, and JUnit. New tests in bats;
  existing ones converted when they are next touched, not in one sweep.
- **Payload and upgrade tests in Go with sigs.k8s.io/e2e-framework.** The
  spike's upgrade test is the first, and it already answers a question SCO has.
- Not changed: the mutation check, the smoke test, `tests/run.sh` (the
  factory's own script tests stay plain bash).
- ⚠️ Not shown yet: the Go test failing when it should (its control is
  asserted, but no run against a broken operator was made); CI for the Go
  tier.

**Step 1. Every test must fail against a do-nothing image (mutation check).**
✅ Done 2026-12-03 (#139, #141, SA-9845).
For each image, CI runs its functional test a second time against a stand-in
that starts and does nothing (UBI minimal running `sleep`, same port and
service names where the test needs them), and fails the build if the test
passes. Extends the existing "the smoke test can fail" job. Where an image
deploys itself (`smoke/deploy.sh`), the stand-in replaces the image under
test in the same deploy. Reference: none found at the vendors; mutation
testing generally. Risk: some tests need the image to start before the
control; those get a documented stand-in per image.

**Step 2. Upgrade tests.** 🔨 Built 2026-12-03 (mechanism, and etcd-wrapper
first): `images/<name>/functional/upgrade.bats`, run by
`scripts/smoke-test.sh` with `TEST_PREVIOUS_IMAGE` (the newest published
release of any version, `scripts/previous-release.sh`) and the new build as
`TEST_IMAGE`; then again with the do-nothing stand-in as the new image, which
must fail. The test deploys the previous release itself on a persistent
volume. Release-to-release upgrades are per image, in bats, in the PR
pipeline where the new build exists; product upgrades (SCO's versions to the
factory's) stay in the Go tier (`tests/e2e`). Originally:
`images/<name>/functional/upgrade.sh`, run when an image already has a published
release: deploy the previous published digest, put data in through its API,
replace it with the new build, require the data and the API to still work.
First: netbird-management (SCO moves 0.46 to 0.84), cloudnative-pg, openbao,
prometheus, etcd-wrapper. Reference: OpenShift CI upgrade jobs (⚠️ not read
for this story). Required for images with state; a waiver with a date for
the rest, as rule 21.

**Step 3. Upstream's chart with our image, then `helm test`.** For every
image whose upstream ships a chart (prometheus, dex, openbao, opencost,
kube-state-metrics, netbird, pushgateway, cloudnative-pg, cert-manager),
install the chart pinned in `tools.env` with the image overridden to ours,
under restricted pod security, then run `helm test`. Reference: Chainguard
("the accepted Helm chart"), helm/chart-testing `ct install`.

**Step 3a. Parity with upstream's image (SA-10157).** 🔨 In progress, 2026-12-17.
Why: openbao-helm starts the server with `/bin/sh -ec "...
/usr/local/bin/docker-entrypoint.sh bao server -config=..."`, and our image
had no such script (SA-10156). Our tests ran `bao server -dev` themselves, so
nothing saw it. Step 3 (the chart itself) would have; this is the cheap check
that runs on every build before it. `scripts/check-parity.sh`, run by
`scripts/test-image.sh`, reads both images without running them and compares
Entrypoint, Cmd, the user, and every path a chart may call that upstream's
image has and ours lacks; its header says exactly which. Each difference is
fixed, or recorded under `parity` with a reason; an unrecorded one fails the
build, and so does a record of a difference that is gone. `image.yaml` names
upstream's image with `{version}` in its tag, so a version bump moves it too
(`upstream.image`, or `upstream.noImage` with a reason, rule 35). Such an edit
alone does not publish the image again (`scripts/changed-images.sh`). The
recorded differences that may break a pod spec are in SA-10175. Reference:
⚠️ none found: Chainguard and Docker Hardened Images promise drop-in
replacements but publish no such check.

**Step 4. Scenario parity with Hummingbird.** For each image Hummingbird
also ships (etcd, dex, kube-state-metrics, prometheus), list its scenarios
next to ours in the image's test file header, and add the missing ones.
etcd first (13 scenarios). Reference: Hummingbird
`images/<name>/tests-*.yml`.

**Step 5. Product payload test, nightly.** Install SCO's scobasic on kind
from approved images only (`approved/images.yaml`, ADR-011), run SCO's own
checks, report per component. Reference: OpenShift's payload tests (the
consumer's suite with the rebuilt image swapped in). Needs the SCO team's
install entry point and checks; it is their suite, run here.

**Step 6. Reports on the site.** Per-case results (JUnit) are kept as
evidence, summarised into the signed test-result predicate, and shown on the
catalogue site per release. Reference: Docker Hardened Images.

**Step 7. OpenShift.** The same tests on a real OpenShift cluster once one
exists (P.2b level 2, PR #70).

## Checks (red first)

- Step 1: in `tests/run.sh`, a fixture image whose test passes against the
  do-nothing stand-in must fail the mutation check; one that fails it must
  pass. Then the real images: any whose test passes against the stand-in is
  a finding, fixed in its own PR.
- Step 2: a fixture upgrade test that loses data must fail.
- Step 3: a chart install that does not use our image must fail (the check
  reads the running pods' images).
- Every step: shown to fail once and recorded in the PR, as T.1.

## Human steps and outward-facing actions

- The owner chooses the harness after step 0 (ADR-010 revision, accepted by
  PR review).
- Step 5 needs the SCO team: their install entry point and checks.
- Step 7 needs an OpenShift cluster.

## Out of scope

- Upstream's own full e2e suites as a standing gate (ADR-010: no vendor does
  it, most cannot take an image override). Allowed per image where cheap.
- Load and performance testing.
- Multi-architecture (a story of its own).

## Done means

Every image's functional test is shown in CI to fail against a do-nothing
image; images with state have an upgrade test; every image with an upstream
chart is installed with it and passes `helm test`; etcd, dex,
kube-state-metrics and prometheus match Hummingbird's scenarios; a nightly
SCO payload test runs on approved images; results are per case and shown on
the site; `docs/testing.md` and ADR-010 describe what exists.
