#!/usr/bin/env bash
set -Eeuo pipefail

umask 077

BACKUP_TZ="${BACKUP_TZ:-UTC}"
BORG_REPO="${BORG_REPO:-/borgrepo}"
BORG_COMPRESSION="${BORG_COMPRESSION:-zstd,3}"
BORG_KEEP_DAILY="${BORG_KEEP_DAILY:-7}"
BORG_KEEP_WEEKLY="${BORG_KEEP_WEEKLY:-4}"
BORG_KEEP_MONTHLY="${BORG_KEEP_MONTHLY:-6}"
POSTGRES_HOST="${POSTGRES_HOST:-postgres}"
POSTGRES_DB="${POSTGRES_DB:-nextcloud}"
POSTGRES_USER="${POSTGRES_USER:-nextcloud}"
POSTGRES_PASSWORD="${POSTGRES_PASSWORD:-}"

export BORG_REPO
export PGPASSWORD="$POSTGRES_PASSWORD"
export TZ="$BACKUP_TZ"

lock_dir="/work/.victoria-backup.lock"
lock_acquired=0
work_dir=""

cleanup() {
    local exit_code=$?

    if [[ -n "$work_dir" ]]; then
        rm -rf -- "$work_dir"
    fi
    if (( lock_acquired )); then
        rmdir -- "$lock_dir" 2>/dev/null || true
    fi

    exit "$exit_code"
}
trap cleanup EXIT

mkdir -p /work
if ! mkdir "$lock_dir" 2>/dev/null; then
    echo "Another backup is running, or the backup lock is stale: $lock_dir" >&2
    exit 75
fi
lock_acquired=1

timestamp="$(date +%Y-%m-%dT%H-%M-%S%z)"
archive="victoria-${timestamp}"
work_dir="/work/${archive}"
db_dump="${work_dir}/postgres-${POSTGRES_DB}.dump"

mkdir -p "$work_dir"

echo "[$(date --iso-8601=seconds)] Starting backup archive ${archive}"

pg_dump \
    --host="$POSTGRES_HOST" \
    --username="$POSTGRES_USER" \
    --dbname="$POSTGRES_DB" \
    --format=custom \
    --file="$db_dump"

borg create \
    --stats \
    --compression "$BORG_COMPRESSION" \
    "$BORG_REPO::$archive" \
    "$db_dump" \
    /source/nextcloud

borg prune \
    --list \
    --glob-archives 'victoria-*' \
    --keep-daily "$BORG_KEEP_DAILY" \
    --keep-weekly "$BORG_KEEP_WEEKLY" \
    --keep-monthly "$BORG_KEEP_MONTHLY" \
    "$BORG_REPO"

borg compact "$BORG_REPO"

echo "[$(date --iso-8601=seconds)] Backup archive ${archive} completed"
