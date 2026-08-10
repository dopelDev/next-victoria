# Supported-version policy

Victoria uses exact image pins and validates them as one tested stack. A version
is not accepted merely because an image can be pulled: its upstream support
window, compatibility, build, runtime health, backup, restore, and rollback must
all be checked together.

Last upstream review: **2026-08-09**.

## Current supported stack

| Component | Exact pin | Support position at review |
| --- | --- | --- |
| Nextcloud | `nextcloud:34.0.2-apache` | Major 34 maintained through June 2027 |
| PostgreSQL runtime | `postgres:18.4-bookworm` | Major 18 supported through November 2030 |
| PostgreSQL backup client | `postgres:18.4-bookworm` | Must stay on the runtime major |
| Redis | `redis:7.4.10-bookworm` | Redis 7.4 supported through December 2029 |
| Compose Nginx | `nginx:1.30.4-trixie` | Stable branch/current patch at review |
| Rsyslog base | `debian:13.6-slim` | Debian 13 stable point release at review |

Authoritative references:

- [Nextcloud maintenance and release schedule](https://github.com/nextcloud/server/wiki/Maintenance-and-Release-Schedule)
- [Nextcloud system requirements](https://docs.nextcloud.com/server/stable/admin_manual/installation/system_requirements.html)
- [PostgreSQL versioning policy](https://www.postgresql.org/support/versioning/)
- [Redis version management](https://redis.io/docs/latest/operate/oss_and_stack/install/version-mgmt/)
- [Nginx download and release branches](https://nginx.org/en/download.html)
- [Debian releases](https://www.debian.org/releases/)

Nginx does not advertise an LTS promise equivalent to PostgreSQL's fixed
five-year major policy. Recheck the official stable branch and security notices
instead of inferring a support end date. Recheck Debian security/LTS status when
changing the base point release.

## Pinning rules

- Use full immutable-looking version tags with exact patch numbers; do not use
  `latest`, floating majors, or floating distro-only application tags.
- Record the image digest resolved by CI/build logs when preparing a release.
  Tags are the repository contract; a digest record improves auditability.
- Keep PostgreSQL runtime and `pg_dump`/`pg_restore` on the same major. This
  repository currently pins them to the same patch as well.
- Change all encoded version expectations atomically.
- Recheck upstream support immediately before a release tag, even if the table
  above was reviewed recently.
- A newer release is not automatically a safer production target. It must pass
  this repository's compatibility and recovery gates.

## Files changed by a version bump

Review every location below; a bump is incomplete if code, validation, tests,
and documentation disagree:

- `nextcloud/Dockerfile`
- `postgres/Dockerfile`
- `backups/Dockerfile`
- `rsyslog/Dockerfile`
- `docker-compose.yml`
- `scripts/preflight.sh`
- the `EXPECTED_*` constants in `scripts/test-project.sh`
- the current-version table in this document
- deployment/release notes when configuration or migration steps change

Do not update unrelated components merely to make all numbers look similar.
Each component needs its own support and compatibility reason.

## Data migration rules

### Nextcloud

For retained data, follow Nextcloud's supported sequential major-upgrade path
and read the administrator upgrade notes for every intermediate major. Do not
restore an old database/data archive straight into a much newer major merely
because the container starts.

### PostgreSQL

Never reuse a physical PostgreSQL data directory with a different major. Use a
validated logical dump/restore, `pg_upgrade`, or another PostgreSQL-supported
method. Validate extensions, collation/locale, roles, ownership, and restore
logs before cutover.

### Victoria v0.13 exception

The active VPS instance is a development deployment whose application data was
declared disposable. The v0.13 migration therefore performs a guarded wipe and
fresh initialization instead of an in-place Nextcloud/PostgreSQL data upgrade.
Host Nginx/TLS state and repository backup assets remain preserved.

## Required acceptance gates

For each proposed bump:

1. Confirm upstream support windows and release notes from primary sources.
2. Check Nextcloud, PHP, PostgreSQL, Redis, and base-distribution compatibility.
3. Update exact pins and all validation/test expectations together.
4. Run secret-safe Compose rendering and preflight.
5. Run Bash syntax checks, ShellCheck, and `make test-make`.
6. Pull/build refreshed base images.
7. Run `make test-project` through the complete disposable stack.
8. Require successful manual and scheduled Borg backups.
9. Require database and file restore, rollback, a second restore, finalize, and
   cleanup checks.
10. Publish a release candidate and validate its exact CI result.
11. Run the manual VPS placement/health/backup acceptance checks.
12. Obtain explicit approval before creating or pushing the final tag.

## Protected deployment invariants

Version work must not regress these operational contracts:

- The `rsyslog` service retains Docker `json-file` rotation with a 10 MiB file
  limit and three files.
- The host reverse proxy contract remains `127.0.0.1:8083` for
  `victoria.dopeldev.sbs`.
- Compose publishes only its HTTP Nginx endpoint on loopback.
- TLS, Certbot, certificates, and ACME remain owned by the VPS host rather than
  this repository runtime.
- PostgreSQL uses separate administrator and non-superuser application roles.
- PostgreSQL does not log statements containing initialization credentials.
- Borg repositories, restore workspaces, and exports survive the guarded
  development wipe.

`scripts/preflight.sh` protects exact pins, H1/H2 placement, the absence of
runtime TLS/Certbot, required environment values, and distinct role/password
inputs. `make test-make` checks wipe preservation and destructive guards. The
full E2E verifies runtime role privileges, PostgreSQL logging behavior, port
exposure, backup/restore behavior, and cleanup. These controls are complementary
and must all pass for a release.
