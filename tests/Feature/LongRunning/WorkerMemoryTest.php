<?php

declare(strict_types=1);

use App\Modules\Generation\Jobs\GenerateListingAdJob;
use App\Modules\Listings\Jobs\IndexListingEmbedding;
use App\Modules\Listings\Models\Listing;

/*
 * [qa] День 25: пам'ять довгоживучого воркера. queue:work — один PHP-процес на години (--max-time=3600),
 * тож усе, що накопичується між Job-ами (статичні масиви, singleton-и з історією, слухачі подій),
 * росте до OOM-kill посеред генерації = повторна оплата токенів.
 *
 * Метод: прогріваємо (автозавантаження класів, boot моделей, заповнення обмеженої історії Fake-клієнтів —
 * тому прогрів більший за HISTORY_LIMIT), фіксуємо memory_get_usage після gc, проганяємо ще N Job-ів тим
 * самим шляхом, що й воркер (dispatchSync → middleware → handle), і міряємо приріст на Job.
 *
 * Виміряно (День 25): стабільний стан — 0 Б/Job для обох черг. Без обмеження історії Fake-клієнтів
 * (known issue Дня 23) генерація росла на ≈ 3 КБ/Job, індексація — на ≈ 270 Б/Job. Поріг 1 КБ ловить
 * перше з запасом і не реагує на шум аллокатора PHP.
 *
 * Це не заміна --memory=128 у воркері (страховка від витоків у SDK), а тест на власний код.
 */

const WARMUP_JOBS = 120;
const MEASURED_JOBS = 200;
const MAX_GROWTH_BYTES_PER_JOB = 1024;

/** @param  Closure(int): void  $job */
function memoryGrowthPerJob(Closure $job): float
{
    for ($i = 0; $i < WARMUP_JOBS; $i++) {
        $job($i);
    }

    gc_collect_cycles();
    $before = memory_get_usage();

    for ($i = WARMUP_JOBS; $i < WARMUP_JOBS + MEASURED_JOBS; $i++) {
        $job($i);
    }

    gc_collect_cycles();

    return (memory_get_usage() - $before) / MEASURED_JOBS;
}

it('does not grow memory across ad generations in one worker process', function (): void {
    $listing = Listing::factory()->active()->create();

    $growth = memoryGrowthPerJob(function (int $i) use ($listing): void {
        $ad = createAd($listing, token: "token-{$i}");
        fakeTextStream()->pushText(validAdText(), chunkSize: 16);

        GenerateListingAdJob::dispatchSync($ad->id);

        // Частковий унікальний індекс: наступна генерація тієї ж квартири можлива лише після завершення цієї.
        expect($ad->refresh()->status->isActive())->toBeFalse();
    });

    expect($growth)->toBeLessThan(MAX_GROWTH_BYTES_PER_JOB, sprintf('ad generation grows by %.0f B per job', $growth));
});

it('does not grow memory across embedding jobs in one worker process', function (): void {
    $growth = memoryGrowthPerJob(function (int $i): void {
        $listing = Listing::factory()->active()->create(['description' => "Опис квартири номер {$i}, тихий двір, поруч метро."]);

        IndexListingEmbedding::dispatchSync($listing->id);
    });

    expect($growth)->toBeLessThan(MAX_GROWTH_BYTES_PER_JOB, sprintf('embedding indexing grows by %.0f B per job', $growth));
});
