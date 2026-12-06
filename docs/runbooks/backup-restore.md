# Ранбук: бекапи PostgreSQL і відновлення (День 20)

Ціль: **RPO ≤ 24 год** (щоденний дамп), **RTO ≤ 30 хв** для даних на живому інстансі і ≤ 1 год, якщо інстанс треба створити заново. Обидві цифри перевірено вимірами, а не задано на око (розділ 6).

```
EC2 (t3.small)                                                 S3 dwellio-backups-<account>
┌───────────────────────────────────────────────┐              ┌─────────────────────────────────┐
│ systemd timer 01:30 UTC (+≤15 хв, Persistent)  │              │ pg_dump/YYYY/MM/DD/             │
│   └─ scripts/backup.sh (root, Nice=10, idle IO)│  PutObject   │   dwellio-<ts>.dump              │
│        ├─ psql: BEGIN REPEATABLE READ,         │  (роль, лише │   dwellio-<ts>.manifest.json     │
│        │        pg_export_snapshot(), маніфест │  свій префікс│ SSE-S3, versioning, TLS-only,    │
│        ├─ pg_dump -Fc --snapshot=<той самий>   │ ────────────▶│ lifecycle 30 днів (+7 днів для   │
│        ├─ pg_restore --list (архів цілий?)     │              │ старих версій)                   │
│        ├─ backups/ — 3 останні локально        │              └──────────────┬──────────────────┘
│        └─ backups/metrics/*.prom ──▶ Alloy ──▶ Prometheus (DwellioBackup*)  │ GetObject — лише
└───────────────────────────────────────────────┘                             │ dwellio-owner
                                     ноутбук оператора: make restore-drill-s3 ◀┘
```

## 1. Що бекапимо, а що ні

| Дані | Бекап | Чому так |
|---|---|---|
| PostgreSQL (квартири, ембединги, оголошення, користувачі) | `pg_dump` щодоби → S3 | Єдине джерело істини. Ембединги в дампі: перегенерація 300 квартир дешева, але на 100× — це гроші й години |
| Redis (лічильники $-бюджету, rate limit, кеш пошуку) | ні (лише AOF на томі) | Кеш відновлюється сам. **Ризик:** втрата тому = денний $-лічильник з нуля, тобто ще до одного денного бюджету витрат. Запобіжник — ліміти в консолях Anthropic / Voyage |
| RabbitMQ (черги ембедингів і генерації) | ні | Втрачаються задачі в польоті: генерацію користувач перезапускає кнопкою, ембединги — `listings:reindex` |
| Prometheus / Loki | ні | Телеметрія з retention 72 год, не бізнес-дані |
| Секрети | ні — вони в SSM Parameter Store `/dwellio/prod/*` (День 21), переживають втрату інстансу | Секрети не повинні лежати поруч із дампами |

## 2. Як влаштовано

- **Консистентність:** маніфест (точні `count(*)` по таблицях, версії розширень, список індексів — `scripts/sql/backup-manifest.sql`) рахується в тій самій `REPEATABLE READ` транзакції, снапшот якої отримує `pg_dump --snapshot`. Тому drill порівнює рядки **точно**, навіть якщо під час бекапу воркер пише. Перевірено: 400 вставок паралельно з бекапом — у снапшоті 102 рядки, після відновлення ті самі 102.
- **Перевірка до завантаження:** `pg_restore --list` читає TOC архіву; обрізаний чи битий файл не потрапить у S3 як «успішний бекап».
- **Права:** роль інстансу — лише `s3:PutObject` у `pg_dump/*` і `ListBucket` свого префікса. Ні `GetObject`, ні `DeleteObject`: скомпрометований сервер не прочитає й не видалить історію. Перезаписати ключ може — але versioning тримає попередню версію ще 7 днів.
- **Конфіг на сервері:** `/etc/dwellio/backup.env` (`BACKUP_BUCKET`, `BACKUP_PREFIX`, `AWS_REGION`) пише `user_data` з Terraform. Юніти `deploy/systemd/dwellio-backup.{service,timer}` встановлює й оновлює `scripts/deploy.sh` при кожному деплої.
- **Інстанс вимкнений на ніч (FinOps):** `Persistent=true` — пропущений запуск відпрацює одразу після старту.
- **Порожній `BACKUP_BUCKET` = помилка**, а не тихий «локальний» режим. Локально — лише явний `BACKUP_LOCAL_ONLY=1` (`make prod-backup`).

