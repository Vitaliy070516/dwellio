<?php

declare(strict_types=1);

/*
 * Модуль Search (День 25, [qa]): шари контролер → Action → SQL / кеш. Як і в Listings та Generation,
 * Action-и про HTTP не знають — їх кличуть і контролер, і `search:eval`.
 */

arch('Search actions know nothing about HTTP')
    ->expect('App\Modules\Search\Actions')
    ->not->toUse(['Illuminate\Http', 'Illuminate\Foundation\Http', 'App\Modules\Search\Http']);

arch('Search DTOs are immutable')
    ->expect('App\Modules\Search\DTO')
    ->toBeFinal()
    ->toBeReadonly();

arch('Search enums are backed enums')
    ->expect('App\Modules\Search\Enums')
    ->toBeEnums();

arch('Search controllers are thin: SQL lives in actions, not in controllers')
    ->expect('App\Modules\Search\Http')
    ->not->toUse('Illuminate\Support\Facades\DB');

// Пошук лише читає квартири: змінювати їх (і ставити індексацію в чергу) — справа модуля Listings.
// ListingResource Search використовує свідомо: елемент видачі = та сама форма квартири + `match`.
arch('Search reads listings but never runs Listings side effects')
    ->expect('App\Modules\Search')
    ->not->toUse(['App\Modules\Listings\Actions', 'App\Modules\Listings\Jobs', 'App\Modules\Listings\Http\Controllers']);
