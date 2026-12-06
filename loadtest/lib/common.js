// Спільне для всіх k6-сценаріїв (День 23). Запуск — лише через scripts/loadtest.sh / make load-*:
// k6 працює в контейнері в мережі k3d і ходить на Ingress за іменем dwellio.localhost.
import http from 'k6/http';
import { check } from 'k6';

export const BASE = (__ENV.BASE_URL || 'http://dwellio.localhost').replace(/\/$/, '');

export const JSON_HEADERS = { 'Content-Type': 'application/json', Accept: 'application/json' };

// Запити «як від людей»: різна довжина, район, ціна, тварини, метро. 12 штук — після першого
// проходу всі вони в кеші розбору й ембедингу (сценарій «з кешем»).
export const QUERIES = [
    'тихо, біля метро, можна з котом',
    'однокімнатна на Оболоні до 15000',
    'двокімнатна з меблями Печерськ',
    'квартира для сім\'ї з дитиною біля парку',
    'недорого Троєщина',
    'студія біля метро Лук\'янівська',
    'з собакою, Голосіїв, до 20 тисяч',
    'трикімнатна з ремонтом Поділ',
    'біля КПІ для студента',
    'новобудова Осокорки з паркінгом',
    'центр, вид на Дніпро, з балконом',
    'Святошин, тихий район, без меблів',
];

// Слова для унікальних запитів (сценарій «без кешу»): комбінація + номер = новий ключ кешу щоразу.
const WORDS = ['тихо', 'метро', 'кіт', 'балкон', 'ремонт', 'парк', 'меблі', 'Оболонь', 'Поділ', 'студія', 'дешево', 'центр'];

export function pick(items) {
    return items[Math.floor(Math.random() * items.length)];
}

// «Довгий хвіст» обмеженої кардинальності: POOL різних запитів (за замовчуванням 1000 із 12³ = 1728 комбінацій).
// Спершу це промахи кешу, далі — дедалі більше влучань, як у живому трафіку. На відміну від uniqueQuery()
// не забиває Redis (≈ 33 КБ на запит, noeviction): 1000 запитів ≈ 35 МБ із 96.
export function longTailQuery() {
    const n = Math.floor(Math.random() * Number(__ENV.POOL || 1000));

    return `${WORDS[n % 12]} ${WORDS[Math.floor(n / 12) % 12]} ${WORDS[Math.floor(n / 144) % 12]}`;
}

export function uniqueQuery() {
    return `${pick(WORDS)} ${pick(WORDS)} ${pick(WORDS)} ${__VU}x${__ITER}x${Date.now() % 100000}`;
}

export function searchUrl(q) {
    return `${BASE}/api/search?q=${encodeURIComponent(q)}`;
}

// Ідентифікатори опублікованих квартир (перші 5 сторінок по 20). Викликається в setup(): один раз на прогін.
export function listingIds() {
    const ids = [];
    for (let page = 1; page <= 5; page++) {
        const res = http.get(`${BASE}/api/listings?page=${page}`, { headers: JSON_HEADERS, tags: { name: 'setup' } });
        if (res.status !== 200) {
            throw new Error(`GET /api/listings?page=${page} → ${res.status}. Стек піднято? Дані засіяно (make k8s-seed)?`);
        }
        for (const item of res.json('data')) {
            ids.push(item.id);
        }
    }
    if (ids.length === 0) {
        throw new Error('Немає квартир: make k8s-seed');
    }

    return ids;
}

export function expectStatus(res, expected, label) {
    return check(res, { [`${label} → ${expected}`]: (r) => r.status === expected });
}

// Сходинки навантаження з env: STAGES="30s:5,2m:20,1m:0" (тривалість:цільовий RPS).
export function stagesFromEnv(fallback) {
    const raw = __ENV.STAGES || fallback;

    return raw.split(',').map((part) => {
        const [duration, target] = part.split(':');

        return { duration, target: Number(target) };
    });
}

// Підсумок прогону: стандартний текст у stdout + JSON у каталог результатів (scripts/loadtest.sh монтує /results).
export function summaryTo(name) {
    return function handleSummary(data) {
        return {
            stdout: textSummary(data),
            [`/results/${name}-summary.json`]: JSON.stringify(data, null, 2),
        };
    };
}

// Компактний підсумок по сценаріях і ендпоінтах без зовнішніх модулів (jslib з інтернету не тягнемо).
function textSummary(data) {
    const lines = ['', `== ${new Date().toISOString()} ==`];
    for (const [name, metric] of Object.entries(data.metrics).sort(([a], [b]) => a.localeCompare(b))) {
        if (!name.startsWith('http_req_duration{') && name !== 'http_req_duration' && !name.startsWith('generation_')
            && !name.startsWith('http_req_failed') && name !== 'http_reqs' && !name.startsWith('iterations')
            && name !== 'checks' && !name.startsWith('search_')) {
            continue;
        }
        const v = metric.values;
        if (metric.type === 'trend') {
            lines.push(`${name}: avg=${v.avg.toFixed(1)} p50=${v.med.toFixed(1)} p90=${v['p(90)'].toFixed(1)} p95=${v['p(95)'].toFixed(1)} p99=${(v['p(99)'] ?? 0).toFixed(1)} max=${v.max.toFixed(1)} ms`);
        } else if (metric.type === 'rate') {
            lines.push(`${name}: ${(v.rate * 100).toFixed(2)}%`);
        } else if (metric.type === 'counter') {
            lines.push(`${name}: ${v.count} (${v.rate.toFixed(1)}/s)`);
        }
    }
    const failed = Object.entries(data.metrics).filter(([, m]) => m.thresholds && Object.values(m.thresholds).some((t) => !t.ok));
    lines.push(failed.length === 0 ? 'thresholds: OK' : `thresholds FAILED: ${failed.map(([n]) => n).join(', ')}`);

    return `${lines.join('\n')}\n`;
}
