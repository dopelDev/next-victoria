# Use the official PostgreSQL image from Docker Hub.
# https://hub.docker.com/_/postgres
# Pin the major version while continuing to receive minor Bookworm updates.
ARG POSTGRES_MAJOR=16
FROM postgres:${POSTGRES_MAJOR}-bookworm

# Update the package list and install rsyslog without unnecessary dependencies
RUN apt-get update && \
    apt-get install -y --no-install-recommends rsyslog && \
    rm -rf /var/lib/apt/lists/*  # Clean up to reduce image size

# Copy the custom rsyslog configuration into the container
COPY ./30-postgresql.conf /etc/rsyslog.d/30-postgresql.conf 

# Copy the custom postgresql conf file to /var/lib/postgresql/data/postgresql.conf
COPY ./postgresql.conf /etc/postgresql/postgresql.conf 

# Copy scripts to /
COPY ./scripts/*.sh /
COPY ./scripts/*.sql /
COPY ./scripts/init-nextcloud-role.sh /docker-entrypoint-initdb.d/10-nextcloud-role.sh

# Change permissions
RUN chmod +x \
    /entrypoint.sh \
    /init-log.sh \
    /docker-entrypoint-initdb.d/10-nextcloud-role.sh

#CMD ["postgres"]
ENTRYPOINT ["/entrypoint.sh"]
