#!/usr/bin/env bash
# shellcheck disable=SC2016 # Quoted variables expand inside container shells.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

UPGRADE_E2E_TIMEOUT="${UPGRADE_E2E_TIMEOUT:-1200}"
UPGRADE_E2E_VERBOSE="${UPGRADE_E2E_VERBOSE:-0}"
KEEP_UPGRADE_E2E_WORKDIR="${KEEP_UPGRADE_E2E_WORKDIR:-0}"
UPGRADE_E2E_NGINX_PORT="${UPGRADE_E2E_NGINX_PORT:-}"

WORKDIR=""
PROJECT_NAME=""
NGINX_PORT=""
MIGRATION_DUMP_RAW=""
MIGRATION_DUMP=""
BASE_USER_COUNT=""
BASE_FILE_COUNT=""
SOURCE_ARCHIVE=""
PG16_ROLLBACK_ARCHIVE=""
CREATED_ARCHIVE=""
CHECKPOINT_ARCHIVE_REGEX='^checkpoint-victoria-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}(-[0-9]{1,9})?[+-][0-9]{4}$'
NORMAL_ARCHIVE_REGEX='^victoria-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}(-[0-9]{1,9})?[+-][0-9]{4}$'
declare -a RECORDED_ARCHIVES=()
declare -A CHECKPOINT_ARCHIVES=()

log() {
    printf '[upgrade-e2e] %s\n' "$*"
}

die() {
    printf '[upgrade-e2e] ERROR: %s\n' "$*" >&2
    exit 1
}

run() {
    log "+ $*"
    "$@"
}

compose() {
    docker compose "$@"
}

cleanup() {
    local exit_code=$?

    if [[ -n "$WORKDIR" && -d "$WORKDIR" ]]; then
        if [[ $exit_code -ne 0 ]]; then
            log "Collecting diagnostics from $WORKDIR"
            (
                cd "$WORKDIR"
                compose ps || true
                compose logs --no-color --tail=100 nextcloud postgres || true
            )
        fi

        log "Destroying disposable upgrade stack"
        (
            cd "$WORKDIR"
            compose down -v --remove-orphans --rmi local || true
        )
        if [[ "$PROJECT_NAME" =~ ^victoria_upgrade_[a-z0-9]+$ ]]; then
            local image_tag
            for image_tag in \
                "$PROJECT_NAME-nextcloud:30" \
                "$PROJECT_NAME-nextcloud:31" \
                "$PROJECT_NAME-nextcloud:32" \
                "$PROJECT_NAME-nextcloud:33" \
                "$PROJECT_NAME-nextcloud:34" \
                "$PROJECT_NAME-postgres:18" \
                "$PROJECT_NAME-postgres:16" \
                "$PROJECT_NAME-backups:pg18" \
                "$PROJECT_NAME-backups:pg16"; do
                docker image rm "$image_tag" >/dev/null 2>&1 || true
            done
        else
            log "Refusing to remove images for unexpected project name: $PROJECT_NAME"
        fi

        if [[ "$KEEP_UPGRADE_E2E_WORKDIR" == "1" ]]; then
            log "Keeping workdir for inspection: $WORKDIR"
        elif [[ "$WORKDIR" == /tmp/victoria-upgrade-e2e-* ]]; then
            rm -rf "$WORKDIR" 2>/dev/null || docker run --rm \
                -v "$(dirname "$WORKDIR"):/cleanup-root" \
                busybox:1.36 \
                sh -c "rm -rf /cleanup-root/$(basename "$WORKDIR")"
        else
            log "Refusing to remove unexpected workdir path: $WORKDIR"
        fi
    fi

    exit "$exit_code"
}
trap cleanup EXIT

require_cmd() {
    command -v "$1" >/dev/null 2>&1 ||
        die "Missing required command: $1"
}

preflight() {
    local command
    for command in docker curl tar sed awk make sha256sum base64 find; do
        require_cmd "$command"
    done

    docker compose version >/dev/null
    docker info >/dev/null

    [[ -f "$REPO_ROOT/docker-compose.yml" ]] ||
        die "docker-compose.yml not found"
    [[ -f "$REPO_ROOT/nextcloud/Dockerfile" ]] ||
        die "nextcloud Dockerfile not found"
    [[ -f "$REPO_ROOT/postgres/Dockerfile" ]] ||
        die "postgres Dockerfile not found"
    [[ -f "$REPO_ROOT/backups/Dockerfile" ]] ||
        die "backups Dockerfile not found"
    [[ -x "$REPO_ROOT/scripts/ensure-nextcloud-db-role.sh" ]] ||
        die "Nextcloud database-role helper is missing or not executable"
    [[ -f "$REPO_ROOT/postgres/scripts/ensure-nextcloud-role.sql" ]] ||
        die "Nextcloud database-role SQL is missing"
    [[ -f "$REPO_ROOT/postgres/scripts/finalize-nextcloud-role.sql" ]] ||
        die "Nextcloud database-role finalizer SQL is missing"
}

port_in_use() {
    local port="$1"

    if command -v ss >/dev/null 2>&1; then
        ss -ltn | awk '{print $4}' | grep -Eq "[:.]${port}$"
        return $?
    fi

    return 1
}

choose_port() {
    if [[ -n "$UPGRADE_E2E_NGINX_PORT" ]]; then
        NGINX_PORT="$UPGRADE_E2E_NGINX_PORT"
        return
    fi

    local port
    for _ in $(seq 1 50); do
        port="$((38080 + RANDOM % 12000))"
        if ! port_in_use "$port"; then
            NGINX_PORT="$port"
            return
        fi
    done

    die "Could not find free local ports"
}

