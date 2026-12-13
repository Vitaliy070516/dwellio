<?php

declare(strict_types=1);

namespace App\Modules\AI;

use App\Modules\AI\Contracts\AiPricing;
use App\Modules\AI\Contracts\EmbeddingClient;
use App\Modules\AI\Contracts\QueryEmbeddingClient;
use App\Modules\AI\Contracts\StructuredOutputClient;
use App\Modules\AI\Contracts\TextStreamClient;
use App\Modules\AI\Contracts\TokenBudget;
use App\Modules\AI\Enums\AiPurpose;
use App\Modules\AI\Metrics\AiHotPathMetrics;
use App\Modules\AI\Metrics\AiUsageMetrics;
use App\Modules\AI\Resilience\Bulkhead;
use App\Modules\AI\Resilience\CircuitBreaker;
use App\Modules\AI\Resilience\HotPathGuard;
use App\Modules\AI\Services\BudgetedEmbeddingClient;
use App\Modules\AI\Services\BudgetedStructuredOutputClient;
use App\Modules\AI\Services\BudgetedTextStreamClient;
use App\Modules\AI\Services\CacheTokenBudget;
use App\Modules\AI\Services\FakeEmbeddingClient;
use App\Modules\AI\Services\FakeStructuredOutputClient;
use App\Modules\AI\Services\FakeTextStreamClient;
use App\Modules\AI\Services\LaravelAiEmbeddingClient;
use App\Modules\AI\Services\LaravelAiStructuredOutputClient;
use App\Modules\AI\Services\LaravelAiTextStreamClient;
use App\Modules\AI\Services\PriceCatalog;
use App\Modules\AI\Services\ResilientEmbeddingClient;
use App\Modules\AI\Services\ResilientStructuredOutputClient;
use App\Shared\Observability\MetricsCollector;
use Illuminate\Contracts\Cache\LockProvider;
use Illuminate\Contracts\Cache\Repository;
use Illuminate\Support\Facades\Cache;
use Illuminate\Support\Facades\Http;
use Illuminate\Support\Facades\Log;
use Illuminate\Support\ServiceProvider;
use InvalidArgumentException;

/**
 * Кожен контракт = Budgeted-декоратор над реалізацією, обраною драйвером (laravel-ai | fake).
 * Fake-и — окремі singleton-и: тести дістають їх напряму й налаштовують відповіді,
 * а виклики все одно йдуть через декоратор, тож облік токенів перевіряється так само, як у проді.
 */
