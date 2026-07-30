#!/usr/bin/env bash
# shellcheck disable=SC2016 # Quoted variables expand inside container shells.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

E2E_TIMEOUT="${E2E_TIMEOUT:-900}"
E2E_VERBOSE="${E2E_VERBOSE:-0}"
KEEP_E2E_WORKDIR="${KEEP_E2E_WORKDIR:-0}"
E2E_NGINX_PORT="${E2E_NGINX_PORT:-}"
E2E_CRON_WAIT_SECONDS="${E2E_CRON_WAIT_SECONDS:-240}"

WORKDIR=""
PROJECT_NAME=""
NGINX_PORT=""
BASE_ARCHIVE=""
SOURCE_DB_ROLE=""
POSTGRES_ADMIN_ROLE=""
CRON_PROBE_EPOCH=""
CRON_PROBE_EXPRESSION=""
NORMAL_ARCHIVE_REGEX='^victoria-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}(-[0-9]{1,9})?[+-][0-9]{4}$'

log() {
    printf '[e2e] %s\n' "$*"
}

die() {
    printf '[e2e] ERROR: %s\n' "$*" >&2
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
                compose logs --no-color --tail=150 \
                    nextcloud postgres backups nginx redis || true
            )
        fi

        log "Destroying disposable stack and its locally built images"
        (
            cd "$WORKDIR"
            compose down -v --remove-orphans --rmi local || true
        )

        if [[ "$KEEP_E2E_WORKDIR" == "1" ]]; then
            log "Keeping workdir for inspection: $WORKDIR"
        else
            rm -rf "$WORKDIR" 2>/dev/null || docker run --rm \
                -v "$(dirname "$WORKDIR"):/cleanup-root" \
                busybox:1.36 \
                sh -c "rm -rf /cleanup-root/$(basename "$WORKDIR")"
        fi
    fi

    exit "$exit_code"
}
trap cleanup EXIT

require_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"
}

preflight() {
    require_cmd docker
    require_cmd curl
    require_cmd tar
    require_cmd sed
    require_cmd awk
    require_cmd make
    require_cmd date
    require_cmd find

    docker compose version >/dev/null
    docker info >/dev/null

    [[ -f "$REPO_ROOT/docker-compose.yml" ]] || die "docker-compose.yml not found"
    [[ -f "$REPO_ROOT/.env.example" ]] || die ".env.example not found"
    [[ -f "$REPO_ROOT/Makefile" ]] || die "Makefile not found"
    [[ -f "$REPO_ROOT/backups/scripts/backup.sh" ]] || die "backup script not found"
    [[ -f "$REPO_ROOT/nginx/nginx.conf" ]] || die "nginx config not found"
    [[ -f "$REPO_ROOT/nginx/scripts/entrypoint.sh" ]] || die "nginx entrypoint not found"
    [[ -f "$REPO_ROOT/nextcloud/hooks/before-starting/10-victoria-config.sh" ]] || die "nextcloud config hook not found"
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
    if [[ -n "$E2E_NGINX_PORT" ]]; then
        NGINX_PORT="$E2E_NGINX_PORT"
        return
    fi

    local port
    for _ in $(seq 1 50); do
        port="$((18080 + RANDOM % 20000))"
        if ! port_in_use "$port"; then
            NGINX_PORT="$port"
            return
        fi
    done

    die "Could not find a free local port"
}

