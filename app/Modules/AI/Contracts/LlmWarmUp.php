<?php

declare(strict_types=1);

namespace App\Modules\AI\Contracts;

use App\Modules\AI\Exceptions\StructuredOutputFailedException;
use App\Modules\AI\Exceptions\TokenBudgetExceededException;

/**
 * Прогрів LLM справжнім промптом модуля. AI не знає доменних промптів, тому модуль реалізує контракт
 * і реєструє себе тегом, а `ai:warmup` лише обходить тег (так само, як /metrics обходить MetricsCollector).
 */
interface LlmWarmUp
{
    public const string TAG = 'ai.llm-warmup';

    public function warmUpLabel(): string;

    /**
     * @throws StructuredOutputFailedException
     * @throws TokenBudgetExceededException
     */
    public function warmUp(): void;
}
