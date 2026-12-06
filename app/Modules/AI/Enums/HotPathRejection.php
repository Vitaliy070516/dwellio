<?php

declare(strict_types=1);

namespace App\Modules\AI\Enums;

/** Чому виклик AI на гарячому шляху відхилено ДО звернення до провайдера. Мітка метрики. */
enum HotPathRejection: string
{
    /** Запобіжник відкритий (або пробний виклик half-open уже робить інший запит). */
    case CircuitOpen = 'circuit_open';

    /** Усі слоти bulkhead цього інстансу зайняті: стільки воркерів уже чекають на AI. */
    case BulkheadFull = 'bulkhead_full';
}