copy_repo_to_workdir() {
    WORKDIR="$(mktemp -d /tmp/victoria-e2e-XXXXXX)"
    PROJECT_NAME="victoria_e2e_$(basename "$WORKDIR" | tr '[:upper:]' '[:lower:]' | tr -cd '[:alnum:]')"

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

write_env() {
    cat >"$WORKDIR/.env" <<EOF
COMPOSE_PROJECT_NAME=$PROJECT_NAME

NGINX_PORT=$NGINX_PORT

NEXTCLOUD_HOSTNAME=localhost
NEXTCLOUD_MAJOR=34
NEXTCLOUD_ADMIN_USER=e2e_admin
NEXTCLOUD_ADMIN_PASSWORD=e2e-admin-password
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
SMTP_NAME=e2e@example.com
SMTP_PASSWORD=e2e-smtp-password
MAIL_FROM_ADDRESS=nextcloud
MAIL_DOMAIN=localhost

POSTGRES_DB=nextcloud
POSTGRES_MAJOR=16
POSTGRES_ADMIN_USER=victoria_e2e_admin
POSTGRES_ADMIN_PASSWORD=e2e-postgres-admin-password
POSTGRES_USER=nextcloud_e2e_app
POSTGRES_PASSWORD=e2e-nextcloud-postgres-password
POSTGRES_HOST=postgres
POSTGRES_DATA_DIR=./postgres/volumes/data-16
POSTGRES_PGDATA=/var/lib/postgresql/16/docker
BACKUP_POSTGRES_MAJOR=16

REDIS_HOST=redis
REDIS_HOST_PORT=6379

RSYSLOG_HOST=rsyslog
RSYSLOG_PORT=514

BACKUP_CRON=0 0 1 1 *
BACKUP_TZ=America/Lima
BACKUP_REQUIRE_MAINTENANCE=1
BORG_REPO=/borgrepo
BORG_PASSPHRASE=e2e-borg-passphrase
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

borg_archive_list() {
    compose run --rm --no-deps backups bash -lc \
        'borg list --short "$BORG_REPO"'
}

single_new_archive() {
    local before="$1"
    local after="$2"
    local expected_regex="$3"
    local label="$4"
    local require_existing="${5:-1}"
    local archive
    local -a new_archives=()

    if [[ "$require_existing" == "1" ]]; then
        while IFS= read -r archive; do
            [[ -n "$archive" ]] || continue
            grep -Fxq -- "$archive" <<<"$after" ||
                die "An existing Borg archive disappeared during $label: $archive"
        done <<<"$before"
    fi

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

configure_timezone_cron_probe() {
    local now target local_expression utc_expression

    now="$(date +%s)"
    target="$(( ((now / 60) + 2) * 60 ))"
    local_expression="$(
        TZ=America/Lima date --date="@${target}" '+%M %H %d %m *'
    )"
    utc_expression="$(
        TZ=UTC date --date="@${target}" '+%M %H %d %m *'
    )"

    [[ "$local_expression" != "$utc_expression" ]] ||
        die "The Lima cron probe accidentally matches the UTC expression"

    CRON_PROBE_EPOCH="$target"
    CRON_PROBE_EXPRESSION="$local_expression"
    set_env_value BACKUP_CRON "$CRON_PROBE_EXPRESSION"
    log "Cron timezone probe: Lima='$local_expression', UTC='$utc_expression'"
    log "Cron timezone target: $(
        TZ=America/Lima date --date="@${target}" --iso-8601=seconds
    )"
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

http_ready() {
    curl -fsS "http://127.0.0.1:${NGINX_PORT}/status.php" >/dev/null
}

nextcloud_ready() {
    compose exec -T -u www-data nextcloud php -r '
        ini_set("default_socket_timeout", "1");
        exit(is_resource(@fsockopen("127.0.0.1", 80)) ? 0 : 1);
    ' >/dev/null 2>&1 &&
        compose exec -T -u www-data nextcloud php occ status >/dev/null 2>&1
}

postgres_ready() {
    compose exec -T postgres sh -lc 'pg_isready --host="$POSTGRES_HOST" --username="$POSTGRES_USER" --dbname="$POSTGRES_DB"' >/dev/null 2>&1
}

redis_ready() {
    compose exec -T redis redis-cli ping 2>/dev/null | grep -q '^PONG$'
}

service_running() {
    local service="$1"
    [[ "$(compose ps --status running --services "$service")" == "$service" ]]
}

nginx_port_published() {
    [[ -n "$(published_ports nginx)" ]]
}

published_ports() {
    local service="$1"
    local container_id

    container_id="$(compose ps -q "$service")"
    [[ -n "$container_id" ]] || return 0

    docker inspect --format \
        '{{range $port, $bindings := .NetworkSettings.Ports}}{{if $bindings}}{{range $bindings}}{{println .HostPort}}{{end}}{{end}}{{end}}' \
        "$container_id"
}

occ() {
    compose exec -T -u www-data nextcloud php occ "$@"
}

postgres_scalar() {
    local sql="$1"

    compose exec -T postgres sh -lc \
        'psql --tuples-only --no-align --username="$POSTGRES_USER" --dbname="$POSTGRES_DB" --command="$1"' \
        sh "$sql" | tr -d '[:space:]'
}

assert_nextcloud_status() {
    local status

    status="$(occ status --output=json)"
    grep -Eq '"installed"[[:space:]]*:[[:space:]]*true' <<<"$status" ||
        die "Nextcloud is not installed"
    grep -Eq '"needsDbUpgrade"[[:space:]]*:[[:space:]]*false' <<<"$status" ||
        die "Nextcloud still requires a database upgrade"
    grep -Eq '"maintenance"[[:space:]]*:[[:space:]]*false' <<<"$status" ||
        die "Nextcloud unexpectedly remains in maintenance mode"
}

record_source_database_role() {
    SOURCE_DB_ROLE="$(occ config:system:get dbuser)"
    POSTGRES_ADMIN_ROLE="$(
        compose exec -T postgres sh -lc 'printf "%s" "$POSTGRES_USER"'
    )"

    [[ "$SOURCE_DB_ROLE" =~ ^[A-Za-z_][A-Za-z0-9_\$]*$ ]] ||
        die "The source Nextcloud database role is not a conventional identifier"
    [[ -n "$POSTGRES_ADMIN_ROLE" ]] ||
        die "Could not determine the PostgreSQL administrative role"
    [[ "$SOURCE_DB_ROLE" != "$POSTGRES_ADMIN_ROLE" ]] ||
        die "The DR fixture must use a dedicated, non-administrative Nextcloud database role"
}

