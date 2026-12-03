# Makefile: single-command entry points for the `utilifex` repository.
#
# Discoverability beats elegance: every common task has a one-word target.
# Run `make help` for the full list.

SHELL := /usr/bin/env bash
.SHELLFLAGS := -Eeuo pipefail -c
.DEFAULT_GOAL := help

# Source the venv's binaries when present.
VENV ?= .venv
PY ?= $(VENV)/bin/python
UV ?= uv
BATS ?= bats

# gitleaks needs a Go toolchain to build; `make lint-strict` runs it too.
SKIP_HOOKS ?= gitleaks
PRECOMMIT := SKIP=$(SKIP_HOOKS) VIRTUAL_ENV="$(CURDIR)/$(VENV)" $(VENV)/bin/pre-commit

.PHONY: help
help: ## Show this help.
	@awk 'BEGIN { FS=":.*##"; printf "\nUsage: make <target>\n\nTargets:\n" } \
	      /^[a-zA-Z_-]+:.*?##/ { printf "  \033[36m%-18s\033[0m %s\n", $$1, $$2 } \
	      /^##@/ { printf "\n\033[1m%s\033[0m\n", substr($$0, 5) }' $(MAKEFILE_LIST)
	@echo

##@ Setup

.PHONY: venv
venv: ## Create the virtual environment via uv.
	$(UV) venv $(VENV)

.PHONY: install-dev
install-dev: ## Install the package and the dev and docs tools from the lock into .venv.
	$(UV) sync --locked --extra dev --extra docs
	$(VENV)/bin/pre-commit install --install-hooks
	$(VENV)/bin/pre-commit install --hook-type commit-msg

.PHONY: setup-check
setup-check: ## Report each development prerequisite this machine lacks, with its install command.
	@if [ ! -x "$(PY)" ]; then \
	    echo "MISSING  $(PY): the check runs in the project's environment. Install uv"; \
	    echo "         (docs/development/contributing.md), then: make venv install-dev"; \
	    exit 1; \
	fi
	$(PY) bin/check-deps --setup

.PHONY: install
install: ## Install scripts as commands in ~/.local/bin (override with PREFIX=).
	bin/install.sh $(if $(PREFIX),--prefix=$(PREFIX))

.PHONY: uninstall
uninstall: ## Remove the installed commands from PREFIX (default ~/.local/bin).
	bin/install.sh --uninstall $(if $(PREFIX),--prefix=$(PREFIX))

##@ Quality

.PHONY: lint
lint: ## Run every commit hook over every file, except gitleaks.
	$(PRECOMMIT) run --all-files

.PHONY: lint-strict
lint-strict: ## Run every commit hook over every file, gitleaks included.
	VIRTUAL_ENV="$(CURDIR)/$(VENV)" $(VENV)/bin/pre-commit run --all-files

.PHONY: format
format: ## Auto-format Python (ruff) + bash (shfmt).
	$(VENV)/bin/ruff format src tests
	$(VENV)/bin/ruff check --fix src tests
	@if command -v shfmt >/dev/null 2>&1; then \
	    shfmt -i 2 -ci -s -w lib/bash bin scripts tests; \
	else \
	    echo "shfmt not on PATH: install it (https://github.com/mvdan/sh)"; \
	fi

.PHONY: typecheck
typecheck: ## Run pyright in strict mode over what pyproject.toml includes (src, tests, scripts).
	$(UV) run --no-sync pyright

##@ Test

.PHONY: test
test: test-py test-bash ## Run all tests (pytest + bats).

.PHONY: test-py
test-py: ## Run every Python test, with coverage of the package.
	$(VENV)/bin/pytest tests --cov --cov-report=term-missing

.PHONY: test-bash
test-bash: ## Run every bats test. Requires `bats` on PATH.
	@if command -v $(BATS) >/dev/null 2>&1; then \
	    $(BATS) -r tests; \
	else \
	    echo "bats not on PATH: install bats-core (https://github.com/bats-core/bats-core)"; \
	    exit 1; \
	fi

##@ Generators

.PHONY: new-script
new-script: ## Scaffold a new script. Usage: make new-script CATEGORY=git NAME=foo [LANG=bash|python]
	@bin/new-script $(CATEGORY) $(NAME) --$(or $(LANG),bash)

.PHONY: gen-index
gen-index: ## (Re)generate per-category Markdown indices from script headers.
	$(VENV)/bin/python bin/gen-index

.PHONY: gen-index-check
gen-index-check: ## Fail if docs/per-category/*.md is stale relative to script headers.
	$(VENV)/bin/python bin/gen-index --check

.PHONY: check-deps
check-deps: ## Report installed-vs-required system commands.
	$(VENV)/bin/python bin/check-deps

##@ Docs

.PHONY: docs-serve
docs-serve: ## Serve the mkdocs site locally.
	$(VENV)/bin/mkdocs serve

.PHONY: docs-build
docs-build: ## Build the static site into ./site, failing on any warning.
	$(VENV)/bin/mkdocs build --strict --clean

##@ Hygiene

.PHONY: clean
clean: ## Remove what building, testing and the docs create: dist, site, caches, coverage data.
	rm -rf dist site .pytest_cache .ruff_cache .coverage .coverage.* coverage.xml
	find . -type d -name __pycache__ -not -path './.venv/*' -prune -exec rm -rf {} +
