#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -P "$SCRIPT_DIR/.." && pwd)"
readonly SCRIPT_DIR REPO_ROOT

ENV_FILE="$REPO_ROOT/.env"
ALLOW_PLACEHOLDERS=0
ALLOW_DEVELOPMENT_PLACEMENT=0
SHOW_VERSIONS=0

log() {
    printf '[preflight] %s\n' "$*"
}

die() {
    printf '[preflight] ERROR: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<'USAGE'
Usage: scripts/preflight.sh [options]

Options:
  --env-file PATH           Validate with this Compose environment file.
  --allow-placeholders      Permit change-me values (for .env.example checks).
  --allow-development-placement
                            Permit non-production host, URL, protocol, or port values.
  --versions                Print configured and running versions after validation.
  -h, --help                Show this help.
USAGE
}

read_env() {
    local key="$1"
    local output

    if ! output="$(awk -v wanted="$key" '
        index($0, wanted "=") == 1 {
            count++
            value = substr($0, length(wanted) + 2)
        }
        END {
            if (count != 1) exit 2
            print value
        }
    ' "$ENV_FILE")"; then
        die "Expected exactly one $key entry in $ENV_FILE"
    fi
    printf '%s' "$output"
}

read_env_optional() {
    local key="$1"
    local output

    if ! output="$(awk -v wanted="$key" '
        index($0, wanted "=") == 1 {
            count++
            value = substr($0, length(wanted) + 2)
        }
        END {
            if (count > 1) exit 2
            if (count == 1) print value
        }
    ' "$ENV_FILE")"; then
        die "Expected at most one $key entry in $ENV_FILE"
    fi
    printf '%s' "$output"
}

require_exact_line() {
    local file="$1"
    local line="$2"

    grep -Fqx "$line" "$file" || die "Expected line not found in ${file#"$REPO_ROOT/"}: $line"
}

