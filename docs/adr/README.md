# Architecture Decision Records

Кожне значуще архітектурне рішення фіксуємо окремим файлом `NNN-коротка-назва.md`.
Рішення не переписуємо: якщо воно змінилось, пишемо новий ADR зі статусом «замінює ADR-NNN».

## Індекс

| ADR | Тема | Статус |
|---|---|---|
| [001](001-modular-monolith.md) | Модульний моноліт | Прийнято |
| [002](002-rabbitmq-for-ai-jobs.md) | RabbitMQ для AI-задач | Прийнято |
| [003](003-pgvector-hybrid-search.md) | pgvector + hybrid search (RRF) | Прийнято |
| [004](004-ai-sdk-choice.md) | Laravel AI SDK замість Prism | Прийнято |
| [005](005-reverb-streaming-from-worker.md) | Reverb і стрімінг із воркера | Прийнято |
| [006](006-ec2-instance-size.md) | `t3.small` проти `t3.micro` + swap для prod-light | Прийнято |
| [007](007-aws-access-projects-model.md) | Доступ до AWS: Builder ID + ланцюжок ролей замість IAM-користувачів | Прийнято |
| [008](008-redis-state-vs-cache.md) | Redis «стану» (`noeviction`) і Redis «кешу» (`allkeys-lru`) окремо | Прийнято |

## Шаблон

```markdown
# ADR-NNN: Назва

- **Статус:** Запропоновано | Прийнято | Замінено ADR-MMM
- **Пов'язано:** ...

## Контекст
## Порівняння (таблиця за критеріями проєкту)
## Рішення
## Наслідки (плюси, мінуси, ризики)
## Альтернативи, що відхилені
## Умови перегляду
## Джерела
```
