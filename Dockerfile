# syntax=docker/dockerfile:1.7
# Прод-образ Dwellio (День 16). Multi-stage: у фінальний образ потрапляють лише код, vendor без dev-залежностей
# і зібраний фронт — без Composer, Node, npm-кешу та тестів.
#
# Дві цілі з одного Dockerfile:
#   app — php-fpm. Той самий образ запускає API (php-fpm), Reverb і воркери черг — різними командами
#         (compose.prod.yaml). Один артефакт = одна версія коду на всіх процесах.
#   web — Caddy з public/ (статика + TLS + маршрутизація /app/* у Reverb). Caddy віддає статику сам,
#         а PHP-запити передає в app:9000 по FastCGI.
#
#   docker build --target app -t dwellio-app .
#   docker build --target web -t dwellio-web .

ARG PHP_VERSION=8.4
ARG NODE_VERSION=24

# ---------------------------------------------------------------------------------------------
# php-base: PHP + розширення. Спільний для vendor-стадії й фінального образу (кеш шару).
# ---------------------------------------------------------------------------------------------
FROM php:${PHP_VERSION}-fpm-alpine AS php-base

# install-php-extensions сам ставить і прибирає build-залежності (gcc, *-dev) — шар лишається малим.
COPY --from=mlocati/php-extension-installer:2 /usr/bin/install-php-extensions /usr/local/bin/

# pdo_pgsql — БД; redis (phpredis) — кеш/ліміти/Reverb scaling; intl — composer.json; sockets — php-amqplib;
# pcntl — сигнали для queue:work (--timeout, м'яке завершення на SIGTERM) і Reverb; opcache — байткод у пам'яті.
# fcgi (cgi-fcgi) — healthcheck php-fpm; tini — PID 1, що пересилає сигнали і збирає зомбі.
RUN install-php-extensions pdo_pgsql redis intl sockets pcntl opcache \
    && apk add --no-cache fcgi tini

WORKDIR /var/www/html

# ---------------------------------------------------------------------------------------------
# vendor: composer install --no-dev. Спершу лише lock-файли — шар залежностей кешується,
# поки не змінився composer.lock (зміна коду не перевстановлює vendor).
# ---------------------------------------------------------------------------------------------
FROM php-base AS vendor

COPY --from=composer:2 /usr/bin/composer /usr/bin/composer
ENV COMPOSER_ALLOW_SUPERUSER=1 COMPOSER_NO_INTERACTION=1

COPY composer.json composer.lock ./
RUN --mount=type=cache,target=/root/.composer/cache \
    composer install --no-dev --no-scripts --no-autoloader --prefer-dist --no-progress

COPY . .
# --classmap-authoritative: автозавантажувач не ходить по диску за невідомими класами (швидше, менше stat()).
# --no-scripts + явний package:discover: скрипти composer.json для dev (pail, pao) тут не потрібні.
RUN composer dump-autoload --no-dev --classmap-authoritative --no-scripts \
    && php artisan package:discover --ansi

# ---------------------------------------------------------------------------------------------
# assets: Vite-збірка. Tailwind сканує blade з vendor (пагінація) — беремо vendor з попередньої стадії.
# ---------------------------------------------------------------------------------------------
FROM node:${NODE_VERSION}-alpine AS assets

WORKDIR /var/www/html
# .npmrc: ignore-scripts=true — postinstall-скрипти залежностей не виконуються й під час збірки образу.
COPY package.json package-lock.json .npmrc ./
RUN --mount=type=cache,target=/root/.npm \
    npm ci --no-audit --no-fund

COPY vite.config.js ./
COPY resources ./resources
COPY public ./public
COPY --from=vendor /var/www/html/vendor/laravel/framework/src/Illuminate/Pagination/resources/views \
    ./vendor/laravel/framework/src/Illuminate/Pagination/resources/views
RUN npm run build

# ---------------------------------------------------------------------------------------------
# app: фінальний образ php-fpm / Reverb / воркери.
# ---------------------------------------------------------------------------------------------
FROM php-base AS app

COPY docker/php/php.prod.ini "$PHP_INI_DIR/conf.d/zz-dwellio.ini"
COPY docker/php/fpm-pool.conf /usr/local/etc/php-fpm.d/zz-dwellio.conf
COPY docker/php/entrypoint.sh docker/php/fpm-healthcheck.sh /usr/local/bin/

# Код належить root і НЕ доступний процесу на запис: RCE у застосунку не перепише PHP-файли.
# Писати можна лише в storage/ і bootstrap/cache (кеш конфігу, маршрутів, view).
COPY --from=vendor /var/www/html /var/www/html
COPY --from=assets /var/www/html/public/build /var/www/html/public/build
RUN mkdir -p storage/framework/cache/data storage/framework/sessions storage/framework/views \
        storage/logs bootstrap/cache \
    && chown -R www-data:www-data storage bootstrap/cache \
    && chmod +x /usr/local/bin/entrypoint.sh /usr/local/bin/fpm-healthcheck.sh

# Версія коду в образі: видно в `docker inspect` і логах деплою (День 17 підставляє git SHA).
ARG APP_VERSION=dev
ENV APP_VERSION=${APP_VERSION}
LABEL org.opencontainers.image.source="https://github.com/Vitaliy070516/dwellio" \
      org.opencontainers.image.revision="${APP_VERSION}"

USER www-data
EXPOSE 9000
ENTRYPOINT ["/sbin/tini", "--", "/usr/local/bin/entrypoint.sh"]
CMD ["php-fpm"]

# ---------------------------------------------------------------------------------------------
# web: Caddy + public/. Caddy перевіряє існування файлу ({path}) у своїй ФС — тому public/ лежить і тут.
# ---------------------------------------------------------------------------------------------
FROM caddy:2-alpine AS web

COPY docker/caddy/Caddyfile.prod /etc/caddy/Caddyfile
COPY --from=app /var/www/html/public /var/www/html/public

# Ті самі мітки, що в app: source прив'язує пакет у GHCR до репозиторію, revision — версія коду.
ARG APP_VERSION=dev
LABEL org.opencontainers.image.source="https://github.com/Vitaliy070516/dwellio" \
      org.opencontainers.image.revision="${APP_VERSION}"
