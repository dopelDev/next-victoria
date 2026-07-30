#!/usr/bin/env bash
set -euo pipefail

BACKUP_CRON="${BACKUP_CRON:-0 3 * * *}"
BACKUP_TZ="${BACKUP_TZ:-UTC}"
BORG_REPO="${BORG_REPO:-/borgrepo}"

export BORG_REPO

[[ "$BACKUP_CRON" != *$'\n'* && "$BACKUP_CRON" != *$'\r'* ]] || {
    echo "BACKUP_CRON must be a single line." >&2
    exit 1
}
read -r -a cron_fields <<<"$BACKUP_CRON"
[[ "${#cron_fields[@]}" -eq 5 ]] || {
    echo "BACKUP_CRON must contain exactly five cron fields." >&2
    exit 1
}
[[ "${BACKUP_REQUIRE_MAINTENANCE:-1}" == "0" ||
    "${BACKUP_REQUIRE_MAINTENANCE:-1}" == "1" ]] || {
    echo "BACKUP_REQUIRE_MAINTENANCE must be 0 or 1." >&2
    exit 1
}
[[ "$BACKUP_TZ" != *..* &&
    -f "/usr/share/zoneinfo/$BACKUP_TZ" ]] || {
    echo "BACKUP_TZ does not identify an installed timezone." >&2
    exit 1
}

ln -snf "/usr/share/zoneinfo/$BACKUP_TZ" /etc/localtime
printf '%s\n' "$BACKUP_TZ" >/etc/timezone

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
grep -Eq '^[[:space:]]*key[[:space:]]*=' "$BORG_REPO/config" || {
    echo "Refusing an existing Borg repository without an embedded encrypted repokey." >&2
    exit 1
}

if [[ "${1:-}" == "backup-now" ]]; then
    exec /usr/local/bin/backup.sh
fi

if [[ "${1:-}" == "backup-cron" ]]; then
    shift
fi

if [[ "$#" -gt 0 ]]; then
    exec "$@"
fi

cron_environment="/run/victoria-backup.env"
umask 077
{
    printf 'export BORG_REPO=%q\n' "$BORG_REPO"
    printf 'export BORG_PASSPHRASE=%q\n' "$BORG_PASSPHRASE"
    printf 'export BACKUP_TZ=%q\n' "$BACKUP_TZ"
    printf 'export BACKUP_REQUIRE_MAINTENANCE=%q\n' \
        "${BACKUP_REQUIRE_MAINTENANCE:-1}"
    printf 'export POSTGRES_HOST=%q\n' "${POSTGRES_HOST:-postgres}"
    printf 'export POSTGRES_DB=%q\n' "${POSTGRES_DB:-nextcloud}"
    printf 'export POSTGRES_USER=%q\n' "${POSTGRES_USER:-nextcloud}"
    printf 'export POSTGRES_PASSWORD=%q\n' "${POSTGRES_PASSWORD:-}"
    printf 'export BORG_COMPRESSION=%q\n' "${BORG_COMPRESSION:-zstd,3}"
    printf 'export BORG_KEEP_DAILY=%q\n' "${BORG_KEEP_DAILY:-7}"
    printf 'export BORG_KEEP_WEEKLY=%q\n' "${BORG_KEEP_WEEKLY:-4}"
    printf 'export BORG_KEEP_MONTHLY=%q\n' "${BORG_KEEP_MONTHLY:-6}"
} >"$cron_environment"
chmod 0600 "$cron_environment"

cat >/etc/cron.d/victoria-backup <<CRON
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

$BACKUP_CRON root /bin/bash -c '. /run/victoria-backup.env; exec /usr/local/bin/backup.sh' >> /var/log/victoria-backups/backup.log 2>&1
CRON

chmod 0644 /etc/cron.d/victoria-backup

echo "Starting backup cron with schedule: $BACKUP_CRON ($BACKUP_TZ)"
exec cron -f
