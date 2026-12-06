#!/usr/bin/env bash
# Деплой версії на сервері (День 16 — вручну через SSM Session Manager; День 21 — з CI через SSM-документ
# dwellio-deploy, terraform/bootstrap/ci_deploy.tf).
#   sudo /opt/dwellio/scripts/deploy.sh <git-sha>
#
# Секрети (День 21) — з SSM Parameter Store при кожному деплої (scripts/fetch-secrets.sh) у tmpfs
# /run/dwellio/secrets.env. .env.prod на диску містить лише несекретну конфігурацію (домен, драйвери, ліміти).
#
# Порядок важливий:
#   1) код репозиторію (compose.prod.yaml, конфіги) і образи — однієї версії (тег = git SHA);
#   2) міграції ДО перезапуску застосунку разовим контейнером нового образу (expand → deploy; contract — окремим релізом);
#   3) `up -d --wait`: контейнери, у яких змінився образ, перестворюються; воркери отримують SIGTERM і
#      дочікують поточну Job (stop_grace_period); --wait падає, якщо healthcheck не зелений.
# Откат: той самий скрипт з попереднім SHA (історія — у .deploy-history). Міграції не відкочуються автоматично:
# тому вони мають бути зворотно сумісні з попередньою версією коду.
set -euo pipefail

TAG="${1:?usage: deploy.sh <git-sha>}"
cd "$(dirname "$0")/.."

[ -f .env.prod ] || { echo ".env.prod not found (scripts/init-env-prod.sh <domain>)" >&2; exit 1; }

SECRETS_FILE="${SECRETS_FILE:-/run/dwellio/secrets.env}"
echo "==> secrets from SSM"
install -d -m 0700 "$(dirname "$SECRETS_FILE")"
scripts/fetch-secrets.sh "$SECRETS_FILE"

echo "==> checkout $TAG"
git fetch --quiet origin
git checkout --quiet --detach "$TAG"

export DWELLIO_TAG="$TAG"
# Тег і в .env.prod: ручні `docker compose ... run app php artisan ...` на сервері беруть ту саму версію.
sed -i "s|^DWELLIO_TAG=.*|DWELLIO_TAG=$TAG|" .env.prod
# --profile obs: Prometheus, Loki, Alloy, Grafana (День 19). Без профілю `up --remove-orphans` їх би зупинив.
# Два env-файли лише для інтерполяції ${…} у compose.prod.yaml: конфігурація + секрети. У контейнери
# секрети потрапляють адресно (environment: у сервісі), а не всі підряд — Grafana не бачить APP_KEY, PHP не бачить
# пароля Grafana.
compose=(docker compose -p dwellio -f compose.prod.yaml --env-file .env.prod --env-file "$SECRETS_FILE" --profile obs)

echo "==> pull images"
"${compose[@]}" pull --quiet app web

echo "==> data services"
"${compose[@]}" up -d --wait pgsql redis rabbitmq

echo "==> postgres-exporter role (pg_monitor)"
EXPORTER_DB_PASSWORD="$(sed -n "s/^EXPORTER_DB_PASSWORD='\(.*\)'$/\1/p" "$SECRETS_FILE")" \
    scripts/pg-exporter-role.sh "${compose[@]}"

echo "==> migrations + RabbitMQ topology"
"${compose[@]}" run --rm app php artisan migrate --force
"${compose[@]}" run --rm app php artisan dwellio:rabbitmq-setup

echo "==> app"
"${compose[@]}" up -d --wait --remove-orphans

# Бекап (День 20): юніти лежать у репозиторії, тож кожен деплой приводить таймер у відповідність до версії.
# Ідемпотентно: install перезаписує файли, enable --now для вже ввімкненого таймера нічого не робить.
echo "==> backup timer"
if [ -d /run/systemd/system ]; then
    install -m 0644 deploy/systemd/dwellio-backup.service deploy/systemd/dwellio-backup.timer /etc/systemd/system/
    systemctl daemon-reload
    systemctl enable --now dwellio-backup.timer
    [ -f /etc/dwellio/backup.env ] || echo "WARNING: /etc/dwellio/backup.env missing — backups will fail (see docs/runbooks/backup-restore.md)" >&2
else
    echo "no systemd — skipped"
fi

# Диск gp3 20 ГБ: прибираємо невикористовувані образи, старші за тиждень. Для відкату на старіший SHA
# образ просто стягнеться з GHCR знову — реєстр, а не диск сервера, є сховищем версій.
docker image prune -af --filter "until=168h" >/dev/null

echo "$(date -u +%FT%TZ) $TAG" >>.deploy-history
echo "==> deployed $TAG"
"${compose[@]}" ps --format 'table {{.Service}}\t{{.Status}}'
