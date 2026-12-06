// CRUD квартир (День 23): create → show → update → list → delete в одній ітерації.
// Запис = PostgreSQL + подія індексації → Job ембедингу в RabbitMQ (воркер наздоганяє у фоні).
// Потрібен DEMO_MODE=false (overlays/loadtest), інакше запис → 403 demo_read_only.
import http from 'k6/http';
import { BASE, JSON_HEADERS, expectStatus, pick, stagesFromEnv, summaryTo } from './lib/common.js';

const DISTRICTS = ['holosiivskyi', 'darnytskyi', 'desnianskyi', 'dniprovskyi', 'obolonskyi', 'pecherskyi',
    'podilskyi', 'sviatoshynskyi', 'solomianskyi', 'shevchenkivskyi'];

export const options = {
    scenarios: {
        crud: {
            executor: 'ramping-arrival-rate',
            startRate: 1,
            timeUnit: '1s',
            preAllocatedVUs: 30,
            maxVUs: 200,
            // Одна ітерація = 5 HTTP-запитів: 10 іт/с ≈ 50 RPS.
            stages: stagesFromEnv('30s:5,2m:10,30s:0'),
        },
    },
    summaryTrendStats: ['avg', 'min', 'med', 'p(90)', 'p(95)', 'p(99)', 'max'],
    thresholds: {
        http_req_failed: ['rate<0.01'],
        'http_req_duration{name:listings.store}': ['p(95)<500'],
        'http_req_duration{name:listings.show}': ['p(95)<300'],
        'http_req_duration{name:listings.index}': ['p(95)<300'],
    },
};

function payload(suffix) {
    const floorsTotal = 5 + Math.floor(Math.random() * 20);

    return JSON.stringify({
        title: `k6 квартира ${suffix}`,
        description: 'Навантажувальний тест: світла квартира, тихий двір, поруч метро і парк.',
        price_uah: 8000 + Math.floor(Math.random() * 40000),
        rooms: 1 + Math.floor(Math.random() * 3),
        area_m2: 30 + Math.floor(Math.random() * 60),
        floor: 1 + Math.floor(Math.random() * floorsTotal),
        floors_total: floorsTotal,
        district: pick(DISTRICTS),
        address: `вул. Навантажувальна, ${suffix}`,
        pets_allowed: Math.random() < 0.5,
        furnished: Math.random() < 0.5,
        // active: чернетку show віддає 404 і не індексує — це був би не той шлях, що в житті.
        status: 'active',
    });
}

export default function () {
    const suffix = `${__VU}-${__ITER}`;
    const created = http.post(`${BASE}/api/listings`, payload(suffix), { headers: JSON_HEADERS, tags: { name: 'listings.store' } });
    if (!expectStatus(created, 201, 'store')) {
        return;
    }
    const id = created.json('data.id');

    expectStatus(http.get(`${BASE}/api/listings/${id}`, { headers: JSON_HEADERS, tags: { name: 'listings.show' } }), 200, 'show');
    expectStatus(http.put(`${BASE}/api/listings/${id}`, payload(`${suffix}-upd`), { headers: JSON_HEADERS, tags: { name: 'listings.update' } }), 200, 'update');
    expectStatus(http.get(`${BASE}/api/listings?page=${1 + Math.floor(Math.random() * 5)}`, { headers: JSON_HEADERS, tags: { name: 'listings.index' } }), 200, 'index');
    // Прибираємо за собою: база стенду не росте від прогону до прогону.
    expectStatus(http.del(`${BASE}/api/listings/${id}`, null, { headers: JSON_HEADERS, tags: { name: 'listings.destroy' } }), 204, 'destroy');
}

export const handleSummary = summaryTo('crud');
