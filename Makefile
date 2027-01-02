# =============================================================================
# Hermes Agent — deployment Makefile
# =============================================================================
#   make init      bootstrap .env + data dir + secrets
#   make build     build the image locally
#   make up        start the stack
#   make logs      follow logs
#   make shell     shell inside the running container (as the hermes user)
#   make setup     interactive first-run wizard
#   make versions  list available Hermes release tags on Docker Hub
#   make update    pull, rebuild, backup data, restart
#   make push      build & push a multi-arch image to your registry
#
# All settings live in .env — see .env.example for the full list.
# =============================================================================

SHELL := /bin/bash
.DEFAULT_GOAL := help
.DELETE_ON_ERROR:

# ----------------------------------------------------------------------------
# Configuration. .env is the single source of truth; the shell environment
# still wins for one-off overrides (e.g. `HERMES_FORCE_RENDER_CONFIG=1 make up`).
# ----------------------------------------------------------------------------
-include .env
export

# `make init prod` and `make init MODE=prod` select the standalone Docker
# runtime. A plain `make init` always selects Compose and its local build.
HERMES_RUNTIME ?= compose
INIT_MODE ?= $(if $(MODE),$(MODE),compose)
ifneq ($(filter prod,$(MAKECMDGOALS)),)
INIT_MODE := prod
endif
ifneq ($(filter compose,$(MAKECMDGOALS)),)
INIT_MODE := compose
endif
ifneq ($(filter-out prod compose,$(INIT_MODE)),)
$(error INIT_MODE must be either 'compose' or 'prod')
endif
HERMES_RUNTIME := $(INIT_MODE)
export HERMES_RUNTIME

COMPOSE ?= docker compose
PROJECT_NAME ?= $(COMPOSE_PROJECT_NAME)

# Defaults so the Makefile still works before `make init` has run. The upstream
# pin is single-sourced from .env.example (the same line CI reads); the literal
# below is only the fallback when that file is missing.
HERMES_VERSION ?= $(shell v=$$(sed -n 's/^HERMES_VERSION=//p' .env.example 2>/dev/null | head -n 1); printf '%s' "$${v:-v1.1.3}")
HERMES_IMAGE ?= hermes-agent
# Wrapper release tag. Keep this separate from the upstream HERMES_VERSION.
HERMES_IMAGE_TAG ?= manual-$(HERMES_VERSION)
HERMES_DATA_DIR ?= ./data
PLATFORMS ?= linux/amd64,linux/arm64
API_SERVER_PORT ?= 8642
WEBAPP_PORT ?= 9120

# Registry-qualified image reference. Empty REGISTRY + REGISTRY_NAMESPACE=user
# means Docker Hub; REGISTRY=ghcr.io/user means GHCR.
IMAGE_OWNER := $(if $(REGISTRY),$(REGISTRY)/,$(if $(REGISTRY_NAMESPACE),$(REGISTRY_NAMESPACE)/,))
IMAGE_REF := $(IMAGE_OWNER)$(HERMES_IMAGE)
IMAGE_TAG := $(IMAGE_REF):$(HERMES_IMAGE_TAG)

BACKUP_DIR ?= ./backups
DATE := $(shell date -u +%Y%m%dT%H%M%SZ)

# ----------------------------------------------------------------------------
.PHONY: help init prod compose build buildx up down restart logs ps shell setup versions \
        update push save load backup backup-restic restore-restic prune-restic \
        check render configure health clean distclean

help: ## Show this help
	@echo "Hermes Agent — Docker deployment"
	@echo
	@grep -hE '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) \
		| sort \
		| awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-12s\033[0m %s\n", $$1, $$2}'
	@echo
	@echo "Current: HERMES_VERSION=$(HERMES_VERSION)  image=$(IMAGE_TAG)"
	@echo "Data dir: $(HERMES_DATA_DIR)"

# Positional mode aliases, allowing `make init prod` / `make init compose`.
prod compose:
	@:

init: ## Initialize local settings and restore/bootstrap Hermes (use `make init prod` for GHCR)
	@if [ "$(INIT_MODE)" = prod ] && [ -z "$(HERMES_IMAGE_REF)" ]; then \
		echo "!! Set HERMES_IMAGE_REF in .env to a published GHCR image before using prod mode." >&2; \
		exit 1; \
	fi
	@./scripts/ensure-restic-deps.sh
	@if [ -f .env ]; then \
		echo "==> .env already exists; leaving it alone."; \
	else \
		umask 077; \
		cp .env.example .env; \
		echo "==> created .env from .env.example"; \
	fi
	@chmod 0600 .env
	@mode_file=$$(mktemp .env.runtime.XXXXXX); \
	awk -v mode="$(INIT_MODE)" 'BEGIN { written=0 } \
		/^HERMES_RUNTIME=/ { if (!written) print "HERMES_RUNTIME=" mode; written=1; next } \
		{ print } END { if (!written) print "HERMES_RUNTIME=" mode }' .env > "$$mode_file"; \
	chmod 0600 "$$mode_file" && mv "$$mode_file" .env
	@if [ -n "$${RESTIC_ENV_FILE:-}" ] && [ -f "$$RESTIC_ENV_FILE" ]; then \
		RESTIC_CONFIG_FILE="$$RESTIC_ENV_FILE"; \
	elif [ -f .env.restic ]; then \
		RESTIC_CONFIG_FILE=.env.restic; \
	elif [ -f /root/hermes-backup.env ]; then \
		RESTIC_CONFIG_FILE=/root/hermes-backup.env; \
	else \
		RESTIC_CONFIG_FILE=; \
	fi; \
	if [ -n "$$RESTIC_CONFIG_FILE" ]; then \
		if [ "$$(id -u)" -eq 0 ]; then chmod 0600 "$$RESTIC_CONFIG_FILE"; \
		else sudo chmod 0600 "$$RESTIC_CONFIG_FILE"; fi; \
	fi
	@mkdir -p "$(HERMES_DATA_DIR)" "$(BACKUP_DIR)"
	@chmod 700 "$(HERMES_DATA_DIR)" "$(BACKUP_DIR)" 2>/dev/null || true
	@# Generate secrets only when empty, so re-running init never rotates a key.
	@if command -v openssl >/dev/null 2>&1; then \
		key=$$(openssl rand -hex 32); \
		if grep -qE '^API_SERVER_KEY=$$' .env; then \
			if [ "$$(uname -s)" = "Darwin" ]; then \
				sed -i '' "s|^API_SERVER_KEY=$$|API_SERVER_KEY=$$key|" .env; \
			else \
				sed -i "s|^API_SERVER_KEY=$$|API_SERVER_KEY=$$key|" .env; \
			fi; \
			echo "==> generated API_SERVER_KEY (32 bytes)"; \
		else \
			echo "==> API_SERVER_KEY already set; keeping it."; \
		fi; \
		pw=$$(openssl rand -base64 24 | tr -d '/+=' | cut -c1-24); \
		if grep -qE '^HERMES_DASHBOARD_BASIC_AUTH_PASSWORD=$$' .env; then \
			if [ "$$(uname -s)" = "Darwin" ]; then \
				sed -i '' "s|^HERMES_DASHBOARD_BASIC_AUTH_PASSWORD=$$|HERMES_DASHBOARD_BASIC_AUTH_PASSWORD=$$pw|" .env; \
			else \
				sed -i "s|^HERMES_DASHBOARD_BASIC_AUTH_PASSWORD=$$|HERMES_DASHBOARD_BASIC_AUTH_PASSWORD=$$pw|" .env; \
			fi; \
			echo "==> generated Webapp password: $$pw"; \
		else \
			echo "==> Webapp password already set; keeping it."; \
		fi; \
		secret=$$(openssl rand -base64 32); \
		if grep -qE '^HERMES_DASHBOARD_BASIC_AUTH_SECRET=$$' .env; then \
			if [ "$$(uname -s)" = "Darwin" ]; then \
				sed -i '' "s|^HERMES_DASHBOARD_BASIC_AUTH_SECRET=$$|HERMES_DASHBOARD_BASIC_AUTH_SECRET=$$secret|" .env; \
			else \
				sed -i "s|^HERMES_DASHBOARD_BASIC_AUTH_SECRET=$$|HERMES_DASHBOARD_BASIC_AUTH_SECRET=$$secret|" .env; \
			fi; \
			echo "==> generated HERMES_DASHBOARD_BASIC_AUTH_SECRET"; \
		else \
			echo "==> Webapp auth secret already set; keeping it."; \
		fi; \
	else \
		echo "!! openssl not found — set API_SERVER_KEY, HERMES_DASHBOARD_BASIC_AUTH_PASSWORD"; \
		echo "   and HERMES_DASHBOARD_BASIC_AUTH_SECRET in .env by hand."; \
	fi
	@if [ -n "$${RESTIC_ENV_FILE:-}" ] || [ -f .env.restic ] || [ -f /root/hermes-backup.env ]; then \
		if [ "$$(id -u)" -eq 0 ]; then \
			./scripts/init-restic.sh; \
		else \
			sudo env HERMES_DATA_DIR="$(HERMES_DATA_DIR)" HERMES_UID="$(HERMES_UID)" HERMES_GID="$(HERMES_GID)" RESTIC_ENV_FILE="$${RESTIC_ENV_FILE:-}" ./scripts/init-restic.sh; \
		fi; \
	else \
		echo "==> Restic credentials not configured; local initialization is complete."; \
		if [ "$(INIT_MODE)" = prod ]; then \
			echo "==> starting the configured published image without Compose"; \
			$(MAKE) up; \
		fi; \
	fi
	@echo
	@if [ -n "$${RESTIC_ENV_FILE:-}" ] || [ -f .env.restic ] || [ -f /root/hermes-backup.env ]; then \
		echo "Next: inspect Hermes startup with make logs"; \
	else \
		if [ "$(INIT_MODE)" = prod ]; then \
			echo "Next: inspect direct-Docker startup with make logs"; \
		else \
			echo "Next: edit .env (OPENAI_BASE_URL, OPENAI_API_KEY, HERMES_MODEL), then: make build && make up"; \
		fi; \
	fi