copy_repo_to_workdir() {
    WORKDIR="$(mktemp -d /tmp/victoria-upgrade-e2e-XXXXXX)"
    PROJECT_NAME="victoria_upgrade_$(basename "$WORKDIR" |
        tr '[:upper:]' '[:lower:]' | tr -cd '[:alnum:]')"

    log "Copying repository to $WORKDIR"
    (
        cd "$REPO_ROOT"
        tar \
            --exclude='./.git' \
            --exclude='./.env' \
            --exclude='./nextcloud/volumes/*' \
            --exclude='./postgres/volumes/*' \
            --exclude='./redis/volumes/*' \
            --exclude='./rsyslog/volumes/*' \
            --exclude='./backups/volumes/*' \
            --exclude='./backups/restore/*' \
            -cf - .
    ) | (
        cd "$WORKDIR"
        tar -xf -
    )
}

write_source_env() {
    cat >"$WORKDIR/.env" <<EOF
COMPOSE_PROJECT_NAME=$PROJECT_NAME

NGINX_PORT=$NGINX_PORT

NEXTCLOUD_MAJOR=30
NEXTCLOUD_HOSTNAME=localhost
NEXTCLOUD_ADMIN_USER=upgrade_admin
NEXTCLOUD_ADMIN_PASSWORD=upgrade-admin-password
NEXTCLOUD_TRUSTED_DOMAINS=localhost
NEXTCLOUD_TRUSTED_PROXIES=172.16.0.0/12
NEXTCLOUD_OVERWRITE_PROTOCOL=http
NEXTCLOUD_OVERWRITE_HOST=localhost:$NGINX_PORT
NEXTCLOUD_OVERWRITE_CLI_URL=http://localhost:$NGINX_PORT
NEXTCLOUD_DEFAULT_LANGUAGE=es
NEXTCLOUD_DEFAULT_LOCALE=es_PE
NEXTCLOUD_DEFAULT_PHONE_REGION=PE
NEXTCLOUD_DEFAULT_TIMEZONE=America/Lima
NEXTCLOUD_MAINTENANCE_WINDOW_START=7

SMTP_HOST=localhost
SMTP_SECURE=tls
SMTP_PORT=587
SMTP_AUTHTYPE=LOGIN
SMTP_NAME=upgrade@example.com
SMTP_PASSWORD=upgrade-smtp-password
MAIL_FROM_ADDRESS=nextcloud
MAIL_DOMAIN=localhost

POSTGRES_MAJOR=18
POSTGRES_DB=nextcloud
POSTGRES_ADMIN_USER=victoria_upgrade_admin
POSTGRES_ADMIN_PASSWORD=upgrade-postgres-admin-password
POSTGRES_USER=oc_upgrade_admin
POSTGRES_PASSWORD=upgrade-nextcloud-postgres-password
POSTGRES_HOST=postgres
POSTGRES_DATA_DIR=./postgres/volumes/data-18
POSTGRES_PGDATA=/var/lib/postgresql/18/docker
BACKUP_POSTGRES_MAJOR=18

REDIS_HOST=redis
REDIS_HOST_PORT=6379

RSYSLOG_HOST=rsyslog
RSYSLOG_PORT=514

BACKUP_CRON=0 0 1 1 *
BACKUP_TZ=America/Lima
BACKUP_REQUIRE_MAINTENANCE=1
BORG_REPO=/borgrepo
BORG_PASSPHRASE=upgrade-borg-passphrase
BORG_COMPRESSION=zstd,3
BORG_KEEP_DAILY=7
BORG_KEEP_WEEKLY=4
BORG_KEEP_MONTHLY=6
EOF
}

