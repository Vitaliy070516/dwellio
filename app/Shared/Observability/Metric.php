<?php

declare(strict_types=1);

namespace App\Shared\Observability;

use InvalidArgumentException;

/** Сімейство метрики: ім'я, тип, опис і всі її значення (по одному на набір міток). */
final readonly class Metric
{
    /** @param  list<Sample>  $samples */
    public function __construct(
        public string $name,
        public MetricType $type,
        public string $help,
        public array $samples,
    ) {
        if (preg_match('/^[a-zA-Z_:][a-zA-Z0-9_:]*$/', $name) !== 1) {
            throw new InvalidArgumentException("Invalid metric name: {$name}");
        }
    }

    /** @param  list<Sample>  $samples */
    public static function gauge(string $name, string $help, array $samples): self
    {
        return new self($name, MetricType::Gauge, $help, $samples);
    }
}
