ARG POSTGRES_MAJOR=16
FROM postgres:${POSTGRES_MAJOR}-bookworm

RUN apt-get update && \
    apt-get install -y --no-install-recommends \
        bash \
        borgbackup \
        ca-certificates \
        cron \
        php-cli \
        rsync \
        tzdata && \
    rm -rf /var/lib/apt/lists/*

COPY ./scripts/*.sh /usr/local/bin/

RUN chmod +x /usr/local/bin/entrypoint.sh /usr/local/bin/backup.sh

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["backup-cron"]
