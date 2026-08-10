#!/usr/bin/env bash
# shellcheck disable=SC2016 # Single-quoted snippets expand inside containers.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

E2E_TIMEOUT="${E2E_TIMEOUT:-900}"
E2E_VERBOSE="${E2E_VERBOSE:-0}"
KEEP_E2E_WORKDIR="${KEEP_E2E_WORKDIR:-0}"
E2E_NGINX_PORT="${E2E_NGINX_PORT:-}"
E2E_BACKUP_CRON_WAIT_SECONDS="${E2E_BACKUP_CRON_WAIT_SECONDS:-240}"
E2E_NEXTCLOUD_CRON_WAIT_SECONDS="${E2E_NEXTCLOUD_CRON_WAIT_SECONDS:-120}"

readonly EXPECTED_NEXTCLOUD_VERSION='34.0.2'
readonly EXPECTED_POSTGRES_VERSION='18.4'
readonly EXPECTED_REDIS_VERSION='7.4.10'
readonly EXPECTED_NGINX_VERSION='1.30.4'

WORKDIR=""
PROJECT_NAME=""
NGINX_PORT=""
BASE_ARCHIVE=""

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
    [[ -n "$WORKDIR" && -n "$PROJECT_NAME" ]] || die 'Disposable Compose project is not initialized.'
    docker compose \
        --project-directory "$WORKDIR" \
        --env-file "$WORKDIR/.env" \
        --project-name "$PROJECT_NAME" \
        "$@"
}

make_in_workdir() {
    make --directory="$WORKDIR" --no-print-directory "$@"
}

cleanup() {
    local exit_code=$?

    if [[ -n "$WORKDIR" && -d "$WORKDIR" ]]; then
        if [[ $exit_code -ne 0 ]]; then
            log "Collecting diagnostics from $WORKDIR"
            compose ps || true
            compose logs --no-color --tail=200 || true
        fi

        log "Destroying disposable stack"
        compose down -v --remove-orphans || true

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

    docker compose version >/dev/null
    docker info >/dev/null

    [[ -f "$REPO_ROOT/docker-compose.yml" ]] || die "docker-compose.yml not found"
    [[ -f "$REPO_ROOT/.env.example" ]] || die ".env.example not found"
    [[ -f "$REPO_ROOT/Makefile" ]] || die "Makefile not found"
    [[ -f "$REPO_ROOT/backups/scripts/backup.sh" ]] || die "backup script not found"
    [[ -f "$REPO_ROOT/nginx/nginx.conf" ]] || die "nginx config not found"
    [[ ! -e "$REPO_ROOT/nginx/nginx-https.conf" ]] || die "container HTTPS config must not exist"
    [[ -f "$REPO_ROOT/nginx/scripts/entrypoint.sh" ]] || die "nginx entrypoint not found"
    [[ -f "$REPO_ROOT/nextcloud/hooks/before-starting/10-victoria-config.sh" ]] || die "nextcloud config hook not found"
    [[ -f "$REPO_ROOT/postgres/scripts/init-nextcloud-role.sh" ]] || die "PostgreSQL role init script not found"
    [[ -f "$REPO_ROOT/scripts/preflight.sh" ]] || die "preflight script not found"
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
            --exclude='./nginx/volumes/*' \
            --exclude='./backups/volumes/*' \
            --exclude='./backups/exports/*' \
            --exclude='./backups/restore/*' \
            -cf - .
    ) | (
        cd "$WORKDIR"
        tar -xf -
    )

    # restore.sh requires a repository marker; this is not a real Git repository.
    mkdir "$WORKDIR/.git"
}

set_env() {
    local key="$1"
    local value="$2"
    local env_file="$WORKDIR/.env"
    local temporary="$env_file.tmp"
    local count

    count="$(grep -c "^${key}=" "$env_file" || true)"
    [[ "$count" == '1' ]] || die "Expected exactly one $key entry in .env.example"
    awk -v wanted="$key" -v replacement="$value" '
        index($0, wanted "=") == 1 { print wanted "=" replacement; next }
        { print }
    ' "$env_file" >"$temporary"
    mv "$temporary" "$env_file"
    chmod 0600 "$env_file"
}

