# Ранбук: Kubernetes локально (День 22)

Той самий застосунок, що в `compose.prod.yaml`, але в Kubernetes: k3d (k3s у Docker) у WSL2, маніфести — Kustomize `k8s/base` + `k8s/overlays/{local,prod}`. Прод-контур проєкту лишається EC2 + Compose (ADR-006); K8s — для навчання, навантажувальних тестів з HPA (День 23) і аргументу «як це масштабується далі».

```
                         k3d-dwellio-serverlb (localhost:8090)
                                      │
                         Traefik (Ingress, kube-system)
                     /app/* │                   │ решта
                            ▼                   ▼
                   Service reverb:8080    Service web:80
                            │                   │
                     Deployment reverb   Deployment web (HPA 1–4)
                                         ┌──────────────────────────┐
                                         │ caddy :8080 ──FastCGI──▶ │
                                         │ php-fpm 127.0.0.1:9000   │
                                         └──────────────────────────┘
   worker-embeddings (HPA 1–3)   worker-generation (HPA 1–2)   Job dwellio-migrate
                │                         │ publish ──▶ reverb
                ▼                         ▼
   ┌───────────── StatefulSet + PVC (local-path), headless Service ─────────────┐
   │   pgsql-0 (pgvector, 2Gi)     redis-0 (512Mi)     rabbitmq-0 (1Gi)          │
   └──── NetworkPolicy: лише поди з dwellio.io/php=true; egress — лише DNS ─────┘
```

## 1. Підняти з нуля

Потрібні `docker`, `kubectl`, `k3d` (v5.9.0 — бінарник у `~/.local/bin`, sha256 з `checksums.txt` релізу).

```bash
make k8s-cluster
```

```bash
make k8s-secrets
```

```bash
make k8s-images
```

```bash
make k8s-deploy
```

```bash
make k8s-seed
```

```bash
make k8s-smoke
```

- `k8s-cluster` — кластер з `k8s/k3d-config.yaml`: 1 server-вузол, k3s з фіксованою версією, Ingress на `localhost:8090`.
- `k8s-secrets` — `k8s/overlays/local/secrets.env` (600, у `.gitignore`), той самий набір ключів і алфавіт, що в SSM.
- `k8s-images` — `make prod-build` (тег = git SHA) → перетег у `dwellio-{app,web}:local` → `k3d image import` (реєстр не потрібен) → `rollout restart`, якщо стек уже запущено.
- `k8s-deploy` — видаляє старий Job міграцій (Job незмінний), `kubectl apply --server-side --force-conflicts -k k8s/overlays/local`, чекає `complete` Job-а і rollout усіх Deployment-ів. На першому старті Job і воркери кілька разів падають, поки сховища не Ready, — це нормально: ретраї замість `depends_on`.
- Адреса: http://dwellio.localhost:8090 (`*.localhost` браузери й curl резолвлять у 127.0.0.1 самі).

Якщо Docker Hub повільний, образи сховищ можна взяти з локального Docker замість завантаження. Лише через tar з однією платформою: Docker Desktop з containerd image store зберігає мультиплатформний індекс без шарів інших платформ, і `k3d image import <образ>` «успішно» нічого не імпортує.

```bash
docker save --platform linux/amd64 -o /tmp/dwellio-data-images.tar pgvector/pgvector:1.0.0-pg18-trixie redis:8.12.0-alpine rabbitmq:4.4.1-alpine
```

```bash
k3d image import -c dwellio /tmp/dwellio-data-images.tar
```

Перевірка, що образи справді у вузлі:

```bash
docker exec k3d-dwellio-server-0 ctr -n k8s.io images ls -q | grep -v sha256
```

## 2. Щоденне

| Що | Команда |
|---|---|
| Стан подів, HPA, PVC, CPU/RAM | `make k8s-status` |
| Логи web (php-fpm) | `kubectl --context k3d-dwellio -n dwellio logs deploy/web -c php-fpm -f` |
| Логи генерації | `kubectl --context k3d-dwellio -n dwellio logs deploy/worker-generation -f` |
| artisan | `kubectl --context k3d-dwellio -n dwellio exec deploy/web -c php-fpm -- php artisan migrate:status` |
| Новий код | `make k8s-images` (збірка + імпорт + rollout restart) |
| Змінився маніфест / `app.env` | `make k8s-deploy` (новий хеш ConfigMap → rolling update сам) |
| Перевірка маніфестів | `make k8s-validate` |
| Звільнити RAM | `make k8s-stop` (дані в PVC лишаються), потім `k3d cluster start dwellio` |
| Знести все разом з даними | `make k8s-delete` |

`--context k3d-dwellio` у кожній команді навмисно: `kubectl` з чужим поточним контекстом не застосує dev-маніфести «не туди».

### Навантажувальні тести (День 23)

Результати й висновки — [`docs/load-testing.md`](../load-testing.md). k6 працює в контейнері (`grafana/k6:2.4.0`) у Docker-мережі `k3d-dwellio` і ходить на балансувальник k3d як зовнішній клієнт; паралельно `scripts/k8s-watch.sh` пише HPA, Ready-поди, CPU web і пам'ять Redis у CSV.

