# This is a official imagen from debian account dockerhub
# https://hub.docker.com/_/debian
From debian:stable-slim

# Update and install rsyslog
RUN apt-get update && \
    apt-get install -y --no-install-recommends rsyslog && \
    rm -rf /var/lib/apt/lists/*

COPY ./10-rsyslogserver.conf /etc/rsyslog.conf

CMD ["rsyslogd" "-n"]
