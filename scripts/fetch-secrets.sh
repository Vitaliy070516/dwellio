#!/usr/bin/env bash
# Секрети з SSM Parameter Store → env-файл для `docker compose --env-file` (День 21).
#   scripts/fetch-secrets.sh /run/dwellio/secrets.env
#
# На сервері облікові дані дає роль інстансу через IMDSv2 (ssm:GetParametersByPath лише на /dwellio/prod/*).
# Файл — у /run (tmpfs): після перезавантаження його немає, на диск секрети не потрапляють. Контейнери
# після reboot підіймає Docker зі своєю збереженою конфігурацією, а наступний deploy.sh прочитає SSM знову.
#
# Перевірка без AWS: AWS_ENDPOINT_URL_SSM=http://localhost:5000 (moto) — scripts/test-fetch-secrets.sh.
set -euo pipefail

OUT="${1:?usage: fetch-secrets.sh <out-file>}"
SECRETS_PATH="${SECRETS_PATH:-/dwellio/prod}"
REQUIRED=(APP_KEY DB_PASSWORD REDIS_PASSWORD RABBITMQ_PASSWORD REVERB_APP_KEY REVERB_APP_SECRET GRAFANA_ADMIN_PASSWORD EXPORTER_DB_PASSWORD)

if [ -z "${AWS_REGION:-}" ] && [ -f /etc/dwellio/backup.env ]; then
    AWS_REGION="$(sed -n 's/^AWS_REGION=//p' /etc/dwellio/backup.env)"
    export AWS_REGION
fi

# Пагінацію (по 10 параметрів) CLI робить сам. Вивід — рядки "NAME<TAB>VALUE".
raw="$(aws ssm get-parameters-by-path --path "$SECRETS_PATH" --recursive --with-decryption \
    --query 'Parameters[].[Name,Value]' --output text)"

umask 077
tmp="$(mktemp "$(dirname "$OUT")/.secrets.XXXXXX")"
trap 'rm -f "$tmp"' EXIT

declare -A seen=()
while IFS=$'\t' read -r name value; do
    [ -n "$name" ] || continue
    key="${name##*/}"
    # Ім'я стає змінною оточення, значення — в одинарних лапках (compose читає їх буквально).
    [[ "$key" =~ ^[A-Z][A-Z0-9_]*$ ]] || { echo "skip $name: not an env var name" >&2; continue; }
    [[ "$value" != *"'"* && "$value" != *$'\n'* ]] || { echo "skip $key: value has a quote or newline" >&2; continue; }
    printf "%s='%s'\n" "$key" "$value" >>"$tmp"
    seen[$key]=1
done <<<"$raw"

missing=()
for k in "${REQUIRED[@]}"; do
    [ -n "${seen[$k]:-}" ] || missing+=("$k")
done
if [ ${#missing[@]} -gt 0 ]; then
    echo "missing in SSM $SECRETS_PATH: ${missing[*]} (terraform apply створює їх у terraform/envs/prod/secrets.tf)" >&2
    exit 1
fi

mv "$tmp" "$OUT"
trap - EXIT
# Лише імена — значення в лог не пишемо ніколи.
echo "secrets: ${#seen[@]} from $SECRETS_PATH → $OUT ($(printf '%s ' "${!seen[@]}" | tr ' ' '\n' | sort | tr '\n' ' '))"