set_env_value() {
    local key="$1"
    local value="$2"

    grep -q "^${key}=" .env ||
        die "Environment key not found: $key"
    sed -i "s|^${key}=.*|${key}=${value}|" .env
    [[ "$(sed -n "s/^${key}=//p" .env)" == "$value" ]] ||
        die "Could not update $key"
}

wait_until() {
    local description="$1"
    local timeout="$2"
    shift 2

    local start elapsed
    start="$(date +%s)"

    until "$@"; do
        elapsed="$(( $(date +%s) - start ))"
        if (( elapsed >= timeout )); then
            die "Timed out waiting for: $description"
        fi
        sleep 5
    done
}

postgres_ready() {
    compose exec -T postgres sh -lc \
        'pg_isready --username="$POSTGRES_USER" --dbname="$POSTGRES_DB"' \
        >/dev/null 2>&1
}

nextcloud_ready() {
    compose exec -T -u www-data nextcloud php -r '
        ini_set("default_socket_timeout", "1");
        exit(is_resource(@fsockopen("127.0.0.1", 80)) ? 0 : 1);
    ' >/dev/null 2>&1 &&
        compose exec -T -u www-data nextcloud php occ status >/dev/null 2>&1
}

http_ready() {
    curl -fsS "http://127.0.0.1:${NGINX_PORT}/status.php" >/dev/null
}

occ() {
    compose exec -T -u www-data nextcloud php occ "$@"
}

db_scalar() {
    local sql="$1"

    compose exec -T postgres sh -lc \
        'psql --tuples-only --no-align --username="$POSTGRES_USER" --dbname="$POSTGRES_DB" --command="$1"' \
        sh "$sql" | tr -d '[:space:]'
}

nextcloud_major() {
    occ status --output=json |
        sed -nE 's/.*"version"[[:space:]]*:[[:space:]]*"([0-9]+)\..*/\1/p'
}

postgres_major() {
    local version_num
    version_num="$(
        compose exec -T postgres sh -lc \
            'psql --tuples-only --no-align --username="$POSTGRES_USER" --dbname="$POSTGRES_DB" --command="SHOW server_version_num"' |
            tr -d '[:space:]'
    )"
    [[ "$version_num" =~ ^[0-9]+$ ]] ||
        die "Could not determine PostgreSQL server version"
    printf '%s\n' "$((version_num / 10000))"
}

backup_client_major() {
    compose run --rm --no-deps -T --entrypoint pg_dump backups --version |
        sed -nE 's/^pg_dump \(PostgreSQL\) ([0-9]+).*/\1/p'
}

borg_archive_list() {
    compose run --rm --no-deps backups bash -lc \
        'borg list --short "$BORG_REPO"'
}

single_new_archive() {
    local before="$1"
    local after="$2"
    local expected_regex="$3"
    local label="$4"
    local archive
    local -a new_archives=()

    while IFS= read -r archive; do
        [[ -n "$archive" ]] || continue
        grep -Fxq -- "$archive" <<<"$after" ||
            die "An existing Borg archive disappeared during $label: $archive"
    done <<<"$before"

    while IFS= read -r archive; do
        [[ -n "$archive" ]] || continue
        if ! grep -Fxq -- "$archive" <<<"$before"; then
            new_archives+=("$archive")
        fi
    done <<<"$after"

    [[ ${#new_archives[@]} -eq 1 ]] ||
        die "Expected exactly one new Borg archive during $label, got ${#new_archives[@]}"
    archive="${new_archives[0]}"
    [[ "$archive" =~ $expected_regex ]] ||
        die "Unexpected Borg archive name during $label: $archive"
    printf '%s\n' "$archive"
}

verify_archive() {
    local archive="$1"

    compose run --rm --no-deps backups bash -lc \
        'borg check --verify-data "$BORG_REPO::$1"' sh "$archive"
}

create_checkpoint_archive() {
    local label="$1"
    local before after

    log "Creating protected Borg archive: $label"
    compose stop backups >/dev/null 2>&1 || true
    before="$(borg_archive_list)"
    run make backup-checkpoint
    after="$(borg_archive_list)"
    CREATED_ARCHIVE="$(
        single_new_archive \
            "$before" \
            "$after" \
            "$CHECKPOINT_ARCHIVE_REGEX" \
            "$label"
    )"
    verify_archive "$CREATED_ARCHIVE"
    RECORDED_ARCHIVES+=("$CREATED_ARCHIVE")
}

create_normal_archive_and_prune() {
    local before after archive

    log "Creating a normal archive to exercise pruning around protected checkpoints"
    before="$(borg_archive_list)"
    run make backup
    after="$(borg_archive_list)"
    archive="$(
        single_new_archive \
            "$before" \
            "$after" \
            "$NORMAL_ARCHIVE_REGEX" \
            "normal backup with pruning"
    )"
    verify_archive "$archive"
    RECORDED_ARCHIVES+=("$archive")
}

assert_recorded_archives_survive() {
    local archive archive_list

    archive_list="$(borg_archive_list)"
    for archive in "${RECORDED_ARCHIVES[@]}"; do
        grep -Fxq "$archive" <<<"$archive_list" ||
            die "Protected Borg archive was pruned unexpectedly: $archive"
    done
    compose run --rm --no-deps backups bash -lc \
        'borg check --verify-data "$BORG_REPO"'
}

assert_versions() {
    local expected_nextcloud="$1"
    local expected_postgres="$2"
    local expected_backup="$3"
    local actual_nextcloud actual_postgres actual_backup

    actual_nextcloud="$(nextcloud_major)"
    actual_postgres="$(postgres_major)"
    actual_backup="$(backup_client_major)"

    [[ "$actual_nextcloud" == "$expected_nextcloud" ]] ||
        die "Expected Nextcloud $expected_nextcloud, got ${actual_nextcloud:-unknown}"
    [[ "$actual_postgres" == "$expected_postgres" ]] ||
        die "Expected PostgreSQL $expected_postgres, got ${actual_postgres:-unknown}"
    [[ "$actual_backup" == "$expected_backup" ]] ||
        die "Expected backup client $expected_backup, got ${actual_backup:-unknown}"
}

assert_nextcloud_status() {
    local status
    status="$(occ status --output=json)"

    grep -Eq '"installed"[[:space:]]*:[[:space:]]*true' <<<"$status" ||
        die "Nextcloud is not installed"
    grep -Eq '"needsDbUpgrade"[[:space:]]*:[[:space:]]*false' <<<"$status" ||
        die "Nextcloud still requires a database upgrade"
}

assert_required_apps_enabled() {
    local enabled_apps app

    enabled_apps="$(occ app:list --enabled --output=json)"
    for app in files dav provisioning_api; do
        grep -Eq "\"${app}\"[[:space:]]*:" <<<"$enabled_apps" ||
            die "Required Nextcloud app is not enabled: $app"
    done
}

create_fixture() {
    log "Creating the pre-migration fixture"

    occ group:add upgrade_group >/dev/null
    compose exec -T -e OC_PASS=upgrade-user-a-password -u www-data nextcloud \
        php occ user:add --password-from-env --group=upgrade_group \
        upgrade_user_a >/dev/null
    compose exec -T -e OC_PASS=upgrade-user-b-password -u www-data nextcloud \
        php occ user:add --password-from-env --group=upgrade_group \
        upgrade_user_b >/dev/null

    compose exec -T -u www-data nextcloud mkdir -p \
        /var/www/html/data/upgrade_user_a/files/upgrade-fixture \
        /var/www/html/data/upgrade_user_b/files/upgrade-fixture
    compose exec -T -u www-data nextcloud sh -lc \
        'printf "%s\n" "upgrade fixture user a" > /var/www/html/data/upgrade_user_a/files/upgrade-fixture/baseline-a.txt'
    compose exec -T -u www-data nextcloud sh -lc \
        'printf "%s\n" "upgrade fixture user b" > "/var/www/html/data/upgrade_user_b/files/upgrade-fixture/file with spaces.txt"'
    occ files:scan --all >/dev/null

    BASE_USER_COUNT="$(db_scalar 'SELECT count(*) FROM oc_users;')"
    BASE_FILE_COUNT="$(db_scalar 'SELECT count(*) FROM oc_filecache;')"
    [[ "$BASE_USER_COUNT" =~ ^[0-9]+$ ]] ||
        die "Could not record the baseline user count"
    [[ "$BASE_FILE_COUNT" =~ ^[0-9]+$ ]] ||
        die "Could not record the baseline file count"
}

assert_fixture() {
    local user_count file_count table_owner role_can_login

    occ user:info upgrade_user_a |
        grep -q 'upgrade_group' ||
        die "upgrade_user_a is missing from upgrade_group"
    occ user:info upgrade_user_b |
        grep -q 'upgrade_group' ||
        die "upgrade_user_b is missing from upgrade_group"

    compose exec -T -u www-data nextcloud sh -lc \
        'grep -qx "upgrade fixture user a" /var/www/html/data/upgrade_user_a/files/upgrade-fixture/baseline-a.txt'
    compose exec -T -u www-data nextcloud sh -lc \
        'grep -qx "upgrade fixture user b" "/var/www/html/data/upgrade_user_b/files/upgrade-fixture/file with spaces.txt"'

    user_count="$(db_scalar 'SELECT count(*) FROM oc_users;')"
    file_count="$(db_scalar 'SELECT count(*) FROM oc_filecache;')"
    [[ "$user_count" == "$BASE_USER_COUNT" ]] ||
        die "User count changed: expected $BASE_USER_COUNT, got $user_count"
    [[ "$file_count" =~ ^[0-9]+$ ]] ||
        die "Could not read the file cache count"
    (( file_count >= BASE_FILE_COUNT )) ||
        die "File cache count decreased: expected at least $BASE_FILE_COUNT, got $file_count"

    table_owner="$(
        db_scalar "SELECT tableowner FROM pg_tables WHERE schemaname = 'public' AND tablename = 'oc_users';"
    )"
    [[ "$table_owner" == "oc_upgrade_admin" ]] ||
        die "Expected oc_users owner oc_upgrade_admin, got ${table_owner:-unknown}"
    role_can_login="$(
        db_scalar "SELECT rolcanlogin FROM pg_roles WHERE rolname = 'oc_upgrade_admin';"
    )"
    [[ "$role_can_login" == "t" ]] ||
        die "The Nextcloud database role cannot log in"
}