write_env() {
    cp "$WORKDIR/.env.example" "$WORKDIR/.env"
    chmod 0600 "$WORKDIR/.env"

    set_env COMPOSE_PROJECT_NAME "$PROJECT_NAME"
    set_env NGINX_BIND_ADDRESS '127.0.0.1'
    set_env NGINX_PORT "$NGINX_PORT"
    set_env NEXTCLOUD_HOSTNAME 'localhost'
    set_env NEXTCLOUD_ADMIN_USER 'e2e_admin'
    set_env NEXTCLOUD_ADMIN_PASSWORD 'e2e-admin-password'
    set_env NEXTCLOUD_TRUSTED_DOMAINS 'localhost 127.0.0.1'
    set_env NEXTCLOUD_OVERWRITE_PROTOCOL 'http'
    set_env NEXTCLOUD_OVERWRITE_HOST "localhost:$NGINX_PORT"
    set_env NEXTCLOUD_OVERWRITE_CLI_URL "http://localhost:$NGINX_PORT"
    set_env SMTP_HOST 'localhost'
    set_env SMTP_NAME 'e2e@example.com'
    set_env SMTP_PASSWORD 'e2e-smtp-password'
    set_env MAIL_DOMAIN 'localhost'
    set_env POSTGRES_ADMIN_USER 'victoria_e2e_admin'
    set_env POSTGRES_ADMIN_PASSWORD 'e2e-postgres-admin-password'
    set_env POSTGRES_APP_USER 'nextcloud_e2e'
    set_env POSTGRES_APP_PASSWORD 'e2e-postgres-app-password'
    set_env BACKUP_CRON '* * * * *'
    set_env BORG_PASSPHRASE 'e2e-borg-passphrase'
    set_env BORG_KEEP_WITHIN '1d'
    set_env BORG_MAX_ARCHIVES '64'

    if grep -Eq '^[A-Za-z_][A-Za-z0-9_]*=.*change-me' "$WORKDIR/.env"; then
        die 'Disposable environment still contains a change-me placeholder.'
    fi
}

