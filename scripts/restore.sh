#!/usr/bin/env bash
# shellcheck disable=SC2016 # Single-quoted snippets expand inside containers.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -P "$SCRIPT_DIR/.." && pwd)"
readonly SCRIPT_DIR REPO_ROOT
readonly RESTORE_ROOT="$REPO_ROOT/backups/restore"
readonly ACTIVE_STATE="$RESTORE_ROOT/active"
readonly WORK_ROOT="$RESTORE_ROOT/work"
readonly NEXTCLOUD_VOLUMES="$REPO_ROOT/nextcloud/volumes"
readonly LOCK_DIR="$REPO_ROOT/.victoria-operation.lock"
readonly ARCHIVE_PATTERN='^victoria-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}[+-][0-9]{4}$'
readonly IDENTIFIER_PATTERN='^[A-Za-z_][A-Za-z0-9_]*$'
readonly RESTORE_HEALTH_TIMEOUT=300

declare -a COMPOSE_COMMAND=()
declare -A SERVICES=()

ACTION="${1:-}"
ARCHIVE="${ARCHIVE:-}"
CONFIRM="${CONFIRM:-}"
lock_acquired=0
resume_backups_on_pre_state_failure=0
active_state_created=0

operation_id=''
status=''
db_live=''
db_stage=''
db_old=''
db_app=''
html_stage=''
html_old=''
work_dir=''
dump_file=''

log() {
    printf '[restore] %s\n' "$*"
}

die() {
    printf '[restore] ERROR: %s\n' "$*" >&2
    exit 1
}

cleanup() {
    local exit_code=$?

    if (( exit_code != 0 && resume_backups_on_pre_state_failure && ! active_state_created )); then
        log 'Restarting the backup scheduler after a pre-restore failure'
        if ! compose up -d --wait --wait-timeout "$RESTORE_HEALTH_TIMEOUT" backups; then
            printf '[restore] ERROR: Backup scheduler could not be restarted automatically.\n' >&2
        fi
    fi

    if (( lock_acquired )); then
        rm -f -- "$LOCK_DIR/owner"
        rmdir -- "$LOCK_DIR" 2>/dev/null || true
    fi

    if (( exit_code != 0 )) && [[ -n "$ARCHIVE" && -d "$ACTIVE_STATE" ]]; then
        printf '[restore] Recovery state was preserved. Inspect it before retrying: %s\n' \
            "$ACTIVE_STATE" >&2
        if [[ "$ACTION" == 'finalize' || "$status" == FINALIZ* ]]; then
            printf '[restore] Finalize retry: make restore-finalize ARCHIVE=%q CONFIRM=%q\n' \
                "$ARCHIVE" "FINALIZE:$ARCHIVE" >&2
        else
            printf '[restore] Rollback command: make restore-rollback ARCHIVE=%q CONFIRM=%q\n' \
                "$ARCHIVE" "ROLLBACK:$ARCHIVE" >&2
        fi
    fi

    exit "$exit_code"
}
trap cleanup EXIT

require_project_root() {
    local path

    [[ -f "$REPO_ROOT/docker-compose.yml" ]] || die 'docker-compose.yml is missing.'
    [[ -f "$REPO_ROOT/Makefile" ]] || die 'Makefile is missing.'
    [[ -e "$REPO_ROOT/.git" ]] || die '.git marker is missing.'
    [[ -f "$REPO_ROOT/.env" ]] || die '.env is required.'

    for path in \
        "$REPO_ROOT/backups" \
        "$RESTORE_ROOT" \
        "$WORK_ROOT" \
        "$REPO_ROOT/nextcloud" \
        "$NEXTCLOUD_VOLUMES"; do
        [[ ! -L "$path" ]] || die "Symlink rejected: $path"
        if [[ -e "$path" && ! -d "$path" ]]; then
            die "Expected a directory: $path"
        fi
    done
}

validate_archive() {
    [[ "$ARCHIVE" =~ $ARCHIVE_PATTERN ]] || \
        die 'ARCHIVE must match victoria-YYYY-MM-DDTHH-MM-SS+ZZZZ.'
}

