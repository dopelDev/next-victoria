#!/usr/bin/env bash
set -Eeuo pipefail

umask 077

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR

BACKUP_TZ="${BACKUP_TZ:-UTC}"
BORG_REPO="${BORG_REPO:-/borgrepo}"
BORG_COMPRESSION="${BORG_COMPRESSION:-zstd,3}"
BACKUP_WORK_ROOT="${BACKUP_WORK_ROOT:-/work}"
POSTGRES_HOST="${POSTGRES_HOST:-postgres}"
POSTGRES_DB="${POSTGRES_DB:-nextcloud}"
POSTGRES_USER="${POSTGRES_USER:-nextcloud}"
POSTGRES_PASSWORD="${POSTGRES_PASSWORD:-}"

export BORG_REPO
export PGPASSWORD="$POSTGRES_PASSWORD"
export TZ="$BACKUP_TZ"

bash "$SCRIPT_DIR/retention.sh" --validate-only

[[ "$BACKUP_WORK_ROOT" == /* && "$BACKUP_WORK_ROOT" != '/' ]] || {
    printf 'BACKUP_WORK_ROOT must be an absolute path other than /: %s\n' \
        "$BACKUP_WORK_ROOT" >&2
    exit 2
}

lock_file="$BACKUP_WORK_ROOT/.victoria-backup.lock"
work_dir=""

cleanup() {
    local exit_code=$?

    if [[ -n "$work_dir" ]]; then
        rm -rf -- "$work_dir"
    fi
    exit "$exit_code"
}
trap cleanup EXIT

mkdir -p "$BACKUP_WORK_ROOT"
exec 9>"$lock_file"
if ! flock --nonblock 9; then
    echo "Another backup is running: $lock_file" >&2
    exit 75
fi

timestamp="$(date +%Y-%m-%dT%H-%M-%S%z)"
archive="victoria-${timestamp}"
work_dir="${BACKUP_WORK_ROOT}/${archive}"
db_dump="${work_dir}/postgres-${POSTGRES_DB}.dump"

mkdir -p "$work_dir"

echo "[$(date --iso-8601=seconds)] Starting backup archive ${archive}"

pg_dump \
    --host="$POSTGRES_HOST" \
    --username="$POSTGRES_USER" \
    --dbname="$POSTGRES_DB" \
    --format=custom \
    --file="$db_dump"

create_rc=0
borg create \
    --stats \
    --compression "$BORG_COMPRESSION" \
    "$BORG_REPO::$archive" \
    "$db_dump" \
    /source/nextcloud || create_rc=$?

if (( create_rc > 1 )); then
    printf '[%s] Borg create failed for %s with exit code %s\n' \
        "$(date --iso-8601=seconds)" "$archive" "$create_rc" >&2
    exit "$create_rc"
fi

retention_rc=0
bash "$SCRIPT_DIR/retention.sh" || retention_rc=$?
if (( retention_rc > 1 )); then
    printf '[%s] Retention failed after creating %s with exit code %s\n' \
        "$(date --iso-8601=seconds)" "$archive" "$retention_rc" >&2
    exit "$retention_rc"
fi

if (( create_rc == 1 || retention_rc == 1 )); then
    printf '[%s] Backup archive %s completed with warnings; retention was applied\n' \
        "$(date --iso-8601=seconds)" "$archive" >&2
    exit 1
fi

echo "[$(date --iso-8601=seconds)] Backup archive ${archive} completed"
