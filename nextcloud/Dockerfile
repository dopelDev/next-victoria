# Use the official Nextcloud Apache image from Docker Hub.
# https://hub.docker.com/_/nextcloud
# Pin the major version while continuing to receive maintenance releases.
ARG NEXTCLOUD_MAJOR=34
FROM nextcloud:${NEXTCLOUD_MAJOR}-apache

COPY ./hooks/before-starting/*.sh /docker-entrypoint-hooks.d/before-starting/
RUN chmod +x /docker-entrypoint-hooks.d/before-starting/*.sh
