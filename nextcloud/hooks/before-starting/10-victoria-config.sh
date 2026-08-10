#!/bin/sh
set -eu

occ() {
    php /var/www/html/occ "$@"
}

if [ ! -f /var/www/html/config/config.php ]; then
    exit 0
fi

set_string() {
    key="$1"
    value="$2"

    if [ -n "$value" ]; then
        occ config:system:set "${key}" --value="${value}" >/dev/null
    fi
}

set_integer() {
    key="$1"
    value="$2"

    if [ -n "$value" ]; then
        occ config:system:set "${key}" --type=integer --value="${value}" >/dev/null
    fi
}

set_string default_language "${NEXTCLOUD_DEFAULT_LANGUAGE:-es}"
set_string default_locale "${NEXTCLOUD_DEFAULT_LOCALE:-es_PE}"
set_string default_phone_region "${NEXTCLOUD_DEFAULT_PHONE_REGION:-PE}"
set_string default_timezone "${NEXTCLOUD_DEFAULT_TIMEZONE:-America/Lima}"
set_integer maintenance_window_start "${NEXTCLOUD_MAINTENANCE_WINDOW_START:-7}"

# The separate nextcloud-cron service executes /cron.sh every five minutes.
occ background:cron >/dev/null
