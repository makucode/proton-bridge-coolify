# proton-bridge-coolify — developer and operator entry points.
#
# Every target is documented in `make help`. Nothing here reads a secret, and
# nothing here needs root. Targets that talk to docker say so.

SHELL := /bin/bash
.SHELLFLAGS := -Eeuo pipefail -c
.DEFAULT_GOAL := help

# Values come from .env when present, otherwise from these defaults. Override
# any of them on the command line: `make build BRIDGE_VERSION=3.26.0`.
ifneq (,$(wildcard ./.env))
include .env
export
endif

BRIDGE_VERSION        ?= 3.25.0
BRIDGE_DEB_REVISION   ?= 1
BRIDGE_DEB_SHA256     ?= 6b0318f4f425ef1a19b63e2bd589bc1036d95f073cb9ac26b42c0fc63a8bc275
BRIDGE_SIGNING_KEY_FPR?= D51E64D3E63EDC3EEF7864CEE2C75D68E6234B07
BRIDGE_INSTALL_METHOD ?= deb
BASE_IMAGE            ?= debian:trixie-slim
IMAGE_NAME            ?= proton-bridge
IMAGE_REVISION        ?= 1
IMAGE_TAG             := $(IMAGE_NAME):$(BRIDGE_VERSION)-$(IMAGE_REVISION)

COMPOSE_FILE          ?= compose.yaml
COMPOSE               ?= docker compose -f $(COMPOSE_FILE)
SERVICE               ?= proton-bridge

# Host-side operations (backup/restore) need the real names on the server.
BRIDGE_CONTAINER      ?=
BRIDGE_VOLUME         ?=
BACKUP_DIR            ?= ./backups
AGE_RECIPIENT         ?=
AGE_IDENTITY          ?=
ARCHIVE               ?=

