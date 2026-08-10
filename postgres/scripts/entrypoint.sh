#!/usr/bin/env bash
set -Eeuo pipefail

readonly POSTGRES_CONFIG='/etc/postgresql/postgresql.conf'

[[ -r "$POSTGRES_CONFIG" ]] || {
    printf 'PostgreSQL configuration is not readable: %s\n' "$POSTGRES_CONFIG" >&2
    exit 1
}

mkdir -p /var/log/postgresql
sed -i 's/^module(load="imklog")/#module(load="imklog")/' /etc/rsyslog.conf
rsyslogd -N1
rsyslogd

if [[ "${1:-}" == 'postgres' ]]; then
    shift
fi

exec docker-entrypoint.sh postgres -c "config_file=$POSTGRES_CONFIG" "$@"