assert_restored_database_role() {
    local actual_db_role role_attributes table_owner

    actual_db_role="$(occ config:system:get dbuser)"
    [[ "$actual_db_role" == "$SOURCE_DB_ROLE" ]] ||
        die "Expected restored database role $SOURCE_DB_ROLE, got ${actual_db_role:-missing}"

    table_owner="$(
        postgres_scalar \
            "SELECT tableowner FROM pg_tables WHERE schemaname = 'public' AND tablename = 'oc_users';"
    )"
    [[ "$table_owner" == "$SOURCE_DB_ROLE" ]] ||
        die "Expected oc_users owner $SOURCE_DB_ROLE, got ${table_owner:-missing}"

    role_attributes="$(
        postgres_scalar "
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
            WHERE rolname = '$SOURCE_DB_ROLE';
        "
    )"
    [[ "$role_attributes" == "t|f|f|f|f|f|t|t|0" ]] ||
        die "The restored Nextcloud role is not a restricted login: ${role_attributes:-missing}"
}

retained_database_count() {
    local suffix="$1"

    postgres_scalar \
        "SELECT count(*) FROM pg_database WHERE datname = 'nextcloud_victoria_${suffix}';"
}

assert_restore_workspace_empty() {
    [[ -d backups/restore/workspace ]] ||
        die "The fixed restore workspace is missing"
    [[ -z "$(find backups/restore/workspace -mindepth 1 -print -quit)" ]] ||
        die "The fixed restore workspace was not cleaned"
}