assert_restricted_nextcloud_role() {
    local role_attributes

    role_attributes="$(
        db_scalar "
            SELECT concat_ws(
                '|',
                rolcanlogin,
                rolsuper,
                rolcreatedb,
                rolcreaterole,
                rolreplication,
                rolbypassrls,
                rolconfig IS NULL,
                rolvaliduntil IS NULL,
                (
                    SELECT count(*)
                    FROM pg_auth_members memberships
                    WHERE memberships.member = roles.oid
                       OR memberships.roleid = roles.oid
                )
            )
            FROM pg_roles roles
            WHERE rolname = 'oc_upgrade_admin';
        "
    )"
    [[ "$role_attributes" == "t|f|f|f|f|f|t|t|0" ]] ||
        die "The Nextcloud database role is not a restricted login: ${role_attributes:-missing}"
}

retained_database_count() {
    local suffix="$1"

    db_scalar \
        "SELECT count(*) FROM pg_database WHERE datname = 'nextcloud_victoria_${suffix}';"
}

assert_restore_workspace_empty() {
    [[ -d backups/restore/workspace ]] ||
        die "The fixed restore workspace is missing"
    [[ -z "$(find backups/restore/workspace -mindepth 1 -print -quit)" ]] ||
        die "The fixed restore workspace was not cleaned"
}

assert_retained_html_state() {
    local suffix="$1"
    local path_suffix="${suffix//_/-}"
    local retained_path="nextcloud/volumes/html.victoria-${path_suffix}"

    [[ -d "$retained_path" ]] ||
        die "The retained HTML state is unavailable: $retained_path"
}

assert_retained_full_state() {
    local suffix="$1"

    [[ "$(retained_database_count "$suffix")" == "1" ]] ||
        die "The retained database state is unavailable: $suffix"
    assert_retained_html_state "$suffix"
    assert_restore_workspace_empty
}

assert_restore_state_absent() {
    local suffix="$1"
    local path_suffix="${suffix//_/-}"
    local retained_path="nextcloud/volumes/html.victoria-${path_suffix}"

    [[ "$(retained_database_count "$suffix")" == "0" ]] ||
        die "An unexpected retained database state exists: $suffix"
    [[ ! -e "$retained_path" ]] ||
        die "An unexpected retained HTML state exists: $retained_path"
}

assert_restore_artifacts_absent() {
    local suffix

    for suffix in before_restore replaced_restore; do
        assert_restore_state_absent "$suffix"
    done
    assert_restore_workspace_empty
}

webdav_url() {
    local user="$1"
    local encoded_path="$2"

    printf 'http://127.0.0.1:%s/remote.php/dav/files/%s/%s\n' \
        "$NGINX_PORT" \
        "$user" \
        "$encoded_path"
}

assert_webdav_file_content() {
    local user="$1"
    local password="$2"
    local encoded_path="$3"
    local expected="$4"
    local fetched

    fetched="$(
        curl -fsS \
            --user "${user}:${password}" \
            "$(webdav_url "$user" "$encoded_path")"
    )"
    [[ "$fetched" == "$expected" ]] ||
        die "Unexpected WebDAV content for ${user}/${encoded_path}"
}

assert_webdav_file_missing() {
    local user="$1"
    local password="$2"
    local encoded_path="$3"
    local response_code

    response_code="$(
        curl -sS \
            --output /dev/null \
            --write-out '%{http_code}' \
            --user "${user}:${password}" \
            "$(webdav_url "$user" "$encoded_path")"
    )"
    [[ "$response_code" == "404" ]] ||
        die "Expected WebDAV 404 for ${user}/${encoded_path}, got $response_code"
}

delete_webdav_file() {
    local user="$1"
    local password="$2"
    local encoded_path="$3"

    curl -fsS \
        --user "${user}:${password}" \
        --request DELETE \
        "$(webdav_url "$user" "$encoded_path")" \
        >/dev/null
}

