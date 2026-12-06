<?php

declare(strict_types=1);

namespace App\Modules\AI\Contracts;

/**
 * Ембединг пошукового запиту на гарячому шляху HTTP: короткий таймаут, circuit breaker і bulkhead.
 * Окремий контракт, а не той самий EmbeddingClient, бо в індексації (воркер черги) потрібна протилежна
 * поведінка: довгий таймаут і retry, а не миттєва відмова. Тип у конструкторі каже, яку поведінку отримаєш.
 */
interface QueryEmbeddingClient extends EmbeddingClient {}
