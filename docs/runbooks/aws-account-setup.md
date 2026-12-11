# Ранбук: безпечний старт в AWS (День 15)

Мета: акаунт на Free Plan, у якому root не використовується, Terraform працює з мінімальними правами без жодного статичного access key, а гроші під наглядом ще до першого EC2.

Кроки 1–4 і 8 робляться в консолі вручну (так задумано: це «корінь довіри», який не варто автоматизувати тим самим інструментом, якому він довіряє). Кроки 5–7 — це Terraform із цього репозиторію.

> **Оновлено 2026-12-06 (День 21, [ADR-007](../adr/007-aws-access-projects-model.md)).** Акаунт створено в новій моделі AWS «Projects»: вхід через **AWS Builder ID**, а акаунт входить до організації, якою керує AWS. SCP цієї організації забороняє IAM-користувачам консольний пароль (`iam:GetLoginProfile` → explicit deny), тому схема Дня 15 «два IAM-користувачі + `aws login`» не працює. Нова схема — нижче. IAM-користувачів і access keys немає зовсім.

```
AWS Builder ID (пароль + MFA)
  └─ консоль / `aws login` → роль managed/AccountFullAccessRole   (profile dwellio-owner)
       ├─ лише terraform/bootstrap, бекапи з S3 і аварії
       └─ sts:AssumeRole → роль dwellio-terraform-deployer        (profile dwellio-tf, щодня: envs/prod)
              └─ customer managed policy dwellio-terraform-deployer (створює bootstrap)
                     └─ може створювати ролі лише з boundary dwellio-workload-boundary
```

> **Не вмикай власну AWS Organizations і не створюй додаткові «Projects».** Free Plan видно в меню акаунта (Credits remaining / Days remaining) — після будь-яких змін перевір, що він лишився.

## 1. Реєстрація і вхід (Builder ID)

- [ ] Реєстрація на **Free Plan** (не Paid).
- [ ] Builder ID: меню акаунта → **Profile** → **Manage profile** → **Security** → **Register device** (MFA, TOTP або passkey). Бажано два пристрої.
- [ ] Recovery email — пошта, до якої є доступ.
- [ ] Номер телефону в Profile → Contact information підтверджено (без ⚠).
- [ ] Billing preferences: **Free Tier usage alerts** і PDF-інвойси на пошту.
- [ ] Записати 12-значний Account ID (Settings → Projects → Additional info).

Поки триває перевірка нового акаунта (до 2 діб), частина сервісів відмовляє — наприклад, CloudShell: «Your account verification is in progress».

## 2. ~~Користувач dwellio-admin~~

Не потрібен: SCP не дає IAM-користувачу консольного входу, отже й `aws login`. Його роль виконує власна сесія Builder ID.

## 3. Вхід з WSL

AWS CLI і Terraform працюють у Docker, `~/.aws` монтується в контейнер, локально нічого не ставимо.

```bash
make aws-login p=dwellio-owner
```

Відкрий посилання у браузері, де ти вже увійшов у консоль, підтверди і встав код у термінал.

```bash
make aws-whoami p=dwellio-owner
```

Очікувано: `assumed-role/AccountFullAccessRole/...`. Повний ARN ролі (з path) для `operator_role_arn` у bootstrap: `aws iam get-role --role-name AccountFullAccessRole --profile dwellio-owner` → `arn:aws:iam::<account>:role/managed/AccountFullAccessRole`.

## 4. Ліміти витрат AI-провайдерів (запобіжник білінгу)

$-стеля застосунку (`AI_BUDGET_USD_*`) — це запобіжник у коді. Він не допоможе, якщо ключ утече. Тому друга лінія — у консолях провайдерів:

- [ ] **Anthropic Console:** окремий workspace `dwellio-prod` → Limits: місячний spend limit ≈ $5 і помірні rate limits. API-ключ створити саме в цьому workspace, автопоповнення кредитів вимкнути.
- [ ] **Voyage AI:** окремий ключ для проду. Перевірити в dashboard, чи є ліміт витрат. Якщо немає, тримати лише передоплачений баланс без автопоповнення.
- [ ] Ключі поки нікуди не записуємо: на Дні 18 вони підуть у SSM Parameter Store (`SecureString`, `/dwellio/prod/*`).

## 5. Bootstrap: state-бакет, бюджети, IAM

```bash
cp terraform/bootstrap/terraform.tfvars.example terraform/bootstrap/terraform.tfvars
```

Вписати `aws_account_id`, `alert_email` і `operator_role_arn` (крок 3).

```bash
make aws-login p=dwellio-owner
```

```bash
make tf-bootstrap-plan
```

