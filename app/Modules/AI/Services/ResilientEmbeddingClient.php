<?php

declare(strict_types=1);

namespace App\Modules\AI\Services;

use App\Modules\AI\Contracts\EmbeddingClient;
use App\Modules\AI\Contracts\QueryEmbeddingClient;
use App\Modules\AI\DTO\Embedding;
use App\Modules\AI\Exceptions\EmbeddingFailedException;
use App\Modules\AI\Resilience\HotPathGuard;

/**
 * Ембединг пошукового запиту: HotPathGuard (запобіжник + bulkhead) над Budgeted-декоратором над клієнтом
 * з коротким таймаутом. Відмова = EmbeddingFailedException, тож пошук деградує до FTS + trigram так само,
 * як при падінні провайдера.
 */
final readonly class ResilientEmbeddingClient implements QueryEmbeddingClient
{
    public const string CIRCUIT = 'query_embedding';

    public function __construct(
        public EmbeddingClient $inner,
        private HotPathGuard $guard,
        private int $timeoutSeconds,
    ) {}

    public function model(): string
    {
        return $this->inner->model();
    }

    public function embed(string $text): Embedding
    {
        return $this->guard->call(
            self::CIRCUIT,
            $this->timeoutSeconds,
            fn (): Embedding => $this->inner->embed($text),
            static fn (string $message): EmbeddingFailedException => new EmbeddingFailedException($message),
        );
    }
}
