#!/bin/sh
set -eu

export NEXTCLOUD_HOSTNAME="${NEXTCLOUD_HOSTNAME:-_}"

# shellcheck disable=SC2016 # envsubst receives the variable name, not its value.
envsubst '${NEXTCLOUD_HOSTNAME}' \
    < /etc/nginx/victoria-templates/http.conf.template \
    > /etc/nginx/nginx.conf

nginx -t
exec nginx -g 'daemon off;'
