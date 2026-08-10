# This is a official imagen from Nextcloud account at dockerhub
# url https://hub.docker.com/_/nextcloud
# tag url https://github.com/nextcloud/docker/blob/f4138903323bfb04326373804ea3dbbd4ffe94e4/30/apache/Dockerfile
FROM nextcloud:30

COPY ./hooks/before-starting/*.sh /docker-entrypoint-hooks.d/before-starting/
RUN chmod +x /docker-entrypoint-hooks.d/before-starting/*.sh
