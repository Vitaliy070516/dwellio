<?php

declare(strict_types=1);

use App\Modules\AI\Exceptions\EmbeddingFailedException;
use App\Modules\AI\Exceptions\StructuredOutputFailedException;
use App\Modules\AI\Resilience\HotPathGuard;
use App\Modules\Listings\Models\Listing;
use App\Modules\Search\Actions\SearchListings;
use App\Modules\Search\DTO\SearchFilters;
use App\Modules\Search\Enums\DegradationReason;
use App\Modules\Search\Enums\SearchMode;
use App\Modules\Search\Services\QueryCache;
use Illuminate\Cache\ArrayStore;
use Illuminate\Support\Facades\Cache;

/*
 * День 24: гарячий шлях пошуку (запобіжник, bulkhead, кеш у float32 з fail-open),
 * м'який буст «біля метро» і trigram-гілка через оператор `<%`.
 */

/** @return list<int> */
function hotPathIds(string $query, SearchFilters $explicit = new SearchFilters): array
{
    return array_map(static fn (Listing $l): int => $l->id, app(SearchListings::class)->handle($query, $explicit)->listings);
}

it('stops calling the embedding provider once the circuit is open and serves text-only results instantly', function (): void {
    config(['dwellio.ai.hot_path.circuit_breaker.failure_threshold' => 2]);
    app()->forgetInstance(HotPathGuard::class);
    $match = indexed(['title' => 'Тиха квартира', 'description' => 'Тихий двір біля парку']);

    foreach (['тихий двір', 'тихий парк'] as $query) {
        fakeEmbeddingClient()->failNextWith(new EmbeddingFailedException('timeout'));
        app(SearchListings::class)->handle($query);
    }

    $before = count(fakeEmbeddingClient()->embeddedTexts());
    $result = app(SearchListings::class)->handle('тиха квартира');

    expect(count(fakeEmbeddingClient()->embeddedTexts()))->toBe($before)
        ->and($result->mode)->toBe(SearchMode::TextOnly)
        ->and($result->embeddingFailure)->toBe(DegradationReason::ProviderUnavailable)
        ->and($result->listings[0]->id)->toBe($match->id);
});

it('stops calling the LLM parser once its circuit is open', function (): void {
    config(['dwellio.ai.hot_path.circuit_breaker.failure_threshold' => 1]);
    app()->forgetInstance(HotPathGuard::class);

    fakeLlm()->failNextWith(new StructuredOutputFailedException('timeout'));
    app(SearchListings::class)->handle('перший запит');
    $prompts = count(fakeLlm()->prompts());

    $result = app(SearchListings::class)->handle('другий запит');

    expect(count(fakeLlm()->prompts()))->toBe($prompts)
        ->and($result->query->parsedByLlm)->toBeFalse()
        ->and($result->query->failure)->toBe(DegradationReason::ProviderUnavailable);
});

it('caches the query vector as packed float32: about 4 KB instead of 33 KB', function (): void {
    indexed(['title' => 'Квартира', 'description' => 'тиха']);
    fakeLlm()->respondWith(['semantic_query' => 'тиха квартира']);

    app(SearchListings::class)->handle('тиха квартира');

    $store = Cache::store()->getStore();
    assert($store instanceof ArrayStore);
    $keys = array_values(array_filter(
        array_keys((new ReflectionProperty($store, 'storage'))->getValue($store)),
        static fn (string $key): bool => str_starts_with($key, 'search:qvec:v2:'),
    ));
    $packed = Cache::get($keys[0]);

    expect($keys)->toHaveCount(1)
        ->and($packed)->toBeString()
        ->and(strlen((string) $packed))->toBe(1024 * 4);
});

it('round-trips a vector through the cache with float32 precision', function (): void {
    $cache = app(QueryCache::class);
    $vector = [0.1, -0.25, 1.0, 0.333333333333];

    $cache->putVector('search:qvec:v2:test', $vector, 60);
    $restored = $cache->vector('search:qvec:v2:test');

    expect($restored)->toHaveCount(4);
    foreach ($vector as $i => $value) {
        // float4 у pgvector має ту саму точність: ~7 значущих цифр.
        expect(abs(($restored[$i] ?? 0.0) - $value))->toBeLessThan(1e-6);
    }
});

it('serves search even when the cache store is broken (fail-open)', function (): void {
    Cache::extend('exploding', static fn () => Cache::repository(new class extends ArrayStore
    {
        public function get($key): mixed
        {
            throw new RuntimeException('OOM command not allowed when used memory > maxmemory');
        }

        public function put($key, $value, $seconds): bool
        {
            throw new RuntimeException('OOM command not allowed when used memory > maxmemory');
        }
    }));
    config(['cache.stores.exploding' => ['driver' => 'exploding'], 'dwellio.search.cache_store' => 'exploding']);

    $match = indexed(['title' => 'Тиха', 'description' => 'Тихий двір']);
    fakeLlm()->respondWith(['semantic_query' => 'тихий двір']);

    $result = app(SearchListings::class)->handle('тихий двір');

    expect($result->mode)->toBe(SearchMode::Hybrid)
        ->and($result->listings[0]->id)->toBe($match->id);
});

