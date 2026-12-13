<?php

declare(strict_types=1);

namespace App\Modules\AI\Console;

use App\Modules\AI\Contracts\EmbeddingClient;
use App\Modules\AI\Contracts\LlmWarmUp;
use Closure;
use Illuminate\Console\Command;
use Throwable;

/**
 * Прогрів моделей після старту Ollama (make up-ollama, up-all, demo-up): перший запит вантажить модель
 * у пам'ять (десятки секунд), і цей час інакше дістається першому гостю, а `GET /api/search` деградує.
 *
 * LLM гріємо справжнім промптом модуля (LlmWarmUp), а не «ping»: обробка ~1000 токенів промпту на CPU —
 * ще 30+ с, які інакше припали б на перший пошук.
 *
 * Йде через ті самі контракти, що й застосунок (з обліком токенів): прогрів платного провайдера
 * коштує копійки й чесно потрапляє в `ai:usage`. Збій не фатальний — пошук має fallback-и.
 */
final class WarmUpModels extends Command
{
    protected $signature = 'ai:warmup';

    protected $description = 'Load the embedding and LLM models into memory (first-request latency)';

    /** Холодна модель + обробка промпту в Ollama — до 2 хв, на завантаженій машині й більше; гарячий таймаут розбору запиту (10 с) тут не підходить. */
    private const int WARMUP_TIMEOUT_SECONDS = 300;

    public function handle(): int
    {
        // Клієнти — ліниві singleton-и, що читають таймаут при створенні: піднімаємо його ДО resolve
        // і лише в цьому процесі (веб-сервер і воркери живуть зі своїми таймаутами).
        foreach (['dwellio.ai.embeddings.timeout', 'dwellio.ai.llm.timeout'] as $key) {
            config([$key => max(config()->integer($key), self::WARMUP_TIMEOUT_SECONDS)]);
        }
        $embeddings = $this->laravel->make(EmbeddingClient::class);

        $ok = true;
        /** @var LlmWarmUp $warmUp */
        foreach ($this->laravel->tagged(LlmWarmUp::TAG) as $warmUp) {
            $ok = $this->step($warmUp->warmUpLabel(), $warmUp->warmUp(...)) && $ok;
        }

        // Ембединги — останніми: завантаження більшої LLM відтісняє bge-m3 з RAM, і наступний ембединг
        // не вкладається в 3 с гарячого шляху (query_embedding_timeout).
        $ok = $this->step('embeddings', static fn () => $embeddings->embed('тиха квартира біля метро')) && $ok;

        return $ok ? self::SUCCESS : self::FAILURE;
    }

    /** @param  Closure(): mixed  $call */
    private function step(string $name, Closure $call): bool
    {
        $started = hrtime(true);

        try {
            $call();
        } catch (Throwable $e) {
            $this->warn(sprintf('%s: failed (%s: %s)', $name, $e::class, $e->getMessage()));

            return false;
        }

        $this->info(sprintf('%s: warm in %.1f s', $name, (hrtime(true) - $started) / 1e9));

        return true;
    }
}