validate_identifier() {
    local label="$1"
    local value="$2"

    [[ "$value" =~ $IDENTIFIER_PATTERN ]] || die "$label is not a safe PostgreSQL identifier: $value"
    (( ${#value} <= 63 )) || die "$label exceeds PostgreSQL's identifier limit: $value"
}

validate_basename() {
    local label="$1"
    local value="$2"

    [[ "$value" =~ ^\.victoria-restore-r[0-9]{14}_[0-9]+-(new|old)$ ]] || \
        die "$label is not a recognized restore directory: $value"
}

init_compose() {
    case "${COMPOSE:-docker compose}" in
        'docker compose') COMPOSE_COMMAND=(docker compose) ;;
        'docker-compose') COMPOSE_COMMAND=(docker-compose) ;;
        *) die 'COMPOSE must be either "docker compose" or "docker-compose".' ;;
    esac

    command -v "${COMPOSE_COMMAND[0]}" >/dev/null 2>&1 || \
        die "Compose executable not found: ${COMPOSE_COMMAND[0]}"
}

compose() {
    "${COMPOSE_COMMAND[@]}" \
        --project-directory "$REPO_ROOT" \
        --env-file "$REPO_ROOT/.env" \
        "$@"
}

discover_services() {
    local service

    while IFS= read -r service; do
        [[ -n "$service" ]] && SERVICES["$service"]=1
    done < <(compose config --services)

    for service in postgres nextcloud backups; do
        [[ -n "${SERVICES[$service]:-}" ]] || die "Required Compose service is missing: $service"
    done
}

pause_backup_scheduler() {
    if compose exec -T backups true >/dev/null 2>&1; then
        resume_backups_on_pre_state_failure=1
    fi
    compose stop backups
}

verify_archive_available() {
    if ! compose run --rm -T --no-deps \
        --entrypoint /bin/bash \
        -e "RESTORE_ARCHIVE=$ARCHIVE" \
        backups -Eeuo pipefail -c \
        'borg info "$BORG_REPO::$RESTORE_ARCHIVE" >/dev/null' \
        >/dev/null 2>&1; then
        die "Borg archive is unavailable or unreadable: $ARCHIVE"
    fi
}

service_exists() {
    [[ -n "${SERVICES[$1]:-}" ]]
}

acquire_lock() {
    if ! mkdir -- "$LOCK_DIR" 2>/dev/null; then
        die "Another restore or wipe is active, or the lock is stale: $LOCK_DIR"
    fi
    lock_acquired=1
    printf 'pid=%s started=%s\n' "$$" "$(date --iso-8601=seconds)" >"$LOCK_DIR/owner"
}

state_write() {
    local key="$1"
    local value="$2"
    local temporary="$ACTIVE_STATE/.${key}.tmp.$$"

    [[ "$key" =~ ^[a-z-]+$ ]] || die "Unsafe state key: $key"
    [[ "$value" != *$'\n'* ]] || die "State value contains a newline: $key"
    printf '%s\n' "$value" >"$temporary"
    mv -- "$temporary" "$ACTIVE_STATE/$key"
}

state_read() {
    local key="$1"
    local file="$ACTIVE_STATE/$key"

    [[ -f "$file" && ! -L "$file" ]] || die "Restore state is incomplete: $key"
    IFS= read -r REPLY <"$file" || [[ -n "$REPLY" ]]
    printf '%s' "$REPLY"
}

state_status() {
    status="$1"
    state_write status "$status"
    log "State: $status"
}