```bash
make k8s-load-up
```

```bash
make load-search MODE=cached STAGES=30s:10,2m:30,30s:0
```

```bash
make load-hpa STAGES=2m:100,6m:100,1m:0
```

```bash
scripts/loadtest-report.py loadtest/results/<прогін> --window 30 --markdown
```

```bash
make k8s-load-down
```

- `k8s-load-up` — overlay `loadtest`: `DEMO_MODE=false`, ліміти «на IP» і денні бюджети токенів фактично зняті (k6 б'є з одного IP; інакше міряли б rate limiter). `OVERLAY=loadtest-io` — те саме плюс `AI_FAKE_LATENCY_MS=400` (Fake-AI «чекає на мережу»).
- Сценарії: `load-search` (`MODE=cached|uncached|mixed`), `load-crud`, `load-generation`, `load-hpa` (+ 6 хв запису scale-down). `STAGES` — сходинки цільового RPS `тривалість:rps,…` (open model, `ramping-arrival-rate`).
- Результати — `loadtest/results/<UTC>-<сценарій>/` (у `.gitignore`): `summary.txt`, `*-summary.json`, `k6.csv.gz` (кожен запит), `watch.csv`.
- ~~**Унікальні запити забивають Redis**~~ (`MODE=uncached`): виправлено на Дні 24 — кеш пошуку в окремому `redis-cache` з `allkeys-lru` (ADR-008), вектор — float32 ≈ 5 КБ. Переповнення кешу = витіснення, а не 500. `k8s-load-down` робить `FLUSHDB` кешу (показує `evicted_keys`) і скидає глобальну денну стелю генерацій (k6 зараховує всі свої 202, і після повернення демо-ліміту 50/добу smoke отримав би 429).
- Зафіксувати HPA на одному поді (ємність пода): `kubectl … patch hpa web --type merge -p '{"spec":{"maxReplicas":1}}'`. Повертає наступний `make k8s-deploy` / `k8s-load-up` (server-side apply забирає поле назад).

## 3. Compose → Kubernetes: що на що замінилось

| `compose.prod.yaml` | Kubernetes | Чому так |
|---|---|---|
| Caddy — край мережі, TLS, `/app/*` → Reverb | Ingress (Traefik) + Caddy sidecar у поді `web` | TLS і маршрутизація — справа Ingress-контролера; Caddy лишився заради статики й FastCGI |
| `app` і `web` — окремі контейнери | php-fpm + Caddy в одному поді | одна версія коду в парі під час rolling update (хеш-імена `/build/*`), FastCGI по 127.0.0.1 |
| `depends_on: service_healthy` | readiness-проби + рестарти | у K8s немає порядку старту: под не отримує трафік, доки не Ready; Job міграцій падає й повторюється з backoff, поки БД не готова |
| `make prod-migrate` (`run --rm`) | `Job dwellio-migrate` | одноразова задача з ретраями, `--isolated` (lock у Redis), TTL прибирає Job |
| `.env.prod` + SSM → `--env-file` | ConfigMap (`app.env`) + Secret | генератор Kustomize додає хеш у назву → зміна конфігу = rolling update |
| `stop_grace_period`, `stop_signal` | `terminationGracePeriodSeconds`, `lifecycle.stopSignal` | Reverb ловить SIGTERM, а образ (від php-fpm) має STOPSIGNAL SIGQUIT |
| `mem_limit` | `resources.limits.memory` + `requests` | requests — для scheduler-а і знаменник HPA; ліміту CPU свідомо немає (throttling) |
| мережа `backend: internal` | NetworkPolicy | сховища приймають лише PHP-поди, вихід — лише DNS |
| томи Docker | StatefulSet + PVC (local-path) | стабільне ім'я пода (RabbitMQ: `rabbit@rabbitmq-0`), том прив'язаний до пода |
| `TRUSTED_PROXIES=''` | `TRUSTED_PROXIES=10.42.0.0/16` | край — тепер Traefik, справжній IP клієнта лише в X-Forwarded-For |
| — | HPA для web і воркерів | масштаб за CPU; для воркерів — слабка метрика (див. нижче) |

## 4. Діагностика

| Симптом | Що дивитися |
|---|---|
| `ImagePullBackOff` на `dwellio-*:local` | образ не імпортовано: `make k8s-images`. На `pgvector`/`redis`/`rabbitmq` — мережа до Docker Hub, див. імпорт через tar вище |
| `ImagePullBackOff` на `metrics-server` / `local-path-provisioner` | те саме для системних подів k3s; без local-path PVC висять у `Pending`, без metrics-server HPA показує `<unknown>` |
| Job `dwellio-migrate` у `BackoffLimitExceeded` | `kubectl … logs job/dwellio-migrate`; виправити й `make k8s-deploy` (видалить і створить Job знову) |
| `field is immutable` на Job | apply нового образу поверх старого Job-а — тому `k8s-deploy` спершу його видаляє |
| web `0/2 Ready` | `describe pod`: readiness `/up` через Caddy → php-fpm; часто — помилка в `app.env` (entrypoint падає на `artisan optimize`) |
| HPA `cpu: <unknown>` | metrics-server ще не готовий або в контейнері немає `requests.cpu` |
| 419 / сесія губиться | локально `SESSION_SECURE_COOKIE=false` (http); на проді — лише https |
| WebSocket не підключається | Ingress `/app/` → `reverb`; `REVERB_ALLOWED_ORIGINS` = host сторінки |
| `/apps/*` відповідає 401, а не 404 | шлях Ingress `/app` без слеша: Traefik трактує Prefix як рядковий префікс і шле `/apps` у Reverb. Має бути `/app/` |
| `apply` щоразу пише `configured` | client-side apply: поле відкидає API-сервер (як `lifecycle.stopSignal` у 1.35) або список без merge-ключа (`volumeClaimTemplates`). Перевірка — `kubectl … diff --server-side -k k8s/overlays/local` |
| `FailedPreStopHook` у Reverb | очікувано: контейнер завершився під час `sleep` у хуку (див. `reverb.yaml`) |
| RabbitMQ їсть CPU у спокої | проби з `rabbitmq-diagnostics` — кожна піднімає Erlang VM; readiness лише TCP, liveness — раз на хвилину |

## 5. Як розповідати на співбесіді

- **Чому k3d, а не Minikube / EKS.** k3s — сертифікований Kubernetes в одному бінарнику, k3d запускає його в Docker, що вже є у WSL2: кластер за хвилину, ~500 МБ, Traefik / metrics-server / local-path / NetworkPolicy з коробки. EKS — ≈ $73/міс лише за control plane; для портфоліо прод лишився на EC2 + Compose (ADR-006), а маніфести — переносні.
- **Kustomize, а не Helm.** Конфігурація одного застосунку з двома середовищами — це патчі, а не шаблони. Plain YAML читається й рев'юїться без рендеру; `kubectl apply -k` вбудований. Helm виграв би, якби чарт роздавали іншим командам або потрібні були хуки життєвого циклу.
- **Stateful у K8s.** Postgres / Redis / RabbitMQ тут — StatefulSet-и з PVC, бо це локальний стенд. На проді в хмарі — RDS / ElastiCache / Amazon MQ: бекапи, апгрейди і failover — не наша робота. Або оператори (CloudNativePG, RabbitMQ Cluster Operator), якщо треба лишитися в кластері.
- **HPA для воркерів за CPU — компроміс.** Воркер генерації майже весь час чекає на LLM, тож CPU не росте, коли росте черга. Правильно — KEDA з тригером RabbitMQ (довжина черги / швидкість споживання). Плюс стеля `maxReplicas` — це FinOps: кожна репліка = паралельні платні виклики.
- **Graceful shutdown.** `preStop: sleep` (endpoint-и оновлюються асинхронно, без паузи — 502 на деплої), STOPSIGNAL образу (SIGQUIT = м'яке завершення php-fpm і воркера), `terminationGracePeriodSeconds` > `--timeout` воркера, `stopSignal: SIGTERM` для Reverb.
- **Секрети.** Secret у K8s — base64, не шифрування. Захист — RBAC, шифрування etcd, і джерело істини поза Git: у prod-overlay — External Secrets Operator із SSM `/dwellio/prod/*` (те саме дерево, що читає `fetch-secrets.sh`), доступ через IRSA / Pod Identity.
- **Безпека подів.** Без токена ServiceAccount (`automountServiceAccountToken: false`), non-root (uid 82 / 1000), `drop: [ALL]`, seccomp `RuntimeDefault`, Caddy з read-only root FS; namespace — PSA `baseline` enforce + `restricted` warn. З Дня 28 і сховища даних проходять `restricted` без попереджень: Postgres / Redis / RabbitMQ стартують одразу від користувача образу (999, 999:1000, 100:101), `drop: [ALL]`, `fsGroup` з `fsGroupChangePolicy: OnRootMismatch` (права лише кореня тому, PGDATA лишається `0700`). Старі томи, створені entrypoint-ом від root, після такої зміни простіше перестворити (`kubectl delete sts … && kubectl delete pvc …`, потім `make k8s-deploy k8s-seed`).

- **Reverb перезапускається кожні ~3 хв з `Completed` (exit 0), у лозі лише «Starting server».** Pub/sub не може знайти Redis: ReactPHP не застосовує `search` з resolv.conf, тож потрібне повне ім'я — `REDIS_HOST=redis.dwellio.svc.cluster.local` у `reverb.yaml` (День 28). Діагностика: `kubectl exec deploy/web -c php-fpm -- php artisan reverb:start --port=8099 --debug` — побачиш `DNS query for redis (A) returned an error response (Server Failure)`; перевірка після — `kubectl exec redis-0 -- redis-cli PUBSUB CHANNELS '*'` показує `reverb`.
