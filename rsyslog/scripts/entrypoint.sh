#!/usr/bin/bash
echo """
rsyslog container
"""

CONFIG_FILE = "/etc/rsyslog.d/10-rsyslogserver.conf"
if [[ -e $CONFIG_FILE ]];then
	echo "rsyslog server exit";
