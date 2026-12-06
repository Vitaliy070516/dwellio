#!/usr/bin/env bash
# Откат на останній УСПІШНИЙ деплой (День 21): викликає SSM-документ dwellio-deploy з action=rollback,
# коли CI бачить, що deploy.sh упав.
#   sudo /opt/dwellio/scripts/rollback.sh
#
# .deploy-history поповнюється лише після успішного deploy.sh, тож останній рядок — версія, яка
# точно піднімалась зеленою. Невдалий деплой туди не потрапляє.
#
# Відкотити ЗДОРОВИЙ, але поганий реліз — це звичайний deploy старішого SHA (SSM action=deploy).
# Міграції не відкочуються: вони мають бути сумісні з попередньою версією коду (expand → contract).
set -euo pipefail

cd "$(dirname "$0")/.."

last="$(tail -n 1 .deploy-history 2>/dev/null | awk '{print $2}')"
if [ -z "$last" ]; then
    echo "rollback: .deploy-history is empty — no successful deploy to return to" >&2
    exit 1
fi

echo "==> rollback to last successful deploy: $last"
git fetch --quiet origin
git checkout --quiet --detach "$last"
exec scripts/deploy.sh "$last"