Перевірити план: 1 бакет `dwellio-tfstate-<account>` (+ versioning, SSE, public access block, policy, lifecycle), 2 бюджети, 3 запобіжники акаунта (блок публічного доступу S3 на весь акаунт, заборона публічних snapshot EBS і AMI), IAM deployer (2 політики — основна й `-iam`, роль, 2 прив'язки) + boundary, і з Дня 21 — CD: OIDC-провайдер GitHub, роль `dwellio-ci-github` з політикою `dwellio-ci-deploy` і SSM-документ `dwellio-deploy`, і з Дня 25 — алерт M3: 2 правила EventBridge (`dwellio-m3-ec2` у регіоні, `dwellio-m3-iam` у `us-east-1`), 2 топіки SNS `dwellio-security-alerts` з email-підпискою й політикою (усього 34 ресурси); з Дня 26 — trail `dwellio-audit` з бакетом логів (+7), а IAM-частина в акаунті «AWS Projects» вимкнена (`m3_iam_alerts = false`). **Жодних** `aws_iam_user` / `aws_iam_access_key`.

```bash
make tf-bootstrap-apply
```

- [ ] Підтвердити підписку на листи AWS Budgets, якщо прийде запит.
- [ ] Підтвердити підписки SNS `dwellio-security-alerts` (регіон і, якщо `m3_iam_alerts = true`, `us-east-1`) — без кліку в листі алерт M3 мовчить.
- [ ] Billing → Budgets: видно `dwellio-net-spend` ($1, після кредитів) і `dwellio-credit-burn` (до вирахування кредитів).

State bootstrap лежить локально в `terraform/bootstrap/terraform.tfstate` (у `.gitignore`). Секретів у ньому немає; якщо його втратити, ресурси повертаються через `terraform import`.

## 6. Профіль dwellio-tf (роль deployer)

Bootstrap створив роль `dwellio-terraform-deployer`, яку може взяти лише `operator_role_arn`. Додати профіль у `~/.aws/config`:

```ini
[profile dwellio-tf]
role_arn = arn:aws:iam::<account>:role/dwellio-terraform-deployer
source_profile = dwellio-owner
role_session_name = dwellio-operator
duration_seconds = 3600
region = eu-north-1
```

```bash
make aws-whoami
```

Очікувано: `assumed-role/dwellio-terraform-deployer/dwellio-operator`. Сесія — до 1 год (role chaining), CLI оновлює її сам, поки жива сесія `dwellio-owner`.

## 7. Перевірка least privilege і remote state

```bash
cp terraform/envs/prod/backend.hcl.example terraform/envs/prod/backend.hcl
```

```bash
cp terraform/envs/prod/terraform.tfvars.example terraform/envs/prod/terraform.tfvars
```

У `backend.hcl` — бакет з `terraform output state_bucket`; у `terraform.tfvars` — account id і `backup_bucket_name = "dwellio-backups-<account>"`.

```bash
make tf-init
```

```bash
make tf-plan
```

`plan` без `apply` нічого не створює і нічого не коштує. Очікувано: 31 ресурс до створення (з Дня 21 — разом із 8 секретами в SSM), без `AccessDenied`. Якщо падає з `AccessDenied` — не розширювати політику навмання: подивитись дію в помилці (або CloudTrail → Event history) і додати саме її в `terraform/bootstrap/iam.tf`.

Негативні перевірки (мають **падати**):

- [ ] `instance_type = "m7i-flex.large"` у tfvars → `plan` зупиняє validation модуля. Навіть без неї IAM-Deny `DenyExpensiveInstanceTypes` не дав би запустити інстанс.
- [ ] Створення IAM-користувача під `dwellio-tf` → `AccessDenied`:

```bash
docker run --rm -it -u $(id -u):$(id -g) -e HOME=/tmp -v ~/.aws:/tmp/.aws amazon/aws-cli:2.32.0 iam create-user --user-name probe --profile dwellio-tf
```

- [ ] IAM Policy Simulator (консоль IAM → Policies → `dwellio-terraform-deployer` → Simulate), регіон `eu-north-1`. Очікувано **denied**:
  > У моделі «Projects» симулятор для ролі (`simulate-principal-policy`) показує `explicitDeny` на все через SCP організації AWS, якої він не бачить. Симулюй саму політику (`aws iam simulate-custom-policy` або Simulate на сторінці політики), а SCP перевіряй живим викликом.
  - `ec2:RunInstances` на `instance/*` з ключем `ec2:InstanceType = m7i-flex.large`;
  - `ec2:RunInstances` на `volume/*` з `ec2:VolumeType = io2` і окремо з `ec2:VolumeSize = 100`;
  - `ec2:ModifyInstanceAttribute` з `ec2:Attribute/InstanceType = m7i-flex.large` (рев'ю: ключ не підтверджено офіційним довідником — якщо симулятор каже *allowed*, Deny не працює, і це треба записати);
  - `ec2:CreateSnapshot`, `ec2:ModifySnapshotAttribute`, `ec2:CreateCapacityReservation`, `ec2:CreateVolume` — implicitly denied (їх немає в allow-list);
  - `s3:GetObject` на `dwellio-backups-<account>/pg_dump/x` — deployer дампи не читає.

`apply` — на Дні 16, разом із прод-образом.

## Межа least privilege: що IAM тут не закриває

Хто може деплоїти сервер, той фактично має доступ до його секретів (з Дня 18 — `/dwellio/*` у Parameter Store, зокрема ключ Anthropic). Шляхи, які політика deployer не перекриває за дизайном:

1. змінити `user_data` наявного інстансу або запустити новий з роллю `dwellio-prod-instance` і скриптом, що відправить секрети назовні;
2. `CreateRole` / `UpdateAssumeRolePolicy` з довірою до **чужого** акаунта. Boundary обмежує, *що* роль може, але не *кому* вона довіряє — і такий доступ переживе відкликання сесії deployer.

У IAM немає умови на вміст trust policy, тож закрити це можна лише рівнем вище: SCP в AWS Organizations (недоступно на Free Plan; `Deny iam:CreateRole/UpdateAssumeRolePolicy`, якщо principal не з організації) або алертом CloudTrail → EventBridge на ці виклики. Плюс захищаємо саму сесію deployer: `aws login` + MFA для людини, OIDC з прив'язкою до репозиторію й гілки для CI (День 17), короткі сесії.

### Алерт M3 (День 25, `terraform/bootstrap/security_alerts.tf`)

Детективний контроль замість недоступного SCP: EventBridge ловить write-події CloudTrail і шле лист на `alert_email`.

| Правило | Регіон | Події |
|---|---|---|
| `dwellio-m3-ec2` | регіон стеку | `RunInstances`, `ModifyInstanceAttribute`, `AssociateIamInstanceProfile`, `ReplaceIamInstanceProfileAssociation` |
| `dwellio-m3-iam` | `us-east-1` (IAM глобальний — його події лише там) | `UpdateAssumeRolePolicy`, `CreateRole`, `PutRolePolicy`, `AttachRolePolicy`, `AddRoleToInstanceProfile`, `CreateOpenIDConnectProvider` |

> **Акаунт моделі «AWS Projects» (День 26, наживо):** SCP керуючої організації AWS забороняє будь-які дії поза домашнім регіоном, зокрема в `us-east-1` (навіть `sns:ListTopics`). Тому `dwellio-m3-iam` у цьому акаунті не створити — `m3_iam_alerts = false` у `terraform.tfvars`; працює лише `dwellio-m3-ec2`. Перевірено наживо (після додавання trail): `aws ec2 run-instances --dry-run` → правило спрацювало за ≈ 30 с, SNS доставив лист з `errorCode Client.DryRunOperation` (dry-run теж пише подію в CloudTrail — безкоштовний тест алерту). Метрики для діагностики: `AWS/Events TriggeredRules` / `FailedInvocations` правила і `AWS/SNS NumberOfNotificationsDelivered` топіка.
>
> **Компенсація прогалини IAM** (історія подій `us-east-1` теж закрита): trust і права ролей `dwellio-terraform-deployer` / `dwellio-ci-github` описано в bootstrap, тож будь-яку їх підміну показує `make tf-bootstrap-plan` (дрейф ≠ «No changes»); нові чужі ролі — `aws iam list-roles --query 'Roles[?!starts_with(RoleName, `AWS`)].[RoleName,CreateDate]'` після кожної сесії. Це періодична перевірка, а не алерт — чесна межа акаунта.

- **Вартість ≈ $0:** write-події CloudTrail потрапляють у default bus EventBridge **лише за наявності trail з логуванням** — trail `dwellio-audit` (`cloudtrail.tf`, День 26: без нього правило не спрацювало жодного разу). Перша копія management-подій безкоштовна, S3-бакет `dwellio-audit-<account>` — центи, lifecycle 30 днів; SNS email — у Free Tier.
- **Хто може вимкнути:** лише `dwellio-owner`. У deployer і CI-ролі немає жодної дії `events:*` / `sns:*`, а імена не мають префікса `dwellio-prod-`, на який розраховані їхні права.
- **Шум прийнято свідомо:** власний `make tf-apply` теж дає листи. У листі — `eventName`, ARN виконавця, IP і user agent: звірити з тим, чи деплоїв ти сам.
- **Чого не бачить:** read-події (`ssm:GetParameter` — саме читання секрету) у EventBridge без trail не потрапляють; trail з read-подіями — платний за обсягом. Ловимо крок *до* читання: новий інстанс, user_data, роль, trust.

**Неочікуваний лист — що робити:**

1. Відкликати всі активні сесії ролі (з консолі `dwellio-owner`): IAM → Roles → `dwellio-terraform-deployer` (або `dwellio-ci-github`) → *Revoke active sessions*. Це додає inline-політику `AWSRevokeOlderSessions` з `Deny` на сесії, видані раніше.
2. Перевірити trust policy всіх ролей `dwellio-*`: чи немає чужого `Principal`. Зайве — видалити роль.
3. Перевірити інстанси й `user_data` (`aws ec2 describe-instance-attribute --attribute userData`); чужий інстанс — `terminate`.
4. Ротувати секрети в Parameter Store (`/dwellio/prod/*`: ключ Anthropic, `APP_KEY`, паролі БД) і ключі в консолях провайдерів AI.

## 8. Підсумковий чеклист (DoD Дня 15)

- [ ] Root: MFA, без ключів, використовується лише для білінгу.
- [ ] Вхід — тільки Builder ID з MFA і `aws login`; IAM-користувачів і `~/.aws/credentials` немає. Free Plan у меню акаунта.
- [ ] Бюджети: $1 фактичних витрат + 50/80% плану витрати кредитів + прогноз 100%.
- [ ] Remote state: бакет з versioning, SSE, TLS-only і `prevent_destroy`; `tf-init` проходить під `dwellio-tf`.
- [ ] Spend limits в Anthropic Console і Voyage.
- [ ] Policy Simulator з кроку 7: усі дорогі й небезпечні дії — denied.

## Як розповідати на співбесіді

- **«Як ти даєш Terraform права в AWS?»** — Не адмінські і не через ключі. Людина входить через `aws login` з MFA і отримує тимчасові облікові дані. CI з Дня 17 отримує їх через OIDC. Політика deployer — allow-list рівно під ресурси стеку: ≈ 45 дій EC2 в одному регіоні, IAM і S3 лише за префіксом `dwellio-` і лише у своєму акаунті. Поверх — Deny на дорогі типи інстансів і дисків, а запобіжники рівня акаунта (публічні S3, snapshot, AMI) deployer змінити не може.
- **«Чому роль, а не IAM-користувач для Terraform?»** — План був на IAM-користувачах з `aws login`. Реальний акаунт виявився в моделі «Projects» під SCP організації AWS, яка забороняє IAM-користувачам консольний вхід — це видно з тексту `AccessDenied` (explicit deny in a service control policy). Замість того щоб послабити безпеку постійними access keys, я перейшла на ланцюжок ролей: Builder ID + MFA → `aws login` → `sts:AssumeRole` у least-privilege роль. Постійних облікових даних немає ніде (ADR-007).
- **«Чому permissions boundary?»** — Право `iam:CreateRole` без обмежень = ескалація до адміна: створюєш роль з `AdministratorAccess`, яка довіряє тобі, і береш її. Boundary — це стеля: deployer може створити роль лише з boundary, а сама роль ніколи не отримає більше, ніж у boundary. Зняти boundary заборонено явним Deny.
- **«Чому бюджети не в prod-стеку?»** — Бо `terraform destroy` прибрав би і алерти. Друга пастка: бюджет за замовчуванням рахує витрати *після* кредитів, тобто $0, і з кредитами ніколи не спрацює. Тому два бюджети: net (гроші з картки) і gross (швидкість витрати кредитів).
- **«Курка і яйце remote state?»** — Бакет для state створює окремий маленький стек з локальним state. Він рідко змінюється, а все інше зберігає state у цьому бакеті з нативним S3-lock (`use_lockfile`, Terraform ≥ 1.10, без DynamoDB).
- **«Чому не `ec2:*` + Deny на погане?»** — Бо deny-list завжди неповний. У першій версії політики рев'ю знайшло дірки за 10 хвилин: capacity reservations оплачуються без запущеного інстансу, io2-диск на 64k IOPS коштує тисячі доларів, а `ModifySnapshotAttribute` віддає копію диска з базою будь-кому. Ціна allow-list — `AccessDenied` на кожен новий тип ресурсу, і це правильна ціна: розширення прав стає свідомим рішенням.
- **Межа, яку варто назвати самому:** хто деплоїть, той має доступ до секретів (розділ вище). Закривається лише SCP або алертами CloudTrail, а не IAM-політикою.
- **Пастка з ARN S3:** у ARN бакета немає ID акаунта, тому `dwellio-backups-*` без умови `aws:ResourceAccount` дозволяє писати і в чужий бакет з таким префіксом.
