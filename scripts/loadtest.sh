#!/usr/bin/env bash
# Запуск k6-сценарію проти k3d-кластера (День 23) з паралельним записом HPA/подів у CSV.
#   scripts/loadtest.sh <scenario> [k6 env...]
#   scripts/loadtest.sh search MODE=uncached STAGES=30s:10,2m:40,30s:0
# Результати — loadtest/results/<UTC-час>-<scenario>[-MODE]/: підсумок k6 (JSON + текст) і watch.csv.
#
# k6 — у контейнері (образ зафіксовано), у Docker-мережі k3d: ходить на балансувальник k3d напряму,
# як зовнішній клієнт через Ingress (Traefik → Service → под), без проброшеного порту хоста.
set -euo pipefail

SCENARIO="${1:?usage: loadtest.sh <search|crud|generation|hpa> [KEY=VALUE...]}"
shift
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
K6_IMAGE="${K6_IMAGE:-grafana/k6:2.4.0}"
NETWORK="${K3D_NETWORK:-k3d-dwellio}"
LB="${K3D_LB:-k3d-dwellio-serverlb}"
[ -f "$ROOT/loadtest/$SCENARIO.js" ] || { echo "немає loadtest/$SCENARIO.js" >&2; exit 1; }

label="$SCENARIO"
env_args=()
for kv in "$@"; do
    env_args+=(-e "$kv")
    [[ "$kv" == MODE=* ]] && label="$SCENARIO-${kv#MODE=}"
done
OUT="$ROOT/loadtest/results/$(date -u +%Y%m%dT%H%M%SZ)-$label"
mkdir -p "$OUT"
# Контейнер k6 працює не від нашого uid: каталог має бути доступний на запис.
chmod 777 "$OUT"

lb_ip=$(docker inspect -f "{{(index .NetworkSettings.Networks \"$NETWORK\").IPAddress}}" "$LB")
[ -n "$lb_ip" ] || { echo "балансувальник $LB не знайдено (k3d cluster start dwellio?)" >&2; exit 1; }

"$ROOT/scripts/k8s-watch.sh" "$OUT/watch.csv" "${WATCH_INTERVAL:-5}" &
watch_pid=$!
trap 'kill $watch_pid 2>/dev/null || true' EXIT

echo "k6 $SCENARIO → http://dwellio.localhost ($lb_ip), результати: ${OUT#"$ROOT"/}"
set +e
docker run --rm --network "$NETWORK" --add-host "dwellio.localhost:$lb_ip" \
    -v "$ROOT/loadtest:/scripts:ro" -v "$OUT:/results" \
    -e BASE_URL=http://dwellio.localhost "${env_args[@]}" \
    "$K6_IMAGE" run --quiet --out csv=/results/k6.csv.gz "/scripts/$SCENARIO.js" | tee "$OUT/summary.txt"
code=${PIPESTATUS[0]}
set -e

# Хвіст після навантаження: scale-down HPA (вікно стабілізації 300 с) теж частина картини.
if [ "${TAIL_SECONDS:-0}" -gt 0 ]; then
    echo "запис HPA ще ${TAIL_SECONDS} с (scale-down)…"
    sleep "$TAIL_SECONDS"
fi
echo "watch: ${OUT#"$ROOT"/}/watch.csv; k6 exit code $code (99 = порушено thresholds)"
exit "$code"
