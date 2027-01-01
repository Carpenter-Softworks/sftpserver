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
