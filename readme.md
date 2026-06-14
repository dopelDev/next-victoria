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

## Current State

- Maturity: alpha.
- Backup and restore commands exist, but should be tested against a disposable
  stack before relying on them for production recovery.
