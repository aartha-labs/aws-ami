SHELL := bash
.SHELLFLAGS := -euo pipefail -c
.DEFAULT_GOAL := help

DISTRO      ?= ubuntu-24.04
ARCH        ?= x86_64
REGION      ?= us-east-1
COMPAT_MODE ?= enforce
PACKER      ?= packer
SHELLCHECK  ?= shellcheck
ACTIONLINT  ?= docker run --rm -v $(CURDIR):/repo -w /repo rhysd/actionlint:latest
TERRAFORM   ?= terraform

DISTROS        := $(basename $(basename $(notdir $(wildcard distros/*.pkrvars.hcl))))
ARCHES         := x86_64 arm64
RUNNER_VERSION := $(shell jq -r .version runner-version.json)
runner_arch     = $(if $(filter arm64,$(1)),arm64,x64)
runner_sha      = $(shell jq -r '.sha256["$(call runner_arch,$(1))"]' runner-version.json)
GIT_SHA        := $(shell git rev-parse --short HEAD 2>/dev/null || echo local)
BUILD_LOG       = build-$(DISTRO)-$(ARCH).log

packer_vars = -var-file=distros/$(1).pkrvars.hcl \
	-var arch=$(2) \
	-var runner_version=$(RUNNER_VERSION) \
	-var runner_sha256=$(call runner_sha,$(2)) \
	-var build_region=$(REGION) \
	-var git_sha=$(GIT_SHA)

.PHONY: help
help: ## Show targets
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-14s %s\n", $$1, $$2}'
	@echo "  distros: $(DISTROS)"

.PHONY: init
init: ## Install Packer plugins
	$(PACKER) init packer/

.PHONY: build
build: init ## Build one private AMI: make build DISTRO=ubuntu-24.04 ARCH=x86_64
	$(PACKER) build -color=false $(call packer_vars,$(DISTRO),$(ARCH)) packer/ 2>&1 | tee $(BUILD_LOG)

.PHONY: smoke
smoke: ## Boot-test an AMI: make smoke AMI=ami-... ARCH=x86_64 [BUILD_LOG=...]
	COMPAT_MODE=$(COMPAT_MODE) scripts/smoke.sh $(AMI) $(ARCH) $(REGION) $(wildcard $(BUILD_LOG))

.PHONY: fmt
fmt: ## Format Packer files
	$(PACKER) fmt -recursive .

.PHONY: lint
lint: fmt-check validate shellcheck lint-secrets actionlint tf-validate ## All static checks

.PHONY: fmt-check
fmt-check:
	$(PACKER) fmt -check -recursive .

.PHONY: validate
validate: init ## packer validate every distro x arch
	@for d in $(DISTROS); do for a in $(ARCHES); do \
		echo "validate $$d $$a"; \
		$(PACKER) validate $(call packer_vars,$$d,$$a) packer/ >/dev/null; \
	done; done

.PHONY: shellcheck
shellcheck:
	$(SHELLCHECK) provision/*.sh scripts/*.sh tests/smoke-userdata.sh

.PHONY: lint-secrets
lint-secrets:
	scripts/lint-secrets.sh

.PHONY: actionlint
actionlint:
	$(ACTIONLINT)

.PHONY: tf-validate
tf-validate: ## terraform fmt + validate for terraform/ci (no backend)
	$(TERRAFORM) -chdir=terraform/ci fmt -check
	$(TERRAFORM) -chdir=terraform/ci init -backend=false -input=false >/dev/null
	$(TERRAFORM) -chdir=terraform/ci validate

.PHONY: simulate
simulate: ## Run provisioners in a container (no AWS): make simulate DISTRO=al2023 ARCH=arm64
	scripts/simulate.sh $(DISTRO) $(ARCH)
