#!/usr/bin/env bash
set -Eeuo pipefail

readonly CONFIG_FILE='/etc/rsyslog.d/10-rsyslogserver.conf'
readonly REMOTE_LOG_DIR='/var/log/remote'
readonly SYSLOG_FILE='/var/log/syslog'

if ! id syslog >/dev/null 2>&1; then
    groupadd --system syslog
    useradd --system --gid syslog --home-dir /nonexistent --shell /usr/sbin/nologin syslog
fi

mkdir -p "$REMOTE_LOG_DIR" /var/spool/rsyslog
touch "$SYSLOG_FILE"
chown -R syslog:syslog "$REMOTE_LOG_DIR" /var/spool/rsyslog
chown syslog:syslog "$SYSLOG_FILE"
find "$REMOTE_LOG_DIR" -type d -exec chmod 0755 {} +
find "$REMOTE_LOG_DIR" -type f -exec chmod 0640 {} +
chmod 0640 "$SYSLOG_FILE"

[[ -r "$CONFIG_FILE" ]] || {
    printf 'rsyslog configuration is not readable: %s\n' "$CONFIG_FILE" >&2
    exit 1
}

sed -i 's/^module(load="imklog")/#module(load="imklog")/' /etc/rsyslog.conf
rsyslogd -N1

exec rsyslogd -n