assert_restore_artifacts_absent() {
    local suffix path_suffix retained_path

    for suffix in before_restore replaced_restore; do
        [[ "$(retained_database_count "$suffix")" == "0" ]] ||
            die "A retained database still exists after finalization: $suffix"
        path_suffix="${suffix//_/-}"
        retained_path="nextcloud/volumes/html.victoria-${path_suffix}"
        [[ ! -e "$retained_path" ]] ||
            die "A retained HTML state still exists after finalization: $retained_path"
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

assert_occ_config() {
    local expected="$1"
    shift

    local key="$*"
    local actual

    actual="$(occ config:system:get "$@")" ||
        die "Could not read Nextcloud config: $key"
    [[ "$actual" == "$expected" ]] ||
        die "Expected Nextcloud config $key=$expected, got: $actual"
}

create_nextcloud_fixture() {
    log "Creating Nextcloud test users and files"

    occ group:add e2e_group >/dev/null 2>&1 || true
    compose exec -T -e OC_PASS=e2e-user-a-password -u www-data nextcloud \
        php occ user:add --password-from-env --group=e2e_group e2e_user_a >/dev/null
    compose exec -T -e OC_PASS=e2e-user-b-password -u www-data nextcloud \
        php occ user:add --password-from-env --group=e2e_group e2e_user_b >/dev/null

    compose exec -T -u www-data nextcloud mkdir -p \
        /var/www/html/data/e2e_user_a/files/e2e-folder \
        /var/www/html/data/e2e_user_b/files/e2e-folder

    compose exec -T -u www-data nextcloud sh -lc \
        'printf "%s\n" "baseline user a" > /var/www/html/data/e2e_user_a/files/e2e-folder/baseline-a.txt'
    compose exec -T -u www-data nextcloud sh -lc \
        'printf "%s\n" "baseline user b" > "/var/www/html/data/e2e_user_b/files/e2e-folder/file with spaces.txt"'

    occ files:scan --all >/dev/null
}

assert_nextcloud_fixture() {
    log "Validating Nextcloud test data"

    local user_info

    compose exec -T -u www-data nextcloud sh -lc \
        'grep -qx "baseline user a" /var/www/html/data/e2e_user_a/files/e2e-folder/baseline-a.txt'
    compose exec -T -u www-data nextcloud sh -lc \
        'grep -qx "baseline user b" "/var/www/html/data/e2e_user_b/files/e2e-folder/file with spaces.txt"'

    user_info="$(occ user:info e2e_user_a)"
    grep -Eq '^[[:space:]]*-[[:space:]]+e2e_group[[:space:]]*$' \
        <<<"$user_info" ||
        die "e2e_user_a is missing from e2e_group"
    user_info="$(occ user:info e2e_user_b)"
    grep -Eq '^[[:space:]]*-[[:space:]]+e2e_group[[:space:]]*$' \
        <<<"$user_info" ||
        die "e2e_user_b is missing from e2e_group"
}

assert_capabilities() {
    log "Validating service capabilities and configuration"

    local capabilities nextcloud_major postgres_server_version_num
    local postgres_server_major backup_client_major

    capabilities="$(
        curl -fsS -u e2e_admin:e2e-admin-password \
            -H 'OCS-APIRequest: true' \
            "http://127.0.0.1:${NGINX_PORT}/ocs/v1.php/cloud/capabilities?format=json"
    )"
    grep -q '"capabilities"' <<<"$capabilities" ||
        die "Nextcloud capabilities endpoint returned no capabilities"

    nextcloud_major="$(
        occ status --output=json |
            sed -nE 's/.*"version":"([0-9]+)\..*/\1/p'
    )"
    [[ "$nextcloud_major" == "34" ]] ||
        die "Expected Nextcloud major 34, got: ${nextcloud_major:-unknown}"

    postgres_server_version_num="$(
        compose exec -T postgres sh -lc \
            'psql --tuples-only --no-align --username="$POSTGRES_USER" --dbname="$POSTGRES_DB" --command="SHOW server_version_num"' |
            tr -d '[:space:]'
    )"
    [[ "$postgres_server_version_num" =~ ^[0-9]+$ ]] ||
        die "Could not determine PostgreSQL server version: ${postgres_server_version_num:-unknown}"
    postgres_server_major="$((postgres_server_version_num / 10000))"
    [[ "$postgres_server_major" == "16" ]] ||
        die "Expected PostgreSQL server major 16, got: $postgres_server_major"

    backup_client_major="$(
        compose run --rm --no-deps -T --entrypoint pg_dump backups --version |
            sed -nE 's/^pg_dump \(PostgreSQL\) ([0-9]+).*/\1/p'
    )"
    [[ "$backup_client_major" == "16" ]] ||
        die "Expected backup pg_dump major 16, got: ${backup_client_major:-unknown}"

    assert_occ_config "redis" redis host
    assert_occ_config "6379" redis port
    assert_occ_config "\\OC\\Memcache\\Redis" memcache.locking
    assert_occ_config "http" overwriteprotocol
    assert_occ_config "localhost:${NGINX_PORT}" overwritehost
    assert_occ_config "es" default_language
    assert_occ_config "es_PE" default_locale
    assert_occ_config "PE" default_phone_region
    assert_occ_config "America/Lima" default_timezone
    assert_occ_config "7" maintenance_window_start
    assert_occ_config "localhost" mail_smtphost
    assert_occ_config "587" mail_smtpport
    assert_occ_config "tls" mail_smtpsecure
    assert_occ_config "nextcloud" mail_from_address
    assert_occ_config "localhost" mail_domain

    [[ -n "$(published_ports nginx)" ]] || die "Nginx port is not published"

    local service
    for service in nextcloud postgres redis rsyslog backups; do
        if [[ -n "$(published_ports "$service")" ]]; then
            die "Service unexpectedly publishes a host port: $service"
        fi
    done

    assert_network_topology
}