it('boosts listings near the metro instead of dropping the ones further away', function (): void {
    $far = indexed(['title' => 'Тиха квартира', 'description' => 'Тиха квартира, тихий двір', 'metro_distance_m' => 2000]);
    $near = indexed(['title' => 'Тиха квартира', 'description' => 'Тиха квартира, тихий двір', 'metro_distance_m' => 300]);
    $almost = indexed(['title' => 'Тиха квартира', 'description' => 'Тиха квартира, тихий двір', 'metro_distance_m' => 550]);
    $unknown = indexed(['title' => 'Тиха квартира', 'description' => 'Тиха квартира, тихий двір', 'metro_distance_m' => null]);

    fakeLlm()->respondWith(['max_metro_distance_m' => 500, 'semantic_query' => 'тиха квартира']);
    fakeEmbeddingClient()->failNextWith(new EmbeddingFailedException('down'));

    $ids = hotPathIds('тиха квартира біля метро');

    // Known issue Дня 9: за жорсткого WHERE ≤ 500 м квартира за 550 м зникала з видачі.
    expect($ids)->toHaveCount(4)
        ->and($ids[0])->toBe($near->id)
        ->and($ids[1])->toBe($almost->id)
        ->and(array_slice($ids, 2))->toEqualCanonicalizing([$far->id, $unknown->id]);
});

it('keeps the explicit API metro filter hard', function (): void {
    $near = indexed(['title' => 'Квартира', 'description' => 'тиха', 'metro_distance_m' => 300]);
    indexed(['title' => 'Квартира', 'description' => 'тиха', 'metro_distance_m' => 550]);
    fakeLlm()->respondWith(['semantic_query' => 'тиха квартира']);

    expect(hotPathIds('тиха квартира', new SearchFilters(maxMetroDistanceM: 500)))->toBe([$near->id]);
});

it('orders a filters-only "near the metro" query by distance to the metro', function (): void {
    $far = indexed(['metro_distance_m' => 1500]);
    $near = indexed(['metro_distance_m' => 200]);
    $mid = indexed(['metro_distance_m' => 700]);
    $unknown = indexed(['metro_distance_m' => null]);

    fakeLlm()->respondWith(['max_metro_distance_m' => 500, 'semantic_query' => '']);
    $result = app(SearchListings::class)->handle('біля метро');

    expect($result->mode)->toBe(SearchMode::FiltersOnly)
        ->and(array_map(static fn (Listing $l): int => $l->id, $result->listings))->toBe([$near->id, $mid->id, $far->id, $unknown->id]);
});

it('matches typos through the trigram operator with the configured threshold', function (): void {
    $match = indexed(['title' => 'Квартира з балконом', 'description' => 'Можна з котом']);
    indexed(['title' => 'Інша', 'description' => 'Без тварин']);

    fakeLlm()->respondWith(['semantic_query' => 'балкон']);
    fakeEmbeddingClient()->failNextWith(new EmbeddingFailedException('down'));
    $result = app(SearchListings::class)->handle('балкон');

    // «балкон» ≠ «балконом» для FTS `simple`, тож знайти може лише trigram.
    expect($result->listings)->toHaveCount(1)
        ->and($result->listings[0]->id)->toBe($match->id)
        ->and($result->matchFor($result->listings[0])?->ranks)->toHaveKey('trigram')->not->toHaveKey('fts');
});

it('respects the trigram threshold from config', function (): void {
    indexed(['title' => 'Квартира з балконом', 'description' => 'Можна з котом']);
    config(['dwellio.search.trigram_threshold' => 0.99]);

    fakeLlm()->respondWith(['semantic_query' => 'балкон']);
    fakeEmbeddingClient()->failNextWith(new EmbeddingFailedException('down'));

    expect(app(SearchListings::class)->handle('балкон')->listings)->toBe([]);
});

it('keeps the stored tsvector column in sync with title and description', function (): void {
    $listing = indexed(['title' => 'Стара назва', 'description' => 'старий опис']);
    $listing->update(['description' => 'унікальнийпанорамний вид']);

    fakeLlm()->respondWith(['semantic_query' => 'унікальнийпанорамний']);
    fakeEmbeddingClient()->failNextWith(new EmbeddingFailedException('down'));
    $result = app(SearchListings::class)->handle('унікальнийпанорамний');

    expect($result->matchFor($result->listings[0] ?? $listing)?->ranks)->toHaveKey('fts')
        ->and($listing->fresh()?->toArray())->not->toHaveKey('search_tsv');
});
