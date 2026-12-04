#!/usr/bin/env bash
# Відновлення робочої бази з дампу (День 20). ЗНИЩУЄ поточну базу — лише для аварії.
#
#   sudo scripts/restore-prod.sh /root/dwellio-….dump              (на сервері, COMPOSE_PROJECT=dwellio)
#   COMPOSE_PROJECT=dwellio-prod scripts/restore-prod.sh backups/…  (репетиція на локальному прод-стеку)
#
# Порядок (docs/runbooks/backup-restore.md):
#   1) restore drill на тому самому дампі в одноразовій базі: битий дамп виявляється ДО того, як
#      ми знесли робочу базу, а не після;
#   2) підтвердження (ім'я compose-проєкту) — або RESTORE_CONFIRM=<проєкт> для неінтерактивного запуску;
#   3) зупинка всіх, хто пише в базу (app, Reverb, воркери, web) — щоб між DROP і кінцем restore ніхто
#      не створив таблиці міграцією і не записав напівстан;
#   4) DROP DATABASE … WITH (FORCE) → CREATE → pg_restore --exit-on-error → ANALYZE;
#   5) звірка з маніфестом; 6) запуск тих самих контейнерів (docker start, без зміни версії).
# Нова версія коду поверх старого дампу — далі звичайний scripts/deploy.sh <sha> (міграції).
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
dump="${1:?usage: restore-prod.sh <path/to/dwellio-*.dump>}"
manifest="${dump%.dump}.manifest.json"
COMPOSE_PROJECT="${COMPOSE_PROJECT:-dwellio}"

log() { echo "[restore] $*"; }
die() { echo "[restore] ERROR: $*" >&2; exit 1; }
now_ms() { date +%s%3N; }
ms() { awk -v v="$1" 'BEGIN { printf "%.1f s", v / 1000 }'; }

[ -f "$dump" ] && [ -f "$manifest" ] || die "need $dump and $manifest"

container_of() {
    docker ps -aq --filter "label=com.docker.compose.project=$COMPOSE_PROJECT" \
        --filter "label=com.docker.compose.service=$1"
}
pg=$(container_of pgsql)
[ -n "$pg" ] || die "pgsql container of compose project '$COMPOSE_PROJECT' not found"

t0=$(now_ms)

# ---- 1. drill ----
log "restore drill on a throwaway database first"
# </dev/null: docker exec -i у drill інакше «з'їв» би stdin, з якого нижче читається підтвердження.
"$repo/scripts/restore-drill.sh" "$dump" </dev/null | tail -n 9
t1=$(now_ms)

# ---- 2. підтвердження ----
if [ "${RESTORE_CONFIRM:-}" != "$COMPOSE_PROJECT" ]; then
    read -r -p "This DROPS the database of compose project '$COMPOSE_PROJECT'. Type the project name to continue: " answer || die "aborted (no input)"
    [ "$answer" = "$COMPOSE_PROJECT" ] || die "aborted"
fi
t2=$(now_ms)

# ---- 3. зупинити тих, хто пише ----
writers=()
for svc in web app reverb worker-embeddings worker-generation; do
    id=$(docker ps -q --filter "label=com.docker.compose.project=$COMPOSE_PROJECT" --filter "label=com.docker.compose.service=$svc")
    [ -n "$id" ] && writers+=("$id")
done
# Якщо restore впаде посередині — контейнери не піднімаємо: застосунок на напівпорожній базі гірший
# за чесний 502. Список для ручного старту — у повідомленні.
log "stopping ${#writers[@]} writer container(s)"
[ "${#writers[@]}" -eq 0 ] || docker stop -t 90 "${writers[@]}" >/dev/null
trap '[ "${#writers[@]}" -eq 0 ] || echo "[restore] app containers are STOPPED; after fixing: docker start ${writers[*]}" >&2' ERR

# ---- 4. restore ----
in_pg() { docker exec -i "$pg" sh -c "$1"; }
log "drop + create database"
# shellcheck disable=SC2016 # змінні розкриває sh у контейнері
in_pg 'psql -X -q -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d postgres \
    -c "DROP DATABASE IF EXISTS \"$POSTGRES_DB\" WITH (FORCE)" -c "CREATE DATABASE \"$POSTGRES_DB\""'
log "pg_restore"
# shellcheck disable=SC2016
in_pg 'pg_restore --exit-on-error -U "$POSTGRES_USER" -d "$POSTGRES_DB"' <"$dump"
# shellcheck disable=SC2016
in_pg 'psql -X -q -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c ANALYZE'
t3=$(now_ms)

# ---- 5. звірка ----
# shellcheck disable=SC2016
restored=$(grep -v '^[[:space:]]*--' "$repo/scripts/sql/backup-manifest.sql" |
    in_pg 'psql -X -q -A -t -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"')
"$repo/scripts/verify-manifest.py" "$manifest" "$restored" >/dev/null || die "restored database differs from the manifest"
log "database matches the manifest"

# ---- 6. застосунок ----
if [ "${#writers[@]}" -gt 0 ]; then
    docker start "${writers[@]}" >/dev/null
    log "waiting for healthchecks"
    for _ in $(seq 1 60); do
        unhealthy=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}healthy{{end}}' "${writers[@]}" | grep -vc '^healthy$' || true)
        [ "$unhealthy" = 0 ] && break
        sleep 2
    done
    [ "$unhealthy" = 0 ] || die "$unhealthy container(s) not healthy after restore"
fi
t4=$(now_ms)

cat <<EOF

Restore: DONE ($COMPOSE_PROJECT, $(basename "$dump"))
  drill (throwaway db)   $(ms $((t1 - t0)))
  stop writers + drop + pg_restore + ANALYZE   $(ms $((t3 - t2)))
  verify + start + healthchecks                $(ms $((t4 - t3)))
  downtime total                               $(ms $((t4 - t2)))
Next: listings without embeddings → php artisan listings:reindex; newer code → scripts/deploy.sh <sha>;
      fresh backup → systemctl start dwellio-backup.service
EOF
