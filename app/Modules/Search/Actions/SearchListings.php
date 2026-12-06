<?php

declare(strict_types=1);

namespace App\Modules\Search\Actions;

use App\Modules\AI\Contracts\QueryEmbeddingClient;
use App\Modules\AI\DTO\Embedding;
use App\Modules\AI\Exceptions\EmbeddingFailedException;
use App\Modules\AI\Exceptions\InvalidEmbeddingException;
use App\Modules\AI\Exceptions\TokenBudgetExceededException;
use App\Modules\Listings\Models\Listing;
use App\Modules\Search\DTO\ListingMatch;
use App\Modules\Search\DTO\ParsedQuery;
use App\Modules\Search\DTO\SearchFilters;
use App\Modules\Search\DTO\SearchResult;
use App\Modules\Search\Enums\DegradationReason;
use App\Modules\Search\Enums\MatchSource;
use App\Modules\Search\Enums\SearchCache;
use App\Modules\Search\Enums\SearchMode;
use App\Modules\Search\Services\QueryCache;
use App\Modules\Search\Services\SearchCacheStats;
use App\Modules\Search\Support\ListingFilterSql;
use App\Modules\Search\Support\QueryNormalizer;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Log;
use stdClass;

/**
 * Hybrid search: три незалежні ранжування (вектор, FTS, trigram) зливаються Reciprocal Rank Fusion,
 * а жорсткі фільтри діють у кожній гілці ДО ранжування.
 *
 * Чому RRF, а не сума скорів: косинусна відстань, ts_rank і similarity мають різні шкали,
 * їх не можна додавати. RRF використовує лише позиції: score = Σ 1 / (k + rank).
 *
 * Деградація замість помилки: немає LLM → запит іде як текст; немає ембедингів → FTS + trigram;
 * немає тексту → чисті SQL-фільтри.
 */
