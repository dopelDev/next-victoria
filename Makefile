COMPOSE ?= docker compose
CERTBOT_COMPOSE ?= $(COMPOSE) -f docker-compose.yml -f docker-compose.certbot.yml --profile certbot
ROLE_COMPOSE_FILE ?=
ROLE_COMPOSE_ENV_FILE ?=
ROLE_COMPOSE_PROJECT_NAME ?=
BACKUP_SERVICE ?= backups
NEXTCLOUD_SERVICE ?= nextcloud
POSTGRES_SERVICE ?= postgres
override BACKUP_DUMP_DIR := backups/restore
override RESTORE_DIR := backups/restore/workspace
override RESTORE_DB_DUMP := $(RESTORE_DIR)/postgres-restore.dump
export ARCHIVE CONFIRM
export VICTORIA_MAKE_COMPOSE := $(COMPOSE)
export VICTORIA_ROLE_COMPOSE_FILE := $(ROLE_COMPOSE_FILE)
export VICTORIA_ROLE_COMPOSE_ENV_FILE := $(ROLE_COMPOSE_ENV_FILE)
export VICTORIA_ROLE_COMPOSE_PROJECT_NAME := $(ROLE_COMPOSE_PROJECT_NAME)

.PHONY: help config up down restart ps logs build versions backup backup-checkpoint backup-db borg-list reset-redis prepare-restore-workspace clean-restore-workspace restore-db restore-data restore-full restore-rollback restore-finalize certbot-issue certbot-renew nginx-reload nextcloud-config-check test-project test-project-keep test-upgrade-path

help:
	@printf '%s\n' \
		'Victoria commands:' \
		'  make config                         Render Compose config' \
		'  make up                             Start the stack' \
		'  make down                           Stop and remove stack containers' \
		'  make restart                        Restart the stack' \
		'  make ps                             Show stack status' \
		'  make logs                           Follow stack logs' \
		'  make build                          Build local images' \
		'  make versions                       Print Nextcloud and PostgreSQL versions' \
		'  make backup                         Run a full Borg backup now' \
		'  make backup-checkpoint              Create a protected checkpoint-victoria-* archive' \
		'  make backup-db                      Run a DB-only dump into backups/restore' \
		'  make borg-list                      List Borg archives' \
		'  make restore-db ARCHIVE=name CONFIRM=YES    Expert partial DB recovery' \
		'  make restore-data ARCHIVE=name CONFIRM=YES  Expert partial HTML recovery' \
		'  make restore-full ARCHIVE=name CONFIRM=YES' \
		'  make restore-rollback CONFIRM=YES      Return to retained pre-restore state' \
		'  make restore-finalize CONFIRM=YES    Delete retained pre-restore rollback copies' \
		'  make certbot-issue                  Optional/future: issue an HTTP-01 certificate' \
		'  make certbot-renew                  Optional/future: renew it and reload Nginx' \
		'  make nginx-reload                   Reload Nginx in place' \
		'  make nextcloud-config-check         Print selected Nextcloud config values' \
		'  make test-project                   Run disposable full-stack E2E tests' \
		'  make test-project-keep              Run E2E tests and keep temp workspace' \
		'  make test-upgrade-path              Test PG18/NC30 to PG16/NC34 migration'

config:
	$(COMPOSE) config

up:
	$(COMPOSE) up -d

down:
	$(COMPOSE) down

restart:
	$(COMPOSE) restart

ps:
	$(COMPOSE) ps

logs:
	$(COMPOSE) logs -f

build:
	$(COMPOSE) build

versions:
	$(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) php occ status
	$(COMPOSE) exec -T $(POSTGRES_SERVICE) postgres --version
	$(COMPOSE) run --rm --no-deps -T --entrypoint pg_dump $(BACKUP_SERVICE) --version

backup:
	$(COMPOSE) run --rm $(BACKUP_SERVICE) backup-now

backup-checkpoint:
	$(COMPOSE) run --rm -e BACKUP_SKIP_PRUNE=1 $(BACKUP_SERVICE) backup-now

