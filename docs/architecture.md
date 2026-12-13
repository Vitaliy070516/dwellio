# Перший крок
У ролі **`[architect]`**:
1. Запропонуй високорівневу архітектуру системи (діаграма Mermaid, що показує взаємодію Laravel 13, PostgreSQL+pgvector, RabbitMQ, Redis, Reverb, Grafana Loki, Ollama/Anthropic та хмарної частини AWS EC2 + S3).
2. Склади оптимальну структуру директорій проєкту (модулі Laravel 13 + папки `/docker`, `/terraform`, `/k8s`, `.github/workflows`, `.gitlab-ci.yml`).
3. Розпиши покроковий план задач на **Тиждень 1** для запуску MVP під WSL2 (Ubuntu), включно з інструкцією щодо безпечного старту в AWS Free Tier та налаштування GitLab Mirroring.
---
 
# Dwellio — архітектура v0.2
 
Оновлено: 2026-11-16. Корінь проєкту: `~/projects/test-tasks/ai/dwellio` (у контейнері — `/var/www/html`).
Стек: PHP 8.4, Laravel 13 (вийшла 17.03.2026, мінімум PHP 8.3). Машина розробки: 16 ГБ RAM, Windows 11 + WSL2.
 
## 0. Поправки до початкових припущень
 
1. **AWS Free Tier уже не «12 місяців t2.micro».** Акаунт буде новий, тож діє кредитний Free Plan: $100 при реєстрації + до $100 за ознайомчі завдання, строк — 6 місяців або до вичерпання кредитів, після чого акаунт закривається, якщо не перейти на Paid plan. Висновок: акаунт створюємо на тижні 3–4, коли є що деплоїти.
2. **Pull-mirroring GitHub → GitLab недоступний на GitLab Free** (pull — лише Premium/Ultimate; безкоштовний тільки push з GitLab назовні). Заміна: job у GitHub Actions, який робить `git push` у GitLab після кожного коміту в `main`; GitLab CI стартує від цього пушу.
3. **Повний стек не вміститься в 1 ГБ RAM.** На EC2 йде профіль `prod-light` без локального observability (метрики й логи — у Grafana Cloud Free або лише локально/в k3d). Альтернатива — `t3.small` (2 ГБ) коштом кредитів; ціни перевірити в калькуляторі AWS.
4. **Laravel 13 має власний Laravel AI SDK і вбудовані можливості векторного пошуку.** Вибір «Prism чи Laravel AI SDK» фіксуємо окремим ADR на день 4 (див. розділ 5).
## 1. Високорівнева архітектура
 
```mermaid
flowchart TB
   subgraph Client["Браузер"]
       UI["Blade + Vite + Echo (без SPA)"]
   end
 
   subgraph EC2["AWS EC2 (Docker Compose, prod-light профіль)"]
       NGINX["Nginx / Caddy (TLS)"]
       API["Laravel 13 API (php-fpm)"]
       REVERB["Laravel Reverb (WebSockets)"]
       subgraph Workers["Queue workers"]
           WGEN["worker: listings.generate"]
           WEMB["worker: embeddings.index"]
       end
       PG[("PostgreSQL + pgvector")]
       REDIS[("Redis: cache, rate limit, pub/sub")]
       RMQ[["RabbitMQ + DLQ"]]
   end
 
   subgraph AI["AI провайдери (через Prism)"]
       ANTH["Anthropic Claude (prod)"]
       EMB["Voyage / OpenAI embeddings (prod)"]
       OLLAMA["Ollama (local dev)"]
   end
 
   subgraph Obs["Observability"]
       PROM["Prometheus"]
       LOKI["Grafana Loki"]
       GRAF["Grafana"]
   end
 
   S3[("AWS S3: бекапи pg_dump")]
 
   UI -->|HTTPS REST| NGINX --> API
   UI <-->|WSS| NGINX <--> REVERB
   API -->|SQL + vector search| PG
   API -->|cache, limits| REDIS
   API -->|publish job| RMQ
   RMQ --> WGEN & WEMB
   WGEN -->|stream| ANTH
   WEMB --> EMB
   WGEN & WEMB -.dev.-> OLLAMA
   WGEN -->|HTTP API: chunks/status| REVERB
   REVERB <-->|pub/sub між інстансами| REDIS
   WEMB -->|upsert vectors| PG
   API -->|query → filters, Structured Output| ANTH
   PG -->|cron pg_dump| S3
   API & Workers -->|JSON logs| LOKI
   API & RMQ & PG -->|metrics| PROM
   PROM & LOKI --> GRAF
```
 
## 2. Ключові рішення і trade-offs
 
| Рішення | Чому | Альтернатива і її ціна | При 100× |
|---|---|---|---|
| Модульний моноліт | Один деплой, чіткі межі модулів | Мікросервіси — оверхед без команди | Виносимо воркери й Reverb в окремі поди |
| RabbitMQ для AI-задач | DLQ, routing, ack/retry | Redis-черги простіші й для такого обсягу достатні | Окремі черги + HPA за довжиною черги |
| pgvector (HNSW) | Вектори й SQL-фільтри в одному запиті, одна БД | Qdrant — швидший, але +сервіс і синхронізація | RDS + read replica; після мільйонів векторів — окремий vector store |
| Hybrid search | Вектор + FTS, злиття через RRF, жорсткі фільтри у `WHERE` | Лише вектор — губить точні умови | Кеш ембедингів запитів у Redis |
| Reverb + стрімінг з воркера | HTTP-запит не тримає з'єднання з LLM | SSE простіший, але займає php-fpm воркер на весь стрім | Reverb горизонтально через Redis pub/sub |
 
**Пастки, закладені в дизайн**
 
- **Розмірність ембедингів.** Колонка `vector(N)` фіксована; локальна модель в Ollama і прод-модель мусять мати однакову розмірність (наприклад, `bge-m3` локально і прод-модель на 1024 — перевірити актуальні значення). Поруч із вектором зберігаємо `embedding_model`.
- **Українська в FTS.** Вбудованого словника в Postgres немає: `simple` + `pg_trgm`, семантику закриває вектор.
## 3. Структура директорій
 
```text
dwellio/
├── app/
│   ├── Modules/
│   │   ├── Listings/            # квартири, CRUD, фільтри
│   │   │   ├── Actions/  DTO/  Models/  Http/  Policies/
│   │   ├── Search/              # парсинг запиту, hybrid search, RRF
│   │   │   ├── Actions/  DTO/  Queries/  Http/
│   │   ├── Generation/          # оголошення OLX / rieltor.ua
│   │   │   ├── Actions/  DTO/  Jobs/  Events/  Prompts/  Http/
│   │   └── AI/                  # обгортка над LLM-клієнтом, облік токенів, ліміти
│   │       ├── Contracts/  Services/  Middleware/
│   └── Shared/                  # ValueObjects, Exceptions, Logging
├── config/  database/  routes/
├── tests/
│   ├── Feature/  Unit/  Architecture/
├── docker/
│   ├── php/  nginx/  postgres/  rabbitmq/
│   ├── prometheus/  loki/  grafana/
├── compose.yaml                 # dev через Sail (profiles: obs, ollama)
├── compose.prod.yaml            # prod-light для EC2
├── terraform/
│   ├── modules/{ec2,network,s3_backup,iam}/
│   └── envs/prod/
├── k8s/
│   ├── base/                    # Deployment, Service, Ingress, ConfigMap, PVC, HPA
│   └── overlays/{local,prod}/   # kustomize
├── .github/workflows/{ci.yml,mirror-gitlab.yml}
├── .gitlab-ci.yml
├── docs/{architecture.md,adr/,openapi.json}
├── phpstan.neon  Makefile  README.md
```
 
Межі модулів фіксують Pest Architecture tests: `Search` не імпортує `Generation`, а LLM-клієнт викликається лише з модуля `AI`.
 
## 4. План на тиждень 1 (WSL2 Ubuntu, усі команди — через Sail)

> Огляд усіх 6 тижнів — у [`docs/roadmap.md`](roadmap.md).
 
**День 1 — середовище**
- `.wslconfig` (16 ГБ RAM на машині): `memory=10GB`, `swap=4GB`, `processors` — половина ядер. Windows лишається ~6 ГБ.
- Laravel 13 + Sail у `~/projects/test-tasks/ai/dwellio`; `compose.yaml` з Postgres (`pgvector/pgvector`), Redis, RabbitMQ. Observability та Ollama — в окремих `profiles`.
- Larastan (рівень 8 → max), Pint, Pest, `Makefile`.

**День 2 — CI і дзеркало**
- `ci.yml`: Pint → PHPStan → Pest.
- GitLab Free: порожній проєкт, Project Access Token у GitHub Secrets, `mirror-gitlab.yml` з `git push --force` у GitLab.
- `.gitlab-ci.yml` з тими самими стадіями.

**День 3 — домен**
- Міграції: `listings`, `listing_embeddings` (`vector`, HNSW-індекс, `embedding_model`), сидер на 200–500 квартир.
- CRUD через Actions + DTO, перші Feature-тести.

**День 4 — AI-шар**
- ADR: Prism чи Laravel AI SDK. Драйвер через `.env` (Ollama локально, Fake у тестах).
- Job `IndexListingEmbedding` через RabbitMQ: retry з backoff, DLQ, ідемпотентність за хешем тексту.

**День 5 — пошук**
- `ParseSearchQuery` (Structured Output → DTO фільтрів) + hybrid search з RRF.
- Тести: невалідний JSON від LLM, порожній результат, падіння провайдера → fallback на чисті SQL-фільтри.

**День 6 — генерація і real-time**
- `GenerateListingAd` job → стрімінг → broadcast у приватний канал Reverb (чанки батчами по ~100 мс).
- Мінімальна сторінка з Echo.

*Як реалізовано (2026-11-26):*
- Потік: `POST /api/listings/{id}/ads` → запис `listing_ads` (queued) + Job у черзі `generation` → `202` з одноразовим токеном. Браузер підписується на `private-listing-ads.{uuid}` (guard `ad-token`, `POST /api/broadcasting/auth`), отримує `ad.started` / `ad.chunk` (`attempt`, `seq`) / `ad.completed` / `ad.failed`, фінальний текст бере `GET /api/listing-ads/{uuid}`. Джерело істини — БД, WebSocket нічого не гарантує.
- Воркер публікує події в Reverb через HTTP API (Pusher-протокол); Reverb одразу запущено зі scaling через Redis pub/sub, тож на тижні 4 досить збільшити `replicas`.
- Кожен процес — окремий контейнер: `reverb`, `worker-embeddings`, `worker-generation` (профіль `workers`).
- Ланцюжок таймаутів (має строго зростати, інакше деплой обриває стрім і RabbitMQ доставляє Job повторно = повторна оплата токенів):

| Ланка | Значення |
|---|---|
| LLM (`AI_GENERATION_TIMEOUT`, він же Guzzle `read_timeout` для стрімів) | 180 с |
| `GenerateListingAdJob::$timeout` (`failOnTimeout = true`) | 240 с |
| `queue:work --timeout` | 270 с |
| `stop_grace_period` у Compose / `terminationGracePeriodSeconds` у k8s | 300 с |
| TTL lock `WithoutOverlapping` | 300 с |

- AMQP heartbeat вимкнений навмисно: PHP-воркер синхронно читає стрім і не встигав би відповідати на heartbeat. `consumer_timeout` RabbitMQ (30 хв) > життя Job (15 хв).

*Known issues Дня 6:*
- Ліміти OLX / rieltor.ua у `Platform` не звірені з правилами майданчиків.
- `qwen2.5:3b` погано тримає формат і може вигадувати факти; у UI є попередження «перевірте факти».
- У повідомленнях scaling-каналу Redis Reverb передає серіалізований `Application` **разом із secret** → Redis у проді лише в приватній мережі й із паролем.
- CRUD квартир і запуск генерації без автентифікації (є лише throttle 5/хв на IP і 200/день глобально).
- Exactly-once немає: падіння воркера між відповіддю LLM і записом у БД = повторна оплата.

**День 7 — безпека і документація**
- Rate limiting і облік токенів у Redis, README з діаграмою, ADR-001…004.
- AWS цього тижня — лише підготовка: каркас Terraform (`terraform validate` без акаунта) і чеклист старту на тиждень 3–4.

*Як реалізовано (2026-11-26):*
- **Бюджет токенів:** контракт `AI\Contracts\TokenBudget` + `CacheTokenBudget` (Redis, атомарний `INCRBY`, ключі `ai:tokens:{Y-m-d UTC}:{purpose}:{input|output|calls}`, TTL 3 доби). Окремі денні ліміти на `embeddings` / `query_parsing` / `generation` (`AI_BUDGET_*_DAILY`). Кожен AI-контракт резолвиться в `Budgeted*Client`-декоратор над адаптером або Fake: перевірка ДО виклику, облік ПІСЛЯ. `StructuredOutputClient` тепер повертає DTO `StructuredOutput` з токенами.
- **Поведінка при вичерпанні:** пошук — fallback без LLM / без вектора; `POST /ads` — `503` + `Retry-After` до півночі UTC (перевірка до постановки Job); Job-и генерації та індексації — одразу `failed` без ретраїв (`AdFailure::BudgetExceeded`, DLQ), індексацію наздоганяє `listings:reindex`.
- **Rate limit пошуку:** `throttle:search`, 30/хв на IP (`SEARCH_RATE_PER_MINUTE`). `make ai-usage` — таблиця споживання за день.
- **Terraform:** `terraform/modules/{network,iam,ec2,s3_backup}` + `envs/prod` (S3 backend з `use_lockfile`, AWS Budgets). `make tf-validate` у Docker; job `terraform` у GitHub Actions і GitLab CI.
- **Документи:** ADR-001, 002, 003, 005; README з діаграмами Mermaid.

*Known issues Дня 7:*
- Бюджет м'який («перевірив → викликав → дописав»): перевищення до (одночасні виклики × `max_tokens`). Жорсткий варіант — резервування `max_tokens` до виклику.
- Обірваний стрім токенів не повертає (usage приходить у фінальній події) → такі витрати не потрапляють у лічильник, видно лише в логах спроб.
- ~~Ліміти в токенах, а не в грошах~~ — закрито на Дні 8 (стеля в $).

**Чеклист безпечного старту в AWS (тиждень 3–4, новий акаунт на Free Plan)** — розгорнуто в `docs/runbooks/aws-account-setup.md` (День 15)
1. Реєстрація на Free Plan; root — лише для білінгу, одразу MFA.
2. IAM-користувач із least privilege для Terraform; жодних access keys у root.
3. AWS Budgets: алерт на витрату кредитів (поріг $1 фактичних витрат + алерти на 50/80% кредитів).
4. Remote state Terraform у S3 з шифруванням і versioning.
5. `terraform destroy` після демо, щоб кредитів вистачило на всі 6 місяців.
## 4.1 План на тиждень 2 (дні 8–14): завершення MVP

> DoD тижня (з `docs/roadmap.md`): MVP можна показати з локальної машини через тунель; витрати AI видно в $; OpenAPI/Swagger UI; README v1. AWS — лише на тижні 3.

**День 8 — витрати AI у доларах**
- Таблиця цін моделей у конфігу (USD за 1M токенів input/output), Ollama і Fake — $0.
- Облік вартості кожного виклику в Redis (мікродолари, атомарний `INCRBY`) поруч із токенами.
- Спільна денна і місячна стеля в $ для всіх цілей (запобіжник поверх токенних лімітів); `ai:usage` показує $.

*Як реалізовано (2026-11-26):*
- **Ціни:** `dwellio.ai.pricing` — USD за 1M токенів по ID моделі (Haiku 5.5 $0.10/$0.50, Sonnet 5.5 $2/$10, voyage-4 $0.06). `PriceCatalog` обирає ціну для кожної цілі за `driver/provider/model` один раз на процес: `fake` і `ollama` — $0, невідома платна модель — навмисно дорогий `fallback` ($4/$20) + warning у лог.
- **Облік:** `CacheTokenBudget::record()` додає вартість у мікродоларах (`токени × $/1M` = µ$, ціле число, `INCRBY` без похибок float; округлення вгору). Ключі `ai:cost:{Y-m-d}:{purpose}:usd_micros` (TTL 3 доби) і `ai:cost:{Y-m}:usd_micros` (TTL 40 діб). Читання — одним `MGET` (`Cache::many`).
- **Стелі:** `AI_BUDGET_USD_DAILY` ($1) і `AI_BUDGET_USD_MONTHLY` ($10) — спільні для всіх цілей. Порядок перевірки: токени цілі → місяць → день. Безкоштовні виклики $-стелею не блокуються, тож `0` = аварійний вимикач платних викликів без зупинки локальної Ollama. Виняток той самий (`TokenBudgetExceededException`) з новим полем `limit` (`BudgetLimit`): усі наявні fallback-и працюють без змін, `Retry-After` — до півночі UTC або до 1-го числа.
- **`make ai-usage`:** колонка `cost` по цілях + таблиця «день / місяць проти стелі».

*Known issues Дня 8:*
- Ціни зашиті в конфіг і застаріють — звірка вручну при зміні моделі (дата перевірки в коментарі). Знижки prompt caching / Batch і безкоштовні токени Voyage не враховано → оцінка зверху.
- Обірваний стрім і далі не потрапляє в лічильник (токенів немає → немає й $), див. Known issues Дня 7.
- $-стеля — запобіжник застосунку, а не білінгу: правду показує консоль провайдера, тому ліміти витрат треба також виставити в Anthropic Console / Voyage dashboard (тиждень 3, разом з AWS Budgets).

**День 9 — полірування пошуку**
- Кеш `ParseSearchQuery` і ембедингу запиту вже є (ключ — `mb_strtolower`): нормалізувати ключ глибше (пробіли, пунктуація, порядок слів не чіпаємо) і рахувати hit rate — повторний запит = $0.
- Golden set ~30 запитів + команда `search:eval` (Recall@10, MRR) — підбір `rrf_k` і `candidates` цифрами, а не на око.
- Пояснення збігу у відповіді (`matched_by`: vector / fts / trigram) для демо й дебагу.

