# Keep the server and pg_dump client on the same supported PostgreSQL patch.
FROM postgres:18.4-bookworm

RUN apt-get update && \
    apt-get install -y --no-install-recommends rsyslog && \
    rm -rf /var/lib/apt/lists/*

COPY ./30-postgresql.conf /etc/rsyslog.d/30-postgresql.conf
COPY ./postgresql.conf /etc/postgresql/postgresql.conf
COPY ./scripts/entrypoint.sh /usr/local/bin/victoria-postgres-entrypoint
COPY ./scripts/init-nextcloud-role.sh /docker-entrypoint-initdb.d/20-nextcloud-role.sh

RUN chmod 0755 \
    /usr/local/bin/victoria-postgres-entrypoint \
    /docker-entrypoint-initdb.d/20-nextcloud-role.sh

ENTRYPOINT ["/usr/local/bin/victoria-postgres-entrypoint"]
