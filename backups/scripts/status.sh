#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR

BORG_REPO="${BORG_REPO:-/borgrepo}"
BORG_KEEP_WITHIN="${BORG_KEEP_WITHIN:-1d}"
BORG_MAX_ARCHIVES="${BORG_MAX_ARCHIVES:-64}"
BORG_KEEP_DAILY="${BORG_KEEP_DAILY:-7}"
BORG_KEEP_WEEKLY="${BORG_KEEP_WEEKLY:-4}"
BORG_KEEP_MONTHLY="${BORG_KEEP_MONTHLY:-6}"
BACKUP_CRON="${BACKUP_CRON:-0 3 * * *}"
BACKUP_TZ="${BACKUP_TZ:-UTC}"
BACKUP_WORK_ROOT="${BACKUP_WORK_ROOT:-/work}"

bash "$SCRIPT_DIR/retention.sh" --validate-only

[[ "$BACKUP_WORK_ROOT" == /* && "$BACKUP_WORK_ROOT" != '/' ]] || {
    printf 'BACKUP_WORK_ROOT must be an absolute path other than /: %s\n' \
        "$BACKUP_WORK_ROOT" >&2
    exit 2
}

[[ -f "$BORG_REPO/config" ]] || {
    printf 'Borg repository is not initialized at %s.\n' "$BORG_REPO" >&2
    exit 2
}

list_output=""
list_rc=0
list_output="$(
    borg list \
        --glob-archives 'victoria-*' \
        --sort-by timestamp \
        --format '{archive}{NL}' \
        "$BORG_REPO"
)" || list_rc=$?
if (( list_rc > 1 )); then
    printf 'Borg list failed with exit code %s; status is unavailable.\n' "$list_rc" >&2
    exit "$list_rc"
fi

status_rc=0
if (( list_rc == 1 )); then
    status_rc=1
    printf 'WARNING: Borg list completed with warnings.\n' >&2
fi

archives=()
if [[ -n "$list_output" ]]; then
    mapfile -t archives <<<"$list_output"
fi

archive_count="${#archives[@]}"

mkdir -p "$BACKUP_WORK_ROOT"
exec 9>>"$BACKUP_WORK_ROOT/.victoria-backup.lock"
if flock --nonblock 9; then
    backup_activity='idle'
    flock --unlock 9
else
    backup_activity='running'
fi

printf '%s\n' \
    'Victoria backup status' \
    "Borg version: $(borg --version)" \
    "Repository: $BORG_REPO" \
    "Backup activity: $backup_activity" \
    "Schedule: $BACKUP_CRON ($BACKUP_TZ)" \
    "Recent-all window: $BORG_KEEP_WITHIN" \
    "Archive count: $archive_count / $BORG_MAX_ARCHIVES" \
    "Long-term retention: daily=$BORG_KEEP_DAILY weekly=$BORG_KEEP_WEEKLY monthly=$BORG_KEEP_MONTHLY"

if (( archive_count > 0 )); then
    printf 'Oldest archive: %s\n' "${archives[0]}"
    printf 'Latest archive: %s\n' "${archives[archive_count - 1]}"
else
    printf 'Oldest archive: none\nLatest archive: none\n'
fi

printf '\nPhysical repository usage:\n'
du -sh -- "$BORG_REPO"
printf '\nRepository filesystem capacity:\n'
df -hP -- "$BORG_REPO"
printf '\nBorg deduplicated repository summary:\n'
info_rc=0
borg info "$BORG_REPO" || info_rc=$?
if (( info_rc > 1 )); then
    exit "$info_rc"
fi
if (( info_rc == 1 )); then
    status_rc=1
    printf 'WARNING: Borg info completed with warnings.\n' >&2
fi

max_archives="$((10#$BORG_MAX_ARCHIVES))"
if (( archive_count > max_archives )); then
    printf 'WARNING: archive count exceeds BORG_MAX_ARCHIVES.\n' >&2
    status_rc=1
elif (( archive_count == max_archives )); then
    printf 'WARNING: archive count reached BORG_MAX_ARCHIVES; oldest history is now discarded.\n' >&2
    status_rc=1
fi

exit "$status_rc"