load_state() {
    [[ -d "$ACTIVE_STATE" && ! -L "$ACTIVE_STATE" ]] || \
        die "No active restore state exists at $ACTIVE_STATE"

    status="$(state_read status)"
    operation_id="$(state_read operation-id)"
    local state_archive
    state_archive="$(state_read archive)"
    db_live="$(state_read database-live)"
    db_stage="$(state_read database-stage)"
    db_old="$(state_read database-old)"
    db_app="$(state_read database-app)"
    local html_stage_basename html_old_basename
    html_stage_basename="$(state_read html-stage)"
    html_old_basename="$(state_read html-old)"

    [[ "$operation_id" =~ ^r[0-9]{14}_[0-9]+$ ]] || die 'Invalid operation ID in restore state.'
    [[ "$state_archive" =~ $ARCHIVE_PATTERN ]] || die 'Invalid archive in restore state.'
    [[ "$ARCHIVE" == "$state_archive" ]] || die "ARCHIVE must match active restore: $state_archive"
    validate_identifier 'database-live' "$db_live"
    validate_identifier 'database-stage' "$db_stage"
    validate_identifier 'database-old' "$db_old"
    validate_identifier 'database-app' "$db_app"
    validate_basename 'html-stage' "$html_stage_basename"
    validate_basename 'html-old' "$html_old_basename"

    html_stage="$NEXTCLOUD_VOLUMES/$html_stage_basename"
    html_old="$NEXTCLOUD_VOLUMES/$html_old_basename"
    work_dir="$WORK_ROOT/$operation_id"
    dump_file="$work_dir/postgres.dump"
}

validate_request() {
    case "$ACTION" in
        full)
            validate_archive
            [[ "$CONFIRM" == "RESTORE:$ARCHIVE" ]] || \
                die "Refusing restore. Use CONFIRM=RESTORE:$ARCHIVE"
            ;;
        rollback)
            validate_archive
            load_state
            [[ "$CONFIRM" == "ROLLBACK:$ARCHIVE" ]] || \
                die "Refusing rollback. Use CONFIRM=ROLLBACK:$ARCHIVE"
            case "$status" in
                FINALIZING|FINALIZE_DB_REMOVED|FINALIZE_FILES_REMOVED|FINALIZED)
                    die "Finalize has crossed its rollback boundary (current: $status); retry finalize instead."
                    ;;
            esac
            ;;
        finalize)
            validate_archive
            load_state
            [[ "$CONFIRM" == "FINALIZE:$ARCHIVE" ]] || \
                die "Refusing finalize. Use CONFIRM=FINALIZE:$ARCHIVE"
            case "$status" in
                ACTIVE|FINALIZING|FINALIZE_DB_REMOVED|FINALIZE_FILES_REMOVED|FINALIZED) ;;
                *) die "Only an active or interrupted finalize can be finalized (current: $status)." ;;
            esac
            ;;
        *) die 'Usage: restore.sh full|rollback|finalize' ;;
    esac
}

wait_for_postgres() {
    local remaining=60

    while (( remaining > 0 )); do
        if compose exec -T postgres sh -ec '
            admin_user="${POSTGRES_ADMIN_USER:-$POSTGRES_USER}"
            admin_db="${POSTGRES_ADMIN_DB:-postgres}"
            export PGPASSWORD="${POSTGRES_ADMIN_PASSWORD:-$POSTGRES_PASSWORD}"
            pg_isready --host=127.0.0.1 --username="$admin_user" --dbname="$admin_db" >/dev/null
            psql --host=127.0.0.1 --username="$admin_user" --dbname="$admin_db" \
                --set=ON_ERROR_STOP=1 --tuples-only --command="SELECT 1;" >/dev/null
        ' \
            >/dev/null 2>&1; then
            return 0
        fi
        remaining=$((remaining - 1))
        sleep 2
    done
    die 'PostgreSQL did not become ready.'
}