build_services() {
    if [[ "$UPGRADE_E2E_VERBOSE" == "1" ]]; then
        run compose build --pull --progress=plain "$@"
    else
        run compose build --pull "$@"
    fi
}

build_postgres_services() {
    local major="$1"

    build_postgres_service "$major"
    build_backup_service "$major"
}

build_postgres_service() {
    local major="$1"
    local args=(
        docker compose build
        --pull
        --build-arg "POSTGRES_MAJOR=$major"
    )

    if [[ "$UPGRADE_E2E_VERBOSE" == "1" ]]; then
        args+=(--progress=plain)
    fi

    run env "POSTGRES_MAJOR=$major" "${args[@]}" postgres
}

build_backup_service() {
    local major="$1"
    local args=(
        docker compose build
        --pull
        --build-arg "POSTGRES_MAJOR=$major"
    )

    if [[ "$UPGRADE_E2E_VERBOSE" == "1" ]]; then
        args+=(--progress=plain)
    fi

    set_env_value BACKUP_POSTGRES_MAJOR "$major"
    run env "BACKUP_POSTGRES_MAJOR=$major" "${args[@]}" backups
}

build_nextcloud_service() {
    local major="$1"
    local args=(
        docker compose build
        --pull
        --build-arg "NEXTCLOUD_MAJOR=$major"
    )

    if [[ "$UPGRADE_E2E_VERBOSE" == "1" ]]; then
        args+=(--progress=plain)
    fi

    run env "NEXTCLOUD_MAJOR=$major" "${args[@]}" nextcloud
}

start_source_stack() {
    log "Starting Nextcloud 30 with PostgreSQL 18"
    build_postgres_services 18
    build_nextcloud_service 30
    build_services rsyslog
    run compose up -d

    wait_until "PostgreSQL 18" "$UPGRADE_E2E_TIMEOUT" postgres_ready
    wait_until "Nextcloud 30" "$UPGRADE_E2E_TIMEOUT" nextcloud_ready
    wait_until "source HTTP" "$UPGRADE_E2E_TIMEOUT" http_ready

    assert_versions 30 18 18
    assert_nextcloud_status
}

create_migration_dump() {
    log "Creating the PostgreSQL 18 migration dump"

    occ maintenance:mode --on >/dev/null
    run compose stop nginx nextcloud backups
    create_checkpoint_archive "PostgreSQL 18 / Nextcloud 30 source"
    SOURCE_ARCHIVE="$CREATED_ARCHIVE"

    mkdir -p backups/restore
    MIGRATION_DUMP_RAW="$WORKDIR/backups/restore/postgres-18-source.sql"
    MIGRATION_DUMP="$WORKDIR/backups/restore/postgres-18-to-16.sql"
    compose exec -T postgres sh -lc \
        'pg_dump --username="$POSTGRES_USER" --dbname="$POSTGRES_DB" --format=plain --quote-all-identifiers' \
        >"$MIGRATION_DUMP_RAW"
    [[ -s "$MIGRATION_DUMP_RAW" ]] ||
        die "The migration dump is empty"

    if ! awk '
        NR <= 100 && $0 == "SET transaction_timeout = 0;" {
            print "-- Victoria compatibility edit: transaction_timeout is unavailable in PostgreSQL 16."
            removed++
            next
        }
        { print }
        END { if (removed != 1) exit 42 }
    ' "$MIGRATION_DUMP_RAW" >"$MIGRATION_DUMP"; then
        die "Expected exactly one PostgreSQL 18 transaction_timeout preamble"
    fi

    [[ -s "$MIGRATION_DUMP" ]] ||
        die "The PostgreSQL 16-compatible migration dump is empty"
    grep -q '^-- PostgreSQL database dump' "$MIGRATION_DUMP" ||
        die "The migration dump does not have a PostgreSQL plain-dump header"
    ! grep -Eq '^SET transaction_timeout = 0;$' "$MIGRATION_DUMP" ||
        die "The incompatible transaction_timeout setting is still present"

    sha256sum "$MIGRATION_DUMP_RAW" "$MIGRATION_DUMP" \
        >"$WORKDIR/backups/restore/postgres-18-to-16.sha256"
}

switch_postgres() {
    local major="$1"
    local expected_backup_major="${2:-$major}"
    local data_dir="./postgres/volumes/data-${major}"
    local pgdata="/var/lib/postgresql/${major}/docker"

    log "Switching the disposable database service to PostgreSQL $major"
    compose stop nextcloud backups postgres >/dev/null 2>&1 || true
    set_env_value POSTGRES_MAJOR "$major"
    set_env_value POSTGRES_DATA_DIR "$data_dir"
    set_env_value POSTGRES_PGDATA "$pgdata"
    build_postgres_service "$major"
    if [[ "$expected_backup_major" == "$major" ]]; then
        build_backup_service "$major"
    fi
    run compose up -d rsyslog redis
    run compose up -d --force-recreate postgres
    wait_until "PostgreSQL $major" "$UPGRADE_E2E_TIMEOUT" postgres_ready

    [[ "$(postgres_major)" == "$major" ]] ||
        die "PostgreSQL did not switch to major $major"
    [[ "$(backup_client_major)" == "$expected_backup_major" ]] ||
        die "Expected backup client $expected_backup_major during PostgreSQL $major switch"
}

