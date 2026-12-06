#!/usr/bin/env bash
# «Самописець» для навантажувальних тестів (День 23): кожні INTERVAL секунд — рядок CSV з тим, що бачить
# HPA web (CPU % від requests, бажані/поточні репліки), реальний CPU подів web (metrics-server),
# Ready-поди і пам'ять Redis. Пише до SIGTERM / Ctrl+C.
#   scripts/k8s-watch.sh results.csv [interval=5]
set -euo pipefail

OUT="${1:?usage: k8s-watch.sh <out.csv> [interval]}"
INTERVAL="${2:-5}"
K="kubectl --context ${K8S_CTX:-k3d-dwellio} -n ${K8S_NS:-dwellio}"

echo "time,elapsed_s,hpa_cpu_pct,desired,current,ready,web_cpu_m,web_mem_mi,workers_emb,redis_used_mb" >"$OUT"
start=$(date +%s)
trap 'exit 0' INT TERM

while true; do
    now=$(date +%s)
    # HPA: currentMetrics[0] — CPU у % від requests (середнє по подах); може бути порожнім у перші хвилини.
    hpa=$($K get hpa web -o jsonpath='{.status.currentMetrics[0].resource.current.averageUtilization},{.status.desiredReplicas},{.status.currentReplicas}' 2>/dev/null || echo ",,")
    ready=$($K get deploy web -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "")
    # Сума по всіх контейнерах усіх подів web (php-fpm + Caddy): «скільки ядер насправді їсть web».
    top=$($K top pods -l app.kubernetes.io/name=web --no-headers 2>/dev/null \
        | awk '{ gsub("m","",$2); gsub("Mi","",$3); c+=$2; m+=$3 } END { printf "%d,%d", c, m }' || echo ",")
    emb=$($K get deploy worker-embeddings -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "")
    redis=$($K exec redis-0 -- redis-cli info memory 2>/dev/null \
        | awk -F: '/^used_memory:/ { printf "%.1f", $2 / 1048576 }' || echo "")
    echo "$(date -u +%H:%M:%S),$((now - start)),${hpa},${ready:-0},${top},${emb:-0},${redis}" >>"$OUT"
    sleep "$INTERVAL" &
    wait $!
done
