#!/usr/bin/env bash
# Щоденний бекап PostgreSQL (День 20): pg_dump → локальний файл → перевірка архіву → S3.
#
#   На сервері — systemd timer (deploy/systemd/dwellio-backup.timer), конфіг у /etc/dwellio/backup.env
#   (пише user_data з Terraform: BACKUP_BUCKET, BACKUP_PREFIX, AWS_REGION).
#   Вручну:   sudo systemctl start dwellio-backup.service    (і journalctl -u dwellio-backup)
#   Локально: make prod-backup   (BACKUP_LOCAL_ONLY=1, без S3)
#
# Рішення:
# - pg_dump запускається всередині контейнера pgsql: версія pg_dump = версія сервера (pg18), на хості
#   клієнт Postgres не потрібен. Формат custom (-Fc): стиснутий, pg_restore вміє вибіркове відновлення.
# - Відбиток бази (рядки по таблицях, розширення, індекси — scripts/sql/backup-manifest.sql) рахується
#   в тій самій REPEATABLE READ транзакції, снапшот якої pg_dump отримує через --snapshot. Тому
#   restore drill звіряє рядки з маніфестом точно, а не «приблизно», навіть під записом.
# - Перед завантаженням архів читається pg_restore --list: битий дамп не потрапить у S3 як «успішний».
# - Інстанс має лише s3:PutObject у свій префікс (terraform/modules/iam): прочитати чи видалити бекапи
#   скомпрометований сервер не може. Restore — з машини оператора (docs/runbooks/backup-restore.md).
# - Метрики для Prometheus (через textfile-колектор Alloy): час останнього успіху, розмір, тривалість,
#   результат останнього запуску. Алерти DwellioBackupFailed / DwellioBackupStale.
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"

COMPOSE_PROJECT="${COMPOSE_PROJECT:-dwellio}"
BACKUP_DIR="${BACKUP_DIR:-$repo/backups}"
BACKUP_METRICS_DIR="${BACKUP_METRICS_DIR:-$BACKUP_DIR/metrics}"
BACKUP_KEEP_LOCAL="${BACKUP_KEEP_LOCAL:-3}"
BACKUP_PREFIX="${BACKUP_PREFIX:-pg_dump}"
BACKUP_BUCKET="${BACKUP_BUCKET:-}"
BACKUP_LOCAL_ONLY="${BACKUP_LOCAL_ONLY:-0}"

log() { echo "[backup] $*"; }
die() { echo "[backup] ERROR: $*" >&2; exit 1; }

mkdir -p "$BACKUP_DIR" "$BACKUP_METRICS_DIR"
chmod 700 "$BACKUP_DIR" # дамп = усі дані, включно з користувачами
chmod 755 "$BACKUP_METRICS_DIR" # Alloy читає метрики як непривілейований користувач

# Таймер і ручний запуск не повинні писати один файл одночасно.
exec 9>"$BACKUP_DIR/.lock"
flock -n 9 || die "another backup is running"

# ---- метрики (формат Prometheus textfile; запис атомарний: tmp + mv) ----
metrics_file="$BACKUP_METRICS_DIR/dwellio_backup.prom"
started_at=$(date +%s)