restore_into_postgres_16() {
    local role_can_login

    log "Restoring the reviewed PostgreSQL 18 SQL with the PostgreSQL 18 client"

    [[ "$(backup_client_major)" == "18" ]] ||
        die "The migration restore must use a PostgreSQL 18 psql client"
    run env NEXTCLOUD_ROLE_LOCK_EXISTING=1 \
        bash scripts/ensure-nextcloud-db-role.sh prepare
    role_can_login="$(
        db_scalar "SELECT rolcanlogin FROM pg_roles WHERE rolname = 'oc_upgrade_admin';"
    )"
    [[ "$role_can_login" == "f" ]] ||
        die "The target Nextcloud role must remain NOLOGIN before restore"
    run sha256sum --check \
        "$WORKDIR/backups/restore/postgres-18-to-16.sha256"
    compose run --rm --no-deps -T --entrypoint sh backups -lc \
        'export PGPASSWORD="$POSTGRES_PASSWORD"; exec psql -X --set=ON_ERROR_STOP=on --single-transaction --host="$POSTGRES_HOST" --username="$POSTGRES_USER" --dbname="$POSTGRES_DB"' \
        <"$MIGRATION_DUMP" >/dev/null
    role_can_login="$(
        db_scalar "SELECT rolcanlogin FROM pg_roles WHERE rolname = 'oc_upgrade_admin';"
    )"
    [[ "$role_can_login" == "f" ]] ||
        die "The target Nextcloud role was enabled before restore validation"
    run bash scripts/ensure-nextcloud-db-role.sh finalize

    build_backup_service 16
    [[ "$(backup_client_major)" == "16" ]] ||
        die "Backup client did not switch to PostgreSQL 16 after the restore"

    compose exec -T postgres sh -lc \
        'vacuumdb --analyze-in-stages --username="$POSTGRES_USER" --dbname="$POSTGRES_DB"' \
        >/dev/null
}

assert_http_and_webdav() {
    local label="$1"
    local payload="Victoria WebDAV ${label}"
    local remote_name="victoria-${label}.txt"
    local fetched

    run compose up -d nginx
    wait_until "HTTP during $label" "$UPGRADE_E2E_TIMEOUT" http_ready

    occ maintenance:mode --off >/dev/null
    assert_webdav_file_content \
        upgrade_user_a \
        upgrade-user-a-password \
        upgrade-fixture/baseline-a.txt \
        "upgrade fixture user a"
    assert_webdav_file_content \
        upgrade_user_b \
        upgrade-user-b-password \
        upgrade-fixture/file%20with%20spaces.txt \
        "upgrade fixture user b"
    curl -fsS --user 'upgrade_user_a:upgrade-user-a-password' \
        --request PUT \
        --data-binary "$payload" \
        "http://127.0.0.1:${NGINX_PORT}/remote.php/dav/files/upgrade_user_a/${remote_name}" \
        >/dev/null
    fetched="$(
        curl -fsS --user 'upgrade_user_a:upgrade-user-a-password' \
            "http://127.0.0.1:${NGINX_PORT}/remote.php/dav/files/upgrade_user_a/${remote_name}"
    )"
    [[ "$fetched" == "$payload" ]] ||
        die "WebDAV content mismatch during $label"
    curl -fsS --user 'upgrade_user_a:upgrade-user-a-password' \
        --request DELETE \
        "http://127.0.0.1:${NGINX_PORT}/remote.php/dav/files/upgrade_user_a/${remote_name}" \
        >/dev/null
    occ maintenance:mode --on >/dev/null
}

start_and_validate_nextcloud_30() {
    run compose up -d nextcloud
    wait_until "Nextcloud 30" "$UPGRADE_E2E_TIMEOUT" nextcloud_ready
    assert_versions 30 16 16
    assert_nextcloud_status
    assert_fixture
    assert_restricted_nextcloud_role
    assert_http_and_webdav nc30-pg16
}

rehearse_database_rollback() {
    local marker_user="pg16_pre_rollback_marker"
    local marker_path="upgrade-fixture/pg16-only-marker.txt"
    local marker_payload="PostgreSQL 16 retained-state marker"

    log "Rehearsing rollback to the untouched PostgreSQL 18 cluster"

    compose exec -T -e OC_PASS=pg16-marker-password -u www-data nextcloud \
        php occ user:add --password-from-env "$marker_user" >/dev/null
    compose exec -T -u www-data nextcloud sh -lc \
        'printf "%s\n" "$1" > "/var/www/html/data/upgrade_user_a/files/$2"' \
        sh "$marker_payload" "$marker_path"

    create_checkpoint_archive "PostgreSQL 16 / Nextcloud 30 rollback files"
    PG16_ROLLBACK_ARCHIVE="$CREATED_ARCHIVE"

    switch_postgres 18
    run make restore-data ARCHIVE="$SOURCE_ARCHIVE" CONFIRM=YES
    assert_retained_html_state before_restore
    assert_restore_workspace_empty
    wait_until "Nextcloud 30 after PostgreSQL 18 rollback" \
        "$UPGRADE_E2E_TIMEOUT" nextcloud_ready
    occ maintenance:mode --off >/dev/null
    assert_versions 30 18 18
    assert_nextcloud_status
    assert_fixture
    assert_restricted_nextcloud_role
    if occ user:info "$marker_user" >/dev/null 2>&1; then
        die "The PostgreSQL 16 database marker leaked into the PostgreSQL 18 rollback"
    fi
    assert_http_and_webdav nc30-pg18-rollback
    occ maintenance:mode --off >/dev/null
    assert_webdav_file_missing \
        upgrade_user_a \
        upgrade-user-a-password \
        "$marker_path"
    occ maintenance:mode --on >/dev/null
    run make restore-finalize CONFIRM=YES
    assert_restore_artifacts_absent

    log "Returning to PostgreSQL 16 with its matching filesystem checkpoint"
    switch_postgres 16
    run make restore-data ARCHIVE="$PG16_ROLLBACK_ARCHIVE" CONFIRM=YES
    assert_retained_html_state before_restore
    assert_restore_workspace_empty
    wait_until "Nextcloud 30 after returning to PostgreSQL 16" \
        "$UPGRADE_E2E_TIMEOUT" nextcloud_ready
    occ maintenance:mode --off >/dev/null
    assert_versions 30 16 16
    assert_nextcloud_status
    assert_restricted_nextcloud_role
    occ user:info "$marker_user" >/dev/null ||
        die "The PostgreSQL 16 database marker was not recovered"
    assert_http_and_webdav nc30-pg16-after-rollback
    occ maintenance:mode --off >/dev/null
    assert_webdav_file_content \
        upgrade_user_a \
        upgrade-user-a-password \
        "$marker_path" \
        "$marker_payload"
    delete_webdav_file \
        upgrade_user_a \
        upgrade-user-a-password \
        "$marker_path"
    assert_webdav_file_missing \
        upgrade_user_a \
        upgrade-user-a-password \
        "$marker_path"
    occ user:delete "$marker_user" >/dev/null
    if occ user:info "$marker_user" >/dev/null 2>&1; then
        die "Could not remove the recovered PostgreSQL 16 test marker"
    fi
    assert_fixture
    occ maintenance:mode --on >/dev/null
    run make restore-finalize CONFIRM=YES
    assert_restore_artifacts_absent
}

