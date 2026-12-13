#!/usr/bin/env bash
# Smoke-тест розгорнутого стеку ззовні, як його бачить браузер (День 16).
#   scripts/smoke.sh https://3-120-45-67.sslip.io
#   scripts/smoke.sh https://localhost:8443          (локальний прод-стек; самопідписаний сертифікат → -k)
#
# Перевіряє весь ланцюжок: TLS → Caddy → php-fpm → PostgreSQL/Redis, Caddy → Reverb (WebSocket 101),
# API → RabbitMQ → воркер → LLM → статус `completed`, події воркера → Reverb → WebSocket (smoke-ws.py).
# Залежності — bash, curl, grep, sed, python3 (stdlib; є на Amazon Linux 2023 і в CI). Код виходу ≠ 0 на першій помилці — придатно для CD (День 17).
set -euo pipefail

BASE="${1:?usage: smoke.sh <base-url>}"
BASE="${BASE%/}"
GEN_TIMEOUT="${SMOKE_GENERATION_TIMEOUT:-180}"

CURL=(curl -sS --max-time 30)
case "$BASE" in
    https://localhost* | https://127.0.0.1*) CURL+=(-k) ;;
esac

pass() { printf '  \033[32m✓\033[0m %s\n' "$1"; }
fail() { printf '  \033[31m✗\033[0m %s\n' "$1" >&2; exit 1; }

# status <url> [curl args...] → HTTP-код
status() { local url="$1"; shift; "${CURL[@]}" -o /dev/null -w '%{http_code}' "$@" "$url"; }

echo "Smoke: $BASE"

# 1. Liveness Laravel (маршрут /up) через TLS і Caddy → php-fpm.
[ "$(status "$BASE/up")" = 200 ] || fail "GET /up != 200"
pass "GET /up 200 (TLS → Caddy → php-fpm)"

# 2. Заголовки безпеки й відсутність версії сервера.
headers=$("${CURL[@]}" -D - -o /dev/null "$BASE/")
grep -qi '^strict-transport-security:' <<<"$headers" || fail "немає HSTS"
grep -qi '^x-content-type-options: nosniff' <<<"$headers" || fail "немає X-Content-Type-Options"
grep -qi '^server:' <<<"$headers" && fail "заголовок Server розкриває версію"
grep -qi '^x-powered-by:' <<<"$headers" && fail "заголовок X-Powered-By розкриває PHP"
pass "HSTS, nosniff; без Server / X-Powered-By"

# 3. Статика Vite віддається Caddy з довгим кешем.
asset=$("${CURL[@]}" "$BASE/" | grep -oE '/build/assets/[^"]+\.css' | head -1)
[ -n "$asset" ] || fail "на головній немає посилання на /build/assets/*.css"
# Не `curl | grep -q`: grep виходить на першому збігу, curl ловить SIGPIPE, і з pipefail тест падав би випадково.
asset_headers=$("${CURL[@]}" -D - -o /dev/null "$BASE$asset")
grep -qi 'cache-control: .*immutable' <<<"$asset_headers" || fail "$asset без immutable-кешу"
pass "статика $asset (immutable)"

# 4. HTTP API Reverb назовні закритий.
[ "$(status "$BASE/apps/dwellio/events" -X POST)" = 404 ] || fail "/apps/* доступний ззовні"
pass "HTTP API Reverb (/apps/*) закритий: 404"

# 5. API читання (PostgreSQL) і пошук (Redis-кеш, LLM/ембединг або деградація).
listings=$("${CURL[@]}" -f "$BASE/api/listings")
listing_id=$(grep -oE '"id":[0-9]+' <<<"$listings" | head -1 | cut -d: -f2)
[ -n "$listing_id" ] || fail "GET /api/listings: немає квартир (make prod-seed)"
pass "GET /api/listings → квартира #$listing_id"

[ "$(status "$BASE/api/search?q=%D1%82%D0%B8%D1%85%D0%BE%20%D0%B1%D1%96%D0%BB%D1%8F%20%D0%BC%D0%B5%D1%82%D1%80%D0%BE" --max-time 60)" = 200 ] \
    || fail "GET /api/search != 200"
pass "GET /api/search 200"

