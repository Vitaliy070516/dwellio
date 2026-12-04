<?php

declare(strict_types=1);

namespace App\Shared\Observability;

/** Одне значення метрики з мітками. Мітки — лише з обмеженого словника (enum-и), не з даних користувача. */
final readonly class Sample
{
    /** @param  array<string, string>  $labels */
    public function __construct(
        public int|float $value,
        public array $labels = [],
    ) {}
}
