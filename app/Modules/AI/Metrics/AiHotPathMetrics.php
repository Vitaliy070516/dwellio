<?php

declare(strict_types=1);

namespace App\Modules\AI\Metrics;

use App\Modules\AI\Enums\CircuitState;
use App\Modules\AI\Resilience\HotPathGuard;
use App\Modules\AI\Services\ResilientEmbeddingClient;
use App\Modules\AI\Services\ResilientStructuredOutputClient;
use App\Shared\Observability\Metric;
use App\Shared\Observability\MetricsCollector;
use App\Shared\Observability\MetricType;
use App\Shared\Observability\Sample;

/**
 * Стан запобіжників і відмови гарячого шляху (День 24).
 *
 * - `dwellio_ai_circuit_state{target, state}` — 1 у поточного стану (стиль kube-state-metrics):
 *   алерт «open довше 5 хв» = провайдер лежить, пошук весь цей час деградований.
 * - `dwellio_ai_hot_path_rejections_total{target, reason}` — counter без TTL: `rate()` показує,
 *   скільки запитів пошуку деградували БЕЗ виклику провайдера (запобіжник / bulkhead).
 */
final readonly class AiHotPathMetrics implements MetricsCollector
{
    private const array TARGETS = [ResilientEmbeddingClient::CIRCUIT, ResilientStructuredOutputClient::CIRCUIT];

    public function __construct(private HotPathGuard $guard) {}

    public function name(): string
    {
        return 'ai_hot_path';
    }

    public function collect(): array
    {
        $states = [];
        foreach (self::TARGETS as $target) {
            $current = $this->guard->circuitState($target);
            foreach (CircuitState::cases() as $state) {
                $states[] = new Sample($state === $current ? 1 : 0, ['target' => $target, 'state' => $state->value]);
            }
        }

        $rejections = [];
        foreach ($this->guard->rejections(self::TARGETS) as $target => $byReason) {
            foreach ($byReason as $reason => $count) {
                $rejections[] = new Sample($count, ['target' => $target, 'reason' => $reason]);
            }
        }

        return [
            Metric::gauge('dwellio_ai_circuit_state', 'AI circuit breaker state on the search hot path (1 = current state).', $states),
            new Metric('dwellio_ai_hot_path_rejections_total', MetricType::Counter, 'Search AI calls rejected before reaching the provider, by target and reason.', $rejections),
        ];
    }
}