## 3. Щоденна перевірка

Алерти (правила й unit-тести — `docker/prometheus/rules/dwellio.yml`, `make obs-check`):

| Алерт | Що означає | Що робити |
|---|---|---|
| `DwellioBackupFailed` (critical) | Останній запуск упав | `journalctl -u dwellio-backup -n 100`; після фіксу — `sudo systemctl start dwellio-backup.service` |
| `DwellioBackupStale` (critical) | Успіху немає > 26 год (15 хв `for` — на нічний catch-up) | `systemctl list-timers dwellio-backup.timer`; таймер вимкнений? `deploy.sh` його вмикає |
| `DwellioBackupNeverRan` (warning) | Ціль метрик є, а успішного бекапу не було 26 год | Свіжий сервер, де таймер ще не відпрацював, або немає `/etc/dwellio/backup.env` |

Вручну на сервері (SSM Session Manager):

```bash
systemctl list-timers dwellio-backup.timer
```

```bash
sudo systemctl start dwellio-backup.service && journalctl -u dwellio-backup -n 20 --no-pager
```

У CI кожен прогін `scripts/ci-smoke.sh` робить бекап живого стеку після smoke і restore drill — зміна схеми, яку не переживе `pg_restore`, впаде в PR, а не в день аварії.

## 4. Restore drill (без ризику для проду)

Drill (`scripts/restore-drill.sh`): SHA-256 з маніфесту → одноразовий Postgres того самого major (`--network none`) → `pg_restore --exit-on-error` → звірка відбитка з маніфестом → усі індекси валідні → KNN-запит іде через HNSW і знаходить сам себе на відстані 0 → заміри.

Локально (дамп локального прод-стеку):

```bash
make prod-backup restore-drill
```

З S3 (дамп з проду; інстанс і `dwellio-tf` читати бакет не можуть — лише аварійний `dwellio-owner`):

```bash
make aws-login p=dwellio-owner
```

```bash
make backup-list
```

```bash
make restore-drill-s3 key=pg_dump/2026/12/04/dwellio-20261204T013512Z.dump
```

Після drill дамп у `backups/s3/` — повна копія продових даних: видалити, коли не потрібен.

## 5. Відновлення проду

**A. Інстанс живий, база зіпсована** (помилкова міграція, `DELETE` без `WHERE`):

1. Ноутбук: обрати дамп (`make backup-list`) і зробити два presigned URL на 15 хв — сервер отримує одноразовий доступ до двох об'єктів, а не право читати бакет:

```bash
make aws-login p=dwellio-owner
```

```bash
docker run --rm -u $(id -u):$(id -g) -e HOME=/tmp -v $HOME/.aws:/tmp/.aws amazon/aws-cli:2.32.0 s3 presign --profile dwellio-owner --expires-in 900 s3://<bucket>/<key>.dump
```

(і те саме для `<key>.manifest.json`)

2. Сервер (Session Manager):

```bash
sudo -i
```

```bash
cd /opt/dwellio && curl -fsSo /root/r.dump '<url .dump>' && curl -fsSo /root/r.manifest.json '<url .manifest.json>'
```

```bash
scripts/restore-prod.sh /root/r.dump
```

Скрипт спершу проганяє drill на цьому дампі (битий дамп виявиться до того, як ми знесли базу), питає ім'я compose-проєкту, зупиняє `web`, `app`, Reverb і воркери, робить `DROP DATABASE … WITH (FORCE)` → `pg_restore` → `ANALYZE` → звірку з маніфестом → `docker start` тих самих контейнерів і чекає healthcheck-ів. Якщо щось упало посередині — контейнери лишаються зупиненими (502 чесніший за застосунок на напівпорожній базі), команда для старту — у повідомленні.