final readonly class SearchListings
{
    public function __construct(
        private ParseSearchQuery $parser,
        private QueryEmbeddingClient $embeddings,
        private SearchCacheStats $stats,
        private QueryCache $cache,
    ) {}

    public function handle(string $query, SearchFilters $explicit = new SearchFilters, ?int $limit = null): SearchResult
    {
        $limit = max(1, min($limit ?? config()->integer('dwellio.search.per_page'), 50));

        $parsed = $this->parser->handle($query);
        $parsed = $parsed->withFilters($parsed->filters->overriddenBy($explicit));

        $vectorOrFailure = $parsed->semanticText === '' ? null : $this->queryVector($parsed->semanticText);
        $vector = is_array($vectorOrFailure) ? $vectorOrFailure : null;
        $embeddingFailure = $vectorOrFailure instanceof DegradationReason ? $vectorOrFailure : null;
        $tsQuery = self::tsQuery($parsed->semanticText);

        if ($parsed->semanticText === '' || ($vector === null && $tsQuery === null)) {
            return new SearchResult(
                $this->filtersOnly($parsed->filters, $parsed->nearMetroM, $limit),
                SearchMode::FiltersOnly,
                $parsed,
                embeddingFailure: $embeddingFailure,
            );
        }

        $matches = $this->ranked($parsed, $vector, $tsQuery, $limit);

        return new SearchResult(
            $this->hydrate(array_keys($matches)),
            $vector === null ? SearchMode::TextOnly : SearchMode::Hybrid,
            $parsed,
            $matches,
            $embeddingFailure,
        );
    }

    /**
     * Вектор запиту. Кешуємо в Redis кешу (FinOps: повторні запити не платять за токени),
     * ключ містить модель, бо вектори різних моделей непорівнянні; v2 — формат float32 (День 24).
     *
     * Клієнт — QueryEmbeddingClient: короткий таймаут, запобіжник і bulkhead. Його відмова приходить
     * як EmbeddingFailedException і деградує пошук так само, як падіння провайдера.
     *
     * @return list<float>|DegradationReason причина замість вектора = пошук деградує до тексту
     */
    private function queryVector(string $text): array|DegradationReason
    {
        $key = sprintf('search:qvec:v2:%s:%s', $this->embeddings->model(), QueryNormalizer::hash($text));

        $cached = $this->cache->vector($key);
        $this->stats->record(SearchCache::QueryEmbedding, hit: $cached !== null);
        if ($cached !== null) {
            return $cached;
        }

        try {
            $embedding = $this->embeddings->embed($text);
        } catch (EmbeddingFailedException|InvalidEmbeddingException|TokenBudgetExceededException $e) {
            Log::warning('Query embedding failed, falling back to text-only search.', ['error' => $e->getMessage()]);

            return match (true) {
                $e instanceof TokenBudgetExceededException => DegradationReason::BudgetExceeded,
                $e instanceof InvalidEmbeddingException => DegradationReason::InvalidOutput,
                default => DegradationReason::ProviderUnavailable,
            };
        }

        $this->cache->putVector($key, $embedding->vector, config()->integer('dwellio.search.query_embedding_ttl'));

        return $embedding->vector;
    }

    /**
     * Слова → OR-запит `to_tsquery`. Лишаємо тільки літери й цифри, тож інʼєкція в синтаксис tsquery неможлива.
     * Слова коротші за 3 символи (прийменники «з», «в») лише шумлять: словника стоп-слів у `simple` немає.
     */
    private static function tsQuery(string $text): ?string
    {
        preg_match_all('/[\p{L}\p{N}]{3,}/u', mb_strtolower($text), $matches);
        $words = array_values(array_unique($matches[0]));

        return $words === [] ? null : implode(' | ', $words);
    }

    /**
     * @param  list<float>|null  $vector
     * @return array<int, ListingMatch> id → пояснення збігу, у порядку RRF-скору
     */
    private function ranked(ParsedQuery $parsed, ?array $vector, ?string $tsQuery, int $limit): array
    {
        $candidates = config()->integer('dwellio.search.candidates');
        $rrfK = config()->integer('dwellio.search.rrf_k');
        [$where, $whereBindings] = ListingFilterSql::build($parsed->filters);

        // Вираз trigram збігається з виразом GIN-індексу listings_trgm_idx; FTS читає збережену колонку search_tsv.
        $doc = "(listings.title || ' ' || listings.description)";

        $ctes = [];
        $names = [];
        $bindings = [];

        if ($vector !== null) {
            $literal = (new Embedding($vector, $this->embeddings->model()))->toPgVector();
            $names['vec'] = MatchSource::Vector;
            $ctes[] = "vec AS (
                SELECT id, ROW_NUMBER() OVER (ORDER BY dist, id) AS rnk FROM (
                    SELECT listings.id, le.embedding <=> ?::vector AS dist
                    FROM listing_embeddings le JOIN listings ON listings.id = le.listing_id
                    WHERE le.embedding_model = ? AND {$where}
                    ORDER BY dist, listings.id LIMIT ?
                ) t
            )";
            $bindings = [...$bindings, $literal, $this->embeddings->model(), ...$whereBindings, $candidates];
        }

        if ($tsQuery !== null) {
            $names['fts'] = MatchSource::FullText;
            $names['trgm'] = MatchSource::Trigram;
            // search_tsv — збережена колонка з GIN (День 24): to_tsvector() не рахується на кожен рядок.
            $ctes[] = "fts AS (
                SELECT id, ROW_NUMBER() OVER (ORDER BY score DESC, id) AS rnk FROM (
                    SELECT listings.id, ts_rank_cd(listings.search_tsv, q.tsq) AS score
                    FROM listings, to_tsquery('simple', ?) AS q(tsq)
                    WHERE {$where} AND listings.search_tsv @@ q.tsq
                    ORDER BY score DESC, listings.id LIMIT ?
                ) t
            )";
            $bindings = [...$bindings, $tsQuery, ...$whereBindings, $candidates];

            // Trigram ловить відмінки й одруківки («котом» ~ «кіт»), де точний FTS мовчить.
            // Оператор `<%` (а не word_similarity() >= x) — щоб працював GIN-індекс gin_trgm_ops;
            // поріг задає SET LOCAL pg_trgm.word_similarity_threshold у транзакції нижче.
            $ctes[] = "trgm AS (
                SELECT id, ROW_NUMBER() OVER (ORDER BY score DESC, id) AS rnk FROM (
                    SELECT listings.id, word_similarity(?, {$doc}) AS score
                    FROM listings
                    WHERE {$where} AND ? <% {$doc}
                    ORDER BY score DESC, listings.id LIMIT ?
                ) t
            )";
            $bindings = [...$bindings, $parsed->semanticText, ...$whereBindings, $parsed->semanticText, $candidates];
        }

        // Назва гілки — значення enum-а, тобто константа з коду, а не ввід користувача: інтерполяція безпечна.
        $union = implode(' UNION ALL ', array_map(
            static fn (string $cte, MatchSource $source): string => "SELECT id, rnk, '{$source->value}' AS src FROM {$cte}",
            array_keys($names),
            $names,
        ));

        // М'який буст «біля метро»: лише переставляє кандидатів, яких уже знайшли гілки, і нічого не відсікає.
        [$boost, $boostBindings] = self::metroBoost($parsed->nearMetroM, 'listings.metro_distance_m');

        // json_object_agg збирає «гілка → позиція» в тому ж проході, що й RRF: пояснення збігу без другого запиту.
        $sql = 'WITH '.implode(', ', $ctes).",
            fused AS (
                SELECT id, SUM(1.0 / (? + rnk)) AS rrf, json_object_agg(src, rnk) AS ranks
                FROM ({$union}) ranked
                GROUP BY id
            )
            SELECT fused.id, fused.rrf + {$boost} / (? + 1) AS score, fused.ranks
            FROM fused JOIN listings ON listings.id = fused.id
            ORDER BY score DESC, fused.id
            LIMIT ?";
        $bindings = [...$bindings, $rrfK, ...$boostBindings, $rrfK, $limit];

        // SET LOCAL живе до кінця транзакції: поріг не «протікає» в інші запити того ж з'єднання (і крізь пулер
        // у режимі transaction). set_config(…, true) = SET LOCAL, але з біндінгом замість інтерполяції.
        $rows = DB::transaction(static function () use ($sql, $bindings, $tsQuery): array {
            if ($tsQuery !== null) {
                DB::select("SELECT set_config('pg_trgm.word_similarity_threshold', ?, true)", [
                    (string) config()->float('dwellio.search.trigram_threshold'),
                ]);
            }

            return DB::select($sql, $bindings);
        });

        $matches = [];
        foreach ($rows as $row) {
            if (! $row instanceof stdClass || ! is_numeric($row->id ?? null)) {
                continue;
            }

            $id = (int) $row->id;
            $matches[$id] = new ListingMatch(
                $id,
                is_numeric($row->score ?? null) ? (float) $row->score : 0.0,
                self::ranks($row->ranks ?? null),
            );
        }

        return $matches;
    }

    /**
     * SQL-вираз «близькість до метро» ∈ [0, weight]: weight до бажаної відстані, далі лінійно до 0 на подвійній.
     * Метро невідоме (NULL) → 0: не караємо, але й не піднімаємо. Немає вподобання → константа 0.
     *
     * @return array{0: string, 1: list<float|int>}
     */
    private static function metroBoost(?int $nearMetroM, string $column): array
    {
        $weight = config()->float('dwellio.search.metro_boost_weight');
        if ($nearMetroM === null || $nearMetroM <= 0 || $weight <= 0.0) {
            return ['0', []];
        }

        return [
            "? * COALESCE(LEAST(1.0, GREATEST(0.0, 2.0 - {$column}::float / ?)), 0)",
            [$weight, $nearMetroM],
        ];
    }

    /** @return array<value-of<MatchSource>, int> */
    private static function ranks(mixed $json): array
    {
        $decoded = is_string($json) ? json_decode($json, true) : null;
        $ranks = [];

        foreach (MatchSource::cases() as $source) {
            $rank = is_array($decoded) ? ($decoded[$source->value] ?? null) : null;
            if (is_numeric($rank)) {
                $ranks[$source->value] = (int) $rank;
            }
        }

        return $ranks;
    }

    /**
     * Немає тексту для ранжування: свіжі спершу, а з вподобанням «біля метро» — ближчі до метро спершу.
     *
     * @return list<Listing>
     */
    private function filtersOnly(SearchFilters $filters, ?int $nearMetroM, int $limit): array
    {
        [$where, $bindings] = ListingFilterSql::build($filters);
        [$boost, $boostBindings] = self::metroBoost($nearMetroM, 'listings.metro_distance_m');

        $order = $boostBindings === [] ? 'id DESC' : "{$boost} DESC, listings.metro_distance_m ASC NULLS LAST, id DESC";

        return $this->hydrate($this->ids(
            "SELECT id FROM listings WHERE {$where} ORDER BY {$order} LIMIT ?",
            [...$bindings, ...$boostBindings, $limit],
        ));
    }

    /**
     * @param  list<mixed>  $bindings
     * @return list<int>
     */
    private function ids(string $sql, array $bindings): array
    {
        $ids = [];
        foreach (DB::select($sql, $bindings) as $row) {
            if ($row instanceof stdClass && is_numeric($row->id ?? null)) {
                $ids[] = (int) $row->id;
            }
        }

        return $ids;
    }

    /**
     * Один запит замість N+1; порядок видачі береться з RRF, а не з БД.
     *
     * @param  list<int>  $ids
     * @return list<Listing>
     */
    private function hydrate(array $ids): array
    {
        if ($ids === []) {
            return [];
        }

        $byId = Listing::query()->whereIn('id', $ids)->get()->keyBy('id');

        $ordered = [];
        foreach ($ids as $id) {
            $listing = $byId->get($id);
            if ($listing instanceof Listing) {
                $ordered[] = $listing;
            }
        }

        return $ordered;
    }
}
