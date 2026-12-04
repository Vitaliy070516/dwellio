# Ранбук: перший деплой на EC2 (День 16)

Мета: та сама версія коду, що пройшла локальний smoke-тест, працює на EC2 за HTTPS, з WebSocket і генерацією до `completed`. Вартість: ≈ $0.03/год за `t3.small` + публічний IPv4, лише поки інстанс живий.

Передумова — [безпечний старт в AWS](aws-account-setup.md): bootstrap застосовано, профілі `dwellio-admin` і `dwellio-tf` налаштовано, бюджети активні.

```
ноутбук (WSL2)                         GitHub                     AWS eu-north-1
make prod-build ──push──▶ ghcr.io/…/dwellio-{app,web}:<sha> ◀──pull── EC2 /opt/dwellio
git push ───────────────▶ репозиторій (compose, конфіги) ◀──git checkout <sha>──┘
make tf-apply ─────────────────────────────────────────────▶ VPC, SG 80/443, EC2, EIP, S3
консоль AWS → Session Manager (без SSH) ───────────────────▶ scripts/deploy.sh <sha>
```

## 1. Локальна перевірка прод-стеку

Той самий `compose.prod.yaml` і ті самі образи, що поїдуть на сервер:

```bash
scripts/init-env-prod.sh localhost 8443
```

```bash
make prod-build prod-up prod-migrate prod-seed
```

```bash
make prod-smoke
```

- [ ] `prod-smoke` закінчився `OK` (TLS, заголовки, статика, `/apps/*` закрито, пошук, WebSocket 101, генерація `completed`).
- [ ] `make prod-stats` — жоден контейнер не впирається в ліміт.
- [ ] `make prod-down` після перевірки (томи лишаються).

## 2. Образи в GHCR

Тег образу = git SHA, і сервер робить `git checkout` цього SHA. Тому спершу коміт має бути на GitHub:

```bash
git push origin main
```

Токен: GitHub → Settings → Developer settings → Personal access tokens (classic) → scope лише `write:packages`, строк — 7 днів (на Дні 17 його замінить `GITHUB_TOKEN` у CI).

```bash
docker login ghcr.io -u Vitaliy070516
```

```bash
make prod-build prod-push
```

- [ ] GitHub → Packages → `dwellio-app` і `dwellio-web` → Package settings → **Change visibility → Public**. Образи не містять секретів (`.dockerignore` відкидає `.env*`; перевірено `find / -name ".env*"` в образі), тож сервер тягне їх без токена — на EC2 не лежить жодних облікових даних GitHub.

## 3. Інфраструктура

```bash
make aws-login
```

```bash
make tf-init tf-plan
```

- [ ] У плані: VPC, підмережа, IGW, SG (80/443), EC2 `t3.small`, EIP, роль інстансу, S3-бакет. Жодних NAT Gateway, Load Balancer, RDS.

```bash
make tf-apply
```

Запишіть outputs `app_domain` (напр. `3-120-45-67.sslip.io`) і `instance_id`. `user_data` ставить Docker, Compose, swap і клонує репозиторій у `/opt/dwellio` — ≈ 2–3 хв.

## 4. Деплой через Session Manager

SSH і порт 22 закриті. Вхід — у консоль AWS як `dwellio-admin` (MFA): EC2 → Instances → `dwellio-prod-app` → **Connect → Session Manager**. Користувач `dwellio-tf` свідомо не має `ssm:StartSession`: людський shell на проді — виняток для першого деплою, а з Дня 17 деплоїть CI через SSM Run Command.

```bash
sudo -i
cloud-init status --wait
cd /opt/dwellio
scripts/init-env-prod.sh <app_domain>
```

Секрети (APP_KEY, паролі БД / Redis / RabbitMQ, ключі Reverb) генеруються на самому сервері й не проходять через ноутбук або буфер обміну. Ключі Anthropic / Voyage — за бажанням (`vi .env.prod`, `*_DRIVER=laravel-ai`); без них працюють Fake-драйвери за $0.

```bash
scripts/deploy.sh <sha>
```

Демо-дані (300 квартир, ембединги через Voyage — менше $0.01):

```bash
alias dc='docker compose -p dwellio -f compose.prod.yaml --env-file .env.prod'
dc run --rm app php artisan db:seed --force
dc run --rm app php artisan listings:reindex
```

## 5. Перевірка

З ноутбука:

```bash
make prod-smoke PROD_URL=https://<app_domain>
```

- [ ] `OK`; у браузері — пошук і генерація оголошення зі стрімінгом.
- [ ] `curl -sI http://<app_domain>` → `308` на HTTPS.
- [ ] На сервері: `docker stats --no-stream` і `free -m` — цифри в `docs/architecture.md` (звірка прогнозу ADR-006).
- [ ] Бекап (День 20): `systemctl list-timers dwellio-backup.timer` показує наступний запуск; `sudo systemctl start dwellio-backup.service` → у `make backup-list` з'явилися `.dump` і `.manifest.json`; `make restore-drill-s3 key=…` — `PASSED`. Деталі — [ранбук бекапів](backup-restore.md).

## 6. Згорнути (FinOps)

Інстанс живе, лише поки з ним працюємо:

```bash
make tf-destroy
```

Втрачаються БД (сід повторюється за хвилину), сертифікат і **бакет бекапів разом із дампами** (`force_destroy` демо-середовища; див. [ранбук бекапів](backup-restore.md), розділ 7). Новий EIP = новий домен sslip.io, тож ліміт Let's Encrypt на дублікати сертифіката (5 на тиждень для того самого імені) не зачіпається.

## Якщо щось пішло не так

| Симптом | Де дивитися |
|---|---|
| `deploy.sh` падає на `--wait` | `dc ps`, `dc logs --tail=50 <сервіс>`; часто — порожній пароль у `.env.prod` |
| Caddy не отримує сертифікат | `dc logs web`: порт 80 має бути відкритий (HTTP-01), DNS `app_domain` → EIP |
| Сторінка без стилів / 404 на `/build/*` | образи `app` і `web` з різних тегів — `deploy.sh` тягне обидва з одним SHA |
| WebSocket не підключається | `REVERB_ALLOWED_ORIGINS` = `APP_DOMAIN`; у консолі браузера — `wss://<домен>/app/…` |
| Генерація висить у `queued` | `dc logs worker-generation`; черга й DLQ — `dc exec rabbitmq rabbitmqctl list_queues` |
