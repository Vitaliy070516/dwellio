<?php

declare(strict_types=1);

use App\Modules\AI\Enums\CircuitState;
use App\Modules\AI\Resilience\CircuitBreaker;
use Illuminate\Cache\RedisStore;
use Illuminate\Cache\Repository;
use Illuminate\Support\Facades\Cache;
use Illuminate\Support\Str;

/*
 * Лічильник збоїв запобіжника на справжньому Redis (known issue Дня 25): Lua INCR + EXPIRE атомарно.
 * Решта поведінки запобіжника — HotPathGuardTest на array-сховищі. Без Redis (немає сервісу) — skip.
 */

function redisCircuitStore(): ?Repository
{
    try {
        $cache = Cache::store('redis');
        $cache->getStore()->connection()->ping();

        return $cache;
    } catch (Throwable) {
        return null;
    }
}

function failuresKey(Repository $cache, string $name): string
{
    $store = $cache->getStore();
    assert($store instanceof RedisStore);

    return $store->getPrefix().sprintf('ai:circuit:%s:failures', $name);
}

beforeEach(function (): void {
    $this->cache = redisCircuitStore();
    $this->name = 'test-'.Str::random(12);
});

afterEach(function (): void {
    if ($this->cache instanceof Repository) {
        foreach (['failures', 'open', 'tripped', 'probe'] as $part) {
            $this->cache->forget(sprintf('ai:circuit:%s:%s', $this->name, $part));
        }
    }
});

it('counts failures in Redis with the window TTL and opens at the threshold', function (): void {
    $breaker = new CircuitBreaker($this->cache, failureThreshold: 3, windowSeconds: 30, openSeconds: 10);
    $redis = $this->cache->getStore()->connection();

    $breaker->recordFailure($this->name, CircuitState::Closed);
    $breaker->recordFailure($this->name, CircuitState::Closed);

    expect((int) $redis->get(failuresKey($this->cache, $this->name)))->toBe(2)
        ->and($redis->ttl(failuresKey($this->cache, $this->name)))->toBeGreaterThan(0)->toBeLessThanOrEqual(30)
        ->and($breaker->state($this->name))->toBe(CircuitState::Closed);

    $breaker->recordFailure($this->name, CircuitState::Closed);

    expect($breaker->state($this->name))->toBe(CircuitState::Open)
        ->and($redis->exists(failuresKey($this->cache, $this->name)))->toBe(0);
})->skip(fn (): bool => redisCircuitStore() === null, 'Redis is not reachable');

it('heals a failures key left without TTL by the old add + INCR race', function (): void {
    $breaker = new CircuitBreaker($this->cache, failureThreshold: 5, windowSeconds: 30, openSeconds: 10);
    $redis = $this->cache->getStore()->connection();
    $redis->set(failuresKey($this->cache, $this->name), 2);
    expect($redis->ttl(failuresKey($this->cache, $this->name)))->toBe(-1);

    $breaker->recordFailure($this->name, CircuitState::Closed);

    expect((int) $redis->get(failuresKey($this->cache, $this->name)))->toBe(3)
        ->and($redis->ttl(failuresKey($this->cache, $this->name)))->toBeGreaterThan(0)->toBeLessThanOrEqual(30);
})->skip(fn (): bool => redisCircuitStore() === null, 'Redis is not reachable');

it('does not extend the window on later failures (fixed window, not sliding)', function (): void {
    $breaker = new CircuitBreaker($this->cache, failureThreshold: 5, windowSeconds: 30, openSeconds: 10);
    $redis = $this->cache->getStore()->connection();
    $redis->setex(failuresKey($this->cache, $this->name), 5, 1);

    $breaker->recordFailure($this->name, CircuitState::Closed);

    expect($redis->ttl(failuresKey($this->cache, $this->name)))->toBeLessThanOrEqual(5);
})->skip(fn (): bool => redisCircuitStore() === null, 'Redis is not reachable');

it('is reset by a success, so the next failure starts a new window', function (): void {
    $breaker = new CircuitBreaker($this->cache, failureThreshold: 3, windowSeconds: 30, openSeconds: 10);
    $redis = $this->cache->getStore()->connection();

    $breaker->recordFailure($this->name, CircuitState::Closed);
    $breaker->recordFailure($this->name, CircuitState::Closed);
    $breaker->recordSuccess($this->name, CircuitState::Closed);
    $breaker->recordFailure($this->name, CircuitState::Closed);

    expect((int) $redis->get(failuresKey($this->cache, $this->name)))->toBe(1)
        ->and($breaker->state($this->name))->toBe(CircuitState::Closed);
})->skip(fn (): bool => redisCircuitStore() === null, 'Redis is not reachable');