check: ## Validate the deployment config before starting
	@test -f .env || { echo "!! .env missing — run 'make init' first"; exit 1; }
	@$(COMPOSE) config -q && echo "==> docker-compose.yml is valid"
	@grep -qE '^OPENAI_BASE_URL=.+' .env || { echo "!! OPENAI_BASE_URL is empty in .env"; exit 1; }
	@grep -qE '^HERMES_MODEL=.+' .env || { echo "!! HERMES_MODEL is empty in .env"; exit 1; }
	@grep -qE '^API_SERVER_KEY=.{8,}' .env || { echo "!! API_SERVER_KEY missing or shorter than 8 chars"; exit 1; }
	@echo "==> .env looks usable (version $(HERMES_VERSION))"

build: ## Build the image locally from the official base image
	docker build \
		--build-arg HERMES_VERSION=$(HERMES_VERSION) \
		-t $(HERMES_IMAGE):$(HERMES_IMAGE_TAG) \
		-t $(HERMES_IMAGE):$(HERMES_VERSION) \
		-t $(HERMES_IMAGE):local \
		.

up: ## Start the stack (build locally or pull HERMES_IMAGE_REF)
	@if [ "$(HERMES_RUNTIME)" = prod ]; then \
		source ./scripts/docker-hermes-runtime.sh && docker_hermes_start; \
	elif [ -n "$(HERMES_IMAGE_REF)" ]; then \
		$(COMPOSE) pull hermes && $(COMPOSE) up -d --no-build; \
	else \
		$(COMPOSE) up -d --build; \
	fi
	@echo "==> started. API:    http://127.0.0.1:$(API_SERVER_PORT)/health"
	@echo "==>          Webapp: http://127.0.0.1:$(WEBAPP_PORT)"
	@echo "==> follow the startup log with: make logs"

