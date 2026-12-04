<?php

declare(strict_types=1);

use App\Shared\Observability\Metric;
use App\Shared\Observability\MetricType;
use App\Shared\Observability\PrometheusTextFormat;
use App\Shared\Observability\Sample;

it('renders HELP, TYPE and one line per sample', function (): void {
    $text = new PrometheusTextFormat()->render([
        Metric::gauge('dwellio_x', 'Some gauge.', [
            new Sample(3, ['a' => 'one']),
            new Sample(0.000140, ['a' => 'two']),
        ]),
        new Metric('dwellio_y_total', MetricType::Counter, 'A counter.', [new Sample(1)]),
    ]);

    expect($text)->toBe(<<<'TXT'
        # HELP dwellio_x Some gauge.
        # TYPE dwellio_x gauge
        dwellio_x{a="one"} 3
        dwellio_x{a="two"} 0.00014
        # HELP dwellio_y_total A counter.
        # TYPE dwellio_y_total counter
        dwellio_y_total 1

        TXT);
});

it('escapes label values and help text', function (): void {
    $text = new PrometheusTextFormat()->render([
        Metric::gauge('dwellio_x', "multi\nline \\ help", [new Sample(1, ['v' => "a\"b\\c\nd"])]),
    ]);

    expect($text)
        ->toContain('# HELP dwellio_x multi\nline \\\\ help')
        ->toContain('dwellio_x{v="a\"b\\\\c\nd"} 1');
});

it('formats whole floats, NaN and infinities the way Prometheus parses them', function (float $value, string $expected): void {
    $text = new PrometheusTextFormat()->render([Metric::gauge('dwellio_x', 'x', [new Sample($value)])]);

    expect($text)->toContain("dwellio_x {$expected}\n");
})->with([
    'whole float' => [1.0, '1'],
    'nan' => [NAN, 'NaN'],
    'inf' => [INF, '+Inf'],
    'negative inf' => [-INF, '-Inf'],
]);

it('renders nothing for no metrics', function (): void {
    expect(new PrometheusTextFormat()->render([]))->toBe('');
});
