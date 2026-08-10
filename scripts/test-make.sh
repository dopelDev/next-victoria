#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -P "$SCRIPT_DIR/.." && pwd)"
readonly SCRIPT_DIR REPO_ROOT

TEST_ROOT=''

log() {
    printf '[test-make] %s\n' "$*"
}

die() {
    printf '[test-make] ERROR: %s\n' "$*" >&2
    exit 1
}

cleanup() {
    local exit_code=$?

    if [[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]]; then
        find "$TEST_ROOT" -depth -delete 2>/dev/null || true
    fi

    exit "$exit_code"
}
trap cleanup EXIT

expect_failure() {
    local description="$1"
    shift

    if "$@" >/dev/null 2>&1; then
        die "$description unexpectedly succeeded."
    fi
}

expect_status() {
    local expected="$1"
    local description="$2"
    local actual
    shift 2

    set +e
    "$@"
    actual=$?
    set -e
    [[ "$actual" == "$expected" ]] || \
        die "$description returned $actual; expected $expected."
}

assert_file() {
    [[ -f "$1" ]] || die "Expected preserved file: $1"
}

assert_empty_directory() {
    local directory="$1"

    [[ -d "$directory" ]] || die "Expected directory to remain: $directory"
    if [[ -n "$(find "$directory" -mindepth 1 -print -quit)" ]]; then
        die "Expected directory to be empty: $directory"
    fi
}

make_fake_docker() {
    local fake_bin="$1"

    mkdir -p "$fake_bin"
    cat >"$fake_bin/docker" <<'FAKE_DOCKER'
#!/usr/bin/env bash
set -Eeuo pipefail
printf '%s\n' "$*" >>"${FAKE_DOCKER_LOG:?}"
FAKE_DOCKER
    chmod 0700 "$fake_bin/docker"
}

