#!/usr/bin/env bash
# Роль PostgreSQL для postgres-exporter (День 21): pg_monitor замість власника БД.
#   EXPORTER_DB_PASSWORD=… scripts/pg-exporter-role.sh docker compose -p dwellio -f compose.prod.yaml …
#
# Раніше експортер ходив під DB_USERNAME — власником усіх таблиць. Злам контейнера експортера
# (мережа obs) = повний доступ до даних. pg_monitor дає лише статистику (pg_stat_*), без даних таблиць.
#
# Ідемпотентно: створює роль, якщо її немає, і щоразу виставляє пароль з SSM (ротація = новий деплой).
# Пароль іде в psql через stdin, не через аргументи: його не видно в `ps` ні на хості, ні в контейнері.
set -euo pipefail

[ $# -gt 0 ] || { echo "usage: EXPORTER_DB_PASSWORD=… pg-exporter-role.sh <docker compose …>" >&2; exit 2; }
pw="${EXPORTER_DB_PASSWORD:?EXPORTER_DB_PASSWORD is required}"
# Підставляємо в SQL-літерал: лише [A-Za-z0-9] (так генерує Terraform) — без лапок, без ін'єкції.
[[ "$pw" =~ ^[A-Za-z0-9]{16,}$ ]] || { echo "EXPORTER_DB_PASSWORD must be [A-Za-z0-9]{16,}" >&2; exit 1; }

"$@" exec -T pgsql sh -c 'exec psql -X -q -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"' <<SQL
SELECT 'CREATE ROLE dwellio_exporter' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'dwellio_exporter')
\gexec
ALTER ROLE dwellio_exporter WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE CONNECTION LIMIT 3 PASSWORD '$pw';
GRANT pg_monitor TO dwellio_exporter;
SQL
echo "pg role dwellio_exporter: ok (pg_monitor)"
