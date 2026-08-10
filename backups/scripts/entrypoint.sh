#!/usr/bin/env bash
set -Eeuo pipefail

umask 077

BACKUP_CRON="${BACKUP_CRON:-0 3 * * *}"
BACKUP_TZ="${BACKUP_TZ:-UTC}"
BORG_REPO="${BORG_REPO:-/borgrepo}"
BORG_KEEP_WITHIN="${BORG_KEEP_WITHIN:-1d}"
BORG_MAX_ARCHIVES="${BORG_MAX_ARCHIVES:-64}"

export BORG_REPO BORG_KEEP_WITHIN BORG_MAX_ARCHIVES

if [[ -n "${BORG_PASSPHRASE_FILE:-}" ]]; then
    export BORG_PASSPHRASE
    BORG_PASSPHRASE="$(<"$BORG_PASSPHRASE_FILE")"
fi

if [[ -z "${BORG_PASSPHRASE:-}" ]]; then
    echo "BORG_PASSPHRASE or BORG_PASSPHRASE_FILE is required." >&2
    exit 1
fi

bash /usr/local/bin/retention.sh --validate-only

if [[ ! "$BACKUP_TZ" =~ ^[[:alnum:]_+-]+(/[[:alnum:]_+-]+)*$ ]] || \
    [[ ! -f "/usr/share/zoneinfo/$BACKUP_TZ" ]]; then
    echo "BACKUP_TZ is not an installed IANA timezone: $BACKUP_TZ" >&2
    exit 2
fi
ln -snf -- "/usr/share/zoneinfo/$BACKUP_TZ" /etc/localtime
printf '%s\n' "$BACKUP_TZ" >/etc/timezone

mkdir -p "$BORG_REPO" /work /var/log/victoria-backups

require_borg_repo() {
    [[ -f "$BORG_REPO/config" ]] || {
        printf 'Borg repository is not initialized at %s.\n' "$BORG_REPO" >&2
        exit 2
    }
}

if [[ "${1:-}" == "backup-now" ]]; then
    if [[ ! -f "$BORG_REPO/config" ]]; then
        echo "Initializing Borg repository at $BORG_REPO"
        borg init --encryption=repokey "$BORG_REPO"
    fi
    exec /usr/local/bin/backup.sh
fi

case "${1:-}" in
    borg-list)
        require_borg_repo
        exec borg list --glob-archives 'victoria-*' --sort-by timestamp "$BORG_REPO"
        ;;
    borg-info)
        require_borg_repo
        [[ "$#" == 2 ]] || {
            printf 'Usage: borg-info victoria-YYYY-MM-DDTHH-MM-SS+ZZZZ\n' >&2
            exit 2
        }
        [[ "$2" =~ ^victoria-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}[+-][0-9]{4}$ ]] || {
            printf 'Invalid Victoria archive name: %s\n' "$2" >&2
            exit 2
        }
        exec borg info "$BORG_REPO::$2"
        ;;
    borg-check)
        require_borg_repo
        exec borg check "$BORG_REPO"
        ;;
    backup-status)
        require_borg_repo
        exec /usr/local/bin/status.sh
        ;;
esac

if [[ "${1:-}" == "backup-cron" ]]; then
    shift
fi

if [[ "$#" -gt 0 ]]; then
    exec "$@"
fi

if [[ ! -f "$BORG_REPO/config" ]]; then
    echo "Initializing Borg repository at $BORG_REPO"
    borg init --encryption=repokey "$BORG_REPO"
fi

read -r -a cron_fields <<<"$BACKUP_CRON"
if [[ "$BACKUP_CRON" == *$'\n'* ]] || (( ${#cron_fields[@]} != 5 )); then
    echo "BACKUP_CRON must contain exactly five fields on one line." >&2
    exit 2
fi
for cron_field in "${cron_fields[@]}"; do
    if [[ ! "$cron_field" =~ ^[[:alnum:]*/?,_-]+$ ]]; then
        echo "BACKUP_CRON contains an unsafe field: $cron_field" >&2
        exit 2
    fi
done

cron_env=/run/victoria-backup.env
cron_runner=/usr/local/bin/victoria-backup-cron

: >"$cron_env"
for variable in \
    BORG_REPO BORG_PASSPHRASE BACKUP_TZ POSTGRES_HOST POSTGRES_DB \
    POSTGRES_USER POSTGRES_PASSWORD BORG_COMPRESSION BORG_KEEP_WITHIN \
    BORG_MAX_ARCHIVES BORG_KEEP_DAILY BORG_KEEP_WEEKLY BORG_KEEP_MONTHLY; do
    printf 'export %s=%q\n' "$variable" "${!variable:-}" >>"$cron_env"
done
chmod 0600 "$cron_env"

cat >"$cron_runner" <<'RUNNER'
#!/usr/bin/env bash
set -Eeuo pipefail
source /run/victoria-backup.env
exec /usr/local/bin/backup.sh
RUNNER
chmod 0700 "$cron_runner"

cat >/etc/cron.d/victoria-backup <<CRON
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
${cron_fields[*]} root $cron_runner >> /var/log/victoria-backups/backup.log 2>&1
CRON

chmod 0644 /etc/cron.d/victoria-backup

echo "Starting backup cron with schedule: $BACKUP_CRON ($BACKUP_TZ)"
exec cron -f
