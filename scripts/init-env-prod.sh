#!/usr/bin/env bash
# Створює .env.prod — НЕСЕКРЕТНУ конфігурацію прод-стеку (домен, порти, драйвери AI, ліміти).
#   scripts/init-env-prod.sh 3-120-45-67.sslip.io     # на сервері: секрети — з SSM (scripts/fetch-secrets.sh)
#   scripts/init-env-prod.sh localhost 8443           # локально: ще й .env.prod.secrets — мок-джерело секретів
#
# День 21: секрети більше не живуть у .env.prod. На сервері їх створює Terraform у SSM Parameter Store
# (terraform/envs/prod/secrets.tf), а deploy.sh читає при кожному деплої. Локально той самий набір ключів
# генерується у .env.prod.secrets (mode 600, у .gitignore) і підключається другим --env-file.
# Існуючі файли не перезаписує: перегенерація паролів = недоступні томи PostgreSQL/RabbitMQ.
set -euo pipefail

DOMAIN="${1:?usage: init-env-prod.sh <domain> [https-port]}"
HTTPS_PORT="${2:-443}"
cd "$(dirname "$0")/.."

if [ -e .env.prod ]; then
    echo ".env.prod already exists — not overwriting." >&2
    exit 1
fi

if [ "$HTTPS_PORT" = 443 ]; then
    url="https://$DOMAIN"
    http_port=80
else
    url="https://$DOMAIN:$HTTPS_PORT"
    http_port=8081
fi

umask 077
# Ключі AI живуть у SSM (або в .env.prod.secrets) — тому стартуємо з Fake-драйверів ($0), а на
# laravel-ai перемикаємо свідомо, коли ключі вже введено (docs/runbooks/first-deploy.md).
sed -e "s|^APP_DOMAIN=.*|APP_DOMAIN=$DOMAIN|" \
    -e "s|^APP_URL=.*|APP_URL=$url|" \
    -e "s|^HTTP_PORT=.*|HTTP_PORT=$http_port|" \
    -e "s|^HTTPS_PORT=.*|HTTPS_PORT=$HTTPS_PORT|" \
    -E -e 's/^(AI_[A-Z]+_DRIVER)=.*/\1=fake/' \
    .env.prod.example >.env.prod
echo "Created .env.prod (mode 600) for $url; AI drivers = fake"

if [ "$DOMAIN" != localhost ]; then
    echo "Secrets: SSM /dwellio/prod/* (terraform apply), read by scripts/deploy.sh"
    exit 0
fi

if [ -e .env.prod.secrets ]; then
    echo ".env.prod.secrets already exists — kept (паролі вже записані в томах)." >&2
    exit 0
fi

# Той самий алфавіт, що й у Terraform ([A-Za-z0-9]): поведінка локального стеку = поведінка проду.
alnum() { LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c "$1"; }
{
    echo "# Мок-джерело секретів для локального прод-стеку (на сервері — SSM). Не комітити."
    echo "APP_KEY='$(alnum 32)'"
    echo "DB_PASSWORD='$(alnum 40)'"
    echo "REDIS_PASSWORD='$(alnum 40)'"
    echo "RABBITMQ_PASSWORD='$(alnum 40)'"
    echo "REVERB_APP_KEY='$(alnum 32)'"
    echo "REVERB_APP_SECRET='$(alnum 40)'"
    echo "GRAFANA_ADMIN_PASSWORD='$(alnum 32)'"
    echo "EXPORTER_DB_PASSWORD='$(alnum 40)'"
    echo "ANTHROPIC_API_KEY=''"
    echo "VOYAGEAI_API_KEY=''"
} >.env.prod.secrets
echo "Created .env.prod.secrets (mode 600) — local stand-in for SSM"