*Як реалізовано (2026-11-26):*
- **Ключ кешу:** `QueryNormalizer` (потребує `ext-intl`, оголошено в `composer.json`, щоб образ без нього не зібрався) — NFKC, нижній регістр, 5 варіантів апострофа → `'`, усі тире → `-`, пунктуація → пробіл (крім `' - /` усередині слова чи числа: «п'ять», «1-2», «2/3»), стиснення пробілів. Порядок слів і групування цифр («20 000» ≠ «20000») не чіпаємо: хибне влучання віддає чужі фільтри, а промах коштує соту частку цента. У LLM іде оригінальний текст. Ключ розбору містить `PARSER_VERSION` (промпт + схема + правила grounding).
- **Hit rate:** `SearchCacheStats` — денні лічильники `search:cache:{date}:{parsed_query|query_embedding}:{hits|misses}` (TTL 3 доби, `add` + `INCRBY`, читання одним `MGET`). `make search-stats` показує hit rate за день. `search:eval` облік вимикає, щоб не спотворювати реальну цифру.
- **`matched_by`:** RRF-запит у тому самому проході збирає `json_object_agg(гілка, позиція)`. Кожен елемент `data` отримує `match: {matched_by: [vector, fts, trigram], ranks: {vector: 7, fts: 2}, score}`; у режимі `filters_only` — `null`.
- **Golden set:** `resources/eval/search-golden-set.json`, 30 запитів: сленг, рос./англ., одруківки, збірні назви («лівий берег», «центр»), діапазони цін. Релевантність задано правилом (фільтри + групи слів зі словника `ListingFactory`), а не списком id, тож воно переживає `migrate:fresh --seed`. `make search-eval c="--rrf-k=10,30,60 --candidates=20,50,100 --details"`; метрики: Recall@10 (з обмеженням `min(|R|, k)`) і MRR@10; `--min-mrr` — регресійний поріг. На платних моделях команда відмовляється працювати без `--force`: перший прогін робить до 2 викликів на запит зі спільного з користувачами денного бюджету. Ціну команда бачить через вузький контракт `AI\Contracts\AiPricing` (лише читання), а не через `TokenBudget`, бо записувати витрати можуть лише Budget-декоратори (Architecture test).

*Що показали цифри (bge-m3 + qwen2.5:3b, 275 активних квартир):*

| Крок | Recall@10 | MRR@10 |
|---|---|---|
| Базова лінія (Дні 5–8) | 0.527 | 0.833 |
| + temperature 0 і few-shot у промпті розбору | 0.841 | 0.933 |
| + `FilterGrounding` (фільтр має опору в тексті запиту) | 0.957 | 0.967 |
| + приклади, що не перетинаються з еталоном; межа слова в grounding (після `[review]`) | **0.967** | **0.967** |

*Рядки 2–3 поміряно з few-shot прикладами, які майже дослівно повторювали два запити еталона (знахідка `[review]`). Після заміни прикладів цифри не впали, тож витік їх не завищував, але міряти треба саме так.*

- **`rrf_k` і `candidates` майже не впливають:** на базовій лінії MRR = 0.833 в усіх 20 точках сітки (`rrf_k` 1…100 × `candidates` 10…100), Recall коливається в межах ±0.02. Обидва параметри лишаються з цифрами на підтримку: `rrf_k = 60` (від 30 і вище плато), `candidates = 50` (100 гірше на 0.03: глибокі слабкі кандидати набирають RRF-масу з двох-трьох гілок і витісняють сильні збіги однієї).
- **Справжнє вузьке місце — LLM-парсер.** qwen2.5:3b вигадував `districts: [shevchenkivskyi]` і `rooms` у запитах, де про них ні слова, «до 15 тисяч» робив `price_min`, «5 хвилин пішки» — `price_max: 500`. Вигаданий жорсткий фільтр мовчки викидає з видачі все релевантне. Виправлення: `StructuredOutputAgent` з temperature 0 і `max_tokens` 500 (той самий запит → ті самі фільтри), few-shot приклади, і `FilterGrounding`: район приймається лише тоді, коли його основа є в тексті (укр./рос., відмінки, збірні назви), кімнати, метро, тварини й меблі — коли є ключове слово, ціна — коли збігається з числом у запиті (X або X × 1000). Напрям ціни визначають слова «від/до». Відкинуті поля пишемо в лог (`info`) як сигнал якості моделі.
- **Внесок гілок** (релевантні в топ-10, один результат може мати кілька гілок): vector 243, trigram 165, FTS 134. Кожна гілка щось додає, жодну не можна прибрати без втрат.

*Known issues Дня 9:*
- **Golden set написано тим самим автором, що й виправлення** → ризик підгонки під еталон (дві правки grounding зроблено саме за його провалами). Few-shot приклади навмисно не перетинаються з еталоном (коментар біля `PARSER_VERSION`). Потрібен відкладений набір із запитів реальних користувачів (після демо, День 12+). Дані синтетичні: тексти з шаблонів factory, тож метрики оптимістичніші, ніж на справжніх оголошеннях.
- ~~**«Біля метро Лук'янівська» = 0:**~~ Закрито на Дні 24 (м'який буст, `search:eval` 0.993 / 1.000). Було: «біля метро» → жорсткий фільтр ≤ 500 м, а всі 5 квартир біля цієї станції далі за 550 м. Це питання дизайну, а не баг: відстань до метро варто зробити м'яким бустом ранжування, а не `WHERE`. Кандидат на тиждень 5.
- `PARSER_VERSION` треба піднімати вручну після кожної зміни промпту чи grounding: інакше протягом TTL (1 год) віддаються розбори за старими правилами. Під час розробки на цьому й спіткнулися. Автоматична альтернатива — хеш тексту інструкцій у ключі.
- Grounding — словник основ: новий район чи сленг («Троя», «Лісовий») потребує правки коду. Для Haiku в проді grounding — страховка, а не основний механізм; цифри для Haiku поміряємо на тижні 3, коли з'явиться ключ.
- Облік hit rate додає 4 команди Redis на пошук (`add` + `INCRBY` × 2 кеші). Зараз це непомітно; на тижні 3 — pipeline або Prometheus-лічильники в пам'яті процесу.
- Hit rate рахується за запитами, а не за $: «зекономлені $» потребують середньої ціни виклику (є в `ai:usage`), об'єднаємо в Grafana на тижні 3.

**День 10 — демо-фронт**
- Сторінка пошуку і картка квартири з кнопкою генерації OLX / rieltor.ua (Blade + Vite + Echo, без SPA-фреймворку).
- Видимі стани деградації: «пошук без AI», «бюджет вичерпано», обрив WebSocket → дочитування через `GET`.

