# Ранбук: перший деплой на EC2 (День 16)

Мета: та сама версія коду, що пройшла локальний smoke-тест, працює на EC2 за HTTPS, з WebSocket і генерацією до `completed`. Вартість: ≈ $0.03/год за `t3.small` + публічний IPv4, лише поки інстанс живий.

Передумова — [безпечний старт в AWS](aws-account-setup.md): bootstrap застосовано, профілі `dwellio-owner` і `dwellio-tf` налаштовано, бюджети активні.

```
ноутбук (WSL2)                         GitHub                     AWS eu-north-1
make prod-build ──push──▶ ghcr.io/…/dwellio-{app,web}:<sha> ◀──pull── EC2 /opt/dwellio
git push ───────────────▶ репозиторій (compose, конфіги) ◀──git checkout <sha>──┘
make tf-apply ─────────────────────────────────────────────▶ VPC, SG 80/443, EC2, EIP, S3
консоль AWS → Session Manager (без SSH) ───────────────────▶ scripts/deploy.sh <sha>
git push main → CI (OIDC) → SSM-документ dwellio-deploy ───▶ scripts/deploy.sh <sha> (з Дня 21)
SSM Parameter Store /dwellio/prod/* ◀── terraform apply (секрети, write-only) ── deploy.sh читає при кожному деплої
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

- [ ] `prod-smoke` закінчився `OK` (TLS, заголовки, статика, `/apps/*` закрито, пошук, WebSocket 101, генерація `completed`, події `ad.chunk` / `ad.completed` у приватному каналі).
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

SSH і порт 22 закриті. Вхід — у консоль AWS через Builder ID (MFA): EC2 → Instances → `dwellio-prod-app` → **Connect → Session Manager**. Користувач `dwellio-tf` свідомо не має `ssm:StartSession`: людський shell на проді — виняток для першого деплою, а з Дня 17 деплоїть CI через SSM Run Command.

```bash
sudo -i
cloud-init status --wait
cd /opt/dwellio
scripts/init-env-prod.sh <app_domain>
```

З Дня 21 `.env.prod` містить лише несекретну конфігурацію. Секрети (APP_KEY, паролі БД / Redis / RabbitMQ, ключі Reverb, пароль Grafana і експортера) створив `make tf-apply` у SSM Parameter Store — значення не проходили ні через ноутбук, ні через state Terraform. `deploy.sh` читає їх роллю інстансу в tmpfs `/run/dwellio/secrets.env`.

Ключі Anthropic / Voyage — за бажанням, з ноутбука під `dwellio-owner` (deployer їх свідомо не пише). `read -s` — щоб ключ не потрапив в історію shell:

```bash
read -rs KEY && docker run --rm -u $(id -u):$(id -g) -e HOME=/tmp -e KEY -v ~/.aws:/tmp/.aws amazon/aws-cli:2.32.0 ssm put-parameter --profile dwellio-owner --name /dwellio/prod/ANTHROPIC_API_KEY --type SecureString --value "$KEY" && unset KEY
```

Те саме для `/dwellio/prod/VOYAGEAI_API_KEY`. Потім на сервері `*_DRIVER=laravel-ai` у `.env.prod` і повторний `deploy.sh`. Без ключів працюють Fake-драйвери за $0.

```bash
scripts/deploy.sh <sha>
```

Демо-дані (300 квартир, ембединги через Voyage — менше $0.01):

```bash
alias dc='docker compose -p dwellio -f compose.prod.yaml --env-file .env.prod --env-file /run/dwellio/secrets.env'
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
| `deploy.sh` падає на `--wait` | `dc ps`, `dc logs --tail=50 <сервіс>` |
| `missing in SSM /dwellio/prod: …` | `make tf-apply` ще не створив параметри, або їх видалили: `make tf-plan` покаже, яких бракує |
| `dc …` після перезавантаження: `secrets.env: no such file` | `/run` — tmpfs, файл зникає з reboot: `scripts/fetch-secrets.sh /run/dwellio/secrets.env` |
| CI-деплой: `No running dwellio-prod-app — deploy skipped` | прод згорнуто (`tf-destroy`) або зупинено — це не помилка |
| CI-деплой: exit 254 одразу, у CloudTrail `AssumeRoleWithWebIdentity` → `AccessDenied` | `sub` токена не збігся з trust ролі: справжній `sub` — у полі `userIdentity.userName` події (GitHub видає формат з ID `repo:Owner@<id>/repo@<id>:…`, змінна `github_repository_ids` у bootstrap) |
| CI-деплой упав і відкотився | вивід SSM — у логах job-а; на сервері `.deploy-history` показує, яка версія зараз |
| Caddy не отримує сертифікат | `dc logs web`: порт 80 має бути відкритий (HTTP-01), DNS `app_domain` → EIP |
| Сторінка без стилів / 404 на `/build/*` | образи `app` і `web` з різних тегів — `deploy.sh` тягне обидва з одним SHA |
| WebSocket не підключається | `REVERB_ALLOWED_ORIGINS` = `APP_DOMAIN`; у консолі браузера — `wss://<домен>/app/…` |
| Генерація висить у `queued` | `dc logs worker-generation`; черга й DLQ — `dc exec rabbitmq rabbitmqctl list_queues` |

## CD з CI (День 21)

Після першого ручного деплою далі деплоїть CI, без SSH і без секретів AWS у GitHub/GitLab:

1. `make tf-bootstrap-plan` → `make tf-bootstrap-apply` — OIDC-провайдер GitHub, роль `dwellio-ci-github`, SSM-документ `dwellio-deploy`.
2. GitHub → Settings → Secrets and variables → Actions → **Variables**: `AWS_DEPLOY_ROLE_ARN` = output `ci_github_role_arn`. Це не секрет: ARN без OIDC-токена з `main` цього репозиторію нічого не дає.
3. Push у `main` → job `deploy` після `publish`: `scripts/ci-deploy.sh` запускає документ з `action=deploy`, при невдачі — `action=rollback` (останній рядок `.deploy-history`) і червоний job.
4. GitLab (опційно): `gitlab_project_path` у `terraform/bootstrap/terraform.tfvars` → bootstrap apply → змінна `AWS_DEPLOY_ROLE_ARN` = `ci_gitlab_role_arn` → ручна кнопка `deploy` у пайплайні `main`.

Відкотити здоровий, але поганий реліз — це звичайний деплой старішого SHA: Re-run job-а `deploy` старого коміту в GitHub або `aws ssm send-command --document-name dwellio-deploy --parameters action=deploy,tag=<sha>` під `dwellio-owner`.
