# Victoria Nextcloud

[![GitHub E2E](https://github.com/dopelDev/next-victoria/actions/workflows/e2e.yml/badge.svg?branch=main)](https://github.com/dopelDev/next-victoria/actions/workflows/e2e.yml)
[![Gitea E2E](https://gitea.dopeldev.com/Madre/victoria/actions/workflows/e2e.yml/badge.svg?branch=main)](https://gitea.dopeldev.com/Madre/victoria/actions)

Victoria is a Docker Compose stack for running Nextcloud with PostgreSQL,
Redis, centralized rsyslog logging, and an Nginx public entrypoint.

## Services

- `nginx`: public HTTP entrypoint. This is the only service exposed on the host.
- `nextcloud`: Nextcloud Apache image, reachable only through the internal network.
- `postgres`: PostgreSQL database with local rsyslog forwarding.
- `redis`: cache and locking backend for Nextcloud.
- `rsyslog`: central log receiver for internal services.
- `certbot`: on-demand certificate helper, enabled only when explicitly run.

## Configuration

- Copy `.env.example` to `.env` and replace all `change-me` values.
- Set `NGINX_PORT` to the host HTTP port and `NGINX_HTTPS_PORT` to the host
  HTTPS port. For a public Certbot HTTP-01 deployment these should normally be
  `80` and `443`.
- Keep `NEXTCLOUD_OVERWRITE_HOST` and `NEXTCLOUD_OVERWRITE_CLI_URL` aligned
  with the public URL users will open. If you change `NGINX_PORT` for local
  development, update these values too.
- Keep `NGINX_ENABLE_HTTPS=false` for the first deploy. Enable it only after
  Certbot has written certificates under `nginx/volumes/certbot/conf`.
- Keep `POSTGRES_PGDATA` on the modern major-versioned layout
  (`/var/lib/postgresql/18/docker` for current `postgres:bookworm` images).
  The host directory remains `postgres/volumes/data/`.
- Keep `.env` private; `.env.example` is safe to commit.
- Only Nginx publishes host ports. Database, Redis, rsyslog, backups, and
  Nextcloud do not publish host ports.
- Nextcloud also joins a non-internal egress network so update checks, app store
  access, and SMTP delivery can reach the internet. The data services remain on
  the internal network only.

## Peru and Spanish Defaults

The Nextcloud image runs a Victoria hook before startup that applies these
system settings from `.env`:

```sh
NEXTCLOUD_DEFAULT_LANGUAGE=es
NEXTCLOUD_DEFAULT_LOCALE=es_PE
NEXTCLOUD_DEFAULT_PHONE_REGION=PE
NEXTCLOUD_DEFAULT_TIMEZONE=America/Lima
NEXTCLOUD_MAINTENANCE_WINDOW_START=7
```

`NEXTCLOUD_MAINTENANCE_WINDOW_START` is in UTC. `7` means 02:00 in Peru.

Check the active values:

```sh
make nextcloud-config-check
```

## SMTP

The official Nextcloud Docker image supports SMTP through environment
variables. Configure these in `.env`:

```sh
SMTP_HOST=smtp.example.com
SMTP_SECURE=tls
SMTP_PORT=587
SMTP_AUTHTYPE=LOGIN
SMTP_NAME=nextcloud@example.com
SMTP_PASSWORD=change-me-smtp-password
MAIL_FROM_ADDRESS=nextcloud
MAIL_DOMAIN=example.com
```

When SMTP is configured through `.env`, do not also configure SMTP from the
Nextcloud web UI. The Docker environment values are reapplied by the image.

## Account Registration

Public account requests are handled by the Nextcloud Registration app. Enable
this only after SMTP is working and HTTPS is active, because the flow depends on
email delivery and users should not submit account data over plain HTTP.

Install and enable the app:

```sh
docker compose exec -u www-data nextcloud php occ app:install registration
docker compose exec -u www-data nextcloud php occ app:enable registration
```

Check that the app is enabled:

```sh
docker compose exec -u www-data nextcloud php occ app:list | grep registration
```

Recommended production policy:

- Require email verification.
- Require admin approval for new accounts.
- Restrict allowed email domains if the instance is not fully public.
- Test outbound SMTP from the Nextcloud administration settings before inviting
  users.

After enabling the app, configure the registration policy from the Nextcloud
admin settings. The exact menu label can vary by app version.

## HTTPS with Certbot

The first production deploy should start over HTTP so Certbot can complete the
HTTP-01 challenge.

1. Point DNS for `NEXTCLOUD_HOSTNAME` to this host.
2. Set the initial public values in `.env`:

   ```sh
   NGINX_PORT=80
   NGINX_HTTPS_PORT=443
   NGINX_ENABLE_HTTPS=false
   NEXTCLOUD_HOSTNAME=cloud.example.com
   NEXTCLOUD_OVERWRITE_PROTOCOL=http
   NEXTCLOUD_OVERWRITE_HOST=cloud.example.com
   NEXTCLOUD_OVERWRITE_CLI_URL=http://cloud.example.com
   CERTBOT_EMAIL=admin@example.com
   CERTBOT_STAGING=1
   ```

3. Start the stack:

   ```sh
   docker compose up -d
   ```

4. Issue a staging certificate first:

   ```sh
   make certbot-issue
   ```

5. If staging succeeds, set `CERTBOT_STAGING=0` and run:

   ```sh
   make certbot-issue
   ```

6. Enable HTTPS in `.env`:

   ```sh
   NGINX_ENABLE_HTTPS=true
   NEXTCLOUD_OVERWRITE_PROTOCOL=https
   NEXTCLOUD_OVERWRITE_HOST=cloud.example.com
   NEXTCLOUD_OVERWRITE_CLI_URL=https://cloud.example.com
   ```

7. Recreate Nginx:

   ```sh
   docker compose up -d nginx
   ```

The HTTPS config adds HSTS with `NGINX_HSTS_MAX_AGE`. Leave HSTS disabled until
the real certificate and HTTPS access have been verified.

Renew certificates:

```sh
make certbot-renew
```

## Host Reverse Proxy

If a host-level Nginx will be the public reverse proxy, start with an HTTP-only
host config, let host Certbot modify that file, and forward to the stack's
internal Nginx over loopback.

Use [nginx/host-reverse-proxy.conf.example](nginx/host-reverse-proxy.conf.example)
as the host Nginx template. It intentionally does not include HTTPS. Copy it to
the host Nginx configuration and replace `cloud.example.com`.

Initial `.env` values before issuing the certificate:

```sh
NGINX_PORT=127.0.0.1:8080
NGINX_HTTPS_PORT=127.0.0.1:8443
NGINX_ENABLE_HTTPS=false
NEXTCLOUD_HOSTNAME=cloud.example.com
NEXTCLOUD_TRUSTED_DOMAINS=cloud.example.com
NEXTCLOUD_OVERWRITE_PROTOCOL=http
NEXTCLOUD_OVERWRITE_HOST=cloud.example.com
NEXTCLOUD_OVERWRITE_CLI_URL=http://cloud.example.com
```

Enable the host config and validate Nginx:

```sh
sudo nginx -t
sudo systemctl reload nginx
```

After the HTTP site responds, issue the certificate on the host:

```sh
sudo certbot --nginx -d cloud.example.com
```

Certbot will add the HTTPS listener, certificate paths, and HTTP-to-HTTPS
redirects to the host Nginx file.

After Certbot succeeds, update Nextcloud's public URL settings:

```sh
NEXTCLOUD_OVERWRITE_PROTOCOL=https
NEXTCLOUD_OVERWRITE_CLI_URL=https://cloud.example.com
```

Then recreate Nextcloud so the environment-driven config is applied:

```sh
docker compose up -d nextcloud nginx
```

Use either the host reverse proxy certificate flow or the in-stack Certbot flow,
not both for the same hostname.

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

Data migration to a new host:

1. On the source host, enable maintenance mode and create a final backup:

   ```sh
   docker compose exec -u www-data nextcloud php occ maintenance:mode --on
   make backup
   make borg-list
   ```

2. Copy the encrypted Borg repository to the new host. Keep ownership and
   extended attributes:

   ```sh
   rsync -Aax --numeric-ids backups/volumes/borgrepo/ user@new-host:/path/to/victoria/backups/volumes/borgrepo/
   ```

3. Copy `.env` to the new host through a secure channel. Keep
   `BORG_PASSPHRASE` unchanged so the target host can read the Borg repository.
   Adjust public host values such as `NEXTCLOUD_HOSTNAME`,
   `NEXTCLOUD_OVERWRITE_HOST`, and proxy ports if the target host differs.

4. On the target host, start the minimum services needed for restore and choose
   the archive:

   ```sh
   docker compose up -d rsyslog postgres redis
   make borg-list
   ```

5. Restore database and Nextcloud files from the same archive:

   ```sh
   make restore-full ARCHIVE=victoria-YYYY-MM-DDTHH-MM-SS-0500 CONFIRM=YES
   ```

6. Start the complete stack and verify the instance:

   ```sh
   docker compose up -d
   docker compose exec -u www-data nextcloud php occ status
   ```

7. After DNS or proxy cutover is verified, disable maintenance mode:

   ```sh
   docker compose exec -u www-data nextcloud php occ maintenance:mode --off
   ```

Do not migrate by copying live PostgreSQL volume files between hosts. Use the
Borg archive and `restore-full` so the database dump and Nextcloud data come
from the same point in time.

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

The backup process is covered by the E2E flow and passes in both GitHub Actions
and Gitea Actions. The workflow validates manual Borg backups, cron-created
backups, PostgreSQL dump restore, Nextcloud data restore, and final restored
data checks.

CI runners must provide Docker and Docker Compose. Use a dedicated development
or CI runner, not a production deployment host.

## Current State

- Maturity: beta.
- Backup and restore commands are covered by disposable E2E validation in
  GitHub Actions and Gitea Actions.