validate_disposable_config() {
    log 'Validating disposable Compose configuration and version policy'
    run bash "$WORKDIR/scripts/preflight.sh" \
        --env-file "$WORKDIR/.env" \
        --allow-development-placement

    local services
    services="$(compose config --services)"
    grep -qx 'nextcloud-cron' <<<"$services" || die 'nextcloud-cron is missing from Compose.'
    if grep -qx 'certbot' <<<"$services"; then
        die 'certbot must not exist in the Compose runtime.'
    fi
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

service_healthy() {
    local service="$1"
    local container_id

    container_id="$(compose ps -q "$service")"
    [[ -n "$container_id" ]] || return 1
    [[ "$(docker inspect --format '{{.State.Health.Status}}' "$container_id")" == 'healthy' ]]
}

nginx_port_published() {
    [[ -n "$(published_ports nginx)" ]]
}

published_ports() {
    local service="$1"
    local container_id raw_ports port

    container_id="$(compose ps -q "$service")"
    [[ -n "$container_id" ]] || return 0

    raw_ports="$(docker inspect --format \
        '{{range $port, $bindings := .NetworkSettings.Ports}}{{if $bindings}}{{range $bindings}}{{.HostPort}} {{end}}{{end}}{{end}}' \
        "$container_id")"
    for port in $raw_ports; do
        printf '%s\n' "$port"
    done
}

occ() {
    compose exec -T -u www-data nextcloud php occ "$@"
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

    compose exec -T -u www-data nextcloud sh -lc \
        'grep -qx "baseline user a" /var/www/html/data/e2e_user_a/files/e2e-folder/baseline-a.txt'
    compose exec -T -u www-data nextcloud sh -lc \
        'grep -qx "baseline user b" "/var/www/html/data/e2e_user_b/files/e2e-folder/file with spaces.txt"'

    occ user:info e2e_user_a >/dev/null
    occ user:info e2e_user_b >/dev/null
    if occ user:info e2e_after_backup >/dev/null 2>&1; then
        die 'Restore retained the post-backup database marker user.'
    fi
}

assert_stack_available() {
    local service

    wait_until 'Nginx/Nextcloud HTTP availability' "$E2E_TIMEOUT" http_ready
    wait_until 'Nextcloud occ availability' "$E2E_TIMEOUT" nextcloud_ready
    for service in nginx nextcloud nextcloud-cron postgres redis rsyslog backups; do
        wait_until "$service health after restore transition" "$E2E_TIMEOUT" \
            service_healthy "$service"
    done
}

assert_restore_artifacts_cleaned() {
    local temporary_databases

    [[ ! -e "$WORKDIR/backups/restore/active" && \
       ! -L "$WORKDIR/backups/restore/active" ]] || \
        die 'Restore active state remains after cleanup.'
    if find "$WORKDIR/nextcloud/volumes" -maxdepth 1 \
        -name '.victoria-restore-*' -print -quit | grep -q .; then
        die 'A staged Nextcloud restore tree remains after cleanup.'
    fi
    if find "$WORKDIR/backups/restore/work" -mindepth 1 -print -quit | grep -q .; then
        die 'A restore work directory remains after cleanup.'
    fi

    temporary_databases="$(compose exec -T postgres sh -ec '
        psql --username="$POSTGRES_USER" --dbname="${POSTGRES_ADMIN_DB:-postgres}" \
            --set=ON_ERROR_STOP=1 --no-align --tuples-only \
            --command="SELECT datname FROM pg_database WHERE datname LIKE '\''victoria_restore_r%'\'' OR datname LIKE '\''victoria_previous_r%'\'';"
    ')"
    [[ -z "$temporary_databases" ]] || \
        die "Temporary restore databases remain after cleanup: $temporary_databases"
}

assert_capabilities() {
    log "Validating service capabilities and configuration"

    local capabilities
    capabilities="$(curl -fsS -u e2e_admin:e2e-admin-password \
        -H 'OCS-APIRequest: true' \
        "http://127.0.0.1:${NGINX_PORT}/ocs/v1.php/cloud/capabilities?format=json")"
    grep -q '"capabilities"' <<<"$capabilities" || \
        die 'Nextcloud capabilities response is missing the capabilities object.'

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
    [[ "$(compose exec -T backups cat /etc/timezone)" == 'America/Lima' ]] || \
        die 'The backup cron container did not apply BACKUP_TZ.'
    [[ "$(compose exec -T backups printenv BORG_KEEP_WITHIN)" == '1d' ]] || \
        die 'The backup container did not apply BORG_KEEP_WITHIN.'
    [[ "$(compose exec -T backups printenv BORG_MAX_ARCHIVES)" == '64' ]] || \
        die 'The backup container did not apply BORG_MAX_ARCHIVES.'

    mapfile -t nginx_ports < <(published_ports nginx)
    (( ${#nginx_ports[@]} == 1 )) || die "Nginx must publish exactly one host port."
    [[ "${nginx_ports[0]}" == "$NGINX_PORT" ]] || \
        die "Expected Nginx host port $NGINX_PORT, got ${nginx_ports[0]}"

    local nginx_container nginx_binding
    nginx_container="$(compose ps -q nginx)"
    nginx_binding="$(docker port "$nginx_container" 80/tcp)"
    [[ "$nginx_binding" == "127.0.0.1:$NGINX_PORT" ]] || \
        die "Nginx is not bound only to loopback: $nginx_binding"
    if docker port "$nginx_container" 443/tcp >/dev/null 2>&1; then
        die 'The repository Nginx unexpectedly publishes 443/tcp.'
    fi
    if compose exec -T nginx nginx -T 2>&1 | \
        grep -Eqi 'listen[[:space:]]+443|ssl_certificate|letsencrypt|acme-challenge'; then
        die 'TLS or ACME configuration remains in the repository Nginx runtime.'
    fi

    local service
    for service in nextcloud nextcloud-cron postgres redis rsyslog backups; do
        if [[ -n "$(published_ports "$service")" ]]; then
            die "Service unexpectedly publishes a host port: $service"
        fi
    done

    local rsyslog_logs
    rsyslog_logs="$(compose logs --no-color rsyslog 2>&1)"
    if grep -Eqi 'Framing Error|invalid octet count|open error: Permission denied' <<<"$rsyslog_logs"; then
        die 'Rsyslog reported framing or file-permission errors.'
    fi
    compose exec -T rsyslog sh -ec \
        'find /var/log/remote -type f -name rsyslogd.log -size +0c -print -quit | grep -q .' || \
        die 'Rsyslog did not persist any forwarded PostgreSQL message.'

    assert_network_topology
}

assert_real_borg_ceiling() {
    log 'Validating the archive ceiling with a disposable real Borg repository'

    compose run --rm -T --no-deps \
        -e BORG_REPO=/tmp/victoria-ceiling-repo \
        -e BORG_MAX_ARCHIVES=3 \
        backups bash -Eeuo pipefail -c '
            source_root=/tmp/victoria-ceiling-source
            mkdir -p "$source_root"
            borg init --encryption=repokey "$BORG_REPO"

            for day in 06 07 08 09 10; do
                printf "%s\n" "$day" >"$source_root/value"
                borg create \
                    "$BORG_REPO::victoria-2026-08-${day}T03-00-00-0500" \
                    "$source_root"
            done

            /usr/local/bin/retention.sh >/dev/null
            archive_count="$(
                borg list \
                    --glob-archives "victoria-*" \
                    --format "{archive}{NL}" \
                    "$BORG_REPO" | wc -l
            )"
            [[ "$archive_count" == 3 ]]
            borg info "$BORG_REPO::victoria-2026-08-10T03-00-00-0500" >/dev/null
        '
}

assert_runtime_versions_and_roles() {
    log 'Validating pinned runtime versions and PostgreSQL role separation'

    local actual
    actual="$(occ status | awk -F': ' '/versionstring:/ { print $2; exit }')"
    [[ "$actual" == "$EXPECTED_NEXTCLOUD_VERSION" ]] || \
        die "Expected Nextcloud $EXPECTED_NEXTCLOUD_VERSION, got $actual"

    actual="$(compose exec -T postgres postgres --version)"
    grep -Fq "(PostgreSQL) $EXPECTED_POSTGRES_VERSION" <<<"$actual" || \
        die "Unexpected PostgreSQL version: $actual"

    actual="$(compose exec -T backups psql --version)"
    grep -Fq "(PostgreSQL) $EXPECTED_POSTGRES_VERSION" <<<"$actual" || \
        die "Unexpected backup client version: $actual"

    actual="$(compose exec -T redis redis-server --version)"
    grep -Fq "v=$EXPECTED_REDIS_VERSION" <<<"$actual" || \
        die "Unexpected Redis version: $actual"

    actual="$(compose exec -T nginx nginx -v 2>&1)"
    grep -Fq "nginx/$EXPECTED_NGINX_VERSION" <<<"$actual" || \
        die "Unexpected Nginx version: $actual"

    actual="$(compose exec -T postgres sh -ec '
        owner="$(psql --username="$POSTGRES_USER" --dbname="$POSTGRES_DB" --no-align --tuples-only \
            --command="SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = current_database();")"
        app_super="$(psql --username="$POSTGRES_USER" --dbname="$POSTGRES_DB" --no-align --tuples-only \
            --command="SELECT rolsuper FROM pg_roles WHERE rolname = '\''$POSTGRES_APP_USER'\'';")"
        printf "%s|%s|%s\n" "$owner" "$app_super" "$POSTGRES_APP_USER"
    ')"
    [[ "$actual" == 'nextcloud_e2e|f|nextcloud_e2e' ]] || \
        die "PostgreSQL application role is not a non-superuser owner: $actual"
}

nextcloud_lastcron() {
    compose exec -T postgres sh -ec '
        exec psql \
            --username="$POSTGRES_USER" \
            --dbname="$POSTGRES_DB" \
            --no-align \
            --tuples-only \
            --command="SELECT COALESCE((SELECT configvalue FROM oc_appconfig WHERE appid = \$\$core\$\$ AND configkey = \$\$lastcron\$\$), CAST(0 AS text));"
    '
}

nextcloud_cron_advanced() {
    local baseline="$1"
    local current

    current="$(nextcloud_lastcron)"
    [[ "$current" =~ ^[0-9]+$ ]] && (( current > baseline ))
}

assert_nextcloud_cron() {
    log 'Validating the dedicated Nextcloud cron service'

    [[ "$(occ config:app:get core backgroundjobs_mode)" == 'cron' ]] || \
        die 'Nextcloud background job mode is not cron.'
    compose exec -T nextcloud-cron sh -ec \
        'grep -Eq "^\*/5[[:space:]]+\*[[:space:]]+\*[[:space:]]+\*[[:space:]]+\*[[:space:]]+php -f /var/www/html/cron.php" /var/spool/cron/crontabs/www-data' || \
        die 'The official Nextcloud cron schedule is missing.'

    local app_image cron_image baseline
    app_image="$(docker inspect --format '{{.Image}}' "$(compose ps -q nextcloud)")"
    cron_image="$(docker inspect --format '{{.Image}}' "$(compose ps -q nextcloud-cron)")"
    [[ "$app_image" == "$cron_image" ]] || die 'nextcloud and nextcloud-cron use different image IDs.'

    baseline="$(nextcloud_lastcron)"
    [[ "$baseline" =~ ^[0-9]+$ ]] || baseline=0
    (( baseline == 0 )) || sleep 1
    compose exec -T -u www-data nextcloud-cron \
        php -f /var/www/html/cron.php -- 'Victoria\E2E\NoSuchBackgroundJob' >/dev/null
    wait_until 'Nextcloud cron execution' "$E2E_NEXTCLOUD_CRON_WAIT_SECONDS" \
        nextcloud_cron_advanced "$baseline"
    wait_until 'nextcloud-cron health' 90 service_healthy nextcloud-cron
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

    container_id="$(compose ps -q nginx)"
    networks="$(docker inspect --format '{{range $name, $_ := .NetworkSettings.Networks}}{{println $name}}{{end}}' "$container_id")"
    if ! grep -qx "${PROJECT_NAME}_victoria-internal" <<<"$networks"; then
        die "Nginx is not attached to ${PROJECT_NAME}_victoria-internal. Networks: ${networks//$'\n'/, }"
    fi
    if ! grep -qx "${PROJECT_NAME}_victoria-edge" <<<"$networks"; then
        die "Nginx is not attached to ${PROJECT_NAME}_victoria-edge. Networks: ${networks//$'\n'/, }"
    fi
    if grep -qx "${PROJECT_NAME}_victoria-egress" <<<"$networks"; then
        die "Nginx should not be attached to the application egress network"
    fi
}

archive_available() {
    local archive="$1"
    compose run --rm -T --no-deps backups borg-info "$archive" >/dev/null 2>&1
}

assert_archive_available() {
    local archive="$1"
    archive_available "$archive" || \
        die "Expected Borg archive is unavailable or was pruned: $archive"
}

run_manual_backup() {
    log "Running manual backup"

    compose stop backups >/dev/null
    compose run --rm backups bash -lc 'borg break-lock "$BORG_REPO"' >/dev/null 2>&1 || true
    run make_in_workdir backup
    compose up -d backups >/dev/null

    BASE_ARCHIVE="$(compose run --rm backups bash -lc 'borg list --short "$BORG_REPO" | sort | tail -n 1')"
    [[ -n "$BASE_ARCHIVE" ]] || die "No Borg archive found after manual backup"
    assert_archive_available "$BASE_ARCHIVE"

    compose run --rm backups bash -lc \
        'borg list "$BORG_REPO::'"$BASE_ARCHIVE"'" | grep -q "postgres-nextcloud.dump"'
    compose run --rm backups bash -lc \
        'borg list "$BORG_REPO::'"$BASE_ARCHIVE"'" | grep -q "source/nextcloud"'

    local status_output
    status_output="$(make_in_workdir backup-status)"
    grep -Fq 'Backup activity:' <<<"$status_output" || \
        die 'make backup-status did not report active/idle state.'
    grep -Fq 'Archive count:' <<<"$status_output" || \
        die 'make backup-status did not report the archive count.'
    grep -Fq 'Physical repository usage:' <<<"$status_output" || \
        die 'make backup-status did not report physical repository usage.'
    grep -Fq 'Repository filesystem capacity:' <<<"$status_output" || \
        die 'make backup-status did not report filesystem capacity.'
    grep -Fq 'Borg deduplicated repository summary:' <<<"$status_output" || \
        die 'make backup-status did not report Borg totals.'
}

wait_for_cron_backup() {
    log "Waiting for cron-created backup"

    local initial_archive final_archive initial_log_count final_log_count start elapsed
    initial_archive="$(compose run --rm backups bash -lc 'borg list --short "$BORG_REPO" | sort | tail -n 1')"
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
        if (( elapsed >= E2E_BACKUP_CRON_WAIT_SECONDS )); then
            die "Timed out waiting for cron backup"
        fi
        sleep 10
    done

    final_archive="$(compose run --rm backups bash -lc 'borg list --short "$BORG_REPO" | sort | tail -n 1')"
    [[ -n "$final_archive" && "$final_archive" != "$initial_archive" ]] ||
        die "Cron completed but latest Borg archive did not change"
    assert_archive_available "$final_archive"
    assert_archive_available "$BASE_ARCHIVE"
    compose exec -T backups sh -lc 'test -s /var/log/victoria-backups/backup.log'
}

mutate_data_after_backup() {
    log "Mutating data after baseline backup"

    compose exec -T -u www-data nextcloud sh -lc \
        'printf "%s\n" "mutated user a" > /var/www/html/data/e2e_user_a/files/e2e-folder/baseline-a.txt'
    compose exec -T -u www-data nextcloud sh -lc \
        'rm -f "/var/www/html/data/e2e_user_b/files/e2e-folder/file with spaces.txt"'
    compose exec -T -e OC_PASS=e2e-after-backup-password -u www-data nextcloud \
        php occ user:add --password-from-env e2e_after_backup >/dev/null
    occ files:scan --all >/dev/null
}

assert_mutated_fixture() {
    log 'Validating the pre-restore state after rollback'

    compose exec -T -u www-data nextcloud sh -lc \
        'grep -qx "mutated user a" /var/www/html/data/e2e_user_a/files/e2e-folder/baseline-a.txt'
    if compose exec -T -u www-data nextcloud test -e \
        '/var/www/html/data/e2e_user_b/files/e2e-folder/file with spaces.txt'; then
        die 'Rollback did not restore the deleted-file state that preceded restore-full.'
    fi
    occ user:info e2e_after_backup >/dev/null || \
        die 'Rollback did not restore the post-backup database marker user.'
}

restore_full_and_validate() {
    log "Restoring full archive: $BASE_ARCHIVE"
    assert_archive_available "$BASE_ARCHIVE"
    run make_in_workdir restore-full \
        ARCHIVE="$BASE_ARCHIVE" \
        CONFIRM="RESTORE:$BASE_ARCHIVE"

    assert_stack_available
    assert_nextcloud_fixture
    assert_runtime_versions_and_roles
}

rollback_restore_and_validate() {
    log "Rolling back active restore: $BASE_ARCHIVE"
    run make_in_workdir restore-rollback \
        ARCHIVE="$BASE_ARCHIVE" \
        CONFIRM="ROLLBACK:$BASE_ARCHIVE"

    assert_stack_available
    assert_mutated_fixture
    assert_runtime_versions_and_roles
    assert_restore_artifacts_cleaned
}

finalize_restore() {
    log "Finalizing active restore: $BASE_ARCHIVE"
    run make_in_workdir restore-finalize \
        ARCHIVE="$BASE_ARCHIVE" \
        CONFIRM="FINALIZE:$BASE_ARCHIVE"
    assert_stack_available
    assert_restore_artifacts_cleaned
}

assert_missing_archive_is_safe() {
    local missing_archive='victoria-1900-01-01T00-00-00+0000'
    local output

    log 'Validating missing-archive restore handling'
    wait_until 'backup scheduler healthy before missing-archive test' \
        "$E2E_TIMEOUT" service_healthy backups

    if output="$(
        make_in_workdir restore-full \
            ARCHIVE="$missing_archive" \
            CONFIRM="RESTORE:$missing_archive" 2>&1
    )"; then
        die 'restore-full unexpectedly accepted a missing Borg archive.'
    fi
    grep -Fq "Borg archive is unavailable or unreadable: $missing_archive" <<<"$output" || \
        die "Missing-archive restore failed without the expected diagnostic: $output"
    [[ ! -e "$WORKDIR/backups/restore/active" ]] || \
        die 'Missing-archive restore left an active recovery state.'
    [[ ! -e "$WORKDIR/.victoria-operation.lock" ]] || \
        die 'Missing-archive restore left the operation lock behind.'

    wait_until 'backup scheduler restarted after missing archive' \
        "$E2E_TIMEOUT" service_healthy backups
    assert_restore_artifacts_cleaned
}

deploy_stack() {
    log "Building and starting disposable stack"
    run make_in_workdir prepare

    if [[ "$E2E_VERBOSE" == "1" ]]; then
        run compose build --pull --progress=plain
    else
        run compose build --pull
    fi

    run compose up -d --wait --wait-timeout "$E2E_TIMEOUT"

    wait_until "nginx port published" 60 nginx_port_published
    wait_until "nginx/nextcloud HTTP" "$E2E_TIMEOUT" http_ready
    wait_until "Nextcloud occ status" "$E2E_TIMEOUT" nextcloud_ready
    wait_until "PostgreSQL readiness" "$E2E_TIMEOUT" postgres_ready
    wait_until "Redis readiness" "$E2E_TIMEOUT" redis_ready

    local service
    for service in nginx nextcloud nextcloud-cron postgres redis rsyslog backups; do
        wait_until "$service health" "$E2E_TIMEOUT" service_healthy "$service"
    done
}

main() {
    preflight
    choose_port
    copy_repo_to_workdir
    write_env
    validate_disposable_config

    log "Project: $PROJECT_NAME"
    log "Nginx port: $NGINX_PORT"

    deploy_stack
    assert_runtime_versions_and_roles
    assert_nextcloud_cron
    create_nextcloud_fixture
    assert_nextcloud_fixture
    assert_capabilities
    assert_real_borg_ceiling
    run_manual_backup
    wait_for_cron_backup
    mutate_data_after_backup
    restore_full_and_validate
    rollback_restore_and_validate
    restore_full_and_validate
    finalize_restore
    assert_missing_archive_is_safe

    log "E2E test completed successfully"
}

main "$@"
