-- Відбиток бази для бекапу (scripts/backup.sh) і для перевірки відновлення (scripts/restore-drill.sh).
-- Обидва скрипти виконують той самий запит, тож порівняння — звичайне порівняння двох JSON.
--
-- Рядки рахуємо точно (count(*)), а не з pg_stat (n_live_tup — оцінка, після restore вона 0 до ANALYZE).
-- У backup.sh запит іде в тій самій транзакції, снапшот якої отримує pg_dump (--snapshot), тому
-- числа відповідають саме вмісту дампу, навіть якщо в цей час воркер дописує ембединги.
SELECT json_build_object(
    'server_version_num', current_setting('server_version_num')::int,
    'tables', (
        SELECT json_object_agg(
            t.relname,
            (xpath('/row/c/text()', query_to_xml(format('SELECT count(*) AS c FROM %I.%I', t.schemaname, t.relname), false, true, '')))[1]::text::bigint
            ORDER BY t.relname
        )
        FROM pg_stat_user_tables t
        WHERE t.schemaname = 'public'
    ),
    'extensions', (SELECT json_object_agg(extname, extversion ORDER BY extname) FROM pg_extension),
    -- HNSW і GIN не перевіряються count(*): якщо індекс не відновився, пошук стане повільним, а не зламаним.
    'indexes', (SELECT json_agg(indexname ORDER BY indexname) FROM pg_indexes WHERE schemaname = 'public')
);
