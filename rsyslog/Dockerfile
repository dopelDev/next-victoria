# Use the official Debian stable-slim image as the base
# This is a minimal version of Debian to keep the image lightweight
FROM debian:stable-slim

# Update the package list and install rsyslog without unnecessary dependencies
RUN apt-get update && \
    apt-get install -y --no-install-recommends rsyslog && \
    rm -rf /var/lib/apt/lists/*  # Clean up to reduce image size

# Copy the custom rsyslog configuration into the container
COPY ./10-rsyslogserver.conf /etc/rsyslog.d/10-rsyslogserver.conf

# Copy the entrypoint to /
COPY ./scripts/entrypoint.sh /entrypoint.sh
# Change permissions
RUN chmod +x /entrypoint.sh

CMD ["/entrypoint.sh"]
