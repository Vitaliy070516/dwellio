<?php

declare(strict_types=1);

use App\Modules\AI\Exceptions\EmbeddingFailedException;
use App\Modules\AI\Exceptions\InvalidEmbeddingException;
use App\Modules\AI\Services\FakeEmbeddingClient;
use App\Modules\AI\Services\FakeStructuredOutputClient;
use App\Modules\AI\Services\FakeTextStreamClient;

it('returns a vector of the configured dimensions with unit length', function (): void {
    $embedding = (new FakeEmbeddingClient(1024))->embed('тиха квартира біля метро');

    expect($embedding->dimensions())->toBe(1024)
        ->and($embedding->model)->toBe('fake-embedding')
        ->and(array_sum(array_map(static fn (float $v): float => $v * $v, $embedding->vector)))
        ->toEqualWithDelta(1.0, 1e-9);
});

it('is deterministic: same text, same vector; different text, different vector', function (): void {
    $client = new FakeEmbeddingClient(64);

    expect($client->embed('кіт')->vector)->toBe($client->embed('кіт')->vector)
        ->and($client->embed('кіт')->vector)->not->toBe($client->embed('собака')->vector);
});

it('supports any dimensionality, including more than one hash block', function (int $dimensions): void {
    expect((new FakeEmbeddingClient($dimensions))->embed('текст')->dimensions())->toBe($dimensions);
})->with([1, 31, 32, 33, 1024]);

it('records embedded texts', function (): void {
    $client = new FakeEmbeddingClient(8);
    $client->embed('перший');
    $client->embed('другий');

    expect($client->embeddedTexts())->toBe(['перший', 'другий']);
});

it('rejects empty and whitespace-only text without recording it', function (): void {
    $client = new FakeEmbeddingClient(8);

    expect(fn () => $client->embed("  \n"))->toThrow(InvalidEmbeddingException::class)
        ->and($client->embeddedTexts())->toBe([]);
});

it('fails exactly once when told to, then recovers', function (): void {
    $client = (new FakeEmbeddingClient(8))->failNextWith(new EmbeddingFailedException('provider down'));

    expect(fn () => $client->embed('текст'))->toThrow(EmbeddingFailedException::class, 'provider down')
        ->and($client->embed('текст')->dimensions())->toBe(8);
});

it('waits for the configured latency like a network call would', function (): void {
    $started = hrtime(true);
    (new FakeEmbeddingClient(8, latencyMs: 30))->embed('текст');

    expect((hrtime(true) - $started) / 1e6)->toBeGreaterThanOrEqual(30.0);
});

it('answers immediately without configured latency', function (): void {
    $started = hrtime(true);
    (new FakeEmbeddingClient(8))->embed('текст');

    expect((hrtime(true) - $started) / 1e6)->toBeLessThan(30.0);
});

/*
 * [review] День 25: Fake — singleton, і з driver=fake живе у воркері годинами (стенд k6, CI).
 * Історія викликів обмежена, лічильник — ні: тести, що рахують виклики, не залежать від обрізання.
 */
it('keeps a bounded call history in long-lived processes', function (): void {
    $embeddings = new FakeEmbeddingClient(4);
    $llm = new FakeStructuredOutputClient;
    $stream = new FakeTextStreamClient;

    $runs = FakeEmbeddingClient::HISTORY_LIMIT + 50;
    for ($i = 1; $i <= $runs; $i++) {
        $embeddings->embed("текст {$i}");
        $llm->generate('instr', "запит {$i}", static fn (): array => []);
        foreach ($stream->stream('instr', "квартира {$i}", 100) as $_) {
            // дочитуємо стрім до кінця
        }
    }

    expect($embeddings->embeddedTexts())->toHaveCount(FakeEmbeddingClient::HISTORY_LIMIT)
        ->and($embeddings->embeddedTexts()[array_key_last($embeddings->embeddedTexts())])->toBe("текст {$runs}")
        ->and($embeddings->callCount())->toBe($runs)
        ->and($llm->prompts())->toHaveCount(FakeStructuredOutputClient::HISTORY_LIMIT)
        ->and($llm->callCount())->toBe($runs)
        ->and($stream->calls())->toHaveCount(FakeTextStreamClient::HISTORY_LIMIT);
});

it('pauses before every streamed chunk when a chunk delay is configured', function (): void {
    $client = (new FakeTextStreamClient(chunkDelayMs: 20))->pushResponse(['раз', 'два', 'три']);

    $started = hrtime(true);
    $chunks = iterator_to_array($client->stream('instr', 'квартира', 100), preserve_keys: false);

    expect($chunks)->toBe(['раз', 'два', 'три'])
        ->and((hrtime(true) - $started) / 1e6)->toBeGreaterThanOrEqual(60.0);
});
