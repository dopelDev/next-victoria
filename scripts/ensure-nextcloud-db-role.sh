#!/usr/bin/env bash
# shellcheck disable=SC2016 # Quoted expressions run inside PHP or a container shell.
set -Eeuo pipefail
set +x

encoded_credentials=""
encoded_user=""
encoded_password=""
nextcloud_db_user=""
quoted_db_user=""
role_phase="${1:-}"
role_html_dir="${NEXTCLOUD_ROLE_HTML_DIR:-}"
role_lock_existing="${NEXTCLOUD_ROLE_LOCK_EXISTING:-0}"
make_compose="${VICTORIA_MAKE_COMPOSE:-docker compose}"
role_compose_file="${VICTORIA_ROLE_COMPOSE_FILE:-}"
role_compose_env_file="${VICTORIA_ROLE_COMPOSE_ENV_FILE:-}"
role_compose_project_name="${VICTORIA_ROLE_COMPOSE_PROJECT_NAME:-}"
compose_args=()

clear_credentials() {
    unset encoded_credentials encoded_user encoded_password
}
trap clear_credentials EXIT

compose() {
    docker compose "${compose_args[@]}" "$@"
}

require_cmd() {
    command -v "$1" >/dev/null 2>&1 || {
        printf 'Missing required command: %s\n' "$1" >&2
        exit 1
    }
}

require_cmd base64
require_cmd docker

if [[ -n "$role_compose_file" ]]; then
    [[ -f "$role_compose_file" ]] || {
        printf 'ROLE_COMPOSE_FILE does not identify a regular file.\n' >&2
        exit 2
    }
    compose_args+=(--file "$role_compose_file")
fi
if [[ -n "$role_compose_env_file" ]]; then
    [[ -f "$role_compose_env_file" ]] || {
        printf 'ROLE_COMPOSE_ENV_FILE does not identify a regular file.\n' >&2
        exit 2
    }
    compose_args+=(--env-file "$role_compose_env_file")
fi
if [[ -n "$role_compose_project_name" ]]; then
    [[ "$role_compose_project_name" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || {
        printf 'ROLE_COMPOSE_PROJECT_NAME is not a safe Compose project name.\n' >&2
        exit 2
    }
    compose_args+=(--project-name "$role_compose_project_name")
fi
if [[ "$make_compose" != "docker compose" &&
    ( -z "$role_compose_file" ||
        -z "$role_compose_env_file" ||
        -z "$role_compose_project_name" ) ]]; then
    printf '%s\n' \
        'COMPOSE was customized, but the database-role helper cannot safely parse arbitrary shell options.' \
        'Set ROLE_COMPOSE_FILE, ROLE_COMPOSE_ENV_FILE, and ROLE_COMPOSE_PROJECT_NAME explicitly.' >&2
    exit 2
fi
docker compose "${compose_args[@]}" version >/dev/null

case "$role_phase" in
    prepare | finalize) ;;
    *)
        printf 'Usage: %s prepare|finalize\n' "$0" >&2
        exit 2
        ;;
esac
[[ "$role_lock_existing" == "0" || "$role_lock_existing" == "1" ]] || {
    printf 'NEXTCLOUD_ROLE_LOCK_EXISTING must be 0 or 1.\n' >&2
    exit 2
}

nextcloud_run_args=(
    run --rm --no-deps -T -u www-data
)
if [[ -n "$role_html_dir" ]]; then
    require_cmd realpath
    role_html_dir="$(realpath -e -- "$role_html_dir")"
    [[ -s "$role_html_dir/config/config.php" ]] || {
        printf 'The supplied Nextcloud HTML tree has no readable config.php.\n' >&2
        exit 1
    }
    nextcloud_run_args+=(-v "$role_html_dir:/var/www/html:ro")
fi
nextcloud_run_args+=(
    -e "VICTORIA_ROLE_PHASE=$role_phase"
    --entrypoint php
    nextcloud
)