*Як реалізовано (2026-11-26):*
- **Шар `App\Web`** (`SearchPageController`, `ListingPageController`) лише компонує модулі: картці квартири потрібні і `Listings`, і `Platform` з `Generation`, а `Listings` за ADR-001 ні від кого не залежить. Architecture tests: жоден модуль не імпортує `App\Web`; сам шар не чіпає `DB`, `AI` і Actions із побічними ефектами.
- **`/` — пошук.** Blade віддає лише форму і `<template>` картки, результати JS бере з публічного `GET /api/search`: демо-фронт є звичайним клієнтом API (той самий контракт піде в OpenAPI на Дні 11). Параметри дублюються в URL (`/?q=…`): видачу можна переслати, «Назад» з картки повертає на неї. Новий пошук скасовує попередній через `AbortController`, щоб повільна стара відповідь не перезаписала свіжу. Показуємо «AI зрозумів: до 20 000 грн · Подільський р-н · за змістом: «…»» і бейджі `matched_by` («за змістом #3», «за словами #10»).
- **`/listings/{id}` — картка.** Дані рендерить Blade (екранування `{{ }}`, тест на XSS), дві кнопки генерації OLX / rieltor.ua. Чернетки, архів і видалені — 404, як в API. `/ads/demo` Дня 6 тепер редиректить на `/`.
- **Причина деградації в API:** `meta.degraded = {query_parsing, embeddings}` зі значеннями `provider_unavailable` / `invalid_output` / `budget_exceeded` / `null` (enum `Search\Enums\DegradationReason`). `mode` каже, *як* виконано пошук, `degraded` — *чому*: `text_only` через бюджет і через падіння провайдера фронт показує по-різному. Кешований розбір під вичерпаним бюджетом деградацією не вважається: LLM не знадобилась.
- **Видимі стани:** пошук — банери `budget` / `no-ai` / `no-semantic` / `filters-only` / `rate-limit` / `error`; генерація — `503` + `Retry-After` = «бюджет вичерпано, спробуйте за N год», `503` без нього = черга недоступна, `409` / `429` / `404`, `failed` з людським текстом за `failure_code`. Бейдж стану WebSocket видно завжди («наживо» / «з'єднання втрачено · дочитую через GET» / «недоступний · оновлення через GET»). Поки WebSocket не підключений, GET-опитування частішає з 10 до 3 с; після перепідключення одразу робимо знімок. Готовий текст можна скопіювати.
- Перевірено на Ollama: перший запит упав на холодному старті qwen (`degraded.query_parsing = provider_unavailable`, пошук відпрацював гібридно без фільтрів), другий розібрано повністю (`filters_only`, 26 с).

*Known issues Дня 10:*
- ~~**JS без тестів.**~~ Закрито на Дні 13: Vitest + jsdom (`tests/js`), без справжнього браузера. У цій сесії сторінки не відкривали в браузері (розширення недоступне), перевірено `curl` + Vite build.
- ~~**Розрізнення помилок генерації за `Retry-After`** — тимчасовий хак.~~ Закрито на Дні 11: фронт розгалужується за `code`.
- ~~**Перезавантаження сторінки губить генерацію:**~~ Закрито на Дні 25 (`sessionStorage`). Було: токен доступу живе лише в пам'яті JS. Можна покласти `{ad_id, token}` у `sessionStorage` (токен відкриває лише одну генерацію), але це ще одне місце для токена → вирішимо разом із `DEMO_MODE`.
- ~~**Холодний старт Ollama тримає `GET /api/search` до ~2 хв.**~~ Для демо закрито на Дні 12: `ai:warmup` у `make demo-up` + `OLLAMA_KEEP_ALIVE=30m`. Сайт обслуговує `artisan serve`, а не php-fpm: `PHP_CLI_SERVER_WORKERS=4`, див. known issues Дня 12.
- `listing.js` важить ~100 кБ (28 кБ gzip) через `pusher-js`; сторінка пошуку Echo не вантажить.

**День 11 — OpenAPI / Swagger UI**
- Генерація специфікації з коду (FormRequest/Resource) + Swagger UI на `/docs/api`.
- Єдиний формат помилок; CI-перевірка, що закомічена специфікація збігається зі згенерованою.

*Як реалізовано (2026-11-26):*
- **Генератор — Scramble** (`dedoc/scramble`): виводить схему з FormRequest-правил, Resource-ів, enum-ів і `throw`/`abort` у контролерах без анотацій-дублікатів (на відміну від `l5-swagger`/swagger-php, де атрибути треба тримати в синхроні з кодом вручну). Де виведення не вистачає — точкові PHPDoc: `@status 201` на `store`, `@var list<SearchHitResource>` на `data` пошуку. Форма елемента видачі тепер окремий `SearchHitResource` (поля квартири + `match`).
- **Єдиний формат помилок — Problem Details (RFC 9457)**, `application/problem+json`: `{type, title, status, detail, code}` + `errors` для 422 (форма Laravel, тож `assertJsonValidationErrors` і фронт працюють без змін). `code` — машиночитний ключ з каталогу `Shared\Http\Problems\ErrorCode` (enum у специфікації): клієнт розгалужується за ним, бо один 503 означає і `ai_budget_exhausted`, і `queue_unavailable`. `type` — URN `urn:dwellio:problem:{code}` (не залежить від хоста). Заголовки винятку (`Retry-After`, `X-RateLimit-*`) зберігаються.
- **Хто що знає:** доменні винятки модулів про HTTP не знають (їх ловлять і Job-и); контролер перекладає їх у `ApiProblem(ErrorCode, detail)`, статус виводиться з коду. `ProblemRenderer` (виклик з `bootstrap/app.php`) рендерить усе інше: валідацію, 404/405/429 фреймворку, 500. Текст непередбаченого винятку назовні лише при `APP_DEBUG`; назва моделі з `ModelNotFoundException` не витікає. Веб-сторінки демо лишаються HTML. Architecture tests: доменні винятки не наслідують `HttpException`, `ApiProblem` живе лише в HTTP-шарі.
- **Специфікація відповідає рендереру:** `ProblemResponseExtension` перекриває вбудовані відповіді Scramble (`{message}`) на `Problem` / `ValidationProblem`, для `ApiProblem` підставляє `code: const` і приклад `detail` саме цього ендпоінту, для `rate_limited` / `ai_budget_exhausted` — заголовок `Retry-After`. `DescribeApi` задає відносний `servers: [/api]` і схеми Problem. `broadcasting/auth` (маршрут фреймворку) зі специфікації виключено, потік токена описано в `info.description`.
- **`/docs/api` — Swagger UI, `/docs/api.json` — закомічений `docs/openapi.json`.** Маршрути Scramble вимкнено: UI не генерує специфікацію на кожен запит (розбір коду — секунди CPU і десятки МБ php-fpm), а показує саме той файл, що пройшов CI. Swagger UI зібрано Vite-ом із npm (`swagger-ui-dist`), а не з CDN: версія в lock-файлі, без стороннього JS.
- **CI (GitHub і GitLab):** `migrate` → `scramble:export` → `git diff --exit-code docs/openapi.json`. Міграції потрібні, бо Scramble бере типи атрибутів моделей зі схеми БД. Перевірено, що файл однаковий при іншому `APP_URL` і іншій (мігрованій) БД. Локально: `make openapi` (згенерувати) і `make openapi-check`; `make check` включає перевірку.

*Known issues Дня 11:*
- **Swagger UI не відкривали в браузері** (розширення недоступне, як і на Дні 10): перевірено `curl` (сторінка, спецфайл, усі формати помилок) і Vite build. JS-гілки за `code` у `search.js` / `ad-generation.js` теж без тестів.
- **Специфікація залежить від БД:** забули міграції в CI — файл вийде іншим і перевірка впаде з незрозумілим diff-ом. Альтернатива — `@property` на моделях замість читання схеми; поки достатньо кроку `migrate`.
- ~~**Кирилиця в `openapi.json` екранується (`\u0413…`):**~~ Закрито на Дні 25 (`openapi:export`). Було: `scramble:export` пише без `JSON_UNESCAPED_UNICODE`, тож diff описів у PR нечитабельний. Варіант — власна команда експорту або англійські описи для публічного API (тиждень 5).
- **503 з двома кодами зливаються в один `anyOf`:** `Retry-After` там позначено не обов'язковим, бо `queue_unavailable` його не має; точність — у тексті опису.
- `ErrorCode` у Shared — єдиний каталог на весь API: новий модульний код = правка Shared. Для моноліту з 3 модулями це простіше, ніж реєстр кодів по модулях.
- Swagger UI важить ~1,6 МБ (450 кБ gzip), вантажиться лише на `/docs/api`. ~~«Try it out» на CRUD працює проти справжньої БД.~~ На демо запис закрито `DEMO_MODE` (День 12, `403 demo_read_only`).

**День 12 — демо-доступ через тунель**
- Cloudflare Tunnel у Compose-профілі `demo`; Reverb (wss) через той самий хост.
- `DEMO_MODE`: CRUD квартир вимкнено (лише пошук і генерація), жорсткіші ліміти, `APP_DEBUG=false`, кеш конфігу.

*Як реалізовано (2026-11-26):*
- **Схема:** браузер → Cloudflare edge (TLS) → `cloudflared` → **Caddy** `:8000` → `/app/*` у `reverb:8080` (WebSocket), решта в `laravel.test:80`. Один origin — тож wss іде тим самим хостом без CORS і другого тунелю. `/apps/*` (HTTP API Reverb, через нього сервер публікує події) Caddy закриває 404: публікувати може лише сервер у Docker. Порт Caddy назовні не опубліковано. Профіль `demo`: `demo-proxy` (64 МБ) + `tunnel` (128 МБ). Обрано **Quick Tunnel**: без акаунта й домену, ціна — випадкова адреса при кожному старті, ліміт 200 одночасних запитів і жодного SLA. Для демо цього досить; named tunnel потребує домену в Cloudflare.
- **IP гостя за проксі.** Без довірених проксі `$request->ip()` = IP Caddy, і всі гості ділять один ліміт «на IP». З `trustProxies('*')` будь-хто обходить ліміт підробленим `X-Forwarded-For`. Тому Caddy **перезаписує** `X-Forwarded-For` значенням `CF-Connecting-IP` (його ставить Cloudflare, клієнт не підробить), а Laravel довіряє заголовкам лише від **статичної IP Caddy** (`172.29.212.10` в окремій мережі `demo` з фіксованою підмережею; у `sail` IPAM не задано, а його зміна перестворила б мережу всім). Підмережа цілком не підходить: вона містить шлюз Docker, тобто прямі запити з хоста. `X-Forwarded-Proto: https` зафіксовано, інакше Laravel генерує `http://`-asset-и і браузер блокує mixed content. Перевірено: 12 запитів з одним `CF-Connecting-IP` і різними `X-Forwarded-For` → 11-й отримує 429, інший гість проходить.
- **`DEMO_MODE`** (`App\Shared\Demo\DemoMode`): `POST/PUT/DELETE /api/listings` → `403 demo_read_only` (middleware `ReadOnlyInDemo`, спрацьовує до валідації). Саме middleware, а не умовна реєстрація маршрутів: специфікація не залежить від оточення, клієнт отримує зрозумілий код замість 404/405, а Swagger «Try it out» безпечний. 403 в OpenAPI додає `DemoReadOnlyResponse`: Scramble бачить `throw` у контролері, але не в middleware. Ліміти демо — **стеля** `min(звичайний, демо)`: пошук 10/хв на IP, генерація 2/хв і **10/день на IP** (нове правило — інакше один гість вибирає глобальну денну стелю 50 за всіх). `app.debug` примусово false навіть при `APP_DEBUG=true` у `.env`.
- **Reverb у runtime, а не у збірці:** параметри WebSocket сторінка отримує в `<meta name="reverb-config">` (`ReverbClientConfig`), а не через `VITE_REVERB_*`, вшиті в JS. `host: null` = той самий origin, що й сторінка. Одна збірка працює локально, за тунелем із випадковим доменом і на AWS («build once, deploy anywhere»). Секрет у сторінку не потрапляє (тест). Старі `VITE_REVERB_*` читаються як запасні, щоб `.env` не довелося правити. `allowed_origins` на демо — `*.trycloudflare.com` (чужий Origin → `Origin not allowed`, перевірено).
- **`make demo-up`** не чіпає `.env`: змінні shell (`DEMO_MODE`, `APP_ENV=production`, `APP_DEBUG=false`, `APP_CONFIG_CACHE`) перекривають `.env` під час інтерполяції `compose.yaml` (якір `x-app-env` для всіх PHP-контейнерів). Далі: `npm run build` → `config:cache` в **окремий файл** `config.demo.php`, щоб локалка після демо не підхопила demo-конфіг → `demo:check` → перезапуск Reverb і воркерів уже з кешем → `ai:warmup` → тунель → `make demo-url`. `make demo-down` повертає звичайне оточення.
- **`demo:check`** — передпольотний чеклист: demo/debug/env, кеш конфігу, зібрані asset-и без `public/hot`, Reverb secret не заглушка, проксі не `*`. Останній пункт — **наскрізний**: `POST /api/listings` у веб-процес має повернути 403 `demo_read_only`. Саме цей пункт зловив головний баг дня (нижче).
- **`ai:warmup`** вантажить у пам'ять обидві моделі через ті самі Budgeted-клієнти, з таймаутом 180 с лише в цьому процесі. Вимірено: холодний `qwen2.5:3b` — **70 с**, `bge-m3` — 60 с. Без прогріву ці хвилини дісталися б першому гостю. `OLLAMA_KEEP_ALIVE=30m` (за замовчуванням Ollama вивантажує модель через 5 хв). *Уточнення (13.12.2026):* прогрів також у `make up-ollama` / `make up-all` (ціль `ai-warmup`), таймаут 300 с; LLM гріється справжнім промптом пошуку через контракт `LlmWarmUp` і тег, а ембединги — останніми. З `ping` перший пошук усе одно тривав 48 с і деградував. Пошук без кешу на гарячій Ollama — 8,4 с, генерація OLX — ~40 с.
- **Знахідки під час обкатки (виправлено):**
  1. `vendor/bin/sail` робить `source .env` і перетирав `APP_ENV`/`APP_DEBUG` зі shell. Демо-цілі тепер викликають `docker compose` напряму. Примусовий `app.debug=false` спрацював як страховка, а чеклист показав `✘ APP_ENV`.
  2. **`artisan serve` передає воркерам PHP лише білий список змінних оточення.** CLI був у demo, а сайт — на `.env`: `http://`-asset-и, запис квартир відкритий, SQL у тексті 500. Виправлено розширенням `ServeCommand::$passthroughVariables`. Урок: перевіряти треба процес, що обслуговує трафік, а не CLI (звідси наскрізний пункт `demo:check`).
  3. `/api/listings/abc` → 500 від Postgres (`bigint = 'abc'`) з SQL при `APP_DEBUG`. Тепер `Route::pattern` (`listing` — число, `ad` — UUID) → 404.
  4. Тести під час демо: `config:cache` змушує тести ігнорувати `phpunit.xml`, і `RefreshDatabase` стер би демо-БД. Захист у два шари: `phpunit.xml` форсує `APP_ENV`/`DEMO_MODE`/`APP_CONFIG_CACHE` через `<env force>` **і** `<server force>` (Laravel першим читає `$_SERVER`, куди потрапляє оточення контейнера, а `<env force>` туди не пише — це теж виявилось вживу), а `TestCase::createApplication()` падає, якщо конфіг кешовано.
- Тести: `tests/Feature/Demo` (read-only до валідації, ліміти-стеля, ліміт на день на IP і ізоляція гостей, довірений проксі проти підробки XFF, https за проксі, runtime-конфіг Reverb без секрету, `demo:check` з веб-перевіркою, `ai:warmup` зі збоєм провайдера) + 404 на некоректний id.

*Known issues Дня 12:*
- **Живий тунель не обкатано:** з цієї мережі `api.trycloudflare.com` не відповідає (таймаут і з WSL, і з контейнерів, при цьому `cloudflare.com` доступний), тож cloudflared не отримав адресу. Ланцюжок Caddy → Laravel/Reverb перевірено зсередини мережі `demo` із заголовками Cloudflare: https-URL, same-origin meta, 403, 404, ліміти, 101 WebSocket + `Origin not allowed`, `broadcasting/auth`, генерація до `completed`. Не перевірено: справжній edge Cloudflare (WebSocket через Quick Tunnel за документацією підтримується, SSE — ні) і браузер. Варіант на День 13: інша мережа / named tunnel.
- **`artisan serve` + `PHP_CLI_SERVER_WORKERS=4` — dev-сервер:** чотири повільні пошуки (8 с на CPU) займають усі воркери. Для демо прийнятно; на AWS (тиждень 3) — php-fpm/FrankenPHP. Caddy чекає відповіді до 90 с.
- **Quick Tunnel = нова адреса при кожному старті** і 200 одночасних запитів. Стабільне посилання для README — named tunnel з доменом або AWS.
- **Статична IP `172.29.212.0/28`** може конфліктувати з мережею користувача (VPN тощо). Тоді треба змінити підмережу і якір `x-demo-proxy-ip` в одному місці.
- ~~**Перезавантаження сторінки досі губить генерацію**~~ (закрито на Дні 25; токен лише в пам'яті JS, з Дня 10). Свідомо не чіпали: демо працює і без цього, а `sessionStorage` — ще одне місце для токена. День 13 / тиждень 5.
- Глобальна денна стеля генерацій (50) спільна для всіх гостей: ботнет з багатьох IP вичерпає її, і генерація стане 503 для всіх. Так і задумано: краще недоступна генерація, ніж рахунок. $-стеля (День 8) — остання лінія.

**День 13 — `[review]` + `[qa]` MVP**
- Прохід по N+1, таймаутах і abuse-сценаріях демо; тести на `DEMO_MODE` і деградацію фронту.
- Нові знахідки — у known issues (повний прохід — тиждень 5).

*Як реалізовано (2026-11-26):*
- **Знахідки рев'ю, виправлено:**
  1. **Abuse: денну стелю генерацій можна було «спалити» без LLM.** `throttle` рахує спробу до відповіді, тож 404 (чернетка), 422 (невідомий майданчик) і 409 (подвійний клік) списували глобальну денну стелю (50 на демо). Кілька IP за хвилини вимикали генерацію всім, не заплативши жодного токена. Тепер денні ліміти (глобальний і демо «на IP на день») рахують лише `202` (`Limit::after()`), а хвилинний ліміт на IP — як і раніше, кожен запит (захист від спаму). Ціна: перевірка йде до відповіді, а лічба — після, тож паралельні запити можуть перевищити стелю на кілька штук; тверда межа — бюджет токенів і $-стеля.
  2. **Фронт пошуку: форма назавжди вимкнена.** Пошук летить → «Назад» на порожній `/` → старий запит скасовано через `AbortError` і вихід до `finally`, кнопка лишалась `disabled`. Тепер порожній пошук розблоковує форму.
  3. **Фронт генерації: вічне опитування.** `GET /api/listing-ads/{id}` → 404 (квартиру видалено, генерація пішла каскадом) опитувався кожні 3–10 с, поки відкрита вкладка. Тепер 404 = кінець сесії з банером `gone`. Заодно паралельні знімки (опитування + `ad.completed`) обробляють фінал один раз, а битий JSON у відповіді не валить сторінку.
- **JS-тести: Vitest + jsdom** (`make test-js`, окремий job `js` у GitHub Actions і GitLab CI). 38 тестів: банери деградації за `meta.degraded`, помилки за `code` (429 з `Retry-After`, 502 з HTML від тунелю, обрив мережі, битий JSON), гонка відповідей, пошук з URL, стрім генерації (`seq`, пропуск, нова спроба, запізнілі чанки), обрив WebSocket → бейдж `lost` і опитування раз на 3 с замість 10, знімок одразу після перепідключення, генерація лише через GET, XSS через `textContent`. Echo підмінено фейком, що «надсилає» події й перемикає стан з'єднання.
  - **Чому не Pest Browser (Playwright):** Chromium у контейнері — сотні МБ RAM на машині з 16 ГБ і повільний CI, а помилки, які ми ловимо, — у логіці станів, не в рендері. Ціна jsdom: не перевіряємо справжній браузер, CSS і WebSocket. Це лишається ручній обкатці / тижню 5.
  - **Фікстури не розходяться з Blade:** JS-тести працюють на мінімальній розмітці `tests/js/fixtures/*.html`, а Pest-тест «JS DOM contract» перевіряє, що кожен `id` / `name` / `data-field` / `data-platform` фікстури є в справжній сторінці. Перейменували id у Blade — червоний Pest, а не тихо зламаний фронт.
  - Регресійні тести для знахідок 2 і 3 перевірено «на червоне»: без фіксу вони падають.
- **Сторож N+1** (`tests/Feature/Http/QueryCountTest.php`): кількість SQL-запитів `GET /api/listings` і пошуку (гібридний і лише фільтри) однакова для 2 і 12 квартир; гібридний пошук — не більше 3 запитів (RRF + гідрація `whereIn`). Порівнюємо дві кількості, а не фіксоване число: тест не ламається від службового запиту, але ловить ліниве відношення в Resource.
- **Перевірено без змін:** Resource-и не мають відношень (N+1 немає), guard `ad-token` шукає за унікальним індексом `access_token_hash`, `ListingFilterSql` — лише прив'язані параметри, `tsquery` — лише літери й цифри, нечисловий id → 404.

*Known issues Дня 13 (на тиждень 5):*
- ~~**Trigram-гілка пошуку не використовує свій GIN-індекс.**~~ Закрито на Дні 24 (`<%` + `SET LOCAL` + `random_page_cost=1.1`; на 30k рядків trigram досі дорогий — див. known issues Дня 24). Було: `word_similarity(?, doc) >= 0.3` — функція, а не оператор, тож `listings_trgm_idx` не підхоплюється навіть із `enable_seqscan=off` (перевірено `EXPLAIN`). Оператор `? <% doc` індекс бере, але поріг для нього задає GUC `pg_trgm.word_similarity_threshold` (за замовчуванням 0.6) → потрібен `SET LOCAL` у транзакції. На 300 квартирах різниці немає (seq scan дешевший); при 100× — повний прохід таблиці на кожен пошук. Виправляти разом із бенчмарком на ~30k рядків і прогоном `search:eval`.
- ~~**Гарячий шлях пошуку чекає до ~40 с:**~~ Закрито на Дні 24 (таймаут ембедингу запиту 3 с, circuit breaker, bulkhead). Було: розбір LLM (10 с) і ембединг запиту (30 с, той самий таймаут, що й в індексації у воркері) йдуть послідовно, і якщо Ollama лежить, запит чекає обидва. На демо з 4 воркерами `artisan serve` кілька таких запитів займають усі. Варіанти: окремий короткий таймаут для ембедингу запиту, «запобіжник» (після збою провайдера кілька секунд не викликати його зовсім), bulkhead — обмеження одночасних AI-викликів пошуку з миттєвою деградацією замість черги.
- ~~**Немає ліміту одночасних AI-викликів:**~~ Закрито на Дні 24 (bulkhead: 2 слоти на под). Було: 10 унікальних запитів/хв на IP на демо — це до 10 викликів Ollama (8 с CPU кожен). Ліміти рахують частоту, а не одночасність. Див. bulkhead вище.
- ~~**`POST /api/broadcasting/auth` без throttle.**~~ Закрито на Дні 14 (`throttle:channel-auth`, 30/хв на IP). Підібрати 48-символьний токен неможливо, але кожен запит — пошук у БД. Дешево, проте варто дати ліміт.
- JS-тести не перевіряють справжній браузер, CSS і WebSocket-рукостискання (див. вище). Живий тунель досі не обкатано (known issue Дня 12).

**День 14 — README v1 і буфер**
- README v1: запуск, демо-посилання, скріншоти, FinOps-розділ (бюджети в токенах і $).
- Буфер на хвости тижня; деталізація тижня 3 в цьому файлі.

*Як реалізовано (2026-11-26):*
- **README v1:** статус «MVP готовий», блок «Як це виглядає» з чотирма скріншотами (`docs/screenshots/`: пошук із розібраними фільтрами, генерація OLX, деградація пошуку без LLM, Swagger UI), посилання на Swagger у таблиці адрес, пояснення, чому немає постійного демо-посилання (Quick Tunnel = нова адреса при кожному старті; живе посилання — на запит через `make demo-url`, постійне — з AWS).
- **FinOps-розділ переписано:** вартість кожної операції в доларах з **виміряних** токенів (`ai:usage`: розбір запиту ≈ 1 020 in / 72 out; лог генерацій: ≈ 670 in / 160–250 out) × ціни з `dwellio.ai.pricing`. Пошук (промах кешу) ≈ $0.00014, типова генерація на Sonnet ≈ $0.004, найгірша (rieltor, стеля `max_tokens`, 2 платні спроби) ≈ $0.027. Висновок: гроші — у генерації, тому там і жорсткіші ліміти. Таблиця ліній захисту тепер показує і локальні, і `DEMO_MODE`-значення.
  - *Як розповідати на співбесіді:* «Я знаю ціну одиниці роботи». 50 демо-генерацій на день у найгіршому випадку — ≈ $1.35, тобто денна $-стеля ($1) спрацює раніше за ліміт запитів: ліміти запитів — про чесний розподіл між користувачами, а $-стеля — про гаманець. Різні механізми, різні задачі.
- **Скріншоти без Playwright у контейнері:** headless Chrome з Windows (`chrome.exe --headless=new --screenshot`, окремий `--user-data-dir`, бо інакше headless «прилипає» до відкритого браузера й зависає). Для генерації потрібен клік → той самий Chrome з `--remote-debugging-port`, керований крихітним CDP-скриптом на Node (вбудований `WebSocket`). Порт CDP слухає лише `127.0.0.1` Windows, з WSL2 у NAT-режимі він недоступний, тож скрипт запускався Windows-ним `node.exe`. Перезнімати вручну при змінах UI — це не CI-артефакт.
- **Буфер:**
  1. **Throttle на `POST /api/broadcasting/auth`** (known issue Дня 13): `throttle:channel-auth`, 30/хв на IP (`CHANNEL_AUTH_RATE_PER_MINUTE`), невдалі спроби теж рахуються. Echo ходить сюди раз на підписку, тож живому браузеру запасу вистачає; на 429 спрацьовує вже наявний `.error()` → фронт переходить на опитування `GET`. Тест: третій запит при ліміті 2 → `429` з `Retry-After`.
  2. **Службовий коментар у Swagger.** Перший рядок PHPDoc `ListingController::store` («Laravel сам ставить 201…») Scramble показував як summary `POST /listings`, а відповідь документувалась як `200` замість `201`. Тепер summary — «Створити квартиру», нотатка — звичайним коментарем у тілі методу, специфікація перегенерована (`201`).
     - *Урок:* PHPDoc контролера — це публічна документація API, а не місце для нотаток розробника.

*Known issues Дня 14:*
- Скріншоти знято на локальній `qwen2.5:3b`: текст оголошення слабкий (вигадані формулювання), підпис у README це пояснює. Перезняти на Claude після деплою (тиждень 3).
- Вартість у FinOps-таблиці — з токенів токенізатора qwen2.5; токенізатор Claude на українській може давати помітно більше. Звірити з `ai:usage` на справжніх моделях після першого деплою.

## 4.2 План на тиждень 3 (дні 15–21): AWS, CD, observability, бекапи

> DoD тижня (з `docs/roadmap.md`): акаунт AWS за чеклистом; застосунок працює на EC2 за Elastic IP; дашборд Grafana з метриками й логами Loki; push у `main` → деплой; GitLab-пайплайн еквівалентний; бекап `pg_dump` у S3 з перевіреним restore.
> Принцип FinOps тижня: інстанс живе лише тоді, коли з ним працюємо (`terraform apply` → робота/демо → `stop` або `destroy`), щоб кредитів вистачило на 6 місяців.

**День 15 — акаунт AWS і ADR-006**
- Чеклист безпечного старту (розділ 4): root + MFA лише для білінгу, IAM-користувач з least privilege для Terraform, AWS Budgets ($1 фактичних витрат, 50/80% кредитів).
- Bootstrap remote state: S3-бакет з versioning і шифруванням (окремим кроком, поза основним стеком), `backend.hcl` із `backend.hcl.example`.
- **ADR-006:** `t3.micro` (1 ГБ) + swap проти `t3.small` (2 ГБ) на кредитах. Порахувати RAM процесів (php-fpm, Reverb, 2 воркери, PostgreSQL, Redis, RabbitMQ) і вирішити, що з observability живе на інстансі, а що — лише локально.
- Ліміти витрат у консолях Anthropic і Voyage (запобіжник білінгу поверх $-стелі застосунку).

*Як реалізовано (2026-11-26):*
- **Ручну частину оформлено ранбуком** `docs/runbooks/aws-account-setup.md` (кроки 1–4, 6, 8: Free Plan, root + MFA без ключів, IAM-користувачі `dwellio-admin` / `dwellio-tf` з MFA й без access keys (з Дня 21 замінено на Builder ID + роль deployer, ADR-007), spend limits в Anthropic / Voyage). Кроки консолі не автоматизуємо: це корінь довіри для самого Terraform. Сам акаунт створюєш ти за ранбуком; код до нього готовий і пройшов `validate`.
- **`terraform/bootstrap`** — окремий стек із локальним state (секретів у ньому немає), який переживає `destroy` проду:
  - state-бакет `dwellio-tfstate-{account_id}` (ім'я детерміноване з ID акаунта — без `CHANGE-ME`): versioning, SSE-S3, public access block, TLS-only, lifecycle на старі версії (10 останніх / 90 днів), `prevent_destroy`;
  - **два бюджети замість одного.** Знахідка: бюджет за замовчуванням рахує витрати *після* кредитів, тобто на Free Plan показує $0 і ніколи не спрацює. Тому `dwellio-net-spend` ($1, `include_credit = true` — гроші з картки) і `dwellio-credit-burn` ($15/міс, `include_credit = false` — швидкість витрати кредитів; 50/80% факт + 100% прогноз). Бюджет із `envs/prod` перенесено сюди: `terraform destroy` вимикав би алерти разом із сервером;
  - **IAM deployer** `dwellio-terraform-deployer` (після `[review]`, див. нижче): state — лише ключ `dwellio/prod/*`; EC2 — **allow-list** ≈ 45 дій під ресурси модулів `network` і `ec2`, лише в `eu-north-1`, + Deny на типи інстансів поза `t3.micro/t3.small` (і `RunInstances`, і `ModifyInstanceAttribute`) та на root-диск не `gp3` або > 30 ГБ; S3 — лише конфігурація бакетів `dwellio-backups-*` свого акаунта (`aws:ResourceAccount`), без `GetObject`; IAM — лише ролі й профілі `dwellio-prod-*`, `PassRole` лише сервісу EC2, `AttachRolePolicy` лише `AmazonSSMManagedInstanceCore`;
  - **запобіжники акаунта** (`account_guardrails.tf`): S3 Block Public Access на весь акаунт, заборона публічних snapshot EBS і AMI. Deployer не має прав їх змінити;
  - **permissions boundary** `dwellio-workload-boundary`: `CreateRole` дозволено лише з ним, `DeleteRolePermissionsBoundary` — явний Deny. Стеля для ролей: агент SSM, `ssm:GetParameter*` лише `/dwellio/*` (День 18), `kms:Decrypt` лише через SSM, `s3:PutObject` у бекапи (День 20).
- **`envs/prod`:** `allowed_account_ids` в обох стеках (apply не в той акаунт неможливий), роль інстансу з boundary, `backup_bucket_name` з validation на префікс `dwellio-backups-`, `instance_type = t3.small`, swap 1 ГБ (ADR-006). `backend.hcl.example` / `terraform.tfvars.example` оновлено.
- **Makefile:** `aws-login`, `aws-whoami` (AWS CLI в Docker, `~/.aws` монтується, `aws login --remote` — браузер Windows), `tf-bootstrap-plan/apply`, `tf-init`, `tf-plan` → `tf-apply` (застосовується саме збережений план), `tf-destroy`. `tf-validate` перевіряє обидва стеки; у GitHub Actions — matrix `bootstrap` / `envs/prod`, у GitLab — цикл.
- **ADR-006 — `t3.small` + swap 1 ГБ.** Виміряли RAM: застосунок ≈ 600 МБ у простої на dev-образах, прогноз піку з ОС ≈ 1.2 ГБ. Тобто `t3.micro` (≈ 900 МБ доступно) не вміщує навіть сам застосунок, а swap на EBS б'є по p95. Різниця ≈ $0.012/год ≈ $9 за 6 міс у режимі «4 год/день». На сервері — полегшена observability (Prometheus/Loki з retention 72 год, Grafana, стеля ≈ 384 МБ); довга історія й експерименти — лише локально. Звідси ж параметри для Дня 16: php-fpm `max_children = 4`, Postgres `max_connections = 30`, RabbitMQ watermark 200 МБ, Redis `noeviction` (LRU тихо витіснив би лічильники бюджету й rate limit).
  - *Як розповідати на співбесіді:* «Я не вгадував розмір інстансу, а виміряв RSS процесів і порахував бюджет пам'яті. І знаю, коли рішення переглянути: > 80% RAM або swap-in під навантаженням».

*`[review]` IAM-політик (того ж дня) і виправлення:*
- **H1 FinOps / H2 дані:** перша версія мала `ec2:*` у регіоні з Deny-списком. Повз нього проходили capacity reservations і capacity blocks (оплата без запущеного інстансу, будь-який тип), `CreateVolume` / `ModifyVolume` (io2 на 64k IOPS), `RequestSpotInstances`, interface endpoints, IPAM, а також `CreateSnapshot` + `ModifySnapshotAttribute` / `ModifyImageAttribute` / VPC peering — тобто копію диска з PostgreSQL можна було віддати чужому акаунту. **Фікс:** allow-list дій + Deny на тип і розмір root-диска + account-level заборона публічних snapshot/AMI. Deny-список NAT/VPN став зайвим і видалений: цих дій просто немає серед дозволених.
- **M1:** ARN S3 не містить акаунта → `dwellio-backups-*` підходив і під чужі бакети (для deployer і для boundary ролі сервера). **Фікс:** `aws:ResourceAccount` у кожному S3-statement, крім `CreateBucket` (бакет можна створити лише у своєму акаунті, а умова на неіснуючий ресурс ризикує зламати apply).
- **M2:** `s3:*` давав deployer вимкнути bucket-level public access block і зробити дампи публічними. **Фікс:** `aws_s3_account_public_access_block` у bootstrap + точний список S3-дій замість `s3:*`; заодно прибрано `GetObject` — deployer більше не читає дампи.
- **M3 (не закривається IAM):** хто деплоїть — той має доступ до секретів (через `user_data`, новий інстанс з роллю, або trust ролі до чужого акаунта, який переживе відкликання сесії). Записано в ранбук як межа least privilege; закриття — SCP або алерт CloudTrail (тиждень 5). **День 25:** алерт CloudTrail → EventBridge → SNS у bootstrap (`security_alerts.tf`), ранбук — розділ «Алерт M3».
- **L1:** Deny на зміну типу переписано на `ForAnyValue:StringNotEquals` (ключ `ec2:Attribute/InstanceType` багатозначний і є лише в запитах, що міняють тип). Ключ не підтверджено офіційним довідником → перевірка в IAM Policy Simulator додана в ранбук (крок 7). **L2:** у boundary `s3:ListBucket` тепер лише на ARN бакета.
  - *Урок:* deny-list у IAM — це список того, що ти встиг згадати. Allow-list — список того, що тобі справді потрібно.

*CI після пушу (червоний Pest на GitHub і GitLab, не пов'язаний з Terraform):*
- **2 тести `DemoModeTest` (з Дня 12–13) рендерять Blade з `@vite`**, а `public/build` є лише локально (у `.gitignore`), тож у CI — `ViteManifestNotFoundException` → 500. Локально зеленіло через старий білд. Фікс: `withoutVite()` у базовому `TestCase::setUp()` замість ручного виклику в окремих файлах — новий тест сторінки більше не може про це «забути». Відтворено локально, перейменувавши `public/build`.
- **Нестабільний `QueryCountTest` (filters-only):** фабрика випадково ставить `pets_allowed`/`rooms`; якщо жодна з двох перших квартир не проходила фільтр, гідрації не було (1 запит замість 2). Фікс: явні атрибути + `assertJsonCount(2/12)`, щоб тест рахував запити саме на непорожньому результаті.
  - *Урок:* «у мене локально зелене» — не доказ. CI — єдине чисте середовище; артефакти збірки й випадкові фабрики — два типові джерела розбіжностей.

*Виправлення (2026-12-02): `aws login` замість Identity Center*
- Перша версія ранбука вмикала Identity Center. Доступ до акаунта через нього потребує AWS Organizations, а підключення до Organizations переводить Free Plan на платний і забирає кредити. Тепер — два IAM-користувачі з MFA і `aws login` (тимчасові ключі, без access keys).
- Підтримку `aws login` у Terraform не підтверджено, тому ключі дістає AWS CLI (`export-credentials`), а Makefile передає їх у контейнер Terraform через env. Terraform їх не оновлює: довгий `apply` може не вкластися в строк їх дії.
- Не перевірено на справжньому акаунті: сам вхід і доступ до IAM API з ключами `aws login` (потрібен для bootstrap). MFA вимагає консоль під час входу; політика на рівні IAM її не перевіряє.

*Known issues Дня 15:*
- Allow-list EC2 зібрано з коду модулів, а не з CloudTrail: перший `plan`/`apply` може впасти з `AccessDenied` на якусь `Describe`/`Get`-дію провайдера — додати саме її (тиждень 5: звірити з `iamlive`).
- Deployer видаляє об'єкти й версії в бакеті бекапів (потрібно для `force_destroy` демо-середовища). Для справжнього проду — `force_destroy = false` і Object Lock.
- Deployer ≈ власник секретів проду (M3 вище); SCP недоступні без AWS Organizations.
- Розмір deployer-політики — 5 334 з 6 144 символів (minified JSON, виміряно офлайн-планом). Розширення на Дні 17 (OIDC, роль CI) не влізе → винести IAM-частину в окрему `dwellio-terraform-deployer-iam` (до користувача і ролі можна прикріпити кілька політик).
- Прогноз пам'яті для проду розрахунковий (dev-образи, простій). Звірити з `docker stats` на EC2 (День 16).
- Ціни EC2 взято з агрегаторів, а не з AWS Price List. Звірити в Pricing Calculator перед першим `apply`.
- Spend limit Voyage не перевірено (чи є він узагалі) — ранбук велить перевірити в dashboard.
- День 17 (OIDC-роль CI) потребує розширити deployer (`iam:CreateOpenIDConnectProvider`, роль CI) і boundary (`ssm:SendCommand` на свій інстанс) — це зміна в bootstrap під адмін-профілем, так і задумано.

**День 16 — прод-образ і перший деплой**
- Multi-stage Dockerfile: `composer install --no-dev`, зібраний Vite, OPcache; php-fpm або FrankenPHP замість `artisan serve` (known issue Дня 12). Один образ — API, Reverb, воркери з різними командами.
- `compose.prod.yaml` (профіль `prod-light`): ліміти пам'яті під обраний інстанс, Caddy з автоматичним TLS (домен на Elastic IP через `sslip.io` або власний), Redis і RabbitMQ лише у внутрішній мережі з паролями (known issue Дня 6 про secret у pub/sub Reverb).
- `terraform apply`, перший ручний деплой через SSM Session Manager, smoke-тест: пошук, генерація до `completed`, WebSocket через Caddy.

*Як реалізовано (2026-11-30):*
- **`Dockerfile` (multi-stage, 4 стадії → 2 цілі):** `php-base` (`php:8.4-fpm-alpine` + `pdo_pgsql redis intl sockets pcntl opcache`, `fcgi`, `tini`) → `vendor` (`composer install --no-dev`, спершу лише lock-файли — шар кешується; `--classmap-authoritative`) → `assets` (`node:24-alpine`, `npm ci` з `ignore-scripts`, Vite; Tailwind отримує blade пагінації з vendor-стадії) → ціль **`app`** (php-fpm) і ціль **`web`** (Caddy + `public/`). Розміри: `app` 296 МБ, `web` 95 МБ проти 3.2 ГБ dev-образу Sail.
  - **Один образ — чотири ролі:** php-fpm, Reverb, два воркери запускаються з `app` різними `command`. Одна версія коду на всіх процесах, один артефакт для відкату.
  - **Код належить root, процес — `www-data`:** на запис лише `storage/` і `bootstrap/cache`. RCE не перепише PHP-файли.
  - **Кеші Laravel — у `entrypoint.sh` при старті** (`artisan optimize`), а не під час збірки: `config:cache` запікає env, а секрети є лише в рантаймі. Так один образ працює локально і на AWS (build once, deploy anywhere). Помилка `artisan optimize` → контейнер не стартує (fail fast); відсутній `APP_KEY` цим не перевіряється.
  - OPcache з `validate_timestamps=0` (код в образі незмінний), JIT вимкнено (застосунок I/O-bound). php-fpm: `pm = dynamic`, `max_children = 4` (ADR-006), `max_requests = 500`, `request_terminate_timeout 85s` < Caddy 90 с, `clear_env = no`, логи воркерів у stderr.
- **php-fpm + Caddy замість FrankenPHP.** Caddy вміє `php_fastcgi` нативно, тож окремий nginx не потрібен. FrankenPHP дав би один контейнер замість двох, але worker-режим = довгоживучий Laravel (стан між запитами, витоки — та сама проблема, що з Octane), а класичний режим не дає виграшу над fpm. fpm — найзрозуміліша модель «процес на запит» для навантаження, де час іде на LLM API, а не на bootstrap фреймворку.
  - **Знахідка: FastCGI прибирає цілий клас атак на IP.** Caddy передає в PHP `REMOTE_ADDR` = справжній IP клієнта і `HTTPS=on`. Laravel не довіряє `X-Forwarded-*` нікому (`TRUSTED_PROXIES` порожній), тож підробити IP заголовком і обійти ліміти «на IP» неможливо в принципі — на відміну від демо за тунелем (День 12), де це трималося на правильному списку довірених проксі.
- **`compose.prod.yaml`:** `web` (Caddy, порти 80/443, автоматичний TLS, сертифікати в томі `caddy-data`), `app`, `reverb`, `worker-embeddings`, `worker-generation`, `pgsql`, `redis`, `rabbitmq`.
  - **Дві мережі:** `edge` (Caddy і PHP-процеси — їм потрібен вихід до Anthropic / Voyage) і `backend` з `internal: true` (PostgreSQL, Redis, RabbitMQ — без опублікованих портів і без маршруту в інтернет). Перевірено: з `app` `api.anthropic.com:443` доступний, з `redis` вихід назовні — ні.
  - **Паролі всюди:** Redis `requirepass` (закриває known issue Дня 6: Reverb шле в pub/sub `Application` разом із secret), RabbitMQ — свій користувач, Postgres — випадковий пароль. Інфраструктурна «проводка» (`DB_HOST`, `REVERB_HOST`, `LOG_CHANNEL=stderr` + `JsonFormatter`, `TRUSTED_PROXIES`) — у compose, секрети — у `.env.prod`.
  - **Під бюджет ADR-006:** Postgres `max_connections=30`, `shared_buffers=96MB`; Redis `maxmemory 96mb` + `noeviction` + AOF (рестарт не обнуляє денний лічильник $); RabbitMQ без `-management` (≈ 50–80 МБ і зайвий порт), `vm_memory_high_watermark.absolute = 160MiB`, плагін `rabbitmq_prometheus` для Дня 19. Сума лімітів ≈ 1.6 ГБ — стеля, а не споживання.
  - Воркери: `queue:work --memory=128` — воркер сам виходить між Job, якщо переріс поріг, замість OOM-kill посеред генерації. `restart: unless-stopped`, ротація логів 3 × 10 МБ, `no-new-privileges`, `cap_drop: ALL` (Caddy — лише `NET_BIND_SERVICE`).
  - **`DEMO_MODE=true` з першого дня на сервері** (з Дня 18 перенесено частково): CRUD квартир без автентифікації не можна виставляти в інтернет; запис — лише з CLI.
- **Знахідка `[review]`: сигнали зупинки.** Базовий образ php-fpm має `STOPSIGNAL SIGQUIT` (м'яке завершення fpm), і його успадковують усі ролі образу. Воркер Laravel ловить SIGQUIT, а **Reverb — ні** (лише SIGINT/SIGTERM/SIGTSTP): `docker stop` вбивав би його аварійно. Фікс: `stop_signal: SIGTERM` для Reverb і воркерів, fpm лишається на SIGQUIT + `process_control_timeout 85s` і `stop_grace_period 90s` (дефолтні 10 с Docker обірвали б запити). Перевірено у простої: Reverb, fpm і воркер генерації зупиняються за ≈ 1 с з кодом 0. Зупинку посеред запиту чи генерації не тестували.
- **`fakerphp/faker` перенесено в `require`:** `--no-dev` прибрав Faker, і `db:seed` (фабрики) на проді падав би. Альтернатива — дамп локальної БД — не годиться: локальні ембединги `bge-m3` несумісні з простором Voyage, тож прод однаково переіндексує все (`listings:reindex`, < $0.01).
- **Скрипти:** `scripts/init-env-prod.sh <домен>` — `.env.prod` (600) з випадковими секретами, згенерованими на самому сервері; без ключа Anthropic — Fake-драйвери ($0). `scripts/deploy.sh <sha>` — `git checkout` того самого SHA, що й тег образу → `pull` → дані → `migrate` + `dwellio:rabbitmq-setup` разовим контейнером → `up -d --wait` → `.deploy-history`; откат = той самий скрипт зі старим SHA. `scripts/smoke.sh <url>` — лише bash + curl: `/up`, HSTS/nosniff/без `Server`, immutable-кеш статики, `/apps/*` → 404, API, пошук, **WebSocket-рукостискання 101 через Caddy**, генерація до `completed`.
- **Terraform:** `user_data` ставить `git` і клонує репозиторій у `/opt/dwellio` (compose і конфіги; код — в образах), output `app_domain` = `a-b-c-d.sslip.io` з EIP — TLS без купівлі домену.
- **Makefile:** `prod-build` (тег = git SHA), `prod-up` (`--wait`), `prod-migrate`, `prod-seed`, `prod-smoke`, `prod-stats`, `prod-push`, `prod-logs`, `prod-down`. Ранбук — `docs/runbooks/first-deploy.md`.
- **Перевірено локально** (той самий `compose.prod.yaml` і образи, `localhost:8443`, Fake-драйвери): усі healthcheck-и зелені, `make prod-smoke` → OK, HTTP → 308 на HTTPS, Redis без пароля → `NOAUTH`. Pint, PHPStan (0), Pest 456/456.
- **Пам'ять у простої на прод-образах — ≈ 350 МБ** (app 46, pgsql 56, rabbitmq 99, reverb 43, два воркери по 44, web 16, redis 4) проти ≈ 600 МБ, виміряних на dev-образах на Дні 15: без Xdebug, dev-залежностей і `artisan serve`. Висновок ADR-006 (t3.small) не змінюється — він спирався на пік, а не на простій; звірка під навантаженням на EC2 лишається.
  - *Як розповідати на співбесіді:* «Образ один, ролей чотири; секрети лише в рантаймі, тому кеш конфігу будується при старті. Дані в internal-мережі без виходу назовні, назовні — лише Caddy з TLS. І я перевіряю не "контейнер запустився", а весь ланцюжок ззовні: TLS → fpm → черга → воркер → LLM → WebSocket».

*Що залишилось зробити вручну (потрібен акаунт AWS):* `git push` → `make prod-build prod-push` (GHCR, пакети — Public) → `make tf-init tf-plan tf-apply` → Session Manager → `init-env-prod.sh` + `deploy.sh` → `make prod-smoke PROD_URL=https://<app_domain>` → `docker stats` на EC2. Покроково — `docs/runbooks/first-deploy.md`.

*Known issues Дня 16:*
- **Перший деплой ще не виконано на AWS:** акаунт / AWS-профілі на цій машині не налаштовані (у `~/.aws` немає профілів, bootstrap не застосовано). Усе, крім `apply` і деплою, перевірено локально.
- Людський shell на проді — під `dwellio-owner` (у `dwellio-tf` немає `ssm:StartSession`, а deployer-політика близька до ліміту 6 144 символи). Свідомо: з Дня 17 деплоїть CI через SSM Run Command.
- ~~Образи пушаться з ноутбука PAT-токеном~~ — закрито на Дні 17: CI публікує їх через `GITHUB_TOKEN`.
- `user_data` тягне `docker-compose` `latest` з GitHub: невідтворювано. Закріпити версію (або пакет із репозиторію AL2023) разом з AMI на Дні 18.
- Секрети в `.env.prod` на диску сервера (600, root) — до Дня 18 (SSM Parameter Store). Пароль Redis видно в `ps` усередині контейнера (`--requirepass`); прибирається конфіг-файлом із секретом на Дні 18.
- Rootfs контейнерів не `read_only` (кеші пишуться в `storage/`, `bootstrap/cache`) — tmpfs + `read_only: true` на Дні 18.
- Health воркерів не перевіряється (немає healthcheck): завислий, але живий воркер не перезапуститься. ~~Метрика «вік найстарішого повідомлення в черзі» — День 19~~ — на Дні 19 замість неї алерт `DwellioQueueWorkerAbsent` (немає опитувань черги 10 хв): про завислий воркер тепер дізнаємося, але автоматичного перезапуску досі немає.
- Let's Encrypt для `*.sslip.io`: спільний зареєстрований домен на всіх користувачів sslip.io → можливий ліміт сертифікатів на домен; Caddy тоді сам перемикається на ZeroSSL. Справжнє рішення — власний домен.

**День 17 — CD: push у `main` → деплой**
- GitHub Actions: після зелених Pint → PHPStan → Pest → JS — збірка образу, push у GHCR, деплой через **SSM Run Command** (без SSH і відкритого 22 порту).
- Доступ GitHub → AWS через **OIDC** (роль з довірою до конкретного репозиторію й гілки), жодних статичних access keys у секретах.
- Міграції під час деплою + откат на попередній тег образу; паритет у `.gitlab-ci.yml` (registry GitLab, deploy-job `when: manual`).

*Як реалізовано (2026-12-03) — лише частина без AWS; деплою ще немає:*
- **GitHub Actions, job `images`** (після зелених `quality`, `js`, `terraform`): збирає цілі `app` і `web`, піднімає на них увесь `compose.prod.yaml` і запускає smoke. Тег — `git rev-parse --short=12 HEAD`, як у Makefile; `deploy.sh` робить `git checkout` цього SHA. Кеш шарів — GitHub Actions cache. На pull request усе закінчується тут: нічого не публікується.
- **Job `publish`** (лише push у `main`): отримує готові образи файлом (`docker save` → artifact на 1 день) і пушить у GHCR через `GITHUB_TOKEN`.
  - **Чому окремий job:** під час збірки виконується чужий код (Composer, npm, базові образи). `packages: write` є лише там, де цього коду немає; решта workflow має тільки `contents: read`. Ціна — приблизно 86 МБ artifact на кожен push у `main`.
  - **Чому файл, а не повторна збірка:** у реєстр потрапляє саме те, що пройшло smoke.
- **`scripts/ci-smoke.sh <тег>`** повторює порядок `deploy.sh`: дані → міграції → застосунок → сід → `smoke.sh`. Наприкінці зупиняє застосунок і вимагає коду 0 від fpm, Reverb і обох воркерів. AI — Fake ($0). Власний compose-проєкт `dwellio-ci`, тож томи `dwellio-prod` і наявний `.env.prod` не зачіпаються.
- **`concurrency`:** на `main` запуски більше не скасовуються, інакше обірваний push міг би лишити `app` без `web`.
- **GitLab, job `images`:** `main` → push у registry GitLab (`app:<sha>`, `web:<sha>`), інші гілки → лише збірка, git-теги → пропуск. Кеш — у registry.
- **Виправлено дорогою:** `curl | grep -q` у `smoke.sh` міг випадково падати через `pipefail`; образ `web` отримав мітки `source` і `revision`, як в `app`.

*Перевірено локально:*
- Образи наново зібрано на коді після правок Дня 16 (`stop_grace_period`, entrypoint); `ci-smoke.sh` зелений, усі чотири процеси зупинилися з кодом 0. Те саме — після `docker save` → `docker load`.
- Зламаний образ (без `public/index.php`), відсутній образ і наявний `.env.prod` дають помилку; після збою не лишається контейнерів, томів і `.env.prod`.
- GitLab-скрипт виконано в `docker:29` + `docker:29-dind` з локальним реєстром: `main` публікує обидва образи, гілка лише збирає. Знайдено й виправлено збіг імен контексту і builder-а. Перший повний прогін упав через збій DNS, повторний — зелений.
- `actionlint` для workflow — без зауважень.

*Перевірено в CI (коміт `4462f4b`, 2026-12-03):*
- GitHub: зелені Pint, PHPStan, Pest, JS-тести, Terraform, збірка зі smoke і публікація. Обидва образи лежать у GHCR з тегом `4462f4b741a3`; список тегів видно без входу, тобто пакети публічні.
- GitLab: пайплайн зелений (зі слів автора проєкту).

*Не перевірено:*
- Чи справді кеш шарів GitHub прискорює збірку: був лише один запуск. Завантаження образів із GHCR на сервер — теж ще ні.
- М'яка зупинка — лише у простої, не посеред запиту чи генерації.

*Відкладено (AWS-акаунт закрито до перевірки особи):* OIDC, SSM Run Command, деплой з міграціями, откат і deploy-job у GitLab.

*Known issues Дня 17:*
- GitLab не запускає smoke прод-стеку: його образи слабше перевірені, ніж у GHCR. Прод тягне лише з GHCR.
- Повторний запуск workflow на тому самому SHA може перезаписати тег іншою збіркою: теги в GHCR змінні. Закріплення за digest — разом із деплоєм.
- Базові образи й сторонні actions закріплені за тегами, а не за SHA.

**День 18 — секрети й безпека прод-контуру**
- Секрети в SSM Parameter Store (`SecureString`), інстанс читає їх роллю при старті — замість `.env` у репозиторії чи user_data.
- IAM-аудит: роль інстансу (лише `PutObject` у бакет бекапів + читання своїх параметрів), роль CI (лише SSM Run Command на свій інстанс), Security Group лише 80/443.
- `DEMO_MODE` на проді, перевірка `demo:check` на справжньому домені.

**День 19 — observability**
- Метрики Prometheus: HTTP latency і коди, довжина черг RabbitMQ, $ і токени за день з Redis, кеш hit rate пошуку.
- Loki для JSON-логів Laravel (рядок спроби генерації вже є з Дня 6): p95 TTFT, частка невдалих генерацій, частка деградованих пошуків.
- Дашборд Grafana як код (provisioning у `docker/grafana`), алерти «$ за день > 80% стелі» і «DLQ не порожня».

*Як реалізовано (2026-12-04):*
- **Хто що міряє — без дублювання:**
  - **HTTP latency і коди — Caddy** (глобальна опція `metrics`): бачить усі запити, включно зі статикою, WebSocket і 502/504, коли php-fpm не відповів. Laravel для цього не потрібен.
  - **Бізнес-метрики — `GET /metrics` у Laravel:** $ і токени за день, ліміти, hit rate кешу пошуку. Читаються під час scrape з тих самих лічильників Redis, якими `TokenBudget` блокує виклики. Алерт «80% стелі» дивиться на те саме число, що й запобіжник. Гарячий шлях не отримує жодної зайвої команди.
  - **Черги — `rabbitmq_prometheus`** (`/metrics/detailed`, лише потрібні сімейства, поіменно по чергах); Redis і Postgres — експортери.
  - **SLI генерації й пошуку — з логів у Loki.** Рядок `ad generation attempt` був ще з Дня 6, а для пошуку додано рядок `search served` (режим, деградація і причина, тривалість — без тексту запиту). Пише лише HTTP-шар, щоб `search:eval` не спотворював SLI.
- **`/metrics` без бібліотеки:** `MetricsCollector` (контракт у `Shared/Observability`) + тег у контейнері. AI і Search реєструють свої колектори у своїх провайдерах; ендпоінт у Shared про модулі не знає (arch-тест). Відмова одного колектора не валить scrape: решта метрик віддається, а `dwellio_metrics_collector_up{collector} 0` дає алерту за що зачепитися. `promphp/prometheus_client_php` не потрібен: його сила — лічильники між процесами fpm, а нам лишається лише відрендерити готові числа (≈ 40 рядків).
  - Маршрут поза групами `web`/`api`: без сесії, cookies і throttle (перевірено тестом).
  - **Назовні — 404:** публічний Caddy (і демо-проксі Дня 12) відповідає на `/metrics` 404. Prometheus ходить через внутрішній listener Caddy `:9180` у мережі `obs`, порт не опубліковано. Знахідка: `php_fastcgi` передає в `REQUEST_URI` *оригінальний* URI, тож `rewrite` до Laravel не доходить — внутрішній шлях мусить збігатися з маршрутом.
- **Логи: Alloy замість Promtail** (Promtail — EOL). Читає `stdout` контейнерів свого compose-проєкту, мітки — лише `service`, `level`, `project`. Поля контексту розбирає `| json` під час запиту: `ad_id` у мітці = окремий потік на кожну генерацію, і індекс Loki розростається. Запобіжник — `max_global_streams_per_user`.
  - **Docker socket = root на хості**, тому Alloy його не бачить. Він ходить через `docker-socket-proxy`, який пропускає лише GET `/containers`, `/networks`, `/events`, а POST, exec і images забороняє. Alloy працює не від root: сокет йому не потрібен.
- **Стек у профілі `obs` файлу `compose.prod.yaml`** (на сервері вмикає `deploy.sh`, у CI smoke — ні). Мережа `obs` — `internal`. Grafana публікується лише на `127.0.0.1:3000`, доступ на сервері — через SSM port forwarding (`docs/runbooks/observability.md`). Security Group не змінилася: 80/443. Retention 72 год (Prometheus ще й ≤ 512 МБ), у Loki — compactor, без нього `retention_period` лише записаний у конфіг. Образи закріплено за версіями (і в dev-профілі `obs` теж — там був `latest`).
- **Дашборд як код:** `docker/grafana/dashboards/dwellio.json` (22 панелі: FinOps, HTTP, черги, SLI з Loki, сховища, версія), джерела з фіксованими `uid`, `allowUiUpdates: false` — правда в git. Частки в LogQL — `(… or vector(0)) / …`: інакше «0 збоїв» виглядає як порожня панель, тобто як «немає даних».
- **Алерти — правила Prometheus з unit-тестами** (`promtool test rules`, 9 сценаріїв): $ за день / місяць > 80% (стеля 0 у Fake/Ollama не дає ділення на нуль), DLQ не порожня, воркер не опитує чергу, 5xx > 5% (з порогом трафіку, щоб 1 помилка з 2 запитів не будила), Redis > 80% `maxmemory`, Postgres > 80% з'єднань, ціль недоступна, колектор падає. `make obs-check` і job `observability` у GitHub / GitLab перевіряють конфіги Prometheus, Alloy і Caddy.
- **Знахідка `[review]`: «споживачів 0» — не ознака мертвого воркера.** `queue:work` драйвера RabbitMQ не підписується на чергу (`basic.consume`), а опитує її (`basic.get` кожні 3 с), тому `consumers` завжди 0. Алерт «у черзі є робота, а споживачів немає», який я спершу написала, горів би постійно. Справжній сигнал життя — самі опитування: `get_empty` (черга порожня) + `get_ack` (взяв Job). Правило `DwellioQueueWorkerAbsent` спрацьовує, якщо 10 хв немає жодного опитування. Воно ж закриває known issue Дня 16 про воркерів без healthcheck. `+ consumers` у виразі — щоб правило не збрехало після переходу на `rabbitmq:consume`.
- **Знахідка: Grafana 13 запускає кожен вбудований backend-плагін окремим процесом** (CloudWatch, Elasticsearch, MSSQL, Jaeger… — 14 процесів по 20–35 МБ). З лімітом 192 МБ вона жила на стелі (2 093 події `memory.max`). Вимкнули 12 непотрібних (`GF_PLUGINS_DISABLE_PLUGINS`) і додали `GOMEMLIMIT`: 250+ → 164 МБ. `GOMEMLIMIT` — також для Loki й Alloy; Prometheus 3 виставляє його сам із cgroup.
- **Прод-образи не змінились за розміром**; у `Dockerfile` — нічого нового: версія для `dwellio_build_info` — це вже наявний `APP_VERSION` (git SHA).
  - *Як розповідати на співбесіді:* «Три стовпи — і в кожного своя робота. Метрики — для алертів і трендів, бо дешеві. Логи — для SLI, які потребують контексту (час до першого токена конкретної генерації), і для розслідування. Розподілене трасування на одному сервері з одним процесом на запит нічого б не додало — на 100× воно з'являється разом із розділенням на сервіси. І найважливіше: кожен алерт має тест і рядок у ранбуку "що робити"».

*Перевірено локально* (той самий `compose.prod.yaml`, Fake AI):
- Усі 9 цілей Prometheus `up`; `make prod-smoke` зелений; `https://localhost:8443/metrics` → 404.
- Кожен запит дашборду виконано через API Prometheus і Loki, синтаксичних помилок немає. Реальні дані: hit rate 57%, p95 latency 0.24 с, TTFT (Fake) 6 мс, версія `b66371e34ba8`. Datasource-и Grafana — `OK`, дашборд провізіонується в папку Dwellio.
- **DLQ drill:** тестове повідомлення в `generation.failed` → `DwellioDeadLetterQueueNotEmpty` пройшов `pending → firing` з правильним `summary`; після `purge` — погас.
- Пам'ять у простої: observability **383 МБ**, застосунок 355 МБ (прогноз ADR-006 — 384 МБ).
- Pest 473/473 (нові: формат Prometheus, ендпоінт, ізоляція колекторів, лог пошуку без тексту запиту, arch-тест колекторів), PHPStan 0, Pint, OpenAPI без змін, `actionlint`, `make obs-check`.

*Не перевірено:*
- Деградований пошук і невдала генерація на прод-стеку (Fake-драйвери не падають). Рядки логу перевірено Pest-тестами, а LogQL — на порожніх даних.
- Алерти $, воркера, 5xx, Redis і Postgres наживо — лише `promtool test rules`.
- Нічого з цього не працювало на EC2: AWS-акаунт ще закритий.

*Known issues Дня 19:*
- **Алерти нікуди не доставляються:** Alertmanager не піднято (≈ 30 МБ і канал доставки). Стан видно лише в Grafana і на `/alerts` у Prometheus. Наступний крок — Grafana contact point або Alertmanager з Telegram-ботом (токен — у SSM з Дня 18).
- `postgres-exporter` ходить під власником БД, а не під роллю `pg_monitor`. Least privilege — окремою міграцією або init-скриптом разом із Днем 18.
- `GRAFANA_ADMIN_PASSWORD` через `env_file` потрапляє і в оточення PHP-контейнерів (як і решта `.env.prod`) — розв'язується разом із секретами в SSM (День 18).
- Логи dev-оточення (Sail) у Loki не йдуть: повний ланцюжок обкатується на локальному прод-стеку. Dev-профіль `obs` дає лише метрики `/metrics` і RabbitMQ.
- Метрики `_today` — накопичення з 00:00 UTC, тож графік «токени за день» щоночі падає до нуля, а швидкість витрат рахується `deriv()` по gauge, а не `rate()`.

**День 20 — бекапи і restore drill**
- `pg_dump` за systemd timer → S3 (SSE, lifecycle 30 днів уже в Terraform); інстанс може лише писати.
- Перевірений restore: дамп відновлюється в окремий контейнер, звірка кількості рядків і ембедингів, заміряні RTO/RPO у README.

*Як реалізовано (2026-12-04):* ранбук — `docs/runbooks/backup-restore.md`.
- **`scripts/backup.sh`** (на хості, не в контейнері; `pg_dump` — усередині `pgsql`, тож версія клієнта = версія сервера):
  - **маніфест зі снапшота дампу:** `psql` у coproc відкриває `REPEATABLE READ` транзакцію, `pg_export_snapshot()` → у ній же рахує точні `count(*)` по таблицях, версії розширень і список індексів (`scripts/sql/backup-manifest.sql`) → `pg_dump -Fc --snapshot=<id>`. Маніфест описує рівно вміст дампу, тому drill звіряє рядки точно, а не «приблизно». Перевірено під записом: 400 вставок паралельно з бекапом, у снапшоті 102 — після restore ті самі 102;
  - `pg_restore --list` до завантаження (битий архів не стане «успішним бекапом»), SHA-256 у маніфесті, `aws s3 cp --checksum-algorithm SHA256`; дамп першим, маніфест другим (маніфест у S3 = бекап завершено);
  - контейнер шукається за мітками Compose, ім'я БД і користувач — зі змінних самого контейнера: скрипту не потрібні ні `.env.prod`, ні пароль;
  - порожній `BACKUP_BUCKET` — помилка; локально лише явний `BACKUP_LOCAL_ONLY=1`; `flock` від паралельного запуску; 3 останні дампи лишаються на диску.
- **systemd** (`deploy/systemd/`): `oneshot` під root (потрібен `docker.sock`) з `ProtectSystem=full`, `ProtectHome`, `PrivateTmp`, `Nice=10`, `IOSchedulingClass=idle`; таймер 01:30 UTC + до 15 хв, **`Persistent=true`** — інстанс вимикаємо на ніч (FinOps), пропущений бекап відпрацює після старту. Юніти ставить і оновлює `deploy.sh`; `/etc/dwellio/backup.env` (бакет, префікс, регіон, без секретів) пише `user_data` з Terraform.
- **Метрики без нового контейнера:** скрипт пише textfile (`last_run_success`, `last_success_timestamp`, розмір, тривалість), вбудований в Alloy `prometheus.exporter.unix` лише з колектором `textfile` його віддає, Prometheus скрейпить `alloy:12345/api/v0/component/…/metrics`. Альтернативи — окремий node_exporter або Pushgateway (ще контейнер і пам'ять на t3.small). Невдача не стирає час останнього успіху — від нього рахує `DwellioBackupStale`.
- **Алерти:** `DwellioBackupFailed` (одразу), `DwellioBackupStale` (> 26 год, `for: 15m` на нічний catch-up), `DwellioBackupNeverRan` (`up{job="backup"} == 1 unless …` замість `absent()`: на dev-стеку без цілі `backup` absent горів би завжди). 4 нові unit-тести promtool. Знахідка: тест з `interval: 1h` проходив «на порожнечі» — між точками далі за 5 хв lookback ряд зникає; інтервал 5m.
- **`scripts/restore-drill.sh`:** SHA-256 → одноразовий `pgvector/pgvector:pg<major з маніфесту>` з `--network none` → `pg_restore --exit-on-error` під тим самим користувачем, що на проді → звірка відбитка (`scripts/verify-manifest.py`) → індекси валідні → KNN через `listing_embeddings_hnsw_idx` знаходить сам себе на відстані 0 → заміри. Знахідка: `pg_isready` через сокет відповідає «готово» ще тимчасовому init-серверу образу, тому `-h 127.0.0.1`.
- **`scripts/restore-prod.sh`** — справжнє відновлення: спершу drill на тому самому дампі (битий дамп виявляється до `DROP`), підтвердження ім'ям проєкту, зупинка `web`/`app`/Reverb/воркерів, `DROP DATABASE … WITH (FORCE)` → `pg_restore` → `ANALYZE` → звірка → `docker start` тих самих контейнерів → healthcheck-и. Упало посередині — застосунок лишається зупиненим. Знахідка: `docker exec -i` у drill «з'їдав» stdin, з якого потім читалося підтвердження → drill тепер з `</dev/null`.
- **Доступ до дампів:** інстанс — лише `PutObject`, `dwellio-tf` — лише `ListBucket`, читає тільки аварійний `dwellio-owner`; на сервер дамп потрапляє через presigned URL на 15 хв, а не через право читати бакет.
- **CI:** `ci-smoke.sh` після smoke бекапить живий стек і проганяє drill — несумісна з `pg_restore` зміна схеми падає в PR.
- **Make:** `prod-backup`, `restore-drill [f=]`, `prod-restore [f=]`, `backup-list`, `restore-drill-s3 key=` (бакет — з `terraform.tfvars`).

*Перевірено (локальний прод-стек):*
- Бекап ≈ 1 с, дамп 780 КіБ (база 14 МБ: 300 квартир, 275 ембедингів, 5 оголошень).
- Drill: 5–7 с (старт одноразової БД 3–5 с, `pg_restore` < 1 с, звірка ≈ 1.2 с). Негативні: змінений байт → `sha256 mismatch`; маніфест із 301 квартирою → `MISMATCH`; обрізаний дамп з «правильною» сумою → `pg_restore` падає; контейнери drill прибираються.
- `make prod-restore`: **простій 11.4 с**, після — `prod-smoke` OK (пошук, WebSocket 101, генерація до `completed`).
- Алерт наживо: бекап з неіснуючим проєктом → `DwellioBackupFailed` firing за ~1 хв; успішний бекап → inactive.
- S3-шлях — на Adobe S3Mock (MinIO з Docker Hub / quay.io недоступний без логіна): завантаження, ключі `pg_dump/YYYY/MM/DD/`, скачування назад і drill — PASSED.
- `make obs-check`, `make tf-validate`, рендер `user_data` + `bash -n`, `systemd-analyze verify`, shellcheck усіх скриптів. PHP-коду не змінено.

*Не перевірено:*
- Нічого на EC2 (акаунт ще закритий): IMDSv2-облікові дані для `aws s3 cp`, systemd-юніти наживо, `Persistent=true` після stop/start, RTO сценарію «інстанс втрачено».
- Збереження контрольної суми на боці S3 (`head-object --checksum-mode ENABLED`) — мок її не повертає.
- Новий крок `ci-smoke.sh` — лише симуляцією тих самих команд локально; перший справжній прогін — у CI.

*Known issues Дня 20:*
- **`tf-destroy` видаляє бекапи** разом із бакетом (`force_destroy` демо). *День 25: свідомо лишено* (демо має згортатися в $0), але з запобіжником — підтвердження іменем бакета і `make backup-pull` перед destroy. Для проду — бакет у `bootstrap` з `prevent_destroy` і реплікою в інший акаунт/регіон.
- Роль інстансу може перезаписати існуючий ключ; оригінал живе лише 7 днів (noncurrent versions). Повний захист — S3 Object Lock, несумісний з `destroy` демо-бакета.
- RPO 24 год (логічний дамп). PITR (WAL-G / pgBackRest з WAL у S3) — кандидат на тиждень 6 разом із SLO.
- Redis не бекапиться: втрата тому обнуляє денний $-лічильник — ще один денний бюджет може бути витрачено. Запобіжник — ліміти в консолях провайдерів.
- Алерти бекапу, як і решта, нікуди не доставляються (known issue Дня 19).

**~~День 21 — буфер і README~~** → перенесено в розділ 4.3: README «Деплой на AWS» — День 26 (живий AWS), фінальний README — День 27.

## 4.3 Стислий план (дні 21–27): замість тижнів 4–6

> **Чому стиснули (2026-12-04, після Дня 20).** Тижні 1–3 показали, що один «день» плану — це одна робоча сесія, а не календарний день. Старий розпис (дні 21–42) закладав тиждень на кожну тему. Новий — по одній сесії на тему, з тими самими DoD із `docs/roadmap.md`, але без KEDA. Час економимо на написанні коду, а не на перевірках: кожна сесія, як і раніше, закінчується «Перевірено / Не перевірено / Known issues».
> **Головна залежність — AWS-акаунт закрито до перевірки особи.** На EC2 ще нічого не працювало: ні перший деплой (День 16), ні OIDC/SSM (День 17), ні бекап (День 20). Тому все, що можна написати й перевірити без акаунта, робимо в Дні 21, а живий прогін виділено в окремий **плаваючий День 26**: він іде одразу, щойно акаунт відкриють, навіть якщо це станеться посеред Днів 22–25. Дні 22–25 від AWS не залежать.

**День 21 — прод-контур без акаунта (борг Днів 17–18)**
- Секрети в SSM Parameter Store (`SecureString`) у Terraform + читання роллю інстансу при старті замість `.env.prod` на диску; пароль Redis — у конфіг-файлі, а не в `--requirepass` (видно в `ps`); `GRAFANA_ADMIN_PASSWORD` не потрапляє в оточення PHP-контейнерів (known issues Днів 16 і 19).
- OIDC-роль CI (довіра до репозиторію й гілки `main`) і окрема політика `dwellio-terraform-deployer-iam` (ліміт розміру політики з Дня 15); boundary з `ssm:SendCommand` лише на свій інстанс.
- CD: job деплою в GitHub Actions через SSM Run Command (міграції + откат на попередній тег образу), `when: manual` deploy-job у `.gitlab-ci.yml`.
- IAM-аудит офлайн-планом: роль інстансу, роль CI, Security Group 80/443. `postgres-exporter` під роллю `pg_monitor`.
- Опційно: доставка алертів (Grafana contact point → Telegram, токен у SSM) — known issue Дня 19.
- DoD: `make tf-validate`, офлайн `plan`, `actionlint`, локальний прод-стек стартує з секретами з мок-джерела. Живий прогін — День 26.

*Результат Дня 21 (2026-12-06).* Акаунт відкрили на початку сесії, тому день почався з живого bootstrap (ADR-007), а `plan` для обох стеків — уже справжній, не офлайн.
- **Доступ до AWS (ADR-007):** акаунт у моделі «Projects» — вхід через Builder ID, SCP організації AWS забороняє IAM-користувачам консоль. Замість `dwellio-admin`/`dwellio-tf` — ланцюжок ролей: `dwellio-owner` (`aws login`) → `dwellio-terraform-deployer` (`sts:AssumeRole`). IAM-користувачів і access keys в акаунті немає.
- **Секрети в SSM:** `terraform/envs/prod/secrets.tf` — 8 `SecureString` у `/dwellio/prod/*`: ephemeral `random_password` → `value_wo` (write-only). У state і plan-файлі значень немає, ротація — `secrets_version`. Ключі AI вводить людина (`put-parameter` під `dwellio-owner`). Роль інстансу — лише `ssm:GetParametersByPath` на своє дерево + `kms:Decrypt` через SSM.
- **Сервер:** `scripts/fetch-secrets.sh` → tmpfs `/run/dwellio/secrets.env` (600) при кожному `deploy.sh`; compose отримує його другим `--env-file`. `.env.prod` тепер без секретів. У PHP-контейнери секрети йдуть явним списком у `x-app.environment` — `GRAFANA_ADMIN_PASSWORD` і пароль експортера PHP більше не бачить (known issue Дня 19 закрито).
- **Redis:** пароль у `requirepass` конфіг-файлу в tmpfs, `env -u` прибирає його з оточення процесу, `redis-server` — під uid redis, а не root (`docker top`: `redis-server *:6379`). Known issue Дня 16 закрито.
- **postgres-exporter** під роллю `dwellio_exporter` з `pg_monitor` (`scripts/pg-exporter-role.sh`, ідемпотентно в `deploy.sh` і `make prod-migrate`), а не власником БД.
- **CD:** `terraform/bootstrap/ci_deploy.tf` — SSM-документ `dwellio-deploy` (`action=deploy|rollback`, `tag` з `allowedPattern`), OIDC GitHub + роль `dwellio-ci-github` (лише `repo:…:ref:refs/heads/main`), опційно GitLab. Роль CI уміє рівно одне — цей документ на інстансі з тегом `Name=dwellio-prod-app`; довільний shell (`AWS-RunShellScript`) їй недоступний. `scripts/ci-deploy.sh` спільний для GitHub job-а `deploy` (після `publish`, вмикається змінною `AWS_DEPLOY_ROLE_ARN`) і ручного GitLab job-а; невдалий деплой → `scripts/rollback.sh` (останній успішний рядок `.deploy-history`) і червоний job. Без стороннього action: токен бере `curl`, `AssumeRoleWithWebIdentity` робить AWS CLI.
- **Ліміт розміру політики:** IAM-частину deployer винесено в `dwellio-terraform-deployer-iam` (основна була 5330 з 6144 символів).

*Перевірено:*
- Bootstrap застосовано наживо (16 ресурсів); під роллю deployer: `tf-init` з remote state, `plan` прод-стеку без `AccessDenied`; негативні тести — `iam:CreateUser`, `AttachRolePolicy AdministratorAccess` на себе → `AccessDenied`, `m7i-flex.large` → validation.
- Живі плани після змін Дня 21: bootstrap +7 / ~1 (deployer), prod — 31 ресурс (22 + 8 секретів + політика ролі); Security Group — лише 80/443 ingress.
- Bootstrap Дня 21 застосовано (+7 / ~1): документ `dwellio-deploy` — `Active`, trust ролі `dwellio-ci-github` — `aud` + `sub = repo:Vitaliy070516/dwellio:ref:refs/heads/main`; прод-план під deployer після поділу політики — ті самі 31 ресурс.
- Політика CI (`iam simulate-custom-policy`): `dwellio-deploy` — allowed; `AWS-RunShellScript`, інстанс з іншим `Name`, `StartSession`, `GetParameter` секрету — denied.
- **Знахідка:** `simulate-principal-policy` у цьому акаунті повертає `explicitDeny` (`AllowedByOrganizations: false`) навіть для дій, які наживо працюють (`ec2:DescribeInstances` під deployer). Симулятор не бачить SCP організації AWS і рахує її як deny — тож перевіряємо політики через `simulate-custom-policy`, а SCP — лише живими викликами.
- `make secrets-test` (moto як мок SSM): розшифровка SecureString, чуже дерево не потрапляє, файл 600, без обов'язкового ключа — помилка і жодного файлу.
- Локальний прод-стек на мок-джерелі `.env.prod.secrets` (старі значення перенесено, томи цілі): `prod-up` зелений, `prod-migrate` створив роль експортера, `pg_up = 1`, `make prod-smoke` — OK до генерації `completed`. У PHP-контейнерах — лише свої 8 секретів, у Grafana — жодного `APP_KEY`.
- `make tf-validate`, `actionlint`, shellcheck усіх скриптів, `init-env-prod.sh` в обох режимах (localhost → з мок-секретами; домен → без секретів).

*Не перевірено:*
- Будь-що на EC2: `fetch-secrets.sh` з IMDSv2, SSM-документ наживо, CI-деплой і откат — День 26.
- GitLab OIDC: невідомий `gitlab_project_path`, роль не створюється, доки його не задано.
- `ci-smoke.sh` з новою схемою секретів — перший прогін у GitHub Actions.
- Доставка алертів у Telegram (опційний пункт) — не робили.

*Known issues Дня 21:*
- Секрети все ще в конфігурації контейнерів на диску Docker (`/var/lib/docker/containers/*/config.v2.json`, root). Повне рішення — compose `secrets:` (файли в tmpfs) з підтримкою `*_FILE` у застосунку.
- `dwellio-owner` = повні права, захищені лише MFA Builder ID і 12-годинною сесією. SCP власної організації недоступні на Free Plan.
- Deployer може прочитати значення секретів (`ssm:GetParameter` + ключ aws/ssm) — та сама межа «хто деплоїть, той бачить секрети», що й у runbook.
- Ротація паролів БД / Redis / RabbitMQ через `secrets_version` змінить SSM, але не томи: потрібні ще `ALTER USER` і `rabbitmqctl change_password` — не автоматизовано.

**День 22 — Kubernetes (мінімум)**
- k3d у WSL2, Kustomize `base` + overlays `local`/`prod`: Deployment (web, Reverb, воркери), Service, Ingress, ConfigMap, Secret, PVC (Postgres), HPA для web і воркерів.
- KEDA (масштабування за довжиною черги RabbitMQ) не робимо — лише як аргумент у розділі про 100× (ADR-002 уже його згадує).
- DoD: `kubectl apply -k overlays/local` піднімає стек; пошук і генерація до `completed` працюють у кластері.

*Результат Дня 22 (2026-12-06).* Ранбук — [`docs/runbooks/k8s-local.md`](runbooks/k8s-local.md).
- **Кластер:** k3d v5.9.0, k3s `v1.35.5-k3s1` (версію зафіксовано в `k8s/k3d-config.yaml`), 1 server-вузол без agent-ів, Ingress (Traefik) на `localhost:8090`. З коробки: metrics-server (HPA), local-path (PVC), kube-router (NetworkPolicy).
- **`k8s/base`:** `web` = php-fpm + Caddy sidecar в одному поді (одна версія коду в парі під час rolling update, FastCGI по 127.0.0.1); `reverb`; `worker-embeddings` і `worker-generation`; Job `dwellio-migrate` (`migrate --isolated` + топологія RabbitMQ, ретраї з backoff замість `depends_on`); StatefulSet-и `pgsql` / `redis` / `rabbitmq` з PVC і headless Service; Ingress (`/app/` → Reverb, решта → Caddy); HPA за CPU (web 1–4, embeddings 1–3, generation 1–2); NetworkPolicy (default deny, сховища — лише від подів `dwellio.io/php`, їхній egress — лише DNS). ConfigMap / Secret — генератори Kustomize з хешем у назві: зміна конфігу = rolling update.
- **Безпека подів:** `automountServiceAccountToken: false`, PHP — uid 82, Caddy — uid 1000 з read-only root FS, `drop: [ALL]`, seccomp `RuntimeDefault`; namespace — PSA `baseline` enforce + `restricted` warn/audit. `TRUSTED_PROXIES=10.42.0.0/16` — край тепер Traefik, справжній IP лише в X-Forwarded-For.
- **`overlays/local`:** образи `dwellio-{app,web}:local` через `k3d image import` (без реєстру), Fake-драйвери AI, http без Secure-cookie, Secret із `secrets.env` (`make k8s-secrets`, 600, у `.gitignore`). **`overlays/prod`:** GHCR з тегом = git SHA (CD — `kustomize edit set image`), TLS через cert-manager, `ExternalSecret` з SSM `/dwellio/prod/*`, web мін. 2 репліки, PVC Postgres 20Gi. Живого прод-кластера немає (EKS ≈ $73/міс за control plane) — перевіряється збіркою.
- **Makefile:** `k8s-cluster`, `k8s-secrets`, `k8s-images`, `k8s-deploy` (server-side apply + Job + rollout), `k8s-seed`, `k8s-smoke`, `k8s-status`, `k8s-validate`, `k8s-stop`, `k8s-delete`.

*Знахідки:*
- **Traefik трактує `pathType: Prefix` як рядковий префікс:** `/app` ловив і `/apps/{id}/events`, тож HTTP API Reverb був доступний ззовні (smoke: 401 від Reverb замість 404 від Caddy). Виправлено шляхом `/app/`.
- **`lifecycle.stopSignal` мовчки відкидається** API-сервером 1.35 (alpha-прапорець `ContainerStopSignals`): `apply` щоразу писав `configured`, а в живому об'єкті поля не було. Reverb отримував би SIGQUIT (аварійне завершення). Замінено на `preStop`: пауза 3 с → `kill -TERM 1` (tini пересилає Reverb). У логах — `Gracefully terminating connections`, под завершується за ~5 с.
- **Client-side apply і `volumeClaimTemplates`:** список без merge-ключа, сервер дописує `status` → StatefulSet-и «змінювались» на кожному apply. Перейшли на server-side apply (`--server-side --force-conflicts`; `replicas` у Deployment-ах під HPA не задано, тож масштаб HPA не перехоплюємо). Після переходу `kubectl diff` — без змін.
- **Проби RabbitMQ їли CPU:** кожен `rabbitmq-diagnostics` — окрема Erlang VM; ping кожні 15 с + status кожні 30 с = 0.3–0.9 CPU при порожніх чергах (брокер у `top` — 0%). Readiness → TCP-порт AMQP, liveness → `ping` раз на хвилину: 9–74m у спокої.
- **Docker Desktop (containerd image store) + `k3d image import`:** мультиплатформні образи (pgvector, redis, rabbitmq) імпортуються «успішно», але в containerd вузла їх немає — у tar є індекс з посиланнями на інші платформи без їхніх шарів. Обхід: `docker save --platform linux/amd64` у tar → `k3d image import <tar>`. Власні образи (одна платформа) імпортуються напряму.
- **PostgreSQL і `fsGroup`:** свідомо без нього — kubelet зробив би `chmod g+rwX` на томі, а Postgres не стартує з PGDATA ширшим за 0750.

*Перевірено:*
- Перший `make k8s-deploy` на порожньому кластері: Job міграцій — 3 падіння (DNS `redis` ще не існував: у headless Service немає записів, доки под не Ready) і успіх на 4-й спробі; воркери — по 3 рестарти до готовності RabbitMQ, далі стабільно. Тобто порядок старту без `depends_on` самовідновлюється.
- `make k8s-seed` (275 квартир у черзі ембедингів) → HPA підняв `worker-embeddings` до 3, `web` — до 2; metrics-server бачить CPU.
- `make k8s-smoke` через Ingress: `/up`, заголовки безпеки, immutable-статика, `/apps/*` → 404, `/api/listings`, `/api/search`, WebSocket 101, генерація до `completed`.
- NetworkPolicy: под без мітки → `pgsql:5432` не відповідає; под з `dwellio.io/php=true` і `web` → доступ є.
- `make k8s-validate`: обидва overlay-ї збираються, копія конфігу RabbitMQ збігається з `docker/rabbitmq/rabbitmq.prod.conf`, server-side dry-run — OK.
- Пам'ять: вузол k3d ≈ 1.7 ГБ разом із системними подами (стек у спокої: Postgres 50 МіБ, RabbitMQ ~110 МіБ за власним обліком, кожен php-fpm 40–60 МіБ).

*Не перевірено:*
- `overlays/prod` наживо (немає кластера, cert-manager і External Secrets Operator) — лише збирається.
- Справжній IP клієнта через `TRUSTED_PROXIES=10.42.0.0/16` (ліміти «на IP») — конфігурацію пояснено, але окремого тесту не було.
- Масштабування HPA під HTTP-навантаженням — День 23 (k6).

*Known issues Дня 22:*
- kube-router застосовує NetworkPolicy до нового пода із затримкою ~1–2 с: перше з'єднання PHP-пода до сховища може не пройти. Readiness `/up` не ходить у БД, тож новий под від HPA може отримати трафік у цей проміжок.
- `FailedPreStopHook` в подіях при кожній зупинці Reverb: контейнер завершується, поки хук ще «спить». Це шум, а не помилка; зникне, коли `ContainerStopSignals` стане beta (тоді — `lifecycle.stopSignal: SIGTERM`).
- Воркери, що виходять за `--max-jobs` раніше ніж за 10 хв роботи, отримують експоненційну паузу перезапуску від kubelet (CrashLoopBackOff рахує й вихід з кодом 0).
- HPA воркерів за CPU — слабкий сигнал для I/O-bound генерації; правильно — KEDA за довжиною черги (аргумент для 100×).
- PHP-поди без `readOnlyRootFilesystem`: код недоступний на запис через власника (root), але `bootstrap/cache` з образу довелося б копіювати в emptyDir initContainer-ом.
- Job міграцій незмінний: новий образ потребує `delete job` перед apply (робить `make k8s-deploy`; у проді — CD-крок або хук Argo CD).
- Сховища в кластері — лише для стенду; у хмарі — RDS / ElastiCache / Amazon MQ або оператори.

**День 23 — навантаження і HPA**
- k6-сценарії: пошук (з кешем і без), CRUD, генерація (Fake-драйвер, щоб не палити токени). HPA масштабує web під навантаженням.
- Результати (RPS, p95, кількість подів у часі, де вузьке місце) — у `docs/load-testing.md`; вони ж — вхідні дані для 100× на Дні 27.
- DoD тижня 4 з `docs/roadmap.md` закрито.

*Результат Дня 23 (2026-12-06).* Звіт — [`docs/load-testing.md`](load-testing.md), запуск — [`docs/runbooks/k8s-local.md`](runbooks/k8s-local.md#навантажувальні-тести-день-23).
- **Інструменти:** k6 2.4.0 у контейнері в мережі k3d (open model, `ramping-arrival-rate`, сходинки з `STAGES`); сценарії `loadtest/{search,crud,generation,hpa}.js`; `scripts/loadtest.sh` + `scripts/k8s-watch.sh` (HPA, Ready-поди, CPU web, пам'ять Redis у CSV); `scripts/loadtest-report.py` (зведення по вікнах, Markdown). Make: `k8s-load-up` / `k8s-load-down`, `load-search|crud|generation|hpa`, `k8s-deploy OVERLAY=…`.
- **Overlay-ї `loadtest`** (без лімітів на IP, `DEMO_MODE=false`, без денних бюджетів токенів) і **`loadtest-io`** (+ `AI_FAKE_LATENCY_MS=400`: Fake-ембединг і Fake-розбір запиту «чекають на мережу»; новий параметр `dwellio.ai.fake_latency_ms`, за замовчуванням 0, Pest на затримку).
- **Цифри:** под web тримає ≈ 40 RPS пошуку (межа — `pm.max_children=4`, закон Літтла, а не CPU), ≈ 33m CPU на RPS; CRUD ≥ 50 RPS p95 < 100 мс; система — ≈ 60–70 RPS змішаного трафіку, і стелю задає PostgreSQL. HPA: 1 → 3 поди за ≈ 90 с, плато на 61% проти цілі 70%, scale-down 3 → 1 за ≈ 7 хв.

*Знахідки й виправлення:*
- **Проби php-fpm під перевантаженням** (виправлено, `web.yaml`): readiness `/up` і liveness FastCGI-ping стояли в черзі тих самих 4 воркерів. Под ставав NotReady за 10 с → Traefik без endpoint-ів → 503 усім; ще трохи — і рестарт php-fpm на піку. Liveness → `tcpSocket: 9000` (master приймає з'єднання в backlog), readiness `failureThreshold` 2 → 6. Помилки на тому ж тесті: 7.8% → 4.8%, а на змішаному трафіку з HPA — 0 до провалу на 300–390 с (розділ 4 звіту).
- **HPA відкалібровано** (`web.yaml`): `requests.cpu` php-fpm 100m → 1000m. Ціль 70% ≈ 20 RPS на под = половина ємності. Раніше HPA показував 300–1100% і тримав максимум подів від будь-якого навантаження.
- **`queue:work --sleep=3` у воркері генерації** (виправлено → `--sleep=0.5` у k8s, обох Compose і Makefile): на порожній черзі старт генерації затримувався на 0–3 с. Час до `completed` (Fake): середнє 1.7 → 0.59 с, p95 3.3 → 0.62 с.
- **`k8s-load-down` скидає глобальну денну стелю генерацій:** k6 зарахував 1 152 генерації, і після повернення демо-ліміту (50/добу) генерація була закрита до кінця доби (smoke впав на 429).

*Перевірено:* усі сценарії на стенді (дати й сирі результати — `loadtest/results/`, у `.gitignore`); `make check` (Pint, PHPStan, OpenAPI, Pest 475, Vitest 38); `make k8s-validate`, `make obs-check`, `docker compose config` для обох Compose; `make k8s-smoke` після `k8s-load-down` — зелений, генерація до `completed`; `make k8s-load-up` після ручного `patch hpa` повернув `maxReplicas: 4` (server-side apply з `--force-conflicts` забирає поле назад).

*Не перевірено:* довжина черги `embeddings` під час CRUD; WebSocket/Reverb під навантаженням (k6 опитував GET); кілька вузлів (k6 ділить CPU з кластером); причина провалу на 300–390 с HPA-тесту — лише непрямо (≈ 85% стелі бази + збурення на спільному вузлі). Зміни `--sleep` у Compose наживо не перезапускались (лише `config`).

*Known issues Дня 23 (→ День 24):*
- ~~**Критично — Redis: кеш запитів пошуку з необмеженою кардинальністю + `noeviction`.**~~ Закрито на Дні 24 (ADR-008). Було: Вектор запиту — 32.9 КБ (серіалізований PHP-масив), TTL 24 год, `maxmemory 96mb` → ≈ 2 900 унікальних запитів, після чого падає запис **rate limiter-а й лічильників бюджету** → 500 на пошуку й генерації. З лімітом 30/хв один IP досягає цього за ≈ 100 хв. Варіанти — розділ 6.1 звіту.
- **PostgreSQL — стеля системи:** (FTS і trigram через індекси — День 24; trigram на довгих описах лишається дорогим, див. known issues Дня 24) FTS (`to_tsvector()` на кожен рядок) і trigram (`word_similarity()` без індексу) — Seq Scan, ≈ 62 з 65 мс CPU бази на пошук.
- **HPA за CPU не бачить I/O:** (bulkhead і запобіжник — День 24: под більше не тоне в очікуванні; масштабування за насиченістю php-fpm — 100×) з AI-затримкою 0.8 с под тримає 4.5 RPS, p95 22 с, 503 — а HPA на 15% CPU не додає подів. Рішення — таймаут / circuit breaker / bulkhead (уже в плані Дня 24) і масштабування за часткою зайнятих воркерів php-fpm (100×).
- ~~Fake-клієнти накопичують виклики в масивах~~ Закрито на Дні 25: історія обмежена 100 записами, лічильник `callCount()` окремо; тест пам'яті воркера. Було: (`embeddedTexts()`, `prompts()`) — у довгоживучому воркері з `driver=fake` це повільний витік пам'яті (рятують `--max-jobs` / `--memory`).

**День 24 — стійкість і якість пошуку (бекенд)**
- Гарячий шлях: окремий короткий таймаут ембедингу запиту, circuit breaker після збою провайдера, bulkhead — ліміт одночасних AI-викликів пошуку з миттєвою деградацією (known issues Дня 13).
- Trigram-гілка через оператор `<%` + `SET LOCAL pg_trgm.word_similarity_threshold`, перевірка `EXPLAIN` і бенчмарк на ~30k рядків.
- «Біля метро» — м'який буст ранжування замість жорсткого `WHERE ≤ 500 м` (known issue Дня 9).
- **З Дня 23 (k6):** Redis — розділити «стан» (`noeviction`: бюджет, rate limit, pub/sub) і «кеш» (`allkeys-lru`) або хоча б зберігати вектор запиту як упаковані float32 (4 КБ замість 33) з коротшим TTL; FTS — збережена колонка `tsvector` + GIN замість `to_tsvector()` на кожен рядок; повторити `make load-hpa` і `make load-search MODE=uncached` для порівняння.
- DoD: `search:eval` не гірший за поточний, Pest на збій провайдера / таймаут / відкритий запобіжник; `load-search MODE=uncached` не валить Redis.

*Результат Дня 24 (2026-12-06).* Цифри — [`docs/load-testing.md`, розділ 8](load-testing.md#8-після-дня-24), рішення про Redis — [ADR-008](adr/008-redis-state-vs-cache.md).

*Redis: «стан» і «кеш» окремо (критичний known issue Дня 23):*
- Кеш розбору й вектора запиту — у новому `redis-cache` (`allkeys-lru`, `maxmemory 48mb`, без AOF): сховище `search` у `config/cache.php`, вибір через `SEARCH_CACHE_STORE`. Redis «стану» (`noeviction`, AOF) тримає лише бюджет, rate limit, запобіжники, pub/sub. Compose (dev і prod) + k8s (Deployment без PVC, та сама NetworkPolicy за міткою `dwellio.io/data`).
- `Search\Services\QueryCache`: вектор — `pack('g*')` (4 КБ даних, ≈ 5.3 КБ у Redis проти 32.9 КБ), ключ `search:qvec:v2:*`, TTL 6 год; **fail-open** — будь-яка помилка кешу = промах + warning, з'єднання з таймаутом 0.5 с і без ретраїв.
- k6 `MODE=uncached`, 6 614 унікальних запитів: 0 помилок, p95 150 мс; Redis «стану» 1.85 МБ, кеш 36 / 48 МБ, `evicted_keys` 0 (День 23: 100% 500 після ≈ 2 900 запитів).

*Гарячий шлях AI (known issues Днів 13 і 23):*
- Новий контракт `AI\Contracts\QueryEmbeddingClient` (extends `EmbeddingClient`): той самий драйвер і модель, що в індексації, але таймаут `AI_QUERY_EMBEDDING_TIMEOUT=3` (індексація — 30 с). Окремий тип, а не параметр: з конструктора видно, яку поведінку отримуєш; Architecture test забороняє `Search` брати звичайний `EmbeddingClient`.
- `AI\Resilience\HotPathGuard` = **circuit breaker** (`CircuitBreaker`: 5 збоїв поспіль за 30 с → 30 с без викликів → одна проба half-open через `add` = SET NX; стан у Redis «стану», спільний для подів) + **bulkhead** (`Bulkhead`: N іменованих замків `ai:bulkhead:{hostname}:search:{slot}`, без очікування; TTL замка = таймаут + 2 с, тож убитий процес не «з'їдає» слот). Вичерпаний бюджет запобіжник не рахує. Відмова — виняток контракту (`EmbeddingFailedException` / `StructuredOutputFailedException`), тож пошук деградує тим самим шляхом, що й при падінні провайдера.
- Ланцюжок декораторів: `Resilient*Client` → `Budgeted*Client` → адаптер / Fake. `StructuredOutputClient` має єдиного споживача (розбір запиту), тому гарячий шлях — на весь контракт.
- Метрики `dwellio_ai_circuit_state{target,state}`, `dwellio_ai_hot_path_rejections_total{target,reason}`; алерт `DwellioAiCircuitOpen` («жодного scrape у closed за 5 хв» — короткий half-open між паузами його не скидає), promtool-тест.
- Наживо (dev, Ollama вимкнена): перші 5 пошуків — 6.4 с (DNS-помилка до `ollama` × 2 виклики), далі запобіжник відкритий — 70 мс, `circuit_state{state="open"} 1`.
- k6 `loadtest-io` (Fake-AI 400 мс, 2 поди): 11.5 RPS без помилок, p95 936 мс, 51% відповідей деградовані bulkhead-ом за ≈ 100 мс (День 23, 1 под: 4.5 RPS, p95 22 с, 60% 503).

- k6 `load-hpa` (60 RPS змішаного трафіку, той самий сценарій, що на Дні 23): 27 073 запити, p95 550 мс, **0 помилок**, провалу на плато немає (День 23: p95 5.2 с, 2.1% 503).

*SQL пошуку:*
- FTS — збережена згенерована колонка `search_tsv` (`GENERATED ALWAYS AS (to_tsvector('simple', title || ' ' || description)) STORED`) + GIN; старий індекс за виразом прибрано. У `Listing::$hidden`.
- Trigram — оператор `? <% doc` + `set_config('pg_trgm.word_similarity_threshold', ?, true)` (= `SET LOCAL`, але з біндінгом) у транзакції пошуку; поріг — `dwellio.search.trigram_threshold`. **Знахідка `EXPLAIN`:** навіть з оператором планувальник обирав Seq Scan: `word_similarity` має `COST 1`, а `random_page_cost=4` (дефолт для HDD) робить bitmap-скан дорожчим. `random_page_cost=1.1` (SSD/gp3) у Compose dev/prod і k8s → GIN-індекс, trigram у 2–4× швидший.
- `make search-bench` (`scripts/search-bench.sh`): одноразова база `dwellio_bench`, dev-дані × 100 = 30 000 квартир (ембединги з шумом), медіана 7 прогонів `EXPLAIN ANALYZE`. FTS: 62–653 мс → 10–123 мс; trigram: 1.6–2.9 с → 0.4–2.9 с; увесь гібридний запит: 1.6–3.6 с → 0.43–3.0 с (таблиця — `docs/load-testing.md`, розділ 8).

*«Біля метро» — м'який буст (known issue Дня 9):*
- LLM-поле `max_metro_distance_m` тепер іде в `ParsedQuery::$nearMetroM`, а не у фільтри; явний параметр API `max_metro_distance_m` лишився жорстким. Бонус до RRF: `weight / (rrf_k + 1) × близькість`, близькість = 1 до бажаної відстані, далі лінійно до 0 на подвійній, `NULL` → 0. Пошук без тексту з вподобанням — ближчі до метро спершу.
- API: `meta.preferences.near_metro_m` (OpenAPI перегенеровано).
- `search:eval` на тих самих даних (bge-m3 + qwen2.5:3b): **було 0.967 / 0.967 → стало 0.993 / 1.000**; «біля метро Лук'янівська» 0 → 1.

*Перевірено:* Pest 500+ (запобіжник: відкриття, скидання серії, half-open — успіх / провал / конкурентна проба, бюджет не рахується; bulkhead: повний → миттєва відмова, слот звільняється після збою, окремо на інстанс, 0 = вимкнено; пошук з відкритим запобіжником не викликає провайдера; float32 ≈ 4 КБ і точність 1e-6; fail-open кешу; метро-буст і жорсткий явний фільтр; trigram через `<%` і поріг з конфігу; синхронність `search_tsv`; метрики `/metrics`; власний таймаут ембедингу запиту); PHPStan, Pint, `make obs-check`, `docker compose config`; k6 на k3d (розділ 8 звіту).

*Known issues Дня 24:*
- **Trigram на довгих описах — вузьке місце при 100×.** `word_similarity` ≈ 50 мкс на рядок (≈ 244 символи кирилицею), а «широкий» запит («тиха квартира біля метро») збігається з 90% рядків → навіть через GIN 2.9 с на 30k. GiST KNN (`<<->`) допомагає вузьким запитам (1.55 → 0.22 с), але широкі гірші (3.5 с). Правильний наступний крок — словник слів (`ts_stat` → таблиця унікальних слів з trigram-індексом): одруківки виправляються на рівні словника (тисячі рядків), а пошук іде через FTS із розширеним запитом. Змінює семантику гілки → потребує прогону `search:eval`.
- `random_page_cost` — налаштування сервера: у керованій базі (RDS) — параметр-група, не `-c`.
- Bulkhead — на `hostname`: у Compose це id контейнера, у k8s — ім'я пода; два процеси з однаковим hostname ділять слоти.
- Стан запобіжника на рівні цілі, а не провайдера: якщо ембединги й LLM в одного провайдера, вони відкриваються незалежно (кожен після своїх 5 збоїв).
- ~~Кеш пошуку не має свого експортера~~ — закрито на Дні 28: multi-target `redis_exporter` з `role="cache"` (пам'ять, `evicted_keys`); hit rate — `dwellio_search_cache_lookups_today` з Дня 19.

**День 25 — `[review]` + `[qa]` фінальний прохід**
- Architecture tests меж модулів (`Search` не імпортує `Generation`, LLM лише в `AI`), пам'ять Reverb і воркерів у довгому прогоні, дублікати в черзі.
- Решта known issues: генерація губиться після перезавантаження сторінки, кирилиця в `openapi.json`, алерт CloudTrail на M3 (Terraform), `tf-destroy` видаляє бекапи. Кожен пункт — закрити або свідомо лишити з поясненням.
- DoD тижня 5 з `docs/roadmap.md` закрито.

*Результат Дня 25 (2026-12-06).* `[review]` коду Днів 23–24 + `[qa]` довгих прогонів і дублікатів; усі known issues зі списку дня закрито або свідомо лишено з поясненням.

*`[review]` — знахідки й виправлення:*
- **Bug — замок проби half-open «висів» після вичерпаного бюджету** (`HotPathGuard`). Якщо пробний виклик після паузи запобіжника наштовхувався на `TokenBudgetExceededException`, виняток пролітав без `releaseProbe()`: замок жив до TTL (таймаут + 2 с, для розбору запиту — 12 с), і весь цей час кожен пошук отримував `circuit_open`, навіть якщо провайдер давно ожив. Фікс — звільняти пробу й на бюджетному винятку (провайдера не кликали — вироку немає). Pest відтворює: червоний без фіксу, зелений з ним.
- **Витік пам'яті Fake-клієнтів** (known issue Дня 23): `embeddedTexts()` / `prompts()` / `calls()` — кільцева історія на 100 записів (`HISTORY_LIMIT`), повний лічильник — `callCount()`. Тести, що рахували різницю `count(...)`, переведено на лічильник (інакше зламались би після 100 викликів).
- **Reverb без стелі з'єднань:** `max_connections` за замовчуванням — без ліміту, а `mem_limit` / `limits.memory` — 128 МБ. Хвиля вкладок → OOM-kill → падають *усі* стріми. `REVERB_APP_MAX_CONNECTIONS=1000` у `compose.prod.yaml` і `k8s/base/app.env` (розрахунок — нижче, soak-тест). Понад стелю — `pusher:error 4004`, фронт дочитує результат через GET.
- **Що перевірено й виявилось коректним:** паралельні дублікати генерації вже ловить `WithoutOverlapping` (замок на `listing-ad:{id}`, `expireAfter 300 > timeout 240`); `claim` + `incrementEach … WHERE attempt = ?` не дає запізнілій спробі перезаписати результат; гонка `add` + `INCR` у лічильнику збоїв запобіжника теоретично може лишити ключ без TTL (між ними ключ мав би встигнути зникнути) — наслідок лише «серія збоїв не забувається до першого успіху», лишено з коментарем.

*`[qa]` — нові тести й прогони:*
- **Пам'ять воркера** (`tests/Feature/LongRunning/WorkerMemoryTest.php`): 120 Job-ів прогріву + 200 вимірюваних тим самим шляхом, що й `queue:work` (`dispatchSync` → middleware → `handle`), приріст `memory_get_usage()` після `gc`. **Генерація: 0 Б/Job (без фіксу Fake-ів — 2 985 Б/Job), індексація: 0 Б/Job (було 266).** Поріг 1 КБ/Job; тест червоний на старому коді.
- **Пам'ять Reverb** (`scripts/reverb-soak.sh` + `reverb-soak.mjs`, Node 24 у контейнері, протокол Pusher, публічні канали): 15 хвиль × 1 000 з'єднань = 15 000 підключень і підписок, 0 помилок. RSS: 69 → 83 МБ після першої хвилі, **плато 89.6 МБ з 5-ї хвилі до 15-ї** — пам'ять повертається, витоку немає. ≈ 20 КБ на одночасне з'єднання → при 128 МБ стеля ≈ 2 900; обрано 1 000 із запасом.
- **Паралельні дублікати в черзі** (`DuplicateDeliveryTest`): копія повідомлення, поки перша ще стрімить (тримаємо той самий замок, ключ — із самого middleware), повертається в чергу без виклику LLM, без `attempt++` і без `ad.started`; після звільнення — нормальна генерація. Те саме для індексації; замок окремий на кожен запис.
- **Architecture tests:** новий `SearchModuleTest` (Action-и без HTTP, DTO immutable, контролери без `DB`, Search не запускає побічних ефектів Listings) і правило «реалізації AI (`Services`, `Resilience`) — лише всередині модуля AI»: домен бачить AI тільки через контракти, тож не візьме Fake у проді й не обійде запобіжник. Провайдери модулів — `final`.

*Known issues зі списку дня:*
- **Генерація після перезавантаження сторінки — закрито.** `{ad: {id, channel}, meta: {token…}}` активної генерації лежить у `sessionStorage` (вкладка, а не браузер) і прибирається, щойно генерація завершилась або зникла (404). Після reload — нова підписка з тим самим токеном і знімок GET одразу (стрім до reload втрачено). Зіпсований запис ігнорується; без `sessionStorage` (приватний режим) генерація працює як раніше. Vitest: 6 нових сценаріїв.
- **Кирилиця в `openapi.json` — закрито.** `php artisan openapi:export` бере `scramble:export --stdout` і перекодовує з `JSON_UNESCAPED_UNICODE`; декодування в об'єкти, а не масиви, бо `{}` інакше став би `[]` (перевірено: специфікація семантично ідентична). Make, GitHub Actions і GitLab CI переведено на нову команду; Pest-інваріант «у файлі немає `\u04xx`».
- **Алерт CloudTrail на M3 — закрито детективним контролем.** `terraform/bootstrap/security_alerts.tf`: EventBridge-правила на write-події CloudTrail (EC2 — у регіоні; IAM — у `us-east-1`, бо IAM глобальний) → SNS email з читабельним текстом (хто, звідки, що). $0: default bus без trail. У bootstrap, бо в deployer і CI немає `events:*` / `sns:*`. Ранбук — розділ «Алерт M3» з чотирма кроками реагування.
- **`tf-destroy` видаляє бекапи — свідомо лишено.** Демо після показу має коштувати $0, а бакет з `prevent_destroy` переживав би destroy. Додано запобіжник: `make tf-destroy` вимагає ввести ім'я бакета (або `CONFIRM=<бакет>`), і `make backup-pull` (профіль власника — deployer дампи не читає) забирає всі дампи в `backups/s3/`. Для справжнього проду — бакет у bootstrap, Object Lock, репліка в інший акаунт.

*Перевірено:* Pest 515 (PHPStan max, Pint), Vitest 45, Architecture 44; `openapi:export` ідемпотентний; `make tf-validate` (обидва стеки), `make obs-check`, `docker compose config` прод-стеку з мок-секретами; shellcheck `reverb-soak.sh`; soak Reverb і тест пам'яті — наживо на dev-стеку.

*Не перевірено:* алерт M3 і `backup-pull` — лише `validate` (акаунт AWS закритий; живий прогін — День 26, разом із підтвердженням двох SNS-підписок); `pusher:error 4004` понад стелю — з коду Reverb, не наживо; пам'ять воркера — на Fake-драйвері, а не на SDK laravel/ai (від витоків SDK страхує `--memory=128`); `make k8s-validate` — збірка overlay-ів пройшла, server-side dry-run впав на незмінному Job міграцій (відомо з Дня 22: новий хеш ConfigMap → `delete job` перед apply).

*Known issues Дня 25:*
- **Soak Reverb — на публічних каналах:** приватні канали додають `POST /broadcasting/auth` у php-fpm (той самий пул, що й API) — під хвилею підключень це навантаження на web, а не на Reverb; не міряли.
- ~~**Лічильник збоїв запобіжника** (`add` + `INCR`) не атомарний~~ — закрито на Дні 28: Lua `INCR` + `EXPIRE` одним скриптом.
- **M3 не бачить читання секретів** (`ssm:GetParameter` — read-подія, у EventBridge без trail не потрапляє). Ловимо кроки *до* читання.

**День 26 — живий AWS (плаваючий: щойно акаунт відкрито)**
- Bootstrap → `tf-apply` → перший деплой за `docs/runbooks/first-deploy.md` → `prod-smoke` на справжньому домені, `DEMO_MODE` + `demo:check`.
- Push у `main` → деплой через OIDC + SSM наживо, откат; бекап на EC2 (IMDSv2, systemd, `Persistent=true` після stop/start), drill з S3; `docker stats` проти прогнозу ADR-006.
- README «Деплой на AWS» (схема, вартість на день, як згорнути), скріншоти на Claude замість qwen; потім `stop` або `destroy`.
- Закладаємо запас: перший `apply` майже напевно впаде на якійсь `AccessDenied` (allow-list зібрано з коду, не з CloudTrail). Якщо не вміщається в одну сесію — це нормально.
- DoD тижня 3 з `docs/roadmap.md` закрито.

*Зроблено (2026-12-11), після розблокування акаунта:*
- **Bootstrap** доповнено M3 (регіональна частина) і **`tf-apply` проду — 31 ресурс з першої спроби**, жодного `AccessDenied`: allow-list deployer-а, зібраний з коду, виявився точним. `user_data` (Docker, swap 1 ГБ, клон репозиторію) — ≈ 3 хв.
- **Перший деплой** — не через людський shell у Session Manager, а з WSL через SSM Run Command під `dwellio-owner` (той самий канал, вивід одразу в терміналі): `init-env-prod.sh` → `deploy.sh de8df28b9ee0` → сід 300 квартир (Fake, $0). `prod-smoke` на `https://13-62-159-105.sslip.io`: TLS Let's Encrypt, HSTS, `/apps/*` закрито, WebSocket 101, генерація до `completed`; HTTP → 308.
- **CD через OIDC + SSM наживо:** push `239467c` → CI (зелений) → `ci-deploy.sh` → `dwellio-deploy` → `Success`. **Откат:** деплой старішого SHA — 49 с, назад — 39 с; деплой неіснуючого тегу падає за 12 с до будь-яких змін, `action=rollback` повертає останню успішну версію за 21 с, smoke `OK`.
- **Бекап на EC2:** таймер `dwellio-backup.timer` активний, ручний запуск — дамп за 3 с у S3; `make backup-pull` і `make restore-drill-s3` — `PASSED`.
- **ADR-006 наживо:** 16 контейнерів ≈ 1.04 ГБ із 1.9 ГБ, swap 1 МБ; PostgreSQL 54 МБ (прогноз ≈ 250), Grafana 205 / 256 МБ — найближче до стелі. CPU у простої ≈ 13% при базовій лінії `t3.small` 20% — кредити накопичуються (1 → 21 за 2.5 год); RabbitMQ зрідка до 15–30% (known issue Дня 27 підтверджено, але кредитів не палить).
- README «Деплой на AWS» (схема, вартість ≈ $0.7/добу, як згорнути).
- **Згорнуто:** `make backup-pull` → `make tf-destroy` — 31 ресурс за ≈ 1 хв; аудит акаунта: 0 інстансів, EIP, томів, снапшотів, VPC і параметрів SSM. Лишився лише bootstrap (state, бюджети, ролі, OIDC, M3, trail) — центи на місяць. Останній CI-деплой `a696ca1` пройшов повністю автоматично (push → OIDC → SSM → smoke `OK`).

*Знахідки живого прогону:*
- **Плаваючий тег `pgvector/pgvector:pg18`:** 8 грудня вийшла мажорна 1.0.0 — EC2 витягнув її, а в кеші ноутбука лежала 0.8.7. Restore drill упав на звірці розширень із маніфестом (`vector` 1.0.0 vs 0.8.7) — тобто прод крутився на версії, на якій жоден тест не ходив. CI до того ж тестував на `pg17`. Рішення: точний тег `1.0.0-pg18-trixie` у compose, k8s і обох CI; drill бере версію pgvector з маніфесту. На 1.0.0 перевірено: Pest 515/515, `search-eval` Recall@10 0.993 / MRR 1.000 (як і було), `search-bench` без регресії (гібрид 806 → 701, 428 → 386, 2 997 → 2 704 мс). У 1.0.0 для HNSW за замовчуванням увімкнено iterative scan (`strict_order`) — для нашого запиту з фільтрами в `WHERE` + `LIMIT` це саме те, що треба; зовнішній `ROW_NUMBER()` однаково пересортовує кандидатів.
- **Collation glibc:** образи 1.0.0 за замовчуванням — Debian Trixie (glibc 2.41) замість Bookworm (2.36). Для наявних баз це зміна версії collation → текстові B-tree індекси можуть мовчки «губити» рядки. Локально — `REINDEX DATABASE` + `ALTER DATABASE … REFRESH COLLATION VERSION`; ОС тепер явно в тегу (`-trixie`), щоб наступна зміна дистрибутива не приїхала непомітно. Прод створено одразу на Trixie.
- **OIDC `sub` з ID:** перший CI-деплой — exit 254, у CloudTrail `AssumeRoleWithWebIdentity` → `AccessDenied`. GitHub видає `sub` у форматі `repo:Owner@<id>/repo@<id>:ref:refs/heads/main`, а trust чекав `repo:Owner/repo:…`. Справжній `sub` видно в `userIdentity.userName` події. Нова змінна bootstrap `github_repository_ids`; формат з ID ще й захищає від «воскресіння» імені репозиторію. Офлайн-перевірки (`validate`, `plan`) цього не ловлять.
- **SCP керуючої організації AWS забороняє `us-east-1`** (акаунт моделі «AWS Projects», ADR-007): IAM-частину M3 не створити (`m3_iam_alerts = false`), регіональна (EC2) працює після додавання trail — перевірено `run-instances --dry-run`. Компенсація — дрейф `tf-bootstrap-plan` і аудит ролей ([ранбук](runbooks/aws-account-setup.md), M3).
- **M3 мовчав би завжди:** правило `dwellio-m3-ec2` не спрацювало жодного разу (`TriggeredRules` порожній навіть на `RunInstances` від `tf-apply`). Припущення Дня 25 «write-події йдуть в EventBridge без trail» хибне — документація: *«you must enable a CloudTrail trail with logging»*. Додано single-region trail `dwellio-audit` (лише write management-події, перша копія безкоштовна, бакет поза маскою deployer-а, log file validation). Після цього `run-instances --dry-run` → правило за ≈ 30 с → лист доставлено. Урок: детективний контроль без тесту наживо — не контроль; `validate`/`plan` і стан `ENABLED` нічого не гарантують.
- Змінна `AWS_DEPLOY_ROLE_ARN` у GitHub не була задана — job `deploy` тихо `skipped` (так задумано, але легко пропустити: CI зелений).

*Не перевірено:* `Persistent=true` таймера бекапу після `stop`/`start` інстансу; downtime під час деплою (`up -d --wait` перестворює контейнери) не міряно; ключі Anthropic / Voyage на проді не ставили — скріншоти на Claude не зроблено, прод працював на Fake-драйверах; роль GitLab (формат `sub` у GitLab міг змінитися так само); прапорці планувальника Erlang для RabbitMQ.

**День 27 — фінал**
- SLO/SLI (на метриках Дня 19), розділ «що зламається при 100×» (на цифрах Дня 23), RPO/RTO і PITR як наступний крок.
- Фінальний README, 5-хвилинне демо, шпаргалка до співбесіди; `terraform destroy` (якщо День 26 відбувся).
- DoD тижня 6 з `docs/roadmap.md` закрито.

*Зроблено (2026-12-06), День 27 пройшов раніше за День 26:*
- **SLO як код** (`docker/prometheus/rules/slo.yml`, тести `tests/slo_test.yml` у `make obs-check`, CI і GitLab): доступність 99.5% і латентність 99% < 2.5 с з метрик Caddy; recording rules на вікнах 5 хв … 3 дні; шість multi-window burn-rate алертів (14.4× / 6× → page, 1× → ticket) із запобіжником трафіку ≥ 0.05 RPS. Пороговий `DwellioHighServerErrorRate` прибрано — його заміняє `DwellioSloAvailabilityFastBurn`. Ряд **SLO** зверху дашборда Grafana. Опис, бюджет помилок, політика, RPO/RTO і PITR — `docs/sre.md`.
- **Стеля системи** (відкладена з Дня 24): `load-testing.md`, розділ 9 — ≈ 60–65 RPS змішаного трафіку, обмежує PostgreSQL (≈ 3 ядра, ≈ 75 мс CPU на пошук); web — 4 × 0.6 ядра.
- **100×** — `docs/scaling-100x.md`: модель навантаження, розрахунок кожного компонента на виміряних цифрах, порядок, у якому все зламається (гроші LLM → Postgres → php-fpm в очікуванні AI → воркери генерації → Reverb → CPU web).
- Фінальний README (статус, System Design & SRE), `docs/demo.md` (5 хвилин), `docs/interview-cheatsheet.md`, ранбук observability (нові алерти).

*`[review]` власних правил:*
- **Ряд доступності зникав без жодної 5xx:** `sum(rate(…{code=~"5.."}))` по порожньому набору — порожній результат, а не 0, тож `error_ratio` не існував і дашборд показував би «No data» саме тоді, коли все добре. Знайдено наживо на локальному прод-стеку → `or vector(0)` + тест.
- **`le="1"` vs `le="1.0"`:** Prometheus 3 нормалізує цілі межі гістограм — перевірено на живих метриках Caddy (`1.0`, `2.5`, `5.0`). Поріг 2.5 с не залежить від нормалізації.
- **Вікно 3 дні після старту Prometheus:** `rate(…[3d])` ділить на все вікно, тож перші ≈ 40 хв після свіжого старту (при 5 RPS) запобіжник трафіку ticket-алерту не пройдено — так задумано, зафіксовано тестом.

*Перевірено:* `make obs-check` — 35 правил, обидва файли тестів зелені (fast / slow burn, гасіння після інциденту, тиша на мізерному трафіку, лише ticket при 1%, WebSocket не псує латентність, 0 замість «No data»); локальний прод-стек: правила `health: ok`, ряди `dwellio:slo_*` рахуються, Grafana підхопила ряд SLO; k6 у k3d — два прогони стелі.

*Не перевірено:* SLO-алерти на справжньому інциденті (лише promtool і живі нульові ряди); `terraform destroy` — переїхав у День 26 (без живого `apply` згортати нічого); 5-хвилинне демо не записано на відео; SLO генерації (Loki) — лише дашборд, без алертів.

*Known issues Дня 27:*
- ~~**RabbitMQ Compose-стеків без навантаження давав сплески 1.3–1.7 ядра**~~ — закрито на Дні 28: причина не в планувальниках Erlang, а в healthcheck `rabbitmq-diagnostics` кожні 10 с (окрема Erlang VM на кожен виклик).
- **Стелю міряно на ноутбуці, де в піках зайняті майже всі 8 vCPU** — Postgres найбільший споживач, але на окремому вузлі БД стеля була б вищою.
- Retention 72 год → 30-денного вікна SLO немає; алерти без доставки (Alertmanager); зовнішнього probe немає — `docs/sre.md`, розділ 4.

**День 28 — доведення за $0 (2026-12-12)**

Рішення власника: доводимо лише безкоштовними кроками; живий Claude / Voyage, повторний прод і відео — у [`roadmap.md`](roadmap.md), «Відкладено».

*Зроблено:*
- **Атомарний лічильник запобіжника** (known issue Дня 25): `add` + `INCR` → один Lua-скрипт `INCR` + `EXPIRE`, якщо TTL = −1 (заодно «лікує» ключ без TTL, який могла лишити стара гонка). Ключ — як у `RedisStore::lock()`: префікс сховища в PHP, префікс з'єднання phpredis додає сам. Фіксоване вікно (TTL не продовжується). 4 тести на справжньому Redis (`CircuitBreakerRedisTest`, skip без Redis); Redis-сервіс додано в GitHub Actions і GitLab CI.
- **Redis кешу пошуку в Prometheus** (known issue Дня 24): `redis_exporter` у multi-target режимі (`/scrape?target=…`) — один процес на 32 МБ, ряди з `role="state"` / `role="cache"`. `DwellioRedisMemoryHigh` — лише для стану; нові `DwellioRedisStateDown` (critical) і `DwellioRedisCacheDown` (warning) на `redis_up`: раніше падіння самого Redis не ловилось ніяк — `up` показує лише експортер. Тести promtool; наживо на локальному прод-стеку: обидві цілі з паролем, `docker stop redis-cache` → `redis_up{role="cache"} = 0` при `up = 1`. Панель Grafana: серії за роллю + витіснення/с на правій осі.
- **RabbitMQ у простої** (known issue Дня 27): бенчмарк чистого `rabbitmq:4-alpine` (`--cpus 2`, cgroup `usage_usec`, 90 с × 2 раунди): з `+sbwt none +sbwtdcpu none +sbwtdio none` і без — однаково 0.3–0.9% ядра, у тиші й під конкуренцією. Гіпотезу busy-wait відкинуто, прапорці не додано. Справжня причина: healthcheck `rabbitmq-diagnostics -q ping` кожні 10 с — кожен виклик CLI піднімає окрему Erlang VM (`rabbitmqctl` — ≈ 9.8 с CPU), і вона рахується в cgroup контейнера, тож `top` всередині показує брокер на 0%. Dev-брокер без жодного з'єднання: **47% ядра → 1.3%** після `nc -z 127.0.0.1 5672`. Та сама знахідка була в k8s на Дні 22, але до Compose не дійшла. На `t3.small` це пояснює сплески 15–30% і ≈ 13% CPU простою (День 26).
- **Точні теги сховищ даних** (урок Дня 26 про pgvector): `rabbitmq:4.4.1-alpine` / `4.4.1-management-alpine`, `redis:8.12.0-alpine` у compose, k8s і обох CI. Dev-Redis був на `redis:alpine` (8.8.1), прод — на `8-alpine` (8.12.0): ще один непомічений дрейф.
- Шпаргалка: історія «живий прогін знайшов те, чого не ловить CI»; README і ранбук observability — нові алерти.
- **PSA `restricted` для сховищ у k8s:** Postgres (uid 999), Redis (999:1000), RabbitMQ (100:101) стартують одразу без root — entrypoint-и образів тоді просто пропускають `chown` / `su-exec`; `runAsNonRoot`, `drop: [ALL]`, `fsGroup` + `fsGroupChangePolicy: OnRootMismatch`. Старе обґрунтування «без fsGroup, бо kubelet зробить `chmod g+rwX` і Postgres не стартує» знімає саме `OnRootMismatch`: права міняються лише в кореня тому (`2777 root:postgres`), а PGDATA — підкаталог з `0700`. Наживо в k3d з порожніх томів: міграції, сід, `k8s-smoke` `OK`, `k8s-validate` — без жодного попередження PSA (було три).
- **Reverb у k3d перезапускався кожні ~3 хв** (знайшлось, коли розбиралась із 115 рестартами за 6 днів): pub/sub Reverb ходить у Redis через ReactPHP, а його DNS-резолвер не застосовує `search` з `resolv.conf` — голе `redis` іде в CoreDNS як є і отримує SERVFAIL. 60 с реконектів → `RedisConnectionException` → цикл подій зупиняється, процес виходить з кодом **0** без жодного рядка в лозі (видно лише з `reverb:start --debug`). Наслідок гірший за рестарти: події з воркерів (статус і чанки генерації) до браузера в k8s не доходили. `k8s-smoke` цього не ловив — він перевіряє WebSocket-рукостискання (101) і статус оголошення через API, а не доставку подій. Виправлення: `REDIS_HOST=redis.dwellio.svc.cluster.local` лише для поду Reverb (phpredis через `getaddrinfo` search застосовує). У Compose цього немає: вбудований DNS Docker відповідає на голі імена. Після: канал `reverb` у `PUBSUB CHANNELS`, 9 хв без рестартів (було — вихід на 182-й секунді), smoke `OK`.
- **Smoke перевіряє доставку подій WebSocket**, а не лише рукостискання: [`scripts/smoke-ws.py`](scripts/smoke-ws.py) (Python stdlib — мінімальний RFC 6455-клієнт, бо `smoke.sh` має працювати на голому AL2023 і в CI без npm) робить те саме, що браузер: WebSocket → `socket_id` → `POST ads` → `/api/broadcasting/auth` з `X-Ad-Token` → `pusher:subscribe` на `private-listing-ads.{id}` → чекає `ad.completed`. Щоб це не було гонкою з Fake-драйвером, який «генерує» за мілісекунди, Fake-стрім отримав паузу між фрагментами `AI_FAKE_STREAM_CHUNK_DELAY_MS` (80 мс за замовчуванням ≈ 1 с на оголошення, у тестах — 0 через `phpunit.xml`; заодно локальне демо тепер справді виглядає як стрім). Перевірено в обидва боки: k3d і локальний прод-стек — `ad.started=1 ad.chunk=6 ad.completed`; Reverb, повернутий на голе `redis`, — smoke падає з `subscribed=1 started=0 chunks=0`, тобто ловить саме сьогоднішній баг. Без python3 smoke відкочується до старої перевірки статусу через API.

*Перевірено:* `make check` — Pint, PHPStan max, OpenAPI, Pest 519, Vitest 45; `make obs-check` — 37 правил, тести зелені; `actionlint`; `make k8s-validate` — обидва overlay-і з новими тегами, server-side dry-run у k3d `OK` (спершу з трьома попередженнями PSA `restricted` для сховищ — закрито тут же, див. вище; після — без попереджень); локальний прод-стек з усіма змінами піднявся (`--wait`, новий healthcheck RabbitMQ), експортер бачить обидва Redis.

*Не перевірено:* `DwellioRedisCacheDown` до `firing` наживо (лише promtool: `for: 5m`); healthcheck RabbitMQ на `t3.small` (прод згорнуто) — очікуваний простій CPU нижче ≈ 13%; Ollama зафіксовано на `ollama/ollama:0.40.18` (версія, на якій знято всі цифри якості пошуку).

## 5. Відкриті питання (ADR)
 
- ~~ADR-001: модульний моноліт.~~ Прийнято.
- ~~ADR-002: RabbitMQ проти Redis-черг.~~ Прийнято.
- ~~ADR-003: pgvector проти окремого vector store.~~ Прийнято.
- ~~ADR-004: Prism проти Laravel AI SDK (Laravel 13).~~ Прийнято.
- ADR-005: Reverb і стрімінг із воркера (номер зайнято на Дні 6, див. `docs/adr/README.md`).
- ~~ADR-006: `t3.micro` + swap проти `t3.small` на кредитах.~~ Прийнято: `t3.small` + swap 1 ГБ.
## Джерела
 
- AWS: https://aws.amazon.com/about-aws/whats-new/2025/07/aws-free-tier-credits-month-free-plan
- GitLab mirroring: https://docs.gitlab.com/17.2/ee/user/project/repository/mirror
- Laravel 13 release notes: https://laravel.com/docs/13.x/releases