assert_network_topology() {
    log "Validating Docker network topology"

    local container_id networks

    container_id="$(compose ps -q nextcloud)"
    networks="$(docker inspect --format '{{range $name, $_ := .NetworkSettings.Networks}}{{println $name}}{{end}}' "$container_id")"
    if ! grep -qx "${PROJECT_NAME}_victoria-internal" <<<"$networks"; then
        die "Nextcloud is not attached to ${PROJECT_NAME}_victoria-internal. Networks: ${networks//$'\n'/, }"
    fi
    if ! grep -qx "${PROJECT_NAME}_victoria-egress" <<<"$networks"; then
        die "Nextcloud is not attached to ${PROJECT_NAME}_victoria-egress. Networks: ${networks//$'\n'/, }"
    fi

    container_id="$(compose ps -q postgres)"
    networks="$(docker inspect --format '{{range $name, $_ := .NetworkSettings.Networks}}{{println $name}}{{end}}' "$container_id")"
    if ! grep -qx "${PROJECT_NAME}_victoria-internal" <<<"$networks"; then
        die "PostgreSQL is not attached to ${PROJECT_NAME}_victoria-internal. Networks: ${networks//$'\n'/, }"
    fi
    if grep -qx "${PROJECT_NAME}_victoria-egress" <<<"$networks"; then
        die "PostgreSQL should not be attached to the egress network"
    fi
}

assert_webdav() {
    log "Validating restored WebDAV authentication and file operations"

    local fetched response_code
    local payload="Victoria disaster-recovery WebDAV probe"
    local remote_url
    remote_url="http://127.0.0.1:${NGINX_PORT}/remote.php/dav/files/e2e_user_a/e2e-dr-probe.txt"

    assert_webdav_file_content \
        e2e_user_a \
        e2e-user-a-password \
        e2e-folder/baseline-a.txt \
        "baseline user a"
    assert_webdav_file_content \
        e2e_user_b \
        e2e-user-b-password \
        e2e-folder/file%20with%20spaces.txt \
        "baseline user b"

    curl -fsS --user 'e2e_user_a:e2e-user-a-password' \
        --request PUT \
        --data-binary "$payload" \
        "$remote_url" \
        >/dev/null
    fetched="$(
        curl -fsS --user 'e2e_user_a:e2e-user-a-password' "$remote_url"
    )"
    [[ "$fetched" == "$payload" ]] ||
        die "The restored WebDAV payload did not round-trip"
    curl -fsS --user 'e2e_user_a:e2e-user-a-password' \
        --request DELETE \
        "$remote_url" \
        >/dev/null
    response_code="$(
        curl -sS --output /dev/null --write-out '%{http_code}' \
            --user 'e2e_user_a:e2e-user-a-password' \
            "$remote_url"
    )"
    [[ "$response_code" == "404" ]] ||
        die "Expected WebDAV 404 after DELETE, got $response_code"
}