SHELL_SCRIPTS := entrypoint.sh healthcheck.sh $(wildcard bin/*.sh) $(wildcard scripts/*.sh) $(wildcard build/*.sh)

.PHONY: help
help: ## Show this help
	@printf 'proton-bridge-coolify — Proton Mail Bridge %s (image revision %s)\n\n' '$(BRIDGE_VERSION)' '$(IMAGE_REVISION)'
	@grep -hE '^[a-zA-Z0-9_-]+:.*?## ' $(MAKEFILE_LIST) \
		| sort \
		| awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-18s\033[0m %s\n", $$1, $$2}'
	@printf '\nCurrent image tag: %s\n' '$(IMAGE_TAG)'

# ---------------------------------------------------------------------------
# Build
# ---------------------------------------------------------------------------

.PHONY: build
build: ## Build the image (verifies the Proton signature and pinned SHA-256)
	docker build \
		--build-arg BRIDGE_VERSION=$(BRIDGE_VERSION) \
		--build-arg BRIDGE_DEB_REVISION=$(BRIDGE_DEB_REVISION) \
		--build-arg BRIDGE_DEB_SHA256=$(BRIDGE_DEB_SHA256) \
		--build-arg BRIDGE_SIGNING_KEY_FPR=$(BRIDGE_SIGNING_KEY_FPR) \
		--build-arg BRIDGE_INSTALL_METHOD=$(BRIDGE_INSTALL_METHOD) \
		--build-arg BASE_IMAGE=$(BASE_IMAGE) \
		--build-arg IMAGE_REVISION=$(IMAGE_REVISION) \
		-t $(IMAGE_TAG) \
		.
	@printf '\nBuilt %s\n' '$(IMAGE_TAG)'

.PHONY: bump-version
bump-version: ## Pin a new Bridge release: make bump-version VERSION=3.26.0
	@test -n "$(VERSION)" || { echo 'usage: make bump-version VERSION=X.Y.Z' >&2; exit 1; }
	./scripts/bump-version.sh --version "$(VERSION)" --deb-revision "$(BRIDGE_DEB_REVISION)"

# ---------------------------------------------------------------------------
# Quality
# ---------------------------------------------------------------------------

.PHONY: lint
lint: lint-shell lint-dockerfile lint-compose ## Run every linter

.PHONY: lint-shell
lint-shell: ## ShellCheck all shell scripts
	@command -v shellcheck >/dev/null 2>&1 \
		|| { echo 'shellcheck not found — apt install shellcheck, or: make lint-shell-docker' >&2; exit 1; }
	shellcheck --severity=style $(SHELL_SCRIPTS)

.PHONY: lint-shell-docker
lint-shell-docker: ## ShellCheck via container (no local install needed)
	docker run --rm -v "$$PWD:/mnt:ro" -w /mnt koalaman/shellcheck-alpine:v0.10.0 \
		shellcheck --severity=style $(SHELL_SCRIPTS)

.PHONY: lint-dockerfile
lint-dockerfile: ## hadolint the Dockerfile (uses .hadolint.yaml)
	docker run --rm -v "$$PWD:/mnt:ro" -w /mnt hadolint/hadolint:2.12.0 \
		hadolint --config /mnt/.hadolint.yaml Dockerfile

.PHONY: lint-compose
lint-compose: ## Validate both compose files
	docker compose -f compose.yaml config --quiet
	docker compose -f compose.coolify-managed-network.yaml config --quiet

.PHONY: fmt
fmt: ## Format shell scripts with shfmt (if installed)
	@command -v shfmt >/dev/null 2>&1 || { echo 'shfmt not found' >&2; exit 1; }
	shfmt -w -i 4 -ci $(SHELL_SCRIPTS)

.PHONY: test
test: lint smoke-test ## Lint everything, then run the smoke test

.PHONY: smoke-test
smoke-test: build ## Start the image without any Proton login and verify the basics
	./scripts/smoke-test.sh "$(IMAGE_TAG)"

# ---------------------------------------------------------------------------
# Run (local docker compose; on Coolify the platform does this for you)
# ---------------------------------------------------------------------------

.PHONY: run-init
run-init: ## Start in initialisation mode (interactive Proton login)
	BRIDGE_MODE=init $(COMPOSE) up -d --build
	@printf '\nNow run:  make cli\n'

.PHONY: run
run: ## Start in daemon mode (normal operation)
	BRIDGE_MODE=daemon $(COMPOSE) up -d --build

.PHONY: stop
stop: ## Stop the stack (keeps the volume)
	$(COMPOSE) down

.PHONY: logs
logs: ## Follow container logs
	$(COMPOSE) logs -f $(SERVICE)

.PHONY: logs-bridge
logs-bridge: ## Follow Proton Bridge's own rotating log file
	$(COMPOSE) exec $(SERVICE) bridge-logs -f

.PHONY: cli
cli: ## Open the interactive Proton Bridge CLI (requires init mode)
	$(COMPOSE) exec $(SERVICE) bridge-cli

.PHONY: shell
shell: ## Open a shell in the running container
	$(COMPOSE) exec $(SERVICE) bash

.PHONY: doctor
doctor: ## Run in-container diagnostics
	$(COMPOSE) exec $(SERVICE) bridge-doctor

.PHONY: health
health: ## Run the container healthcheck manually
	$(COMPOSE) exec $(SERVICE) proton-bridge-healthcheck

.PHONY: cert
cert: ## Show the certificate Bridge actually serves
	$(COMPOSE) exec $(SERVICE) bridge-cert-show

.PHONY: cert-export
cert-export: ## Write the served certificate to ./proton-bridge-ca.pem
	$(COMPOSE) exec -T $(SERVICE) bridge-cert-show --pem > proton-bridge-ca.pem
	@printf 'wrote proton-bridge-ca.pem — mount this into Snelf\n'

.PHONY: check-login
check-login: ## End-to-end IMAP login test (needs MAIL_USERNAME and MAIL_PASSWORD)
	@test -n "$$MAIL_USERNAME" -a -n "$$MAIL_PASSWORD" \
		|| { echo 'set MAIL_USERNAME and MAIL_PASSWORD in your shell first' >&2; exit 1; }
	$(COMPOSE) exec -e MAIL_USERNAME -e MAIL_PASSWORD $(SERVICE) check-mail-login

# ---------------------------------------------------------------------------
# Backup / restore (run these on the Coolify server)
# ---------------------------------------------------------------------------

.PHONY: backup
backup: ## Encrypted backup: make backup BRIDGE_CONTAINER=... BRIDGE_VOLUME=... AGE_RECIPIENT=age1...
	@test -n "$(BRIDGE_CONTAINER)" -a -n "$(BRIDGE_VOLUME)" -a -n "$(AGE_RECIPIENT)" \
		|| { echo 'usage: make backup BRIDGE_CONTAINER=<name> BRIDGE_VOLUME=<name> AGE_RECIPIENT=age1...' >&2; exit 1; }
	./scripts/backup.sh \
		--container "$(BRIDGE_CONTAINER)" \
		--volume "$(BRIDGE_VOLUME)" \
		--age-recipient "$(AGE_RECIPIENT)" \
		--backup-dir "$(BACKUP_DIR)"

.PHONY: restore
restore: ## Restore: make restore ARCHIVE=... BRIDGE_VOLUME=... AGE_IDENTITY=... [BRIDGE_CONTAINER=...]
	@test -n "$(ARCHIVE)" -a -n "$(BRIDGE_VOLUME)" \
		|| { echo 'usage: make restore ARCHIVE=<file> BRIDGE_VOLUME=<name> AGE_IDENTITY=<file>' >&2; exit 1; }
	./scripts/restore.sh \
		--archive "$(ARCHIVE)" \
		--volume "$(BRIDGE_VOLUME)" \
		$(if $(BRIDGE_CONTAINER),--container "$(BRIDGE_CONTAINER)",) \
		$(if $(AGE_IDENTITY),--age-identity "$(AGE_IDENTITY)",)

.PHONY: clean
clean: ## Remove locally built images and generated files (never touches volumes)
	-docker image rm $(IMAGE_TAG)
	rm -f proton-bridge-ca.pem
