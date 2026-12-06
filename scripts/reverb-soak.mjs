// Soak-тест Reverb (День 25, [qa]): чи повертає довгоживучий процес пам'ять після хвиль з'єднань.
//
// Кожен цикл: відкрити N WebSocket-з'єднань (протокол Pusher), підписати кожне на канал, дочекатися
// pusher_internal:subscription_succeeded, потримати, закрити всі. Між циклами scripts/reverb-soak.sh
// знімає RSS контейнера Reverb: якщо після закриття з'єднань пам'ять щоразу росте — це витік.
//
// Запуск — усередині контейнера (node 24, глобальний WebSocket), з тієї ж мережі Docker, що й Reverb:
//   node scripts/reverb-soak.mjs <ws-url> <app-key> <connections> [holdMs]
// Вивід — один JSON-рядок: скільки відкрилось / підписалось / впало.

const [url, key, countArg, holdArg] = process.argv.slice(2);
if (!url || !key || !countArg) {
    console.error('usage: node scripts/reverb-soak.mjs <ws-url> <app-key> <connections> [holdMs]');
    process.exit(2);
}

const count = Number(countArg);
const holdMs = Number(holdArg ?? 2000);
const endpoint = `${url.replace(/\/$/, '')}/app/${encodeURIComponent(key)}?protocol=7&client=js&version=8.4.0`;

function connect(i) {
    return new Promise((resolve) => {
        const ws = new WebSocket(endpoint);
        const timer = setTimeout(() => resolve({ ws, ok: false, error: 'timeout' }), 10_000);

        ws.addEventListener('message', (event) => {
            const msg = JSON.parse(String(event.data));
            if (msg.event === 'pusher:connection_established') {
                // Публічний канал: підписка без /broadcasting/auth — міряємо сам Reverb, а не PHP-FPM.
                ws.send(JSON.stringify({ event: 'pusher:subscribe', data: { channel: `soak.${i % 50}` } }));
            } else if (msg.event === 'pusher_internal:subscription_succeeded') {
                clearTimeout(timer);
                resolve({ ws, ok: true });
            } else if (msg.event === 'pusher:error') {
                clearTimeout(timer);
                resolve({ ws, ok: false, error: msg.data?.message ?? 'pusher:error' });
            }
        });
        ws.addEventListener('error', () => {
            clearTimeout(timer);
            resolve({ ws, ok: false, error: 'socket error' });
        });
    });
}

const started = Date.now();
const results = [];
// Батчами по 100: не DoS-имо власний стенд відкриттям тисячі сокетів за одну мілісекунду.
for (let i = 0; i < count; i += 100) {
    const batch = [];
    for (let j = i; j < Math.min(i + 100, count); j++) {
        batch.push(connect(j));
    }
    results.push(...(await Promise.all(batch)));
}

await new Promise((resolve) => setTimeout(resolve, holdMs));

const closed = results.map(({ ws }) => new Promise((resolve) => {
    if (ws.readyState === WebSocket.CLOSED) {
        resolve();
        return;
    }
    ws.addEventListener('close', () => resolve());
    ws.close(1000);
    setTimeout(resolve, 5_000);
}));
await Promise.all(closed);

const errors = {};
for (const r of results.filter((r) => !r.ok)) {
    errors[r.error] = (errors[r.error] ?? 0) + 1;
}

console.log(JSON.stringify({
    connections: count,
    subscribed: results.filter((r) => r.ok).length,
    errors,
    duration_ms: Date.now() - started,
}));
