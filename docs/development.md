# Development

The repository's layout, the commands to run it locally, and how to add an image by hand.

## Layout
```
images/<name>/image.yaml        # kind, upstream repo+tag+commit, prefetch input, deviations, test command, Partner Connect ID
images/<name>/Containerfile     # hermetic build stage + parameterised, digest-pinned UBI (or hi/<name>, ADR-004 rev 4) runtime stage
images/<name>/patches/*.patch   # optional dependency-only patches, each listed under deviations (ADR-002 rule 2)
images/<name>/vex.openvex.json  # optional CVE exceptions (ADR-008)
images/<name>/rpms.in.yaml      # optional: UBI packages the image installs; rpms.lock.yaml, written by scripts/rpm-lock.sh, pins them (ADR-003 decision 15)
images/<name>/smoke/*.yaml      # optional fixtures the smoke test deploys first
images/<name>/smoke/deploy.sh   # optional: the image deploys itself for the smoke test, when one bare pod is not enough
images/<name>/functional/test.sh # optional test of what the image does, run after the smoke test
stacks/<name>/                  # images that only work together: the list, and a test that runs them with each other
site/                           # the public catalogue site's pages; scripts/site-data.sh generates its data
approved/images.yaml            # the approved list: which image digests Stakater products may use (ADR-011)
approved/in-use/<product>.yaml  # what a product runs today, and the approved entry each image moves to
scripts/approved-add.sh         # adds a published factory digest to the list; publish.yaml's approve job opens the PR (story A.2)
scripts/                        # one script per pipeline step; the same scripts run locally and in CI
scripts/templates/              # what new-image.sh scaffolds from
.claude/skills/                 # add-image and fix-cve procedures for Claude Code
Makefile                        # make verify (checks on the repo), make image (build + check one image)
verify.mk                       # make verify's targets; never read for an image job's goal
tools.env                       # every shared tool image, pinned by digest; a fixture only one image's tests use is in its images/<name>/test-pins.env (story DX.6)
tools/hermeto/                  # a patched Hermeto, while its fix waits upstream (ADR-003 decision 12, issue #221): Containerfile, patches, self-test
tests/                          # tests for the scripts and the checks
.github/workflows/build-certify.yaml  # the pipeline, as a reusable workflow (ADR-006)
.github/workflows/images.yaml         # calls it on pull requests for the images the change can affect (pr-images.sh; read-only)
.github/workflows/publish.yaml        # calls it with publish=true on merges to main: publish to GHCR, then the OpenShift run
.github/workflows/verify.yaml         # make verify on pull requests
.github/workflows/rescan.yaml         # daily: scan published images, keep an issue per image, open a fix pull request
.github/workflows/retest.yaml         # daily: test the newest published release of every image again, one job per image on kind and on OpenShift; an issue per image that fails
.github/workflows/tools.yaml          # builds tools/hermeto on pull requests; on merge, OUTWARD-FACING: pushes and signs ghcr.io/stakater/tools/hermeto
renovate.json                   # upstream tag+commit, UBI digest, toolchain digest, tool images
renovate-presets/               # the Renovate preset consumers extend for the release tags (ADR-014)
docs/                           # vision, method, roadmap, planning docs, ADRs, references
```

## Run it locally
You need docker or podman, `make`, `git` and `jq`. Every other tool runs from a container image pinned by digest.

```
make verify                  # checks on the repo: lint, image.yaml rules, script tests
make image IMAGE=opencost    # build, test, scan and run Red Hat's container checks (dry run) on one image
make test-hermetic           # prove a build step cannot reach the network, and a locked UBI package installs offline
scripts/rpm-lock.sh images/<name>  # write the image's rpms.lock.yaml from rpms.in.yaml (network; ADR-003 decision 15; on a branch, the manual workflow rpm-lock.yaml runs it and commits the lock, story U.2)
scripts/lock-guard.sh rpm|pip inputs|changes ...  # the lock workflows' guards: which branch and image, and that only the lock changed (stories U.2, Y.1)
scripts/pip-lock.sh images/<name>  # write a Python image's pip/requirements.txt and requirements-build.txt (network; ADR-003 decision 19; on a branch, the manual workflow pip-lock.yaml runs it, story Y.1)
scripts/maven-lockfile.sh images/<name> <out>  # record a Maven image's lockfile from one build, one OCI image on GHCR when pushed (network; run by the manual workflow maven-lockfile.yaml, story L.3)
scripts/gradle-lockfile.sh images/<name> <out> # record a Gradle image's lockfile from one run of its builds, with Gradle's verification metadata, one OCI image on GHCR when pushed (network; run by the manual workflow gradle-lockfile.yaml, story L.5)
make test-gate               # prove the CVE gate sees compiled-in C/C++ (real scanners)
make smoke IMAGE=opencost    # run a built image as a pod on a local kind cluster (needs kind and kubectl)
make test-smoke              # prove the smoke test rejects broken images
# make smoke also runs the image's functional test, if it has one
make publish-rehearsal IMAGE=opencost   # release numbering + push against a local registry (needs a built image)
```

On an Apple Silicon Mac, `make image` compiles under amd64 emulation and is very slow. CI takes about four minutes.

## Add an image
With Claude Code: `/add-image <name> <owner/repo> <tag>`. By hand, the same steps:

1. **Admission** (ADR-002 rule 1). All four must hold: no Red Hat image we may ship, a permissive licence, a maintained upstream, and a Stakater product that deploys it. The owner may except an upstream that does not release from the third, in its `image.yaml`, until a review date (revision 16).
2. **Scaffold:** `scripts/new-image.sh <name> <owner/repo> <tag>`. It pins the tag's commit and writes `images/<name>/` from a template. Only Go upstreams have a template today.
3. **Fill in every `TODO`** in `image.yaml` and the Containerfile: licence, tags, start-up test command, smoke test (port and health path), Go version, main package path, labels, licence files. If the image needs something to start (API access, a dependency), add test fixtures in `images/<name>/smoke/`. To test what the image does, add `images/<name>/functional/test.sh`.
4. **`make verify`** until it passes. It rejects the scaffold as generated.
5. **Open a PR.** CI builds the image offline, tests it, scans it and runs Red Hat's container checks as a dry run. If the CVE gate fails, see `.claude/skills/fix-cve/SKILL.md`.
6. **A factory-team member merges.** The merge publishes the image to GHCR, signed and attested, and runs it on OpenShift. Nothing is created in Red Hat Partner Connect: no image goes to Red Hat (ADR-002 revision 27).
7. **The consuming product pins the published digest** in its CSV `relatedImages`.

The full procedure, with what each CI failure means, is in `.claude/skills/add-image/SKILL.md`.
