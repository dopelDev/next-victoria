#!/usr/bin/bash

echo """
rsyslog container initialization
"""

CONFIG_FILE="/etc/rsyslog.d/10-rsyslogserver.conf"
REMOTE_LOG_DIR="/var/log/remote"
SYSLOG_FILE="/var/log/syslog"

# Create syslog user and group if they don't exist
if ! id "syslog" &>/dev/null; then
    echo "Creating syslog user and group..."
    groupadd -r syslog
    useradd -r -g syslog -d /nonexistent -s /usr/sbin/nologin syslog
fi

# Create necessary directories for remote logging
echo "Creating remote log directories..."
mkdir -p $REMOTE_LOG_DIR/"$(hostname)"
chown -R syslog:syslog $REMOTE_LOG_DIR
chmod 755 $REMOTE_LOG_DIR

# Ensure /var/log/syslog exists and is writable by syslog
if [ ! -f "$SYSLOG_FILE" ]; then
    echo "Creating /var/log/syslog..."
    touch $SYSLOG_FILE
    chown syslog:syslog $SYSLOG_FILE
    chmod 0640 $SYSLOG_FILE
else
    echo "/var/log/syslog already exists. Verifying permissions..."
    chown syslog:syslog $SYSLOG_FILE
    chmod 0640 $SYSLOG_FILE
fi

# Verify permissions and ownership
find $REMOTE_LOG_DIR -type d -exec chmod 755 {} \;
find $REMOTE_LOG_DIR -type f -exec chmod 640 {} \;

# Configuration checks
if [[ -r $CONFIG_FILE ]]; then
    echo "rsyslog configuration is readable - starting rsyslog."
elif [[ -e $CONFIG_FILE ]]; then
    echo "rsyslog configuration found, but it is not readable." >&2
    exit 1
else
    echo "rsyslog configuration not found." >&2
    exit 1
fi

# Disable imklog to prevent kernel log errors
sed -i 's/^module(load="imklog")/#module(load="imklog")/' /etc/rsyslog.conf

# Start rsyslog in the foreground
rsyslogd -n
