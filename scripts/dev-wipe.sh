#!/usr/bin/env bash
set -Eeuo pipefail

readonly REQUIRED_CONFIRMATION='WIPE-VICTORIA-DEV'
SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -P "$SCRIPT_DIR/.." && pwd)"
readonly SCRIPT_DIR REPO_ROOT
readonly LOCK_DIR="$REPO_ROOT/.victoria-operation.lock"

readonly -a DATA_PATHS=(
    'nextcloud/volumes/html'
    'postgres/volumes/data'
    'postgres/volumes/log'
    'redis/volumes/data'
    'rsyslog/volumes/var/log'
    'backups/volumes/work'
)

declare -a validated_targets=()
lock_acquired=0

die() {
    printf 'dev-wipe: ERROR: %s\n' "$*" >&2
    exit 1
}

cleanup() {
    local exit_code=$?

    if (( lock_acquired )); then
        rmdir -- "$LOCK_DIR" 2>/dev/null || true
    fi

    exit "$exit_code"
}
trap cleanup EXIT

require_project_root() {
    [[ -f "$REPO_ROOT/docker-compose.yml" ]] || die 'docker-compose.yml is missing.'
    [[ -f "$REPO_ROOT/Makefile" ]] || die 'Makefile is missing.'
    [[ -e "$REPO_ROOT/.git" ]] || die '.git marker is missing.'
    [[ -f "$REPO_ROOT/.env" ]] || die '.env is missing; refusing to select a Compose project implicitly.'
}

validate_target() {
    local relative_path="$1"
    local current="$REPO_ROOT"
    local target="$REPO_ROOT/$relative_path"
    local canonical root_device target_device unwritable
    local -a components

    [[ "$relative_path" != /* ]] || die "Absolute allowlist entry: $relative_path"
    [[ "$relative_path" != *'..'* ]] || die "Unsafe allowlist entry: $relative_path"

    IFS='/' read -r -a components <<<"$relative_path"
    for component in "${components[@]}"; do
        [[ -n "$component" && "$component" != '.' && "$component" != '..' ]] || \
            die "Unsafe path component in: $relative_path"
        current="$current/$component"
        [[ ! -L "$current" ]] || die "Symlink rejected: $current"
        if [[ -e "$current" && ! -d "$current" ]]; then
            die "Expected a directory: $current"
        fi
    done

    [[ -d "$target" ]] || return 0

    canonical="$(realpath -e -- "$target")"
    [[ "$canonical" == "$target" ]] || die "Resolved path differs from allowlist path: $target"

    root_device="$(stat -c '%d' -- "$REPO_ROOT")"
    target_device="$(stat -c '%d' -- "$target")"
    [[ "$target_device" == "$root_device" ]] || \
        die "External filesystem or mount rejected: $target"

    unwritable="$(find "$target" -xdev -type d ! -writable -print -quit)"
    if [[ -n "$unwritable" ]]; then
        die "Insufficient permission under $target (first blocked directory: $unwritable). Re-run this audited command with the required privileges."
    fi

    validated_targets+=("$target")
}

empty_target() {
    local target="$1"
    local canonical

    [[ -d "$target" && ! -L "$target" ]] || die "Target changed after validation: $target"
    canonical="$(realpath -e -- "$target")"
    [[ "$canonical" == "$target" ]] || die "Target escaped after validation: $target"
    [[ "$(stat -c '%d' -- "$target")" == "$(stat -c '%d' -- "$REPO_ROOT")" ]] || \
        die "Target filesystem changed after validation: $target"

    find "$target" -xdev -mindepth 1 -depth -delete
}

main() {
    local compose_value="${COMPOSE:-docker compose}"
    local -a compose_command
    local relative_path target

    [[ "${CONFIRM:-}" == "$REQUIRED_CONFIRMATION" ]] || \
        die "Refusing destructive wipe. Use CONFIRM=$REQUIRED_CONFIRMATION."

    require_project_root

    if ! mkdir -- "$LOCK_DIR" 2>/dev/null; then
        die "Another restore or wipe is active, or the lock is stale: $LOCK_DIR"
    fi
    lock_acquired=1

    for relative_path in "${DATA_PATHS[@]}"; do
        validate_target "$relative_path"
    done

    read -r -a compose_command <<<"$compose_value"
    (( ${#compose_command[@]} > 0 )) || die 'COMPOSE command is empty.'
    command -v "${compose_command[0]}" >/dev/null 2>&1 || \
        die "Compose executable not found: ${compose_command[0]}"

    printf '%s\n' 'Stopping repository containers without deleting Docker volumes...'
    "${compose_command[@]}" \
        --project-directory "$REPO_ROOT" \
        --env-file "$REPO_ROOT/.env" \
        down --remove-orphans

    for target in "${validated_targets[@]}"; do
        printf 'Emptying %s\n' "${target#"$REPO_ROOT/"}"
        empty_target "$target"
    done

    printf '%s\n' \
        'Development data wipe completed.' \
        'Preserved: .env, .git, nginx/, Borg repository, restore workspace, and exports.'
}

main "$@"
