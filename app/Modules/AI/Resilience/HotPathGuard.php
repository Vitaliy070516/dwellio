<?php

declare(strict_types=1);

namespace App\Modules\AI\Resilience;

use App\Modules\AI\Enums\CircuitState;
use App\Modules\AI\Enums\HotPathRejection;
use App\Modules\AI\Exceptions\TokenBudgetExceededException;
use Closure;
use Illuminate\Contracts\Cache\Repository;
use Illuminate\Support\Facades\Log;
use RuntimeException;
use Throwable;

/**
 * Обгортка AI-виклику гарячого шляху: circuit breaker → bulkhead → виклик.
 *
 * Відмова — це виняток того ж типу, що й справжній збій провайдера (його будує `$reject`): викликач уже
 * вміє деградувати на збій, і йому байдуже, впав провайдер чи ми його навіть не кликали. Причину видно
 * в лозі й метриці `dwellio_ai_hot_path_rejections_total`.
 *
 * Вичерпаний бюджет — не збій провайдера: запобіжник його не рахує (інакше бюджет «відкривав» би ланцюг).
 */
final readonly class HotPathGuard
{
    /** Один пул слотів на всі AI-виклики пошуку: обмежуємо воркерів, що чекають, а не кожну ціль окремо. */
    private const string POOL = 'search';

    public function __construct(
        private CircuitBreaker $breaker,
        private Bulkhead $bulkhead,
        private Repository $counters,
    ) {}

    /**
     * @template T
     *
     * @param  string  $name  ім'я запобіжника (ціль: `query_embedding`, `query_parsing`)
     * @param  int  $timeoutSeconds  таймаут самого виклику: з нього TTL слота й замка проби
     * @param  Closure(): T  $call
     * @param  Closure(string): RuntimeException  $reject  виняток контракту для відмови
     * @return T
     */
    public function call(string $name, int $timeoutSeconds, Closure $call, Closure $reject): mixed
    {
        $lockTtl = $timeoutSeconds + 2;

        $permit = $this->breaker->acquire($name, $lockTtl);
        if ($permit === null) {
            throw $this->rejected($name, HotPathRejection::CircuitOpen, $reject);
        }

        $slot = null;
        if ($this->bulkhead->enabled()) {
            $slot = $this->bulkhead->tryAcquire(self::POOL, $lockTtl);
            if ($slot === null) {
                // Проба half-open не відбулась — віддаємо її замок, щоб наступний запит міг спробувати.
                if ($permit === CircuitState::HalfOpen) {
                    $this->breaker->releaseProbe($name);
                }

                throw $this->rejected($name, HotPathRejection::BulkheadFull, $reject);
            }
        }

        try {
            $result = $call();
        } catch (TokenBudgetExceededException $e) {
            // Провайдера не кликали (бюджет перевіряється до мережі): вироку немає, але й проба не відбулась.
            // Без releaseProbe замок проби жив би до TTL (таймаут + 2 с), і весь цей час пошук відмовляв би
            // з circuit_open, навіть коли провайдер давно ожив ([review] День 25).
            if ($permit === CircuitState::HalfOpen) {
                $this->breaker->releaseProbe($name);
            }

            throw $e;
        } catch (Throwable $e) {
            $this->breaker->recordFailure($name, $permit);

            throw $e;
        } finally {
            $slot?->release();
        }

        $this->breaker->recordSuccess($name, $permit);

        return $result;
    }

    public function circuitState(string $name): CircuitState
    {
        return $this->breaker->state($name);
    }

    /**
     * Скільки викликів відхилено без провайдера (одним MGET).
     *
     * @param  list<string>  $names
     * @return array<string, array<value-of<HotPathRejection>, int>>
     */
    public function rejections(array $names): array
    {
        $keys = [];
        foreach ($names as $name) {
            foreach (HotPathRejection::cases() as $reason) {
                $keys[] = self::rejectionKey($name, $reason);
            }
        }

        $values = $keys === [] ? [] : $this->counters->many($keys);

        $counts = [];
        foreach ($names as $name) {
            foreach (HotPathRejection::cases() as $reason) {
                $value = $values[self::rejectionKey($name, $reason)] ?? null;
                $counts[$name][$reason->value] = is_numeric($value) ? (int) $value : 0;
            }
        }

        return $counts;
    }

    /** Лічильник для метрики: монотонний (без TTL), кардинальність — 2 цілі × 2 причини. */
    private static function rejectionKey(string $name, HotPathRejection $reason): string
    {
        return sprintf('ai:hot_path:rejected:%s:%s', $name, $reason->value);
    }

    /** @param  Closure(string): RuntimeException  $reject */
    private function rejected(string $name, HotPathRejection $reason, Closure $reject): RuntimeException
    {
        $this->counters->increment(self::rejectionKey($name, $reason));
        Log::info('AI call on the search hot path rejected without calling the provider.', [
            'target' => $name, 'reason' => $reason->value,
        ]);

        return $reject(sprintf('AI call "%s" rejected: %s.', $name, $reason->value));
    }
}
