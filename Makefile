COMPOSE ?= docker compose
BACKUP_SERVICE ?= backups
NEXTCLOUD_SERVICE ?= nextcloud
POSTGRES_SERVICE ?= postgres
RESTORE_DIR ?= backups/restore
RESTORE_DB_DUMP ?= $(RESTORE_DIR)/postgres-restore.dump

.PHONY: help config up down restart ps logs build backup backup-db borg-list restore-db restore-data restore-full certbot-issue certbot-renew nginx-reload nextcloud-config-check test-project test-project-keep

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
		'  make backup                         Run a full Borg backup now' \
		'  make backup-db                      Run a DB-only dump into backups/restore' \
		'  make borg-list                      List Borg archives' \
		'  make restore-db ARCHIVE=name CONFIRM=YES' \
		'  make restore-data ARCHIVE=name CONFIRM=YES' \
		'  make restore-full ARCHIVE=name CONFIRM=YES' \
		'  make certbot-issue                  Issue the initial HTTP-01 certificate' \
		'  make certbot-renew                  Renew certificates and reload Nginx' \
		'  make nginx-reload                   Reload Nginx in place' \
		'  make nextcloud-config-check         Print selected Nextcloud config values' \
		'  make test-project                   Run disposable full-stack E2E tests' \
		'  make test-project-keep              Run E2E tests and keep temp workspace'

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

backup:
	$(COMPOSE) run --rm $(BACKUP_SERVICE) backup-now

backup-db:
	@mkdir -p "$(RESTORE_DIR)"
	$(COMPOSE) exec -T $(POSTGRES_SERVICE) pg_dump \
		--username="$${POSTGRES_USER}" \
		--dbname="$${POSTGRES_DB}" \
		--format=custom > "$(RESTORE_DIR)/postgres-$$(date +%Y-%m-%dT%H-%M-%S%z).dump"

borg-list:
	$(COMPOSE) run --rm $(BACKUP_SERVICE) bash -lc 'borg list "$$BORG_REPO"'

restore-db:
	@test -n "$(ARCHIVE)" || (echo 'ARCHIVE is required: make restore-db ARCHIVE=victoria-... CONFIRM=YES' >&2; exit 1)
	@test "$(CONFIRM)" = "YES" || (echo 'Refusing destructive restore. Add CONFIRM=YES.' >&2; exit 1)
	@mkdir -p "$(RESTORE_DIR)"
	$(COMPOSE) stop $(NEXTCLOUD_SERVICE) nginx
	$(COMPOSE) run --rm -v "$$(pwd)/$(RESTORE_DIR):/restore" $(BACKUP_SERVICE) \
		bash -lc 'rm -rf /restore/* && cd /restore && borg extract "$$BORG_REPO::$(ARCHIVE)"'
	$(COMPOSE) run --rm -v "$$(pwd)/$(RESTORE_DIR):/restore" $(BACKUP_SERVICE) \
		bash -lc 'dump="$$(find /restore -name "postgres-*.dump" -print -quit)" && test -n "$$dump" && cp "$$dump" /restore/postgres-restore.dump && chmod 0644 /restore/postgres-restore.dump'
	$(COMPOSE) exec -T $(POSTGRES_SERVICE) sh -lc \
		'psql --username="$$POSTGRES_USER" --dbname=template1 -c "DROP DATABASE IF EXISTS \"$$POSTGRES_DB\";"'
	$(COMPOSE) exec -T $(POSTGRES_SERVICE) sh -lc \
		'psql --username="$$POSTGRES_USER" --dbname=template1 -c "CREATE DATABASE \"$$POSTGRES_DB\" OWNER \"$$POSTGRES_USER\";"'
	$(COMPOSE) exec -T $(POSTGRES_SERVICE) sh -lc \
		'pg_restore --username="$$POSTGRES_USER" --dbname="$$POSTGRES_DB"' \
		< "$(RESTORE_DB_DUMP)"
	$(COMPOSE) up -d $(NEXTCLOUD_SERVICE) nginx

