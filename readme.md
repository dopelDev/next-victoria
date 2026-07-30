# Victoria Nextcloud

[![GitHub E2E](https://github.com/dopelDev/next-victoria/actions/workflows/e2e.yml/badge.svg?branch=main)](https://github.com/dopelDev/next-victoria/actions/workflows/e2e.yml)
[![Gitea E2E](https://gitea.dopeldev.com/Madre/victoria/actions/workflows/e2e.yml/badge.svg?branch=main)](https://gitea.dopeldev.com/Madre/victoria/actions)

Victoria is a Docker Compose stack for running Nextcloud with PostgreSQL,
Redis, centralized rsyslog logging, and an Nginx public entrypoint.

## Services

- `nginx`: public HTTP entrypoint. This is the only base service exposed on the
  host.
- `nextcloud`: Nextcloud Apache image, reachable only through the internal network.
- `postgres`: PostgreSQL database with local rsyslog forwarding.
- `redis`: cache and locking backend for Nextcloud.
- `rsyslog`: central log receiver for internal services.
- `docker-compose.certbot.yml`: optional/future override that adds a Certbot
  service, ACME mounts and route, and the container HTTPS port. It is not loaded
  by the default deployment or the E2E suites.

## Configuration

- Copy `.env.example` to `.env` and replace all `change-me` values.
- `NEXTCLOUD_MAJOR=34`, `POSTGRES_MAJOR=16`, and
  `BACKUP_POSTGRES_MAJOR=16` select the base-image majors for Nextcloud,
  PostgreSQL, and the PostgreSQL client in the backup image. Rebuild the
  affected service after changing its selector. Compose tags the custom images
  by major, but a major tag is still mutable. A repository tag plus these
  selectors does not reproduce the exact image bytes.
- Set `NGINX_PORT` to the base stack's host HTTP port. The example default is
  intended for local HTTP use.
- Keep `NEXTCLOUD_OVERWRITE_HOST` and `NEXTCLOUD_OVERWRITE_CLI_URL` aligned
  with the public URL users will open. If you change `NGINX_PORT` for local
  development, update these values too.
- `CERTBOT_*`, `NGINX_HTTPS_PORT`, `NGINX_ENABLE_HTTPS`, and
  `NGINX_HSTS_MAX_AGE` apply only when the experimental
  `docker-compose.certbot.yml` override is explicitly loaded.
- Keep `POSTGRES_PGDATA` on the modern major-versioned container layout
  (`/var/lib/postgresql/16/docker` for PostgreSQL 16). `POSTGRES_DATA_DIR`
  selects the host bind directory; use a physically separate directory for
  every major (the default is `./postgres/volumes/data-16`). This also keeps an
  old cluster invisible to a freshly initialized target.
- Keep `.env` private and mode `0600`; `.env.example` contains placeholders and
  is safe to commit. `make config` and `docker compose config` print
  interpolated secrets, so do not send their full output to terminal, CI, or
  support logs. Administrators with access to the Docker control plane can
  inspect container environment values and must be treated as secret-capable
  host administrators.
- Keep PostgreSQL administrative credentials separate from the restricted
  Nextcloud application role:

  ```dotenv
  POSTGRES_ADMIN_USER=victoria_pg_admin
  POSTGRES_ADMIN_PASSWORD=change-me-admin-postgres-password
  POSTGRES_USER=nextcloud_app
  POSTGRES_PASSWORD=change-me-nextcloud-postgres-password
  ```

  PostgreSQL maintenance and backups use `POSTGRES_ADMIN_*`. Nextcloud uses
  only `POSTGRES_*`. The two usernames must differ.
- Keep `BACKUP_REQUIRE_MAINTENANCE=1`. A backup then fails closed unless
  Nextcloud maintenance mode is active, preventing a database dump and live
  file tree from representing different moments. Set it to `0` only when an
  external filesystem/database snapshot mechanism supplies equivalent
  consistency.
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

## Optional/future Certbot override

The base `docker-compose.yml` has no Certbot service, ACME route, certificate
mounts, or container HTTPS port. TLS should normally terminate at an
independently managed host proxy or load balancer.

`docker-compose.certbot.yml` is an experimental/future override. Loading it adds
the certificate plumbing to Nginx and defines a Certbot service behind the
`certbot` profile. The Make targets load both Compose files explicitly and
recreate Nginx with that override before invoking the helper:

```sh
make certbot-issue
make certbot-renew
```

Do not use those commands as part of the base deployment, migration, or E2E
flow. Before evaluating them, independently rehearse the entire ACME staging,
issuance, HTTPS activation, renewal, failure, and Nginx reload lifecycle.
HTTP-01 must reach this optional Nginx on public port 80. For a direct VPS
trial, set `NGINX_PORT=80` and `NGINX_HTTPS_PORT=443`; the base example's
`NGINX_PORT=8080` is not sufficient unless a separately reviewed proxy or NAT
forwards the challenge path unchanged. The HTTPS template redirects clients to
the standard public port 443.
`CERTBOT_STAGING=1` is the safe default. The example pins
`CERTBOT_IMAGE=certbot/certbot:v4.0.0` instead of using `latest`; changing that
image is a separate reviewed upgrade. Keep `NGINX_ENABLE_HTTPS=false` until
valid certificate files exist, and enable HSTS only after real HTTPS and
renewal have been proven. `NGINX_HSTS_MAX_AGE=0` is the safe experimental
default; raise it only after that proof.

## Host Reverse Proxy

This repository includes an HTTP host-proxy example, but host TLS and
certificate automation are operator-owned and outside the current E2E flow.
Forward the host proxy to the stack's Nginx over loopback.

Use [nginx/host-reverse-proxy.conf.example](nginx/host-reverse-proxy.conf.example)
as the host Nginx template. It intentionally does not include HTTPS. Copy it to
the host Nginx configuration and replace `cloud.example.com`.

Example `.env` values for a loopback-only upstream:

```sh
NGINX_PORT=127.0.0.1:8080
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

After the independently managed TLS endpoint is working, update Nextcloud's
public URL settings:

```sh
NEXTCLOUD_OVERWRITE_PROTOCOL=https
NEXTCLOUD_OVERWRITE_CLI_URL=https://cloud.example.com
```

Then recreate Nextcloud so the environment-driven config is applied:

```sh
docker compose up -d nextcloud nginx
```

Do not run two certificate authorities or renewal mechanisms for the same
hostname.

## Run

```sh
docker compose up -d
```

Then open `http://localhost:${NGINX_PORT}` using the value configured in `.env`.

## Upgrade from PostgreSQL 18 and Nextcloud 30

Existing deployments must not change directly from the source versions to the
new defaults. PostgreSQL 16 cannot open a PostgreSQL 18 physical data directory,
and Nextcloud must be upgraded one major version at a time.

Follow
[the VPS upgrade runbook](docs/upgrade-vps-pg18-nc30-to-pg16-nc34.md)
to rehearse the logical database migration, preserve PostgreSQL 18 for
rollback, and upgrade Nextcloud through 30, 31, 32, 33, and 34.

Before deploying the version-aware code on an existing instance, keep the
source state explicit in its private `.env`:

```sh
NEXTCLOUD_MAJOR=30
POSTGRES_MAJOR=18
BACKUP_POSTGRES_MAJOR=18
POSTGRES_DATA_DIR=./postgres/volumes/data
POSTGRES_PGDATA=/var/lib/postgresql/18/docker
```

Also map the current PostgreSQL maintenance credential to
`POSTGRES_ADMIN_USER`/`POSTGRES_ADMIN_PASSWORD`, and map the effective
Nextcloud database login from its merged configuration to
`POSTGRES_USER`/`POSTGRES_PASSWORD`. Do this inside the private `.env` without
printing either password. The administrative and application usernames must
not be the same.

The final state after completing and validating the runbook is:

```sh
NEXTCLOUD_MAJOR=34
POSTGRES_MAJOR=16
BACKUP_POSTGRES_MAJOR=16
POSTGRES_DATA_DIR=./postgres/volumes/data-16
POSTGRES_PGDATA=/var/lib/postgresql/16/docker
```

## Backups

The `backups` service uses BorgBackup for deduplicated archives and `pg_dump`
for PostgreSQL database dumps. Borg repositories are initialized with an
encrypted repokey, and the backup entrypoint refuses an existing repository
that does not contain that encrypted key. Keep the repository and the
`BORG_PASSPHRASE` recovery material protected independently.

`BACKUP_POSTGRES_MAJOR` selects the backup image tag and is passed to its
Dockerfile as the `POSTGRES_MAJOR` build argument. It normally matches
`POSTGRES_MAJOR`, so `pg_dump` and `pg_restore` track the database server. The
PG18-to-PG16 migration is the deliberate exception: keep
`BACKUP_POSTGRES_MAJOR=18` while the server selector changes to
`POSTGRES_MAJOR=16`, load and finalize the reviewed PostgreSQL 18 plain SQL
with the PostgreSQL 18 client, and only then set
`BACKUP_POSTGRES_MAJOR=16` and rebuild the backup image. The backup service
connects with `POSTGRES_ADMIN_*`; the application continues to use the
restricted `POSTGRES_*` role.

`scripts/ensure-nextcloud-db-role.sh prepare|finalize` preserves the effective
database role and object ownership recorded in the restored Nextcloud
configuration. `prepare` validates or creates the restricted role before the
database restore. `finalize` sets its archived password through psql's
`\password` and enables `LOGIN` only after the database and file switch. This
helper captures base64-encoded credentials without printing them; the
cleartext exists transiently in process memory and is decoded only into the
private stdin pipe used by `\password`, not into argv, exported environment, or
a persistent SQL file. This role finalization is different from
`make restore-finalize`, which deletes retained pre-restore rollback copies.

The backup container attempts backups using `BACKUP_CRON` from `.env`.
With the safe default `BACKUP_REQUIRE_MAINTENANCE=1`, a cron attempt only
completes during a coordinated maintenance window. Schedule maintenance from
the host/orchestrator, or use a filesystem/database snapshot workflow; do not
disable the guard merely to silence a failed cron attempt.

Run a regular manual backup only after enabling maintenance mode and stopping
application writers:

```sh
docker compose exec -T -u www-data nextcloud php occ maintenance:mode --on
docker compose stop nginx nextcloud backups
make backup
```

`make backup` applies normal Borg retention and compaction. For a migration,
upgrade boundary, release checkpoint, or disaster-recovery recovery point, use
the capture helper below. `backup-checkpoint` creates a
`checkpoint-victoria-*` archive and skips
retention pruning. Later normal backups prune only `victoria-*`, so protected
checkpoints do not become accidental retention candidates. Capture the Borg
list before and after creation and require exactly one new checkpoint; sorting
and taking the last archive is ambiguous when timestamps, time zones, or
concurrent jobs differ:

```sh
capture_checkpoint_archive() (
  set -eu
  before_file="$(mktemp)"
  after_file="$(mktemp)"
  new_file="$(mktemp)"
  trap 'rm -f -- "$before_file" "$after_file" "$new_file"' 0 HUP INT TERM

  docker compose run --rm --no-deps backups bash -lc \
    'borg list --short "$BORG_REPO"' > "$before_file"
  make backup-checkpoint >&2
  docker compose run --rm --no-deps backups bash -lc \
    'borg list --short "$BORG_REPO"' > "$after_file"

  LC_ALL=C sort -u "$before_file" -o "$before_file"
  LC_ALL=C sort -u "$after_file" -o "$after_file"
  comm -13 "$before_file" "$after_file" > "$new_file"
  new_count="$(wc -l < "$new_file" | tr -d '[:space:]')"
  test "$new_count" = 1 || {
    printf 'Expected exactly one new Borg archive; found %s.\n' \
      "$new_count" >&2
    exit 1
  }
  checkpoint_archive="$(sed -n '1p' "$new_file")"
  printf '%s\n' "$checkpoint_archive" |
    grep -Eq '^checkpoint-victoria-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}(-[0-9]{1,9})?[+-][0-9]{4}$' || {
      printf 'Unexpected checkpoint archive name: %s\n' \
        "$checkpoint_archive" >&2
      exit 1
    }
  printf '%s\n' "$checkpoint_archive"
)

archive="$(capture_checkpoint_archive)"
docker compose run --rm -e ARCHIVE="$archive" backups bash -lc \
  'borg check --verify-data "$BORG_REPO::$ARCHIVE"'
printf 'Verified Borg archive: %s\n' "$archive"
```

After verification, copy the frozen repository to independent off-host
storage. A Borg archive is a logical object backed by repository metadata and
shared chunks; it is not a standalone file that can be copied by name.

List available Borg archives:

```sh
make borg-list
```

Create a standalone database dump under `backups/restore/`:

```sh
make backup-db
```

Treat the standalone dump and the fixed
`backups/restore/workspace` as sensitive. Restore targets reject symlinks,
create the workspace with mode `0700`, and clean it after a successful restore.
If a restore fails, preserve it only while collecting diagnostics and then run
`make clean-restore-workspace`.

## Reproducible Images

Compose gives custom images distinct major tags such as
`victoria-nextcloud:34`, `victoria-postgres:16`, and
`victoria-backups:pg16`. This prevents a build for one major from overwriting
another major's tag, but rebuilding the same major can still change its bytes.

At every migration checkpoint, either push uniquely named images to a registry
and record their immutable repository digests, or export the exact local images
and checksum the export. For the default project name and final majors:

```bash
set -eu
set -o pipefail
umask 077
mkdir -p backups/control-plane/images
image_archive="backups/control-plane/images/victoria-nc34-pg16.tar.gz"
image_ids="${image_archive}.ids"
image_checksum="${image_archive}.sha256"
archive_partial="${image_archive}.partial"
ids_partial="${image_ids}.partial"
checksum_partial="${image_checksum}.partial"
test ! -e "$image_archive"
test ! -e "$image_ids"
test ! -e "$image_checksum"
trap 'rm -f -- "$archive_partial" "$ids_partial" "$checksum_partial"' \
  0 HUP INT TERM

docker image save \
  victoria-nextcloud:34 \
  victoria-postgres:16 \
  victoria-backups:pg16 |
  gzip > "$archive_partial"
gzip -t "$archive_partial"
for image in \
  victoria-nextcloud:34 \
  victoria-postgres:16 \
  victoria-backups:pg16; do
  image_id="$(docker image inspect "$image" --format '{{.Id}}')"
  printf '%s %s\n' "$image" "$image_id"
done > "$ids_partial"

archive_hash="$(sha256sum "$archive_partial" | awk '{print $1}')"
ids_hash="$(sha256sum "$ids_partial" | awk '{print $1}')"
printf '%s  %s\n%s  %s\n' \
  "$archive_hash" "${image_archive##*/}" \
  "$ids_hash" "${image_ids##*/}" > "$checksum_partial"
mv "$ids_partial" "$image_ids"
mv "$archive_partial" "$image_archive"
mv "$checksum_partial" "$image_checksum"
trap - 0 HUP INT TERM

(
  cd backups/control-plane/images
  sha256sum -c victoria-nc34-pg16.tar.gz.sha256
)
```

Replace `victoria` with the configured Compose project name. Copy the archive,
ID manifest, and checksum off-host. On the isolated rehearsal host, verify the
checksum before loading, make the load pipeline fail on either side, and compare
the loaded IDs with the recorded IDs:

```bash
(
  set -eu
  set -o pipefail
  cd backups/control-plane/images
  sha256sum -c victoria-nc34-pg16.tar.gz.sha256
  gzip -dc victoria-nc34-pg16.tar.gz | docker image load
  while read -r image expected_id; do
    actual_id="$(docker image inspect "$image" --format '{{.Id}}')"
    test "$actual_id" = "$expected_id"
  done < victoria-nc34-pg16.tar.gz.ids
)
```

An ID manifest is verification inventory; the compressed image archive or an
immutable registry reference remains the recoverable artifact.

## Host Migration and Clean Disaster Recovery

For a planned host migration:

1. On the source host, block public traffic, enable maintenance mode, and stop
   every application or backup writer before creating the final backup:

   ```sh
   docker compose exec -T -u www-data nextcloud php occ maintenance:mode --on
   docker compose stop nginx nextcloud backups
   archive="$(capture_checkpoint_archive)"
   docker compose run --rm -e ARCHIVE="$archive" backups bash -lc \
     'borg check --verify-data "$BORG_REPO::$ARCHIVE"'
   ```

   Define `capture_checkpoint_archive` from the backup section in the current
   shell before running this block. Keep the source frozen until cutover so
   neither Nextcloud nor Borg prune/compact can modify the recovery set.

2. With the source `backups` service still stopped, copy the encrypted Borg
   repository to the new host. Keep ownership and extended attributes:

   ```sh
   rsync -Aax --numeric-ids backups/volumes/borgrepo/ user@new-host:/path/to/victoria/backups/volumes/borgrepo/
   ```

3. Recover the encrypted control-plane bundle through a secure channel. It
   must include the private `.env`, repository tag, rendered Compose
   configuration, image export or registry digests, and any independently
   managed TLS material. Keep `BORG_PASSPHRASE` available so the target can
   read the repository, but do not store the encrypted repository and a
   plaintext copy of its passphrase together.

4. Load the exact images or pull them by immutable digest. Configure a fresh
   PostgreSQL administrative role with `POSTGRES_ADMIN_*` and a different
   restricted application role with `POSTGRES_*`; the application values must
   match the effective role/password protected in the archived Nextcloud
   configuration. Set `BACKUP_POSTGRES_MAJOR` to the PostgreSQL client major
   recorded for the archive (normally the same value as `POSTGRES_MAJOR`). Use
   an empty, major-specific PostgreSQL data directory. Do not start Nextcloud
   and let it install a blank instance.

5. Start only the minimum services and verify the selected archive:

   ```sh
   docker compose up -d rsyslog postgres redis
   make borg-list
   archive=checkpoint-victoria-ARCHIVE-NAME
   docker compose run --rm -e ARCHIVE="$archive" backups bash -lc \
     'borg check --verify-data "$BORG_REPO::$ARCHIVE"'
   ```

6. Restore the database and Nextcloud tree from the same archive:

   ```sh
   make restore-full ARCHIVE="$archive" CONFIRM=YES
   ```

   `restore-full` supports a clean target with no existing Nextcloud HTML
   tree. It extracts into the private fixed workspace, stages files, prepares
   the role read from the archived configuration, restores the database with
   fatal-on-error single-transaction semantics, switches database/files,
   finalizes the restricted role, runs `FLUSHALL` because Redis is derived
   cache and lock state, runs repair/scan/data-fingerprint, and returns
   Nextcloud to maintenance mode.

7. Keep external traffic blocked. Temporarily leave maintenance mode only on
   the isolated administrative path and perform deep login, WebDAV, file,
   share, app, cron, log, and database checks:

   ```sh
   docker compose exec -T -u www-data nextcloud php occ maintenance:mode --off
   docker compose exec -T -u www-data nextcloud php occ status
   # Perform the instance-specific deep checks here.
   docker compose exec -T -u www-data nextcloud php occ maintenance:mode --on
   ```

8. On an existing target, `restore-full` retains the former database as
   `${POSTGRES_DB}_victoria_before_restore` and the former HTML tree as
   `html.victoria-before-restore`. If the restored state is rejected and both
   copies exist, return coherently to them with the offline rollback:

   ```sh
   make restore-rollback CONFIRM=YES
   ```

   `restore-rollback` first stops Nextcloud, Nginx, backups, and Redis and does
   not call `occ` before switching the retained database and HTML tree. It
   therefore remains usable when the rejected Nextcloud state cannot start.
   Its phase-aware prechecks also cover the narrow failure window where the
   database was switched but the staged HTML tree was not, or where the former
   HTML tree was moved aside before the staged tree became current. It returns
   to the former coherent pair and retains the rejected/staged pair for
   inspection. A truly clean DR target has no former HTML tree, so
   `restore-rollback` is unavailable there; reinitialize that disposable target
   and restore the Borg checkpoint again instead.

9. After the deep checks pass, delete retained local rollback copies only with
   explicit confirmation:

   ```sh
   make restore-finalize CONFIRM=YES
   ```

   This is irreversible for the local pre-restore copies and does not delete
   the Borg archive. It requires Nextcloud to remain in maintenance mode.

10. Complete the proxy or DNS cutover, start the complete stack, and reopen
    traffic:

   ```sh
   docker compose up -d
   docker compose exec -T -u www-data nextcloud php occ maintenance:mode --off
   ```

Do not migrate by copying live PostgreSQL volume files between hosts, and do not
copy a Borg repository while backup/prune/compact can write to it. Use the
frozen Borg archive and `restore-full` so the database dump and Nextcloud data
come from the same point in time. Redis is not part of the Borg recovery set;
it is deliberately flushed during restore and rebuilt by Nextcloud.

## Restore

Use full restore for normal recovery and clean DR. It restores the database and
Nextcloud files from one archive, handles the archived application role,
flushes Redis, leaves maintenance mode enabled, and retains rollback copies
when an earlier installed state exists.

```sh
make restore-full ARCHIVE=checkpoint-victoria-ARCHIVE-NAME CONFIRM=YES
```

After isolated deep checks, choose exactly one:

```sh
# Reject the restore and return to both retained pre-restore components.
make restore-rollback CONFIRM=YES

# Accept it and delete the retained local rollback components.
make restore-finalize CONFIRM=YES
```

Both commands require explicit confirmation. `restore-rollback` is deliberately
offline: it stops application writers before its database/HTML prechecks and
does not depend on a working `occ`. It can reject either a completed full
restore or the phase where the database has switched while HTML is still
staged/mid-swap. `restore-finalize` is irreversible for the retained local
copies and still requires a working Nextcloud state reporting maintenance mode.
`restore-rollback` applies to a full restore over an existing installation; it
cannot synthesize a missing pre-restore HTML tree on a clean DR target.

Database-only and data-only restores are expert partial-recovery operations.
They retain only the component they replace and therefore cannot use the
combined `restore-rollback` target. If either partial restore must be rejected,
keep all writers stopped and use a separately reviewed, component-specific
manual swap; do not run `restore-finalize` first. Database-only restore can also
fail on a clean cluster if object-owner roles from the dump have not been
prepared:

```sh
make restore-db ARCHIVE=checkpoint-victoria-ARCHIVE-NAME CONFIRM=YES
```

Data-only expert restore:

```sh
make restore-data ARCHIVE=checkpoint-victoria-ARCHIVE-NAME CONFIRM=YES
```

Data-only restore can leave files and database records out of sync. Prefer
`restore-full` unless there is a reviewed recovery reason. `restore-db`,
`restore-data`, `restore-full`, and `restore-rollback` flush Redis and return
Nextcloud to maintenance mode before handoff.

The Makefile's `COMPOSE` command string cannot be safely tokenized by the role
helper without `eval`, so the helper never parses it. Prefer Docker Compose's
standard `COMPOSE_FILE` and `COMPOSE_PROJECT_NAME` environment variables, which
both Make and the helper inherit. If `COMPOSE` is customized at all, provide all
three explicit Make variables so the helper fails closed instead of guessing
which context changed:

```sh
make \
  COMPOSE='docker compose -f deploy.yml --env-file prod.env -p victoria-prod' \
  ROLE_COMPOSE_FILE=deploy.yml \
  ROLE_COMPOSE_ENV_FILE=prod.env \
  ROLE_COMPOSE_PROJECT_NAME=victoria-prod \
  restore-full ARCHIVE="$archive" CONFIRM=YES
```

The explicit role-helper interface supports one Compose file, one environment
file, and one project name and constructs an argument array without `eval`.
For multiple Compose files, use the standard `COMPOSE_FILE` environment
variable rather than embedding the file list only in `COMPOSE`. Alternative
Compose binaries or shell wrappers are not represented by this helper.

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

Test the complete PostgreSQL 18 / Nextcloud 30 to PostgreSQL 16 /
Nextcloud 34 path, including the logical restore, rollback rehearsal, sequential
Nextcloud upgrades, and final backup/restore:

```sh
make test-upgrade-path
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
- `KEEP_UPGRADE_E2E_WORKDIR=1`: keep the upgrade test workspace.
- `UPGRADE_E2E_VERBOSE=1`: show upgrade build details.
- `UPGRADE_E2E_TIMEOUT=1200`: adjust upgrade readiness timeouts.
- `UPGRADE_E2E_NGINX_PORT=18082`: force the upgrade test HTTP port.

## CI

The repository includes equivalent GitHub Actions and Gitea Actions workflows:

- `.github/workflows/e2e.yml`
- `.gitea/workflows/e2e.yml`

Both run `make test-project` followed by `make test-upgrade-path` on pushes to
`main`, pull requests to `main`, tags matching `v*`, and manual workflow
dispatch.

Both CI definitions are configured to exercise manual Borg backups,
cron-created backups, PostgreSQL dump restore, Nextcloud data restore,
restore rollback/finalization, clean-target DR, and the sequential migration
path. Configuration alone is not a passing result: a release is accepted only
after its own local and remote runs complete successfully.

CI runners must provide Docker and Docker Compose. Use a dedicated development
or CI runner, not a production deployment host.

## Current State

- Maturity: beta.
- Disposable E2E scenarios exist for clean installation, backup/restore,
  clean-target DR, PostgreSQL migration, rollback, and sequential Nextcloud
  upgrades. The result of the current change is intentionally not asserted in
  this document.
