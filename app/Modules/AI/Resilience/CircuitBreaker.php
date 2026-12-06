<?php

declare(strict_types=1);

namespace App\Modules\AI\Resilience;

use App\Modules\AI\Enums\CircuitState;
use Illuminate\Contracts\Cache\Repository;

/**
 * Circuit breaker зі станом у Redis «стану» (спільний для всіх подів і php-fpm-процесів:
 * пам'ять процесу між запитами php-fpm не живе, а под не знає про збої сусіда).
 *
 * Ключі (на кожне ім'я, напр. `query_parsing`):
 * - failures — збої поспіль за вікно (add + INCR, TTL = вікно; успіх скидає);
 * - open     — «не викликати», TTL = пауза; поки є — відмова без мережі;
 * - tripped  — запобіжник спрацьовував і ще не довів, що провайдер ожив (довгий TTL);
 * - probe    — замок пробного виклику half-open: пробує лише ОДИН запит, решта відмовляють.
 *
 * Ціна в нормі (closed): 1 MGET до виклику + 1 DEL після. На тлі мережевого виклику AI (сотні мс) — шум.
 */
final readonly class CircuitBreaker
{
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
        // TTL ставиться один раз (SET NX EX), INCR його не продовжує: це фіксоване вікно, а не ковзне.
        $this->cache->add($key, 0, $this->windowSeconds);
        $failures = $this->cache->increment($key);

        if (is_int($failures) && $failures >= $this->failureThreshold) {
            $this->open($name);
            $this->cache->forget($key);
        }
    }

    /** Проба не відбулась (напр., bulkhead повний): звільнити замок без вироку провайдеру. */
    public function releaseProbe(string $name): void
    {
        $this->cache->forget($this->key($name, 'probe'));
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