final class AIServiceProvider extends ServiceProvider
{
    public function register(): void
    {
        $this->app->tag([AiUsageMetrics::class, AiHotPathMetrics::class], MetricsCollector::TAG);

        // Ціни читаються з того самого singleton-а, що й бюджет: одне джерело правди про «платно / безкоштовно».
        $this->app->singleton(AiPricing::class, fn (): AiPricing => $this->app->make(TokenBudget::class));
        $this->app->singleton(TokenBudget::class, static function (): TokenBudget {
            $limits = [];
            foreach (AiPurpose::cases() as $purpose) {
                $limits[$purpose->value] = config()->integer("dwellio.ai.budget.daily_tokens.{$purpose->value}");
            }

            $catalog = PriceCatalog::fromConfig(config()->array('dwellio.ai.pricing'));
            $prices = [];
            foreach (AiPurpose::cases() as $purpose) {
                $section = self::configSection($purpose);
                [$driver, $provider, $model] = [
                    config()->string("dwellio.ai.{$section}.driver"),
                    config()->string("dwellio.ai.{$section}.provider"),
                    config()->string("dwellio.ai.{$section}.model"),
                ];

                if (! $catalog->knows($driver, $provider, $model)) {
                    // Раз на процес (singleton), а не на кожен виклик.
                    Log::warning('AI model has no price in dwellio.ai.pricing, using the fallback price.', [
                        'purpose' => $purpose->value, 'provider' => $provider, 'model' => $model,
                    ]);
                }

                $prices[$purpose->value] = $catalog->resolve($driver, $provider, $model);
            }

            return new CacheTokenBudget(
                cache: self::stateStore(),
                dailyLimits: $limits,
                prices: $prices,
                dailySpendCapMicroUsd: self::microUsd(config('dwellio.ai.budget.daily_usd')),
                monthlySpendCapMicroUsd: self::microUsd(config('dwellio.ai.budget.monthly_usd')),
            );
        });

        $this->app->singleton(FakeEmbeddingClient::class, static fn (): FakeEmbeddingClient => new FakeEmbeddingClient(
            config()->integer('dwellio.ai.embeddings.dimensions'),
            latencyMs: config()->integer('dwellio.ai.fake_latency_ms'),
        ));
        $this->app->singleton(FakeStructuredOutputClient::class, static fn (): FakeStructuredOutputClient => new FakeStructuredOutputClient(
            latencyMs: config()->integer('dwellio.ai.fake_latency_ms'),
        ));
        $this->app->singleton(FakeTextStreamClient::class, static fn (): FakeTextStreamClient => new FakeTextStreamClient(
            chunkDelayMs: config()->integer('dwellio.ai.fake_stream_chunk_delay_ms'),
        ));

        // singleton: декоратори безстанові, а Fake має накопичувати виклики між резолвами.
        $this->app->singleton(EmbeddingClient::class, function (): EmbeddingClient {
            $driver = config()->string('dwellio.ai.embeddings.driver');

            $inner = match ($driver) {
                'fake' => $this->app->make(FakeEmbeddingClient::class),
                'laravel-ai' => new LaravelAiEmbeddingClient(
                    provider: config()->string('dwellio.ai.embeddings.provider'),
                    model: config()->string('dwellio.ai.embeddings.model'),
                    dimensions: config()->integer('dwellio.ai.embeddings.dimensions'),
                    timeout: config()->integer('dwellio.ai.embeddings.timeout'),
                ),
                default => throw new InvalidArgumentException(
                    sprintf('Unknown AI embedding driver "%s". Use "laravel-ai" or "fake".', $driver),
                ),
            };

            return new BudgetedEmbeddingClient($inner, $this->app->make(TokenBudget::class));
        });

        /*
         * Гарячий шлях пошуку (День 24): запобіжник і лічильники — у Redis «стану» (поряд із бюджетом, noeviction),
         * слоти bulkhead — замки з ім'ям інстансу (hostname = ім'я пода / id контейнера).
         */
        $this->app->singleton(HotPathGuard::class, static function (): HotPathGuard {
            $state = self::stateStore();
            $store = $state->getStore();
            if (! $store instanceof LockProvider) {
                throw new InvalidArgumentException('AI state cache store must support locks (redis, array, database).');
            }

            return new HotPathGuard(
                new CircuitBreaker(
                    $state,
                    failureThreshold: max(1, config()->integer('dwellio.ai.hot_path.circuit_breaker.failure_threshold')),
                    windowSeconds: max(1, config()->integer('dwellio.ai.hot_path.circuit_breaker.window_seconds')),
                    openSeconds: max(1, config()->integer('dwellio.ai.hot_path.circuit_breaker.open_seconds')),
                ),
                new Bulkhead($store, (string) gethostname(), max(0, config()->integer('dwellio.ai.hot_path.bulkhead.max_concurrent'))),
                $state,
            );
        });

        // Ембединг запиту: той самий драйвер і модель, що й в індексації (вектори мають бути порівнянні),
        // але інший таймаут і HotPathGuard зверху. Fake — той самий singleton, що й в EmbeddingClient.
        $this->app->singleton(QueryEmbeddingClient::class, function (): QueryEmbeddingClient {
            $driver = config()->string('dwellio.ai.embeddings.driver');
            $timeout = max(1, config()->integer('dwellio.ai.hot_path.query_embedding_timeout'));

            $inner = match ($driver) {
                'fake' => $this->app->make(FakeEmbeddingClient::class),
                'laravel-ai' => new LaravelAiEmbeddingClient(
                    provider: config()->string('dwellio.ai.embeddings.provider'),
                    model: config()->string('dwellio.ai.embeddings.model'),
                    dimensions: config()->integer('dwellio.ai.embeddings.dimensions'),
                    timeout: $timeout,
                ),
                default => throw new InvalidArgumentException(
                    sprintf('Unknown AI embedding driver "%s". Use "laravel-ai" or "fake".', $driver),
                ),
            };

            return new ResilientEmbeddingClient(
                new BudgetedEmbeddingClient($inner, $this->app->make(TokenBudget::class)),
                $this->app->make(HotPathGuard::class),
                $timeout,
            );
        });

        $this->app->singleton(StructuredOutputClient::class, function (): StructuredOutputClient {
            $driver = config()->string('dwellio.ai.llm.driver');

            $inner = match ($driver) {
                'fake' => $this->app->make(FakeStructuredOutputClient::class),
                'laravel-ai' => new LaravelAiStructuredOutputClient(
                    provider: config()->string('dwellio.ai.llm.provider'),
                    model: config()->string('dwellio.ai.llm.model'),
                    timeout: config()->integer('dwellio.ai.llm.timeout'),
                    temperature: config()->float('dwellio.ai.llm.temperature'),
                    maxTokens: config()->integer('dwellio.ai.llm.max_tokens'),
                ),
                default => throw new InvalidArgumentException(
                    sprintf('Unknown AI LLM driver "%s". Use "laravel-ai" or "fake".', $driver),
                ),
            };

            // Єдиний споживач — розбір пошукового запиту (гарячий шлях), тож HotPathGuard — на весь контракт.
            return new ResilientStructuredOutputClient(
                new BudgetedStructuredOutputClient($inner, $this->app->make(TokenBudget::class)),
                $this->app->make(HotPathGuard::class),
                max(1, config()->integer('dwellio.ai.llm.timeout')),
            );
        });

        $this->app->singleton(TextStreamClient::class, function (): TextStreamClient {
            $driver = config()->string('dwellio.ai.generation.driver');

            $inner = match ($driver) {
                'fake' => $this->app->make(FakeTextStreamClient::class),
                'laravel-ai' => new LaravelAiTextStreamClient(
                    provider: config()->string('dwellio.ai.generation.provider'),
                    model: config()->string('dwellio.ai.generation.model'),
                    timeout: config()->integer('dwellio.ai.generation.timeout'),
                    temperature: config()->float('dwellio.ai.generation.temperature'),
                ),
                default => throw new InvalidArgumentException(
                    sprintf('Unknown AI generation driver "%s". Use "laravel-ai" or "fake".', $driver),
                ),
            };

            return new BudgetedTextStreamClient($inner, $this->app->make(TokenBudget::class));
        });
    }

