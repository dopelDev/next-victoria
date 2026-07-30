# VPS upgrade: PostgreSQL 18 / Nextcloud 30 to PostgreSQL 16 / Nextcloud 34

This runbook upgrades an existing Victoria deployment without reusing an
incompatible PostgreSQL data directory and without skipping Nextcloud major
versions.

Final state:

- PostgreSQL 16 on `/var/lib/postgresql/16/docker`
- PostgreSQL 16 in a host bind directory separate from PostgreSQL 18
- Nextcloud 34 Apache
- PostgreSQL 16 client tools in the `backups` service
- separate PostgreSQL administrative and restricted Nextcloud application roles
- the original PostgreSQL 18 data directory retained temporarily as one part of
  a coherent rollback set

PostgreSQL does not guarantee that a logical dump from a newer major version
will restore into an older one. A successful restore rehearsal using a recent
copy of the real database is therefore a mandatory go/no-go gate. Synthetic CI
tests complement that rehearsal; they do not replace it.

## Safety rules

- Do not point PostgreSQL 16 at `/var/lib/postgresql/18/docker`.
- Do not copy PostgreSQL 18 physical database files into the PostgreSQL 16
  directory.
- Do not use `pg_upgrade` for PostgreSQL 18 to 16; it only supports upgrades to
  newer major versions.
- Do not skip a Nextcloud major version.
- Do not reopen public traffic between migration stages.
- Do not delete the PostgreSQL 18 directory during the change window.
- Stop at the first restore, schema, integrity, application, or log error.
- Keep database, Nextcloud files, configuration, custom apps, and themes from
  the same backup point.
- Keep an encrypted off-host copy of `.env`, the rendered Compose
  configuration, the repository tag, and any operator-managed certificate
  material. Also keep recoverable exact images: an exported image bundle plus
  checksum, or images published under immutable registry digests. Image IDs in
  a text file are inventory, not recoverable artifacts. Borg archives created
  by this repository contain the database dump and Nextcloud volume, not that
  control-plane material.
- If object or external storage is in use, include its provider-consistent
  snapshot in every checkpoint and rehearse restoring it with the matching
  database.
- Redis contains derived cache and lock state, is not included in Borg, and
  must be flushed whenever a database/files checkpoint is restored or rolled
  back.
- The base Compose file contains no Certbot service, certificate mounts, ACME
  route, or HTTPS port. The separate `docker-compose.certbot.yml` override and
  its Make targets are experimental/future integration points. They are outside
  this migration and its E2E acceptance; do not load that override or add
  certificate issuance or renewal to the change window.

After any process writes to PostgreSQL 16, including an administrative WebDAV
test, the retained PostgreSQL 18 cluster becomes stale. Returning to it loses
those later writes unless they are migrated back. The PostgreSQL 18 directory
alone is never a complete rollback: it must be paired with the matching
Nextcloud tree, configuration, apps, themes, and external/object storage.

## 1. Rehearse the repository path

Run both disposable E2E suites on a development or CI host:

```sh
make test-project
make test-upgrade-path
```

The first suite is intended to exercise a clean PostgreSQL 16 / Nextcloud 34
installation, Borg backup/restore, clean-target DR, Redis reset, and restore
rollback/finalization. The second is intended to exercise PostgreSQL 18 /
Nextcloud 30, logical database migration, rollback rehearsal, sequential
Nextcloud upgrades, and final data validation. Do not treat this description as
a passing result; both current runs must finish successfully before release.

Do not run these tests on the production VPS. They build several historical
Nextcloud images and intentionally create and destroy a disposable Compose
project.

## 2. Inventory the production instance

Run these commands before scheduling downtime and save their output outside the
VPS:

```sh
make versions
docker compose exec -T -u www-data nextcloud php occ status
docker compose exec -T -u www-data nextcloud php occ app:list
docker compose exec -T -u www-data nextcloud php occ integrity:check-core
docker compose exec -T -u www-data nextcloud php occ config:system:get dbuser
docker compose exec -T postgres sh -lc \
  'printf "database_admin=%s\n" "$POSTGRES_USER"'
docker compose exec -T postgres sh -lc \
  'psql --username="$POSTGRES_USER" --dbname="$POSTGRES_DB" \
  --command="SHOW server_version; SHOW data_directory; SHOW server_encoding; SHOW lc_collate; SHOW lc_ctype;"'
docker compose exec -T postgres sh -lc \
  'psql --username="$POSTGRES_USER" --dbname="$POSTGRES_DB" \
  --command="SELECT datname, pg_encoding_to_char(encoding) AS encoding, \
  datcollate, datctype, datlocprovider, datcollversion \
  FROM pg_database WHERE datname = current_database();"'
docker compose exec -T postgres sh -lc \
  'psql --username="$POSTGRES_USER" --dbname="$POSTGRES_DB" \
  --command="SELECT extname, extversion FROM pg_extension ORDER BY extname;"'
docker compose exec -T postgres sh -lc \
  'psql --username="$POSTGRES_USER" --dbname="$POSTGRES_DB" \
  --command="SELECT pg_size_pretty(pg_database_size(current_database()));"'
df -h .
```

Verify that the running server's `data_directory`, its `PG_VERSION`, the
container's `PGDATA`, and the host mount all describe the same PostgreSQL 18
cluster:

