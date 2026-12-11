#!/usr/bin/env bash
# Restore drill (День 20): чи відновлюється бекап насправді, і скільки це триває (RTO).
#
#   scripts/restore-drill.sh backups/dwellio-20261204T120000Z.dump
#   make restore-drill [f=<dump>]          — останній локальний дамп
#   make restore-drill-s3 key=<s3-key>     — спершу завантажити з S3 (профіль оператора, не інстансу)
#
# «Бекап, який ніхто не відновлював, — це не бекап, а надія». Тому drill:
#   1) звіряє SHA-256 дампу з маніфестом (дамп не пошкоджений при передачі/зберіганні);
#   2) піднімає ОКРЕМИЙ одноразовий Postgres того самого major-образу без мережі (--network none):
#      відновлені дані — копія проду, назовні їм не можна;
#   3) pg_restore --exit-on-error під тим самим користувачем, що й на проді (власники об'єктів збігаються);
#   4) рахує той самий відбиток (scripts/sql/backup-manifest.sql) і порівнює з маніфестом: рядки по
#      таблицях, версії розширень (vector!), набір індексів;
#   5) функціональні перевірки: усі індекси валідні, KNN-запит іде через HNSW-індекс і знаходить сусідів;
#   6) друкує заміри: перевірка, старт БД, restore, звірка → RTO частини «дані»; вік бекапу → фактичний RPO.
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
dump="${1:?usage: restore-drill.sh <path/to/dwellio-*.dump>}"
manifest="${dump%.dump}.manifest.json"

[ -f "$dump" ] || { echo "dump not found: $dump" >&2; exit 1; }
[ -f "$manifest" ] || { echo "manifest not found: $manifest" >&2; exit 1; }
command -v python3 >/dev/null || { echo "python3 is required (JSON comparison)" >&2; exit 1; }

log() { echo "[drill] $*"; }
fail() { echo "[drill] FAIL: $*" >&2; exit 1; }
now_ms() { date +%s%3N; }
json_get() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(eval("d"+sys.argv[2]))' "$manifest" "$1"; }

t0=$(now_ms)

# ---- 1. цілісність файлу ----
expected_sha=$(json_get '["sha256"]')
actual_sha=$(sha256sum "$dump" | cut -d' ' -f1)
[ "$expected_sha" = "$actual_sha" ] || fail "sha256 mismatch: manifest $expected_sha, file $actual_sha"
log "sha256 ok ($actual_sha)"
t1=$(now_ms)

# ---- 2. одноразовий Postgres ----
major=$(($(json_get '["database"]["server_version_num"]') / 10000))
# Версія pgvector — з маніфесту, а не плаваючий тег pg<major>: інакше drill відновлює дамп на тій версії,
# що випадково лежить у кеші Docker (День 26: прод на 1.0.0, ноутбук на 0.8.7 → FAIL на звірці розширень).
vector_version=$(json_get '["database"]["extensions"].get("vector", "")')
image="${DRILL_IMAGE:-pgvector/pgvector:${vector_version:+$vector_version-}pg$major}"
container="dwellio-restore-drill-$$"
db=dwellio
user=dwellio

cleanup() { docker rm -f "$container" >/dev/null 2>&1 || true; }
trap cleanup EXIT

log "start $image as $container (--network none)"
# Пароль одноразовий і нікуди не потрапляє: мережі немає, підключення лише через docker exec.
docker run -d --rm --name "$container" --network none \
    -e POSTGRES_DB="$db" -e POSTGRES_USER="$user" -e POSTGRES_PASSWORD="drill-$RANDOM$RANDOM" \
    "$image" >/dev/null

# -h 127.0.0.1, а не сокет: init-скрипт образу спершу піднімає тимчасовий сервер лише на unix-сокеті,
# і pg_isready через сокет відповів би «готово» до перезапуску — restore влетів би в зупинку сервера.
for _ in $(seq 1 60); do
    docker exec "$container" pg_isready -q -h 127.0.0.1 -U "$user" -d "$db" && break
    sleep 1
done
docker exec "$container" pg_isready -q -h 127.0.0.1 -U "$user" -d "$db" || fail "drill database did not start"
t2=$(now_ms)

# ---- 3. restore ----
log "pg_restore"
docker exec -i "$container" pg_restore --exit-on-error -U "$user" -d "$db" <"$dump"
t3=$(now_ms)

# ---- 4. відбиток ----
psql_drill() { docker exec -i "$container" psql -X -q -A -t -v ON_ERROR_STOP=1 -U "$user" -d "$db" "$@"; }

restored=$(grep -v '^[[:space:]]*--' "$repo/scripts/sql/backup-manifest.sql" | psql_drill)
"$repo/scripts/verify-manifest.py" "$manifest" "$restored" || fail "restored database differs from the manifest"
log "row counts, extensions and indexes match the manifest"

# ---- 5. функціональні перевірки ----
invalid=$(psql_drill -c "SELECT count(*) FROM pg_index WHERE NOT indisvalid OR NOT indisready")
[ "$invalid" = 0 ] || fail "$invalid invalid index(es) after restore"

embeddings=$(psql_drill -c "SELECT count(*) FROM listing_embeddings")
if [ "$embeddings" -gt 0 ]; then
    # Сусіди першого ембедингу: сам він має бути найближчим (відстань ≈ 0), а план — через HNSW.
    # enable_seqscan=off лише для перевірки плану: на 300 рядках планувальник чесно обрав би seq scan.
    plan=$(psql_drill -c "SET enable_seqscan = off; EXPLAIN SELECT listing_id FROM listing_embeddings
        ORDER BY embedding <=> (SELECT embedding FROM listing_embeddings ORDER BY id LIMIT 1) LIMIT 5")
    grep -q 'listing_embeddings_hnsw_idx' <<<"$plan" || fail "KNN query does not use the HNSW index: $(tr "\n" " " <<<"$plan")"
    nearest=$(psql_drill -c "SELECT round((embedding <=> (SELECT embedding FROM listing_embeddings ORDER BY id LIMIT 1))::numeric, 6)
        FROM listing_embeddings ORDER BY 1 LIMIT 1")
    [ "$nearest" = "0.000000" ] || fail "nearest neighbour distance is $nearest, expected 0"
    log "HNSW index used by KNN query, nearest distance 0"
fi
missing=$(psql_drill -c "SELECT count(*) FROM listings l WHERE NOT EXISTS (SELECT 1 FROM listing_embeddings e WHERE e.listing_id = l.id)")
[ "$missing" = 0 ] || log "note: $missing listing(s) without embedding in the backup — after a real restore run listings:reindex"
t4=$(now_ms)

# ---- 6. заміри ----
created_at=$(json_get '["created_at"]')
age_s=$(($(date +%s) - $(date -d "$created_at" +%s)))
size=$(json_get '["size_bytes"]')
ms() { awk -v v="$1" 'BEGIN { printf "%.1f s", v / 1000 }'; }

cat <<EOF

Restore drill: PASSED
  dump            $(basename "$dump") ($((size / 1024)) KiB, created $created_at)
  backup age      $((age_s / 3600))h $(((age_s % 3600) / 60))m  (RPO for a restore right now)
  checksum        $(ms $((t1 - t0)))
  start database  $(ms $((t2 - t1)))
  pg_restore      $(ms $((t3 - t2)))
  verification    $(ms $((t4 - t3)))
  total (data)    $(ms $((t4 - t0)))
EOF
