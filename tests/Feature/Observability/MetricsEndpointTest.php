<?php

declare(strict_types=1);

use App\Modules\AI\Contracts\TokenBudget;
use App\Modules\AI\Enums\AiPurpose;
use App\Modules\AI\Exceptions\EmbeddingFailedException;
use App\Modules\AI\Resilience\HotPathGuard;
use App\Modules\Search\Enums\SearchCache;
use App\Modules\Search\Services\SearchCacheStats;
use App\Shared\Observability\Metric;
use App\Shared\Observability\MetricsCollector;

/** Платна модель генерації: інакше вартість = $0 і метрика $ нічого не перевіряє. */
function usePaidGenerationModel(): void
{
    config([
        'dwellio.ai.generation.driver' => 'laravel-ai',
        'dwellio.ai.generation.provider' => 'anthropic',
        'dwellio.ai.generation.model' => 'claude-sonnet-5-5',
        'dwellio.ai.budget.daily_usd' => 1.0,
        'dwellio.ai.budget.monthly_usd' => 10.0,
    ]);
    app()->forgetInstance(TokenBudget::class);
}

it('exposes metrics in the Prometheus text format', function (): void {
    $response = $this->get('/metrics')
        ->assertOk()
        ->assertHeader('Content-Type', 'text/plain; version=0.0.4; charset=utf-8')
        ->assertHeader('Cache-Control', 'no-store, private');

    expect($response->getContent())
        ->toContain('# TYPE dwellio_ai_spend_usd gauge')
        ->toContain('dwellio_metrics_collector_up{collector="ai"} 1')
        ->toContain('dwellio_metrics_collector_up{collector="search"} 1')
        ->toContain('dwellio_build_info{version="');
});

it('reports today\'s AI spend against the daily cap from the budget counters', function (): void {
    usePaidGenerationModel();
    // 0 in + 1 000 out × $10 / 1M = $0.01.
    app(TokenBudget::class)->record(AiPurpose::Generation, 0, 1000);

    $body = (string) $this->get('/metrics')->getContent();

    expect($body)
        ->toContain('dwellio_ai_spend_usd{window="day"} 0.01')
        ->toContain('dwellio_ai_spend_usd{window="month"} 0.01')
        ->toContain('dwellio_ai_spend_limit_usd{window="day"} 1')
        ->toContain('dwellio_ai_tokens_today{purpose="generation",direction="output"} 1000')
        ->toContain('dwellio_ai_calls_today{purpose="generation"} 1')
        ->toContain('dwellio_ai_token_limit_daily{purpose="generation"} ');
});

it('reports search cache hits and misses for today', function (): void {
    $stats = app(SearchCacheStats::class);
    $stats->record(SearchCache::ParsedQuery, hit: true);
    $stats->record(SearchCache::ParsedQuery, hit: true);
    $stats->record(SearchCache::ParsedQuery, hit: false);

    expect((string) $this->get('/metrics')->getContent())
        ->toContain('dwellio_search_cache_lookups_today{cache="parsed_query",result="hit"} 2')
        ->toContain('dwellio_search_cache_lookups_today{cache="parsed_query",result="miss"} 1')
        ->toContain('dwellio_search_cache_lookups_today{cache="query_embedding",result="hit"} 0');
});

it('reports circuit breaker state and hot-path rejections of search AI calls', function (): void {
    config(['dwellio.ai.hot_path.circuit_breaker.failure_threshold' => 1]);
    app()->forgetInstance(HotPathGuard::class);
    $reject = static fn (string $m): EmbeddingFailedException => new EmbeddingFailedException($m);

    foreach (range(1, 2) as $_) {
        try {
            app(HotPathGuard::class)->call('query_embedding', 3, static fn () => throw new EmbeddingFailedException('down'), $reject);
        } catch (EmbeddingFailedException) {
        }
    }

    expect((string) $this->get('/metrics')->getContent())
        ->toContain('# TYPE dwellio_ai_hot_path_rejections_total counter')
        ->toContain('dwellio_ai_circuit_state{target="query_embedding",state="open"} 1')
        ->toContain('dwellio_ai_circuit_state{target="query_parsing",state="closed"} 1')
        ->toContain('dwellio_ai_hot_path_rejections_total{target="query_embedding",reason="circuit_open"} 1')
        ->toContain('dwellio_ai_hot_path_rejections_total{target="query_parsing",reason="bulkhead_full"} 0');
});

it('keeps serving other metrics when one collector fails', function (): void {
    $broken = new class implements MetricsCollector
    {
        public function name(): string
        {
            return 'broken';
        }

        public function collect(): array
        {
            throw new RuntimeException('Redis is down');
        }
    };
    app()->instance('test.broken-collector', $broken);
    app()->tag(['test.broken-collector'], MetricsCollector::TAG);

    $body = (string) $this->get('/metrics')->assertOk()->getContent();

    expect($body)
        ->toContain('dwellio_metrics_collector_up{collector="broken"} 0')
        ->toContain('dwellio_metrics_collector_up{collector="ai"} 1')
        ->toContain('dwellio_ai_spend_usd{window="day"}');
});

it('marks the AI collector as down when its Redis counters are unreachable', function (): void {
    $failing = Mockery::mock(TokenBudget::class);
    $failing->shouldReceive('spend')->andThrow(new RuntimeException('Connection refused'));
    app()->instance(TokenBudget::class, $failing);

    expect((string) $this->get('/metrics')->assertOk()->getContent())
        ->toContain('dwellio_metrics_collector_up{collector="ai"} 0')
        ->not->toContain('dwellio_ai_spend_usd');
});

it('is stateless: no session cookie and no rate limit headers', function (): void {
    $response = $this->get('/metrics')->assertOk();

    expect($response->headers->getCookies())->toBeEmpty()
        ->and($response->headers->has('X-RateLimit-Limit'))->toBeFalse();
});

it('uses only metric names Prometheus accepts', function (): void {
    expect(fn (): Metric => Metric::gauge('dwellio-bad name', 'x', []))->toThrow(InvalidArgumentException::class);
});
