#!/bin/sh
# Спільний entrypoint образу app: php-fpm, Reverb, воркери, разові artisan-команди.
#
# Кеші Laravel (config, routes, events, views) будуються ПРИ СТАРТІ, а не під час `docker build`:
# config:cache «запікає» значення env, а секрети з'являються лише в рантаймі (.env.prod / SSM на Дні 18).
# Тому один і той самий образ працює локально і на AWS — різниться лише оточення.
set -eu

if [ "${APP_OPTIMIZE:-true}" = "true" ]; then
    # Падіння тут (наприклад, синтаксична помилка конфігу) зупиняє контейнер одразу — fail fast,
    # замість сервера, що стартував і віддає 500 на кожен запит.
    php artisan optimize --quiet
fi

exec "$@"