backup-db:
	@mkdir -p "$(BACKUP_DUMP_DIR)"
	@set -eu; \
	target="$(BACKUP_DUMP_DIR)/postgres-$$(date +%Y-%m-%dT%H-%M-%S-%N%z).dump"; \
	partial="$$target.partial"; \
	trap 'rm -f "$$partial"' EXIT; \
	$(COMPOSE) exec -T $(POSTGRES_SERVICE) pg_dump \
		--username="$${POSTGRES_USER}" \
		--dbname="$${POSTGRES_DB}" \
		--format=custom > "$$partial"; \
	chmod 0600 "$$partial"; \
	mv "$$partial" "$$target"; \
	trap - EXIT; \
	printf 'Database dump created: %s\n' "$$target"

borg-list:
	$(COMPOSE) run --rm $(BACKUP_SERVICE) bash -lc 'borg list "$$BORG_REPO"'

reset-redis:
	$(COMPOSE) up -d redis
	@for attempt in $$(seq 1 30); do \
		if $(COMPOSE) exec -T redis redis-cli ping 2>/dev/null | grep -q '^PONG$$'; then break; fi; \
		if test "$$attempt" = 30; then echo 'Redis did not become ready.' >&2; exit 1; fi; \
		sleep 1; \
	done
	$(COMPOSE) exec -T redis redis-cli FLUSHALL

prepare-restore-workspace:
	@set -eu; \
	for checked_path in backups backups/restore "$(RESTORE_DIR)"; do \
		test ! -L "$$checked_path" || { \
			echo "Refusing symlinked restore path: $$checked_path" >&2; \
			exit 1; \
		}; \
	done; \
	expected="$$(realpath -m "$$(pwd)/backups/restore/workspace")"; \
	actual="$$(realpath -m "$$(pwd)/$(RESTORE_DIR)")"; \
	test "$$actual" = "$$expected" || { \
		echo 'Restore workspace resolved outside its fixed path.' >&2; \
		exit 1; \
	}; \
	mkdir -p "$(RESTORE_DIR)"; \
	chmod 0700 "$(RESTORE_DIR)"

clean-restore-workspace: prepare-restore-workspace
	$(COMPOSE) run --rm --no-deps \
		-v "$$(pwd)/$(RESTORE_DIR):/restore" \
		$(BACKUP_SERVICE) \
		bash -lc 'set -eu; \
		test -d /restore; \
		find /restore -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +'

