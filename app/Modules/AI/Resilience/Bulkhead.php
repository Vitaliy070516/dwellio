<?php

declare(strict_types=1);

namespace App\Modules\AI\Resilience;

use Illuminate\Contracts\Cache\Lock;
use Illuminate\Contracts\Cache\LockProvider;

/**
 * Bulkhead: не більше N одночасних AI-викликів гарячого шляху на ОДИН інстанс (под / контейнер).
 *
 * Чому на інстанс, а не глобально: захищаємо не провайдера (від нього — бюджет і rate limit), а власні
 * php-fpm-воркери пода. Їх 4; якщо всі чекають на повільний LLM, под не відповідає навіть на CRUD і /up
 * (День 23: 4.5 RPS, p95 22 с, 503). З N = 2 половина воркерів завжди вільна.
 *
 * Реалізація — N іменованих замків (SET NX EX у Redis), а не лічильник INCR/DECR: процес, убитий посеред
 * виклику (OOM, таймаут php-fpm), не «з'їдає» слот назавжди — замок звільнить TTL. Шукаємо вільний
 * слот з випадкового місця, щоб одночасні запити не билися за слот 0. Без очікування: зайнято → відмова.
 */
final readonly class Bulkhead
{
    public function __construct(
        private LockProvider $locks,
        private string $instance,
        private int $maxConcurrent,
    ) {}

    /** null = обмеження вимкнено (maxConcurrent = 0): викликай без слота. */
    public function enabled(): bool
    {
        return $this->maxConcurrent > 0;
    }

    /** Вільний слот або null — усі зайняті. TTL — запас на випадок смерті процесу: таймаут виклику + трохи. */
    public function tryAcquire(string $pool, int $ttlSeconds): ?Lock
    {
        $start = random_int(0, $this->maxConcurrent - 1);

        for ($i = 0; $i < $this->maxConcurrent; $i++) {
            $slot = ($start + $i) % $this->maxConcurrent;
            $lock = $this->locks->lock(sprintf('ai:bulkhead:%s:%s:%d', $this->instance, $pool, $slot), max(1, $ttlSeconds));

            if ($lock->get()) {
                return $lock;
            }
        }

        return null;
    }
}