3. Після:

```bash
docker compose -p dwellio -f compose.prod.yaml --env-file .env.prod --env-file /run/dwellio/secrets.env run --rm app php artisan listings:reindex
```

```bash
systemctl start dwellio-backup.service && shred -u /root/r.dump && rm /root/r.manifest.json
```

Якщо поточний код новіший за дамп — `scripts/deploy.sh <sha>` (міграції йдуть уперед від схеми дампу).

**B. Інстанс втрачено:** `make tf-plan tf-apply` → [перший деплой](first-deploy.md), розділ 4 → далі пункт A. Бакет переживає заміну інстансу, але **не** `make tf-destroy` (див. обмеження).

Репетиція A на локальному прод-стеку (перезаписує його базу дампом):

```bash
make prod-backup prod-restore prod-smoke
```

## 6. Виміряні RTO / RPO (2026-12-04, локальний прод-стек, WSL2)

База: 300 квартир, 275 ембедингів `vector(1024)`, 5 оголошень — 14 МБ на диску, дамп 780 КіБ.

| Етап | Час |
|---|---|
| `backup.sh`: снапшот + маніфест + `pg_dump` + `pg_restore --list` | ≈ 1 с (з завантаженням у S3-сумісне сховище — 6 с) |
| Drill: SHA-256 / старт одноразової БД / `pg_restore` / звірка | 0.1 / 3.2–4.8 / 0.6–0.9 / 1.1–1.3 с, разом **5–7 с** |
| `restore-prod.sh`: простій (зупинка → `DROP` → `pg_restore` → `ANALYZE` → звірка → старт → healthcheck-и) | **11.4 с** (+ 5.7 с drill до зупинки) |
| Smoke після відновлення (пошук, WebSocket, генерація до `completed`) | OK |

- **RPO = 24 год** за розкладом (+ до 15 хв випадкової затримки). Фактичний вік бекапу друкує drill. Для меншого RPO потрібен WAL-архів (PITR) — див. нижче.
- **RTO (А)** визначає людина, а не залізо: дані відновлюються за секунди, а знайти причину, вибрати дамп, зробити presigned URL — ~15–20 хв. Ціль 30 хв.
- **RTO (B)** ≈ `terraform apply` (2–3 хв) + `user_data` (Docker, ~3 хв) + деплой з pull образів (~3–5 хв) + пункт A. Ціль 1 год. На EC2 ще не міряно.
- **Масштаб:** `pg_dump`/`pg_restore` лінійні за обсягом; HNSW-індекс будується заново під час restore і на мільйонах векторів займе хвилини–години (тоді — `maintenance_work_mem` більший і `pg_restore -j`).

## 7. Обмеження і що далі

- **`make tf-destroy` видаляє бакет разом із бекапами** (`force_destroy = true` — демо-середовище, тиждень 6). Для справжнього проду бакет переїжджає в `terraform/bootstrap` (як state-бакет, з `prevent_destroy`), а ще краще — копія в інший акаунт/регіон (S3 Replication), бо один акаунт = одна точка компрометації.
- **Перезапис ключів:** роль може записати сміття поверх існуючого ключа; versioning зберігає оригінал лише 7 днів. Повний захист від ransomware — S3 Object Lock (compliance mode) на 30 днів; не ввімкнено, бо тоді `destroy` демо-бакета неможливий до кінця строку.
- **Логічний дамп, не PITR:** втрата до 24 год записів. Наступний крок — WAL-G / pgBackRest з архівом WAL у S3 (RPO хвилини) або RDS з automated backups (коштує грошей, ADR-006).
- **S3-шлях перевірено на S3Mock**, а не на AWS: `aws s3 cp --checksum-algorithm SHA256`, ключі, завантаження назад. Що перевірка контрольної суми справді зберігається на боці S3 (`head-object --checksum-mode ENABLED`), мок не показує — звірити на AWS.
- **Нічого з цього ще не працювало на EC2:** systemd-юніти перевірено `systemd-analyze verify`, `user_data` — рендерингом шаблону і `bash -n`.