test_make_surface() {
    local fake_bin="$TEST_ROOT/fake-bin"
    local fake_log="$TEST_ROOT/docker.log"
    local help_output

    make_fake_docker "$fake_bin"
    : >"$fake_log"

    help_output="$(make --no-print-directory -s -C "$REPO_ROOT" help)"
    grep -q 'config-render' <<<"$help_output" || die 'help omits config-render.'
    grep -q 'preflight' <<<"$help_output" || die 'help omits preflight.'
    grep -q 'prepare' <<<"$help_output" || die 'help omits prepare.'
    grep -q 'backup-status' <<<"$help_output" || die 'help omits backup-status.'
    grep -q 'backup-list' <<<"$help_output" || die 'help omits backup-list.'
    grep -q 'backup-info' <<<"$help_output" || die 'help omits backup-info.'
    grep -q 'backup-check' <<<"$help_output" || die 'help omits backup-check.'
    grep -q 'dev-wipe' <<<"$help_output" || die 'help omits dev-wipe.'
    if grep -Eq 'certbot|test-upgrade-path' <<<"$help_output"; then
        die 'help still exposes TLS or abandoned migration targets.'
    fi

    PATH="$fake_bin:$PATH" FAKE_DOCKER_LOG="$fake_log" \
        make --no-print-directory -s -C "$REPO_ROOT" config
    grep -Fxq 'compose --env-file .env config --quiet' "$fake_log" || \
        die 'make config did not use secret-safe Compose validation.'

    : >"$fake_log"
    expect_failure 'config-render without confirmation' \
        env PATH="$fake_bin:$PATH" FAKE_DOCKER_LOG="$fake_log" \
        make --no-print-directory -s -C "$REPO_ROOT" config-render
    [[ ! -s "$fake_log" ]] || die 'config-render invoked Compose before confirmation.'

    PATH="$fake_bin:$PATH" FAKE_DOCKER_LOG="$fake_log" \
        make --no-print-directory -s -C "$REPO_ROOT" \
        config-render CONFIRM=SHOW-VICTORIA-SECRETS >/dev/null
    grep -Fxq 'compose --env-file .env config' "$fake_log" || \
        die 'Confirmed config-render did not invoke Compose.'

    : >"$fake_log"
    PATH="$fake_bin:$PATH" FAKE_DOCKER_LOG="$fake_log" \
        make --no-print-directory -s -C "$REPO_ROOT" backup-status
    grep -Fxq 'compose run --rm --no-deps backups backup-status' "$fake_log" || \
        die 'backup-status did not invoke its Borg status wrapper.'

    : >"$fake_log"
    PATH="$fake_bin:$PATH" FAKE_DOCKER_LOG="$fake_log" \
        make --no-print-directory -s -C "$REPO_ROOT" backup-list
    grep -Fxq 'compose run --rm --no-deps backups borg-list' "$fake_log" || \
        die 'backup-list did not invoke borg-list.'

    : >"$fake_log"
    expect_failure 'backup-info without ARCHIVE' \
        env PATH="$fake_bin:$PATH" FAKE_DOCKER_LOG="$fake_log" \
        make --no-print-directory -s -C "$REPO_ROOT" backup-info
    [[ ! -s "$fake_log" ]] || die 'backup-info invoked Docker without ARCHIVE.'

    PATH="$fake_bin:$PATH" FAKE_DOCKER_LOG="$fake_log" \
        make --no-print-directory -s -C "$REPO_ROOT" \
        backup-info ARCHIVE=victoria-2026-08-10T03-00-00-0500
    grep -Fxq \
        'compose run --rm --no-deps backups borg-info victoria-2026-08-10T03-00-00-0500' \
        "$fake_log" || die 'backup-info did not invoke borg-info for the selected archive.'

    : >"$fake_log"
    expect_failure 'backup-info with shell metacharacters' \
        env PATH="$fake_bin:$PATH" FAKE_DOCKER_LOG="$fake_log" \
        make --no-print-directory -s -C "$REPO_ROOT" backup-info \
        'ARCHIVE=victoria-2026-08-10T03-00-00-0500"; false; #'
    [[ ! -s "$fake_log" ]] || \
        die 'backup-info invoked Docker before validating the archive on the host.'

    : >"$fake_log"
    PATH="$fake_bin:$PATH" FAKE_DOCKER_LOG="$fake_log" \
        make --no-print-directory -s -C "$REPO_ROOT" backup-check
    grep -Fxq 'compose run --rm --no-deps backups borg-check' "$fake_log" || \
        die 'backup-check did not invoke borg-check.'
}

test_retention_guards_and_ceiling() {
    local fake_bin="$TEST_ROOT/retention-fake-bin"
    local fake_log="$TEST_ROOT/retention-borg.log"
    local archive_state="$TEST_ROOT/retention-archives"
    local backup_work="$TEST_ROOT/backup-work"
    local status_output="$TEST_ROOT/backup-status.out"
    local status_error="$TEST_ROOT/backup-status.err"
    local status_repo="$TEST_ROOT/status-repo"
    local i day hour

    mkdir -p "$fake_bin"
    cat >"$fake_bin/borg" <<'FAKE_BORG'
#!/usr/bin/env bash
set -Eeuo pipefail
printf '%s\n' "$*" >>"${FAKE_BORG_LOG:?}"
case "${1:-}" in
    create)
        exit "${FAKE_BORG_CREATE_RC:-0}"
        ;;
    prune)
        exit "${FAKE_BORG_PRUNE_RC:-0}"
        ;;
    list)
        [[ ! -f "${FAKE_BORG_ARCHIVES_FILE:-}" ]] || cat "$FAKE_BORG_ARCHIVES_FILE"
        exit "${FAKE_BORG_LIST_RC:-0}"
        ;;
    delete)
        delete_rc="${FAKE_BORG_DELETE_RC:-0}"
        if (( delete_rc <= 1 )); then
            shift 3
            for archive in "$@"; do
                awk -v target="$archive" '$0 != target' "$FAKE_BORG_ARCHIVES_FILE" \
                    >"$FAKE_BORG_ARCHIVES_FILE.tmp"
                mv "$FAKE_BORG_ARCHIVES_FILE.tmp" "$FAKE_BORG_ARCHIVES_FILE"
            done
        fi
        exit "$delete_rc"
        ;;
    compact)
        exit "${FAKE_BORG_COMPACT_RC:-0}"
        ;;
    info)
        exit "${FAKE_BORG_INFO_RC:-0}"
        ;;
    --version)
        printf 'borg 1.2.test\n'
        ;;