```sh
docker compose exec -T postgres sh -lc '
  data_dir="$(psql --tuples-only --no-align \
    --username="$POSTGRES_USER" --dbname="$POSTGRES_DB" \
    --command="SHOW data_directory")"
  printf "PGDATA=%s\ndata_directory=%s\nPG_VERSION=%s\n" \
    "$PGDATA" "$data_dir" "$(cat "$data_dir/PG_VERSION")"
  test "$data_dir" = "$PGDATA"
  test "$(cat "$data_dir/PG_VERSION")" = "18"
'
docker inspect "$(docker compose ps -q postgres)" \
  --format '{{json .Mounts}}'
```

Map the reported container directory back to its exact host path. Stop and
adapt the migration in an isolated rehearsal if it is not
`/var/lib/postgresql/18/docker` under the Compose mount used by this
repository. Never change `POSTGRES_PGDATA` merely to make this check pass.

Also record:

- the exact error shown in the Nextcloud log;
- the current PostgreSQL administrative username and the effective Nextcloud
  application username, without printing either password;
- the configured database table prefix;
- counts for critical tables such as users and file cache;
- all non-shipped apps and their Nextcloud 31–34 compatibility;
- encryption, LDAP, object storage, external storage, Talk, Calendar, Contacts,
  and other features used by the instance;
- provider snapshots and restore steps for any object or external storage;
- the expected duration of the rehearsal.

If `setupchecks` exists in the installed Nextcloud release, capture its output:

```sh
docker compose exec -T -u www-data nextcloud php occ list | grep setupchecks
docker compose exec -T -u www-data nextcloud php occ setupchecks
```

### Go/no-go gate

Proceed only when:

- `installed` is true and `needsDbUpgrade` is false;
- the current log error is understood;
- core integrity is clean;
- critical apps have a supported upgrade path;
- there is enough free space for PostgreSQL 18, PostgreSQL 16, logical dumps,
  and at least one full backup;
- a full backup can be read and restored.
- the exact PostgreSQL 18 host and container data paths are proven;
- the administrative and application database roles are different, their
  credentials are available in the encrypted control-plane material, and the
  application role has no administrative attributes;
- control-plane material and external data are covered by the rollback set.

## 3. Prepare the version-aware code without recreating services

Check out the reviewed repository tag on the VPS, but do not run `up`,
`restart`, or recreate any service yet. Add these proven source-state values to
the private `.env`:

```dotenv
NEXTCLOUD_MAJOR=30
POSTGRES_MAJOR=18
BACKUP_POSTGRES_MAJOR=18
POSTGRES_DATA_DIR=./postgres/volumes/data
POSTGRES_PGDATA=/var/lib/postgresql/18/docker
BACKUP_REQUIRE_MAINTENANCE=1
```

The current database credentials must also be mapped to the new separated
names:

```dotenv
# Existing PostgreSQL maintenance/superuser credential:
POSTGRES_ADMIN_USER=the_existing_admin_role
POSTGRES_ADMIN_PASSWORD=the_existing_admin_password
# Effective restricted role/password from the merged Nextcloud configuration:
POSTGRES_USER=the_nextcloud_application_role
POSTGRES_PASSWORD=the_nextcloud_application_password
```

Replace these descriptive values only inside `.env`, set its mode to `0600`,
and never print the passwords. The two usernames must differ. If the existing
Nextcloud installation still uses the administrative role, stop and rehearse a
separate least-privilege role migration before continuing.

The Compose file scopes these values per service. Nextcloud receives the
restricted `POSTGRES_*` pair. Inside the `postgres` and `backups` containers,
the administrative `POSTGRES_ADMIN_*` pair is intentionally mapped to the
standard `POSTGRES_USER`/`POSTGRES_PASSWORD` names expected by PostgreSQL
tools. Therefore the container-local commands below use `$POSTGRES_USER`
without granting the application role administrative access.

Render and review only the non-secret paths needed for this gate:

```sh
docker compose config --quiet
docker compose config --images
grep -E \
  '^(POSTGRES_MAJOR|BACKUP_POSTGRES_MAJOR|POSTGRES_DATA_DIR|POSTGRES_PGDATA|POSTGRES_ADMIN_USER|POSTGRES_USER)=' \
  .env
grep -n 'POSTGRES_DATA_DIR\\|POSTGRES_PGDATA' docker-compose.yml
```

Do not print or store the full rendered Compose configuration in terminal logs;
it contains interpolated secrets. Put the full rendering only inside the
encrypted control-plane bundle created during the frozen backup window.

The rendered PostgreSQL bind mount and `PGDATA` must point to the running
PostgreSQL 18 cluster verified above. Build the source-state images:

```sh
NEXTCLOUD_MAJOR=30 docker compose build --pull \
  --build-arg NEXTCLOUD_MAJOR=30 nextcloud
POSTGRES_MAJOR=18 docker compose build --pull \
  --build-arg POSTGRES_MAJOR=18 postgres
BACKUP_POSTGRES_MAJOR=18 docker compose build --pull \
  --build-arg POSTGRES_MAJOR=18 backups
```

Building does not change the running containers. Do not recreate them before
the protected change window: the floating `nextcloud:30-apache` tag can contain
a newer maintenance release whose entrypoint performs an automatic database
upgrade. Compose keeps different custom tags for each major, but rebuilding the
same major can still replace its bytes.

