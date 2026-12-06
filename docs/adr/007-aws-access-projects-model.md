# ADR-007: Доступ до AWS — Builder ID + ланцюжок ролей замість IAM-користувачів

- **Статус:** Прийнято (2026-12-06). Замінює частину Дня 15 про IAM-користувачів `dwellio-admin` / `dwellio-tf`.
- **Контекст дня:** День 21
- **Пов'язано:** `terraform/bootstrap/deployer_role.tf`, `terraform/bootstrap/iam.tf`, `Makefile` (`aws-login`, `TF_AWS`), `docs/runbooks/aws-account-setup.md`

## Контекст

План Дня 15: root лише для білінгу, два IAM-користувачі з паролем і MFA, CLI отримує тимчасові ключі через `aws login`. Жодних постійних access keys.

Реальний акаунт (розблоковано 2026-12-04) створено в новій моделі AWS «Projects»:

- людина входить через **AWS Builder ID** (пошта + MFA) і в консолі є роллю `managed/AccountFullAccessRole`; класичного root-входу в інтерфейсі немає;
- акаунт — член організації, якою керує AWS (керуючий акаунт не наш), і її **SCP** явно забороняє `iam:GetLoginProfile` для IAM-користувачів. Створити `dwellio-admin` можна, але дати йому консольний вхід — ні. Консоль прямо пише: «IAM users should only be used for programmatic access».

Отже `aws login` під IAM-користувачем неможливий. Лишається вибір між постійними ключами IAM-користувача і чимось на основі ролей.

## Порівняння

| Критерій | IAM-користувач + access keys | Identity Center (`aws configure sso`) | Builder ID `aws login` → AssumeRole |
|---|---|---|---|
| Постійні облікові дані | **Так** (ключі живуть, доки не видалити) | Ні | Ні |
| MFA | Лише якщо вимагати в політиці | Так | Так (Builder ID) |
| Least privilege для щоденного Terraform | Так | Потрібен окремий permission set — у моделі «Projects» ним керує AWS | Так: власна роль з політикою deployer |
| Працює під SCP організації AWS | Так | Невідомо, не перевіряли | **Перевірено** (`sts get-caller-identity`, `plan`, негативні тести) |
| Тривалість сесії | Безстроково | До 12 год | owner — до 12 год; deployer — 1 год (role chaining), CLI оновлює сам |
| Що в Terraform | Нічого | Нічого | Роль + trust policy (≈ 30 рядків) |

## Рішення

```
Builder ID + MFA → `aws login` (profile dwellio-owner: AccountFullAccessRole, лише bootstrap/аварії)
  → sts:AssumeRole → dwellio-terraform-deployer (profile dwellio-tf: least privilege, щодня)
```

- Роль `dwellio-terraform-deployer` створює bootstrap. Trust policy: принципал — свій акаунт, звужений умовою `aws:PrincipalArn = operator_role_arn` (ARN ролі людини з path `/managed/`). ARN у `Principal` не пишемо: якщо AWS перестворить managed-роль, такий запис «злипнеться» в unique ID і перестане працювати.
- Політика deployer — та сама, що й на Дні 15. CI з OIDC отримає окрему роль з тією ж політикою (День 21).
- Профіль `dwellio-tf` у `~/.aws/config`: `role_arn` + `source_profile = dwellio-owner`.

## Наслідки

**Плюси:** постійних облікових даних немає ніде, MFA на вході, щоденна робота — у ролі з allow-list. В аудиті CloudTrail видно ім'я сесії (`dwellio-operator`).

**Мінуси і ризики:**
- `dwellio-owner` — повні права. Його захищає лише MFA Builder ID і час життя сесії.
- Модель «Projects» нова й погано задокументована: AWS може змінити ім'я або path ролі `AccountFullAccessRole`. Тоді `assume-role` впаде, і треба оновити `operator_role_arn` і перезастосувати bootstrap.
- SCP організації AWS ми не бачимо і не контролюємо. Що ще вона забороняє, з'ясовуємо лише через `AccessDenied` (поки bootstrap і `plan` пройшли без них).
- Сесія deployer — 1 година. Довгий `apply` може не вкластися: Terraform сам ключі не оновлює (див. `AWS_EXPORT` у Makefile).

## Альтернативи, що відхилені

- **Access keys IAM-користувача** — постійні облікові дані, саме від них відмовились на Дні 15.
- **Identity Center** — у моделі «Projects» ним керує AWS через «Team»; власний permission set з least privilege там не перевірено. Додатково — вендорна прив'язка до UI, який ще змінюється.

## Умови перегляду

- AWS дозволить IAM-користувачам консольний вхід або задокументує permission sets у «Projects».
- З'явиться друга людина в проєкті: тоді — окремий `operator_role_arn` на кожного (список у trust policy).