down: ## Stop and remove the containers (data is preserved)
	@if [ "$(HERMES_RUNTIME)" = prod ]; then \
		source ./scripts/docker-hermes-runtime.sh && docker_hermes_stop; \
	else \
		$(COMPOSE) down; \
	fi

restart: ## Restart the gateway
	@if [ "$(HERMES_RUNTIME)" = prod ]; then \
		docker restart "$(COMPOSE_PROJECT_NAME)"; \
	else \
		$(COMPOSE) restart; \
	fi

logs: ## Follow container logs
	@if [ "$(HERMES_RUNTIME)" = prod ]; then \
		docker logs -f --tail=100 "$(COMPOSE_PROJECT_NAME)"; \
	else \
		$(COMPOSE) logs -f --tail=100; \
	fi

ps: ## Show container status
	@if [ "$(HERMES_RUNTIME)" = prod ]; then \
		docker ps -a --filter "name=^/$(COMPOSE_PROJECT_NAME)$$"; \
	else \
		$(COMPOSE) ps; \
	fi

health: ## Query the /health endpoint from inside the container
	@if [ "$(HERMES_RUNTIME)" = prod ]; then \
		docker exec "$(COMPOSE_PROJECT_NAME)" sh -c \
			'P=/opt/hermes/.venv/bin/python; [ -x "$$P" ] || P=python3; \
			 "$$P" -c "import os,urllib.request; p=os.environ.get(\"API_SERVER_PORT\",\"8642\"); \
			 print(urllib.request.urlopen(\"http://127.0.0.1:\"+p+\"/health\", timeout=5).read().decode())"'; \
	else \
		$(COMPOSE) exec hermes sh -c \
			'P=/opt/hermes/.venv/bin/python; [ -x "$$P" ] || P=python3; \
			 "$$P" -c "import os,urllib.request; p=os.environ.get(\"API_SERVER_PORT\",\"8642\"); \
			 print(urllib.request.urlopen(\"http://127.0.0.1:\"+p+\"/health\", timeout=5).read().decode())"'; \
	fi

shell: ## Open a shell as the hermes runtime user (the docker exec shim does this)
	@if [ "$(HERMES_RUNTIME)" = prod ]; then \
		docker exec -it "$(COMPOSE_PROJECT_NAME)" bash -l; \
	else \
		$(COMPOSE) exec hermes bash -l; \
	fi

shell-root: ## Open a root shell (debugging only)
	@if [ "$(HERMES_RUNTIME)" = prod ]; then \
		docker exec -u root -e HERMES_DOCKER_EXEC_AS_ROOT=1 -it "$(COMPOSE_PROJECT_NAME)" bash -l; \
	else \
		$(COMPOSE) exec -u root -e HERMES_DOCKER_EXEC_AS_ROOT=1 hermes bash -l; \
	fi

setup: ## Run the interactive first-run wizard (stops the gateway first)
	@echo "==> stopping the gateway: two processes must never share $(HERMES_DATA_DIR)"
	@if [ "$(HERMES_RUNTIME)" = prod ]; then \
		source ./scripts/docker-hermes-runtime.sh && docker_hermes_stop && docker_hermes_cli_interactive setup; \
	else \
		$(COMPOSE) stop || true; \
		$(COMPOSE) run --rm hermes setup; \
	fi
	@echo "==> setup finished. Restart with: make up"
	@echo "   Tip: 'hermes setup --portal' persists a refresh token in the data dir."

versions: ## List available Hermes release tags on Docker Hub
	@bash ./versions.sh

update: ## Pull the newest base image, rebuild, back up data, restart
	@bash ./update.sh

