<?php

declare(strict_types=1);

namespace App\Shared\Observability;

/**
 * Prometheus text exposition format 0.0.4 без сторонньої бібліотеки.
 *
 * Чому не promphp/prometheus_client_php: його сильна сторона — лічильники між процесами php-fpm
 * (через Redis/APCu). Нам це не потрібно: латентність і коди HTTP рахує Caddy, а бізнес-лічильники
 * модулі вже ведуть у Redis. Лишається лише відрендерити їх — це 40 рядків, а не залежність.
 */
final class PrometheusTextFormat
{
    public const string CONTENT_TYPE = 'text/plain; version=0.0.4; charset=utf-8';

    /** @param  list<Metric>  $metrics */
    public function render(array $metrics): string
    {
        $lines = [];

        foreach ($metrics as $metric) {
            $lines[] = sprintf('# HELP %s %s', $metric->name, self::escapeHelp($metric->help));
            $lines[] = sprintf('# TYPE %s %s', $metric->name, $metric->type->value);

            foreach ($metric->samples as $sample) {
                $lines[] = $metric->name.self::labels($sample->labels).' '.self::value($sample->value);
            }
        }

        return $lines === [] ? '' : implode("\n", $lines)."\n";
    }

    /** @param  array<string, string>  $labels */
    private static function labels(array $labels): string
    {
        if ($labels === []) {
            return '';
        }

        $pairs = [];
        foreach ($labels as $name => $value) {
            $pairs[] = sprintf('%s="%s"', $name, str_replace(['\\', '"', "\n"], ['\\\\', '\\"', '\\n'], $value));
        }

        return '{'.implode(',', $pairs).'}';
    }

    private static function value(int|float $value): string
    {
        if (is_int($value)) {
            return (string) $value;
        }

        return match (true) {
            is_nan($value) => 'NaN',
            is_infinite($value) => $value > 0 ? '+Inf' : '-Inf',
            // Фіксована точка без наукової нотації: мікродолари ($0.000140) не стають «1.4E-4».
            default => rtrim(rtrim(sprintf('%.10F', $value), '0'), '.'),
        };
    }

    private static function escapeHelp(string $help): string
    {
        return str_replace(['\\', "\n"], ['\\\\', '\\n'], $help);
    }
}
