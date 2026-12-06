<?php

declare(strict_types=1);

namespace App\Modules\Search\DTO;

use App\Modules\Search\Enums\DegradationReason;

/**
 * Результат розбору запиту: жорсткі фільтри + м'які вподобання + «семантичний залишок»
 * для векторного й текстового пошуку.
 */
final readonly class ParsedQuery
{
    /**
     * @param  DegradationReason|null  $failure  чому LLM не розібрала запит; null — розібрала або й не мала (порожній запит)
     * @param  int|null  $nearMetroM  «біля метро» з тексту: бажана відстань, м — буст ранжування, а не WHERE (День 24)
     */
    public function __construct(
        public SearchFilters $filters,
        public string $semanticText,
        public bool $parsedByLlm,
        public ?DegradationReason $failure = null,
        public ?int $nearMetroM = null,
    ) {}

    public function withFilters(SearchFilters $filters): self
    {
        return new self($filters, $this->semanticText, $this->parsedByLlm, $this->failure, $this->nearMetroM);
    }
}