# 6. WebSocket-рукостискання через Caddy до Reverb: очікуємо 101 Switching Protocols.
page=$("${CURL[@]}" -f "$BASE/listings/$listing_id")
key=$(grep -oE 'name="reverb-config" content="[^"]*"' <<<"$page" | sed -E 's/.*&quot;key&quot;:&quot;([^&]+)&quot;.*/\1/')
[ -n "$key" ] || fail "не знайдено ключ Reverb у meta reverb-config"
origin="${BASE}"
ws_status=$("${CURL[@]}" --http1.1 --max-time 5 -o /dev/null -w '%{http_code}' \
    -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' \
    -H "Sec-WebSocket-Key: $(head -c 16 /dev/urandom | base64)" -H "Origin: $origin" \
    "$BASE/app/$key?protocol=7&client=smoke&version=8.4.0" 2>/dev/null || true)
# curl завершується за --max-time (з'єднання після 101 лишається відкритим) — це очікувано, код уже записано.
[ "$ws_status" = 101 ] || fail "WebSocket /app/<key>: очікували 101, отримали $ws_status"
pass "WebSocket wss://…/app/<key> → 101"

# 7. Генерація: API → RabbitMQ → воркер → LLM → БД, і події воркера → Reverb → Redis pub/sub → WebSocket.
# З python3 (є на AL2023 і в CI) — як браузер: підписка на приватний канал і очікування ad.chunk / ad.completed
# (День 28: рукостискання 101 вище було зеленим, коли Reverb у k8s не бачив Redis і події не доходили).
# Без python3 — лише статус через API.
if command -v python3 >/dev/null; then
    ws_out=$(python3 "$(dirname "$0")/smoke-ws.py" "$BASE" "$listing_id" "$key" "$GEN_TIMEOUT") && ws_rc=0 || ws_rc=$?
    kv() { sed -n "s/^$1=//p" <<<"$ws_out" | tail -1; }
    code=$(kv code)
    if [ "$ws_rc" = 2 ]; then
        pass "генерація для #$listing_id уже йде (409) — пропускаю очікування"
        echo "OK"; exit 0
    fi
    [ "$ws_rc" = 3 ] && fail "POST ads: 429 — ліміт генерацій на IP (DEMO_MODE: 2/хв), повторіть за хвилину"
    ad_id=$(kv ad_id)
    token=$(kv token)
    [ -n "$ad_id" ] || fail "генерація з WebSocket-підпискою: $(kv error)"
    pass "POST /api/listings/$listing_id/ads → 202 (ad #$ad_id)"
    [ "$ws_rc" = 0 ] || fail "події WebSocket: немає ad.completed ($(kv error); subscribed=$(kv subscribed) started=$(kv started) chunks=$(kv chunks) failed=$(kv failed))"
    pass "WebSocket: private-канал підписано, події ad.started=$(kv started) ad.chunk=$(kv chunks) ad.completed"
else
    created=$("${CURL[@]}" -X POST -H 'Content-Type: application/json' -H 'Accept: application/json' \
        -d '{"platform":"olx"}' -w '\n%{http_code}' "$BASE/api/listings/$listing_id/ads")
    code=$(tail -1 <<<"$created")
    body=$(sed '$d' <<<"$created")
    if [ "$code" = 409 ]; then
        pass "генерація для #$listing_id уже йде (409) — пропускаю очікування"
        echo "OK"; exit 0
    fi
    [ "$code" = 429 ] && fail "POST ads: 429 — ліміт генерацій на IP (DEMO_MODE: 2/хв), повторіть за хвилину"
    [ "$code" = 202 ] || fail "POST ads: очікували 202, отримали $code: $body"
    # id оголошення — UUIDv7 (рядок), на відміну від числового id квартири.
    ad_id=$(grep -oE '"id":"[0-9a-f-]+"' <<<"$body" | head -1 | cut -d'"' -f4 || true)
    [ -n "$ad_id" ] || fail "POST ads: у відповіді немає id: $body"
    token=$(grep -oE '"access_token":"[^"]+"' <<<"$body" | cut -d'"' -f4)
    pass "POST /api/listings/$listing_id/ads → 202 (ad #$ad_id)"
    echo "  (без python3: доставку подій WebSocket не перевірено)"
fi

deadline=$((SECONDS + GEN_TIMEOUT))
while :; do
    ad_status=$("${CURL[@]}" -f -H "X-Ad-Token: $token" "$BASE/api/listing-ads/$ad_id" \
        | grep -oE '"status":"[a-z]+"' | head -1 | cut -d'"' -f4)
    case "$ad_status" in
        completed) pass "ad #$ad_id → completed"; break ;;
        failed) fail "ad #$ad_id → failed (див. логи worker-generation)" ;;
    esac
    [ "$SECONDS" -lt "$deadline" ] || fail "ad #$ad_id: немає completed за ${GEN_TIMEOUT} с (статус: $ad_status)"
    sleep 2
done

echo "OK"
