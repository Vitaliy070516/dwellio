<?php

declare(strict_types=1);

namespace App\Modules\Search\Metrics;

use App\Modules\Search\Services\SearchCacheStats;
use App\Shared\Observability\Metric;
use App\Shared\Observability\MetricsCollector;
use App\Shared\Observability\Sample;

/**
 * Влучання й промахи кешів пошуку за поточну добу (UTC) — ті самі лічильники, що й `search:cache-stats`.
 * Hit rate рахує Grafana: hits / (hits + misses). Віддаємо сирі числа, а не готовий відсоток:
 * з частки не можна правильно агрегувати (середнє відсотків ≠ відсоток суми).
 */
final readonly class SearchCacheMetrics implements MetricsCollector
{
    public function __construct(private SearchCacheStats $stats) {}

    public function name(): string
    {
        return 'search';
    }

    public function collect(): array
    {
        $samples = [];

        foreach ($this->stats->forDate() as $rate) {
            $samples[] = new Sample($rate->hits, ['cache' => $rate->cache->value, 'result' => 'hit']);
            $samples[] = new Sample($rate->misses, ['cache' => $rate->cache->value, 'result' => 'miss']);
        }

        return [
            Metric::gauge('dwellio_search_cache_lookups_today', 'Search cache lookups since UTC midnight by cache and result.', $samples),
        ];
    }
}
