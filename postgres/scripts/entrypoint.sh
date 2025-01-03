#!/usr/bin/bash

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
exec docker-entrypoint.sh postgres
