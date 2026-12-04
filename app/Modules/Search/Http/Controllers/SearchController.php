<?php

declare(strict_types=1);

namespace App\Modules\Search\Http\Controllers;

use App\Http\Controllers\Controller;
use App\Modules\Search\Actions\SearchListings;
use App\Modules\Search\DTO\SearchResult;
use App\Modules\Search\Http\Requests\SearchRequest;
use App\Modules\Search\Http\Resources\SearchResultResource;
use Illuminate\Support\Facades\Log;

final class SearchController extends Controller
{
    public function __invoke(SearchRequest $request, SearchListings $action): SearchResultResource
    {
        $startedAt = hrtime(true);
        $result = $action->handle($request->queryText(), $request->explicitFilters(), $request->limit());

        self::logServed($result, $startedAt);

        return new SearchResultResource($result);
    }

    /**
     * Один JSON-рядок на пошук → Loki: частка деградованих пошуків і їхні причини (День 19).
     * Лише в HTTP-шарі: `search:eval` викликає ту саму дію сотнями разів і спотворив би SLI.
     * Без тексту запиту: це дані користувача, а для SLI вони не потрібні.
     */
    private static function logServed(SearchResult $result, int|float $startedAt): void
    {
        Log::info('search served', [
            'mode' => $result->mode->value,
            'parsed_by_llm' => $result->query->parsedByLlm,
            'degraded' => $result->query->failure !== null || $result->embeddingFailure !== null,
            'query_parsing_failure' => $result->query->failure?->value,
            'embeddings_failure' => $result->embeddingFailure?->value,
            'results' => count($result->listings),
            'duration_ms' => (int) ((hrtime(true) - $startedAt) / 1_000_000),
        ]);
    }
}
