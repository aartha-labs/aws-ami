SHELL := bash
.SHELLFLAGS := -euo pipefail -c
.DEFAULT_GOAL := help

DISTRO      ?= ubuntu-24.04
ARCH        ?= x86_64
REGION      ?= us-east-1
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
# Value of a top-level string setting in a distro var-file: $(call varfile_value,<distro>,<key>)
varfile_value   = $(shell sed -nE 's/^$(2) *= *"(.*)"/\1/p' distros/$(1).pkrvars.hcl)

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
build: init ## Build one private AMI: make build DISTRO=ubuntu-24.04 ARCH=x86_64 [AMI_VERSION=20261230-1]
	ami_version="$${AMI_VERSION:-$$(AWS_REGION=$(REGION) scripts/next-ami-version.sh \
		$(call varfile_value,$(DISTRO),os_id) $(call varfile_value,$(DISTRO),os_version) $(ARCH))}"; \
	echo "AMI version: $$ami_version"; \
	$(PACKER) build -color=false $(call packer_vars,$(DISTRO),$(ARCH)) -var ami_version=$$ami_version packer/ 2>&1 | tee $(BUILD_LOG)

.PHONY: smoke
smoke: ## Boot-test an AMI: make smoke AMI=ami-... ARCH=x86_64 [BUILD_LOG=...]
	scripts/smoke.sh $(AMI) $(ARCH) $(REGION) $(wildcard $(BUILD_LOG))

.PHONY: fmt
fmt: ## Format Packer files
	$(PACKER) fmt -recursive .

.PHONY: lint
lint: fmt-check validate shellcheck lint-secrets actionlint tf-validate ami-table-check ## All static checks

.PHONY: fmt-check
fmt-check:
	$(PACKER) fmt -check -recursive .

.PHONY: validate
validate: init ## packer validate every distro x arch
	@for d in $(DISTROS); do for a in $(ARCHES); do \
		echo "validate $$d $$a"; \
		$(PACKER) validate $(call packer_vars,$$d,$$a) -var ami_version=19700101-1 packer/ >/dev/null; \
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

.PHONY: ami-table
ami-table: ## Re-render the README's published AMI tables from published-amis.json
	scripts/render-ami-table.sh

.PHONY: ami-table-check
ami-table-check:
	scripts/render-ami-table.sh --check

.PHONY: simulate
simulate: ## Run provisioners in a container (no AWS): make simulate DISTRO=al2023 ARCH=arm64
	scripts/simulate.sh $(DISTRO) $(ARCH)