restore-data:
	@test -n "$(ARCHIVE)" || (echo 'ARCHIVE is required: make restore-data ARCHIVE=victoria-... CONFIRM=YES' >&2; exit 1)
	@test "$(CONFIRM)" = "YES" || (echo 'Refusing destructive restore. Add CONFIRM=YES.' >&2; exit 1)
	@mkdir -p "$(RESTORE_DIR)"
	$(COMPOSE) stop $(NEXTCLOUD_SERVICE) nginx
	$(COMPOSE) run --rm -v "$$(pwd)/$(RESTORE_DIR):/restore" $(BACKUP_SERVICE) \
		bash -lc 'rm -rf /restore/* && cd /restore && borg extract "$$BORG_REPO::$(ARCHIVE)" source/nextcloud'
	$(COMPOSE) run --rm \
		-v "$$(pwd)/$(RESTORE_DIR)/source/nextcloud:/restore/source/nextcloud:ro" \
		-v "$$(pwd)/nextcloud/volumes/html:/target/nextcloud" \
		$(BACKUP_SERVICE) \
		bash -lc 'rsync -Aax --delete /restore/source/nextcloud/ /target/nextcloud/ && chown -R 33:33 /target/nextcloud'
	$(COMPOSE) up -d $(NEXTCLOUD_SERVICE) nginx
	$(COMPOSE) exec -u www-data $(NEXTCLOUD_SERVICE) php occ maintenance:repair
	$(COMPOSE) exec -u www-data $(NEXTCLOUD_SERVICE) php occ files:scan --all

restore-full:
	@test -n "$(ARCHIVE)" || (echo 'ARCHIVE is required: make restore-full ARCHIVE=victoria-... CONFIRM=YES' >&2; exit 1)
	@test "$(CONFIRM)" = "YES" || (echo 'Refusing destructive restore. Add CONFIRM=YES.' >&2; exit 1)
	@mkdir -p "$(RESTORE_DIR)"
	$(COMPOSE) stop $(NEXTCLOUD_SERVICE) nginx
	$(COMPOSE) run --rm -v "$$(pwd)/$(RESTORE_DIR):/restore" $(BACKUP_SERVICE) \
		bash -lc 'rm -rf /restore/* && cd /restore && borg extract "$$BORG_REPO::$(ARCHIVE)"'
	$(COMPOSE) run --rm -v "$$(pwd)/$(RESTORE_DIR):/restore" $(BACKUP_SERVICE) \
		bash -lc 'dump="$$(find /restore -name "postgres-*.dump" -print -quit)" && test -n "$$dump" && cp "$$dump" /restore/postgres-restore.dump && chmod 0644 /restore/postgres-restore.dump'
	$(COMPOSE) run --rm \
		-v "$$(pwd)/$(RESTORE_DIR)/source/nextcloud:/restore/source/nextcloud:ro" \
		-v "$$(pwd)/nextcloud/volumes/html:/target/nextcloud" \
		$(BACKUP_SERVICE) \
		bash -lc 'rsync -Aax --delete /restore/source/nextcloud/ /target/nextcloud/ && chown -R 33:33 /target/nextcloud'
	$(COMPOSE) exec -T $(POSTGRES_SERVICE) sh -lc \
		'psql --username="$$POSTGRES_USER" --dbname=template1 -c "DROP DATABASE IF EXISTS \"$$POSTGRES_DB\";"'
	$(COMPOSE) exec -T $(POSTGRES_SERVICE) sh -lc \
		'psql --username="$$POSTGRES_USER" --dbname=template1 -c "CREATE DATABASE \"$$POSTGRES_DB\" OWNER \"$$POSTGRES_USER\";"'
	$(COMPOSE) exec -T $(POSTGRES_SERVICE) sh -lc \
		'pg_restore --username="$$POSTGRES_USER" --dbname="$$POSTGRES_DB"' \
		< "$(RESTORE_DB_DUMP)"
	$(COMPOSE) up -d $(NEXTCLOUD_SERVICE) nginx
	$(COMPOSE) exec -u www-data $(NEXTCLOUD_SERVICE) php occ maintenance:repair
	$(COMPOSE) exec -u www-data $(NEXTCLOUD_SERVICE) php occ files:scan --all

certbot-issue:
	$(COMPOSE) run --rm --entrypoint sh certbot -lc 'test -n "$$CERTBOT_EMAIL" || (echo "CERTBOT_EMAIL is required" >&2; exit 1); test "$$NEXTCLOUD_HOSTNAME" != "localhost" || (echo "NEXTCLOUD_HOSTNAME must be a real public domain for Certbot" >&2; exit 1); staging=""; if [ "$${CERTBOT_STAGING:-0}" = "1" ]; then staging="--staging"; fi; certbot certonly --webroot --webroot-path /var/www/certbot --email "$$CERTBOT_EMAIL" --agree-tos --no-eff-email $$staging -d "$$NEXTCLOUD_HOSTNAME"'

certbot-renew:
	$(COMPOSE) run --rm --entrypoint sh certbot -lc 'certbot renew --webroot --webroot-path /var/www/certbot'
	$(MAKE) nginx-reload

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
