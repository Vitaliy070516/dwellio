-- Бенчмарк гілок пошуку (День 24): «було» (to_tsvector() на кожен рядок, word_similarity() >= x) проти
-- «стало» (збережена колонка search_tsv + GIN, оператор <% + SET LOCAL порогу). Запускає scripts/search-bench.sh
-- в одноразовій базі dwellio_bench (рядки — копії dev-бази × :mult, ембединги — з шумом).
\set ON_ERROR_STOP on
\pset footer off

-- Медіана Execution Time за n прогонів EXPLAIN ANALYZE + індекси, які план реально використав.
-- random_page_cost — явно для кожного варіанта: «було» = дефолт Postgres (4), «стало» = 1.1 (SSD, День 24).
CREATE OR REPLACE FUNCTION pg_temp.bench(sql text, n int, trgm_threshold real DEFAULT NULL, rpc real DEFAULT 4)
RETURNS TABLE (median_ms numeric, p_max_ms numeric, indexes text, rows_out bigint) LANGUAGE plpgsql AS $$
DECLARE
    plan jsonb;
    times numeric[] := '{}';
BEGIN
    IF trgm_threshold IS NOT NULL THEN
        PERFORM set_config('pg_trgm.word_similarity_threshold', trgm_threshold::text, true);
    END IF;
    PERFORM set_config('random_page_cost', rpc::text, true);
    FOR i IN 1..n LOOP
        EXECUTE 'EXPLAIN (ANALYZE, FORMAT JSON) ' || sql INTO plan;
        times := times || (plan->0->>'Execution Time')::numeric;
    END LOOP;
    median_ms := (SELECT round(percentile_cont(0.5) WITHIN GROUP (ORDER BY t)::numeric, 2) FROM unnest(times) t);
    p_max_ms := (SELECT round(max(t), 2) FROM unnest(times) t);
    indexes := (SELECT coalesce(string_agg(DISTINCT x #>> '{}', ', '), 'Seq Scan')
                FROM jsonb_path_query(plan, 'strict $.**."Index Name"') x);
    rows_out := (plan->0->'Plan'->>'Actual Rows')::numeric::bigint;
    RETURN NEXT;
END $$;

\echo
SELECT count(*) AS listings, (SELECT count(*) FROM listing_embeddings) AS embeddings FROM listings;

-- Запити — семантичні залишки з golden set різної «широти»: OR-запит із загальних слів збігається з більшістю рядків.
CREATE TEMP TABLE q (label text, txt text, tsq text);
INSERT INTO q VALUES
    ('вузький', 'панорамні вікна', 'панорамні | вікна'),
    ('середній', 'з котом балкон', 'котом | балкон'),
    ('широкий', 'тиха квартира біля метро', 'тиха | квартира | біля | метро');

-- Вектор запиту — ембединг першої квартири (справжній bge-m3 з dev-бази).
\o /dev/null
SELECT set_config('bench.qvec', (SELECT embedding::text FROM listing_embeddings ORDER BY id LIMIT 1), false);
\o

CREATE OR REPLACE FUNCTION pg_temp.hybrid(txt text, tsq text, new_sql boolean) RETURNS text LANGUAGE sql AS $f$
SELECT format($s$
WITH vec AS (
    SELECT id, ROW_NUMBER() OVER (ORDER BY dist, id) AS rnk FROM (
        SELECT listings.id, le.embedding <=> %1$L::vector AS dist
        FROM listing_embeddings le JOIN listings ON listings.id = le.listing_id
        WHERE le.embedding_model = 'bge-m3' AND listings.deleted_at IS NULL AND listings.status = 'active'
        ORDER BY dist, listings.id LIMIT 50) t),
fts AS (
    SELECT id, ROW_NUMBER() OVER (ORDER BY score DESC, id) AS rnk FROM (
        SELECT listings.id, ts_rank_cd(%4$s, q.tsq) AS score
        FROM listings, to_tsquery('simple', %2$L) AS q(tsq)
        WHERE listings.deleted_at IS NULL AND listings.status = 'active' AND %4$s @@ q.tsq
        ORDER BY score DESC, listings.id LIMIT 50) t),
trgm AS (
    SELECT id, ROW_NUMBER() OVER (ORDER BY score DESC, id) AS rnk FROM (
        SELECT listings.id, word_similarity(%3$L, (listings.title || ' ' || listings.description)) AS score
        FROM listings
        WHERE listings.deleted_at IS NULL AND listings.status = 'active' AND %5$s
        ORDER BY score DESC, listings.id LIMIT 50) t)
SELECT id, SUM(1.0 / (60 + rnk)) AS score FROM (
    SELECT id, rnk FROM vec UNION ALL SELECT id, rnk FROM fts UNION ALL SELECT id, rnk FROM trgm) r
GROUP BY id ORDER BY score DESC, id LIMIT 20$s$,
    current_setting('bench.qvec'), tsq, txt,
    CASE WHEN new_sql THEN 'listings.search_tsv' ELSE $e$to_tsvector('simple', listings.title || ' ' || listings.description)$e$ END,
    CASE WHEN new_sql THEN format($e$%L <%% (listings.title || ' ' || listings.description)$e$, txt)
         ELSE format($e$word_similarity(%L, listings.title || ' ' || listings.description) >= 0.3$e$, txt) END)
$f$;

CREATE TEMP TABLE results (label text, branch text, variant text, median_ms numeric, max_ms numeric, indexes text, rows_out bigint);

DO $$
DECLARE
    r record;
    doc constant text := $d$(listings.title || ' ' || listings.description)$d$;
    filt constant text := $f$listings.deleted_at IS NULL AND listings.status = 'active'$f$;
    n constant int := 7;
BEGIN
    FOR r IN SELECT * FROM q LOOP
        INSERT INTO results SELECT r.label, 'fts', 'було: to_tsvector() на рядок', b.* FROM pg_temp.bench(format(
            $s$SELECT listings.id, ts_rank_cd(to_tsvector('simple', %1$s), q.tsq) AS score
               FROM listings, to_tsquery('simple', %2$L) AS q(tsq)
               WHERE %3$s AND to_tsvector('simple', %1$s) @@ q.tsq ORDER BY score DESC, listings.id LIMIT 50$s$,
            doc, r.tsq, filt), n) b;

        INSERT INTO results SELECT r.label, 'fts', 'стало: search_tsv', b.* FROM pg_temp.bench(format(
            $s$SELECT listings.id, ts_rank_cd(listings.search_tsv, q.tsq) AS score
               FROM listings, to_tsquery('simple', %1$L) AS q(tsq)
               WHERE %2$s AND listings.search_tsv @@ q.tsq ORDER BY score DESC, listings.id LIMIT 50$s$,
            r.tsq, filt), n) b;

        INSERT INTO results SELECT r.label, 'trigram', 'було: word_similarity() >= 0.3', b.* FROM pg_temp.bench(format(
            $s$SELECT listings.id, word_similarity(%1$L, %2$s) AS score FROM listings
               WHERE %3$s AND word_similarity(%1$L, %2$s) >= 0.3 ORDER BY score DESC, listings.id LIMIT 50$s$,
            r.txt, doc, filt), n) b;

        INSERT INTO results SELECT r.label, 'trigram', 'стало: <% + SET LOCAL 0.3', b.* FROM pg_temp.bench(format(
            $s$SELECT listings.id, word_similarity(%1$L, %2$s) AS score FROM listings
               WHERE %3$s AND %1$L <%% %2$s ORDER BY score DESC, listings.id LIMIT 50$s$,
            r.txt, doc, filt), n, 0.3) b;

        INSERT INTO results SELECT r.label, 'trigram', 'стало: <% + random_page_cost 1.1', b.* FROM pg_temp.bench(format(
            $s$SELECT listings.id, word_similarity(%1$L, %2$s) AS score FROM listings
               WHERE %3$s AND %1$L <%% %2$s ORDER BY score DESC, listings.id LIMIT 50$s$,
            r.txt, doc, filt), n, 0.3, 1.1) b;

        -- Увесь гібридний запит (вектор + FTS + trigram + RRF), як його будує SearchListings.
        INSERT INTO results SELECT r.label, 'hybrid', 'було', b.* FROM pg_temp.bench(pg_temp.hybrid(r.txt, r.tsq, false), n) b;
        INSERT INTO results SELECT r.label, 'hybrid', 'стало', b.* FROM pg_temp.bench(pg_temp.hybrid(r.txt, r.tsq, true), n, 0.3, 1.1) b;
    END LOOP;
END $$;

\echo
\echo '| Запит | Гілка | Варіант | медіана, мс | max, мс | індекс у плані | рядків |'
\echo '|---|---|---|---|---|---|---|'
\pset format unaligned
\pset tuples_only on
\pset fieldsep ' | '
SELECT '| ' || label, branch, variant, median_ms, max_ms, indexes, rows_out || ' |' FROM results ORDER BY label DESC, branch, variant;
