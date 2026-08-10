#!/usr/bin/env bash
set -euo pipefail

BACKUP_CRON="${BACKUP_CRON:-0 3 * * *}"
BACKUP_TZ="${BACKUP_TZ:-UTC}"
BORG_REPO="${BORG_REPO:-/borgrepo}"

export BORG_REPO

if [[ -n "${BORG_PASSPHRASE_FILE:-}" ]]; then
    export BORG_PASSPHRASE
    BORG_PASSPHRASE="$(<"$BORG_PASSPHRASE_FILE")"
fi

if [[ -z "${BORG_PASSPHRASE:-}" ]]; then
    echo "BORG_PASSPHRASE or BORG_PASSPHRASE_FILE is required." >&2
    exit 1
fi

mkdir -p "$BORG_REPO" /work /var/log/victoria-backups

if [[ ! -f "$BORG_REPO/config" ]]; then
    echo "Initializing Borg repository at $BORG_REPO"
    borg init --encryption=repokey "$BORG_REPO"
fi

if [[ "${1:-}" == "backup-now" ]]; then
    exec /usr/local/bin/backup.sh
fi

if [[ "${1:-}" == "backup-cron" ]]; then
    shift
fi

if [[ "$#" -gt 0 ]]; then
    exec "$@"
fi

cat >/etc/cron.d/victoria-backup <<CRON
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
BORG_REPO=$BORG_REPO
BORG_PASSPHRASE=$BORG_PASSPHRASE
BACKUP_TZ=$BACKUP_TZ
POSTGRES_HOST=${POSTGRES_HOST:-postgres}
POSTGRES_DB=${POSTGRES_DB:-nextcloud}
POSTGRES_USER=${POSTGRES_USER:-nextcloud}
POSTGRES_PASSWORD=${POSTGRES_PASSWORD:-}
BORG_COMPRESSION=${BORG_COMPRESSION:-zstd,3}
BORG_KEEP_DAILY=${BORG_KEEP_DAILY:-7}
BORG_KEEP_WEEKLY=${BORG_KEEP_WEEKLY:-4}
BORG_KEEP_MONTHLY=${BORG_KEEP_MONTHLY:-6}

$BACKUP_CRON root /usr/local/bin/backup.sh >> /var/log/victoria-backups/backup.log 2>&1
CRON

chmod 0644 /etc/cron.d/victoria-backup

echo "Starting backup cron with schedule: $BACKUP_CRON ($BACKUP_TZ)"
exec cron -f