restore-db: prepare-restore-workspace
	@test -n "$${ARCHIVE:-}" || (echo 'ARCHIVE is required: use victoria-... or checkpoint-victoria-... with CONFIRM=YES' >&2; exit 1)
	@test "$${CONFIRM:-}" = "YES" || (echo 'Refusing destructive restore. Add CONFIRM=YES.' >&2; exit 1)
	@test "$$(printf '%s' "$$ARCHIVE" | tr -d '\r\n')" = "$$ARCHIVE" || \
		(echo 'ARCHIVE must be a single line.' >&2; exit 1)
	@printf '%s\n' "$$ARCHIVE" | grep -Eq '^(checkpoint-)?victoria-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}(-[0-9]{1,9})?[+-][0-9]{4}$$' || \
		(echo 'ARCHIVE contains unsupported characters.' >&2; exit 1)
	$(COMPOSE) stop $(NEXTCLOUD_SERVICE) nginx $(BACKUP_SERVICE) redis
	$(COMPOSE) run --rm -e ARCHIVE -v "$$(pwd)/$(RESTORE_DIR):/restore" $(BACKUP_SERVICE) \
		bash -lc 'set -eu; \
		find /restore -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +; \
		cd /restore; \
		borg extract "$$BORG_REPO::$$ARCHIVE"'
	$(COMPOSE) run --rm -v "$$(pwd)/$(RESTORE_DIR):/restore" $(BACKUP_SERVICE) \
		bash -lc 'set -eu; \
		test "$$(find /restore -type f -name "postgres-*.dump" | wc -l)" -eq 1; \
		dump="$$(find /restore -type f -name "postgres-*.dump" -print -quit)"; \
		cp "$$dump" /restore/postgres-restore.dump; \
		chmod 0600 /restore/postgres-restore.dump'
	$(COMPOSE) run --rm --no-deps \
		-v "$$(pwd)/$(RESTORE_DIR):/restore:ro" \
		--entrypoint pg_restore $(BACKUP_SERVICE) \
		--list /restore/postgres-restore.dump >/dev/null
	$(COMPOSE) exec -T $(POSTGRES_SERVICE) sh -lc \
		'set -eu; \
		restore_db="$${POSTGRES_DB}_victoria_restore"; \
		previous_db="$${POSTGRES_DB}_victoria_before_restore"; \
		for checked_db in "$$restore_db" "$$previous_db"; do \
			exists="$$(psql --tuples-only --no-align --username="$$POSTGRES_USER" --dbname=template1 \
				--command="SELECT datname FROM pg_database" | grep -Fx "$$checked_db" || true)"; \
			test -z "$$exists" || { echo "Refusing restore: database $$checked_db already exists." >&2; exit 1; }; \
		done; \
		createdb --username="$$POSTGRES_USER" --owner="$$POSTGRES_USER" \
			--template=template0 "$$restore_db"'
	$(COMPOSE) run --rm --no-deps -T \
		-v "$$(pwd)/$(RESTORE_DIR):/restore:ro" \
		--entrypoint sh $(BACKUP_SERVICE) -lc \
		'export PGPASSWORD="$$POSTGRES_PASSWORD"; \
		restore_db="$${POSTGRES_DB}_victoria_restore"; \
		exec pg_restore --exit-on-error --single-transaction \
			--host="$$POSTGRES_HOST" \
			--username="$$POSTGRES_USER" \
			--dbname="$$restore_db" \
			/restore/postgres-restore.dump'
	$(COMPOSE) exec -T $(POSTGRES_SERVICE) sh -lc \
		'restore_db="$${POSTGRES_DB}_victoria_restore"; \
		previous_db="$${POSTGRES_DB}_victoria_before_restore"; \
		psql -X --set=ON_ERROR_STOP=on --username="$$POSTGRES_USER" \
			--dbname="$$POSTGRES_DB" \
			--command="SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = current_database() AND pid <> pg_backend_pid();"; \
		printf "%s\n" "ALTER DATABASE :\"current_db\" RENAME TO :\"previous_db\"; ALTER DATABASE :\"restore_db\" RENAME TO :\"current_db\";" | \
		psql -X --set=ON_ERROR_STOP=on --single-transaction \
			--username="$$POSTGRES_USER" --dbname=template1 \
			--set=current_db="$$POSTGRES_DB" \
			--set=restore_db="$$restore_db" \
			--set=previous_db="$$previous_db"'
	$(MAKE) reset-redis
	$(COMPOSE) up -d $(NEXTCLOUD_SERVICE)
	@for attempt in $$(seq 1 60); do \
		if $(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) php -r \
			'ini_set("default_socket_timeout", "1"); exit(is_resource(@fsockopen("127.0.0.1", 80)) ? 0 : 1);' \
			>/dev/null 2>&1 && \
			$(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) php occ status >/dev/null 2>&1; then break; fi; \
		if test "$$attempt" = 60; then echo 'Nextcloud did not become ready; previous database was retained.' >&2; exit 1; fi; \
		sleep 2; \
	done
	$(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) php occ maintenance:mode --off
	$(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) php occ maintenance:repair
	$(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) php occ maintenance:data-fingerprint
	$(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) php occ maintenance:mode --on
	$(MAKE) clean-restore-workspace
	$(COMPOSE) up -d nginx $(BACKUP_SERVICE)
	@printf '%s\n' \
		'Database restore validated. The pre-restore database is retained.' \
		'This partial restore has no combined restore-rollback path.' \
		'Run deep application checks, then: make restore-finalize CONFIRM=YES'

