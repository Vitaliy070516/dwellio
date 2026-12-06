#!/usr/bin/env bash
# Soak-тест пам'яті Reverb (День 25): CYCLES хвиль по CONNECTIONS з'єднань, RSS контейнера між хвилями.
#
#   scripts/reverb-soak.sh [cycles] [connections] [hold_ms]
#
# Клієнт (scripts/reverb-soak.mjs) запускається в контейнері laravel.test — у тій самій мережі Compose,
# що й Reverb. Висновок дивимося за колонкою rss_after: стабільне плато = пам'ять повертається;
# монотонний ріст від циклу до циклу = витік (або кеш, що не має стелі).
set -euo pipefail

CYCLES="${1:-10}"
CONNECTIONS="${2:-500}"
HOLD_MS="${3:-2000}"
CONTAINER="${REVERB_CONTAINER:-dwellio-reverb-1}"
APP_CONTAINER="${APP_CONTAINER:-dwellio-laravel.test-1}"
WS_URL="${WS_URL:-ws://reverb:8080}"

# Ключ: зі змінної оточення або з .env (у dev Reverb читає його з файлу, а не з env контейнера).
KEY="${REVERB_APP_KEY:-$(grep -E '^REVERB_APP_KEY=' .env | cut -d= -f2- | tr -d '"')}"

rss() {
    # MemUsage з cgroup: «62.4MiB / 256MiB» → перше число в MiB.
    docker stats --no-stream --format '{{.MemUsage}}' "$CONTAINER" | awk '{print $1}'
}

echo "cycle,connections,subscribed,errors,duration_ms,rss_before,rss_after"
echo "0,0,0,-,0,-,$(rss)"

for cycle in $(seq 1 "$CYCLES"); do
    before="$(rss)"
    result="$(docker exec "$APP_CONTAINER" node scripts/reverb-soak.mjs "$WS_URL" "$KEY" "$CONNECTIONS" "$HOLD_MS")"
    # Reverb закриває з'єднання асинхронно: даємо циклу подій прибрати їх, перш ніж міряти.
    sleep 3
    after="$(rss)"
    python3 -c '
import json, sys
r = json.loads(sys.argv[1])
errors = ";".join(f"{k}={v}" for k, v in r["errors"].items()) or "-"
print(",".join(map(str, [sys.argv[2], r["connections"], r["subscribed"], errors, r["duration_ms"], sys.argv[3], sys.argv[4]])))
' "$result" "$cycle" "$before" "$after"
done
