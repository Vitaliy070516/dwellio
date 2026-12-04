<?php

declare(strict_types=1);

namespace App\Shared\Observability\Http;

use App\Shared\Observability\Metric;
use App\Shared\Observability\MetricsCollector;
use App\Shared\Observability\PrometheusTextFormat;
use App\Shared\Observability\Sample;
use Illuminate\Contracts\Foundation\Application;
use Illuminate\Http\Response;
use Illuminate\Support\Facades\Log;
use Throwable;

/**
 * GET /metrics — бізнес-метрики для Prometheus.
 *
 * Назовні не віддається: публічний Caddy відповідає на /metrics 404, а Prometheus ходить через
 * внутрішній listener Caddy (:9180) у мережі `obs` без опублікованого порту (docker/caddy/Caddyfile.prod).
 *
 * Один зламаний колектор (Redis недоступний) не валить увесь scrape: решта метрик віддається,
 * а `dwellio_metrics_collector_up{collector="..."} 0` дає алерту за що зачепитися.
 * Відповідь завжди 200: інакше Prometheus позначить весь target як down і ми втратимо й робочі метрики.
 */
final class MetricsController
{
    public function __invoke(Application $app, PrometheusTextFormat $format): Response
    {
        $metrics = [];
        $up = [];

        /** @var iterable<MetricsCollector> $collectors */
        $collectors = $app->tagged(MetricsCollector::TAG);

        foreach ($collectors as $collector) {
            try {
                array_push($metrics, ...$collector->collect());
                $up[] = new Sample(1, ['collector' => $collector->name()]);
            } catch (Throwable $e) {
                Log::warning('metrics collector failed', ['collector' => $collector->name(), 'error' => $e->getMessage()]);
                $up[] = new Sample(0, ['collector' => $collector->name()]);
            }
        }

        $metrics[] = Metric::gauge('dwellio_metrics_collector_up', 'Whether the collector produced its metrics on this scrape (1) or failed (0).', $up);
        $metrics[] = Metric::gauge('dwellio_build_info', 'Running application version (git SHA of the image).', [
            new Sample(1, ['version' => config()->string('dwellio.version')]),
        ]);

        return new Response($format->render($metrics), 200, [
            'Content-Type' => PrometheusTextFormat::CONTENT_TYPE,
            'Cache-Control' => 'no-store',
        ]);
    }
}
