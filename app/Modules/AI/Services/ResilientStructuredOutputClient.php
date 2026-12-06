<?php

declare(strict_types=1);

namespace App\Modules\AI\Services;

use App\Modules\AI\Contracts\StructuredOutputClient;
use App\Modules\AI\DTO\StructuredOutput;
use App\Modules\AI\Exceptions\StructuredOutputFailedException;
use App\Modules\AI\Resilience\HotPathGuard;
use Closure;

/**
 * Structured Output використовується лише розбором пошукового запиту — гарячий шлях HTTP,
 * тож контракт цілком іде через HotPathGuard. Відмова = StructuredOutputFailedException → пошук без LLM-фільтрів.
 */
final readonly class ResilientStructuredOutputClient implements StructuredOutputClient
{
    public const string CIRCUIT = 'query_parsing';

    public function __construct(
        public StructuredOutputClient $inner,
        private HotPathGuard $guard,
        private int $timeoutSeconds,
    ) {}

    public function generate(string $instructions, string $prompt, Closure $schema): StructuredOutput
    {
        return $this->guard->call(
            self::CIRCUIT,
            $this->timeoutSeconds,
            fn (): StructuredOutput => $this->inner->generate($instructions, $prompt, $schema),
            static fn (string $message): StructuredOutputFailedException => new StructuredOutputFailedException($message),
        );
    }
}