restore-data: prepare-restore-workspace
	@test -n "$${ARCHIVE:-}" || (echo 'ARCHIVE is required: use victoria-... or checkpoint-victoria-... with CONFIRM=YES' >&2; exit 1)
	@test "$${CONFIRM:-}" = "YES" || (echo 'Refusing destructive restore. Add CONFIRM=YES.' >&2; exit 1)
	@test "$$(printf '%s' "$$ARCHIVE" | tr -d '\r\n')" = "$$ARCHIVE" || \
		(echo 'ARCHIVE must be a single line.' >&2; exit 1)
	@printf '%s\n' "$$ARCHIVE" | grep -Eq '^(checkpoint-)?victoria-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}(-[0-9]{1,9})?[+-][0-9]{4}$$' || \
		(echo 'ARCHIVE contains unsupported characters.' >&2; exit 1)
	$(COMPOSE) stop $(NEXTCLOUD_SERVICE) nginx $(BACKUP_SERVICE) redis
	$(COMPOSE) run --rm -e ARCHIVE -v "$$(pwd)/$(RESTORE_DIR):/restore" $(BACKUP_SERVICE) \
		bash -lc 'set -eu; \
		find /restore -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +; \
		cd /restore; \
		borg extract "$$BORG_REPO::$$ARCHIVE" source/nextcloud'
	$(COMPOSE) run --rm --no-deps \
		-v "$$(pwd)/$(RESTORE_DIR)/source/nextcloud:/restore-nextcloud:ro" \
		-v "$$(pwd)/nextcloud/volumes:/target-root" \
		$(BACKUP_SERVICE) \
		bash -lc 'set -eu; \
		test -s /restore-nextcloud/config/config.php; \
		test -d /target-root/html; \
		test ! -e /target-root/html.victoria-restore; \
		test ! -e /target-root/html.victoria-before-restore; \
		mkdir /target-root/html.victoria-restore; \
		rsync -AXax --delete /restore-nextcloud/ /target-root/html.victoria-restore/; \
		chown -R 33:33 /target-root/html.victoria-restore; \
		test -s /target-root/html.victoria-restore/config/config.php; \
		mv /target-root/html /target-root/html.victoria-before-restore; \
		mv /target-root/html.victoria-restore /target-root/html'
	$(MAKE) reset-redis
	$(COMPOSE) up -d $(NEXTCLOUD_SERVICE)
	@for attempt in $$(seq 1 60); do \
		if $(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) php -r \
			'ini_set("default_socket_timeout", "1"); exit(is_resource(@fsockopen("127.0.0.1", 80)) ? 0 : 1);' \
			>/dev/null 2>&1 && \
			$(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) php occ status >/dev/null 2>&1; then break; fi; \
		if test "$$attempt" = 60; then echo 'Nextcloud did not become ready; previous files were retained.' >&2; exit 1; fi; \
		sleep 2; \
	done
	$(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) php occ maintenance:mode --off
	$(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) php occ maintenance:repair
	$(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) php occ files:scan --all
	$(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) php occ maintenance:data-fingerprint
	$(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) php occ maintenance:mode --on
	$(MAKE) clean-restore-workspace
	$(COMPOSE) up -d nginx $(BACKUP_SERVICE)
	@printf '%s\n' \
		'Data restore validated. The pre-restore HTML tree is retained.' \
		'This partial restore has no combined restore-rollback path.' \
		'Run deep application checks, then: make restore-finalize CONFIRM=YES'