run_manual_backup() {
    log "Running manual backup"

    local after_archives before_archives guard_output

    compose stop backups >/dev/null
    if guard_output="$(compose run --rm backups backup-now 2>&1)"; then
        die "Backup succeeded without Nextcloud maintenance mode"
    fi
    grep -Fxq \
        'Refusing a potentially inconsistent backup: enable Nextcloud maintenance mode first.' \
        <<<"$guard_output" || {
        printf '%s\n' "$guard_output" >&2
        die "Backup failed for a reason other than the maintenance-mode guard"
    }
    occ maintenance:mode --on >/dev/null
    compose run --rm backups bash -lc 'borg break-lock "$BORG_REPO"' >/dev/null 2>&1 || true
    before_archives="$(borg_archive_list)"
    run make backup
    after_archives="$(borg_archive_list)"
    BASE_ARCHIVE="$(
        single_new_archive \
            "$before_archives" \
            "$after_archives" \
            "$NORMAL_ARCHIVE_REGEX" \
            "manual backup"
    )"

    compose run --rm backups bash -lc \
        'borg list "$BORG_REPO::'"$BASE_ARCHIVE"'" | grep -q "postgres-nextcloud.dump"'
    compose run --rm backups bash -lc \
        'borg list "$BORG_REPO::'"$BASE_ARCHIVE"'" | grep -q "source/nextcloud"'

    configure_timezone_cron_probe
    run compose up -d --force-recreate backups
    wait_until "backup scheduler after cron reconfiguration" \
        60 \
        service_running \
        backups
}

wait_for_cron_backup() {
    log "Waiting for cron-created backup in the configured Lima minute"

    local after_archives before_archives completion_epoch
    local initial_log_count final_log_count start elapsed

    [[ "$CRON_PROBE_EPOCH" =~ ^[0-9]+$ ]] ||
        die "The cron timezone probe was not configured"
    before_archives="$(borg_archive_list)"
    initial_log_count="$(
        compose exec -T backups sh -lc \
            'grep -c "Backup archive .* completed" /var/log/victoria-backups/backup.log 2>/dev/null || true'
    )"
    start="$(date +%s)"

    while true; do
        final_log_count="$(
            compose exec -T backups sh -lc \
                'grep -c "Backup archive .* completed" /var/log/victoria-backups/backup.log 2>/dev/null || true'
        )"
        if (( final_log_count > initial_log_count )); then
            break
        fi

        elapsed="$(( $(date +%s) - start ))"
        if (( elapsed >= E2E_CRON_WAIT_SECONDS )); then
            die "Timed out waiting for cron backup"
        fi
        sleep 10
    done

    completion_epoch="$(date +%s)"
    (( completion_epoch >= CRON_PROBE_EPOCH )) ||
        die "Cron backup completed before the Lima target minute"
    after_archives="$(borg_archive_list)"
    BASE_ARCHIVE="$(
        single_new_archive \
            "$before_archives" \
            "$after_archives" \
            "$NORMAL_ARCHIVE_REGEX" \
            "Lima timezone cron backup" \
            0
    )"
    compose exec -T backups sh -lc \
        'grep -Fq "Backup archive $1 completed" /var/log/victoria-backups/backup.log' \
        sh "$BASE_ARCHIVE"
    occ maintenance:mode --off >/dev/null
}