read_database_metadata() {
    local -a values

    mapfile -t values < <(compose exec -T postgres sh -ec '
        printf "%s\n" \
            "$POSTGRES_DB" \
            "${POSTGRES_ADMIN_USER:-$POSTGRES_USER}" \
            "${POSTGRES_APP_USER:-${NEXTCLOUD_DB_USER:-$POSTGRES_USER}}"
    ')
    (( ${#values[@]} == 3 )) || die 'Could not read PostgreSQL role metadata.'

    db_live="${values[0]}"
    db_app="${values[2]}"
    validate_identifier 'POSTGRES_DB' "$db_live"
    validate_identifier 'PostgreSQL admin role' "${values[1]}"
    validate_identifier 'Nextcloud database role' "$db_app"
    case "$db_live" in
        postgres|template0|template1) die "Unsafe application database name: $db_live" ;;
    esac
}

postgres_control() {
    compose exec -T postgres bash -s -- "$@" <<'POSTGRES_CONTROL'
set -Eeuo pipefail

action="$1"
shift
admin_user="${POSTGRES_ADMIN_USER:-${POSTGRES_USER:?POSTGRES_USER is required}}"
admin_db="${POSTGRES_ADMIN_DB:-postgres}"
export PGPASSWORD="${POSTGRES_ADMIN_PASSWORD:-${POSTGRES_PASSWORD:-}}"

case "$action" in
    exists)
        name="$1"
        psql --username="$admin_user" --dbname="$admin_db" --no-align --tuples-only \
            --set=ON_ERROR_STOP=1 --set=name="$name" <<'SQL'
SELECT EXISTS (SELECT 1 FROM pg_database WHERE datname = :'name');
SQL
        ;;
    create)
        name="$1"
        owner="$2"
        dropdb --username="$admin_user" --if-exists --force "$name"
        createdb --username="$admin_user" --owner="$owner" "$name"
        ;;
    rename)
        from="$1"
        to="$2"
        psql --username="$admin_user" --dbname="$admin_db" \
            --set=ON_ERROR_STOP=1 --set=from="$from" --set=to="$to" <<'SQL'
SELECT pg_terminate_backend(pid)
FROM pg_stat_activity
WHERE datname = :'from' AND pid <> pg_backend_pid();
ALTER DATABASE :"from" RENAME TO :"to";
SQL
        ;;
    drop)
        dropdb --username="$admin_user" --if-exists --force "$1"
        ;;
    validate)
        psql --username="$admin_user" --dbname="$1" --no-align --tuples-only \
            --set=ON_ERROR_STOP=1 \
            --command="SELECT to_regclass('public.oc_appconfig') IS NOT NULL AND to_regclass('public.oc_filecache') IS NOT NULL;"
        ;;
    *) printf 'Unknown PostgreSQL control action: %s\n' "$action" >&2; exit 2 ;;
esac
POSTGRES_CONTROL
}

database_exists() {
    local database_name="$1"
    local result

    if ! result="$(postgres_control exists "$database_name")"; then
        die "Could not determine whether PostgreSQL database exists: $database_name"
    fi

    case "$result" in
        t) return 0 ;;
        f) return 1 ;;
        *) die "Unexpected PostgreSQL existence result for $database_name: $result" ;;
    esac
}

restore_database_dump() {
    local validation_result

    postgres_control create "$db_stage" "$db_app"
    compose exec -T postgres bash -c '
        set -Eeuo pipefail
        target_db="$1"
        app_user="$2"
        admin_user="${POSTGRES_ADMIN_USER:-${POSTGRES_USER:?POSTGRES_USER is required}}"
        export PGPASSWORD="${POSTGRES_ADMIN_PASSWORD:-${POSTGRES_PASSWORD:-}}"
        exec pg_restore \
            --username="$admin_user" \
            --role="$app_user" \
            --dbname="$target_db" \
            --no-owner \
            --no-privileges \
            --exit-on-error
    ' restore-db "$db_stage" "$db_app" <"$dump_file"

    if ! validation_result="$(postgres_control validate "$db_stage")"; then
        die 'Could not validate the staged Nextcloud database.'
    fi
    [[ "$validation_result" == 't' ]] || \
        die 'The staged database is missing required Nextcloud tables.'
}