restore-full: prepare-restore-workspace
	@test -n "$${ARCHIVE:-}" || (echo 'ARCHIVE is required: use victoria-... or checkpoint-victoria-... with CONFIRM=YES' >&2; exit 1)
	@test "$${CONFIRM:-}" = "YES" || (echo 'Refusing destructive restore. Add CONFIRM=YES.' >&2; exit 1)
	@test "$$(printf '%s' "$$ARCHIVE" | tr -d '\r\n')" = "$$ARCHIVE" || \
		(echo 'ARCHIVE must be a single line.' >&2; exit 1)
	@printf '%s\n' "$$ARCHIVE" | grep -Eq '^(checkpoint-)?victoria-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}(-[0-9]{1,9})?[+-][0-9]{4}$$' || \
		(echo 'ARCHIVE contains unsupported characters.' >&2; exit 1)
	$(COMPOSE) stop $(NEXTCLOUD_SERVICE) nginx $(BACKUP_SERVICE) redis
	$(COMPOSE) run --rm -e ARCHIVE -v "$$(pwd)/$(RESTORE_DIR):/restore" $(BACKUP_SERVICE) \
		bash -lc 'set -eu; \
		find /restore -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +; \
		cd /restore; \
		borg extract "$$BORG_REPO::$$ARCHIVE"; \
		chmod 0711 /restore/source /restore/source/nextcloud /restore/source/nextcloud/config'
	$(COMPOSE) run --rm -v "$$(pwd)/$(RESTORE_DIR):/restore" $(BACKUP_SERVICE) \
		bash -lc 'set -eu; \
		test "$$(find /restore -type f -name "postgres-*.dump" | wc -l)" -eq 1; \
		dump="$$(find /restore -type f -name "postgres-*.dump" -print -quit)"; \
		cp "$$dump" /restore/postgres-restore.dump; \
		chmod 0600 /restore/postgres-restore.dump'
	$(COMPOSE) run --rm --no-deps \
		-v "$$(pwd)/$(RESTORE_DIR):/restore:ro" \
		--entrypoint pg_restore $(BACKUP_SERVICE) \
		--list /restore/postgres-restore.dump >/dev/null
	$(COMPOSE) run --rm --no-deps \
		-v "$$(pwd)/$(RESTORE_DIR)/source/nextcloud:/restore-nextcloud:ro" \
		-v "$$(pwd)/nextcloud/volumes:/target-root" \
		$(BACKUP_SERVICE) \
		bash -lc 'set -eu; \
		test -s /restore-nextcloud/config/config.php; \
		test ! -e /target-root/html.victoria-restore; \
		test ! -e /target-root/html.victoria-before-restore; \
		if test -e /target-root/html && \
			test ! -s /target-root/html/config/config.php && \
			{ test ! -d /target-root/html || test -n "$$(ls -A /target-root/html)"; }; then \
			echo "Refusing to replace an unexpected existing HTML path." >&2; \
			exit 1; \
		fi; \
		mkdir /target-root/html.victoria-restore; \
		rsync -AXax --delete /restore-nextcloud/ /target-root/html.victoria-restore/; \
		chown -R 33:33 /target-root/html.victoria-restore; \
		test -s /target-root/html.victoria-restore/config/config.php'
	NEXTCLOUD_ROLE_HTML_DIR="$$(pwd)/$(RESTORE_DIR)/source/nextcloud" \
		bash scripts/ensure-nextcloud-db-role.sh prepare
	$(COMPOSE) exec -T $(POSTGRES_SERVICE) sh -lc \
		'set -eu; \
		restore_db="$${POSTGRES_DB}_victoria_restore"; \
		previous_db="$${POSTGRES_DB}_victoria_before_restore"; \
		for checked_db in "$$restore_db" "$$previous_db"; do \
			exists="$$(psql --tuples-only --no-align --username="$$POSTGRES_USER" --dbname=template1 \
				--command="SELECT datname FROM pg_database" | grep -Fx "$$checked_db" || true)"; \
			test -z "$$exists" || { echo "Refusing restore: database $$checked_db already exists." >&2; exit 1; }; \
		done; \
		createdb --username="$$POSTGRES_USER" --owner="$$POSTGRES_USER" \
			--template=template0 "$$restore_db"'
	$(COMPOSE) run --rm --no-deps -T \
		-v "$$(pwd)/$(RESTORE_DIR):/restore:ro" \
		--entrypoint sh $(BACKUP_SERVICE) -lc \
		'export PGPASSWORD="$$POSTGRES_PASSWORD"; \
		restore_db="$${POSTGRES_DB}_victoria_restore"; \
		exec pg_restore --exit-on-error --single-transaction \
			--host="$$POSTGRES_HOST" \
			--username="$$POSTGRES_USER" \
			--dbname="$$restore_db" \
			/restore/postgres-restore.dump'
	$(COMPOSE) exec -T $(POSTGRES_SERVICE) sh -lc \
		'restore_db="$${POSTGRES_DB}_victoria_restore"; \
		previous_db="$${POSTGRES_DB}_victoria_before_restore"; \
		psql -X --set=ON_ERROR_STOP=on --username="$$POSTGRES_USER" \
			--dbname="$$POSTGRES_DB" \
			--command="SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = current_database() AND pid <> pg_backend_pid();"; \
		printf "%s\n" "ALTER DATABASE :\"current_db\" RENAME TO :\"previous_db\"; ALTER DATABASE :\"restore_db\" RENAME TO :\"current_db\";" | \
		psql -X --set=ON_ERROR_STOP=on --single-transaction \
			--username="$$POSTGRES_USER" --dbname=template1 \
			--set=current_db="$$POSTGRES_DB" \
			--set=restore_db="$$restore_db" \
			--set=previous_db="$$previous_db"'
	$(COMPOSE) run --rm --no-deps \
		-v "$$(pwd)/nextcloud/volumes:/target-root" \
		$(BACKUP_SERVICE) \
		bash -lc 'set -eu; \
		test -s /target-root/html.victoria-restore/config/config.php; \
		test ! -e /target-root/html.victoria-before-restore; \
		if test -e /target-root/html; then \
			if test -s /target-root/html/config/config.php; then \
				mv /target-root/html /target-root/html.victoria-before-restore; \
			elif test -d /target-root/html && rmdir /target-root/html; then \
				:; \
			else \
				echo "Refusing to replace an unexpected existing HTML path." >&2; \
				exit 1; \
			fi; \
		fi; \
		mv /target-root/html.victoria-restore /target-root/html'
	NEXTCLOUD_ROLE_HTML_DIR="$$(pwd)/$(RESTORE_DIR)/source/nextcloud" \
		bash scripts/ensure-nextcloud-db-role.sh finalize
	$(MAKE) reset-redis
	$(COMPOSE) up -d $(NEXTCLOUD_SERVICE)
	@for attempt in $$(seq 1 60); do \
		if $(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) php -r \
			'ini_set("default_socket_timeout", "1"); exit(is_resource(@fsockopen("127.0.0.1", 80)) ? 0 : 1);' \
			>/dev/null 2>&1 && \
			$(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) php occ status >/dev/null 2>&1; then break; fi; \
		if test "$$attempt" = 60; then echo 'Nextcloud did not become ready; previous database and files were retained.' >&2; exit 1; fi; \
		sleep 2; \
	done
	$(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) php occ maintenance:mode --off
	$(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) php occ maintenance:repair
	$(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) php occ files:scan --all
	$(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) php occ maintenance:data-fingerprint
	$(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) php occ maintenance:mode --on
	$(MAKE) clean-restore-workspace
	$(COMPOSE) up -d nginx $(BACKUP_SERVICE)
	@printf '%s\n' \
		'Full restore validated. Pre-restore database/files remain available.' \
		'Run deep user, WebDAV, app, and log checks before:' \
		'  make restore-finalize CONFIRM=YES'

