#!/usr/bin/env bash
# Перевірка scripts/fetch-secrets.sh без AWS (День 21): moto як мок SSM Parameter Store.
#   make secrets-test
#
# Той самий AWS CLI і той самий скрипт, що на сервері; відрізняється лише AWS_ENDPOINT_URL_SSM.
# Перевіряє: SecureString розшифровуються, чуже дерево (/dwellio/other) не потрапляє у файл,
# неправильне ім'я пропускається, файл — 600, без обов'язкового ключа — помилка і жодного файлу.
set -euo pipefail

cd "$(dirname "$0")/.."
net=dwellio-ssm-mock
out="$(mktemp -d)"
cleanup() {
    docker rm -f dwellio-moto >/dev/null 2>&1 || true
    docker network rm "$net" >/dev/null 2>&1 || true
    rm -rf "$out"
}
trap cleanup EXIT

docker network create "$net" >/dev/null
docker run -d --rm --name dwellio-moto --network "$net" motoserver/moto:5.1.22 >/dev/null

mock_env=(-e AWS_ACCESS_KEY_ID=test -e AWS_SECRET_ACCESS_KEY=test -e AWS_REGION=eu-north-1 -e AWS_ENDPOINT_URL_SSM=http://dwellio-moto:5000)
aws_cli() { docker run --rm --network "$net" "${mock_env[@]}" amazon/aws-cli:2.32.0 "$@"; }
fetch() {
    docker run --rm --network "$net" -u "$(id -u):$(id -g)" "${mock_env[@]}" \
        -v "$PWD/scripts:/s:ro" -v "$out:/out" --entrypoint bash amazon/aws-cli:2.32.0 /s/fetch-secrets.sh "$1"
}

for _ in $(seq 30); do aws_cli ssm describe-parameters >/dev/null 2>&1 && break; sleep 1; done

for k in APP_KEY DB_PASSWORD REDIS_PASSWORD RABBITMQ_PASSWORD REVERB_APP_KEY REVERB_APP_SECRET GRAFANA_ADMIN_PASSWORD EXPORTER_DB_PASSWORD; do
    aws_cli ssm put-parameter --name "/dwellio/prod/$k" --type SecureString --value "value-of-$k" >/dev/null
done
aws_cli ssm put-parameter --name /dwellio/prod/bad-name --type String --value x >/dev/null
aws_cli ssm put-parameter --name /dwellio/other/LEAK --type SecureString --value leak >/dev/null

fail() { echo "FAIL: $*" >&2; exit 1; }

echo "==> happy path"
fetch /out/secrets.env
f="$out/secrets.env"
[ "$(stat -c %a "$f")" = 600 ] || fail "mode is $(stat -c %a "$f"), expected 600"
grep -qx "DB_PASSWORD='value-of-DB_PASSWORD'" "$f" || fail "SecureString not decrypted"
! grep -q LEAK "$f" || fail "parameter outside /dwellio/prod leaked"
! grep -q bad-name "$f" || fail "invalid env name not skipped"
[ "$(grep -c '^[A-Z]' "$f")" = 8 ] || fail "expected 8 secrets"

echo "==> missing required key"
aws_cli ssm delete-parameter --name /dwellio/prod/EXPORTER_DB_PASSWORD
if fetch /out/partial.env 2>/dev/null; then fail "missing key did not fail"; fi
[ ! -e "$out/partial.env" ] || fail "partial file left behind"

echo "PASSED: fetch-secrets.sh"
