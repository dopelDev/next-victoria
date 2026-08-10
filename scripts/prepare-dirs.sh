#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -P "$SCRIPT_DIR/.." && pwd)"
readonly SCRIPT_DIR REPO_ROOT

readonly -a HOST_WRITABLE_DIRS=(
    'nextcloud/volumes'
    'backups/restore'
    'backups/restore/work'
    'backups/exports'
)

# These bind-mount roots are created by the host user, but their ownership can
# legitimately be changed by the service process after the first start.
readonly -a CONTAINER_MANAGED_DIRS=(
    'nextcloud/volumes/html'
    'postgres/volumes/data'
    'postgres/volumes/log'
    'redis/volumes/data'
    'rsyslog/volumes/var/log'
    'backups/volumes/borgrepo'
    'backups/volumes/work'
)

die() {
    printf 'prepare-dirs: ERROR: %s\n' "$*" >&2
    exit 1
}

prepare_directory() {
    local relative_path="$1"
    local require_host_write="$2"
    local current="$REPO_ROOT"
    local component target
    local -a components

    IFS='/' read -r -a components <<<"$relative_path"
    for component in "${components[@]}"; do
        [[ -n "$component" && "$component" != '.' && "$component" != '..' ]] || \
            die "Unsafe path component in $relative_path"
        current="$current/$component"
        [[ ! -L "$current" ]] || die "Symlink rejected: $current"
        [[ ! -e "$current" || -d "$current" ]] || die "Expected a directory: $current"
    done

    target="$REPO_ROOT/$relative_path"
    mkdir -p -- "$target" || die "Could not create directory: $target"
    [[ -d "$target" && ! -L "$target" ]] || die "Could not prepare directory: $target"
    if [[ "$require_host_write" == 'yes' && ! -w "$target" ]]; then
        die "Host-managed directory is not writable by $(id -un): $target. Correct its host ownership before deployment."
    fi
}

main() {
    local relative_path

    [[ -f "$REPO_ROOT/docker-compose.yml" ]] || die 'docker-compose.yml is missing.'
    [[ -e "$REPO_ROOT/.git" ]] || die '.git marker is missing.'

    for relative_path in "${HOST_WRITABLE_DIRS[@]}"; do
        prepare_directory "$relative_path" yes
    done
    for relative_path in "${CONTAINER_MANAGED_DIRS[@]}"; do
        prepare_directory "$relative_path" no
    done

    printf '%s\n' 'Victoria host data directories are ready.'
}

main "$@"
