# Dwellio — AI-помічник для оренди житла в Києві

[![CI](https://github.com/Vitaliy070516/dwellio/actions/workflows/ci.yml/badge.svg)](https://github.com/Vitaliy070516/dwellio/actions/workflows/ci.yml)
![PHP 8.4](https://img.shields.io/badge/PHP-8.4-777BB4)
![Laravel 13](https://img.shields.io/badge/Laravel-13-FF2D20)
![PHPStan max](https://img.shields.io/badge/PHPStan-max-brightgreen)

Пет-проєкт рівня Senior Backend: модульний моноліт на Laravel 13 з двома AI-сценаріями.

1. **Семантичний пошук квартир** за запитом природною мовою — *«тихо, біля метро, можна з котом, до 20 тисяч»*. LLM розкладає запит на жорсткі SQL-фільтри + семантичний залишок, далі hybrid search: `pgvector` (HNSW) + повнотекстовий пошук + `pg_trgm`, злиті через Reciprocal Rank Fusion.
2. **Генерація оголошень для OLX і rieltor.ua** у фоновому воркері зі стрімінгом тексту в браузер через WebSockets (Laravel Reverb).

Головна ідея дизайну: **AI — ненадійна і платна залежність**. Тому кожен виклик LLM має fallback, ретраї з межею, DLQ і бюджет у Redis — у токенах на кожну ціль і в доларах на весь сервіс. Пошук працює навіть тоді, коли AI повністю лежить.

> Статус (2026-12-11): **усі етапи плану завершено, включно з живим прогоном на AWS.** MVP, прод-образ і CI/CD, Terraform, observability, бекапи з перевіреним restore, Kubernetes з HPA під k6, стійкість гарячого шляху, фінальний review, SLO як код і розділ «100×». На EC2: `tf-apply` → деплой → smoke на справжньому домені, CD через GitHub OIDC + SSM з відкатом, бекап у S3 і restore drill — див. [Деплой на AWS](#деплой-на-aws). Інстанс піднімається на час демо і згортається (`make tf-destroy`).
>
> **Куди дивитися:** [SLO, бюджет помилок, RPO/RTO](docs/sre.md) · [що зламається при 100×](docs/scaling-100x.md) · [навантажувальні тести](docs/load-testing.md) · [демо за 5 хвилин](docs/demo.md) · [шпаргалка до співбесіди](docs/interview-cheatsheet.md) · [план](docs/roadmap.md) і [журнал рішень по днях](docs/architecture.md).

## Як це виглядає

| Пошук природною мовою | Генерація оголошення (стрім через WebSocket) |
|---|---|
| [![Пошук: AI розібрав запит на фільтри](docs/screenshots/search.png)](docs/screenshots/search.png) | [![Картка квартири з готовим оголошенням для OLX](docs/screenshots/ad-generation.png)](docs/screenshots/ad-generation.png) |
| LLM розклав *«тихо біля метро, можна з котом, до 20 тисяч»* на фільтри (`≤ 20 000 грн`, `метро ≤ 500 м`, `з тваринами`) і семантичний залишок *«тихо, з котом»*. Бейджі під карткою — якими гілками RRF знайдено квартиру. | Текст іде частинами з воркера через Reverb; після завершення — знімок із БД. На скріншоті — локальна `qwen2.5:3b` (3B параметрів, $0), у проді — Claude. |
| **Деградація замість помилки** | **OpenAPI / Swagger UI** |
| [![Пошук без LLM: жовтий банер і пошук за всім текстом](docs/screenshots/search-degraded.png)](docs/screenshots/search-degraded.png) | [![Swagger UI зі специфікацією Dwellio API](docs/screenshots/api-docs.png)](docs/screenshots/api-docs.png) |
| Модель не відповіла за 10 с (холодний старт Ollama) → пошук не падає: банер пояснює причину (`meta.degraded`), запит шукається за всім текстом через вектор + FTS + trigram. | `http://localhost/docs/api`: специфікація генерується з коду (Scramble), помилки — Problem Details (RFC 9457) з машиночитним `code`; CI падає, якщо закомічений `openapi.json` розійшовся з кодом. |

## Архітектура

```mermaid
flowchart LR
    Browser["Браузер<br/>(Echo)"]

    subgraph App["Laravel 13 — модульний моноліт (один Docker-образ)"]
        API["php-fpm<br/>REST API"]
        Reverb["Reverb<br/>WebSockets"]
        WE["worker:<br/>embeddings"]
        WG["worker:<br/>generation"]
    end

    PG[("PostgreSQL 18<br/>+ pgvector")]
    Redis[("Redis<br/>кеш · rate limit ·<br/>бюджет токенів · pub/sub")]
    MQ[["RabbitMQ<br/>+ DLQ"]]
    LLM["LLM / Embeddings<br/>Ollama (dev) ·<br/>Claude + Voyage (prod)"]

    Browser -- "HTTPS" --> API
    Browser <-- "WSS" --> Reverb
    API -- "SQL + vector" --> PG
    API -- "throttle, cache" --> Redis
    API -- "publish job" --> MQ
    MQ --> WE & WG
    API -- "query → filters" --> LLM
    WE & WG --> LLM
    WE -- "upsert vectors" --> PG
    WG -- "chunks / status" --> Reverb
    Reverb <--> Redis
```

### Генерація оголошення: послідовність

```mermaid
sequenceDiagram
    autonumber
    participant B as Браузер
    participant A as API (php-fpm)
    participant Q as RabbitMQ
    participant W as worker:generation
    participant L as LLM
    participant R as Reverb

    B->>A: POST /api/listings/{id}/ads
    A->>A: throttle (IP, день) + бюджет токенів
    A->>Q: GenerateListingAdJob
    A-->>B: 202 + одноразовий токен
    B->>R: subscribe private-listing-ads.{uuid}
    Q->>W: deliver
    W->>L: stream (max_tokens)
    loop кожні ~100 мс
        L-->>W: дельти тексту
        W->>R: ad.chunk (attempt, seq)
        R-->>B: ad.chunk
    end
    W->>W: валідація → запис у БД, облік токенів
    W->>R: ad.completed
    B->>A: GET /api/listing-ads/{uuid} (джерело істини)
```

### Модулі

| Модуль | Відповідальність | Залежить від |
|---|---|---|
| `Listings` | Квартири: CRUD, індексація ембедингів | — |
| `Search` | Розбір запиту (Structured Output), hybrid search, RRF | `Listings`, `AI\Contracts` |
| `Generation` | Оголошення OLX / rieltor.ua, стрімінг, канали Reverb | `Listings`, `AI\Contracts` |
| `AI` | Контракти над LLM, адаптери `laravel/ai`, Fake-и, бюджет токенів | — |

Межі перевіряються Pest Architecture tests ([`tests/Architecture`](tests/Architecture)): `Search` не імпортує `Generation`, SDK LLM дозволено лише в `App\Modules\AI\Services`.

## Архітектурні рішення (ADR)

| ADR | Рішення | Коротко чому |
|---|---|---|
| [001](docs/adr/001-modular-monolith.md) | Модульний моноліт | Один деплой на 1 ГБ RAM; межі — тестами; масштабуємо процеси |
| [002](docs/adr/002-rabbitmq-for-ai-jobs.md) | RabbitMQ для AI-задач | DLQ, ack, безпечні 3-хвилинні Job-и; ланцюжок таймаутів |
| [003](docs/adr/003-pgvector-hybrid-search.md) | pgvector + RRF | Вектор і `WHERE` в одному SQL, без синхронізації з окремим store |
| [004](docs/adr/004-ai-sdk-choice.md) | Laravel AI SDK за власним контрактом | Ембединги Ollama, Fake-и, usage; SDK замінюється одним адаптером |
| [005](docs/adr/005-reverb-streaming-from-worker.md) | Reverb + стрімінг із воркера | php-fpm не тримає стрім; БД — джерело істини |
| [008](docs/adr/008-redis-state-vs-cache.md) | Redis «стану» і Redis «кешу» окремо | Кардинальність кешу задає користувач: LRU-кеш не може зламати бюджет і rate limit під `noeviction` |

## Стек

**Backend:** PHP 8.4, Laravel 13, Laravel AI SDK, Laravel Reverb · **Дані:** PostgreSQL 18 + pgvector 1.0, Redis, RabbitMQ · **AI:** Ollama (`bge-m3`, `qwen2.5:3b`) локально за $0, Anthropic Claude + Voyage AI у проді, Fake-и в тестах · **Якість:** Pest (Feature / Unit / Architecture), Vitest + jsdom (фронт), PHPStan `level: max`, Pint · **DevOps:** Docker / Sail, GitHub Actions + GitLab CI, Terraform (AWS), k3d + k6 · **Observability:** Prometheus, Loki, Grafana (профіль `obs`).

## Швидкий старт

Потрібні Docker (на Windows — Docker Desktop з WSL2 Integration) і `make`. PHP, Composer і Node локально не потрібні: усе виконується в контейнерах Sail.

```bash
git clone git@github.com:Vitaliy070516/dwellio.git && cd dwellio
```

```bash
cp .env.example .env
```

```bash
docker run --rm -u "$(id -u):$(id -g)" -v "$(pwd):/var/www/html" -w /var/www/html laravelsail/php84-composer:latest composer install --ignore-platform-reqs
```

```bash
make up
```

```bash
./vendor/bin/sail artisan key:generate
```

```bash
./vendor/bin/sail artisan migrate --seed
```

```bash
make queue-setup
```

```bash
make build
```

За замовчуванням усі AI-драйвери — `fake` (детерміновані відповіді, без мережі й витрат). Щоб працювати з реальними моделями локально:

```bash
make up-ollama
```

і в `.env` виставити `AI_EMBEDDING_DRIVER=laravel-ai`, `AI_LLM_DRIVER=laravel-ai`, `AI_GENERATION_DRIVER=laravel-ai` (моделі `bge-m3` і `qwen2.5:3b` треба один раз завантажити в Ollama через `ollama pull`).

Фонові воркери окремими контейнерами:

```bash
make up-workers
```

| Що | Адреса |
|---|---|
| API | `http://localhost/api` |
| Демо: пошук і картка квартири з генерацією (потрібен `make build`) | `http://localhost/` |
| Swagger UI / специфікація | `http://localhost/docs/api` · [`docs/openapi.json`](docs/openapi.json) |
| Health check | `http://localhost/up` |
| RabbitMQ UI | `http://localhost:15672` |

### Публічне демо через Cloudflare Tunnel

```bash
make demo-up
```

Одна команда збирає фронт, кешує конфіг у режимі `DEMO_MODE` (лише читання квартир, жорсткіші ліміти, `APP_DEBUG=false`), проганяє чеклист `demo:check`, прогріває моделі Ollama і відкриває Quick Tunnel (`*.trycloudflare.com`, без акаунта, адреса нова при кожному старті). `.env` не змінюється.

**Демо-посилання:** постійного немає свідомо — Quick Tunnel дає нову адресу при кожному старті, а демо крутиться на ноутбуці з локальною Ollama (пошук ~8 с на CPU). Живе посилання — на запит, на час співбесіди (`make demo-url`). Прод на AWS піднімається на час демо (≈ 10 хв, ≈ $0.7/добу) — див. [Деплой на AWS](#деплой-на-aws).

Повернутися до локальної розробки:

```bash
make demo-down
```

### Приклади API

```bash
curl -s "http://localhost/api/search?q=$(python3 -c 'import urllib.parse;print(urllib.parse.quote("тихо біля метро, можна з котом, до 20 тисяч"))')"
```

```bash
curl -s -X POST http://localhost/api/listings/1/ads -H 'Content-Type: application/json' -d '{"platform":"olx"}'
```

Відповідь пошуку містить `meta.mode` (`hybrid` / `text_only` / `filters_only`), `meta.parsed_by_llm` і `meta.degraded` (`{"query_parsing": "budget_exceeded", "embeddings": null}`) — клієнт бачить не лише режим деградації, а й причину.
Кожна квартира у видачі має `match`: які гілки її знайшли і на якій позиції (`{"matched_by": ["vector", "fts"], "ranks": {"vector": 7, "fts": 2}, "score": 0.047}`).

### Якість пошуку (офлайн-оцінка)

```bash
make search-eval c="--rrf-k=10,30,60 --candidates=20,50,100 --details"
```

На платних моделях (Anthropic / Voyage) команда вимагає `--force`: прогін витрачає спільний денний бюджет AI.

30 еталонних запитів (`resources/eval/search-golden-set.json`) → Recall@10 і MRR@10. На bge-m3 + qwen2.5:3b: **0.993 / 1.000** (базова лінія — 0.527 / 0.833; День 9 — 0.967 / 0.967). Головний виграш дали не параметри RRF, а боротьба з вигаданими фільтрами LLM: temperature 0, few-shot і перевірка, що кожен фільтр має опору в тексті запиту. Останній «нуль» («біля метро Лук'янівська») закрив День 24: «біля метро» тепер м'який буст ранжування, а не `WHERE ≤ 500 м`. Деталі — `docs/architecture.md`, Дні 9 і 24.

## Контроль витрат на AI (FinOps)

Головне правило: **рахунок обмежує застосунок, а не надія.** Розробка і тести коштують $0 (Ollama + Fake-и), а в проді кожен виклик LLM проходить через бюджет у Redis.

### Скільки коштує одна операція (прод: Claude Haiku 5.5 / Sonnet 5.5, Voyage `voyage-4`)

| Операція | Токени (виміряно, `make ai-usage` і лог генерацій) | Вартість | На $1 |
|---|---|---|---|
| Пошук, промах кешу: розбір запиту (Haiku) + ембединг запиту (Voyage) | ~1 000 in / ~70 out + ~10 | **~$0.00014** | ~7 000 пошуків |
| Пошук, повторний запит (кеш розбору і вектора в Redis) | 0 | **$0** | ∞ |
| Генерація оголошення, типова (Sonnet) | ~700 in / ~250 out | **~$0.004** | ~250 оголошень |
| Генерація, найгірший випадок: rieltor.ua, стеля `max_tokens` 1 200, 2 платні спроби | 2 × (700 in / 1 200 out) | **~$0.027** | ~37 оголошень |
| Переіндексація всіх 300 квартир (Voyage) | ~200 на квартиру | **< $0.01** | — |

Токени виміряно на локальних моделях (токенізатор qwen2.5); у Claude українська може давати більше токенів, тож цифри — порядок величини, а не рахунок. Ціни — у [`config/dwellio.php`](config/dwellio.php) (`dwellio.ai.pricing`, перевірено 2026-11-26). Висновок для дизайну: **пошук майже безкоштовний, гроші — у генерації**, тому і ліміти на генерацію жорсткіші, і модель для неї окрема.

### Лінії захисту

| Лінія | Локально | `DEMO_MODE` | Що обмежує |
|---|---|---|---|
| Пошук на IP | 30/хв | 10/хв | Одного клієнта (кожен промах кешу — виклик LLM) |
| Генерація на IP | 5/хв | 2/хв | Спам кнопкою |
| Генерація на IP на день | — | 10 | Одного гостя, що «з'їдає» денну стелю всіх |
| Генерація глобально на день | 200 | 50 | Кількість дорогих операцій |
| Авторизація WebSocket-каналу на IP | 30/хв | 30/хв | Перебір токенів / навантаження на БД |
| **Бюджет токенів** на кожну ціль на день | `embeddings` 2M · `query_parsing` 500K · `generation` 1M | те саме | Реальне споживання, незалежно від кількості запитів |
| **Стеля в $** на всі цілі разом | день $1 · місяць $10 | те саме | Гаманець: токени різних моделей коштують по-різному |

Денні ліміти генерацій рахують лише прийняту роботу (`202`): дешеві `404/409/422` не «спалюють» стелю (знахідка рев'ю Дня 13). Ліміти запитів — у Redis, тож спільні для всіх реплік.

Бюджет живе в декораторах над AI-контрактами (`Budgeted*Client`), тож жоден виклик не може обійти облік — ні в проді, ні в тестах. Окремі бюджети для `embeddings`, `query_parsing`, `generation`: переіндексація не «з'їсть» генерацію. Вартість рахується в мікродоларах цілим `INCRBY` (без похибок float). Локальні Ollama/Fake коштують $0 і $-стелею не блокуються (тож `AI_BUDGET_USD_DAILY=0` — аварійний вимикач лише платних викликів); невідома платна модель рахується за навмисно дорогою fallback-ціною + warning у лог.

**Що відбувається, коли грошей немає:** провайдера не викликаємо. Пошук деградує до SQL/FTS (банер у UI, причина в `meta.degraded`), генерація відповідає `503 ai_budget_exhausted` з `Retry-After` до півночі UTC або до 1-го числа, Job-и йдуть у DLQ без ретраїв.

```bash
make ai-usage
```

```bash
make search-stats
```

`ai-usage` — токени і $ за сьогодні проти стель; `search-stats` — hit rate кешів пошуку (нормалізований ключ: «Тихо, з котом!» = «тихо з котом»).

**Чесні межі:** бюджет м'який — паралельні виклики можуть перевищити ліміт на (воркери × `max_tokens`); $-стеля — запобіжник застосунку, а не білінгу, тому в проді ліміти треба виставити й у консолях Anthropic / Voyage та AWS Budgets — див. [ранбук AWS](docs/runbooks/aws-account-setup.md), крок 4.

## Якість і CI

```bash
make check
```

`make check` = Pint → PHPStan (`max`) → OpenAPI → Pest → JS-тести (Vitest), ті самі стадії в [`.github/workflows/ci.yml`](.github/workflows/ci.yml) і [`.gitlab-ci.yml`](.gitlab-ci.yml) (GitLab Free отримує коміти push-дзеркалом із GitHub Actions — pull-mirroring на Free недоступний). Окремий job перевіряє Terraform (`fmt` + `validate` без AWS-акаунта).

Тести покривають неочевидні збої: падіння LLM посеред стріму, невалідний JSON від моделі, обрив з'єднання без фінальної події, дублікати повідомлень у черзі, недоступність RabbitMQ і Reverb, вичерпаний бюджет токенів.

Довгоживучі процеси перевірено окремо (День 25): тест пам'яті воркера проганяє 200 Job-ів шляхом `queue:work` і вимагає приросту < 1 КБ/Job (виміряно 0; витік історії Fake-клієнтів давав 3 КБ/Job), а `scripts/reverb-soak.sh` — 15 хвиль по 1 000 WebSocket-з'єднань: пам'ять Reverb виходить на плато 89.6 МБ, звідси стеля `REVERB_APP_MAX_CONNECTIONS=1000` під ліміт 128 МБ. Паралельний дублікат повідомлення, поки перша копія ще стрімить, повертається в чергу без виклику LLM (`WithoutOverlapping`).

## Інфраструктура

- **Terraform** ([`terraform/`](terraform)): VPC з однією публічною підмережею без NAT, Security Group лише 80/443 (доступ адміністратора — SSM Session Manager, без SSH), EC2 `t3.small` з IMDSv2 і зашифрованим gp3 ([ADR-006](docs/adr/006-ec2-instance-size.md): RAM процесів виміряно, 1 ГБ не вистачає), Elastic IP, приватний S3-бакет для `pg_dump` (versioning, SSE, lifecycle 30 днів, TLS-only), IAM-роль інстансу з правом лише **писати** бекапи. Remote state — S3 з нативним lock-файлом.
- **Bootstrap акаунта** ([`terraform/bootstrap`](terraform/bootstrap)) — окремий стек, який переживає `destroy` проду: state-бакет (`prevent_destroy`), два бюджети (net-витрати $1 і швидкість витрати кредитів — бюджет за замовчуванням рахує після кредитів і на Free Plan мовчить), IAM-політика Terraform з least privilege і **permissions boundary** (право `CreateRole` без стелі = ескалація до адміна). Доступ — лише `aws login` + MFA, жодних access keys. Те, чого IAM не закриває без AWS Organizations (deployer може дістатися секретів через новий інстанс, `user_data` або trust ролі), ловить алерт CloudTrail trail → EventBridge → email (≈ $0; trail виявився обов'язковим — знайдено наживо на Дні 26).

```bash
make tf-validate
```

- **Прод-образ і стек** ([`Dockerfile`](Dockerfile), [`compose.prod.yaml`](compose.prod.yaml)): multi-stage збірка (296 МБ проти 3.2 ГБ dev-образу), один образ `app` для php-fpm, Reverb і воркерів, `web` — Caddy з автоматичним TLS. PostgreSQL / Redis / RabbitMQ — у мережі `internal` без портів і виходу в інтернет, з паролями; ліміти пам'яті під `t3.small`. Перевірка ззовні — `scripts/smoke.sh` (TLS, WebSocket 101, генерація до `completed` і доставка її подій у підписаний приватний канал — [`smoke-ws.py`](scripts/smoke-ws.py)). Деплой — [ранбук першого деплою](docs/runbooks/first-deploy.md).

```bash
make prod-build prod-up prod-migrate prod-seed prod-smoke
```

- **Бекапи** ([ранбук](docs/runbooks/backup-restore.md)): `pg_dump` щодоби за systemd timer у S3; маніфест (точні рядки по таблицях, розширення, індекси) знімається з того самого снапшота, що й дамп. Restore drill — одноразовий Postgres без мережі, звірка з маніфестом, KNN через HNSW — проганяється в CI на кожному пуші. Алерти «бекап упав / застарів».

```bash
make prod-backup restore-drill
```

- **AWS** — з тижня 3, за [ранбуком безпечного старту](docs/runbooks/aws-account-setup.md): вхід через AWS Builder ID з MFA, ланцюжок ролей без IAM-користувачів і access keys: `dwellio-owner` (bootstrap) → `dwellio-terraform-deployer` (щодня, [ADR-007](docs/adr/007-aws-access-projects-model.md)), ліміти в консолях Anthropic / Voyage, `terraform destroy` після демо.

### Деплой на AWS

```mermaid
flowchart LR
    dev["WSL2<br/>make tf-apply<br/>(deployer, MFA)"] -->|Terraform| aws
    gh["GitHub Actions<br/>push у main"] -->|"OIDC → роль dwellio-ci-github<br/>ssm:SendCommand"| ssm["SSM-документ<br/>dwellio-deploy"]
    gh -->|"образи :git-sha"| ghcr[("GHCR")]
    subgraph aws["AWS eu-north-1 · VPC без NAT"]
        ssm --> ec2["EC2 t3.small · EIP<br/>Caddy TLS · php-fpm · Reverb<br/>воркери · Postgres · Redis · RabbitMQ<br/>Prometheus · Loki · Grafana"]
        ec2 -->|"IMDSv2, роль інстансу"| param[("SSM Parameter Store<br/>/dwellio/prod/*")]
        ec2 -->|"systemd timer, pg_dump"| s3[("S3 бекапи")]
    end
    ghcr -->|pull| ec2
    user(("браузер")) -->|"HTTPS / WSS 443"| ec2
```

Живий прогін (2026-12-11, [журнал Дня 26](docs/architecture.md)): `tf-apply` з першої спроби (31 ресурс, жодного `AccessDenied` у deployer-а), перший деплой через SSM Run Command → `prod-smoke` на `https://<EIP>.sslip.io` (Let's Encrypt, WebSocket 101, генерація до `completed`), бекап у S3 і restore drill із S3 — `PASSED`. 16 контейнерів займають ≈ 1 ГБ із 2 ГБ, swap не використовується — прогноз [ADR-006](docs/adr/006-ec2-instance-size.md) підтвердився із запасом. **CD:** push у `main` → CI → OIDC (без ключів AWS у GitHub) → SSM-документ `dwellio-deploy` ≈ 40 с; деплой, що впав, сам відкочується на останню успішну версію (перевірено: 21 с).

- **Вартість:** ≈ $0.03/год (`t3.small` + публічний IPv4) ≈ **$0.7 на добу**, лише поки інстанс живий; S3, SSM, EventBridge, SNS — у межах Free Tier. Сторож — два AWS Budgets з `terraform/bootstrap`.
- **Згорнути:** `make backup-pull` (копія дампів локально) → `make tf-destroy` (просить ввести ім'я бакета). Bootstrap (state, бюджети, ролі, OIDC) лишається, наступний підйом — `make tf-plan tf-apply` + `scripts/deploy.sh <sha>`, ≈ 10 хв.
- **Що знайшов живий прогін:** плаваючий тег `pgvector:pg18` приніс на сервер мажорну 1.0.0, а drill на ноутбуці — 0.8.7 (звірка розширень із маніфестом впала) → точний тег `1.0.0-pg18-trixie` скрізь, drill бере версію з маніфесту; GitHub видає OIDC `sub` з незмінними ID (`repo:Owner@<id>/repo@<id>:…`) — trust ролі зі старим форматом давав `AccessDenied`; SCP керуючої організації AWS забороняє `us-east-1`, тож IAM-частину алерту M3 у цьому акаунті не створити; а EC2-частина мовчала, доки не додали CloudTrail trail (без нього EventBridge не бачить API-подій) — тепер dry-run `RunInstances` → лист за ≈ 30 с.
- **Kubernetes** ([ранбук](docs/runbooks/k8s-local.md), [`k8s/`](k8s)): k3d у WSL2, Kustomize `base` + overlays `local` / `prod`. php-fpm і Caddy — одним подом (одна версія коду під час rolling update), Reverb і воркери — окремими Deployment-ами з HPA, Postgres / Redis / RabbitMQ — StatefulSet-и з PVC за NetworkPolicy, міграції — Job. `scripts/smoke.sh` проходить через Ingress кластера до генерації `completed`. Секрети в prod-overlay — External Secrets з SSM. Навантаження k6 і HPA під ним — [`docs/load-testing.md`](docs/load-testing.md).

```bash
make k8s-cluster k8s-secrets k8s-images k8s-deploy k8s-seed k8s-smoke
```

## System Design & SRE

Повні версії: [SLO і бюджет помилок](docs/sre.md) · [що зламається при 100×](docs/scaling-100x.md) · [навантажувальні тести](docs/load-testing.md).

**SLO як код** ([`rules/slo.yml`](docker/prometheus/rules/slo.yml), unit-тести promtool у CI, ряд SLO в Grafana):

| SLI (Caddy, без WebSocket і scrape) | SLO, 30 днів | Бюджет |
|---|---|---|
| Відповіді без 5xx | **99.5%** | 3.6 год / міс |
| Відповіді швидші за 2.5 с | **99%** | 1% запитів |

- **Чому 99.5%, а не 99.9%:** один `t3.small` — одна точка відмови; відновлення з бекапу (до 1 год) з'їдає третину бюджету 99.5% і весь бюджет 99.9%. SLO має відповідати архітектурі: 99.9% — це ALB + Multi-AZ, тобто ×5 до вартості.
- **Алерти — multi-window, multi-burn-rate** (14.4× за 1 год + 5 хв, 6× за 6 год + 30 хв → page; 1× за 3 дні → ticket) замість порогу «> 5% 5xx»: будять за швидкістю витрати бюджету, гаснуть за ≈ 5 хв після фіксу, мовчать на мізерному трафіку демо.
- **Чесні межі:** retention Prometheus 72 год (тож найдовше вікно — 3 дні, а не 30), міряємо на сервері (падіння самого EC2 видно лише зовнішньому probe), алерти нікуди не доставляються (немає Alertmanager).

**Бекапи: RPO 24 год, RTO ≤ 30 хв** (виміряно: restore 11.4 с простою + людина; drill у CI на кожен пуш). Наступний крок — PITR через WAL-G у той самий S3 (RPO ≈ 1 хв). Репліка — це HA, а не бекап: вона чесно повторить і `DELETE` без `WHERE`.

**Деградація замість відмови:** LLM недоступна → пошук без LLM; немає ембедингів → FTS + trigram; Reverb недоступний → результат через `GET`; кеш недоступний → пошук без кешу. Гарячий шлях не чекає на мертвого провайдера: таймаут ембедингу 3 с, circuit breaker у Redis, bulkhead 2 з 4 воркерів php-fpm — наживо 6.4 с → 70 мс на запит.

**Виміряна стеля** (k6 у k3d, День 27): **≈ 60–65 RPS змішаного трафіку**, обмежує **PostgreSQL** (≈ 3 ядра, ≈ 75 мс CPU на пошук), а не web — 4 поди по 0.6 ядра, HPA нижче цілі. Под web — 40 RPS (межа `pm.max_children`, не CPU).

**Що зламається при 100×** (500 RPS у піку, 20 000 генерацій і 30 000 квартир):

| # | Що | Чому | Перший крок |
|---|---|---|---|
| 1 | **Гроші й rate limits LLM** | ≈ $260 / день на AI проти сотень доларів на місяць за інфраструктуру | Квоти на користувача, пре-парсер без LLM, prompt caching |
| 2 | **PostgreSQL** | Стеля ≈ 65 RPS; trigram по опису на 30 000 рядків — до 2.9 с | Trigram по словнику слів, PgBouncer, репліки читання |
| 3 | **php-fpm чекає на AI** | 150 некешованих пошуків/с × 0.8 с = 120 воркерів в очікуванні при CPU 15% | Більше `max_children`, Octane з паралельними викликами, KEDA за насиченістю |
| 4 | **Воркери генерації** | ≈ 35 одночасних стрімів у пік; HPA за CPU їх не бачить | KEDA за довжиною черги |
| 5 | **Reverb** | 1 000 з'єднань на процес (виміряно) | `REVERB_SCALING_ENABLED` через Redis pub/sub |

Головний висновок: **HPA за CPU закриває лише останній рядок** — усе вище масштабується архітектурними рішеннями (кеш, I/O, кардинальність, гроші), а не кількістю подів.

**Відомі обмеження:** exactly-once для генерації немає (падіння воркера після відповіді LLM = повторна оплата); бюджет токенів м'який — паралельні виклики можуть перевищити ліміт на (воркери × `max_tokens`).

## Структура

```text
app/Modules/{Listings,Search,Generation,AI}/   # Actions, DTO, Http, Jobs, Models, Contracts, Services
app/Shared/                                    # спільне без залежностей від модулів
tests/{Feature,Unit,Architecture}/
docker/  compose.yaml                          # Sail; profiles: ollama, obs, workers
terraform/{bootstrap,modules,envs/prod}/
deploy/systemd/  scripts/                     # таймер бекапу; deploy, backup, restore drill, smoke
docs/{architecture.md,roadmap.md,sre.md,scaling-100x.md,load-testing.md,demo.md,interview-cheatsheet.md,adr/,runbooks/}
```
