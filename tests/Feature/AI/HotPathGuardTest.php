<?php

declare(strict_types=1);

use App\Modules\AI\Enums\AiPurpose;
use App\Modules\AI\Enums\CircuitState;
use App\Modules\AI\Enums\HotPathRejection;
use App\Modules\AI\Exceptions\EmbeddingFailedException;
use App\Modules\AI\Exceptions\TokenBudgetExceededException;
use App\Modules\AI\Resilience\Bulkhead;
use App\Modules\AI\Resilience\CircuitBreaker;
use App\Modules\AI\Resilience\HotPathGuard;
use Illuminate\Contracts\Cache\LockProvider;
use Illuminate\Support\Facades\Cache;

/*
 * Запобіжник і bulkhead гарячого шляху пошуку (День 24). Стан — у кеші (array у тестах, Redis у проді),
 * час рухаємо travel(): TTL ключів open / tripped / failures живуть у тому ж годиннику.
 */

function guard(int $threshold = 3, int $window = 30, int $open = 30, int $slots = 2, string $instance = 'pod-a'): HotPathGuard
{
    $cache = Cache::store('array');
    $store = $cache->getStore();
    assert($store instanceof LockProvider);

    return new HotPathGuard(
        new CircuitBreaker($cache, $threshold, $window, $open),
        new Bulkhead($store, $instance, $slots),
        $cache,
    );
}

/** Виклик, що падає як провайдер; рахує, скільки разів до нього справді дійшли. */
function failingCall(int &$calls): Closure
{
    return function () use (&$calls): never {
        $calls++;

        throw new EmbeddingFailedException('provider down');
    };
}

function reject(): Closure
{
    return static fn (string $message): EmbeddingFailedException => new EmbeddingFailedException($message);
}

function attempt(HotPathGuard $guard, Closure $call): ?Throwable
{
    try {
        $guard->call('query_embedding', 3, $call, reject());
    } catch (Throwable $e) {
        return $e;
    }

    return null;
}

it('opens after N consecutive failures and then rejects without calling the provider', function (): void {
    $guard = guard(threshold: 3);
    $calls = 0;

    foreach (range(1, 3) as $_) {
        expect(attempt($guard, failingCall($calls)))->toBeInstanceOf(EmbeddingFailedException::class);
    }

    expect($guard->circuitState('query_embedding'))->toBe(CircuitState::Open);

    $error = attempt($guard, failingCall($calls));

    expect($calls)->toBe(3)
        // Виняток контракту, тож пошук деградує так само, як при падінні провайдера.
        ->and($error)->toBeInstanceOf(EmbeddingFailedException::class)
        ->and($error?->getMessage())->toContain('circuit_open')
        ->and($guard->rejections(['query_embedding'])['query_embedding'][HotPathRejection::CircuitOpen->value])->toBe(1);
});

it('resets the failure streak after a success', function (): void {
    $guard = guard(threshold: 3);
    $calls = 0;

    attempt($guard, failingCall($calls));
    attempt($guard, failingCall($calls));
    attempt($guard, static fn (): string => 'ok');
    attempt($guard, failingCall($calls));
    attempt($guard, failingCall($calls));

    expect($guard->circuitState('query_embedding'))->toBe(CircuitState::Closed);
});

it('lets exactly one probe through after the pause and closes when it succeeds', function (): void {
    $guard = guard(threshold: 1, open: 30);
    $calls = 0;
    attempt($guard, failingCall($calls));

    $this->travel(31)->seconds();
    expect($guard->circuitState('query_embedding'))->toBe(CircuitState::HalfOpen);

    $probe = 0;
    $result = $guard->call('query_embedding', 3, function () use (&$probe): string {
        $probe++;

        return 'alive';
    }, reject());

    expect($result)->toBe('alive')
        ->and($probe)->toBe(1)
        ->and($guard->circuitState('query_embedding'))->toBe(CircuitState::Closed);
});

it('re-opens immediately when the probe fails, without waiting for N new failures', function (): void {
    $guard = guard(threshold: 5, open: 30);
    $calls = 0;
    foreach (range(1, 5) as $_) {
        attempt($guard, failingCall($calls));
    }

    $this->travel(31)->seconds();
    attempt($guard, failingCall($calls));

    expect($calls)->toBe(6)
        ->and($guard->circuitState('query_embedding'))->toBe(CircuitState::Open);
});