esac
FAKE_BORG
    cat >"$fake_bin/pg_dump" <<'FAKE_PG_DUMP'
#!/usr/bin/env bash
set -Eeuo pipefail
for argument in "$@"; do
    if [[ "$argument" == --file=* ]]; then
        : >"${argument#--file=}"
    fi
done
FAKE_PG_DUMP
    chmod 0700 "$fake_bin/borg"
    chmod 0700 "$fake_bin/pg_dump"
    : >"$fake_log"
    printf '%s\n' \
        victoria-2026-08-06T03-00-00-0500 \
        victoria-2026-08-07T03-00-00-0500 \
        victoria-2026-08-08T03-00-00-0500 \
        victoria-2026-08-09T03-00-00-0500 \
        victoria-2026-08-10T03-00-00-0500 \
        >"$archive_state"

    PATH="$fake_bin:$PATH" FAKE_BORG_LOG="$fake_log" \
        FAKE_BORG_ARCHIVES_FILE="$archive_state" \
        BORG_REPO=/borgrepo BORG_KEEP_WITHIN=1d BORG_MAX_ARCHIVES=3 \
        bash "$REPO_ROOT/backups/scripts/retention.sh" >/dev/null

    grep -Fxq \
        'prune --list --glob-archives victoria-* --keep-within 1d --keep-daily 7 --keep-weekly 4 --keep-monthly 6 /borgrepo' \
        "$fake_log" || die 'Retention did not pass the recent-all window to borg prune.'
    grep -Fxq \
        'delete --stats /borgrepo victoria-2026-08-06T03-00-00-0500 victoria-2026-08-07T03-00-00-0500' \
        "$fake_log" || die 'Retention did not delete only the oldest archives above the hard ceiling.'
    grep -Fxq 'compact /borgrepo' "$fake_log" || \
        die 'Retention did not compact after enforcing the archive ceiling.'
    [[ "$(wc -l <"$archive_state")" == 3 ]] || \
        die 'Retention did not leave the configured number of archives.'

    printf '%s\n' \
        victoria-2026-08-06T03-00-00-0500 \
        victoria-2026-08-07T03-00-00-0500 \
        victoria-2026-08-08T03-00-00-0500 \
        victoria-2026-08-09T03-00-00-0500 \
        victoria-2026-08-10T03-00-00-0500 \
        >"$archive_state"
    : >"$fake_log"
    expect_status 1 'retention with Borg warnings' \
        env PATH="$fake_bin:$PATH" FAKE_BORG_LOG="$fake_log" \
        FAKE_BORG_ARCHIVES_FILE="$archive_state" \
        FAKE_BORG_PRUNE_RC=1 FAKE_BORG_DELETE_RC=1 \
        BORG_REPO=/borgrepo BORG_KEEP_WITHIN=1d BORG_MAX_ARCHIVES=3 \
        bash "$REPO_ROOT/backups/scripts/retention.sh" >/dev/null 2>&1
    grep -Fxq 'compact /borgrepo' "$fake_log" || \
        die 'Retention skipped compact after a non-fatal Borg warning.'
    [[ "$(wc -l <"$archive_state")" == 3 ]] || \
        die 'Retention skipped the ceiling after a non-fatal Borg warning.'

    : >"$fake_log"
    expect_status 2 'retention with a fatal Borg list error' \
        env PATH="$fake_bin:$PATH" FAKE_BORG_LOG="$fake_log" \
        FAKE_BORG_ARCHIVES_FILE="$archive_state" FAKE_BORG_LIST_RC=2 \
        BORG_REPO=/borgrepo BORG_KEEP_WITHIN=1d BORG_MAX_ARCHIVES=3 \
        bash "$REPO_ROOT/backups/scripts/retention.sh" >/dev/null 2>&1
    grep -Fxq 'compact /borgrepo' "$fake_log" || \
        die 'Retention did not compact after prune was followed by a fatal list error.'

    : >"$archive_state"
    for (( i = 0; i < 205; i++ )); do
        day="$((1 + i / 24))"
        hour="$((i % 24))"
        printf 'victoria-2026-07-%02dT%02d-00-00-0500\n' "$day" "$hour" \
            >>"$archive_state"
    done
    : >"$fake_log"
    PATH="$fake_bin:$PATH" FAKE_BORG_LOG="$fake_log" \
        FAKE_BORG_ARCHIVES_FILE="$archive_state" \
        BORG_REPO=/borgrepo BORG_KEEP_WITHIN=1d BORG_MAX_ARCHIVES=3 \
        bash "$REPO_ROOT/backups/scripts/retention.sh" >/dev/null
    [[ "$(wc -l <"$archive_state")" == 3 ]] || \
        die 'Multi-batch retention did not leave the configured ceiling.'
    [[ "$(grep -c '^delete --stats ' "$fake_log")" == 3 ]] || \
        die 'Multi-batch retention did not split deletes into bounded calls.'

    : >"$archive_state"
    for (( i = 0; i < 101; i++ )); do
        day="$((1 + i / 24))"
        hour="$((i % 24))"
        printf 'victoria-2026-06-%02dT%02d-00-00-0500\n' "$day" "$hour" \
            >>"$archive_state"
    done
    printf '%s\n' \
        'victoria-unexpected-name' \
        'victoria-2026-12-31T23-59-59-0500' \
        >>"$archive_state"
    : >"$fake_log"
    expect_status 2 'multi-batch retention with a later invalid archive name' \
        env PATH="$fake_bin:$PATH" FAKE_BORG_LOG="$fake_log" \
        FAKE_BORG_ARCHIVES_FILE="$archive_state" \
        BORG_REPO=/borgrepo BORG_KEEP_WITHIN=1d BORG_MAX_ARCHIVES=1 \
        bash "$REPO_ROOT/backups/scripts/retention.sh" >/dev/null 2>&1
    ! grep -Fq 'delete --stats ' "$fake_log" || \
        die 'Retention deleted an early batch before validating every victim.'
    grep -Fxq 'compact /borgrepo' "$fake_log" || \
        die 'Retention did not compact after rejecting an unexpected archive name.'

    : >"$fake_log"
    expect_failure 'retention with a lowercase hour unit' \
        env PATH="$fake_bin:$PATH" FAKE_BORG_LOG="$fake_log" \
        BORG_KEEP_WITHIN=24h BORG_MAX_ARCHIVES=64 \
        bash "$REPO_ROOT/backups/scripts/retention.sh" --validate-only
    [[ ! -s "$fake_log" ]] || die 'Invalid retention invoked Borg.'

    expect_failure 'retention with a zero archive ceiling' \
        env PATH="$fake_bin:$PATH" FAKE_BORG_LOG="$fake_log" \
        BORG_KEEP_WITHIN=1d BORG_MAX_ARCHIVES=0 \
        bash "$REPO_ROOT/backups/scripts/retention.sh" --validate-only
    [[ ! -s "$fake_log" ]] || die 'Invalid archive ceiling invoked Borg.'

    expect_failure 'retention with a negative daily value' \
        env PATH="$fake_bin:$PATH" FAKE_BORG_LOG="$fake_log" \
        BORG_KEEP_WITHIN=1d BORG_MAX_ARCHIVES=64 BORG_KEEP_DAILY=-1 \
        bash "$REPO_ROOT/backups/scripts/retention.sh" --validate-only
    [[ ! -s "$fake_log" ]] || die 'Invalid long-term retention invoked Borg.'

    mkdir -p "$backup_work"
    : >"$archive_state"
    : >"$fake_log"
    expect_status 1 'backup with a non-fatal Borg create warning' \
        env PATH="$fake_bin:$PATH" FAKE_BORG_LOG="$fake_log" \
        FAKE_BORG_ARCHIVES_FILE="$archive_state" FAKE_BORG_CREATE_RC=1 \
        BORG_REPO=/borgrepo BORG_KEEP_WITHIN=1d BORG_MAX_ARCHIVES=64 \
        BACKUP_WORK_ROOT="$backup_work" BACKUP_TZ=UTC POSTGRES_PASSWORD=test \
        bash "$REPO_ROOT/backups/scripts/backup.sh" >/dev/null 2>&1
    grep -Fq 'create --stats ' "$fake_log" || die 'Backup did not invoke borg create.'
    grep -Fq 'prune --list ' "$fake_log" || \
        die 'Backup skipped retention after a non-fatal Borg create warning.'
    grep -Fxq 'compact /borgrepo' "$fake_log" || \
        die 'Backup skipped compact after a non-fatal Borg create warning.'

    : >"$fake_log"
    expect_status 2 'backup with a fatal Borg create error' \
        env PATH="$fake_bin:$PATH" FAKE_BORG_LOG="$fake_log" \
        FAKE_BORG_ARCHIVES_FILE="$archive_state" FAKE_BORG_CREATE_RC=2 \
        BORG_REPO=/borgrepo BORG_KEEP_WITHIN=1d BORG_MAX_ARCHIVES=64 \
        BACKUP_WORK_ROOT="$backup_work" BACKUP_TZ=UTC POSTGRES_PASSWORD=test \
        bash "$REPO_ROOT/backups/scripts/backup.sh" >/dev/null 2>&1
    ! grep -Fq 'prune --list ' "$fake_log" || \
        die 'Backup ran retention after a fatal Borg create error.'

    : >"$fake_log"
    exec 8>>"$backup_work/.victoria-backup.lock"
    flock --nonblock 8 || die 'Could not acquire the fixture backup lock.'
    expect_status 75 'backup while its kernel lock is held' \
        env PATH="$fake_bin:$PATH" FAKE_BORG_LOG="$fake_log" \
        FAKE_BORG_ARCHIVES_FILE="$archive_state" \
        BORG_REPO=/borgrepo BORG_KEEP_WITHIN=1d BORG_MAX_ARCHIVES=64 \
        BACKUP_WORK_ROOT="$backup_work" BACKUP_TZ=UTC POSTGRES_PASSWORD=test \
        bash "$REPO_ROOT/backups/scripts/backup.sh" >/dev/null 2>&1
    flock --unlock 8
    exec 8>&-
    [[ ! -s "$fake_log" ]] || die 'Locked backup reached Borg unexpectedly.'

    mkdir -p "$status_repo" "$TEST_ROOT/status-work"
    : >"$status_repo/config"
    printf '%s\n' \
        victoria-2026-08-08T03-00-00-0500 \
        victoria-2026-08-09T03-00-00-0500 \
        victoria-2026-08-10T03-00-00-0500 \
        >"$archive_state"
    : >"$fake_log"
    expect_status 1 'backup status at the archive ceiling' \
        env PATH="$fake_bin:$PATH" FAKE_BORG_LOG="$fake_log" \
        FAKE_BORG_ARCHIVES_FILE="$archive_state" \
        BORG_REPO="$status_repo" BORG_KEEP_WITHIN=1d BORG_MAX_ARCHIVES=3 \
        BACKUP_WORK_ROOT="$TEST_ROOT/status-work" \
        bash "$REPO_ROOT/backups/scripts/status.sh" \
        >"$status_output" 2>"$status_error"
    grep -Fq 'Backup activity: idle' "$status_output" || \
        die 'Backup status did not report lock activity.'
    grep -Fq 'Archive count: 3 / 3' "$status_output" || \
        die 'Backup status did not report archive usage.'
    grep -Fq 'reached BORG_MAX_ARCHIVES' "$status_error" || \
        die 'Backup status did not warn at the archive ceiling.'

    exec 8>>"$TEST_ROOT/status-work/.victoria-backup.lock"
    flock --nonblock 8 || die 'Could not acquire the status fixture lock.'
    expect_status 0 'backup status while a backup lock is active' \
        env PATH="$fake_bin:$PATH" FAKE_BORG_LOG="$fake_log" \
        FAKE_BORG_ARCHIVES_FILE="$archive_state" \
        BORG_REPO="$status_repo" BORG_KEEP_WITHIN=1d BORG_MAX_ARCHIVES=4 \
        BACKUP_WORK_ROOT="$TEST_ROOT/status-work" \
        bash "$REPO_ROOT/backups/scripts/status.sh" \
        >"$status_output" 2>"$status_error"
    flock --unlock 8
    exec 8>&-
    grep -Fq 'Backup activity: running' "$status_output" || \
        die 'Backup status did not report an active kernel lock.'

    expect_status 1 'backup status with a Borg list warning' \
        env PATH="$fake_bin:$PATH" FAKE_BORG_LOG="$fake_log" \
        FAKE_BORG_ARCHIVES_FILE="$archive_state" FAKE_BORG_LIST_RC=1 \
        BORG_REPO="$status_repo" BORG_KEEP_WITHIN=1d BORG_MAX_ARCHIVES=4 \
        BACKUP_WORK_ROOT="$TEST_ROOT/status-work" \
        bash "$REPO_ROOT/backups/scripts/status.sh" \
        >"$status_output" 2>"$status_error"
    grep -Fq 'Archive count: 3 / 4' "$status_output" || \
        die 'Backup status discarded list output after a Borg warning.'

    expect_status 2 'backup status with a fatal Borg list error' \
        env PATH="$fake_bin:$PATH" FAKE_BORG_LOG="$fake_log" \
        FAKE_BORG_ARCHIVES_FILE="$archive_state" FAKE_BORG_LIST_RC=2 \
        BORG_REPO="$status_repo" BORG_KEEP_WITHIN=1d BORG_MAX_ARCHIVES=4 \
        BACKUP_WORK_ROOT="$TEST_ROOT/status-work" \
        bash "$REPO_ROOT/backups/scripts/status.sh" \
        >"$status_output" 2>"$status_error"
    ! grep -Fq 'Archive count:' "$status_output" || \
        die 'Backup status reported a count after a fatal Borg list error.'

    expect_status 2 'backup status with a fatal Borg info error' \
        env PATH="$fake_bin:$PATH" FAKE_BORG_LOG="$fake_log" \
        FAKE_BORG_ARCHIVES_FILE="$archive_state" FAKE_BORG_INFO_RC=2 \
        BORG_REPO="$status_repo" BORG_KEEP_WITHIN=1d BORG_MAX_ARCHIVES=4 \
        BACKUP_WORK_ROOT="$TEST_ROOT/status-work" \
        bash "$REPO_ROOT/backups/scripts/status.sh" \
        >"$status_output" 2>"$status_error"
}

