FROM postgres:18.4-bookworm

RUN apt-get update && \
    apt-get install -y --no-install-recommends \
        bash \
        borgbackup \
        ca-certificates \
        cron \
        rsync \
        util-linux \
        tzdata && \
    rm -rf /var/lib/apt/lists/*

COPY ./scripts/*.sh /usr/local/bin/

RUN chmod 0755 /usr/local/bin/*.sh

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["backup-cron"]
