#!/bin/sh
# Healthcheck php-fpm: FastCGI-запит на ping.path (fpm-pool.conf) напряму в пул.
# Перевіряє, що master живий і є вільний воркер, без участі Laravel, БД чи Caddy:
# падіння Postgres не повинно перезапускати php-fpm (це не вилікує БД).
set -eu

response=$(SCRIPT_NAME=/fpm-ping SCRIPT_FILENAME=/fpm-ping REQUEST_METHOD=GET \
    cgi-fcgi -bind -connect 127.0.0.1:9000)

case "$response" in
    *pong*) exit 0 ;;
    *) exit 1 ;;
esac
