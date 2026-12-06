<?php

declare(strict_types=1);

use App\Modules\Generation\Enums\AdStatus;
use App\Modules\Generation\Enums\Platform;
use App\Modules\Generation\Jobs\GenerateListingAdJob;
use App\Modules\Listings\Jobs\IndexListingEmbedding;
use App\Modules\Listings\Models\Listing;
use Illuminate\Queue\Middleware\WithoutOverlapping;
use Illuminate\Support\Facades\Cache;

/*
 * [qa] День 25: дублікати в черзі, коли ПЕРША копія ще працює.
 *
 * Послідовні дублікати (запис уже completed/failed, ембединг уже є) покриті в GenerateListingAdTest та
 * IndexListingEmbeddingJobTest. Тут — паралельні: RabbitMQ повторно віддає повідомлення, бо воркер
 * «зник» для брокера (обрив з'єднання, heartbeat), хоча процес живий і ще стрімить. Друга копія має
 * повернутись у чергу (release), а не запустити другий платний стрім у той самий канал браузера.
 *
 * «Перший воркер» моделюємо тримаючи той самий замок, що бере WithoutOverlapping (ключ — з самого middleware,
 * а не скопійований рядок), а другу копію женемо повним шляхом воркера: dispatchSync → middleware → handle.
 */

/** Ключ замка, яким middleware Job-а серіалізує обробку, — щоб тест не залежав від внутрішнього формату. */
function overlapLockKey(object $job): string
{
    $middleware = collect($job->middleware())->first(fn (object $m): bool => $m instanceof WithoutOverlapping);
    assert($middleware instanceof WithoutOverlapping);

    return $middleware->getLockKey($job);
}

it('releases a concurrent duplicate of an ad generation instead of starting a second paid stream', function (): void {
    $ad = createAd();
    $firstWorker = Cache::lock(overlapLockKey(new GenerateListingAdJob($ad->id)), 300);
    expect($firstWorker->get())->toBeTrue();

    GenerateListingAdJob::dispatchSync($ad->id);

    expect(fakeTextStream()->calls())->toBe([])
        // Запис не чіпали: attempt не збільшено, браузер не отримав `ad.started` від дубліката.
        ->and($ad->refresh()->status)->toBe(AdStatus::Queued)
        ->and($ad->attempt)->toBe(0);

    // Перший воркер завершився — наступна доставка (той самий release з затримкою) відпрацьовує нормально.
    $firstWorker->release();
    fakeTextStream()->pushText(validAdText());

    GenerateListingAdJob::dispatchSync($ad->id);

    expect($ad->refresh()->status)->toBe(AdStatus::Completed)
        ->and($ad->attempt)->toBe(1)
        ->and(fakeTextStream()->calls())->toHaveCount(1);
});

it('releases a concurrent duplicate of an embedding job without calling the provider', function (): void {
    $listing = Listing::factory()->active()->create();
    $before = fakeEmbeddingClient()->callCount();
    $firstWorker = Cache::lock(overlapLockKey(new IndexListingEmbedding($listing->id)), 300);
    expect($firstWorker->get())->toBeTrue();

    IndexListingEmbedding::dispatchSync($listing->id);

    expect(fakeEmbeddingClient()->callCount())->toBe($before);
    $this->assertDatabaseMissing('listing_embeddings', ['listing_id' => $listing->id]);

    $firstWorker->release();
});

it('uses one lock per ad: a busy ad does not block generation of another', function (): void {
    $busy = createAd();
    $other = createAd(token: 'other-token', overrides: ['platform' => Platform::Rieltor]);
    Cache::lock(overlapLockKey(new GenerateListingAdJob($busy->id)), 300)->get();
    fakeTextStream()->pushText(validAdText());

    GenerateListingAdJob::dispatchSync($other->id);

    expect($other->refresh()->status)->toBe(AdStatus::Completed)
        ->and($busy->refresh()->status)->toBe(AdStatus::Queued);
});