test_prepare_dirs() {
    local fixture="$TEST_ROOT/prepare-fixture"
    local external="$TEST_ROOT/prepare-external"

    mkdir -p "$fixture/scripts" "$fixture/.git" "$external"
    cp "$REPO_ROOT/scripts/prepare-dirs.sh" "$fixture/scripts/prepare-dirs.sh"
    : >"$fixture/docker-compose.yml"

    bash "$fixture/scripts/prepare-dirs.sh" >/dev/null
    [[ -d "$fixture/nextcloud/volumes/html" ]] || \
        die 'prepare did not create the Nextcloud HTML bind-mount root.'
    [[ -d "$fixture/backups/restore/work" ]] || \
        die 'prepare did not create the host restore workspace.'

    chmod 0555 "$fixture/nextcloud/volumes/html"
    bash "$fixture/scripts/prepare-dirs.sh" >/dev/null || \
        die 'prepare rejected a container-managed directory after its ownership mode changed.'
    chmod 0755 "$fixture/nextcloud/volumes/html"

    if (( $(id -u) != 0 )); then
        chmod 0555 "$fixture/backups/restore"
        expect_failure 'prepare with an unwritable host-managed directory' \
            bash "$fixture/scripts/prepare-dirs.sh"
        chmod 0755 "$fixture/backups/restore"
    fi

    find "$fixture/redis/volumes/data" -depth -delete
    ln -s "$external" "$fixture/redis/volumes/data"
    expect_failure 'prepare with a container-managed symlink' \
        bash "$fixture/scripts/prepare-dirs.sh"
    rm "$fixture/redis/volumes/data"
}

