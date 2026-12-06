// Генерація оголошень (День 23): POST → 202 + токен, далі опитування GET до completed/failed.
// Те саме, що робить фронт, коли WebSocket недоступний. Міряє не лише HTTP, а й «скільки людина чекає
// результату» (generation_time_to_completed) — це вже про чергу RabbitMQ і кількість воркерів.
// Fake-драйвер: текст миттєвий, тож час до completed = черга + накладні витрати воркера (Reverb-бродкаст, БД).
import http from 'k6/http';
import { sleep } from 'k6';
import { Counter, Rate, Trend } from 'k6/metrics';
import { BASE, JSON_HEADERS, expectStatus, listingIds, pick, stagesFromEnv, summaryTo } from './lib/common.js';

const timeToCompleted = new Trend('generation_time_to_completed', true);
const completed = new Rate('generation_completed');
const inProgress = new Counter('generation_conflict_409');

export const options = {
    scenarios: {
        generation: {
            executor: 'ramping-arrival-rate',
            startRate: 1,
            timeUnit: '1s',
            preAllocatedVUs: 30,
            maxVUs: 200,
            stages: stagesFromEnv('30s:2,2m:5,30s:0'),
        },
    },
    summaryTrendStats: ['avg', 'min', 'med', 'p(90)', 'p(95)', 'p(99)', 'max'],
    thresholds: {
        // 409 (вже генерується для цієї квартири й платформи) — очікувана відповідь, не помилка.
        http_req_failed: ['rate<0.01'],
        'http_req_duration{name:ads.store}': ['p(95)<500'],
        generation_completed: ['rate>0.99'],
        generation_time_to_completed: ['p(95)<10000'],
    },
};

export function setup() {
    return { ids: listingIds() };
}

http.setResponseCallback(http.expectedStatuses(200, 202, 409));

export default function (data) {
    const started = Date.now();
    const res = http.post(`${BASE}/api/listings/${pick(data.ids)}/ads`, JSON.stringify({ platform: pick(['olx', 'rieltor']) }), {
        headers: JSON_HEADERS,
        tags: { name: 'ads.store' },
    });
    if (res.status === 409) {
        inProgress.add(1);

        return;
    }
    if (!expectStatus(res, 202, 'ads.store')) {
        return;
    }

    const headers = { ...JSON_HEADERS, [res.json('meta.token_header')]: res.json('meta.access_token') };
    const url = `${BASE}/api/listing-ads/${res.json('data.id')}`;
    // Опитування раз на 500 мс, до 60 с: так робить фронт без WebSocket.
    for (let i = 0; i < 120; i++) {
        sleep(0.5);
        const poll = http.get(url, { headers, tags: { name: 'ads.show' } });
        const status = poll.status === 200 ? poll.json('data.status') : null;
        if (status === 'completed' || status === 'failed') {
            completed.add(status === 'completed');
            timeToCompleted.add(Date.now() - started);

            return;
        }
    }
    completed.add(false);
}

export const handleSummary = summaryTo('generation');