restore-rollback:
	@test "$${CONFIRM:-}" = "YES" || \
		(echo 'Refusing restore rollback. Add CONFIRM=YES.' >&2; exit 1)
	$(COMPOSE) stop $(NEXTCLOUD_SERVICE) nginx $(BACKUP_SERVICE) redis
	$(COMPOSE) run --rm --no-deps \
		-v "$$(pwd)/nextcloud/volumes:/target-root" \
		$(BACKUP_SERVICE) \
		bash -lc 'set -eu; \
		test ! -e /target-root/html.victoria-replaced-restore; \
		if test -e /target-root/html.victoria-before-restore; then \
			test -s /target-root/html.victoria-before-restore/config/config.php; \
			if test -e /target-root/html; then \
				test -s /target-root/html/config/config.php; \
				test ! -e /target-root/html.victoria-restore; \
			else \
				test -s /target-root/html.victoria-restore/config/config.php; \
			fi; \
		elif test -e /target-root/html.victoria-restore; then \
			test -s /target-root/html/config/config.php; \
			test -s /target-root/html.victoria-restore/config/config.php; \
		else \
			echo "No retained or staged HTML state is available for rollback." >&2; \
			exit 1; \
		fi'
	@set -eu; \
	if test -s nextcloud/volumes/html.victoria-before-restore/config/config.php; then \
		rollback_html="$$(pwd)/nextcloud/volumes/html.victoria-before-restore"; \
	else \
		rollback_html="$$(pwd)/nextcloud/volumes/html"; \
	fi; \
	NEXTCLOUD_ROLE_HTML_DIR="$$rollback_html" \
		bash scripts/ensure-nextcloud-db-role.sh prepare
	$(COMPOSE) exec -T $(POSTGRES_SERVICE) sh -lc \
		'set -eu; \
		previous_db="$${POSTGRES_DB}_victoria_before_restore"; \
		replaced_db="$${POSTGRES_DB}_victoria_replaced_restore"; \
		database_list="$$(psql -X --set=ON_ERROR_STOP=on \
			--tuples-only --no-align --username="$$POSTGRES_USER" --dbname=template1 \
			--command="SELECT datname FROM pg_database")"; \
		printf "%s\n" "$$database_list" | grep -Fxq "$$previous_db" || { \
			echo "No retained pre-restore database is available." >&2; \
			exit 1; \
		}; \
		if printf "%s\n" "$$database_list" | grep -Fxq "$$replaced_db"; then \
			echo "Refusing rollback: database $$replaced_db already exists." >&2; \
			exit 1; \
		fi; \
		psql -X --set=ON_ERROR_STOP=on --username="$$POSTGRES_USER" \
			--dbname="$$POSTGRES_DB" \
			--command="SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = current_database() AND pid <> pg_backend_pid();"; \
		printf "%s\n" \
			"ALTER DATABASE :\"current_db\" RENAME TO :\"replaced_db\";" \
			"ALTER DATABASE :\"previous_db\" RENAME TO :\"current_db\";" | \
		psql -X --set=ON_ERROR_STOP=on --single-transaction \
			--username="$$POSTGRES_USER" --dbname=template1 \
			--set=current_db="$$POSTGRES_DB" \
			--set=previous_db="$$previous_db" \
			--set=replaced_db="$$replaced_db"'
	$(COMPOSE) run --rm --no-deps \
		-v "$$(pwd)/nextcloud/volumes:/target-root" \
		$(BACKUP_SERVICE) \
		bash -lc 'set -eu; \
		if test -e /target-root/html.victoria-before-restore; then \
			if test -e /target-root/html; then \
				mv /target-root/html /target-root/html.victoria-replaced-restore; \
			else \
				mv /target-root/html.victoria-restore \
					/target-root/html.victoria-replaced-restore; \
			fi; \
			mv /target-root/html.victoria-before-restore /target-root/html; \
		else \
			mv /target-root/html.victoria-restore \
				/target-root/html.victoria-replaced-restore; \
		fi; \
		test -s /target-root/html/config/config.php; \
		test -s /target-root/html.victoria-replaced-restore/config/config.php'
	NEXTCLOUD_ROLE_HTML_DIR="$$(pwd)/nextcloud/volumes/html" \
		bash scripts/ensure-nextcloud-db-role.sh finalize
	$(MAKE) reset-redis
	$(COMPOSE) up -d $(NEXTCLOUD_SERVICE)
	@for attempt in $$(seq 1 60); do \
		if $(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) php -r \
			'ini_set("default_socket_timeout", "1"); exit(is_resource(@fsockopen("127.0.0.1", 80)) ? 0 : 1);' \
			>/dev/null 2>&1 && \
			$(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) php occ status >/dev/null 2>&1; then break; fi; \
		if test "$$attempt" = 60; then echo 'Nextcloud did not become ready; both restore states were retained.' >&2; exit 1; fi; \
		sleep 2; \
	done
	$(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) php occ maintenance:mode --off
	$(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) php occ maintenance:repair
	$(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) php occ files:scan --all
	$(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) php occ maintenance:data-fingerprint
	$(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) php occ maintenance:mode --on
	$(COMPOSE) up -d nginx $(BACKUP_SERVICE)
	@printf '%s\n' \
		'Restore rollback completed. The replaced restore state is retained.' \
		'Run deep checks, then: make restore-finalize CONFIRM=YES'

