#!/usr/bin/env bash
# Бенчмарк SQL-гілок пошуку на ~30k рядків (День 24): make search-bench [MULT=100]
#
# 1) одноразова база dwellio_bench у тому ж контейнері pgsql (dev-база не чіпається);
# 2) схема й дані listings / listing_embeddings — pg_dump з dev-бази (поточні міграції, включно з search_tsv);
# 3) кожна квартира × MULT з іншою ціною й відстанню до метро; ембединг — той самий вектор + шум
#    (інакше HNSW і вектор-гілка бачили б MULT однакових точок);
# 4) старий індекс за виразом to_tsvector() відновлюється, щоб «було» мало свій найкращий план;
# 5) scripts/sql/search-bench.sql: медіана EXPLAIN ANALYZE за 7 прогонів і індекси з плану → Markdown.
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
mult="${MULT:-100}"
bench_db=dwellio_bench

psql_in() { docker compose -f "$repo/compose.yaml" exec -T pgsql sh -c "psql -v ON_ERROR_STOP=1 -U \"\$POSTGRES_USER\" $*"; }

echo "[bench] recreate ${bench_db}"
psql_in -d postgres -qc "\"DROP DATABASE IF EXISTS ${bench_db} WITH (FORCE)\""
psql_in -d postgres -qc "\"CREATE DATABASE ${bench_db}\""
psql_in -d "${bench_db}" -qc "\"CREATE EXTENSION vector; CREATE EXTENSION pg_trgm;\""

echo "[bench] copy listings and embeddings from the dev database"
docker compose -f "$repo/compose.yaml" exec -T pgsql sh -c \
    "pg_dump -U \"\$POSTGRES_USER\" -d \"\$POSTGRES_DB\" --no-owner -t listings -t listing_embeddings | psql -q -v ON_ERROR_STOP=1 -U \"\$POSTGRES_USER\" -d ${bench_db}" >/dev/null

echo "[bench] multiply × ${mult}"
start=$(date +%s)
psql_in -d "${bench_db}" -q <<SQL
CREATE TEMP TABLE src AS SELECT * FROM listings;
-- search_tsv — GENERATED: не вставляємо, Postgres рахує сам.
-- id копії = id оригіналу + (g − 1) × 1e6: за ним ембединг копії знаходить свій оригінал.
INSERT INTO listings (id, title, description, price_uah, rooms, area_m2, floor, floors_total, district, address,
                      metro_station, metro_distance_m, lat, lng, pets_allowed, furnished, status, created_at, updated_at)
SELECT s.id + (g - 1) * 1000000, s.title, s.description,
       greatest(5000, s.price_uah + ((random() - 0.5) * 6000)::int),
       s.rooms, s.area_m2, s.floor, s.floors_total, s.district, s.address, s.metro_station,
       CASE WHEN s.metro_distance_m IS NULL THEN NULL ELSE greatest(50, s.metro_distance_m + ((random() - 0.5) * 400)::int) END,
       s.lat, s.lng, s.pets_allowed, s.furnished, s.status, now(), now()
FROM src s CROSS JOIN generate_series(2, ${mult}) g;

-- Ембединг копії = ембединг оригіналу + шум 0.01 (той самий текст → той самий опис, але різні точки для HNSW).
INSERT INTO listing_embeddings (listing_id, embedding, embedding_model, content_hash, created_at, updated_at)
SELECT l.id,
       (SELECT array_agg(x + (random() - 0.5) * 0.01 ORDER BY ord) FROM unnest(e.embedding::real[]) WITH ORDINALITY u(x, ord))::vector,
       e.embedding_model, e.content_hash, now(), now()
FROM listings l
JOIN listing_embeddings e ON e.listing_id = l.id % 1000000
WHERE l.id >= 1000000;

-- «Було»: індекс за виразом, який обслуговував стару FTS-гілку (міграція Дня 24 його прибрала).
CREATE INDEX listings_fts_idx ON listings USING gin (to_tsvector('simple', title || ' ' || description));
VACUUM ANALYZE listings;
VACUUM ANALYZE listing_embeddings;
SQL
echo "[bench] data ready in $(( $(date +%s) - start )) s"

docker compose -f "$repo/compose.yaml" exec -T pgsql sh -c "psql -q -U \"\$POSTGRES_USER\" -d ${bench_db}" < "$repo/scripts/sql/search-bench.sql"

if [ "${KEEP:-0}" != "1" ]; then
    psql_in -d postgres -qc "\"DROP DATABASE ${bench_db} WITH (FORCE)\""
    echo "[bench] ${bench_db} dropped (KEEP=1 to keep it for manual EXPLAIN)"
fi
