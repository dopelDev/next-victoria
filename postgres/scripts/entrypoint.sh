#!/usr/bin/bash
# docker-entrypoint

#####################################
# Setup client logger using rsyslog #
#####################################

echo "Starting PostgresSQL with rsyslog"
echo "Starting rsyslog"
rsyslogd

###################################
# Starting PostgresSQL #
###################################

echo "Starting PostgresSQL"
exec docker-entrypoint.sh postgres -c config_file=/etc/postgresql/postgresql.conf
