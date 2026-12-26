# hardened-images: checks on the factory's own inputs (story DX.2).
# `make verify` is the one command to run before calling a change done.
#
# Every tool runs from a container image pinned by tag@digest in tools.env.
# ENGINE may be docker or podman.

ENGINE ?= docker

# Tool images are pinned in tools.env, the one place Renovate maintains.
include tools.env
export HADOLINT_IMAGE SHELLCHECK_IMAGE ACTIONLINT_IMAGE ZIZMOR_IMAGE RENOVATE_IMAGE YQ_IMAGE \
	HERMETO_IMAGE SYFT_IMAGE TRIVY_IMAGE PREFLIGHT_IMAGE REGISTRY_IMAGE CRANE_IMAGE KIND_NODE_IMAGE COSIGN_IMAGE GRYPE_IMAGE KUBECTL_IMAGE

# What each target checks. Tests override these to point at broken fixtures.
CONTAINERFILES  ?= $(wildcard images/*/Containerfile tools/*/Containerfile)
SHELL_SCRIPTS   ?= $(wildcard scripts/*.sh tests/*.sh images/*/functional/*.sh images/*/smoke/*.sh stacks/*/test.sh charts/*/chart/files/*.sh)
WORKFLOWS       ?= $(wildcard .github/workflows/*.yaml .github/workflows/*.yml)
RENOVATE_CONFIG ?= renovate.json
IMAGE_DIRS      ?= $(patsubst %/,%,$(wildcard images/*/))
TOOL_DIRS       ?= $(patsubst %/,%,$(wildcard tools/*/))
CHART_DIRS      ?= $(patsubst %/chart.yaml,%,$(wildcard charts/*/chart.yaml))

RUN = $(ENGINE) run --rm -v "$(CURDIR)":/work:ro -w /work

.PHONY: verify lint lint-containerfiles lint-shell lint-workflows lint-workflows-security lint-go check-renovate check-images check-tools check-approved check-scripts check-charts e2e test \
        test-result \
	build test-image scan preflight image test-hermetic test-gate publish-rehearsal smoke smoke-openshift test-smoke stack site

verify: lint check-renovate check-images check-tools check-approved check-charts check-public check-scripts test ## run every check
	@echo "verify: all checks passed"

check-public: ## this public repository names no private repository (scripts/check-public.sh)
	scripts/check-public.sh

check-scripts: ## every script says where it failed: set -Eeuo pipefail and an ERR trap (scripts/check-scripts.sh, story Q.1)
	scripts/check-scripts.sh

lint: lint-containerfiles lint-shell lint-workflows lint-workflows-security lint-go

lint-containerfiles: ## hadolint on every Containerfile
	@test -n "$(CONTAINERFILES)" || { echo "lint-containerfiles: no Containerfiles found" >&2; exit 1; }
	$(RUN) $(HADOLINT_IMAGE) hadolint --config .hadolint.yaml $(CONTAINERFILES)

lint-shell: ## shellcheck on scripts and tests
	@test -n "$(SHELL_SCRIPTS)" || { echo "lint-shell: no shell scripts found" >&2; exit 1; }
	$(RUN) $(SHELLCHECK_IMAGE) $(SHELL_SCRIPTS)

lint-workflows: ## actionlint on GitHub workflows
	@test -n "$(WORKFLOWS)" || { echo "lint-workflows: no workflows found" >&2; exit 1; }
	$(RUN) $(ACTIONLINT_IMAGE) $(WORKFLOWS)

# Offline: no GitHub token, so the online audits (impostor commits, known
# vulnerable actions) are not run here. Hardened Actions, SA-9820.
lint-workflows-security: ## zizmor security audit of GitHub workflows
	@test -n "$(WORKFLOWS)" || { echo "lint-workflows-security: no workflows found" >&2; exit 1; }
	$(RUN) $(ZIZMOR_IMAGE) --offline --no-progress --color never $(WORKFLOWS)

check-renovate: ## renovate-config-validator, strict (fails on config that needs migrating)
	$(RUN) --entrypoint renovate-config-validator $(RENOVATE_IMAGE) --strict $(RENOVATE_CONFIG)

