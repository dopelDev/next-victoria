#!/usr/bin/env bash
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
NGINX_HTTPS_PORT=""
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
                compose logs --no-color --tail=200 || true
            )
        fi

        log "Destroying disposable stack"
        (
            cd "$WORKDIR"
            compose down -v --remove-orphans || true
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

    docker compose version >/dev/null
    docker info >/dev/null

    [[ -f "$REPO_ROOT/docker-compose.yml" ]] || die "docker-compose.yml not found"
    [[ -f "$REPO_ROOT/.env.example" ]] || die ".env.example not found"
    [[ -f "$REPO_ROOT/Makefile" ]] || die "Makefile not found"
    [[ -f "$REPO_ROOT/backups/scripts/backup.sh" ]] || die "backup script not found"
    [[ -f "$REPO_ROOT/nginx/nginx.conf" ]] || die "nginx config not found"
    [[ -f "$REPO_ROOT/nginx/nginx-https.conf" ]] || die "nginx https config not found"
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
        NGINX_HTTPS_PORT="${E2E_NGINX_HTTPS_PORT:-$((NGINX_PORT + 1))}"
        return
    fi

    local port https_port
    for _ in $(seq 1 50); do
        port="$((18080 + RANDOM % 20000))"
        https_port="$((port + 1))"
        if ! port_in_use "$port" && ! port_in_use "$https_port"; then
            NGINX_PORT="$port"
            NGINX_HTTPS_PORT="$https_port"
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
NGINX_HTTPS_PORT=$NGINX_HTTPS_PORT
NGINX_ENABLE_HTTPS=false
NGINX_HSTS_MAX_AGE=15552000

NEXTCLOUD_HOSTNAME=localhost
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

CERTBOT_EMAIL=e2e@example.com
CERTBOT_STAGING=1

POSTGRES_DB=nextcloud
POSTGRES_USER=nextcloud
POSTGRES_PASSWORD=e2e-postgres-password
POSTGRES_HOST=postgres
POSTGRES_PGDATA=/var/lib/postgresql/18/docker

REDIS_HOST=redis
REDIS_HOST_PORT=6379

RSYSLOG_HOST=rsyslog
RSYSLOG_PORT=514

BACKUP_CRON=* * * * *
BACKUP_TZ=America/Lima
BORG_REPO=/borgrepo
BORG_PASSPHRASE=e2e-borg-passphrase
BORG_COMPRESSION=zstd,3
BORG_KEEP_DAILY=7
BORG_KEEP_WEEKLY=4
BORG_KEEP_MONTHLY=6
EOF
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
}

assert_capabilities() {
    log "Validating service capabilities and configuration"

    curl -fsS -u e2e_admin:e2e-admin-password \
        -H 'OCS-APIRequest: true' \
        "http://127.0.0.1:${NGINX_PORT}/ocs/v1.php/cloud/capabilities?format=json" \
        | grep -q '"capabilities"'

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

run_manual_backup() {
    log "Running manual backup"

    compose stop backups >/dev/null
    compose run --rm backups bash -lc 'borg break-lock "$BORG_REPO"' >/dev/null 2>&1 || true
    run make backup
    compose up -d backups >/dev/null

    BASE_ARCHIVE="$(compose run --rm backups bash -lc 'borg list --short "$BORG_REPO" | sort | tail -n 1')"
    [[ -n "$BASE_ARCHIVE" ]] || die "No Borg archive found after manual backup"

    compose run --rm backups bash -lc \
        'borg list "$BORG_REPO::'"$BASE_ARCHIVE"'" | grep -q "postgres-nextcloud.dump"'
    compose run --rm backups bash -lc \
        'borg list "$BORG_REPO::'"$BASE_ARCHIVE"'" | grep -q "source/nextcloud"'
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
        if (( elapsed >= E2E_CRON_WAIT_SECONDS )); then
            die "Timed out waiting for cron backup"
        fi
        sleep 10
    done

    final_archive="$(compose run --rm backups bash -lc 'borg list --short "$BORG_REPO" | sort | tail -n 1')"
    [[ -n "$final_archive" && "$final_archive" != "$initial_archive" ]] ||
        die "Cron completed but latest Borg archive did not change"
    BASE_ARCHIVE="$final_archive"
    compose exec -T backups sh -lc 'test -s /var/log/victoria-backups/backup.log'
}

mutate_data_after_backup() {
    log "Mutating data after baseline backup"

    compose exec -T -u www-data nextcloud sh -lc \
        'printf "%s\n" "mutated user a" > /var/www/html/data/e2e_user_a/files/e2e-folder/baseline-a.txt'
    compose exec -T -u www-data nextcloud sh -lc \
        'rm -f "/var/www/html/data/e2e_user_b/files/e2e-folder/file with spaces.txt"'
    occ files:scan --all >/dev/null
}

restore_full_and_validate() {
    log "Restoring full archive: $BASE_ARCHIVE"
    run make restore-full ARCHIVE="$BASE_ARCHIVE" CONFIRM=YES

    wait_until "Nextcloud after restore" "$E2E_TIMEOUT" nextcloud_ready
    assert_nextcloud_fixture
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
    log "Nginx HTTPS port: $NGINX_HTTPS_PORT"

    deploy_stack
    create_nextcloud_fixture
    assert_nextcloud_fixture
    assert_capabilities
    run_manual_backup
    wait_for_cron_backup
    mutate_data_after_backup
    restore_full_and_validate

    log "E2E test completed successfully"
}

main "$@"