it('rejects concurrent requests while the half-open probe is in flight', function (): void {
    $guard = guard(threshold: 1, open: 30);
    $calls = 0;
    attempt($guard, failingCall($calls));
    $this->travel(31)->seconds();

    // Проба «зависла» у провайдера: усередині неї приходить другий запит.
    $inner = null;
    $guard->call('query_embedding', 3, function () use ($guard, &$inner, &$calls): string {
        $inner = attempt($guard, failingCall($calls));

        return 'ok';
    }, reject());

    expect($inner?->getMessage())->toContain('circuit_open')
        ->and($calls)->toBe(1);
});

it('does not count an exhausted token budget as a provider failure', function (): void {
    $guard = guard(threshold: 1);

    $error = attempt($guard, static fn () => throw new TokenBudgetExceededException(AiPurpose::Embeddings, 3600));

    expect($error)->toBeInstanceOf(TokenBudgetExceededException::class)
        ->and($guard->circuitState('query_embedding'))->toBe(CircuitState::Closed);
});

it('frees the half-open probe when the probe is stopped by an exhausted budget (Day 25 review)', function (): void {
    $guard = guard(threshold: 1, open: 30);
    $calls = 0;
    attempt($guard, failingCall($calls));
    $this->travel(31)->seconds();

    // Проба наштовхнулась на бюджет: провайдера не кликали, тож вироку немає — і замок проби вільний.
    $budget = attempt($guard, static fn () => throw new TokenBudgetExceededException(AiPurpose::Embeddings, 3600));

    // Наступний запит одразу стає пробою, а не чекає TTL замка з відмовою circuit_open.
    $result = $guard->call('query_embedding', 3, static fn (): string => 'alive', reject());

    expect($budget)->toBeInstanceOf(TokenBudgetExceededException::class)
        ->and($result)->toBe('alive')
        ->and($guard->circuitState('query_embedding'))->toBe(CircuitState::Closed);
});

it('rejects instantly when every bulkhead slot of the instance is busy', function (): void {
    $guard = guard(slots: 2);
    $calls = 0;

    $outcome = $guard->call('query_embedding', 3, fn () => $guard->call('query_parsing', 3, function () use ($guard, &$calls): ?Throwable {
        // Обидва слоти зайняті двома «зависшими» викликами — третій не чекає.
        try {
            $guard->call('query_embedding', 3, function () use (&$calls): string {
                $calls++;

                return 'never';
            }, reject());
        } catch (Throwable $e) {
            return $e;
        }

        return null;
    }, reject()), reject());

    expect($outcome)->toBeInstanceOf(EmbeddingFailedException::class)
        ->and($outcome?->getMessage())->toContain('bulkhead_full')
        ->and($calls)->toBe(0)
        // Відмова bulkhead — не вирок провайдеру: запобіжник лишається закритим.
        ->and($guard->circuitState('query_embedding'))->toBe(CircuitState::Closed);
});

it('frees the slot after a call, even a failed one', function (): void {
    $guard = guard(slots: 1, threshold: 100);
    $calls = 0;

    attempt($guard, failingCall($calls));
    attempt($guard, failingCall($calls));

    expect($guard->call('query_embedding', 3, static fn (): string => 'ok', reject()))->toBe('ok')
        ->and($calls)->toBe(2);
});

it('scopes bulkhead slots per instance: a busy pod does not block its neighbour', function (): void {
    $podA = guard(slots: 1, instance: 'pod-a');
    $podB = guard(slots: 1, instance: 'pod-b');

    $result = $podA->call('query_embedding', 3, fn (): string => $podB->call('query_embedding', 3, static fn (): string => 'served by b', reject()), reject());

    expect($result)->toBe('served by b');
});

it('runs without a bulkhead when the limit is 0', function (): void {
    $guard = guard(slots: 0);

    expect($guard->call('query_embedding', 3, static fn (): string => 'ok', reject()))->toBe('ok');
});