encoded_credentials="$(
    compose "${nextcloud_run_args[@]}" \
        -r '
            class OC {
                public static $SERVERROOT = "/var/www/html";
            }
            $CONFIG = [];
            require "/var/www/html/config/config.php";
            $merged = $CONFIG;
            foreach (glob("/var/www/html/config/*.config.php") ?: [] as $file) {
                $CONFIG = [];
                require $file;
                $merged = array_merge($merged, $CONFIG);
            }
            $CONFIG = $merged;
            $phase = getenv("VICTORIA_ROLE_PHASE");
            if (!isset($CONFIG["dbuser"])) {
                fwrite(STDERR, "Nextcloud database user is missing.\n");
                exit(1);
            }
            if (($phase !== "prepare" && $phase !== "finalize") ||
                !isset($CONFIG["dbpassword"])) {
                fwrite(STDERR, "Invalid role phase or missing database password.\n");
                exit(1);
            }
            if ((string)$CONFIG["dbpassword"] === "" ||
                strpbrk((string)$CONFIG["dbpassword"], "\r\n\0") !== false) {
                fwrite(
                    STDERR,
                    "Nextcloud database password is empty or contains an unsupported control byte.\n"
                );
                exit(1);
            }
            echo base64_encode((string)$CONFIG["dbuser"])
                . ":"
                . base64_encode((string)$CONFIG["dbpassword"]);
        '
)"

IFS=: read -r encoded_user encoded_password <<<"$encoded_credentials"
[[ -n "$encoded_user" ]] || {
    printf 'Could not read the Nextcloud database user.\n' >&2
    exit 1
}
[[ "$encoded_user" =~ ^[A-Za-z0-9+/]+={0,2}$ ]] || {
    printf 'The encoded Nextcloud database user is invalid.\n' >&2
    exit 1
}
[[ -n "$encoded_password" &&
    "$encoded_password" =~ ^[A-Za-z0-9+/]+={0,2}$ ]] || {
    printf 'The encoded Nextcloud database password is invalid.\n' >&2
    exit 1
}

nextcloud_db_user="$(printf '%s' "$encoded_user" | base64 --decode)"
[[ -n "$nextcloud_db_user" ]] || {
    printf 'The decoded Nextcloud database user is empty.\n' >&2
    exit 1
}
[[ "$nextcloud_db_user" =~ ^[A-Za-z_][A-Za-z0-9_\$]*$ ]] || {
    printf '%s\n' \
        'The Nextcloud database role is not a safe PostgreSQL identifier.' \
        'Use a reviewed manual role migration for nonstandard role names.' >&2
    exit 1
}

run_role_sql() {
    local sql_file="$1"

    printf '\\set app_user_b64 %s\n\\set lock_existing %s\n\\i %s\n' \
        "$encoded_user" "$role_lock_existing" "$sql_file" |
        compose exec -T postgres sh -lc '
        exec psql -X \
            --username="$POSTGRES_USER" \
            --dbname="$POSTGRES_DB" \
            --set=ON_ERROR_STOP=on
    '
}

set_role_password() {
    # psql's \password hashes the password in the client before issuing
    # ALTER ROLE. The cleartext password is decoded only into this pipe; it is
    # never placed in argv, an exported variable, an SQL file, or a server query.
    quoted_db_user="${nextcloud_db_user//\"/\"\"}"
    {
        printf '%s' "$encoded_password" | base64 --decode
        printf '\n'
        printf '%s' "$encoded_password" | base64 --decode
        printf '\n'
    } |
        compose run --rm --no-deps -T --entrypoint sh backups -lc '
            export PGPASSWORD="$POSTGRES_PASSWORD"
            export PGOPTIONS="-c log_statement=none -c log_min_error_statement=panic"
            exec psql -X \
                --set=ON_ERROR_STOP=on \
                --host="$POSTGRES_HOST" \
                --username="$POSTGRES_USER" \
                --dbname="$POSTGRES_DB" \
                --command="$1"
        ' sh "\\password \"$quoted_db_user\""
}

if [[ "$role_phase" == "prepare" ]]; then
    run_role_sql /ensure-nextcloud-role.sql
    clear_credentials
    printf '%s\n' \
        "Nextcloud database role \"$nextcloud_db_user\" is ready for restore." \
        'Its password was preserved; new or explicitly locked roles remain NOLOGIN.'
else
    set_role_password
    run_role_sql /finalize-nextcloud-role.sql
    clear_credentials
    printf 'Nextcloud database role "%s" is enabled as a restricted login.\n' \
        "$nextcloud_db_user"
fi
