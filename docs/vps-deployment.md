# VPS deployment runbook for the v0.13 line

This is a manual, backup-first runbook for the Victoria development VPS. It is
not a host automation script. Repository development and validation happen in a
separate environment; no agent working on this repository has or requires VPS
access.

Replace `v0.13-rc1` below only with a tag that actually exists and whose CI run
has completed successfully. Promote to `v0.13` only after the candidate is also
accepted on the VPS.

## Scope and invariants

The starting repository state on the VPS is expected to be:

```text
Commit: b6b0a497dff12f3ffd1ab9ae61fa8e7f23f68005
Tag:    v0.11
Path:   ~/docker/victoria
```

The two live hotfixes that must remain recoverable are:

1. `rsyslog` uses Docker `json-file` rotation with `max-size: 10m` and
   `max-file: 3`.
2. The host-proxy placement uses upstream `127.0.0.1:8083` and hostname
   `victoria.dopeldev.sbs`.

Both invariants are already protected in the supported-stack tree and checked
by `make preflight`. Preserve the VPS diff anyway so the exact `v0.11` state can
be restored independently.

Application data on this VPS is explicitly disposable, so this migration uses
a clean installation. The following are **not** disposable and must be kept:

- the current and replacement `.env` files;
- the Git safety branch containing the two hotfixes;
- `backups/volumes/borgrepo/`, `backups/restore/`, and `backups/exports/`;
- the live host Nginx configuration, normally under `/etc/nginx/`;
- `/etc/letsencrypt/` and `/var/lib/letsencrypt/`, if used by the host;
- any other host TLS private keys, account credentials, or renewal state.

Do not issue, renew, delete, or reconfigure certificates as part of this
repository migration.

## Frozen host placement

The required boundary is:

```text
Internet -> VPS Nginx (80/443 and TLS) -> http://127.0.0.1:8083 -> Compose Nginx
Hostname: victoria.dopeldev.sbs
```

The live output of `sudo nginx -T` is the source of truth. Do not copy
`nginx/host-reverse-proxy.conf.example` over the host: that repository file is a
historical example with frozen placement lines, not a certificate-management
source.

The Compose project must publish only `127.0.0.1:8083:80`. It must not publish
443 or contain Certbot/ACME services.

## Phase 1: inventory and create recovery points

Run these checks manually on the VPS from `~/docker/victoria`:

```sh
git rev-parse HEAD
git describe --tags --always
git status --short
git diff -- docker-compose.yml nginx/host-reverse-proxy.conf.example
docker compose --env-file .env ps
```

The first command should report the expected `v0.11` commit. Stop if the diff
contains changes other than the two known hotfixes, or if `git status --short`
shows any other modified, staged, or untracked path.

Create a local Git recovery branch and commit the hotfix files using the
repository's canonical multiline commit format:

```sh
git switch -c vps/pre-v0.13-v0.11
git add docker-compose.yml nginx/host-reverse-proxy.conf.example
git commit
git log -1 --stat
```

Do not add `.env`, certificates, private keys, Borg credentials, or backup data
to Git.

Create protected copies outside the working tree. Use host-appropriate backup
storage and restrictive permissions. At minimum, preserve:

```text
~/docker/victoria/.env
~/docker/victoria/backups/volumes/borgrepo/
~/docker/victoria/backups/restore/
~/docker/victoria/backups/exports/
/etc/nginx/
/etc/letsencrypt/
/var/lib/letsencrypt/
```

Capture the effective host configuration without changing it:

```sh
sudo nginx -T
sudo nginx -t
```

Treat the `nginx -T` output as potentially sensitive configuration. Do not paste
it into public issues, CI logs, or other uncontrolled storage.

For a final application snapshot, even though current data is disposable:

```sh
docker compose exec -u www-data nextcloud php occ maintenance:mode --on
make backup
make backup-list
make backup-status
```

Record the new archive name. If the cutover is aborted, disable maintenance
mode before returning the old stack to users. Confirm the selected snapshot with
`make backup-info ARCHIVE=<name>` before making destructive changes.

## Phase 2: verify the release before selecting it

Fetch metadata and confirm the candidate exists:

```sh
git fetch --tags
git show --no-patch --decorate v0.13-rc1
```

Check the CI result associated with that exact tag. Do not deploy a tag name
that has not been created, and do not substitute a moving branch for a release
candidate during this controlled cutover.

Stop the old Compose stack before changing the checked-out tree:

```sh
docker compose --env-file .env down --remove-orphans
git switch --detach v0.13-rc1
```

The Git safety branch and external host backups remain the rollback point.

## Phase 3: create the v0.13 environment

Keep the old `.env` backup outside the repository and build a new `.env` from
the release example. Do not blindly reuse the `v0.11` file because the
PostgreSQL role model and versioned `PGDATA` layout changed.

After confirming the protected external copy of the old file, create the new
one from the checked-out candidate and edit every setting before validation:

```sh
cp .env.example .env
chmod 0600 .env
```

Required v0.13 values include:

