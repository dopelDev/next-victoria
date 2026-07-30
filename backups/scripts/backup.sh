#!/usr/bin/env bash
set -euo pipefail

BACKUP_TZ="${BACKUP_TZ:-UTC}"
BACKUP_REQUIRE_MAINTENANCE="${BACKUP_REQUIRE_MAINTENANCE:-1}"
BORG_REPO="${BORG_REPO:-/borgrepo}"
BORG_COMPRESSION="${BORG_COMPRESSION:-zstd,3}"
BORG_KEEP_DAILY="${BORG_KEEP_DAILY:-7}"
BORG_KEEP_WEEKLY="${BORG_KEEP_WEEKLY:-4}"
BORG_KEEP_MONTHLY="${BORG_KEEP_MONTHLY:-6}"
BACKUP_SKIP_PRUNE="${BACKUP_SKIP_PRUNE:-0}"
POSTGRES_HOST="${POSTGRES_HOST:-postgres}"
POSTGRES_DB="${POSTGRES_DB:-nextcloud}"
POSTGRES_USER="${POSTGRES_USER:-nextcloud}"
POSTGRES_PASSWORD="${POSTGRES_PASSWORD:-}"

export BORG_REPO
export PGPASSWORD="$POSTGRES_PASSWORD"
export TZ="$BACKUP_TZ"

[[ "$BACKUP_REQUIRE_MAINTENANCE" == "0" ||
    "$BACKUP_REQUIRE_MAINTENANCE" == "1" ]] || {
    echo "BACKUP_REQUIRE_MAINTENANCE must be 0 or 1." >&2
    exit 1
}
[[ "$BACKUP_SKIP_PRUNE" == "0" || "$BACKUP_SKIP_PRUNE" == "1" ]] || {
    echo "BACKUP_SKIP_PRUNE must be 0 or 1." >&2
    exit 1
}

timestamp="$(date +%Y-%m-%dT%H-%M-%S-%N%z)"
if [[ "$BACKUP_SKIP_PRUNE" == "1" ]]; then
    archive="checkpoint-victoria-${timestamp}"
else
    archive="victoria-${timestamp}"
fi
work_dir="/work/${archive}"
db_dump="${work_dir}/postgres-${POSTGRES_DB}.dump"

cleanup() {
    rm -rf "$work_dir"
}
trap cleanup EXIT

mkdir -p "$work_dir"

if [[ "$BACKUP_REQUIRE_MAINTENANCE" == "1" ]]; then
    nextcloud_config="/source/nextcloud/config/config.php"
    [[ -r "$nextcloud_config" ]] || {
        echo "Nextcloud config is not readable at $nextcloud_config." >&2
        exit 1
    }
    effective_maintenance="$(
        php -r '
            class OC {
                public static $SERVERROOT = "/source/nextcloud";
            }
            $CONFIG = [];
            require "/source/nextcloud/config/config.php";
            $merged = $CONFIG;
            foreach (glob("/source/nextcloud/config/*.config.php") ?: [] as $file) {
                $CONFIG = [];
                require $file;
                $merged = array_merge($merged, $CONFIG);
            }
            echo !empty($merged["maintenance"]) ? "true" : "false";
        '
    )"
    [[ "$effective_maintenance" == "true" ]] || {
        echo "Refusing a potentially inconsistent backup: enable Nextcloud maintenance mode first." >&2
        exit 1
    }
fi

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

if [[ "$BACKUP_SKIP_PRUNE" == "1" ]]; then
    echo "[$(date --iso-8601=seconds)] Retention pruning skipped for checkpoint"
else
    # The normal retention selector deliberately excludes
    # checkpoint-victoria-* archives.
    borg prune \
        --list \
        --glob-archives 'victoria-*' \
        --keep-daily "$BORG_KEEP_DAILY" \
        --keep-weekly "$BORG_KEEP_WEEKLY" \
        --keep-monthly "$BORG_KEEP_MONTHLY" \
        "$BORG_REPO"

    borg compact "$BORG_REPO"
fi

echo "[$(date --iso-8601=seconds)] Backup archive ${archive} completed"