prepare_wipe_fixture() {
    local fixture="$TEST_ROOT/wipe-fixture"
    local relative_path
    local -a data_paths=(
        'nextcloud/volumes/html'
        'postgres/volumes/data'
        'postgres/volumes/log'
        'redis/volumes/data'
        'rsyslog/volumes/var/log'
        'backups/volumes/work'
    )

    mkdir -p "$fixture/scripts" "$fixture/.git" "$fixture/nginx" \
        "$fixture/backups/volumes/borgrepo" "$fixture/backups/restore" \
        "$fixture/backups/exports" "$fixture/unmanaged"
    cp "$REPO_ROOT/Makefile" "$fixture/Makefile"
    cp "$REPO_ROOT/scripts/dev-wipe.sh" "$fixture/scripts/dev-wipe.sh"
    : >"$fixture/docker-compose.yml"
    printf '%s\n' 'protected-env' >"$fixture/.env"
    printf '%s\n' 'protected-git' >"$fixture/.git/sentinel"
    printf '%s\n' 'protected-nginx' >"$fixture/nginx/host.conf"
    printf '%s\n' 'protected-borg' >"$fixture/backups/volumes/borgrepo/sentinel"
    printf '%s\n' 'protected-restore' >"$fixture/backups/restore/sentinel"
    printf '%s\n' 'protected-export' >"$fixture/backups/exports/sentinel"
    printf '%s\n' 'protected-unknown' >"$fixture/unmanaged/sentinel"

    for relative_path in "${data_paths[@]}"; do
        mkdir -p "$fixture/$relative_path/nested"
        printf '%s\n' 'delete-me' >"$fixture/$relative_path/nested/sentinel"
    done
}

