#!/usr/bin/bash

echo """
rsyslog container initialization
"""

CONFIG_FILE="/etc/rsyslog.d/10-rsyslogserver.conf"
REMOTE_LOG_DIR="/var/log/remote"

# Create syslog user and group if they don't exist
if ! id "syslog" &>/dev/null; then
	echo "Creating syslog user and group..."
	groupadd -r syslog
	useradd -r -g syslog -d /nonexistent -s /usr/sbin/nologin syslog

	if id "syslog" &>/dev/null; then
		echo "User 'syslog' created successfully."
	else
		echo "Failed to create user 'syslog'." >&2
		exit 1
	fi
else
	echo "User 'syslog' already exists."
fi

# Create necessary directories for remote logging
echo "Creating remote log directories..."
mkdir -p $REMOTE_LOG_DIR

if [ -d "$REMOTE_LOG_DIR" ]; then
	echo "Directory $REMOTE_LOG_DIR exists or was created successfully."
else
	echo "Failed to create directory $REMOTE_LOG_DIR." >&2
	exit 1
fi

# Verify permissions and ownership
CURRENT_OWNER=$(stat -c "%U" $REMOTE_LOG_DIR)
CURRENT_GROUP=$(stat -c "%G" $REMOTE_LOG_DIR)
CURRENT_PERMS=$(stat -c "%a" $REMOTE_LOG_DIR)

EXPECTED_OWNER="syslog"
EXPECTED_GROUP="syslog"
EXPECTED_PERMS="755"

if [[ "$CURRENT_OWNER" == "$EXPECTED_OWNER" && "$CURRENT_GROUP" == "$EXPECTED_GROUP" && "$CURRENT_PERMS" == "$EXPECTED_PERMS" ]]; then
	echo "Permissions and ownership for $REMOTE_LOG_DIR are correct."
else
	echo "Incorrect permissions or ownership detected. Fixing..."
	chown syslog:syslog -R $REMOTE_LOG_DIR
	chmod 0755 -R $REMOTE_LOG_DIR

		# Re-verify
		CURRENT_OWNER=$(stat -c "%U" $REMOTE_LOG_DIR)
		CURRENT_GROUP=$(stat -c "%G" $REMOTE_LOG_DIR)
		CURRENT_PERMS=$(stat -c "%a" $REMOTE_LOG_DIR)

		if [[ "$CURRENT_OWNER" == "$EXPECTED_OWNER" && "$CURRENT_GROUP" == "$EXPECTED_GROUP" && "$CURRENT_PERMS" == "$EXPECTED_PERMS" ]]; then
			echo "Permissions and ownership fixed successfully."
		else
			echo "Failed to fix permissions or ownership." >&2
			exit 1
		fi
fi

# Configuration checks
if [[ -r $CONFIG_FILE ]]; then
	echo "rsyslog server configuration found and is readable - proceeding to start rsyslog."
elif [[ -e $CONFIG_FILE ]]; then
	echo "rsyslog configuration found, but it is not readable. check file permissions">&2
	exit 1
else
	echo "rsyslog configuration not found">&2
	exit 1
fi

# Disable imklog to avoid kernel log errors
if grep -q "^module(load=\"imklog\")" /etc/rsyslog.conf; then
    echo "Disabling imklog to prevent /proc/kmsg errors..."
    sed -i 's/^module(load="imklog")/#module(load="imklog")/' /etc/rsyslog.conf
    echo "imklog disabled."
else
    echo "imklog module is already disabled."
fi

# Send test log message
echo "Sending test log to verify rsyslog is working..."
logger -p local0.info "rsyslog started successfully on $(hostname)"

# Start rsyslog in the foreground to keep the container running
exec rsyslogd -n &

echo "Waiting for logs to appear..."

while [ -z "$(ls -A $REMOTE_LOG_DIR/*/*.log 2>/dev/null)" ]; do
  sleep 1
done

# show at realtime 
tail -F /var/log/remote/*/*.log