push: ## Manual multi-arch publish (use only outside CI-managed release tags)
	@test -n "$(IMAGE_OWNER)" || { \
		echo "!! Set REGISTRY or REGISTRY_NAMESPACE in .env first."; \
		echo "   Docker Hub: REGISTRY_NAMESPACE=youruser"; \
		echo "   GHCR:       REGISTRY=ghcr.io/youruser"; \
		exit 1; }
	@case "$(HERMES_IMAGE_TAG)" in v[0-9]*.[0-9]*.[0-9]*) \
		echo "!! Refusing CI-managed release tag $(HERMES_IMAGE_TAG)."; \
		echo "   Set HERMES_IMAGE_TAG=manual-<name> for manual publication."; exit 1;; esac
	docker buildx inspect hermes-builder >/dev/null 2>&1 || \
		docker buildx create --name hermes-builder --use
	docker buildx build \
		--builder hermes-builder \
		--platform $(PLATFORMS) \
		--build-arg HERMES_VERSION=$(HERMES_VERSION) \
		-t $(IMAGE_REF):$(HERMES_IMAGE_TAG) \
		--push \
		.
	@echo "==> manually pushed $(IMAGE_REF):$(HERMES_IMAGE_TAG)"

save: ## Export the image to dist/ for scp-based transfer (no registry needed)
	@mkdir -p dist
	docker save $(HERMES_IMAGE):$(HERMES_VERSION) \
		| gzip -1 > dist/hermes-agent-$(HERMES_VERSION).tar.gz
	@echo "==> wrote dist/hermes-agent-$(HERMES_VERSION).tar.gz"
	@echo "    transfer:  scp dist/hermes-agent-$(HERMES_VERSION).tar.gz user@vps:/tmp/"
	@echo "    on the VPS: bash ./scripts/load-image.sh /tmp/hermes-agent-$(HERMES_VERSION).tar.gz"

load: ## Load an image tarball: make load FILE=dist/hermes-agent-v1.1.3.tar.gz
	@test -n "$(FILE)" || { echo "!! usage: make load FILE=dist/hermes-agent-$(HERMES_VERSION).tar.gz"; exit 1; }
	@bash ./scripts/load-image.sh "$(FILE)"

backup: ## Snapshot the data directory to backups/
	@mkdir -p "$(BACKUP_DIR)"
	tar -czf "$(BACKUP_DIR)/hermes-data-$(DATE).tar.gz" -C "$(HERMES_DATA_DIR)" .
	@echo "==> $(BACKUP_DIR)/hermes-data-$(DATE).tar.gz"

backup-restic: ## Create an encrypted Hermes backup in the configured Restic repository
	@if [ "$$(id -u)" -eq 0 ]; then \
		./scripts/backup-restic.sh; \
	else \
		sudo env HERMES_RUNTIME="$(HERMES_RUNTIME)" HERMES_IMAGE_REF="$(HERMES_IMAGE_REF)" COMPOSE_PROJECT_NAME="$(COMPOSE_PROJECT_NAME)" HERMES_DATA_DIR="$(HERMES_DATA_DIR)" HERMES_UID="$(HERMES_UID)" HERMES_GID="$(HERMES_GID)" RESTIC_ENV_FILE="$${RESTIC_ENV_FILE:-}" ./scripts/backup-restic.sh; \
	fi


