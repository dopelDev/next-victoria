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
    command -v realpath >/dev/null 2>&1 || die 'realpath is required.'

    bash -n \
        "$REPO_ROOT/backups/scripts/backup.sh" \
        "$REPO_ROOT/backups/scripts/entrypoint.sh" \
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
    log 'All Make and destructive-operation guard tests passed'
}

main "$@"
