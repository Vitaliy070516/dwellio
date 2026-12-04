<?php

declare(strict_types=1);

use App\Modules\AI\Exceptions\EmbeddingFailedException;
use App\Modules\Listings\Models\Listing;
use Illuminate\Support\Facades\Log;

/** @return list<array<string, mixed>> контексти рядків `search served` */
function servedSearchLogs(): array
{
    $lines = [];
    Log::shouldHaveReceived('info')->withArgs(function (string $message, array $context = []) use (&$lines): bool {
        if ($message === 'search served') {
            $lines[] = $context;
        }

        return true;
    });

    return $lines;
}

it('logs one structured line per served search without the query text', function (): void {
    Listing::factory()->active()->create();
    Log::spy();

    $this->getJson('/api/search?q='.urlencode('тихо біля метро'))->assertOk();

    $lines = servedSearchLogs();
    expect($lines)->toHaveCount(1)
        ->and($lines[0])->toMatchArray([
            'mode' => 'hybrid',
            'degraded' => false,
            'query_parsing_failure' => null,
            'embeddings_failure' => null,
        ])
        ->and($lines[0]['duration_ms'])->toBeInt()
        ->and(json_encode($lines[0], JSON_UNESCAPED_UNICODE))->not->toContain('метро');
});

it('marks a search as degraded with the reason when embeddings fail', function (): void {
    Listing::factory()->active()->create();
    fakeEmbeddingClient()->failNextWith(new EmbeddingFailedException('down'));
    Log::spy();

    $this->getJson('/api/search?q='.urlencode('тиха квартира'))->assertOk();

    expect(servedSearchLogs()[0])->toMatchArray([
        'mode' => 'text_only',
        'degraded' => true,
        'embeddings_failure' => 'provider_unavailable',
    ]);
});
