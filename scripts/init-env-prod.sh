#!/usr/bin/env bash
# Створює .env.prod з .env.prod.example з випадковими секретами (День 16).
#   scripts/init-env-prod.sh 3-120-45-67.sslip.io     # на сервері
#   scripts/init-env-prod.sh localhost 8443           # локальна перевірка (HTTPS на :8443, HTTP на :8081)
#
# Секрети генеруються там, де житимуть (на EC2), і не проходять через ноутбук, чат чи буфер обміну.
# Вручну вписуються лише ключі Anthropic / Voyage (без них — Fake-драйвери, $0).
# Існуючий .env.prod не перезаписує: перегенерація паролів = недоступні томи PostgreSQL/RabbitMQ.
set -euo pipefail

DOMAIN="${1:?usage: init-env-prod.sh <domain> [https-port]}"
HTTPS_PORT="${2:-443}"
cd "$(dirname "$0")/.."

if [ -e .env.prod ]; then
    echo ".env.prod already exists — not overwriting (паролі вже записані в томах БД і брокера)." >&2
    exit 1
fi

if [ "$HTTPS_PORT" = 443 ]; then
    url="https://$DOMAIN"
    http_port=80
else
    url="https://$DOMAIN:$HTTPS_PORT"
    http_port=8081
fi

hex() { openssl rand -hex "$1"; }

umask 077
sed -e "s|^APP_DOMAIN=.*|APP_DOMAIN=$DOMAIN|" \
    -e "s|^APP_URL=.*|APP_URL=$url|" \
    -e "s|^HTTP_PORT=.*|HTTP_PORT=$http_port|" \
    -e "s|^HTTPS_PORT=.*|HTTPS_PORT=$HTTPS_PORT|" \
    -e "s|^APP_KEY=.*|APP_KEY=base64:$(openssl rand -base64 32)|" \
    -e "s|^DB_PASSWORD=.*|DB_PASSWORD=$(hex 24)|" \
    -e "s|^REDIS_PASSWORD=.*|REDIS_PASSWORD=$(hex 24)|" \
    -e "s|^RABBITMQ_PASSWORD=.*|RABBITMQ_PASSWORD=$(hex 24)|" \
    -e "s|^REVERB_APP_KEY=.*|REVERB_APP_KEY=$(hex 16)|" \
    -e "s|^REVERB_APP_SECRET=.*|REVERB_APP_SECRET=$(hex 24)|" \
    -e "s|^GRAFANA_ADMIN_PASSWORD=.*|GRAFANA_ADMIN_PASSWORD=$(hex 24)|" \
    .env.prod.example >.env.prod

# Без ключів провайдерів — Fake-драйвери: стек піднімається і проходить smoke за $0.
if ! grep -qE '^ANTHROPIC_API_KEY=.+' .env.prod; then
    sed -i -E 's/^(AI_[A-Z]+_DRIVER)=.*/\1=fake/' .env.prod
    echo "AI drivers set to fake. Додайте ANTHROPIC_API_KEY / VOYAGEAI_API_KEY і *_DRIVER=laravel-ai, коли будете готові." >&2
fi

echo "Created .env.prod (mode 600) for $url"