mutate_data_after_backup() {
    log "Mutating data after baseline backup"

    compose exec -T -e OC_PASS=post-backup-user-password -u www-data nextcloud \
        php occ user:add --password-from-env e2e_post_backup_user >/dev/null
    occ user:info e2e_post_backup_user >/dev/null
    compose exec -T -u www-data nextcloud sh -lc \
        'printf "%s\n" "mutated user a" > /var/www/html/data/e2e_user_a/files/e2e-folder/baseline-a.txt'
    compose exec -T -u www-data nextcloud sh -lc \
        'rm -f "/var/www/html/data/e2e_user_b/files/e2e-folder/file with spaces.txt"'
    occ files:scan --all >/dev/null
}

reset_disaster_recovery_state() {
    local utility_image="$1"

    [[ "$utility_image" =~ ^(sha256:)?[A-Fa-f0-9]{12,64}$ ]] ||
        die "Could not resolve the disposable backup utility image"

    run docker run --rm --entrypoint bash \
        -v "$WORKDIR/postgres/volumes:/victoria-reset/postgres" \
        -v "$WORKDIR/nextcloud/volumes:/victoria-reset/nextcloud" \
        -v "$WORKDIR/redis/volumes:/victoria-reset/redis" \
        "$utility_image" \
        -lc '
            set -euo pipefail
            rm -rf -- \
                /victoria-reset/postgres/data-16 \
                /victoria-reset/nextcloud/html \
                /victoria-reset/redis/data
            mkdir -p -- \
                /victoria-reset/postgres/data-16 \
                /victoria-reset/nextcloud/html \
                /victoria-reset/redis/data
            for target in \
                /victoria-reset/postgres/data-16 \
                /victoria-reset/nextcloud/html \
                /victoria-reset/redis/data; do
                if [[ -n "$(find "$target" -mindepth 1 -print -quit)" ]]; then
                    printf "Reset target is not empty: %s\n" "$target" >&2
                    exit 1
                fi
            done
        '
}

prepare_empty_disaster_recovery_target() {
    local public_table_count redis_size role_count server_version_num
    local utility_image

    log "Replacing PostgreSQL, Nextcloud HTML, and Redis with empty DR targets"
    compose exec -T redis redis-cli SET victoria:e2e:discard-before-dr 1 \
        >/dev/null
    [[ "$(
        compose exec -T redis redis-cli --raw GET victoria:e2e:discard-before-dr
    )" == "1" ]] ||
        die "Could not create the pre-DR Redis marker"

    utility_image="$(compose images -q backups | sed -n '1p')"
    run compose down --remove-orphans
    reset_disaster_recovery_state "$utility_image"
    set_env_value POSTGRES_USER nextcloud_empty_dr_target

    run compose up -d rsyslog redis postgres
    wait_until "fresh PostgreSQL 16 target" "$E2E_TIMEOUT" postgres_ready
    wait_until "empty Redis target" "$E2E_TIMEOUT" redis_ready

    server_version_num="$(postgres_scalar 'SHOW server_version_num;')"
    [[ "$server_version_num" =~ ^16[0-9]{4}$ ]] ||
        die "Expected a fresh PostgreSQL 16 target, got ${server_version_num:-unknown}"
    public_table_count="$(
        postgres_scalar \
            "SELECT count(*) FROM pg_tables WHERE schemaname = 'public';"
    )"
    [[ "$public_table_count" == "0" ]] ||
        die "The fresh PostgreSQL target unexpectedly contains public tables"
    role_count="$(
        postgres_scalar \
            "SELECT count(*) FROM pg_roles WHERE rolname = '$SOURCE_DB_ROLE';"
    )"
    [[ "$role_count" == "0" ]] ||
        die "The source Nextcloud role survived the PostgreSQL reset"

    redis_size="$(compose exec -T redis redis-cli --raw DBSIZE | tr -d '[:space:]')"
    [[ "$redis_size" == "0" ]] ||
        die "The disaster-recovery Redis target is not empty"
    compose exec -T redis redis-cli \
        SET victoria:e2e:stale-on-restore stale-cache-value \
        >/dev/null
    [[ "$(
        compose exec -T redis redis-cli --raw \
            GET victoria:e2e:stale-on-restore
    )" == "stale-cache-value" ]] ||
        die "Could not create the stale Redis restore marker"

    run compose run --rm --no-deps -T backups \
        bash -lc 'borg info "$BORG_REPO::$1" >/dev/null' \
        sh "$BASE_ARCHIVE"
}

