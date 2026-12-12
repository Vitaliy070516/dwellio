# Ранбук: observability (День 19)

Що дивитися, де і що робити, коли спрацював алерт. Стек — Prometheus + Loki + Alloy + Grafana у профілі `obs` файлу `compose.prod.yaml` (ADR-006: retention 72 год, ≈ 384 МБ).

```
                ┌────────────── мережа obs (internal, без виходу назовні) ──────────────┐
браузер ──443──▶ Caddy ──┐                                                               │
                │ :9180 ◀┼── Prometheus ──scrape 30s──▶ /caddy/metrics (latency, коди)   │
                │        │                      ├────▶ /metrics → php-fpm ($, токени, кеш)
                │        │                      ├────▶ rabbitmq:15692 (черги, DLQ, опитування)
                │        │                      └────▶ redis-exporter, postgres-exporter │
                │ docker logs ◀─ docker-proxy (лише GET) ◀─ Alloy ──push──▶ Loki          │
                │                                         Grafana ◀── Prometheus + Loki  │
                └───────────────────────────────── 127.0.0.1:3000 ◀── SSM port forwarding ┘
```

Назовні не відкрито нічого: `/metrics` на 443 → 404, Grafana слухає лише loopback сервера, Security Group — як і раніше, лише 80/443.

## 1. Локально

```bash
make prod-up
```

Grafana — http://localhost:3000, користувач `admin`, пароль — `GRAFANA_ADMIN_PASSWORD` з `.env.prod.secrets`. Дашборд: **Dwellio → Dwellio — overview**.

Перевірити конфіги й unit-тести алертів (те саме робить CI):

```bash
make obs-check
```

## 2. На сервері: Grafana через SSM port forwarding

Без SSH, без відкритого порту 3000 і без публічної адреси Grafana. Потрібен [Session Manager plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html) і профіль `dwellio-owner`:

```bash
aws ssm start-session --profile dwellio-owner --region eu-north-1 --target "$(terraform -chdir=terraform/envs/prod output -raw instance_id)" --document-name AWS-StartPortForwardingSession --parameters '{"portNumber":["3000"],"localPortNumber":["3000"]}'
```

Поки сесія відкрита — http://localhost:3000 на ноутбуці. Пароль адміністратора — у SSM Parameter Store (з Дня 21): `aws ssm get-parameter --with-decryption --name /dwellio/prod/GRAFANA_ADMIN_PASSWORD --profile dwellio-owner`.

*Як розповідати на співбесіді:* «Панель моніторингу — теж поверхня атаки. Вона не в інтернеті: доступ лише через IAM + SSM, з аудитом у CloudTrail, як і shell».

## 3. Дашборд: що на ньому

| Ряд | Звідки | Головне питання |
|---|---|---|
| FinOps | `/metrics` (лічильники Redis, ті самі, що блокує `TokenBudget`) | Скільки $ сьогодні від денної стелі? Hit rate кешу пошуку? |
| SLO (День 27, верхній ряд) | recording rules `dwellio:slo_*` | Burn rate за 3 дні; частки 5xx і повільних (5 хв / 1 год) проти порогу page |
| HTTP | Caddy | RPS за кодами, p50/p95/p99 (без WebSocket `101`), частка 5xx |
| Queues | `rabbitmq_prometheus` (`/metrics/detailed`) | Черги, DLQ, чи живі воркери (опитування/с) |
| SLI from logs | Loki (`| json`) | p95 часу до першого токена, частка невдалих генерацій, частка деградованих пошуків і причини |
| Data stores | експортери | Redis до `maxmemory` за `role` (стан — noeviction!, кеш — витіснення/с), з'єднання Postgres до 30, версія застосунку |

Мітки в Loki — лише `service`, `level`, `project`. Поля контексту (`ad_id`, `outcome`, `duration_ms`) розбираються під час запиту: `{service="worker-generation"} |= "ad generation attempt" | json`.

## 4. Алерти і що робити

Правила — `docker/prometheus/rules/{dwellio,slo}.yml`, тести — `docker/prometheus/tests/{dwellio,slo}_test.yml`. Видно в Grafana (**Alerting → Alert rules**, джерело Prometheus). Доставки поки немає — див. «Known issues» Дня 19 у `docs/architecture.md`.