checkpoint() {
    local label="$1"
    local expected_nextcloud_major="$2"
    local archive
    local marker_user="checkpoint_marker_nc${expected_nextcloud_major}"

    log "Creating Borg checkpoint after $label"
    occ maintenance:mode --on >/dev/null
    create_checkpoint_archive "$label"
    archive="$CREATED_ARCHIVE"
    CHECKPOINT_ARCHIVES["$expected_nextcloud_major"]="$archive"

    compose exec -T -e OC_PASS=checkpoint-marker-password -u www-data nextcloud \
        php occ user:add --password-from-env "$marker_user" >/dev/null
    compose exec -T -u www-data nextcloud sh -lc \
        'printf "%s\n" "checkpoint mutation" > /var/www/html/data/upgrade_user_a/files/upgrade-fixture/baseline-a.txt'

    log "Restoring the Borg checkpoint after $label"
    run make restore-full ARCHIVE="$archive" CONFIRM=YES
    assert_retained_full_state before_restore
    wait_until "Nextcloud after $label checkpoint restore" \
        "$UPGRADE_E2E_TIMEOUT" nextcloud_ready
    occ maintenance:mode --off >/dev/null
    assert_versions "$expected_nextcloud_major" 16 16
    assert_nextcloud_status
    assert_fixture
    assert_restricted_nextcloud_role
    if occ user:info "$marker_user" >/dev/null 2>&1; then
        die "The database marker survived the $label checkpoint restore"
    fi
    assert_http_and_webdav "checkpoint-nc${expected_nextcloud_major}"
    run make restore-finalize CONFIRM=YES
    assert_restore_artifacts_absent
}

rehearse_nextcloud_major_rollback() {
    local archive_nc31="${CHECKPOINT_ARCHIVES[31]:-}"
    local rollback_marker="nc32_pre_rollback_marker"
    local rollback_marker_path="upgrade-fixture/nc32-retained-marker.txt"
    local rollback_marker_payload="Nextcloud 32 retained HTML marker"

    [[ -n "$archive_nc31" ]] ||
        die "The Nextcloud 31 checkpoint is unavailable for rollback"
    log "Rehearsing Nextcloud 32 to 31 rollback and return to retained 32 state"

    compose exec -T -e OC_PASS=rollback-marker-password -u www-data nextcloud \
        php occ user:add --password-from-env "$rollback_marker" >/dev/null
    compose exec -T -u www-data nextcloud sh -lc \
        'printf "%s\n" "$1" > "/var/www/html/data/upgrade_user_a/files/$2"' \
        sh "$rollback_marker_payload" "$rollback_marker_path"

    compose stop nextcloud >/dev/null
    set_env_value NEXTCLOUD_MAJOR 31
    run make restore-full ARCHIVE="$archive_nc31" CONFIRM=YES
    assert_retained_full_state before_restore
    wait_until "Nextcloud 31 after major rollback" \
        "$UPGRADE_E2E_TIMEOUT" nextcloud_ready
    occ maintenance:mode --off >/dev/null
    assert_versions 31 16 16
    assert_nextcloud_status
    assert_fixture
    assert_restricted_nextcloud_role
    if occ user:info "$rollback_marker" >/dev/null 2>&1; then
        die "The Nextcloud 32 marker survived rollback to Nextcloud 31"
    fi
    assert_http_and_webdav nc31-major-rollback
    occ maintenance:mode --off >/dev/null
    assert_webdav_file_missing \
        upgrade_user_a \
        upgrade-user-a-password \
        "$rollback_marker_path"
    occ maintenance:mode --on >/dev/null

    set_env_value NEXTCLOUD_MAJOR 32
    run make restore-rollback CONFIRM=YES
    assert_retained_full_state replaced_restore
    assert_restore_state_absent before_restore
    wait_until "Nextcloud 32 after restore rollback" \
        "$UPGRADE_E2E_TIMEOUT" nextcloud_ready
    occ maintenance:mode --off >/dev/null
    assert_versions 32 16 16
    assert_nextcloud_status
    occ user:info "$rollback_marker" >/dev/null ||
        die "The retained Nextcloud 32 database marker was not recovered"
    assert_http_and_webdav nc32-after-restore-rollback
    occ maintenance:mode --off >/dev/null
    assert_webdav_file_content \
        upgrade_user_a \
        upgrade-user-a-password \
        "$rollback_marker_path" \
        "$rollback_marker_payload"
    delete_webdav_file \
        upgrade_user_a \
        upgrade-user-a-password \
        "$rollback_marker_path"
    assert_webdav_file_missing \
        upgrade_user_a \
        upgrade-user-a-password \
        "$rollback_marker_path"
    occ user:delete "$rollback_marker" >/dev/null
    if occ user:info "$rollback_marker" >/dev/null 2>&1; then
        die "Could not remove the recovered Nextcloud 32 test marker"
    fi
    assert_fixture
    assert_restricted_nextcloud_role
    occ maintenance:mode --on >/dev/null
    run make restore-finalize CONFIRM=YES
    assert_restore_artifacts_absent
}

