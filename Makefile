SHELL := /bin/bash
.DEFAULT_GOAL := help
.DELETE_ON_ERROR:
.NOTPARALLEL:

COMPOSE ?= docker compose
BACKUP_SERVICE ?= backups
NEXTCLOUD_SERVICE ?= nextcloud
POSTGRES_SERVICE ?= postgres
EXPORT_DIR ?= backups/exports
PREFLIGHT_FLAGS ?=

.PHONY: help config config-render preflight prepare pull build build-refresh up down ps logs versions \
	backup backup-db backup-status backup-list backup-info backup-check borg-list \
	restore-full restore-rollback restore-finalize \
	dev-wipe nginx-reload nextcloud-config-check test-make test-project \
	test-project-keep

help: ## Show this help
	@printf '%s\n' \
		'Victoria commands:' \
		'  make config                         Validate Compose without printing secrets' \
		'  make config-render CONFIRM=SHOW-VICTORIA-SECRETS' \
		'  make preflight                      Validate deployment inputs and version pins' \
		'  make prepare                        Create and validate host data directories' \
		'  make pull                           Pull referenced images' \
		'  make build                          Build local images using the cache' \
		'  make build-refresh                  Refresh base images and rebuild' \
		'  make up                             Start or recreate the stack' \
		'  make down                           Stop and remove stack containers' \
		'  make ps                             Show stack status' \
		'  make logs                           Follow stack logs' \
		'  make versions                       Show running component versions' \
		'  make backup                         Run a full Borg backup now' \
		'  make backup-db                      Export a DB-only dump to backups/exports' \
		'  make backup-status                  Show Borg usage, capacity, policy, and archive count' \
		'  make backup-list                    List Borg archives (alias: borg-list)' \
		'  make backup-info ARCHIVE=name       Show details for one Borg archive' \
		'  make backup-check                   Check Borg repository and archive metadata' \
		'  make restore-full ARCHIVE=name CONFIRM=RESTORE:name' \
		'  make restore-rollback ARCHIVE=name CONFIRM=ROLLBACK:name' \
		'  make restore-finalize ARCHIVE=name CONFIRM=FINALIZE:name' \
		'  make dev-wipe CONFIRM=WIPE-VICTORIA-DEV' \
		'  make nginx-reload                   Reload only the repository Nginx container' \
		'  make nextcloud-config-check         Print selected Nextcloud config values' \
		'  make test-make                      Test Make wrappers and destructive guards' \
		'  make test-project                   Run disposable full-stack E2E tests' \
		'  make test-project-keep              Run E2E tests and keep temp workspace'

config:
	$(COMPOSE) --env-file .env config --quiet

config-render: export CONFIRM := $(CONFIRM)
config-render:
	@test "$${CONFIRM:-}" = 'SHOW-VICTORIA-SECRETS' || { \
		printf '%s\n' 'Refusing to print interpolated secrets. Add CONFIRM=SHOW-VICTORIA-SECRETS.' >&2; \
		exit 1; \
	}
	@printf '%s\n' 'WARNING: resolved Compose output can contain secrets.' >&2
	$(COMPOSE) --env-file .env config

preflight:
	bash scripts/preflight.sh --env-file .env $(PREFLIGHT_FLAGS)

prepare:
	bash scripts/prepare-dirs.sh

pull:
	$(COMPOSE) pull

build:
	$(COMPOSE) build

build-refresh:
	$(COMPOSE) build --pull

up: prepare
	$(COMPOSE) up -d --remove-orphans

down:
	$(COMPOSE) down --remove-orphans

ps:
	$(COMPOSE) ps

logs:
	$(COMPOSE) logs -f

versions:
	bash scripts/preflight.sh --env-file .env --versions

backup:
	$(COMPOSE) run --rm $(BACKUP_SERVICE) backup-now

backup-db:
	@set -Eeuo pipefail; \
		umask 077; \
		mkdir -p "$(EXPORT_DIR)"; \
		output="$(EXPORT_DIR)/postgres-$$(date +%Y-%m-%dT%H-%M-%S%z).dump"; \
		temporary="$$output.partial"; \
		trap 'rm -f "$$temporary"' EXIT; \
		$(COMPOSE) exec -T $(POSTGRES_SERVICE) sh -ec \
			'user="$${POSTGRES_ADMIN_USER:-$$POSTGRES_USER}"; exec pg_dump --username="$$user" --dbname="$$POSTGRES_DB" --format=custom' \
			> "$$temporary"; \
		mv "$$temporary" "$$output"; \
		trap - EXIT; \
		printf 'Database export created: %s\n' "$$output"

backup-status:
	$(COMPOSE) run --rm --no-deps $(BACKUP_SERVICE) backup-status

backup-list:
	$(COMPOSE) run --rm --no-deps $(BACKUP_SERVICE) borg-list

borg-list: backup-list

backup-info: export ARCHIVE := $(ARCHIVE)
backup-info:
	@test -n "$${ARCHIVE:-}" || { \
		printf '%s\n' 'ARCHIVE is required. Run make backup-list first.' >&2; \
		exit 2; \
	}
	@[[ "$$ARCHIVE" =~ ^victoria-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}[+-][0-9]{4}$$ ]] || { \
		printf 'Invalid Victoria archive name: %s\n' "$$ARCHIVE" >&2; \
		exit 2; \
	}
	$(COMPOSE) run --rm --no-deps $(BACKUP_SERVICE) borg-info "$$ARCHIVE"

backup-check:
	$(COMPOSE) run --rm --no-deps $(BACKUP_SERVICE) borg-check

restore-full restore-rollback restore-finalize: prepare
restore-full restore-rollback restore-finalize: export ARCHIVE := $(ARCHIVE)
restore-full restore-rollback restore-finalize: export CONFIRM := $(CONFIRM)
restore-full restore-rollback restore-finalize: export COMPOSE := $(COMPOSE)
restore-full:
	@bash scripts/restore.sh full

restore-rollback:
	@bash scripts/restore.sh rollback

restore-finalize:
	@bash scripts/restore.sh finalize

dev-wipe: export CONFIRM := $(CONFIRM)
dev-wipe: export COMPOSE := $(COMPOSE)
dev-wipe:
	@bash scripts/dev-wipe.sh

nginx-reload:
	@printf '%s\n' 'Reloading the repository Nginx container (not the VPS host).' >&2
	$(COMPOSE) exec nginx nginx -s reload

nextcloud-config-check:
	@set -Eeuo pipefail; \
		for key in overwriteprotocol overwritehost default_language default_locale \
			default_phone_region default_timezone maintenance_window_start; do \
			printf '%s=' "$$key"; \
			$(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) \
				php occ config:system:get "$$key" || true; \
		done

test-make:
	bash scripts/test-make.sh

test-project:
	bash scripts/test-project.sh

test-project-keep:
	KEEP_E2E_WORKDIR=1 E2E_VERBOSE=1 bash scripts/test-project.sh
