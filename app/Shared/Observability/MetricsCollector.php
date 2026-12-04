<?php

declare(strict_types=1);

namespace App\Shared\Observability;

/**
 * Модуль віддає свої бізнес-метрики, не знаючи про HTTP і Prometheus.
 * Реєстрація — тегом у service provider модуля: `$this->app->tag([Collector::class], MetricsCollector::TAG)`.
 * Так Shared не залежить від модулів (ADR-001), а новий модуль додає метрики без правок ендпоінта.
 *
 * Збір відбувається під час scrape (pull), а не на кожному запиті: колектор читає лічильники,
 * які модуль уже веде в Redis. Гарячий шлях пошуку й генерації не отримує жодної зайвої команди.
 */
interface MetricsCollector
{
    public const string TAG = 'dwellio.metrics.collectors';

    /** Коротке ім'я для мітки `collector` у `dwellio_metrics_collector_up`. */
    public function name(): string;

    /** @return list<Metric> */
    public function collect(): array;
}
