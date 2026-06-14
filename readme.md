# Victoria Nextcloud

Victoria is a Docker Compose stack for running Nextcloud with PostgreSQL,
Redis, centralized rsyslog logging, and an Nginx public entrypoint.

## Services

- `nginx`: public HTTP entrypoint. This is the only service exposed on the host.
- `nextcloud`: Nextcloud Apache image, reachable only through the internal network.
- `postgres`: PostgreSQL database with local rsyslog forwarding.
- `redis`: cache and locking backend for Nextcloud.
- `rsyslog`: central log receiver for internal services.

## Configuration

- Copy `.env.example` to `.env` and replace all `change-me` values.
- Set `NGINX_PORT` to the host port that should serve Nextcloud.
- Keep `POSTGRES_PGDATA` on the modern major-versioned layout
  (`/var/lib/postgresql/18/docker` for current `postgres:bookworm` images).
  The host directory remains `postgres/volumes/data/`.
- Keep `.env` private; `.env.example` is safe to commit.
- Only Nginx publishes a host port. Database, Redis, rsyslog, and Nextcloud stay on the internal Docker network.

## Run

```sh
docker compose up -d
```

Then open `http://localhost:${NGINX_PORT}` using the value configured in `.env`.

## Backups

The `backups` service uses BorgBackup for deduplicated archives and `pg_dump`
for PostgreSQL database dumps.

Its image is based on `postgres:bookworm` so `pg_dump` tracks the same major
PostgreSQL version as the database service.

Backups run automatically using `BACKUP_CRON` from `.env`.

Run a manual full backup:

```sh
make backup
```

List available Borg archives:

```sh
make borg-list
```

Create a standalone database dump under `backups/restore/`:

```sh
make backup-db
```

## Restore

Use full restore when recovering Nextcloud. It restores the database and
Nextcloud files from the same Borg archive.

```sh
make restore-full ARCHIVE=victoria-YYYY-MM-DDTHH-MM-SS-0500 CONFIRM=YES
```

Database-only restore:

```sh
make restore-db ARCHIVE=victoria-YYYY-MM-DDTHH-MM-SS-0500 CONFIRM=YES
```

Data-only restore:

```sh
make restore-data ARCHIVE=victoria-YYYY-MM-DDTHH-MM-SS-0500 CONFIRM=YES
```

Data-only restore can leave files and database records out of sync. Prefer
`restore-full` unless there is a specific recovery reason.

## Development E2E Tests

The development E2E test creates a disposable copy of this repository under
`/tmp`, generates a temporary `.env`, builds the stack, creates test users and
files, validates services, runs backups, waits for cron, restores from Borg, and
destroys the stack with Docker volumes.

It does not use the real deployment `.env` or project volumes.

Run locally:

```sh
make test-project
```

Keep the temporary workspace for debugging:

```sh
make test-project-keep
```

Useful environment variables:

- `KEEP_E2E_WORKDIR=1`: keep the temporary workspace.
- `E2E_VERBOSE=1`: show more build output.
- `E2E_TIMEOUT=1200`: increase service readiness timeout.
- `E2E_NGINX_PORT=18080`: force the public test port.
- `E2E_CRON_WAIT_SECONDS=240`: adjust cron backup wait time.

## CI

The repository includes equivalent GitHub Actions and Gitea Actions workflows:

- `.github/workflows/e2e.yml`
- `.gitea/workflows/e2e.yml`

Both run `make test-project` on pushes to `main`, pull requests to `main`, tags
matching `v*`, and manual workflow dispatch.

CI runners must provide Docker and Docker Compose. Use a dedicated development
or CI runner, not a production deployment host.

## Current State

- Maturity: alpha.
- Backup and restore commands exist, but should be tested against a disposable
  stack before relying on them for production recovery.