parse_args() {
    while (( $# > 0 )); do
        case "$1" in
            --env-file)
                (( $# >= 2 )) || die '--env-file requires a path.'
                ENV_FILE="$2"
                shift 2
                ;;
            --allow-placeholders)
                ALLOW_PLACEHOLDERS=1
                shift
                ;;
            --allow-development-placement)
                ALLOW_DEVELOPMENT_PLACEMENT=1
                shift
                ;;
            --versions)
                SHOW_VERSIONS=1
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *) die "Unknown option: $1" ;;
        esac
    done

    if [[ "$ENV_FILE" != /* ]]; then
        ENV_FILE="$REPO_ROOT/$ENV_FILE"
    fi
}

validate_files_and_pins() {
    local file
    local -a required_files=(
        docker-compose.yml
        .env.example
        nextcloud/Dockerfile
        postgres/Dockerfile
        postgres/scripts/init-nextcloud-role.sh
        backups/Dockerfile
        rsyslog/Dockerfile
        nginx/nginx.conf
        nginx/scripts/entrypoint.sh
        nginx/host-reverse-proxy.conf.example
        scripts/prepare-dirs.sh
    )

    for file in "${required_files[@]}"; do
        [[ -f "$REPO_ROOT/$file" ]] || die "Required file is missing: $file"
    done
    [[ ! -e "$REPO_ROOT/nginx/nginx-https.conf" ]] || \
        die 'Container-level HTTPS template must not exist.'

    require_exact_line "$REPO_ROOT/nextcloud/Dockerfile" 'FROM nextcloud:34.0.2-apache'
    require_exact_line "$REPO_ROOT/postgres/Dockerfile" 'FROM postgres:18.4-bookworm'
    require_exact_line "$REPO_ROOT/backups/Dockerfile" 'FROM postgres:18.4-bookworm'
    require_exact_line "$REPO_ROOT/rsyslog/Dockerfile" 'FROM debian:13.6-slim'
    require_exact_line "$REPO_ROOT/.env.example" 'BORG_KEEP_WITHIN=1d'
    require_exact_line "$REPO_ROOT/.env.example" 'BORG_MAX_ARCHIVES=64'
    grep -Fq 'image: nginx:1.30.4-trixie' "$REPO_ROOT/docker-compose.yml" || \
        die 'Nginx image is not pinned to 1.30.4-trixie.'
    grep -Fq 'image: redis:7.4.10-bookworm' "$REPO_ROOT/docker-compose.yml" || \
        die 'Redis image is not pinned to 7.4.10-bookworm.'
}

validate_tls_boundary_and_hotfixes() {
    local runtime_matches rsyslog_service

    runtime_matches="$(grep -Ein \
        'certbot|letsencrypt|nginx-https|acme-challenge|listen[[:space:]]+443|:443' \
        "$REPO_ROOT/docker-compose.yml" \
        "$REPO_ROOT/nginx/nginx.conf" \
        "$REPO_ROOT/nginx/scripts/entrypoint.sh" || true)"
    [[ -z "$runtime_matches" ]] || \
        die "TLS/Certbot remains in the Compose runtime:\n$runtime_matches"

    # shellcheck disable=SC2016 # Match the literal Compose interpolation contract.
    grep -Fq '${NGINX_BIND_ADDRESS:-127.0.0.1}:${NGINX_PORT:-8083}:80' \
        "$REPO_ROOT/docker-compose.yml" || die 'Nginx is not bound to the loopback placement contract.'

    require_exact_line "$REPO_ROOT/nginx/host-reverse-proxy.conf.example" \
        '    server 127.0.0.1:8083;'
    require_exact_line "$REPO_ROOT/nginx/host-reverse-proxy.conf.example" \
        '    server_name victoria.dopeldev.sbs;'

    rsyslog_service="$(awk '
        $0 == "  rsyslog:" { in_rsyslog = 1 }
        in_rsyslog && $0 ~ /^  [[:alnum:]_-]+:/ && $0 != "  rsyslog:" { exit }
        in_rsyslog { print }
    ' "$REPO_ROOT/docker-compose.yml")"
    [[ -n "$rsyslog_service" ]] || die 'The rsyslog service is missing.'
    for expected_line in \
        '    logging:' \
        '      driver: "json-file"' \
        '      options:' \
        '        max-size: "10m"' \
        '        max-file: "3"'; do
        grep -Fqx "$expected_line" <<<"$rsyslog_service" || \
            die "The rsyslog logging hotfix is incomplete: $expected_line"
    done
}

validate_environment() {
    local key value
    local -a required_keys=(
        COMPOSE_PROJECT_NAME
        NGINX_BIND_ADDRESS
        NGINX_PORT
        NEXTCLOUD_HOSTNAME
        NEXTCLOUD_ADMIN_USER
        NEXTCLOUD_ADMIN_PASSWORD
        NEXTCLOUD_TRUSTED_DOMAINS
        NEXTCLOUD_TRUSTED_PROXIES
        NEXTCLOUD_OVERWRITE_PROTOCOL
        NEXTCLOUD_OVERWRITE_HOST
        NEXTCLOUD_OVERWRITE_CLI_URL
        POSTGRES_DB
        POSTGRES_HOST
        POSTGRES_PGDATA
        POSTGRES_ADMIN_DB
        POSTGRES_ADMIN_USER
        POSTGRES_ADMIN_PASSWORD
        POSTGRES_APP_USER
        POSTGRES_APP_PASSWORD
        BACKUP_TZ
        BORG_REPO
        BORG_PASSPHRASE
    )

    [[ -f "$ENV_FILE" && ! -L "$ENV_FILE" ]] || die "Environment file is missing or is a symlink: $ENV_FILE"

    for key in "${required_keys[@]}"; do
        value="$(read_env "$key")"
        [[ -n "$value" ]] || die "$key must not be empty."
        if (( ! ALLOW_PLACEHOLDERS )) && [[ "$value" == *change-me* ]]; then
            die "$key still contains a change-me placeholder."
        fi
    done
    if (( ! ALLOW_PLACEHOLDERS )) && \
        grep -Eq '^[A-Za-z_][A-Za-z0-9_]*=.*change-me' "$ENV_FILE"; then
        die 'The environment still contains a change-me placeholder.'
    fi

    [[ "$(read_env NGINX_BIND_ADDRESS)" == '127.0.0.1' ]] || \
        die 'NGINX_BIND_ADDRESS must remain 127.0.0.1.'
    value="$(read_env NGINX_PORT)"
    [[ "$value" =~ ^[0-9]{1,5}$ ]] || die 'NGINX_PORT must be numeric.'
    (( 10#$value >= 1 && 10#$value <= 65535 )) || die 'NGINX_PORT must be between 1 and 65535.'
    if (( ! ALLOW_DEVELOPMENT_PLACEMENT )); then
        [[ "$value" == '8083' ]] || \
            die 'NGINX_PORT must be 8083 to match the frozen VPS proxy contract.'
        [[ "$(read_env NEXTCLOUD_HOSTNAME)" == 'victoria.dopeldev.sbs' ]] || \
            die 'NEXTCLOUD_HOSTNAME must match the frozen VPS proxy hostname.'
        [[ "$(read_env NEXTCLOUD_OVERWRITE_PROTOCOL)" == 'https' ]] || \
            die 'NEXTCLOUD_OVERWRITE_PROTOCOL must be https at the VPS proxy boundary.'
        [[ "$(read_env NEXTCLOUD_OVERWRITE_HOST)" == 'victoria.dopeldev.sbs' ]] || \
            die 'NEXTCLOUD_OVERWRITE_HOST must match the frozen VPS proxy hostname.'
        [[ "$(read_env NEXTCLOUD_OVERWRITE_CLI_URL)" == 'https://victoria.dopeldev.sbs' ]] || \
            die 'NEXTCLOUD_OVERWRITE_CLI_URL must match the public VPS URL.'
    fi

    [[ "$(read_env POSTGRES_PGDATA)" == '/var/lib/postgresql/18/docker' ]] || \
        die 'POSTGRES_PGDATA must use the PostgreSQL 18 layout.'
    [[ "$(read_env POSTGRES_HOST)" == 'postgres' ]] || \
        die 'POSTGRES_HOST must remain the internal postgres service.'
    [[ "$(read_env POSTGRES_ADMIN_DB)" == 'postgres' ]] || \
        die 'POSTGRES_ADMIN_DB must remain the standard postgres control database.'
    [[ "$(read_env POSTGRES_ADMIN_USER)" != "$(read_env POSTGRES_APP_USER)" ]] || \
        die 'PostgreSQL administrator and application roles must differ.'
    [[ "$(read_env POSTGRES_ADMIN_PASSWORD)" != "$(read_env POSTGRES_APP_PASSWORD)" ]] || \
        die 'PostgreSQL administrator and application passwords must differ.'
    [[ "$(read_env BORG_REPO)" == '/borgrepo' ]] || \
        die 'BORG_REPO must match the mounted /borgrepo path.'

    value="$(read_env_optional BORG_KEEP_WITHIN)"
    value="${value:-1d}"
    [[ "$value" =~ ^[1-9][0-9]*[Hdwmy]$ ]] || \
        die 'BORG_KEEP_WITHIN must be a positive Borg interval ending in H, d, w, m, or y.'

    value="$(read_env_optional BORG_MAX_ARCHIVES)"
    value="${value:-64}"
    [[ "$value" =~ ^[1-9][0-9]*$ ]] || \
        die 'BORG_MAX_ARCHIVES must be a positive integer.'
    (( ${#value} <= 6 && 10#$value <= 100000 )) || \
        die 'BORG_MAX_ARCHIVES must be between 1 and 100000.'

    for key in BORG_KEEP_DAILY BORG_KEEP_WEEKLY BORG_KEEP_MONTHLY; do
        value="$(read_env_optional "$key")"
        case "$key" in
            BORG_KEEP_DAILY) value="${value:-7}" ;;
            BORG_KEEP_WEEKLY) value="${value:-4}" ;;
            BORG_KEEP_MONTHLY) value="${value:-6}" ;;
        esac
        [[ "$value" =~ ^(0|[1-9][0-9]*)$ ]] || \
            die "$key must be a non-negative integer."
        (( ${#value} <= 6 && 10#$value <= 100000 )) || \
            die "$key must be between 0 and 100000."
    done

    for key in POSTGRES_DB POSTGRES_ADMIN_DB POSTGRES_ADMIN_USER POSTGRES_APP_USER; do
        value="$(read_env "$key")"
        [[ "$value" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || die "$key is not a safe PostgreSQL identifier."
        (( ${#value} <= 63 )) || die "$key exceeds PostgreSQL's 63-character identifier limit."
    done
}

validate_compose() {
    local services images

    docker compose \
        --project-directory "$REPO_ROOT" \
        --env-file "$ENV_FILE" \
        config --quiet

    services="$(docker compose --project-directory "$REPO_ROOT" --env-file "$ENV_FILE" config --services)"
    grep -qx 'nextcloud-cron' <<<"$services" || die 'nextcloud-cron service is missing.'
    ! grep -qx 'certbot' <<<"$services" || die 'certbot service must not be part of Compose.'

    images="$(docker compose --project-directory "$REPO_ROOT" --env-file "$ENV_FILE" config --images)"
    grep -qx 'nginx:1.30.4-trixie' <<<"$images" || die 'Rendered Nginx image does not match the pin.'
    grep -qx 'redis:7.4.10-bookworm' <<<"$images" || die 'Rendered Redis image does not match the pin.'
}

show_versions() {
    log 'Configured versions'
    printf '%s\n' \
        'Nextcloud 34.0.2 (nextcloud:34.0.2-apache)' \
        'PostgreSQL 18.4 (postgres:18.4-bookworm)' \
        'Redis 7.4.10 (redis:7.4.10-bookworm)' \
        'Nginx 1.30.4 stable (nginx:1.30.4-trixie)' \
        'Rsyslog base Debian 13.6 (debian:13.6-slim)'

    if docker info >/dev/null 2>&1; then
        log 'Running Compose images (if the stack exists)'
        docker compose --project-directory "$REPO_ROOT" --env-file "$ENV_FILE" images || true
    else
        log 'Docker daemon is unavailable; configured versions only.'
    fi
}

main() {
    parse_args "$@"
    command -v docker >/dev/null 2>&1 || die 'docker is required.'
    docker compose version >/dev/null 2>&1 || die 'Docker Compose plugin is required.'

    validate_files_and_pins
    validate_tls_boundary_and_hotfixes
    validate_environment
    validate_compose
    (( SHOW_VERSIONS == 0 )) || show_versions
    log 'All preflight checks passed.'
}

main "$@"