Record the running and newly built image identities, then make the images
recoverable. Either push unique release/checkpoint tags and record their
immutable registry digests, or tag the exact local IDs, export them with
`docker image save`, checksum the export, copy it off-host, and rehearse
`sha256sum -c` plus `docker load`. For example, with the default project name
after building the source state:

```bash
docker compose images
docker image inspect \
  "$(docker compose images -q nextcloud)" \
  "$(docker compose images -q postgres)" \
  "$(docker compose images -q backups)" \
  --format '{{.Id}} {{join .RepoDigests ", "}}'
set -eu
set -o pipefail
umask 077
mkdir -p backups/control-plane/images
image_archive="backups/control-plane/images/victoria-nc30-pg18.tar.gz"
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
  victoria-nextcloud:30 \
  victoria-postgres:18 \
  victoria-backups:pg18 |
  gzip > "$archive_partial"
gzip -t "$archive_partial"
for image in \
  victoria-nextcloud:30 \
  victoria-postgres:18 \
  victoria-backups:pg18; do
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
  sha256sum -c victoria-nc30-pg18.tar.gz.sha256
)
```

Replace `victoria` with the configured Compose project name. Separately tag and
export the exact images used by the currently running pre-change containers if
they differ from the newly built source-state images. A recorded local image ID
cannot be recovered after Docker storage is lost unless its image bytes were
also exported or published. Copy the archive, ID manifest, and checksum to the
isolated rehearsal host, then verify and load them there:

```bash
(
  set -eu
  set -o pipefail
  cd backups/control-plane/images
  sha256sum -c victoria-nc30-pg18.tar.gz.sha256
  gzip -dc victoria-nc30-pg18.tar.gz | docker image load
  while read -r image expected_id; do
    actual_id="$(docker image inspect "$image" --format '{{.Id}}')"
    test "$actual_id" = "$expected_id"
  done < victoria-nc30-pg18.tar.gz.ids
)
```

The `.sha256` manifest is renamed last, so its presence denotes a completed
atomic-per-file export rather than a truncated pipeline result.

## 4. Rehearse with a copy of the real data

Before the production window:

1. Copy a recent full Borg archive and database dump to an isolated host.
2. Restore the PostgreSQL 18 dump into a disposable PostgreSQL 16 cluster using
   the same images and commands planned for production.
3. Restore the matching Nextcloud files.
4. Start Nextcloud 30 against PostgreSQL 16.
5. Run the complete 30 to 34 sequence.
6. Compare table counts, users, file metadata, checksums, apps, logs, and the
   critical user flows.
7. Record the downtime required.

PostgreSQL 18 tools must create the source dump. Restore must stop at the first
error. Any SQL compatibility adjustment must be explicit, reviewed, and
retested from a fresh target database.

This rehearsal must succeed with zero ignored restore errors before production
is approved.

## 5. Begin the production change window

Notify users and block public traffic at the outer proxy or firewall. Then put
Nextcloud into maintenance mode and stop all application writers:

```sh
docker compose exec -T -u www-data nextcloud php occ maintenance:mode --on
docker compose stop nginx nextcloud backups
```

Keep PostgreSQL running and create a pre-change Borg backup:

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

prechange_archive="$(capture_checkpoint_archive)"
docker compose run --rm -e ARCHIVE="$prechange_archive" backups bash -lc \
  'borg check --verify-data "$BORG_REPO::$ARCHIVE"'
```

The helper records the Borg archive set before and after the operation and
refuses zero or multiple additions. It must remain defined in the current
operator shell for the later checkpoint commands; redefine it from this block
after reconnecting. `backup-checkpoint` uses the protected
`checkpoint-victoria-*` prefix. Normal retention pruning matches only
`victoria-*` and cannot select these checkpoints.

Copy the frozen Borg repository, not an imagined standalone archive file, to
independent off-host storage. A Borg archive depends on repository metadata and
shared chunks. Confirm that the off-host copy can list and verify
`$prechange_archive`. Keep the exported exact pre-change images available.

Now recreate the prepared source-state services while traffic remains blocked:

```sh
docker compose up -d --force-recreate rsyslog postgres redis nextcloud
docker compose exec -T postgres sh -lc \
  'pg_isready --username="$POSTGRES_USER" --dbname="$POSTGRES_DB"'
docker compose exec -T -u www-data nextcloud php occ status
make versions
```

This may update Nextcloud within major 30. Wait for any automatic upgrade to
finish. The reported majors must be Nextcloud 30, PostgreSQL server 18, and
backup client 18; `needsDbUpgrade` must be false. If this source-state
recreation fails, stop and restore the pre-change checkpoint and previous
images.

Create the final coherent source backup only after that validation:

```sh
docker compose exec -T -u www-data nextcloud php occ maintenance:mode --on
docker compose stop nginx nextcloud backups
source_archive="$(capture_checkpoint_archive)"
docker compose run --rm -e ARCHIVE="$source_archive" backups bash -lc \
  'borg check --verify-data "$BORG_REPO::$ARCHIVE"'
