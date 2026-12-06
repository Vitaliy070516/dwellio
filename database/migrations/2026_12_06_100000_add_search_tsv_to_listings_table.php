<?php

declare(strict_types=1);

use Illuminate\Database\Migrations\Migration;
use Illuminate\Support\Facades\DB;

/**
 * День 24 (k6, docs/load-testing.md 6.2): FTS-гілка рахувала `to_tsvector()` для КОЖНОГО рядка на кожен
 * пошук — 29 мс CPU бази з 65. Збережена згенерована колонка рахується один раз при INSERT/UPDATE.
 *
 * Чому GENERATED ... STORED, а не тригер: Postgres сам тримає її в синхроні з title/description, застосунок
 * не може «забути» оновити. Ціна — ADD COLUMN ... STORED переписує таблицю під ACCESS EXCLUSIVE:
 * на 300 рядках це мілісекунди; на мільйонах — звичайна колонка + тригер + бекфіл пакетами (expand/contract).
 */
return new class extends Migration
{
    public function up(): void
    {
        DB::statement(
            "ALTER TABLE listings ADD COLUMN search_tsv tsvector
                GENERATED ALWAYS AS (to_tsvector('simple', title || ' ' || description)) STORED"
        );
        DB::statement('CREATE INDEX listings_search_tsv_idx ON listings USING gin (search_tsv)');
        // Індекс за виразом більше нічого не обслуговує: запит пошуку читає колонку.
        DB::statement('DROP INDEX IF EXISTS listings_fts_idx');
    }

    public function down(): void
    {
        DB::statement(
            "CREATE INDEX IF NOT EXISTS listings_fts_idx ON listings USING gin (to_tsvector('simple', title || ' ' || description))"
        );
        DB::statement('DROP INDEX IF EXISTS listings_search_tsv_idx');
        DB::statement('ALTER TABLE listings DROP COLUMN IF EXISTS search_tsv');
    }
};
