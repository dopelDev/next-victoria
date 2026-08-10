#!/usr/bin/env bash
set -Eeuo pipefail

BORG_REPO="${BORG_REPO:-/borgrepo}"
BORG_KEEP_WITHIN="${BORG_KEEP_WITHIN:-1d}"
BORG_MAX_ARCHIVES="${BORG_MAX_ARCHIVES:-64}"
BORG_KEEP_DAILY="${BORG_KEEP_DAILY:-7}"
BORG_KEEP_WEEKLY="${BORG_KEEP_WEEKLY:-4}"
BORG_KEEP_MONTHLY="${BORG_KEEP_MONTHLY:-6}"

readonly ARCHIVE_PATTERN='^victoria-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}[+-][0-9]{4}$'

warning_seen=0
compact_pending=0
archives=()

validate_config() {
    [[ "$BORG_KEEP_WITHIN" =~ ^[1-9][0-9]*[Hdwmy]$ ]] || {
        printf 'BORG_KEEP_WITHIN must be a positive Borg interval ending in H, d, w, m, or y: %s\n' \
            "$BORG_KEEP_WITHIN" >&2
        exit 2
    }
    [[ "$BORG_MAX_ARCHIVES" =~ ^[1-9][0-9]*$ ]] || {
        printf 'BORG_MAX_ARCHIVES must be a positive integer: %s\n' "$BORG_MAX_ARCHIVES" >&2
        exit 2
    }
    (( ${#BORG_MAX_ARCHIVES} <= 6 && 10#$BORG_MAX_ARCHIVES <= 100000 )) || {
        printf 'BORG_MAX_ARCHIVES must be between 1 and 100000: %s\n' "$BORG_MAX_ARCHIVES" >&2
        exit 2
    }

    local variable value
    for variable in BORG_KEEP_DAILY BORG_KEEP_WEEKLY BORG_KEEP_MONTHLY; do
        value="${!variable}"
        [[ "$value" =~ ^(0|[1-9][0-9]*)$ ]] || {
            printf '%s must be a non-negative integer: %s\n' "$variable" "$value" >&2
            exit 2
        }
        (( ${#value} <= 6 && 10#$value <= 100000 )) || {
            printf '%s must be between 0 and 100000: %s\n' "$variable" "$value" >&2
            exit 2
        }
    done
}

run_borg_allow_warning() {
    local operation="$1"
    local command_rc=0
    shift

    "$@" || command_rc=$?
    if (( command_rc > 1 )); then
        printf 'Borg %s failed with exit code %s.\n' "$operation" "$command_rc" >&2
        return "$command_rc"
    fi
    if (( command_rc == 1 )); then
        warning_seen=1
        printf 'Borg %s completed with warnings; continuing retention.\n' "$operation" >&2
    fi
}

load_archives() {
    local list_output=""
    local list_rc=0

    list_output="$(
        borg list \
            --glob-archives 'victoria-*' \
            --sort-by timestamp \
            --format '{archive}{NL}' \
            "$BORG_REPO"
    )" || list_rc=$?

    if (( list_rc > 1 )); then
        printf 'Borg list failed with exit code %s; archive ceiling was not evaluated.\n' \
            "$list_rc" >&2
        return "$list_rc"
    fi
    if (( list_rc == 1 )); then
        warning_seen=1
        printf 'Borg list completed with warnings; validating its result.\n' >&2
    fi

    archives=()
    if [[ -n "$list_output" ]]; then
        mapfile -t archives <<<"$list_output"
    fi
}

compact_pending_on_exit() {
    local exit_code=$?
    local compact_rc=0

    trap - EXIT
    if (( compact_pending )); then
        printf 'Retention exited after repository changes; attempting Borg compact.\n' >&2
        borg compact "$BORG_REPO" || compact_rc=$?
        if (( compact_rc != 0 )); then
            printf 'Best-effort Borg compact exited with code %s.\n' "$compact_rc" >&2
            (( exit_code != 0 )) || exit_code="$compact_rc"
        fi
    fi

    exit "$exit_code"
}

validate_config

case "${1:-}" in
    '') ;;
    --validate-only) exit 0 ;;
    *) printf 'Usage: retention.sh [--validate-only]\n' >&2; exit 2 ;;
esac

trap compact_pending_on_exit EXIT

run_borg_allow_warning prune borg prune \
    --list \
    --glob-archives 'victoria-*' \
    --keep-within "$BORG_KEEP_WITHIN" \
    --keep-daily "$BORG_KEEP_DAILY" \
    --keep-weekly "$BORG_KEEP_WEEKLY" \
    --keep-monthly "$BORG_KEEP_MONTHLY" \
    "$BORG_REPO"
compact_pending=1

load_archives

archive_count="${#archives[@]}"
max_archives="$((10#$BORG_MAX_ARCHIVES))"
if (( archive_count > max_archives )); then
    delete_count="$((archive_count - max_archives))"
    delete_candidates=("${archives[@]:0:delete_count}")

    for archive in "${delete_candidates[@]}"; do
        [[ "$archive" =~ $ARCHIVE_PATTERN ]] || {
            printf 'Refusing to enforce the archive ceiling on an unexpected name: %s\n' \
                "$archive" >&2
            exit 2
        }
    done

    printf 'Archive ceiling exceeded (%s > %s); deleting %s oldest Victoria archive(s).\n' \
        "$archive_count" "$max_archives" "$delete_count" >&2

    delete_batch_size=100
    for (( offset = 0; offset < delete_count; offset += delete_batch_size )); do
        batch_count="$((delete_count - offset))"
        (( batch_count > delete_batch_size )) && batch_count="$delete_batch_size"
        delete_archives=("${delete_candidates[@]:offset:batch_count}")

        run_borg_allow_warning delete \
            borg delete --stats "$BORG_REPO" "${delete_archives[@]}"
    done

    load_archives
    archive_count="${#archives[@]}"
    (( archive_count <= max_archives )) || {
        printf 'Archive ceiling enforcement is incomplete (%s > %s).\n' \
            "$archive_count" "$max_archives" >&2
        exit 2
    }
fi

compact_pending=0
run_borg_allow_warning compact borg compact "$BORG_REPO"
printf 'Retention complete: %s Victoria archive(s), hard limit %s.\n' \
    "$archive_count" "$max_archives"

if (( warning_seen )); then
    printf 'Retention completed with Borg warnings; inspect the backup log.\n' >&2
    exit 1
fi