restore-finalize: prepare-restore-workspace
	@test "$${CONFIRM:-}" = "YES" || \
		(echo 'Refusing rollback-copy deletion. Add CONFIRM=YES.' >&2; exit 1)
	@set -eu; \
	status="$$( $(COMPOSE) exec -T -u www-data $(NEXTCLOUD_SERVICE) php occ status --output=json )"; \
	printf '%s\n' "$$status" | grep -Eq '"maintenance"[[:space:]]*:[[:space:]]*true' || \
		{ echo 'Nextcloud must be in maintenance mode before finalizing a restore.' >&2; exit 1; }
	$(COMPOSE) exec -T $(POSTGRES_SERVICE) sh -lc \
		'set -eu; \
		database_exists() { \
			if ! database_list="$$(psql -X --set=ON_ERROR_STOP=on \
				--tuples-only --no-align \
				--username="$$POSTGRES_USER" --dbname=template1 \
				--command="SELECT datname FROM pg_database")"; then \
				echo "Could not enumerate PostgreSQL databases safely." >&2; \
				return 2; \
			fi; \
			printf "%s\n" "$$database_list" | grep -Fxq "$$1"; \
		}; \
		for retained_db in \
			"$${POSTGRES_DB}_victoria_before_restore" \
			"$${POSTGRES_DB}_victoria_replaced_restore"; do \
			exists_status=0; \
			database_exists "$$retained_db" || exists_status=$$?; \
			case "$$exists_status" in \
			0) \
				dropdb --username="$$POSTGRES_USER" "$$retained_db"; \
				remaining_status=0; \
				database_exists "$$retained_db" || remaining_status=$$?; \
				if test "$$remaining_status" -eq 0; then \
					echo "Retained database still exists after drop: $$retained_db" >&2; \
					exit 1; \
				fi; \
				test "$$remaining_status" -eq 1 || exit "$$remaining_status"; \
				;; \
			1) : ;; \
			*) exit "$$exists_status" ;; \
			esac; \
			done'
	$(COMPOSE) run --rm --no-deps \
		-v "$$(pwd)/nextcloud/volumes:/target-root" \
		$(BACKUP_SERVICE) \
		bash -lc 'set -eu; \
		for retained_path in \
			/target-root/html.victoria-before-restore \
			/target-root/html.victoria-replaced-restore; do \
			if test -e "$$retained_path"; then \
				rm -rf -- "$$retained_path"; \
				test ! -e "$$retained_path"; \
			fi; \
		done'
	$(MAKE) clean-restore-workspace
	@printf '%s\n' 'Pre-restore rollback copies deleted after explicit confirmation.'

