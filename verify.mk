# hardened-images: checks on the factory's own inputs (story DX.2), and the
# targets no image or stack job runs (site, e2e). The Makefile reads this
# file for any goal not in its IMAGE_GOALS, and only then (SA-10773): put
# nothing here an image job needs.

# The lint tools: only these targets run them.
export HADOLINT_IMAGE SHELLCHECK_IMAGE ACTIONLINT_IMAGE ZIZMOR_IMAGE RENOVATE_IMAGE

# What each target checks. Tests override these to point at broken fixtures.
CONTAINERFILES  ?= $(wildcard images/*/Containerfile tools/*/Containerfile)
SHELL_SCRIPTS   ?= $(wildcard scripts/*.sh tests/*.sh images/*/functional/*.sh images/*/smoke/*.sh stacks/*/test.sh charts/*/chart/files/*.sh images/*/charts/*.sh charts/*/tests/chart-test/*.sh)
WORKFLOWS       ?= $(wildcard .github/workflows/*.yaml .github/workflows/*.yml)
RENOVATE_CONFIG ?= renovate.json
RENOVATE_PRESETS ?= $(wildcard renovate-presets/*.json)
IMAGE_DIRS      ?= $(patsubst %/,%,$(wildcard images/*/))
TOOL_DIRS       ?= $(patsubst %/,%,$(wildcard tools/*/))
CHART_DIRS      ?= $(patsubst %/chart.yaml,%,$(wildcard charts/*/chart.yaml))

RUN = $(ENGINE) run --rm -v "$(CURDIR)":/work:ro -w /work

.PHONY: verify lint lint-containerfiles lint-shell lint-workflows lint-workflows-security lint-go check-renovate check-images check-tools check-approved check-charts check-public check-scripts e2e e2e-redis e2e-harbor test site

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

check-renovate: ## renovate-config-validator, strict (fails on config that needs migrating), over renovate.json and the consumer presets (ADR-014)
	$(RUN) --entrypoint renovate-config-validator $(RENOVATE_IMAGE) --strict $(RENOVATE_CONFIG) $(RENOVATE_PRESETS)

GO_DIR ?= tests/e2e
GOFMT ?= 1
lint-go: ## gofmt and go vet on the Go tests (tests/e2e, ADR-010 decision 10)
	$(RUN) -w /work/$(GO_DIR) -e GOTOOLCHAIN=local -e GOFLAGS=-mod=readonly -e GOFMT=$(GOFMT) \
	  $(GO_IMAGE) sh -c 'if [ "$$GOFMT" = 1 ] && [ -n "$$(gofmt -l .)" ]; then echo "gofmt: not formatted: $$(gofmt -l .)" >&2; exit 1; fi; go vet ./...'

e2e: ## payload and upgrade tests on a throwaway kind cluster (scripts/e2e.sh), all but charts/redis's
	ENGINE=$(ENGINE) scripts/e2e.sh -skip '^(TestRedis|TestHarbor)'

e2e-harbor: ## charts/harbor and harbor-config's nightly suite on kind with 3 workers (C.4 step 6; E2E_HARBOR_STAND_IN=1 for the red run)
	ENGINE=$(ENGINE) E2E_WORKERS=3 E2E_TIMEOUT=60m E2E_FIXTURE=tests/e2e/harbor/fixture.sh scripts/e2e.sh -run '^TestHarbor'

e2e-redis: ## charts/redis's nightly suite: failover, partition, durability, upgrade, on kind with 4 workers (E2E_REDIS_VALUES=<file> for a red run)
	ENGINE=$(ENGINE) E2E_WORKERS=4 E2E_TIMEOUT=50m scripts/e2e.sh -run '^TestRedis'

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

# The public catalogue site (story S.1): the data, read from this checkout,
# the registry, GitHub and Red Hat's catalogue, plus the static pages.
#   make site            # then serve _site/ with any static file server
SITE_OUT ?= _site

site: ## generate the catalogue site into _site/
	@rm -rf "$(SITE_OUT)" && mkdir -p "$(SITE_OUT)"
	# every page by glob: a new page then needs no change here
	cp site/*.html site/*.js site/*.css site/*.svg "$(SITE_OUT)/"
	ENGINE=$(ENGINE) scripts/site-data.sh "$(SITE_OUT)"
	# the static product pages, sitemap.xml, robots.txt and llms.txt (story S.2)
	scripts/site-pages.sh "$(SITE_OUT)"
