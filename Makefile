# hardened-images: one image's build and tests, and the repository's checks.
# `make verify` is the one command to run before calling a change done.
#
# Every tool runs from a container image pinned by tag@digest in tools.env.
# ENGINE may be docker or podman.
#
# This file holds what the image and stack jobs run (IMAGE_GOALS); verify.mk
# holds every other target (verify, the linters, site, e2e). For a command
# line of image goals only, verify.mk is not read at all, so a change to it
# cannot change what an image job runs, and scripts/pr-images.sh lists no
# image for it; make verify runs on every pull request (SA-10773). A
# Makefile change lists every image. tests/run.sh checks that the image and
# stack jobs call only IMAGE_GOALS, and that those goals do not read verify.mk.

ENGINE ?= docker

# Tool images are pinned in tools.env, the one place Renovate maintains.
# scripts/lib.sh loads it too; the lint tools' pins are exported in verify.mk.
include tools.env
export YQ_IMAGE HERMETO_IMAGE SYFT_IMAGE TRIVY_IMAGE PREFLIGHT_IMAGE REGISTRY_IMAGE CRANE_IMAGE KIND_NODE_IMAGE COSIGN_IMAGE GRYPE_IMAGE KUBECTL_IMAGE

IMAGE_GOALS := image build test-image smoke test-result scan preflight publish-rehearsal stack smoke-openshift test-hermetic test-gate test-smoke
.DEFAULT_GOAL := verify
ifneq ($(or $(filter-out $(IMAGE_GOALS),$(MAKECMDGOALS)),$(if $(MAKECMDGOALS),,verify)),)
include verify.mk
endif

.PHONY: $(IMAGE_GOALS)

# ---------------------------------------------------------------- one image
# The same steps CI runs (.github/workflows/build-certify.yaml). Needs network
# for the prefetch, the CVE database and preflight; the build itself has none.
#   make image IMAGE=opencost
IMAGE     ?= opencost
IMAGE_DIR ?= images/$(IMAGE)
CTX       ?= $(CURDIR)/.ctx/$(notdir $(IMAGE_DIR))
REF       ?= localhost/stakater/$(notdir $(IMAGE_DIR)):build
# Release number baked into the image label (ADR-002 rule 3). The publish
# workflow computes it from the registry; local and PR builds use 0.
RELEASE   ?= 0

image: build test-image smoke scan preflight ## build, test, scan and dry-run certify one image

build: ## pinned source -> Hermeto prefetch -> offline build
	ENGINE=$(ENGINE) CTX="$(CTX)" RELEASE="$(RELEASE)" scripts/build-image.sh $(IMAGE_DIR)

# test-image and smoke keep their output in the evidence directory:
# scripts/test-result.sh turns it into the list of what was tested (ADR-010).
test-image: ## labels, /licenses, non-root, starts
	@mkdir -p "$(CTX)/evidence"
	bash -o pipefail -c 'ENGINE=$(ENGINE) RELEASE="$(RELEASE)" scripts/test-image.sh $(REF) $(IMAGE_DIR) 2>&1 | tee "$(CTX)/evidence/test-image.txt"'

smoke: ## run the image as a pod on a throwaway local cluster under restricted pod security (PREVIOUS=<release by digest> also runs functional/upgrade.bats)
	@mkdir -p "$(CTX)/evidence"
	bash -o pipefail -c 'ENGINE=$(ENGINE) SMOKE_PLATFORM_OUT="$(CTX)/evidence/platform.json" SMOKE_PREVIOUS_IMAGE="$(PREVIOUS)" scripts/smoke-kind.sh $(REF) $(IMAGE_DIR) 2>&1 | tee "$(CTX)/evidence/smoke.txt"'

test-result: ## what was tested, as an in-toto test-result predicate (needs test-image and smoke first)
	ENGINE=$(ENGINE) scripts/test-result.sh $(IMAGE_DIR) "$(CTX)/evidence" "$(RUN_URL)"

# A stack: images that only work together, built and run with each other.
#   make stack STACK=etcd
STACK     ?= etcd
STACK_DIR ?= stacks/$(STACK)

stack: ## build a stack's images and run them together on a throwaway local cluster
	ENGINE=$(ENGINE) scripts/stack-test.sh $(STACK_DIR)

smoke-openshift: ## run a staged image (REF=<digest ref>) as a pod on OpenShift under restricted-v2
	ENGINE=$(ENGINE) scripts/smoke-openshift.sh $(REF) $(IMAGE_DIR)

test-smoke: ## prove the smoke test rejects images that do not work
	ENGINE=$(ENGINE) scripts/test-smoke.sh

scan: ## SBOMs + CVE gate (fixable CRITICAL and HIGH)
	ENGINE=$(ENGINE) scripts/scan-image.sh $(REF) $(IMAGE_DIR) "$(CTX)"

test-hermetic: ## prove a build step cannot reach the network, and that a locked UBI package and a locked Python sdist install from the prefetch offline
	ENGINE=$(ENGINE) scripts/test-hermetic.sh

test-gate: ## prove the CVE gate sees compiled-in C/C++, Python packages in a venv and Erlang (real scanners; zlib v1.3, PyYAML 5.3.1 and OTP 27.3.2 must fail, v1.4, 6.0.3 and 29.2.1 pass)
	ENGINE=$(ENGINE) scripts/test-gate.sh

publish-rehearsal: ## release numbering and push against a throwaway local registry
	ENGINE=$(ENGINE) scripts/publish-rehearsal.sh $(REF) $(IMAGE_DIR)

preflight: ## Red Hat certification checks, dry run, nothing submitted
	ENGINE=$(ENGINE) scripts/preflight-dry-run.sh $(REF) "$(CTX)"