GO_DIR ?= tests/e2e
GOFMT ?= 1
lint-go: ## gofmt and go vet on the Go tests (tests/e2e, ADR-010 decision 10)
	$(RUN) -w /work/$(GO_DIR) -e GOTOOLCHAIN=local -e GOFLAGS=-mod=readonly -e GOFMT=$(GOFMT) \
	  $(GO_IMAGE) sh -c 'if [ "$$GOFMT" = 1 ] && [ -n "$$(gofmt -l .)" ]; then echo "gofmt: not formatted: $$(gofmt -l .)" >&2; exit 1; fi; go vet ./...'

e2e: ## payload and upgrade tests on a throwaway kind cluster (scripts/e2e.sh)
	ENGINE=$(ENGINE) scripts/e2e.sh

check-approved: ## the approved list and each product's in-use file (scripts/approved.sh lint, ADR-011)
	ENGINE=$(ENGINE) scripts/approved.sh lint

check-images: ## our own rules for every images/<name>/ (scripts/check-image.sh)
	@test -n "$(IMAGE_DIRS)" || { echo "check-images: no image directories found" >&2; exit 1; }
	@rc=0; for d in $(IMAGE_DIRS); do ENGINE=$(ENGINE) scripts/check-image.sh "$$d" || rc=1; done; exit $$rc

check-charts: ## the static rules of every charts/<name>/ (scripts/check-chart.sh, ADR-012 revision 6)
	@rc=0; for d in $(CHART_DIRS); do ENGINE=$(ENGINE) scripts/check-chart.sh "$$d" || rc=1; done; exit $$rc

check-tools: ## patched pipeline tools under tools/<name>/ (scripts/check-tool.sh, ADR-003 decision 12)
	@rc=0; for d in $(TOOL_DIRS); do scripts/check-tool.sh "$$d" || rc=1; done; exit $$rc

test: ## tests for the scripts, and a self-test that every check can fail
	ENGINE=$(ENGINE) tests/run.sh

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

# The public catalogue site (story S.1): the data, read from this checkout,
# the registry, GitHub and Red Hat's catalogue, plus the static pages.
#   make site            # then serve _site/ with any static file server
SITE_OUT ?= _site

site: ## generate the catalogue site into _site/
	@rm -rf "$(SITE_OUT)" && mkdir -p "$(SITE_OUT)"
	# every page by glob: a new page then needs no Makefile change (any Makefile change rebuilds every image)
	cp site/*.html site/*.js site/*.css "$(SITE_OUT)/"
	ENGINE=$(ENGINE) scripts/site-data.sh "$(SITE_OUT)"

smoke-openshift: ## run a staged image (REF=<digest ref>) as a pod on OpenShift under restricted-v2
	ENGINE=$(ENGINE) scripts/smoke-openshift.sh $(REF) $(IMAGE_DIR)

test-smoke: ## prove the smoke test rejects images that do not work
	ENGINE=$(ENGINE) scripts/test-smoke.sh

scan: ## SBOMs + CVE gate (fixable CRITICAL and HIGH)
	ENGINE=$(ENGINE) scripts/scan-image.sh $(REF) $(IMAGE_DIR) "$(CTX)"

test-hermetic: ## prove a build step cannot reach the network, and that a locked UBI package and a locked Python sdist install from the prefetch offline
	ENGINE=$(ENGINE) scripts/test-hermetic.sh

test-gate: ## prove the CVE gate sees compiled-in C/C++ and Python packages in a venv (real scanners; zlib v1.3 and PyYAML 5.3.1 must fail, v1.4 and 6.0.3 pass)
	ENGINE=$(ENGINE) scripts/test-gate.sh

publish-rehearsal: ## release numbering and push against a throwaway local registry
	ENGINE=$(ENGINE) scripts/publish-rehearsal.sh $(REF) $(IMAGE_DIR)

preflight: ## Red Hat certification checks, dry run, nothing submitted
	ENGINE=$(ENGINE) scripts/preflight-dry-run.sh $(REF) "$(CTX)"