rollback_database_count() {
    postgres_scalar \
        "SELECT count(*) FROM pg_database WHERE datname = 'nextcloud_victoria_before_restore';"
}

restore_full_and_validate() {
    local status

    log "Restoring the Borg archive into the empty DR target: $BASE_ARCHIVE"
    run make restore-full ARCHIVE="$BASE_ARCHIVE" CONFIRM=YES
    assert_restore_workspace_empty
    [[ ! -e nextcloud/volumes/html.victoria-before-restore ]] ||
        die "An empty DR HTML target was unexpectedly retained"
    [[ ! -e nextcloud/volumes/html.victoria-replaced-restore ]] ||
        die "An unexpected replaced HTML state exists after fresh DR"
    [[ -z "$(
        compose exec -T redis redis-cli --raw \
            GET victoria:e2e:stale-on-restore
    )" ]] ||
        die "restore-full did not clear stale Redis state"

    wait_until "Nextcloud after restore" "$E2E_TIMEOUT" nextcloud_ready
    [[ "$(rollback_database_count)" == "1" ]] ||
        die "The pre-restore database was not retained for rollback"

    compose stop backups >/dev/null
    occ maintenance:mode --off >/dev/null
    wait_until "HTTP after disaster recovery" "$E2E_TIMEOUT" http_ready

    assert_nextcloud_status
    assert_nextcloud_fixture
    if occ user:info e2e_post_backup_user >/dev/null 2>&1; then
        die "The post-backup database marker survived the full restore"
    fi
    [[ -n "$(occ config:system:get data-fingerprint)" ]] ||
        die "Nextcloud data fingerprint was not refreshed after restore"
    assert_restored_database_role
    assert_capabilities
    assert_webdav

    [[ "$(rollback_database_count)" == "1" ]] ||
        die "Deep checks removed the retained rollback database too early"

    occ maintenance:mode --on >/dev/null
    status="$(occ status --output=json)"
    grep -Eq '"maintenance"[[:space:]]*:[[:space:]]*true' <<<"$status" ||
        die "Could not re-enable maintenance mode before restore finalization"

    run make restore-finalize CONFIRM=YES
    [[ "$(rollback_database_count)" == "0" ]] ||
        die "restore-finalize did not delete the retained rollback database"
    assert_restore_artifacts_absent
}

deploy_stack() {
    log "Building and starting disposable stack"
    cd "$WORKDIR"

    if [[ "$E2E_VERBOSE" == "1" ]]; then
        run compose build --progress=plain
    else
        run compose build
    fi

    run compose up -d

    wait_until "nginx port published" 60 nginx_port_published
    wait_until "nginx/nextcloud HTTP" "$E2E_TIMEOUT" http_ready
    wait_until "Nextcloud occ status" "$E2E_TIMEOUT" nextcloud_ready
    wait_until "PostgreSQL readiness" "$E2E_TIMEOUT" postgres_ready
    wait_until "Redis readiness" "$E2E_TIMEOUT" redis_ready
    wait_until "rsyslog running" "$E2E_TIMEOUT" service_running rsyslog
    wait_until "backups running" "$E2E_TIMEOUT" service_running backups
}

main() {
    preflight
    choose_port
    copy_repo_to_workdir
    write_env

    log "Project: $PROJECT_NAME"
    log "Nginx port: $NGINX_PORT"

    deploy_stack
    assert_nextcloud_status
    create_nextcloud_fixture
    assert_nextcloud_fixture
    assert_capabilities
    record_source_database_role
    run_manual_backup
    wait_for_cron_backup
    mutate_data_after_backup
    prepare_empty_disaster_recovery_target
    restore_full_and_validate

    log "E2E disaster-recovery test completed successfully"
}

main "$@"