prepare_restore_paths() {
    local current
    local -a required_parents=(
        "$REPO_ROOT/backups"
        "$RESTORE_ROOT"
        "$WORK_ROOT"
        "$REPO_ROOT/nextcloud"
        "$NEXTCLOUD_VOLUMES"
    )

    mkdir -p "$RESTORE_ROOT" "$WORK_ROOT" "$NEXTCLOUD_VOLUMES"
    for current in "${required_parents[@]}"; do
        [[ -d "$current" && ! -L "$current" ]] || die "Unsafe restore parent: $current"
    done

    operation_id="r$(date +%Y%m%d%H%M%S)_$$"
    db_stage="victoria_restore_$operation_id"
    db_old="victoria_previous_$operation_id"
    html_stage="$NEXTCLOUD_VOLUMES/.victoria-restore-$operation_id-new"
    html_old="$NEXTCLOUD_VOLUMES/.victoria-restore-$operation_id-old"
    work_dir="$WORK_ROOT/$operation_id"
    dump_file="$work_dir/postgres.dump"

    validate_identifier 'staged database' "$db_stage"
    validate_identifier 'previous database' "$db_old"
    [[ ! -e "$html_stage" && ! -L "$html_stage" ]] || die "Restore staging path already exists: $html_stage"
    [[ ! -e "$html_old" && ! -L "$html_old" ]] || die "Restore rollback path already exists: $html_old"

    mkdir -m 0700 "$work_dir" "$html_stage"
    mkdir -m 0700 "$ACTIVE_STATE"
    active_state_created=1
    state_write archive "$ARCHIVE"
    state_write operation-id "$operation_id"
    state_write database-live "$db_live"
    state_write database-stage "$db_stage"
    state_write database-old "$db_old"
    state_write database-app "$db_app"
    state_write html-stage "${html_stage##*/}"
    state_write html-old "${html_old##*/}"
    state_status PREPARING
}

