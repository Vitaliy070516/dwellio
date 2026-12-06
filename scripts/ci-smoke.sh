#!/usr/bin/env bash
# Прод-стек на щойно зібраних образах + smoke-тест (День 17, CI).
#   scripts/ci-smoke.sh <tag>      образи <prefix>-app:<tag> і <prefix>-web:<tag> мають бути в локальному Docker
#
# Порядок — як у deploy.sh: дані → міграції → застосунок. Тобто CI перевіряє не лише образи,
# а й те, що порожня БД мігрується новим образом і стек після цього стає healthy.
# Окремий compose-проєкт (dwellio-ci): `down -v` наприкінці не чіпає томів dwellio-prod.
# Fake AI ($0, без ключів): init-env-prod.sh сам ставить *_DRIVER=fake, коли ключа немає.
set -euo pipefail

TAG="${1:?usage: ci-smoke.sh <tag>}"
cd "$(dirname "$0")/.."

PREFIX="${DWELLIO_IMAGE_PREFIX:-ghcr.io/vitaliy070516/dwellio}"
export DWELLIO_IMAGE_PREFIX="$PREFIX" DWELLIO_TAG="$TAG"

# Без образу compose мовчки зібрав би або стягнув інший — і ми перевірили б не те, що публікуємо.
for target in app web; do
    docker image inspect "$PREFIX-$target:$TAG" >/dev/null || { echo "image $PREFIX-$target:$TAG not found" >&2; exit 1; }
done
version=$(docker image inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$PREFIX-app:$TAG" | sed -n 's/^APP_VERSION=//p')
[ "$version" = "$TAG" ] || { echo "APP_VERSION in image is '$version', expected '$TAG'" >&2; exit 1; }

# Існуючий .env.prod (машина розробника) не чіпаємо: init-env-prod.sh на ньому завершиться помилкою.
scripts/init-env-prod.sh localhost 8443

compose=(docker compose -p dwellio-ci -f compose.prod.yaml --env-file .env.prod --env-file .env.prod.secrets)

cleanup() {
    local code=$?
    trap - EXIT
    if [ "$code" -ne 0 ]; then
        echo "==> FAILED (exit $code): стан і логи контейнерів" >&2
        "${compose[@]}" ps -a >&2 || true
        "${compose[@]}" logs --no-color --tail=80 >&2 || true
    fi
    "${compose[@]}" down -v --remove-orphans >/dev/null 2>&1 || true
    rm -f .env.prod .env.prod.secrets
    exit "$code"
}
trap cleanup EXIT

echo "==> data services"
"${compose[@]}" up -d --wait --wait-timeout 180 pgsql redis rabbitmq

echo "==> migrations + RabbitMQ topology"
"${compose[@]}" run --rm app php artisan migrate --force
"${compose[@]}" run --rm app php artisan dwellio:rabbitmq-setup

echo "==> app"
"${compose[@]}" up -d --no-build --wait --wait-timeout 180

echo "==> seed"
"${compose[@]}" run --rm app php artisan db:seed --force
"${compose[@]}" run --rm app php artisan listings:reindex

echo "==> smoke"
scripts/smoke.sh https://localhost:8443

# Restore drill на кожному прогоні (День 20): бекап, який ніхто не відновлював, — лише надія. Тут дамп
# знято з живого стеку після smoke (є квартири, ембединги, оголошення) і відновлено в одноразову базу;
# зміна схеми, що ламає pg_restore (розширення, індекс), впаде в CI, а не в день аварії. S3 — ні (без ключів).
echo "==> backup + restore drill"
COMPOSE_PROJECT=dwellio-ci BACKUP_LOCAL_ONLY=1 BACKUP_DIR=backups/ci scripts/backup.sh
# shellcheck disable=SC2012 # імена генерує backup.sh, ls -t — найновіший
scripts/restore-drill.sh "$(ls -1t backups/ci/dwellio-*.dump | head -1)"

# М'яка зупинка: 0 = процес сам відреагував на свій сигнал (SIGQUIT у fpm, SIGTERM у Reverb і воркерів).
# 137 = Docker добив SIGKILL-ом після stop_grace_period, 131 = аварійна смерть від SIGQUIT (знахідка Дня 16).
echo "==> graceful stop"
"${compose[@]}" stop app reverb worker-embeddings worker-generation
for service in app reverb worker-embeddings worker-generation; do
    code=$(docker inspect -f '{{.State.ExitCode}}' "$("${compose[@]}" ps -aq "$service")")
    [ "$code" = 0 ] || { echo "$service stopped with exit code $code" >&2; exit 1; }
    echo "  $service: exit 0"
done
