// Пошук під навантаженням (День 23).
//   MODE=cached   — 12 сталих запитів: розбір LLM і ембединг беруться з Redis, лишається SQL (вектор + FTS + RRF).
//   MODE=uncached — кожен запит унікальний: розбір + ембединг + запис обох у кеш + той самий SQL.
//   MODE=mixed    — 80% із кешу, 20% нових (так виглядає живий трафік: популярні запити повторюються).
// STAGES="1m:10,3m:40,1m:0" — сходинки цільового RPS (open model: k6 тримає темп, навіть коли сервер гальмує).
import http from 'k6/http';
import { Rate } from 'k6/metrics';
import { JSON_HEADERS, QUERIES, expectStatus, pick, searchUrl, stagesFromEnv, summaryTo, uniqueQuery } from './lib/common.js';

const MODE = __ENV.MODE || 'cached';
const degraded = new Rate('search_degraded');

export const options = {
    scenarios: {
        search: {
            // Arrival rate, а не «N віртуальних користувачів у циклі»: при closed model повільний сервер сам
            // зменшує навантаження на себе (VU чекає відповіді) — і p95 виглядає краще, ніж побачать люди.
            executor: 'ramping-arrival-rate',
            startRate: 1,
            timeUnit: '1s',
            preAllocatedVUs: 50,
            maxVUs: 300,
            stages: stagesFromEnv('30s:10,2m:30,1m:30,30s:0'),
        },
    },
    summaryTrendStats: ['avg', 'min', 'med', 'p(90)', 'p(95)', 'p(99)', 'max'],
    thresholds: {
        http_req_failed: ['rate<0.01'],
        // SLO-кандидат для Дня 27: пошук p95 < 500 мс. З кешем — суворіше.
        'http_req_duration{name:search}': [MODE === 'cached' ? 'p(95)<300' : 'p(95)<500'],
        search_degraded: ['rate<0.01'],
    },
};

export function setup() {
    // Прогрів кешу: інакше перші 12 запитів «з кешу» насправді некешовані.
    if (MODE !== 'uncached') {
        for (const q of QUERIES) {
            http.get(searchUrl(q), { headers: JSON_HEADERS, tags: { name: 'setup' } });
        }
    }
}

export default function () {
    const fresh = MODE === 'uncached' || (MODE === 'mixed' && Math.random() < 0.2);
    const res = http.get(searchUrl(fresh ? uniqueQuery() : pick(QUERIES)), {
        headers: JSON_HEADERS,
        tags: { name: 'search', cache: fresh ? 'miss' : 'hit' },
    });

    if (expectStatus(res, 200, 'search')) {
        const d = res.json('meta.degraded');
        degraded.add(d !== null && (d.query_parsing !== null || d.embeddings !== null));
    }
}

export const handleSummary = summaryTo(`search-${MODE}`);
