# Victoria Nextcloud

[![GitHub E2E](https://github.com/dopelDev/next-victoria/actions/workflows/e2e.yml/badge.svg?branch=main)](https://github.com/dopelDev/next-victoria/actions/workflows/e2e.yml)
[![Gitea E2E](https://gitea.dopeldev.com/Madre/victoria/actions/workflows/e2e.yml/badge.svg?branch=main)](https://gitea.dopeldev.com/Madre/victoria/actions)

Victoria is a Docker Compose deployment of Nextcloud for the Victoria VPS. It
keeps application services isolated, publishes one HTTP endpoint on host
loopback, and provides tested backup, restore, rollback, and development-wipe
operations.

The supported-stack work in this tree is a candidate for `v0.13`. Do not treat
that release name as published until the corresponding Git tag exists and its
CI run has passed.

## Architecture and TLS boundary

| Service | Purpose | Host exposure |
| --- | --- | --- |
| `nginx` | HTTP reverse proxy inside Compose | `127.0.0.1:8083` only |
| `nextcloud` | Nextcloud Apache application | None |
| `nextcloud-cron` | Official five-minute background-job runner | None |
| `postgres` | PostgreSQL database with separate admin/app roles | None |
| `redis` | Cache, sessions, and transactional locking | None |
| `rsyslog` | Central PostgreSQL log receiver | None |
| `backups` | Borg archives and PostgreSQL dumps | None |

TLS/SSL is deliberately outside this repository's runtime. The Nginx installed
on the VPS owns ports 80/443, certificates, redirects, and TLS policy. It
forwards to the Compose Nginx over `127.0.0.1:8083`. There is no Certbot service,
certificate volume, port 443, or ACME configuration in this Compose project.

The deployment contract is:

```text
Public URL:       https://victoria.dopeldev.sbs
VPS upstream:    127.0.0.1:8083
Compose endpoint: HTTP only
```

Do not copy the repository's historical host-proxy example over a working VPS
configuration. The live host configuration and certificates must be preserved.
See [the VPS deployment runbook](docs/vps-deployment.md).

## Supported versions

The runtime uses exact patch pins:

- Nextcloud `34.0.2-apache`
- PostgreSQL runtime and backup client `18.4-bookworm`
- Redis `7.4.10-bookworm`
- Nginx `1.30.4-trixie`
- Debian `13.6-slim` as the rsyslog base

Support windows, authoritative sources, and the controlled bump process are in
[the version policy](docs/version-policy.md).

## Configuration

Create the private environment file:

```sh
cp .env.example .env
chmod 0600 .env
```

Replace every `change-me` value. If SMTP is not being used, replace its example
values with empty assignments instead of retaining placeholders. Never commit
`.env` or print it into CI logs.

Important invariants:

- Keep `NGINX_BIND_ADDRESS=127.0.0.1` and `NGINX_PORT=8083` on the VPS.
- Keep the public hostname and overwrite values on
  `victoria.dopeldev.sbs`/HTTPS.
- Keep `POSTGRES_PGDATA=/var/lib/postgresql/18/docker`.
- Use different names and passwords for `POSTGRES_ADMIN_*` and
  `POSTGRES_APP_*`.
- Keep `BORG_REPO=/borgrepo` and protect `BORG_PASSPHRASE` separately from the
  repository.
- Verify that `NEXTCLOUD_TRUSTED_PROXIES` covers the actual Compose proxy
  subnet on the deployment host. The example Docker private range is not a
  substitute for checking a customized Docker network allocation.

`make config` validates Compose without rendering secrets. The intentionally
guarded `make config-render CONFIRM=SHOW-VICTORIA-SECRETS` can expose resolved
credentials and should only be used in a private terminal.

## Controlled startup

Run these commands from the repository root:

```sh
make preflight
make prepare
make build-refresh
make up
make ps
make versions
```

`make prepare` creates host bind-mount roots safely and remains valid after
containers take ownership of their own data directories. `make up` also invokes
it automatically.

Check the loopback placement locally on the host:

```sh
curl --fail --silent --show-error http://127.0.0.1:8083/status.php
```

Public HTTPS must be checked separately through the existing VPS reverse proxy.
Useful operations include:

```sh
make ps
make logs
make nextcloud-config-check
make nginx-reload
make down
```

`make nginx-reload` reloads only the Nginx container in this repository. It does
not touch the VPS host Nginx.

## Peru and Spanish defaults

The startup hook applies these defaults from `.env`:

```sh
NEXTCLOUD_DEFAULT_LANGUAGE=es
NEXTCLOUD_DEFAULT_LOCALE=es_PE
NEXTCLOUD_DEFAULT_PHONE_REGION=PE
NEXTCLOUD_DEFAULT_TIMEZONE=America/Lima
NEXTCLOUD_MAINTENANCE_WINDOW_START=7
```

The maintenance window is expressed in UTC; `7` is 02:00 in Peru. The dedicated
`nextcloud-cron` service sets Nextcloud's background-job mode to `cron`.

## Backups

The `backups` service creates Borg archives containing a PostgreSQL custom dump
and the Nextcloud HTML/data tree. The PostgreSQL client is pinned to the same
major and patch version as the database runtime.

```sh
make backup                         # Full Borg archive now
make backup-db                      # Standalone dump under backups/exports/
make backup-status                  # Capacity, policy, count, and Borg totals
make backup-list                    # Available archives (borg-list is an alias)
make backup-info ARCHIVE=name       # Details and sizes for one archive
make backup-check                   # Read-only repository/archive consistency check
```

Scheduled archives use `BACKUP_CRON` and `BACKUP_TZ`. `BORG_KEEP_WITHIN=1d`
keeps every archive created in the most recent 24 hours before the daily,
weekly, and monthly thinning rules take effect. This protects a manual migration
snapshot from a later same-day scheduled backup.

`BORG_MAX_ARCHIVES=64` is a hard archive-count ceiling. After normal retention,
the oldest Victoria archives above that count are deleted in bounded batches and
the repository is compacted. The ceiling is still applied when Borg completes a
backup with warnings, and the kernel-backed backup lock is released automatically
if a container is stopped. The ceiling takes priority over long-term retention
if a broken schedule creates backups in a loop, so choose a value large enough
for the intended rollback window and monitor `make backup-status`. Status reports
active/idle backup state, physical filesystem capacity, Borg deduplicated totals,
and returns a warning once the archive ceiling is reached.

The archive-count ceiling is not a byte quota: one unusually large backup can
still consume substantial space. Use a dedicated filesystem or storage quota on
the VPS for a strict byte limit, and alert on the capacity shown by
`make backup-status`.

Store an exported Borg key and `BORG_PASSPHRASE` in a second secure location;
the encrypted repository is not recoverable without them.

For a migration-grade final snapshot, put Nextcloud in maintenance mode before
`make backup`, stop writes, verify the new archive, and always turn maintenance
mode off if the migration is aborted.

## Transactional restore

Full restore stages both the dump and Nextcloud tree before switching them. The
previous database and HTML tree remain available until the operator explicitly
finalizes or rolls back.

```sh
make restore-full ARCHIVE=victoria-YYYY-MM-DDTHH-MM-SS-0500 \
  CONFIRM=RESTORE:victoria-YYYY-MM-DDTHH-MM-SS-0500

# Validate the restored instance, then choose exactly one:
make restore-finalize ARCHIVE=victoria-YYYY-MM-DDTHH-MM-SS-0500 \
  CONFIRM=FINALIZE:victoria-YYYY-MM-DDTHH-MM-SS-0500
make restore-rollback ARCHIVE=victoria-YYYY-MM-DDTHH-MM-SS-0500 \
  CONFIRM=ROLLBACK:victoria-YYYY-MM-DDTHH-MM-SS-0500
```

`finalize` can be retried after one of its recorded `FINALIZING*` states: run
the same finalize command again. The script refuses rollback after that boundary
rather than combining mismatched database and file snapshots. If the active
state metadata itself is missing or incomplete, stop and inspect it instead of
forcing either operation.

Before creating restore state, `restore-full` pauses the scheduled backup and
checks that the selected archive is readable. A missing archive leaves no active
restore state; if the scheduler was running, it is started again automatically.

Do not copy a live PostgreSQL data directory between major versions. For real
data, follow the sequential Nextcloud major-upgrade path and use a separately
validated PostgreSQL migration. The `v0.13` VPS plan is a fresh installation
because its current application data is explicitly disposable.

## Development wipe

The guarded wipe is only for the disposable development deployment:

```sh
make dev-wipe CONFIRM=WIPE-VICTORIA-DEV
```

It empties the allowlisted application data paths while preserving `.env`,
`.git`, `nginx/`, the Borg repository, `backups/restore/`, and
`backups/exports/`. Review the command and its target repository before using
elevated privileges to resolve container-owned files.

## Validation and CI

Fast lifecycle and guard tests:

```sh
make test-make
```

Disposable full-stack E2E:

```sh
make test-project
```

The E2E test copies the repository under `/tmp`, creates isolated credentials
and a Compose project, builds current base images, checks exact versions and
health, verifies loopback-only exposure, cron, rsyslog, manual/scheduled Borg
backups, database/file restore, rollback, finalize, and cleanup. It never uses
the deployment `.env` or deployment volumes.

Useful test controls:

- `KEEP_E2E_WORKDIR=1`
- `E2E_VERBOSE=1`
- `E2E_TIMEOUT=1200`
- `E2E_NGINX_PORT=18080`
- `E2E_BACKUP_CRON_WAIT_SECONDS=240`
- `E2E_NEXTCLOUD_CRON_WAIT_SECONDS=120`

GitHub and Gitea workflow definitions run the fast tests followed by this E2E
flow. A workflow definition describes the required checks; the result for the
specific release commit/tag is the source of truth for whether CI passed.

## Release and VPS migration

The current VPS baseline is commit
`b6b0a497dff12f3ffd1ab9ae61fa8e7f23f68005` (`v0.11`). Its rsyslog log-rotation
and host-proxy placement hotfixes are protected in the new tree.

Use [docs/vps-deployment.md](docs/vps-deployment.md) for the manual,
backup-first cutover and rollback procedure. No command in this repository
automates access to or modification of the VPS host.
