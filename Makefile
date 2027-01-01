# devkit's common.mk brings the repository gates, the git hooks and the release
# tag. This project has no language file, so it defines build and test itself.
PROJECT := sftpserver
IMAGE   := ghcr.io/carpenter-softworks/sftpserver:dev
DEVKIT := $(shell ./devkitw path)
ifeq ($(DEVKIT),)
$(error devkitw failed; see its message above)
endif
include .devkit/make/common.mk

.PHONY: build test

build: ## build the image and tag it :dev
	docker build -t "$(IMAGE)" -f docker/Dockerfile .

test: build ## build the image and run the integration tests
	IMAGE="$(IMAGE)" tests/run.sh

.PHONY: lint-shell lint-docker lint-workflows scan

GATE_PINS := docker/gates.Dockerfile
# $(call gate_image,<name>): the pinned image of that tool, or make stops.
gate_image = $(or $(shell awk -v t='$(1)' '$$1 == "FROM" && $$2 ~ "(^|/)" t ":" {print $$2}' $(GATE_PINS)),$(error $(1) is not pinned in $(GATE_PINS)))
LINT_RUN = docker run --rm --network none -v "$(PROJECT_ROOT):/mnt:ro" -w /mnt
SH_FILES = git ls-files -z --cached --others --exclude-standard -- '*.sh'

lint-repo: lint-shell lint-docker lint-workflows

lint-shell: ## check the shell scripts with shellcheck and shfmt
	@set -o pipefail; $(SH_FILES) | xargs -0 $(LINT_RUN) $(call gate_image,shellcheck)
	@set -o pipefail; $(SH_FILES) | xargs -0 $(LINT_RUN) $(call gate_image,shfmt) --diff

lint-docker: ## check the Dockerfiles with hadolint
	@$(LINT_RUN) $(call gate_image,hadolint) hadolint docker/Dockerfile $(GATE_PINS)

# Without a workflow the pattern stays unexpanded and both tools fail on it.
lint-workflows: ## check the GitHub workflows with actionlint and zizmor
	@$(LINT_RUN) $(call gate_image,actionlint) .github/workflows/*.yml
	@$(LINT_RUN) $(call gate_image,zizmor) --offline .github/workflows/*.yml .github/dependabot.yml

# The daily scan replaces these to get a report and exit 0 on findings.
SCAN_FLAGS := --exit-code 1

# No dependency on build: CI scans published images too. Trivy reads a saved
# archive, so that it never gets the Docker socket.
scan: ## scan the local image for fixable HIGH and CRITICAL vulnerabilities
	@set -e; dir=$$(mktemp -d); trap 'rm -f "$$dir/image.tar"; rmdir "$$dir"' EXIT; \
	docker save -o "$$dir/image.tar" "$(IMAGE)"; \
	docker run --rm -v "$$dir:/scan:ro" $(call gate_image,trivy) image --input /scan/image.tar \
		--scanners vuln --severity HIGH,CRITICAL --ignore-unfixed $(SCAN_FLAGS)