certbot-issue:
	$(CERTBOT_COMPOSE) up -d nginx
	$(CERTBOT_COMPOSE) run --rm --entrypoint sh certbot -lc 'test -n "$$CERTBOT_EMAIL" || (echo "CERTBOT_EMAIL is required" >&2; exit 1); test "$$NEXTCLOUD_HOSTNAME" != "localhost" || (echo "NEXTCLOUD_HOSTNAME must be a real public domain for Certbot" >&2; exit 1); case "$${CERTBOT_STAGING:-1}" in 1) staging="--staging" ;; 0) staging="" ;; *) echo "CERTBOT_STAGING must be 0 or 1" >&2; exit 1 ;; esac; certbot certonly --webroot --webroot-path /var/www/certbot --email "$$CERTBOT_EMAIL" --agree-tos --no-eff-email $$staging -d "$$NEXTCLOUD_HOSTNAME"'

certbot-renew:
	$(CERTBOT_COMPOSE) up -d nginx
	$(CERTBOT_COMPOSE) run --rm --entrypoint sh certbot -lc 'certbot renew --webroot --webroot-path /var/www/certbot'
	$(CERTBOT_COMPOSE) exec nginx nginx -s reload

nginx-reload:
	$(COMPOSE) exec nginx nginx -s reload

nextcloud-config-check:
	$(COMPOSE) exec -u www-data $(NEXTCLOUD_SERVICE) php occ config:system:get overwriteprotocol
	$(COMPOSE) exec -u www-data $(NEXTCLOUD_SERVICE) php occ config:system:get overwritehost
	$(COMPOSE) exec -u www-data $(NEXTCLOUD_SERVICE) php occ config:system:get default_language
	$(COMPOSE) exec -u www-data $(NEXTCLOUD_SERVICE) php occ config:system:get default_locale
	$(COMPOSE) exec -u www-data $(NEXTCLOUD_SERVICE) php occ config:system:get default_phone_region
	$(COMPOSE) exec -u www-data $(NEXTCLOUD_SERVICE) php occ config:system:get default_timezone
	$(COMPOSE) exec -u www-data $(NEXTCLOUD_SERVICE) php occ config:system:get maintenance_window_start

test-project:
	bash scripts/test-project.sh

test-project-keep:
	KEEP_E2E_WORKDIR=1 E2E_VERBOSE=1 bash scripts/test-project.sh

test-upgrade-path:
	bash scripts/test-upgrade-path.sh
