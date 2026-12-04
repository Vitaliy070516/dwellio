<?php

declare(strict_types=1);

namespace App\Modules\AI\Metrics;

use App\Modules\AI\Contracts\TokenBudget;
use App\Modules\AI\Enums\AiPurpose;
use App\Shared\Observability\Metric;
use App\Shared\Observability\MetricsCollector;
use App\Shared\Observability\Sample;

/**
 * $ і токени за поточну добу (UTC) з тих самих лічильників Redis, якими TokenBudget блокує виклики.
 * Одне джерело правди: алерт «80% денної стелі» дивиться на те саме число, що й запобіжник.
 *
 * Чому gauge, а не counter: значення — накопичення з опівночі UTC, яке скидається щодня. Алерту
 * потрібне саме абсолютне «скільки вже витрачено сьогодні», а не швидкість. Для темпу витрат у Grafana
 * є `deriv()`/`delta()` по gauge.
 *
 * Ціна scrape: 3 MGET на цілі + 1 MGET на $ — раз на 30 с, поза гарячим шляхом.
 */
final readonly class AiUsageMetrics implements MetricsCollector
{
    public function __construct(private TokenBudget $budget) {}

    public function name(): string
    {
        return 'ai';
    }

    public function collect(): array
    {
        $spend = $this->budget->spend();

        $tokens = [];
        $limits = [];
        $calls = [];

        foreach (AiPurpose::cases() as $purpose) {
            $usage = $this->budget->usage($purpose);
            $tokens[] = new Sample($usage->inputTokens, ['purpose' => $purpose->value, 'direction' => 'input']);
            $tokens[] = new Sample($usage->outputTokens, ['purpose' => $purpose->value, 'direction' => 'output']);
            $limits[] = new Sample($usage->dailyLimit, ['purpose' => $purpose->value]);
            $calls[] = new Sample($usage->calls, ['purpose' => $purpose->value]);
        }

        return [
            Metric::gauge('dwellio_ai_spend_usd', 'AI spend so far in the current UTC day or month, USD.', [
                new Sample(self::usd($spend->dailyMicroUsd), ['window' => 'day']),
                new Sample(self::usd($spend->monthlyMicroUsd), ['window' => 'month']),
            ]),
            Metric::gauge('dwellio_ai_spend_limit_usd', 'Application spend cap for the UTC day or month, USD (paid calls are blocked above it).', [
                new Sample(self::usd($spend->dailyCapMicroUsd), ['window' => 'day']),
                new Sample(self::usd($spend->monthlyCapMicroUsd), ['window' => 'month']),
            ]),
            Metric::gauge('dwellio_ai_tokens_today', 'Tokens used since UTC midnight by purpose and direction.', $tokens),
            Metric::gauge('dwellio_ai_token_limit_daily', 'Daily token limit per purpose (bulkhead between purposes).', $limits),
            Metric::gauge('dwellio_ai_calls_today', 'AI provider calls since UTC midnight by purpose.', $calls),
        ];
    }

    private static function usd(int $microUsd): float
    {
        return $microUsd / 1_000_000;
    }
}