write_metrics() { # $1 = 1|0 (успіх останнього запуску)
    local ok="$1" tmp="$metrics_file.$$"
    {
        echo '# HELP dwellio_backup_last_run_success 1 if the last pg_dump backup run succeeded.'
        echo '# TYPE dwellio_backup_last_run_success gauge'
        echo "dwellio_backup_last_run_success $ok"
        echo '# HELP dwellio_backup_last_run_timestamp_seconds Unix time the last backup run finished.'
        echo '# TYPE dwellio_backup_last_run_timestamp_seconds gauge'
        echo "dwellio_backup_last_run_timestamp_seconds $(date +%s)"
        if [ "$ok" = 1 ]; then
            echo '# HELP dwellio_backup_last_success_timestamp_seconds Unix time of the last successful backup.'
            echo '# TYPE dwellio_backup_last_success_timestamp_seconds gauge'
            echo "dwellio_backup_last_success_timestamp_seconds $(date +%s)"
            echo '# HELP dwellio_backup_size_bytes Size of the last successful dump.'
            echo '# TYPE dwellio_backup_size_bytes gauge'
            echo "dwellio_backup_size_bytes $dump_size"
            echo '# HELP dwellio_backup_duration_seconds Duration of the last successful backup run.'
            echo '# TYPE dwellio_backup_duration_seconds gauge'
            echo "dwellio_backup_duration_seconds $(($(date +%s) - started_at))"
        elif [ -f "$metrics_file" ]; then
            # Невдача не стирає дані про останній успіх: інакше DwellioBackupStale не знав би, від чого рахувати.
            grep -E '^(# (HELP|TYPE) )?dwellio_backup_(last_success_timestamp_seconds|size_bytes|duration_seconds)' "$metrics_file" || true
        fi
    } >"$tmp"
    chmod 644 "$tmp"
    mv "$tmp" "$metrics_file"
}

# ---- транзакція зі снапшотом (coproc psql) ----
psql_pid=""
cleanup() {
    local rc=$?
    if [ -n "$psql_pid" ]; then
        exec {psql_in}>&- 2>/dev/null || true
        wait "$psql_pid" 2>/dev/null || true
    fi
    rm -f "${dump_tmp:-}" "${manifest_tmp:-}"
    if [ "$rc" -ne 0 ]; then
        write_metrics 0
        log "FAILED (exit $rc)"
    fi
}
trap cleanup EXIT

# Порожній бакет на сервері = тихо не бекапимо нікуди, крім того самого диска. Тому лише явний opt-out;
# перевірка — після trap, щоб помилка конфігу теж дала dwellio_backup_last_run_success 0.
if [ -z "$BACKUP_BUCKET" ] && [ "$BACKUP_LOCAL_ONLY" != 1 ]; then
    die "BACKUP_BUCKET is empty (set it in /etc/dwellio/backup.env or run with BACKUP_LOCAL_ONLY=1)"
fi

# Контейнер шукаємо за мітками Compose, а не через `docker compose`: тоді не потрібні ні compose.prod.yaml
# з .env.prod (інтерполяція DWELLIO_TAG), ні знання, з якого каталогу стек піднято.
cid=$(docker ps -q \
    --filter "label=com.docker.compose.project=$COMPOSE_PROJECT" \
    --filter "label=com.docker.compose.service=pgsql" \
    --filter "status=running")
[ -n "$cid" ] || die "pgsql container of compose project '$COMPOSE_PROJECT' is not running"

# Ім'я БД і користувача беремо зі змінних самого контейнера — у скрипті не потрібні ні .env.prod, ні пароль
# (pg_dump і psql ходять через локальний unix-сокет контейнера, у pg_hba він trust).
in_db() { docker exec -i "$cid" sh -c "$1"; }

ts=$(date -u +%Y%m%dT%H%M%SZ)
name="dwellio-$ts"
dump_file="$BACKUP_DIR/$name.dump"
manifest_file="$BACKUP_DIR/$name.manifest.json"
dump_tmp="$dump_file.part"
manifest_tmp="$manifest_file.part"

log "snapshot transaction (container ${cid:0:12})"
# shellcheck disable=SC2016 # $POSTGRES_* розкриває sh усередині контейнера, а не цей скрипт
coproc PSQL { in_db 'exec psql -X -q -A -t -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"'; }
# shellcheck disable=SC2153 # PSQL_PID створює coproc
psql_pid=$PSQL_PID
psql_in=${PSQL[1]}
echo 'BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY; SELECT pg_export_snapshot();' >&"${PSQL[1]}"
read -r -t 30 -u "${PSQL[0]}" snapshot || die "could not export snapshot"
[[ "$snapshot" =~ ^[0-9A-F-]+$ ]] || die "unexpected snapshot id: $snapshot"

