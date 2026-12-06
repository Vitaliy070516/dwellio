// Змішаний трафік для HPA (День 23): рампа → плато → спад, а scripts/loadtest.sh паралельно пише
// кількість подів web і їхній CPU у CSV. Питання: як швидко HPA додає поди, що в цей час відбувається
// з p95, і чи прибирає він їх після спаду.
// Мікс: 60% пошук (12 популярних запитів + 20% «довгого хвоста» з 1000 варіантів), 40% читання квартир.
// Не uniqueQuery(): 20 нових векторів/с забили б Redis за ~2 хв (перший прогін Дня 23), і тест міряв би Redis.
import http from 'k6/http';
import { BASE, JSON_HEADERS, QUERIES, expectStatus, listingIds, pick, longTailQuery, searchUrl, stagesFromEnv, summaryTo } from './lib/common.js';

export const options = {
    scenarios: {
        mixed: {
            executor: 'ramping-arrival-rate',
            startRate: 1,
            timeUnit: '1s',
            preAllocatedVUs: 100,
            maxVUs: 400,
            stages: stagesFromEnv('2m:60,6m:60,1m:0'),
        },
    },
    summaryTrendStats: ['avg', 'min', 'med', 'p(90)', 'p(95)', 'p(99)', 'max'],
    thresholds: {
        http_req_failed: ['rate<0.01'],
        'http_req_duration{name:search}': ['p(95)<500'],
    },
};

export function setup() {
    for (const q of QUERIES) {
        http.get(searchUrl(q), { headers: JSON_HEADERS, tags: { name: 'setup' } });
    }

    return { ids: listingIds() };
}

export default function (data) {
    const roll = Math.random();
    if (roll < 0.6) {
        const fresh = Math.random() < 0.2;
        const res = http.get(searchUrl(fresh ? longTailQuery() : pick(QUERIES)), {
            headers: JSON_HEADERS,
            tags: { name: 'search', cache: fresh ? 'tail' : 'hot' },
        });
        expectStatus(res, 200, 'search');
    } else if (roll < 0.8) {
        expectStatus(http.get(`${BASE}/api/listings?page=${1 + Math.floor(Math.random() * 5)}`, { headers: JSON_HEADERS, tags: { name: 'listings.index' } }), 200, 'index');
    } else {
        expectStatus(http.get(`${BASE}/api/listings/${pick(data.ids)}`, { headers: JSON_HEADERS, tags: { name: 'listings.show' } }), 200, 'show');
    }
}

export const handleSummary = summaryTo('hpa');