upgrade_nextcloud_to() {
    local target_major="$1"
    local status

    log "Upgrading Nextcloud to major $target_major"
    compose stop nextcloud >/dev/null
    set_env_value NEXTCLOUD_MAJOR "$target_major"
    build_nextcloud_service "$target_major"
    run compose up -d --force-recreate nextcloud
    wait_until "Nextcloud $target_major" "$UPGRADE_E2E_TIMEOUT" nextcloud_ready

    status="$(occ status --output=json)"
    if grep -Eq '"needsDbUpgrade"[[:space:]]*:[[:space:]]*true' <<<"$status"; then
        occ upgrade >/dev/null
    fi
    occ maintenance:mode --off >/dev/null
    assert_versions "$target_major" 16 16
    assert_nextcloud_status
    assert_required_apps_enabled

    local occ_commands
    occ_commands="$(occ list)"
    if grep -q 'integrity:check-core' <<<"$occ_commands"; then
        occ integrity:check-core >/dev/null
    fi
    if grep -q 'db:add-missing-columns' <<<"$occ_commands"; then
        occ db:add-missing-columns >/dev/null
    fi
    if grep -q 'db:add-missing-indices' <<<"$occ_commands"; then
        occ db:add-missing-indices >/dev/null
    fi
    if grep -q 'db:add-missing-primary-keys' <<<"$occ_commands"; then
        occ db:add-missing-primary-keys >/dev/null
    fi

    assert_fixture
    assert_restricted_nextcloud_role
    assert_http_and_webdav "nc${target_major}"
    checkpoint "Nextcloud $target_major" "$target_major"
}

assert_no_postgres_version_warning() {
    local checks occ_commands setupchecks_status

    occ_commands="$(occ list)"
    if ! grep -q 'setupchecks' <<<"$occ_commands"; then
        die "Nextcloud 34 does not expose the setupchecks command"
    fi

    setupchecks_status=0
    checks="$(occ setupchecks --output=json 2>&1)" ||
        setupchecks_status=$?
    if ((setupchecks_status != 0 && setupchecks_status != 1)); then
        printf '%s\n' "$checks" >&2
        die "Nextcloud 34 setupchecks exited abnormally with status $setupchecks_status"
    fi

    if ! printf '%s' "$checks" |
        compose exec -T -u www-data nextcloud php -r '
            try {
                $results = json_decode(
                    stream_get_contents(STDIN),
                    true,
                    512,
                    JSON_THROW_ON_ERROR
                );
            } catch (Throwable $exception) {
                fwrite(STDERR, "Invalid setupchecks JSON\n");
                exit(2);
            }

            $supportedDatabase = "OCA\\Settings\\SetupChecks\\SupportedDatabase";
            foreach ($results as $category) {
                if (is_array($category) && array_key_exists($supportedDatabase, $category)) {
                    exit(($category[$supportedDatabase]["severity"] ?? null) === "success" ? 0 : 3);
                }
            }

            fwrite(STDERR, "SupportedDatabase setup check not found\n");
            exit(4);
        ' >/dev/null; then
        printf '%s\n' "$checks" >&2
        die "The final setup checks do not mark PostgreSQL 16 as supported"
    fi

    if ((setupchecks_status == 1)); then
        log "Other non-database setup warnings are present in the disposable HTTP environment"
    fi
}

final_backup_restore() {
    local archive

    log "Validating final PostgreSQL 16 / Nextcloud 34 backup and restore"
    occ maintenance:mode --on >/dev/null
    run compose up -d nginx backups
    wait_until "final HTTP" "$UPGRADE_E2E_TIMEOUT" http_ready

    create_checkpoint_archive "final PostgreSQL 16 / Nextcloud 34"
    archive="$CREATED_ARCHIVE"

    compose exec -T -u www-data nextcloud sh -lc \
        'printf "%s\n" "mutated after final backup" > /var/www/html/data/upgrade_user_a/files/upgrade-fixture/baseline-a.txt'
    compose exec -T -e OC_PASS=final-marker-password -u www-data nextcloud \
        php occ user:add --password-from-env final_backup_marker >/dev/null

    run make restore-full ARCHIVE="$archive" CONFIRM=YES
    assert_retained_full_state before_restore
    wait_until "Nextcloud after final restore" "$UPGRADE_E2E_TIMEOUT" nextcloud_ready
    wait_until "HTTP after final restore" "$UPGRADE_E2E_TIMEOUT" http_ready

    occ maintenance:mode --off >/dev/null
    assert_versions 34 16 16
    assert_nextcloud_status
    assert_fixture
    assert_restricted_nextcloud_role
    if occ user:info final_backup_marker >/dev/null 2>&1; then
        die "The final post-backup database marker survived the restore"
    fi
    [[ -n "$(occ config:system:get data-fingerprint)" ]] ||
        die "Nextcloud data fingerprint was not refreshed after final restore"
    assert_no_postgres_version_warning
    assert_http_and_webdav final-nc34
    run make restore-finalize CONFIRM=YES
    assert_restore_artifacts_absent
    create_normal_archive_and_prune
    assert_recorded_archives_survive
}

main() {
    preflight
    choose_port
    copy_repo_to_workdir
    write_source_env
    cd "$WORKDIR"

    log "Project: $PROJECT_NAME"
    log "Workdir: $WORKDIR"
    log "HTTP port: $NGINX_PORT"

    start_source_stack
    create_fixture
    assert_fixture
    assert_restricted_nextcloud_role
    create_migration_dump

    switch_postgres 16 18
    restore_into_postgres_16
    start_and_validate_nextcloud_30
    rehearse_database_rollback

    checkpoint "PostgreSQL 16 / Nextcloud 30" 30
    upgrade_nextcloud_to 31
    upgrade_nextcloud_to 32
    rehearse_nextcloud_major_rollback
    upgrade_nextcloud_to 33
    upgrade_nextcloud_to 34

    final_backup_restore
    log "Upgrade-path E2E completed successfully"
}

main "$@"
