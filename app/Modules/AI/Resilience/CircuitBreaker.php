<?php

declare(strict_types=1);

namespace App\Modules\AI\Resilience;

use App\Modules\AI\Enums\CircuitState;
use Illuminate\Cache\RedisStore;
use Illuminate\Cache\Repository as CacheRepository;
use Illuminate\Contracts\Cache\Repository;
use Illuminate\Redis\Connections\PhpRedisConnection;
use UnexpectedValueException;

/**
 * Circuit breaker зі станом у Redis «стану» (спільний для всіх подів і php-fpm-процесів:
 * пам'ять процесу між запитами php-fpm не живе, а под не знає про збої сусіда).
 *
 * Ключі (на кожне ім'я, напр. `query_parsing`):
 * - failures — збої поспіль за вікно (Lua INCR + EXPIRE атомарно, TTL = вікно; успіх скидає);
 * - open     — «не викликати», TTL = пауза; поки є — відмова без мережі;
 * - tripped  — запобіжник спрацьовував і ще не довів, що провайдер ожив (довгий TTL);
 * - probe    — замок пробного виклику half-open: пробує лише ОДИН запит, решта відмовляють.
 *
 * Ціна в нормі (closed): 1 MGET до виклику + 1 DEL після. На тлі мережевого виклику AI (сотні мс) — шум.
 */
final readonly class CircuitBreaker
{
    private const string COUNT_FAILURE_LUA = <<<'LUA'
        local n = redis.call('INCR', KEYS[1])
        if redis.call('TTL', KEYS[1]) == -1 then
            redis.call('EXPIRE', KEYS[1], ARGV[1])
        end
        return n
        LUA;

    public function __construct(
        private Repository $cache,
        private int $failureThreshold,
        private int $windowSeconds,
        private int $openSeconds,
    ) {}

    /**
     * Чи можна викликати провайдера. Повертає стан, у якому дозволено виклик (Closed або HalfOpen —
     * тоді цей виклик і є пробою), або null — відмова.
     */
    public function acquire(string $name, int $probeTtlSeconds): ?CircuitState
    {
        $state = $this->state($name);

        return match ($state) {
            CircuitState::Closed => CircuitState::Closed,
            CircuitState::Open => null,
            // add = SET NX: пробу отримує рівно один запит; TTL звільняє замок, якщо процес помер посеред виклику.
            CircuitState::HalfOpen => $this->cache->add($this->key($name, 'probe'), 1, max(1, $probeTtlSeconds))
                ? CircuitState::HalfOpen
                : null,
        };
    }

    public function state(string $name): CircuitState
    {
        $values = $this->cache->many([$this->key($name, 'open'), $this->key($name, 'tripped')]);

        return match (true) {
            ($values[$this->key($name, 'open')] ?? null) !== null => CircuitState::Open,
            ($values[$this->key($name, 'tripped')] ?? null) !== null => CircuitState::HalfOpen,
            default => CircuitState::Closed,
        };
    }

    public function recordSuccess(string $name, CircuitState $acquiredIn): void
    {
        $this->cache->forget($this->key($name, 'failures'));

        if ($acquiredIn === CircuitState::HalfOpen) {
            // Проба вдалася: провайдер ожив — повністю закриваємо.
            $this->cache->forget($this->key($name, 'tripped'));
            $this->cache->forget($this->key($name, 'probe'));
        }
    }

    public function recordFailure(string $name, CircuitState $acquiredIn): void
    {
        if ($acquiredIn === CircuitState::HalfOpen) {
            // Проба впала: знову пауза, без очікування нових N збоїв.
            $this->open($name);
            $this->cache->forget($this->key($name, 'probe'));

            return;
        }

        $key = $this->key($name, 'failures');
        $failures = $this->countFailure($key);

        if ($failures >= $this->failureThreshold) {
            $this->open($name);
            $this->cache->forget($key);
        }
    }

    /** Проба не відбулась (напр., bulkhead повний): звільнити замок без вироку провайдеру. */
    public function releaseProbe(string $name): void
    {
        $this->cache->forget($this->key($name, 'probe'));
    }

    /**
     * +1 збій у фіксованому вікні: TTL ставиться при першому збої, INCR його не продовжує.
     *
     * У Redis — одним Lua-скриптом (атомарно): `add` + `INCR` двома командами могли б лишити ключ без TTL,
     * якщо між ними ключ встигне зникнути, — тоді серія збоїв не забувалась би до першого успіху (known issue
     * Дня 25). Скрипт ще й лікує такий ключ: TTL = -1 → ставимо вікно. Інші сховища (array у тестах) — у
     * межах одного процесу, гонки там немає.
     */
    private function countFailure(string $key): int
    {
        $store = $this->cache instanceof CacheRepository ? $this->cache->getStore() : null;
        $connection = $store instanceof RedisStore ? $store->connection() : null;

        if ($store instanceof RedisStore && $connection instanceof PhpRedisConnection) {
            // Ключ — як у RedisStore::lock(): префікс сховища тут, префікс з'єднання phpredis додає сам.
            $failures = $connection->eval(self::COUNT_FAILURE_LUA, 1, $store->getPrefix().$key, $this->windowSeconds);

            if (! is_int($failures)) {
                throw new UnexpectedValueException(sprintf('Circuit breaker counter: Lua INCR returned %s, int expected.', get_debug_type($failures)));
            }

            return $failures;
        }

        // Не Redis (array у тестах) або клієнт Predis (у проєкті — phpredis): дві команди замість скрипта.
        $this->cache->add($key, 0, $this->windowSeconds);
        $failures = $this->cache->increment($key);

        return is_int($failures) ? $failures : 0;
    }

    private function open(string $name): void
    {
        $this->cache->put($this->key($name, 'open'), 1, $this->openSeconds);
        // «Ще не довів, що ожив»: без трафіку за 10 пауз забуваємо — наступний виклик піде як у нормі.
        $this->cache->put($this->key($name, 'tripped'), 1, $this->openSeconds * 10);
    }

    private function key(string $name, string $part): string
    {
        return sprintf('ai:circuit:%s:%s', $name, $part);
    }
}
