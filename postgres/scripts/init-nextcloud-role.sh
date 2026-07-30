#!/usr/bin/env bash
set -Eeuo pipefail
set +x

: "${POSTGRES_USER:?POSTGRES_USER is required}"
: "${POSTGRES_DB:?POSTGRES_DB is required}"
: "${NEXTCLOUD_DB_USER:?NEXTCLOUD_DB_USER is required}"
: "${NEXTCLOUD_DB_PASSWORD:?NEXTCLOUD_DB_PASSWORD is required}"

encoded_user=""
quoted_db_user=""

cleanup() {
    unset encoded_user NEXTCLOUD_DB_PASSWORD
}
trap cleanup EXIT

[[ "$NEXTCLOUD_DB_USER" != "$POSTGRES_USER" ]] || {
    printf '%s\n' \
        'Refusing to initialize Nextcloud with the PostgreSQL administrative role.' >&2
    exit 1
}
[[ "$NEXTCLOUD_DB_USER" =~ ^[A-Za-z_][A-Za-z0-9_\$]*$ ]] || {
    printf '%s\n' 'NEXTCLOUD_DB_USER is not a safe PostgreSQL identifier.' >&2
    exit 1
}
[[ -n "$NEXTCLOUD_DB_PASSWORD" &&
    "$NEXTCLOUD_DB_PASSWORD" != *$'\n'* &&
    "$NEXTCLOUD_DB_PASSWORD" != *$'\r'* ]] || {
    printf '%s\n' \
        'NEXTCLOUD_DB_PASSWORD is empty or contains an unsupported newline.' >&2
    exit 1
}

encoded_user="$(printf '%s' "$NEXTCLOUD_DB_USER" | base64 --wrap=0)"
printf '\\set app_user_b64 %s\n\\set lock_existing 0\n\\i /ensure-nextcloud-role.sql\n' \
    "$encoded_user" |
    psql -X \
        --username="$POSTGRES_USER" \
        --dbname="$POSTGRES_DB" \
        --set=ON_ERROR_STOP=on

quoted_db_user="${NEXTCLOUD_DB_USER//\"/\"\"}"
{
    printf '%s\n' "$NEXTCLOUD_DB_PASSWORD"
    printf '%s\n' "$NEXTCLOUD_DB_PASSWORD"
} |
    PGOPTIONS='-c log_statement=none -c log_min_error_statement=panic' \
        psql -X \
            --username="$POSTGRES_USER" \
            --dbname="$POSTGRES_DB" \
            --set=ON_ERROR_STOP=on \
            --command="\\password \"$quoted_db_user\""

printf '\\set app_user_b64 %s\n\\i /finalize-nextcloud-role.sql\n' \
    "$encoded_user" |
    psql -X \
        --username="$POSTGRES_USER" \
        --dbname="$POSTGRES_DB" \
        --set=ON_ERROR_STOP=on

printf 'Initialized restricted Nextcloud database role "%s".\n' \
    "$NEXTCLOUD_DB_USER"
