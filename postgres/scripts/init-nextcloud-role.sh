#!/usr/bin/env bash
set -Eeuo pipefail

readonly IDENTIFIER_PATTERN='^[A-Za-z_][A-Za-z0-9_]*$'

: "${POSTGRES_USER:?POSTGRES_USER is required}"
: "${POSTGRES_DB:?POSTGRES_DB is required}"
: "${POSTGRES_APP_USER:?POSTGRES_APP_USER is required}"
: "${POSTGRES_APP_PASSWORD:?POSTGRES_APP_PASSWORD is required}"

for identifier in "$POSTGRES_USER" "$POSTGRES_DB" "$POSTGRES_APP_USER"; do
    [[ "$identifier" =~ $IDENTIFIER_PATTERN ]] || {
        printf 'Unsafe PostgreSQL identifier: %s\n' "$identifier" >&2
        exit 1
    }
done

[[ "$POSTGRES_USER" != "$POSTGRES_APP_USER" ]] || {
    printf '%s\n' 'POSTGRES_USER (administrator) and POSTGRES_APP_USER must differ.' >&2
    exit 1
}

psql \
    --username "$POSTGRES_USER" \
    --dbname "$POSTGRES_DB" \
    --set=ON_ERROR_STOP=1 \
    --set=app_user="$POSTGRES_APP_USER" \
    --set=database_name="$POSTGRES_DB" <<'SQL'
\getenv app_password POSTGRES_APP_PASSWORD
SET log_statement = 'none';
SET log_min_error_statement = 'panic';

SELECT format('CREATE ROLE %I LOGIN', :'app_user')
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'app_user')
\gexec

SELECT format(
    'ALTER ROLE %I WITH LOGIN PASSWORD %L NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION',
    :'app_user',
    :'app_password'
)
\gexec

SELECT format('ALTER DATABASE %I OWNER TO %I', :'database_name', :'app_user')
\gexec
SQL

printf 'Application role %s now owns database %s.\n' "$POSTGRES_APP_USER" "$POSTGRES_DB"
