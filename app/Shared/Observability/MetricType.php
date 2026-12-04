<?php

declare(strict_types=1);

namespace App\Shared\Observability;

/** Тип метрики в Prometheus text format (рядок `# TYPE`). Histogram/summary не потрібні: латентність HTTP міряє Caddy. */
enum MetricType: string
{
    case Gauge = 'gauge';
    case Counter = 'counter';
}