    /**
     * Redis «стану» (noeviction): бюджет, запобіжники, слоти bulkhead. null = сховище за замовчуванням
     * (CACHE_STORE=redis); у тестах — array.
     */
    private static function stateStore(): Repository
    {
        $store = config('dwellio.ai.budget.store');

        return Cache::store(is_string($store) && $store !== '' ? $store : null);
    }

    /** Секція config/dwellio.php → ai, де задано driver / provider / model цілі. */
    private static function configSection(AiPurpose $purpose): string
    {
        return match ($purpose) {
            AiPurpose::Embeddings => 'embeddings',
            AiPurpose::QueryParsing => 'llm',
            AiPurpose::Generation => 'generation',
        };
    }

    /** Не config()->float(): `5` і `5.0` мають бути рівнозначні. Не число → 0, тобто fail closed для платних викликів. */
    private static function microUsd(mixed $usd): int
    {
        return is_numeric($usd) ? (int) round(max(0.0, (float) $usd) * 1_000_000) : 0;
    }

    public function boot(): void
    {
        /*
         * Стрімінг у laravel/ai йде з `stream => true`, а для таких запитів Guzzle 8 вмикає StreamHandler
         * з idle-таймаутом 60 с (опція `read_timeout`, НЕ default_socket_timeout і НЕ `timeout`).
         * Холодний старт моделі в Ollama ~90 с без жодного байта → обрив «Could not connect» рівно на 60-й секунді.
         * SDK не дає передати опції Guzzle, тож задаємо їх глобально для HTTP-клієнта Laravel.
         * Curl-хендлер (звичайні, не потокові запити) `read_timeout` ігнорує, тож на решту викликів це не впливає.
         */
        Http::globalOptions(['read_timeout' => config()->integer('dwellio.ai.generation.timeout')]);
    }
}
