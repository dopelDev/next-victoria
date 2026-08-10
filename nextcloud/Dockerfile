# Nextcloud 34.0.2 is supported upstream through June 2027.
FROM nextcloud:34.0.2-apache

COPY ./hooks/before-starting/*.sh /docker-entrypoint-hooks.d/before-starting/
RUN chmod +x /docker-entrypoint-hooks.d/before-starting/*.sh
