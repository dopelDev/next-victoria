#!/bin/sh
set -eu

export NEXTCLOUD_HOSTNAME="${NEXTCLOUD_HOSTNAME:-_}"
export NGINX_HSTS_MAX_AGE="${NGINX_HSTS_MAX_AGE:-0}"

template="/etc/nginx/victoria-templates/http.conf.template"

if [ "${NGINX_ENABLE_HTTPS:-false}" = "true" ]; then
    cert_dir="/etc/letsencrypt/live/${NEXTCLOUD_HOSTNAME}"
    if [ ! -s "${cert_dir}/fullchain.pem" ] || [ ! -s "${cert_dir}/privkey.pem" ]; then
        echo "HTTPS is enabled, but certificate files are missing under ${cert_dir}" >&2
        exit 1
    fi
    template="/etc/nginx/victoria-templates/https.conf.template"
fi

# shellcheck disable=SC2016 # envsubst requires literal variable names.
envsubst '${NEXTCLOUD_HOSTNAME} ${NGINX_HSTS_MAX_AGE}' \
    < "${template}" \
    > /etc/nginx/nginx.conf

nginx -t
exec nginx -g 'daemon off;'