extract_archive() {
    local host_uid host_gid
    host_uid="$(id -u)"
    host_gid="$(id -g)"

    compose run --rm -T --no-deps \
        --entrypoint /bin/bash \
        -e "RESTORE_ARCHIVE=$ARCHIVE" \
        -e "RESTORE_HOST_UID=$host_uid" \
        -e "RESTORE_HOST_GID=$host_gid" \
        -v "$work_dir:/restore-work" \
        -v "$html_stage:/restore-html" \
        backups -Eeuo pipefail -c '
            archive_ref="$BORG_REPO::$RESTORE_ARCHIVE"
            borg info "$archive_ref" >/dev/null
            borg list --short "$archive_ref" > /restore-work/archive-list.txt

            mapfile -t dumps < <(awk '\''/(^|\/)postgres-[^/]+\.dump$/ { print }'\'' /restore-work/archive-list.txt)
            (( ${#dumps[@]} == 1 )) || {
                printf "Expected exactly one PostgreSQL dump; found %s.\n" "${#dumps[@]}" >&2
                exit 1
            }
            for required in \
                source/nextcloud/config/config.php \
                source/nextcloud/occ \
                source/nextcloud/version.php; do
                grep -Fqx "$required" /restore-work/archive-list.txt || {
                    printf "Archive is missing %s.\n" "$required" >&2
                    exit 1
                }
            done

            borg extract --stdout "$archive_ref" "${dumps[0]}" > /restore-work/postgres.dump
            pg_restore --list /restore-work/postgres.dump >/dev/null
            cd /restore-html
            borg extract --numeric-ids --strip-components 2 "$archive_ref" source/nextcloud
            test -f config/config.php -a -f occ -a -f version.php
            test -d /source/nextcloud -a ! -L /source/nextcloud
            chown --reference=/source/nextcloud /restore-html
            chmod --reference=/source/nextcloud /restore-html
            chown "$RESTORE_HOST_UID:$RESTORE_HOST_GID" \
                /restore-work/archive-list.txt /restore-work/postgres.dump
            chmod 0600 /restore-work/archive-list.txt /restore-work/postgres.dump
        '

    [[ -s "$dump_file" ]] || die 'Extracted PostgreSQL dump is empty.'
    [[ -f "$html_stage/config/config.php" ]] || die 'Extracted Nextcloud config.php is missing.'
}

stop_application_services() {
    local -a services_to_stop=()
    local service

    for service in backups nginx nextcloud-cron nextcloud; do
        service_exists "$service" && services_to_stop+=("$service")
    done
    (( ${#services_to_stop[@]} == 0 )) || compose stop "${services_to_stop[@]}"
}

start_support_services() {
    local -a services_to_start=()
    local service

    for service in nextcloud-cron nginx backups; do
        service_exists "$service" && services_to_start+=("$service")
    done
    (( ${#services_to_start[@]} == 0 )) || \
        compose up -d --wait --wait-timeout "$RESTORE_HEALTH_TIMEOUT" "${services_to_start[@]}"
}

flush_redis() {
    service_exists redis || return 0
    compose up -d redis
    local remaining=30
    while (( remaining > 0 )); do
        if compose exec -T redis redis-cli ping 2>/dev/null | grep -q '^PONG$'; then
            compose exec -T redis redis-cli FLUSHALL >/dev/null
            return 0
        fi
        remaining=$((remaining - 1))
        sleep 1
    done
    die 'Redis did not become ready for cache invalidation.'
}

verify_nextcloud() {
    local remaining=60 ready=0

    compose up -d nextcloud
    while (( remaining > 0 )); do
        if compose exec -T nextcloud sh -ec '
            status="$(curl --fail --silent --show-error http://127.0.0.1/status.php)"
            printf "%s" "$status" | grep -q '"'"'"installed"[[:space:]]*:[[:space:]]*true'"'"'
        ' >/dev/null 2>&1; then
            ready=1
            break
        fi
        remaining=$((remaining - 1))
        sleep 2
    done
    (( ready == 1 )) || die 'Nextcloud did not become ready.'

    compose exec -T -u www-data nextcloud php occ upgrade
    compose exec -T -u www-data nextcloud php occ maintenance:repair
    compose exec -T -u www-data nextcloud php occ maintenance:data-fingerprint
    compose exec -T -u www-data nextcloud php occ maintenance:mode --off
    compose exec -T -u www-data nextcloud php occ status

    remaining=60
    ready=0
    while (( remaining > 0 )); do
        if compose exec -T nextcloud sh -ec '
            status="$(curl --fail --silent --show-error http://127.0.0.1/status.php)"
            printf "%s" "$status" | grep -Eq "\"installed\"[[:space:]]*:[[:space:]]*true"
            printf "%s" "$status" | grep -Eq "\"maintenance\"[[:space:]]*:[[:space:]]*false"
            printf "%s" "$status" | grep -Eq "\"needsDbUpgrade\"[[:space:]]*:[[:space:]]*false"
        ' >/dev/null 2>&1; then
            ready=1
            break
        fi
        remaining=$((remaining - 1))
        sleep 2
    done
    (( ready == 1 )) || die 'Nextcloud did not reach a fully operational state.'
}

remove_html_tree() {
    local path="$1"
    local basename="${path##*/}"

    [[ "$basename" =~ ^\.victoria-restore-r[0-9]{14}_[0-9]+-(new|old)$ ]] || \
        die "Refusing to remove unexpected Nextcloud path: $path"
    [[ ! -L "$path" ]] || die "Symlink rejected during cleanup: $path"
    [[ -e "$path" ]] || return 0

    compose run --rm -T --no-deps --entrypoint /bin/bash \
        -v "$NEXTCLOUD_VOLUMES:/restore-target" \
        backups -Eeuo pipefail -c '
            name="$1"
            [[ "$name" =~ ^\.victoria-restore-r[0-9]{14}_[0-9]+-(new|old)$ ]]
            target="/restore-target/$name"
            test -d "$target" -a ! -L "$target"
            find "$target" -xdev -mindepth 1 -depth -delete
            rmdir "$target"
        ' cleanup-html "$basename"
}

remove_work_dir() {
    [[ -e "$work_dir" ]] || return 0
    [[ -d "$work_dir" && ! -L "$work_dir" ]] || die "Unsafe work directory: $work_dir"
    [[ "$(realpath -e -- "$work_dir")" == "$WORK_ROOT/$operation_id" ]] || \
        die "Restore work directory escaped its root: $work_dir"
    find "$work_dir" -xdev -mindepth 1 -depth -delete
    rmdir -- "$work_dir"
}

remove_active_state() {
    [[ -d "$ACTIVE_STATE" && ! -L "$ACTIVE_STATE" ]] || die 'Unsafe active state directory.'
    find "$ACTIVE_STATE" -xdev -mindepth 1 -depth -delete
    rmdir -- "$ACTIVE_STATE"
}

run_full() {
    [[ ! -e "$ACTIVE_STATE" && ! -L "$ACTIVE_STATE" ]] || \
        die 'An active restore already exists; rollback or finalize it first.'

    discover_services
    compose up -d postgres
    wait_for_postgres
    read_database_metadata

    log "Preparing archive $ARCHIVE without changing the live database or HTML tree"
    pause_backup_scheduler
    verify_archive_available
    prepare_restore_paths
    extract_archive
    restore_database_dump
    state_status PREPARED

    [[ -d "$NEXTCLOUD_VOLUMES/html" && ! -L "$NEXTCLOUD_VOLUMES/html" ]] || \
        die 'The live Nextcloud HTML directory is missing or unsafe.'
    database_exists "$db_live" || die "Live database does not exist: $db_live"
    ! database_exists "$db_old" || die "Rollback database already exists: $db_old"

    log 'Stopping application services for the controlled switch'
    stop_application_services

    postgres_control rename "$db_live" "$db_old"
    state_status DB_OLD_RENAMED
    postgres_control rename "$db_stage" "$db_live"
    state_status DB_SWITCHED

    mv -- "$NEXTCLOUD_VOLUMES/html" "$html_old"
    state_status FILES_OLD_RENAMED
    mv -- "$html_stage" "$NEXTCLOUD_VOLUMES/html"
    state_status FILES_SWITCHED

    flush_redis
    verify_nextcloud
    start_support_services
    state_status ACTIVE

    log 'Restore is active and the previous DB/HTML are retained.'
    log "Finalize: make restore-finalize ARCHIVE=$ARCHIVE CONFIRM=FINALIZE:$ARCHIVE"
    log "Rollback: make restore-rollback ARCHIVE=$ARCHIVE CONFIRM=ROLLBACK:$ARCHIVE"
}

run_rollback() {
    discover_services
    compose up -d postgres
    wait_for_postgres
    stop_application_services

    if database_exists "$db_old"; then
        if database_exists "$db_live"; then
            ! database_exists "$db_stage" || die "Both live and staged databases exist; refusing an ambiguous rollback."
            postgres_control rename "$db_live" "$db_stage"
        fi
        postgres_control rename "$db_old" "$db_live"
    fi

    if [[ -e "$html_old" ]]; then
        [[ -d "$html_old" && ! -L "$html_old" ]] || die "Unsafe rollback HTML tree: $html_old"
        if [[ -e "$NEXTCLOUD_VOLUMES/html" ]]; then
            [[ ! -e "$html_stage" && ! -L "$html_stage" ]] || \
                die 'Both live and staged HTML trees exist; refusing an ambiguous rollback.'
            mv -- "$NEXTCLOUD_VOLUMES/html" "$html_stage"
        fi
        mv -- "$html_old" "$NEXTCLOUD_VOLUMES/html"
    fi

    state_status ROLLBACK_VERIFY
    flush_redis
    verify_nextcloud
    start_support_services

    database_exists "$db_stage" && postgres_control drop "$db_stage"
    remove_html_tree "$html_stage"
    remove_work_dir
    state_status ROLLED_BACK
    remove_active_state
    log "Rollback completed for $ARCHIVE"
}

run_finalize() {
    discover_services
    compose up -d postgres
    wait_for_postgres

    if [[ "$status" == 'ACTIVE' ]]; then
        state_status FINALIZING
    fi
    if [[ "$status" == 'FINALIZING' ]]; then
        database_exists "$db_old" && postgres_control drop "$db_old"
        state_status FINALIZE_DB_REMOVED
    fi
    if [[ "$status" == 'FINALIZE_DB_REMOVED' ]]; then
        remove_html_tree "$html_old"
        state_status FINALIZE_FILES_REMOVED
    fi
    if [[ "$status" == 'FINALIZE_FILES_REMOVED' ]]; then
        remove_work_dir
        state_status FINALIZED
    fi
    remove_active_state
    log "Restore finalized for $ARCHIVE; Borg archives and exports were preserved."
}

main() {
    require_project_root
    validate_request
    init_compose
    acquire_lock

    case "$ACTION" in
        full) run_full ;;
        rollback) run_rollback ;;
        finalize) run_finalize ;;
    esac
}

main "$@"