restore-restic: ## Restore Hermes from Restic, start it, install backup cron, then prune
	@if [ "$(HERMES_RUNTIME)" = prod ]; then \
		source ./scripts/docker-hermes-runtime.sh && docker_hermes_pull; \
	elif [ -n "$(HERMES_IMAGE_REF)" ]; then \
		echo "==> pulling configured published image $(HERMES_IMAGE_REF)"; \
		$(COMPOSE) pull hermes; \
	else \
		echo "==> building local wrapper image"; \
		$(MAKE) build; \
	fi
	@if [ "$$(id -u)" -eq 0 ]; then \
		./scripts/restore-restic.sh; \
	else \
		sudo env HERMES_RUNTIME="$(HERMES_RUNTIME)" HERMES_IMAGE_REF="$(HERMES_IMAGE_REF)" COMPOSE_PROJECT_NAME="$(COMPOSE_PROJECT_NAME)" HERMES_DATA_DIR="$(HERMES_DATA_DIR)" HERMES_UID="$(HERMES_UID)" HERMES_GID="$(HERMES_GID)" HERMES_BIND_ADDR="$(HERMES_BIND_ADDR)" API_SERVER_PORT="$(API_SERVER_PORT)" WEBAPP_PORT="$(WEBAPP_PORT)" HERMES_SHM_SIZE="$(HERMES_SHM_SIZE)" HERMES_MEM_LIMIT="$(HERMES_MEM_LIMIT)" HERMES_CPU_LIMIT="$(HERMES_CPU_LIMIT)" RESTIC_ENV_FILE="$${RESTIC_ENV_FILE:-}" ./scripts/restore-restic.sh; \
	fi

prune-restic: ## Apply the Hermes Restic retention policy
	@if [ "$$(id -u)" -eq 0 ]; then \
		./scripts/prune-restic.sh; \
	else \
		sudo env RESTIC_ENV_FILE="$${RESTIC_ENV_FILE:-}" ./scripts/prune-restic.sh; \
	fi

render: ## Re-render /opt/data/config.yaml from the template (keeps a backup)
	@echo "==> forcing a re-render; the existing config.yaml is backed up inside the data dir"
	@if [ "$(HERMES_RUNTIME)" = prod ]; then \
		HERMES_FORCE_RENDER_CONFIG=1 $(MAKE) up; \
	else \
		HERMES_FORCE_RENDER_CONFIG=1 $(COMPOSE) up -d --force-recreate hermes; \
	fi
	@echo "==> check: make logs"

configure: ## Apply current .env model settings and provider key to Hermes
	@echo "==> applying .env settings; config.yaml and data/.env are backed up before replacement"
	@if [ "$(HERMES_RUNTIME)" = prod ]; then \
		HERMES_FORCE_RENDER_CONFIG=1 HERMES_INJECT_PROVIDER_KEY_FORCE=1 $(MAKE) up; \
	else \
		HERMES_FORCE_RENDER_CONFIG=1 HERMES_INJECT_PROVIDER_KEY_FORCE=1 $(COMPOSE) up -d --build --force-recreate hermes; \
	fi
	@echo "==> check: make logs"

clean: ## Stop the stack and remove the built images (data is preserved)
	@if [ "$(HERMES_RUNTIME)" = prod ]; then \
		source ./scripts/docker-hermes-runtime.sh && docker_hermes_stop; \
		docker rmi "$(HERMES_IMAGE_REF)" 2>/dev/null || true; \
	else \
		$(COMPOSE) down --remove-orphans || true; \
		docker rmi $(HERMES_IMAGE):$(HERMES_VERSION) $(HERMES_IMAGE):local 2>/dev/null || true; \
	fi
	@echo "==> images removed; $(HERMES_DATA_DIR) untouched"

distclean: ## DESTRUCTIVE: remove containers, images, data and backups
	@echo "This deletes $(HERMES_DATA_DIR) (sessions, memories, skills, config) and $(BACKUP_DIR)."
	@read -p "Type 'yes' to continue: " ans && [ "$$ans" = "yes" ] || { echo "aborted."; exit 1; }
	@if [ "$(HERMES_RUNTIME)" = prod ]; then \
		source ./scripts/docker-hermes-runtime.sh && docker_hermes_stop; \
		docker rmi "$(HERMES_IMAGE_REF)" 2>/dev/null || true; \
	else \
		$(COMPOSE) down --remove-orphans --volumes || true; \
		docker rmi $(HERMES_IMAGE):$(HERMES_VERSION) $(HERMES_IMAGE):local 2>/dev/null || true; \
	fi
	rm -rf "$(HERMES_DATA_DIR)" "$(BACKUP_DIR)" dist
	@echo "==> removed."