```sh
NGINX_BIND_ADDRESS=127.0.0.1
NGINX_PORT=8083
NEXTCLOUD_HOSTNAME=victoria.dopeldev.sbs
NEXTCLOUD_TRUSTED_DOMAINS=victoria.dopeldev.sbs
NEXTCLOUD_OVERWRITE_PROTOCOL=https
NEXTCLOUD_OVERWRITE_HOST=victoria.dopeldev.sbs
NEXTCLOUD_OVERWRITE_CLI_URL=https://victoria.dopeldev.sbs
POSTGRES_PGDATA=/var/lib/postgresql/18/docker
POSTGRES_ADMIN_DB=postgres
POSTGRES_ADMIN_USER=victoria_admin
POSTGRES_ADMIN_PASSWORD=change-me-new-admin-secret
POSTGRES_APP_USER=nextcloud
POSTGRES_APP_PASSWORD=change-me-different-app-secret
BORG_REPO=/borgrepo
BORG_PASSPHRASE=change-me-reuse-existing-borg-secret
BORG_KEEP_WITHIN=1d
BORG_MAX_ARCHIVES=64
```

Every `change-me` value above is intentionally rejected by `make preflight` and
must be replaced. Admin and app database roles/passwords must be different.
Preserve the exact old Borg passphrase if the existing repository must remain
readable. `BORG_KEEP_WITHIN` protects every recent intra-day snapshot, while
`BORG_MAX_ARCHIVES` is the hard archive-count ceiling if the schedule enters a
loop. The ceiling can discard older history once reached, so monitor it and size
it above the required rollback window. It is not a byte quota: configure the Borg
bind mount on a dedicated filesystem or with a VPS storage quota when a strict
maximum is required. `make backup-status` reports active/idle state, repository
usage, filesystem capacity, Borg totals, and warns when the count reaches the
ceiling.

Validate before deleting application data:

```sh
make config
make preflight
```

Also inspect the real Docker network allocation. Confirm that
`NEXTCLOUD_TRUSTED_PROXIES` includes the Compose Nginx source subnet and is not
broader than required.

## Phase 4: clean installation and startup

The guarded wipe removes only allowlisted development data. It preserves Git,
`.env`, repository Nginx files, Borg, restore workspaces, and exports:

```sh
make dev-wipe CONFIRM=WIPE-VICTORIA-DEV
```

If container ownership causes the script to refuse deletion, review the first
blocked path and the fixed allowlist before rerunning that same audited command
with the minimum required host privileges. Do not replace it with a broad
recursive delete.

Build and start the fresh stack:

```sh
make prepare
make build-refresh
make up
make ps
make versions
```

Seven services should be running and healthy: `nginx`, `nextcloud`,
`nextcloud-cron`, `postgres`, `redis`, `rsyslog`, and `backups`.

## Phase 5: acceptance checks

### Repository stack

```sh
docker compose --env-file .env port nginx 80
curl --fail --silent --show-error http://127.0.0.1:8083/status.php
docker compose exec -u www-data nextcloud php occ status
docker compose exec -T postgres postgres --version
docker compose exec -T backups psql --version
docker compose exec -T redis redis-server --version
docker compose exec -T nginx nginx -v
docker compose exec -u www-data nextcloud php occ config:app:get core backgroundjobs_mode
make nextcloud-config-check
make backup
make backup-list
make backup-status
```

Acceptance criteria:

- `docker compose port nginx 80` resolves only to `127.0.0.1:8083`;
- Nextcloud reports installed, maintenance off, and no database upgrade needed;
- background-job mode is `cron`;
- configured pins and the running component binaries report the expected
  supported versions;
- a new Borg archive can be created and listed;
- Borg archive count remains below `BORG_MAX_ARCHIVES` and repository/filesystem
  usage is acceptable;
- no service other than the Compose Nginx publishes a host port.

### VPS host boundary

Without changing the host files or certificates:

```sh
sudo nginx -t
curl --fail --silent --show-error https://victoria.dopeldev.sbs/status.php
```

No host Nginx reload is required when its configuration was not changed. Do not
run certificate issuance merely because the Compose application was replaced.

Redis should also be given the recommended host setting
`vm.overcommit_memory=1`. Inspect the current value with the host administrator;
this is a VPS operating-system concern and is not applied by this repository.

Observe logs and health through at least one scheduled backup interval before
accepting the candidate.

## Rollback before promotion

Because the v0.13 application data is disposable, rollback is a clean return to
the committed `v0.11` safety branch:

1. Stop v0.13 with `make down`.
2. While still on v0.13, run the guarded development wipe with its exact
   confirmation token.
3. Switch to `vps/pre-v0.13-v0.11`.
4. Restore the protected v0.11 `.env`.
5. Run the v0.11 commands `make build`, `make up`, and `make ps`, then validate
   its loopback endpoint using the recorded v0.11 operating procedure.
6. Disable Nextcloud maintenance mode if it was left enabled.

The host `/etc/nginx`, TLS certificates, renewal state, and credentials are not
changed at any point in this rollback.

Do not restore an old Nextcloud Borg archive directly into Nextcloud 34 when it
would skip unsupported major versions. If old data later becomes important,
restore it with its matching application version and follow Nextcloud's
sequential major-upgrade process.

## Promotion to v0.13

Create and publish the final `v0.13` tag from the controlled development release
workflow, never from the VPS. The VPS may fetch and select that already-published
tag only after all of the following are true:

- repository static validation and full disposable E2E pass on the release
  commit;
- the `v0.13-rc1` CI run passes;
- VPS loopback and public HTTPS acceptance checks pass;
- a manual backup is readable/listable;
- the scheduled backup interval completes;
- the safety branch and host/TLS backups are still available.

Tag creation and pushing are separate Git operations and require explicit human
approval.