# Маніфест — у тій самій транзакції (тобто з того самого снапшота, що й дамп). Запит в один рядок,
# бо відповідь psql читаємо рівно одним рядком (коментарі в .sql — лише цілими рядками).
# Через змінну, а не конвеєр: дескриптори coproc у підоболонках конвеєра недоступні.
manifest_sql=$(grep -v '^[[:space:]]*--' "$repo/scripts/sql/backup-manifest.sql" | tr '\n' ' ')
printf '%s\n' "$manifest_sql" >&"${PSQL[1]}"
read -r -t 120 -u "${PSQL[0]}" db_manifest || die "manifest query failed"

log "pg_dump --snapshot=$snapshot"
in_db "exec pg_dump -Fc --snapshot='$snapshot' -U \"\$POSTGRES_USER\" -d \"\$POSTGRES_DB\"" >"$dump_tmp"

echo 'COMMIT;' >&"${PSQL[1]}"
exec {psql_in}>&- # EOF для psql → сесія завершується
wait "$psql_pid" || die "psql session failed"
psql_pid=""

# Архів читається (TOC цілий, файл не обрізаний) — інакше це не бекап.
in_db 'exec pg_restore --list' <"$dump_tmp" >/dev/null || die "pg_restore --list rejected the dump"

dump_size=$(stat -c %s "$dump_tmp")
sha256=$(sha256sum "$dump_tmp" | cut -d' ' -f1)
git_sha=$(git -C "$repo" rev-parse --short=12 HEAD 2>/dev/null || echo unknown)

cat >"$manifest_tmp" <<JSON
{
  "file": "$name.dump",
  "created_at": "$(date -u +%FT%TZ)",
  "sha256": "$sha256",
  "size_bytes": $dump_size,
  "format": "pg_dump custom (-Fc)",
  "app_git_sha": "$git_sha",
  "database": $db_manifest
}
JSON

mv "$dump_tmp" "$dump_file"
mv "$manifest_tmp" "$manifest_file"
chmod 600 "$dump_file"
log "dump ok: $name.dump ($dump_size bytes, sha256 $sha256)"

# ---- S3 ----
if [ -n "$BACKUP_BUCKET" ]; then
    key_dir="$BACKUP_PREFIX/$(date -u +%Y/%m/%d)"
    # --checksum-algorithm SHA256: S3 сам перевіряє цілісність при прийомі (і зберігає контрольну суму).
    # Дамп першим, маніфест другим: наявність маніфесту в S3 = бекап завершено.
    aws s3 cp --only-show-errors --checksum-algorithm SHA256 \
        "$dump_file" "s3://$BACKUP_BUCKET/$key_dir/$name.dump"
    aws s3 cp --only-show-errors --checksum-algorithm SHA256 --content-type application/json \
        "$manifest_file" "s3://$BACKUP_BUCKET/$key_dir/$name.manifest.json"
    log "uploaded to s3://$BACKUP_BUCKET/$key_dir/"
else
    log "BACKUP_LOCAL_ONLY=1: upload skipped"
fi

# Локально тримаємо кілька останніх: швидкий restore без S3 і без прав на читання бакета.
# Сховище історії — S3 (lifecycle 30 днів), а не диск інстансу (gp3 20 ГБ).
# shellcheck disable=SC2012 # імена файлів генерує цей скрипт (без пробілів), а ls -t дає сортування за часом
ls -1t "$BACKUP_DIR"/dwellio-*.dump 2>/dev/null | tail -n +$((BACKUP_KEEP_LOCAL + 1)) | while read -r old; do
    rm -f "$old" "${old%.dump}.manifest.json"
done

write_metrics 1
log "done in $(($(date +%s) - started_at))s"
