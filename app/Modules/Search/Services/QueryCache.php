<?php

declare(strict_types=1);

namespace App\Modules\Search\Services;

use App\Modules\Search\Enums\SearchCache;
use Illuminate\Contracts\Cache\Repository;
use Illuminate\Support\Facades\Cache;
use Illuminate\Support\Facades\Log;
use Throwable;

/**
 * Кеш розбору й вектора пошукового запиту (День 24, k6: розділ 6.1 docs/load-testing.md).
 *
 * - Окреме сховище (`dwellio.search.cache_store` → Redis з allkeys-lru): кардинальність ключів задає
 *   користувач, тож переповнення має витісняти старі запити, а не ламати лічильники бюджету й rate limit.
 * - Вектор — упаковані float32 (`pack('g*')`): 4 КБ замість 32.9 КБ серіалізованого масиву PHP.
 *   Точність не губиться: pgvector `vector` і так зберігає float4.
 * - Fail-open: кеш — оптимізація, а не залежність. Недоступний / переповнений Redis кешу = промах
 *   (дорожче, але працює), а не 500.
 */
final readonly class QueryCache
{
    private const int FLOAT32_BYTES = 4;

    /** @return list<float>|null */
    public function vector(string $key): ?array
    {
        $packed = $this->get($key, SearchCache::QueryEmbedding);
        if (! is_string($packed) || $packed === '' || strlen($packed) % self::FLOAT32_BYTES !== 0) {
            return null;
        }

        $values = unpack('g*', $packed);
        if (! is_array($values)) {
            return null;
        }

        $vector = [];
        foreach ($values as $value) {
            $vector[] = is_float($value) ? $value : 0.0;
        }

        return $vector;
    }

    /** @param  list<float>  $vector */
    public function putVector(string $key, array $vector, int $ttlSeconds): void
    {
        $this->put($key, pack('g*', ...$vector), $ttlSeconds);
    }

    /** @return array<mixed>|null */
    public function parsed(string $key): ?array
    {
        $value = $this->get($key, SearchCache::ParsedQuery);

        return is_array($value) ? $value : null;
    }

    /** @param  array<mixed>  $parsed */
    public function putParsed(string $key, array $parsed, int $ttlSeconds): void
    {
        $this->put($key, $parsed, $ttlSeconds);
    }

    private function get(string $key, SearchCache $cache): mixed
    {
        try {
            return $this->store()->get($key);
        } catch (Throwable $e) {
            Log::warning('Search cache read failed, treating as a miss.', ['cache' => $cache->value, 'error' => $e->getMessage()]);

            return null;
        }
    }

    private function put(string $key, mixed $value, int $ttlSeconds): void
    {
        try {
            $this->store()->put($key, $value, $ttlSeconds);
        } catch (Throwable $e) {
            Log::warning('Search cache write failed, result is served uncached.', ['error' => $e->getMessage()]);
        }
    }

    private function store(): Repository
    {
        $store = config('dwellio.search.cache_store');

        return Cache::store(is_string($store) && $store !== '' ? $store : null);
    }
}