test_wipe_guards_and_allowlist() {
    local fixture="$TEST_ROOT/wipe-fixture"
    local fake_bin="$TEST_ROOT/wipe-fake-bin"
    local fake_log="$TEST_ROOT/wipe-docker.log"
    local external="$TEST_ROOT/external-data"
    local relative_path
    local -a data_paths=(
        'nextcloud/volumes/html'
        'postgres/volumes/data'
        'postgres/volumes/log'
        'redis/volumes/data'
        'rsyslog/volumes/var/log'
        'backups/volumes/work'
    )

    prepare_wipe_fixture
    make_fake_docker "$fake_bin"
    : >"$fake_log"

    expect_failure 'dev-wipe without exact confirmation' \
        env PATH="$fake_bin:$PATH" FAKE_DOCKER_LOG="$fake_log" \
        bash "$fixture/scripts/dev-wipe.sh"
    [[ ! -s "$fake_log" ]] || die 'dev-wipe called Docker before confirmation.'
    assert_file "$fixture/nextcloud/volumes/html/nested/sentinel"

    mkdir -p "$external"
    printf '%s\n' 'external-protected' >"$external/sentinel"
    find "$fixture/redis/volumes/data" -depth -delete
    ln -s "$external" "$fixture/redis/volumes/data"
    expect_failure 'dev-wipe with an allowlisted symlink' \
        env PATH="$fake_bin:$PATH" FAKE_DOCKER_LOG="$fake_log" \
        CONFIRM=WIPE-VICTORIA-DEV bash "$fixture/scripts/dev-wipe.sh"
    [[ ! -s "$fake_log" ]] || die 'dev-wipe called Docker after detecting a symlink.'
    assert_file "$external/sentinel"
    assert_file "$fixture/nextcloud/volumes/html/nested/sentinel"
    rm "$fixture/redis/volumes/data"
    mkdir -p "$fixture/redis/volumes/data/nested"
    printf '%s\n' 'delete-me' >"$fixture/redis/volumes/data/nested/sentinel"

    mkdir "$fixture/.victoria-operation.lock"
    expect_failure 'dev-wipe while the operation lock exists' \
        env PATH="$fake_bin:$PATH" FAKE_DOCKER_LOG="$fake_log" \
        CONFIRM=WIPE-VICTORIA-DEV bash "$fixture/scripts/dev-wipe.sh"
    [[ ! -s "$fake_log" ]] || die 'dev-wipe called Docker while locked.'
    rmdir "$fixture/.victoria-operation.lock"

    PATH="$fake_bin:$PATH" FAKE_DOCKER_LOG="$fake_log" \
        make --no-print-directory -s -C "$fixture" \
        dev-wipe CONFIRM=WIPE-VICTORIA-DEV >/dev/null

    grep -Fq "compose --project-directory $fixture --env-file $fixture/.env down --remove-orphans" \
        "$fake_log" || die 'dev-wipe did not stop the selected Compose project safely.'

    for relative_path in "${data_paths[@]}"; do
        assert_empty_directory "$fixture/$relative_path"
    done

    assert_file "$fixture/.env"
    assert_file "$fixture/.git/sentinel"
    assert_file "$fixture/nginx/host.conf"
    assert_file "$fixture/backups/volumes/borgrepo/sentinel"
    assert_file "$fixture/backups/restore/sentinel"
    assert_file "$fixture/backups/exports/sentinel"
    assert_file "$fixture/unmanaged/sentinel"
    assert_file "$external/sentinel"
}