```

Update the frozen off-host Borg repository and verify `$source_archive` there.
Also create an authenticated encrypted control-plane bundle containing `.env`,
the full rendered Compose configuration, the repository tag, the image
exports/checksums or immutable registry digests, and any operator-managed
certificate material. Create it with `umask 077`, avoid a plaintext temporary
bundle, store it off-host, and never commit it. Keep the Borg passphrase
recovery material protected separately from the repository copy.

After the authenticated encrypted bundle exists, hash the ciphertext and, when
using local exports, the image bundles rather than any discarded plaintext
staging file. Using the actual bundle filename:

```sh
sha256sum \
  backups/control-plane/control-plane.bundle.enc \
  backups/control-plane/images/*.tar.gz \
  > backups/control-plane/release-artifacts.sha256
chmod 0600 backups/control-plane/release-artifacts.sha256
sha256sum -c backups/control-plane/release-artifacts.sha256
```

When images are stored only in a registry, hash the encrypted bundle and record
the immutable registry digests in it instead of using the image glob.

Create a dedicated PostgreSQL 18 migration dump while the application remains
stopped:

```sh
mkdir -p backups/restore
chmod 0700 backups/restore
docker compose exec -T postgres sh -lc \
  'pg_dump --username="$POSTGRES_USER" --dbname="$POSTGRES_DB" \
  --format=plain --quote-all-identifiers' \
  > backups/restore/postgres-18-source.sql
chmod 0600 backups/restore/postgres-18-source.sql
```

PostgreSQL only guarantees loading dumps into newer servers. PostgreSQL 18's
plain dump contains one startup setting that PostgreSQL 16 does not understand.
Preserve the original and make one narrowly audited compatibility copy:

```sh
awk '
  NR <= 100 && $0 == "SET transaction_timeout = 0;" {
    print "-- Victoria compatibility edit: transaction_timeout is unavailable in PostgreSQL 16."
    removed++
    next
  }
  { print }
  END { if (removed != 1) exit 42 }
' backups/restore/postgres-18-source.sql \
  > backups/restore/postgres-18-to-16.sql
chmod 0600 backups/restore/postgres-18-to-16.sql
grep -q '^-- PostgreSQL database dump' \
  backups/restore/postgres-18-to-16.sql
! grep -Eq '^SET transaction_timeout = 0;$' \
  backups/restore/postgres-18-to-16.sql
```

The bounded `awk` rule avoids changing a matching string inside application
data. Stop if it does not find exactly one preamble line. Any additional restore
incompatibility is a failed go/no-go gate; do not add broad filters.

Capture cluster roles for review, but do not restore them blindly into
PostgreSQL 16:

```sh
docker compose exec -T postgres sh -lc \
  'pg_dumpall --username="$POSTGRES_USER" --globals-only \
  --quote-all-identifiers --no-role-passwords' \
  > backups/restore/postgres-18-globals.sql
chmod 0600 backups/restore/postgres-18-globals.sql
sha256sum \
  backups/restore/postgres-18-source.sql \
  backups/restore/postgres-18-to-16.sql \
  backups/restore/postgres-18-globals.sql \
  > backups/restore/postgres-18-to-16.sha256
chmod 0600 backups/restore/postgres-18-to-16.sha256
sha256sum -c backups/restore/postgres-18-to-16.sha256
```

Keep an encrypted off-host copy of the three SQL files and their completed
manifest. Hash the encrypted control-plane bundle and every exported image
bundle after they exist, and store that separate manifest off-host. Verify
those hashes on the rehearsal host. Borg archives are authenticated and
verified with `borg check --verify-data`; do not describe a partial repository
copy or an unrelated SHA-256 file as a Borg archive checksum. Treat all SQL
dumps as sensitive even though the globals review copy omits role password
verifiers.

The plain dump intentionally retains object owners and grants. Nextcloud can
create a dedicated `oc_*` login during installation and store its generated
password in the merged configuration. Restoring without that role either fails
or tempts an unsafe switch to the PostgreSQL superuser.

### Go/no-go gate

Do not switch databases unless the independent copy of `$source_archive`
passes `borg check --verify-data`; all SQL, control-plane, and image artifacts
pass their manifests; the exact images can be loaded or pulled by digest; and
no application process can write.

## 6. Create and restore PostgreSQL 16

Confirm that the target directory has not already been initialized:

```sh
test ! -e postgres/volumes/data-16/16/docker/PG_VERSION
```

Set or confirm these migration values in `.env`:

```dotenv
POSTGRES_MAJOR=16
BACKUP_POSTGRES_MAJOR=18
POSTGRES_DATA_DIR=./postgres/volumes/data-16
POSTGRES_PGDATA=/var/lib/postgresql/16/docker
```

Leave `NEXTCLOUD_MAJOR=30` and keep the already verified
`POSTGRES_ADMIN_*` and restricted `POSTGRES_*` credentials unchanged. The
backup-client selector intentionally remains at 18 through the SQL restore and
role finalization; do not change it to 16 yet. The
fresh PostgreSQL entrypoint uses `POSTGRES_ADMIN_*` to initialize the cluster
and creates the different `POSTGRES_*` application role without administrative
attributes.

The separate host bind is mandatory with current official PostgreSQL images.
When a fresh `/16/docker` is initialized, their entrypoint rejects another
major's `PG_VERSION` anywhere under the same `/var/lib/postgresql` mount.

Build only PostgreSQL 16. Keep the already-built PostgreSQL 18 `backups` image
temporarily because its `psql` understands the security meta-commands emitted
by the PostgreSQL 18 plain dump:

```sh
POSTGRES_MAJOR=16 docker compose build --pull \
  --build-arg POSTGRES_MAJOR=16 postgres
docker compose up -d rsyslog redis
docker compose up -d --force-recreate postgres
```

Wait for PostgreSQL 16 and verify the empty target:

```sh
docker compose exec -T postgres sh -lc \
  'pg_isready --username="$POSTGRES_USER" --dbname="$POSTGRES_DB"'
docker compose exec -T postgres postgres --version
BACKUP_POSTGRES_MAJOR=18 docker compose run --rm --no-deps -T \
  --entrypoint psql backups --version
```

The server must report 16 and the temporary client must report 18. The
`BACKUP_POSTGRES_MAJOR=18` value retained in `.env` selects the saved
`backups:pg18` image independently of `POSTGRES_MAJOR=16`; the explicit
per-command value makes this safety boundary visible. Use that same backup
selector for the plain-SQL restore and role finalization below.
Compare the empty target database's encoding, collation, locale provider, and
collation version with the source inventory before restoring:

```sh
docker compose exec -T postgres sh -lc \
  'psql --username="$POSTGRES_USER" --dbname="$POSTGRES_DB" \
  --command="SELECT datname, pg_encoding_to_char(encoding) AS encoding, \
  datcollate, datctype, datlocprovider, datcollversion \
  FROM pg_database WHERE datname = current_database();"'
```

Stop if the database properties differ. Correct the PostgreSQL 16
initialization and repeat from an empty `/16/docker` directory in rehearsal;
do not restore into a mismatched database.

Install the PostgreSQL 16 package files required by extensions found during
inventory. Do not pre-create an extension already present in the SQL dump,
because its `CREATE EXTENSION` statement must own that step.

Prepare the effective Nextcloud database role in the clean target:

```sh
NEXTCLOUD_ROLE_LOCK_EXISTING=1 \
  bash scripts/ensure-nextcloud-db-role.sh prepare
```

The helper reads `config.php` plus merged `*.config.php` files in an isolated
one-off Nextcloud container. The username and password move from that container
as base64 in captured output and exist transiently in process memory; `set +x`
and cleanup prevent intentional terminal logging. `prepare` validates the role
and, with `NEXTCLOUD_ROLE_LOCK_EXISTING=1`, leaves it `NOLOGIN`. It does not
place the cleartext password in argv, an exported environment variable, or a
persistent SQL file.

Only `finalize`, after a successful restore, decodes the password into a
private pipe to psql's `\password`; psql hashes it client-side before issuing
`ALTER ROLE`, and the restricted role is then enabled for `LOGIN`. The helper
aborts if the role is the administrative user, has privileged attributes, or
participates in role memberships. The target PostgreSQL image contains the
reviewed prepare/finalize SQL used by the helper. Stop if the reported role is
unexpected. Create any other owner or grantee identified in the source dump
explicitly; never restore `pg_dumpall` globals blindly.

The automated helper intentionally accepts only conventional unquoted
PostgreSQL role names (`A-Z`, `a-z`, digits, `_`, and `$`, beginning with a
letter or `_`). Stop and perform a separately reviewed manual role migration if
the configured role name is nonstandard.

Restore with the retained PostgreSQL 18 `psql` client. `ON_ERROR_STOP` and the
single transaction make any SQL error fatal and atomic:

```sh
sha256sum -c backups/restore/postgres-18-to-16.sha256
BACKUP_POSTGRES_MAJOR=18 docker compose run --rm --no-deps -T \
  --entrypoint sh backups -lc \
  'export PGPASSWORD="$POSTGRES_PASSWORD"
  exec psql -X --set=ON_ERROR_STOP=on --single-transaction \
  --host="$POSTGRES_HOST" \
  --username="$POSTGRES_USER" --dbname="$POSTGRES_DB"' \
  < backups/restore/postgres-18-to-16.sql
```

If this fails, stop. Do not ignore the error or start Nextcloud. Preserve the
logs and return to the rehearsal procedure. The application role intentionally
remains `NOLOGIN` on this failure path.

Only after the restore transaction succeeds, enable the restricted application
login:

```sh
BACKUP_POSTGRES_MAJOR=18 \
  bash scripts/ensure-nextcloud-db-role.sh finalize
```

Only after the SQL restore and role finalization succeed, change the
backup-client selector in `.env`:

```dotenv
BACKUP_POSTGRES_MAJOR=16
```

Then rebuild the backup image with PostgreSQL 16 tools, verify it, regenerate
optimizer statistics, and discard Redis state inherited from the PostgreSQL 18
source. The `--build-arg POSTGRES_MAJOR=16` spelling is intentional because
that remains the argument name inside `backups/Dockerfile`; Compose derives it
from `BACKUP_POSTGRES_MAJOR`:

```sh
BACKUP_POSTGRES_MAJOR=16 docker compose build --pull \
  --build-arg POSTGRES_MAJOR=16 backups
docker compose run --rm --no-deps -T \
  --entrypoint pg_dump backups --version
docker compose exec -T postgres sh -lc \
  'vacuumdb --analyze-in-stages \
  --username="$POSTGRES_USER" --dbname="$POSTGRES_DB"'
make reset-redis
```

Define this bounded readiness check in the administrative shell. Apache starts
only after the official image entrypoint finishes any automatic upgrade:

```sh
wait_nextcloud_web() {
  attempt=1
  while [ "$attempt" -le 300 ]; do
    if docker compose exec -T -u www-data nextcloud php -r '
      ini_set("default_socket_timeout", "1");
      exit(is_resource(@fsockopen("127.0.0.1", 80)) ? 0 : 1);
    ' >/dev/null 2>&1; then
      return 0
    fi
    if ! docker compose ps --status running --services nextcloud |
      grep -qx nextcloud; then
      docker compose logs --tail=200 nextcloud
      return 1
    fi
    sleep 2
    attempt=$((attempt + 1))
  done
  docker compose logs --tail=200 nextcloud
  return 1
}
```

Start Nextcloud 30 without reopening the public proxy, then wait for the
entrypoint and Apache:

```sh
docker compose up -d nextcloud
wait_nextcloud_web
docker compose exec -T -u www-data nextcloud php occ status
docker compose exec -T -u www-data nextcloud php occ integrity:check-core
```

Keep the outer firewall or proxy block in place, start the internal Nginx
service, and test through an administrative path that is not publicly
reachable:

```sh
docker compose up -d nginx
```

Compare the recorded database counts and test login, file read/write, and
WebDAV access. Check the Nextcloud and PostgreSQL logs for new errors, then put
Nextcloud back in maintenance mode before continuing.

### Rollback to the retained PostgreSQL 18 source checkpoint

This major-version rollback is not `make restore-rollback`. That Make target
reverses a `restore-full` inside one running PostgreSQL cluster by using its
retained database and HTML copies. Returning from PostgreSQL 16 to the physical
PostgreSQL 18 cluster is a separate, pre-rehearsed operation.

Rollback is allowed only while all of these remain true:

- the PostgreSQL 18 cluster has not been started for writes since
  `$source_archive`;
- the exact Nextcloud 30, PostgreSQL 18, and backup-client 18 images can be
  loaded from the exported bundle or pulled by immutable digest;
- the matching Nextcloud tree and every external/object-storage snapshot from
  `$source_archive` are available;
- the loss of every write made during PostgreSQL 16 validation is explicitly
  accepted.

Then:

1. Keep the outer traffic block in place, return Nextcloud to maintenance mode
   if it is running, and stop every stateful/application service:

   ```sh
   docker compose exec -T -u www-data nextcloud php occ maintenance:mode --on
   docker compose stop nginx nextcloud backups redis postgres
   ```

2. Load the saved source images or pull them by immutable digest. Do not
   rebuild mutable major tags during an incident. Restore these values in
   `.env`, keeping the verified administrative and application credentials:

   ```dotenv
   NEXTCLOUD_MAJOR=30
   POSTGRES_MAJOR=18
   BACKUP_POSTGRES_MAJOR=18
   POSTGRES_DATA_DIR=./postgres/volumes/data
   POSTGRES_PGDATA=/var/lib/postgresql/18/docker
   ```

3. Start the retained PostgreSQL 18 cluster and prove its identity before
   touching the Nextcloud tree:

   ```sh
   docker compose up -d rsyslog postgres redis
   docker compose exec -T postgres postgres --version
   docker compose exec -T postgres sh -lc \
     'pg_isready --username="$POSTGRES_USER" --dbname="$POSTGRES_DB"'
   ```

   The server must report major 18. If this physical cluster no longer matches
   the source checkpoint, stop and restore the complete source archive into a
   clean PostgreSQL 18 recovery target instead.

4. Restore the provider-consistent external/object-storage snapshot, if any,
   and restore the matching Nextcloud tree from `$source_archive`:

   ```sh
   make restore-data ARCHIVE="$source_archive" CONFIRM=YES
   ```

   `restore-data` retains the replaced HTML tree, runs `FLUSHALL` on Redis,
   repairs/scans the source tree, refreshes the data fingerprint, and returns
   Nextcloud to maintenance mode. It is an expert partial-recovery operation:
   the generic `restore-rollback` target cannot reject an HTML-only restore.
   Keep the outer traffic block active and, if this step is rejected, use the
   separately rehearsed PostgreSQL-major switch plus its component-specific
   HTML swap. Do not run `restore-finalize` before that decision.

5. Perform the complete Nextcloud 30 baseline and deep user/WebDAV/app/log
   checks through the isolated administrative path. Return maintenance mode to
   `on` after testing. When the rollback is accepted, delete only the retained
   local HTML fallback with:

   ```sh
   make restore-finalize CONFIRM=YES
   ```

Do not use `make restore-rollback` to switch database majors, and do not delete
the PostgreSQL 16 directory. If returning to PostgreSQL 16 is later required,
use its exact images and a complete matching PostgreSQL 16 Borg checkpoint;
never combine the PostgreSQL 16 database with the PostgreSQL 18-era filesystem.

## 7. Upgrade Nextcloud one major at a time

First rebuild `NEXTCLOUD_MAJOR=30` with `--pull` so the installation reaches
the final maintenance release in the current major:

```sh
docker compose build --pull nextcloud
docker compose up -d nextcloud
wait_nextcloud_web
docker compose exec -T -u www-data nextcloud php occ status
```

For each target major `31`, `32`, `33`, and `34`, perform all of the following
before moving to the next number:

1. Create a new full Borg checkpoint while Nextcloud is in maintenance mode,
   without running retention pruning:

   ```sh
   checkpoint_archive="$(capture_checkpoint_archive)"
   docker compose run --rm -e ARCHIVE="$checkpoint_archive" backups bash -lc \
     'borg check --verify-data "$BORG_REPO::$ARCHIVE"'
   ```

   Restore that exact archive on the rehearsal host. `restore-full` leaves
   maintenance mode enabled and retains local rollback copies; after the deep
   rehearsal checks, run `make restore-finalize CONFIRM=YES` there before the
   next rehearsal restore. Update the independent frozen Borg repository and
   prove that it can verify `$checkpoint_archive`.

   Preserve the exact current-major Nextcloud image before moving on. The
   Compose tags are separated by major, but the same-major tag is mutable:
   export it with `docker image save` plus SHA-256 and test `docker load`, or
   publish a unique checkpoint tag and record its registry digest. Keep the
   PostgreSQL 16 and `backups:pg16` image artifacts in the same recovery set.
2. Confirm that all critical apps support the target. Disable all third-party
   apps for the upgrade and re-enable only versions explicitly compatible with
   the target after its validation.
3. Change `NEXTCLOUD_MAJOR` in `.env` to exactly the next major.
4. Build and recreate only Nextcloud:

   ```sh
   docker compose build --pull nextcloud
   docker compose up -d nextcloud
   wait_nextcloud_web
   docker compose logs --tail=200 nextcloud
   ```

5. Run and validate the upgrade:

   ```sh
   docker compose exec -T -u www-data nextcloud php occ upgrade
   docker compose exec -T -u www-data nextcloud php occ status
   docker compose exec -T -u www-data nextcloud php occ integrity:check-core
   docker compose exec -T -u www-data nextcloud php occ maintenance:repair
   docker compose exec -T -u www-data nextcloud php occ db:add-missing-columns
   docker compose exec -T -u www-data nextcloud php occ db:add-missing-indices
   docker compose exec -T -u www-data nextcloud php occ db:add-missing-primary-keys
   docker compose exec -T -u www-data nextcloud php occ app:list
   ```

6. Keep the outer traffic block active, disable maintenance mode for isolated
   validation, run background jobs several times, and inspect the logs:

   ```sh
   docker compose exec -T -u www-data nextcloud php occ maintenance:mode --off
   docker compose exec -T -u www-data nextcloud php -f cron.php
   docker compose exec -T -u www-data nextcloud php -f cron.php
   docker compose exec -T -u www-data nextcloud php -f cron.php
   docker compose logs --tail=200 nextcloud postgres
   ```

7. Verify users, groups, file checksums, sharing, HTTP, WebDAV, and every
   critical app, then re-enable maintenance mode before the next checkpoint:

   ```sh
   # Perform the isolated HTTP, WebDAV, application, and data checks.
   docker compose exec -T -u www-data nextcloud php occ maintenance:mode --on
   ```

The go criteria at every boundary are:

- the command exits successfully;
- the reported major is the requested one;
- `installed` is true and `needsDbUpgrade` is false;
- core integrity and schema checks succeed;
- recorded counts and user data remain consistent;
- no new error or fatal log entry appears;
- critical apps and background migrations are healthy.

If any criterion fails, do not try to downgrade only the Nextcloud image.
Load or pull the exact image saved for the checkpoint, set
`NEXTCLOUD_MAJOR` back to that checkpoint's major, and restore the complete
matching checkpoint: database, configuration, apps, themes, files, and any
external/object-storage snapshot:

```sh
make restore-full ARCHIVE="$checkpoint_archive" CONFIRM=YES
```

The target prepares/finalizes the role recorded in the archived configuration,
switches staged database/files, runs `FLUSHALL` on Redis, repairs/scans the
instance, refreshes the data fingerprint, returns maintenance mode to `on`, and
retains the replaced database and HTML tree. Keep public traffic blocked,
temporarily disable maintenance only for isolated deep checks, and then return
it to `on`.

If the restored checkpoint is accepted, run:

```sh
make restore-finalize CONFIRM=YES
```

If it is rejected and both pre-restore copies exist,
`make restore-rollback CONFIRM=YES` first stops Nextcloud, Nginx, backups, and
Redis, then coherently returns to the retained database/HTML pair. It does not
call `occ` before the swap, so it remains available when the rejected Nextcloud
state cannot start. Its phase-aware, fail-closed prechecks also cover the
failure windows where the database has switched but HTML is still staged, or
where the former HTML tree was moved aside before the staged tree became
current. The rejected/staged restore pair remains retained until a later
`restore-finalize`. Neither command replaces the independent Borg checkpoint.

## 8. Final acceptance and reopening

With `NEXTCLOUD_MAJOR=34`, `POSTGRES_MAJOR=16`,
`BACKUP_POSTGRES_MAJOR=16`,
`POSTGRES_DATA_DIR=./postgres/volumes/data-16`, and
`POSTGRES_PGDATA=/var/lib/postgresql/16/docker`:

```sh
make versions
docker compose exec -T -u www-data nextcloud php occ status
docker compose exec -T -u www-data nextcloud php occ integrity:check-core
docker compose exec -T -u www-data nextcloud php occ setupchecks
docker compose logs --tail=300 nextcloud postgres nginx
```

Confirm that the PostgreSQL version warning is absent. Test login, upload,
download, rename, share, delete, WebDAV, email, cron, Redis locking, and all
integrations actually used by the instance through the isolated administrative
path:

```sh
docker compose exec -T -u www-data nextcloud php occ maintenance:mode --off
# Perform the final isolated functional checks while public traffic is blocked.
docker compose exec -T -u www-data nextcloud php occ maintenance:mode --on
```

While maintenance mode and the outer traffic block are still active, create
and copy off-host a final PostgreSQL 16 / Nextcloud 34 backup:

```sh
final_archive="$(capture_checkpoint_archive)"
docker compose run --rm -e ARCHIVE="$final_archive" backups bash -lc \
  'borg check --verify-data "$BORG_REPO::$ARCHIVE"'
```

Update and verify the independent Borg repository. Export the exact
`nextcloud:34`, `postgres:16`, and `backups:pg16` custom images with a SHA-256
manifest, or publish them under immutable registry digests. When exporting,
repeat the section 3 procedure with the 34/16 tags: enable `pipefail`, write
`.partial` files, validate gzip, record image IDs, atomically rename the
checksum manifest last, run `sha256sum -c`, load on the isolated recovery host,
and compare the loaded IDs. Update the authenticated encrypted control-plane
bundle and verify all ciphertext/image manifests on the recovery host.

If a `restore-full` or `restore-rollback` was performed during recovery, first
finish deep checks and, while maintenance mode remains on, explicitly remove
the retained local restore copies:

```sh
make restore-finalize CONFIRM=YES
```

This cleanup is not required when no restore created those copies. It never
replaces or deletes `$final_archive`.

Start the complete stack while traffic is still blocked, then leave maintenance
mode and reopen traffic:

```sh
docker compose up -d
docker compose exec -T -u www-data nextcloud php occ maintenance:mode --off
```

Watch logs and health checks closely after reopening. Retain the PostgreSQL 18
directory together with its matching `$source_archive`, external snapshots,
exact source images, and all PostgreSQL 16 migration checkpoints for the agreed
recovery period. Do not delete them as part of this change.

## 9. Rehearse clean-target disaster recovery

The retained pre-change VPS is not a substitute for off-host DR. On an isolated
host, rehearse recovery with no existing Nextcloud HTML tree:

1. Recover the reviewed repository tag, authenticated encrypted control-plane
   bundle, frozen Borg repository, optional external/object-storage snapshot,
   and exact image exports or immutable registry digests. Verify every SHA-256
   manifest, run `docker load` or pull by digest, and verify the selected Borg
   archive with `borg check --verify-data`. Restore the recorded archive name
   into the administrative shell, for example
   `final_archive=checkpoint-victoria-ARCHIVE-NAME`.
2. Create a private `.env` with mode `0600`. Configure a new
   `POSTGRES_ADMIN_*` maintenance role and a different restricted
   `POSTGRES_*` application role whose values match the effective credentials
   protected in the archived Nextcloud configuration. Point
   `POSTGRES_DATA_DIR` at an empty major-specific directory and set
   `BACKUP_POSTGRES_MAJOR` to the PostgreSQL client major recorded for the
   archive (16 for the final archive in this runbook). Do not start Nextcloud
   and create a blank installation.
3. Start only the recovery dependencies:

   ```sh
   docker compose up -d rsyslog postgres redis
   ```

4. Restore the coherent archive:

   ```sh
   make restore-full ARCHIVE="$final_archive" CONFIRM=YES
   ```

   The target uses only `backups/restore/workspace`, rejects symlinks, sets the
   workspace to mode `0700`, and cleans it after success. On failure, treat the
   remaining workspace as sensitive diagnostics. `restore-full` reads the
   archived merged Nextcloud configuration, prepares its restricted database
   role, restores the database in a fatal single transaction, switches the
   staged HTML tree, finalizes the archived role/password, runs `FLUSHALL` on
   Redis, performs repair/scan/data-fingerprint, and returns maintenance mode
   to `on`.
5. With external traffic blocked, temporarily turn maintenance off and perform
   the full deep acceptance suite. Turn it back on afterward. A clean target
   has no former HTML tree, so `make restore-rollback` is intentionally
   unavailable; reject the attempt by reinitializing the disposable target and
   restoring the immutable archive again.
6. After acceptance, run `make restore-finalize CONFIRM=YES` to remove the
   retained empty pre-restore database, start the full stack, disable
   maintenance, and only then open traffic.

This runbook does not assert that the current E2E run passed. Production remains
blocked until both disposable suites, the real-data migration rehearsal, and
this clean-target DR rehearsal succeed for the exact release artifacts.

## References

- Nextcloud 30 system requirements:
  <https://docs.nextcloud.com/server/30/admin_manual/installation/system_requirements.html>
- Nextcloud stable system requirements:
  <https://docs.nextcloud.com/server/stable/admin_manual/installation/system_requirements.html>
- Nextcloud upgrade procedure:
  <https://docs.nextcloud.com/server/30/admin_manual/maintenance/upgrade.html>
- Nextcloud backup and restore:
  <https://docs.nextcloud.com/server/30/admin_manual/maintenance/backup.html>
- PostgreSQL `pg_dump` compatibility notes:
  <https://www.postgresql.org/docs/18/app-pgdump.html>
- PostgreSQL upgrade and storage compatibility:
  <https://www.postgresql.org/docs/18/upgrading.html>