| Алерт | Що означає | Що робити |
|---|---|---|
| `DwellioAiDailySpendHigh` | > 80% денної $-стелі. На 100% платні виклики блокуються до 00:00 UTC | `ai:usage` — хто їсть (генерація?). Бот → знизити `DEMO_GENERATION_RATE_PER_DAY`. Легітимний трафік → свідомо підняти `AI_BUDGET_USD_DAILY` |
| `DwellioAiMonthlySpendHigh` | > 80% місячної стелі | Те саме + звірити з бюджетами AWS / консолями Anthropic і Voyage |
| `DwellioDeadLetterQueueNotEmpty` | Job вичерпала ретраї | Причина — у Loki: `{service=~"worker-.+"} | level="ERROR"`. Після фіксу — перекинути повідомлення назад або очистити (див. нижче) |
| `DwellioQueueWorkerAbsent` | 10 хв ніхто не опитує чергу | `docker compose ps`, логи воркера; `docker compose restart worker-generation` |
| `DwellioSloAvailabilityFastBurn` / `…SlowBurn` (page) | Бюджет доступності 99.5% горить у 14.4× (1 год + 5 хв) або 6× (6 год + 30 хв). Замінив поріг «> 5% 5xx» (День 27, [`docs/sre.md`](../sre.md)) | Спершу відкат, якщо збіглося з деплоєм (`scripts/rollback.sh`). Далі логи `app` і `web`; 502/504 без логів Laravel = php-fpm не відповідає (ліміт `max_children`?) |
| `DwellioSloLatencyFastBurn` / `…SlowBurn` (page) | > 14.4% / 6% запитів повільніші за 2.5 с | Черга php-fpm (`max_children`), CPU Postgres на пошуку, затримка AI при відкритому bulkhead — [`load-testing.md`](../load-testing.md), розділ 7 |
| `DwellioSlo*BudgetBurn` (ticket) | Бюджет витрачається швидше, ніж накопичується (3 дні + 6 год) | Не терміново: розібрати в робочий час, що з'їдає бюджет; політика — [`docs/sre.md`](../sre.md), розділ 2 |
| `DwellioRedisMemoryHigh` | Redis «стану» (`role="state"`, noeviction) > 80% `maxmemory`. Кеш (`role="cache"`, allkeys-lru) на 100% — норма | `redis-cli --bigkeys`; у стані не має бути кешу — шукати ключі без TTL |
| `DwellioRedisStateDown` (critical) | Експортер живий, Redis стану — ні (`redis_up = 0`): бюджет AI, rate limit і запобіжник без сховища | `dc ps redis`, `dc logs --tail=50 redis`; OOM-kill — `docker inspect … .State.OOMKilled` |
| `DwellioRedisCacheDown` | Кеш пошуку лежить 5 хв: пошук працює, але кожен запит знову платить за LLM і ембединг | `dc restart redis-cache` (без даних — це лише кеш); стежити за `DwellioAiDailySpendHigh` |
| `DwellioPostgresConnectionsHigh` | > 80% з 30 з'єднань | Хто тримає: `pg_stat_activity`; зависли воркери? |
| `DwellioScrapeTargetDown` | Prometheus не бачить ціль | Контейнер живий? Для `app` — ще й php-fpm за Caddy |
| `DwellioMetricsCollectorFailing` | `/metrics` живий, але колектор модуля падає | Майже завжди Redis; рядок `metrics collector failed` у логах `app` |
| `DwellioBackupFailed` / `DwellioBackupStale` / `DwellioBackupNeverRan` | Бекап упав / немає успіху > 26 год / не було жодного (День 20) | [Ранбук бекапів](backup-restore.md), розділ 3 |

**DLQ вручну** (на проді немає `rabbitmq-management`, тому через застосунок):

```bash
docker compose -p dwellio -f compose.prod.yaml --env-file .env.prod --env-file /run/dwellio/secrets.env exec app php artisan tinker --execute "echo Illuminate\Support\Facades\Queue::connection('rabbitmq')->size('generation.failed');"
```

```bash
docker compose -p dwellio -f compose.prod.yaml --env-file .env.prod --env-file /run/dwellio/secrets.env exec app php artisan tinker --execute "Illuminate\Support\Facades\Queue::connection('rabbitmq')->purge('generation.failed');"
```

Генерацію перезапускає сам користувач кнопкою (запис уже `failed`), тож повідомлення з DLQ генерації зазвичай просто видаляються. Ембединги — `php artisan listings:reindex` після фіксу.