test_restore_guards() {
    local fake_bin="$TEST_ROOT/restore-fake-bin"
    local fake_log="$TEST_ROOT/restore-docker.log"
    local archive='victoria-2026-08-09T03-00-00-0500'

    make_fake_docker "$fake_bin"
    : >"$fake_log"

    expect_failure 'restore-full without archive-bound confirmation' \
        env PATH="$fake_bin:$PATH" FAKE_DOCKER_LOG="$fake_log" \
        ARCHIVE="$archive" CONFIRM=RESTORE-VICTORIA \
        bash "$REPO_ROOT/scripts/restore.sh" full
    [[ ! -s "$fake_log" ]] || die 'restore invoked Docker before confirmation.'

    expect_failure 'restore-full with an invalid archive name' \
        env PATH="$fake_bin:$PATH" FAKE_DOCKER_LOG="$fake_log" \
        ARCHIVE='../outside' CONFIRM='RESTORE:../outside' \
        bash "$REPO_ROOT/scripts/restore.sh" full
    [[ ! -s "$fake_log" ]] || die 'restore invoked Docker before archive validation.'
}

main() {
    command -v make >/dev/null 2>&1 || die 'make is required.'
    command -v flock >/dev/null 2>&1 || die 'flock is required.'
    command -v realpath >/dev/null 2>&1 || die 'realpath is required.'

    bash -n \
        "$REPO_ROOT/backups/scripts/backup.sh" \
        "$REPO_ROOT/backups/scripts/entrypoint.sh" \
        "$REPO_ROOT/backups/scripts/retention.sh" \
        "$REPO_ROOT/backups/scripts/status.sh" \
        "$REPO_ROOT/scripts/prepare-dirs.sh" \
        "$REPO_ROOT/scripts/dev-wipe.sh" \
        "$REPO_ROOT/scripts/restore.sh"

    TEST_ROOT="$(mktemp -d /tmp/victoria-test-make-XXXXXX)"

    log 'Testing Make command surface and secret guards'
    test_make_surface
    log 'Testing host and container directory preparation'
    test_prepare_dirs
    log 'Testing development wipe guards and fixed allowlist'
    test_wipe_guards_and_allowlist
    log 'Testing restore argument guards'
    test_restore_guards
    log 'Testing Borg retention guards and archive ceiling'
    test_retention_guards_and_ceiling
    log 'All Make and destructive-operation guard tests passed'
}

main "$@"
