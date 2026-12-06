<?php

declare(strict_types=1);

namespace App\Modules\AI\Enums;

/** Стан запобіжника провайдера. Значення — мітка метрики `dwellio_ai_circuit_state`. */
enum CircuitState: string
{
    /** Норма: виклики йдуть до провайдера, збої рахуються. */
    case Closed = 'closed';

    /** Провайдер «лежить»: виклики не робляться взагалі, пошук деградує миттєво. */
    case Open = 'open';

    /** Пауза минула: один пробний виклик вирішує, закрити запобіжник чи відкрити знову. */
    case HalfOpen = 'half_open';
}
