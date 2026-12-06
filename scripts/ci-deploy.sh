#!/usr/bin/env bash
# CD з CI (День 21): деплой образу <tag> на прод через SSM Run Command, откат при невдачі.
#   scripts/ci-deploy.sh <12-символьний git SHA>
#
# Облікові дані — OIDC, без жодного секрету в CI. Скрипту потрібні змінні оточення:
#   AWS_ROLE_ARN                — роль dwellio-ci-github / dwellio-ci-gitlab (terraform/bootstrap/ci_deploy.tf)
#   AWS_WEB_IDENTITY_TOKEN_FILE — файл з OIDC-токеном CI; AWS CLI сам робить AssumeRoleWithWebIdentity
#   AWS_REGION
# Ті самі кроки для GitHub Actions і GitLab CI — різниця лише в тому, звідки береться токен.
#
# Роль дозволяє рівно одне: SSM-документ dwellio-deploy на інстансі з тегом Name=dwellio-prod-app.
set -euo pipefail

TAG="${1:?usage: ci-deploy.sh <git-sha>}"
INSTANCE_NAME="${DEPLOY_INSTANCE_NAME:-dwellio-prod-app}"
TIMEOUT="${DEPLOY_TIMEOUT:-960}" # трохи більше за timeoutSeconds документа (900)

[[ "$TAG" =~ ^[0-9a-f]{7,40}$ ]] || { echo "bad tag: $TAG" >&2; exit 2; }

# Прод живе не завжди (FinOps: `terraform destroy` після демо). Немає сервера — немає чого деплоїти, це не помилка.
instance="$(aws ec2 describe-instances \
    --filters "Name=tag:Name,Values=$INSTANCE_NAME" "Name=instance-state-name,Values=running" \
    --query 'Reservations[].Instances[].InstanceId' --output text)"
if [ -z "$instance" ] || [ "$instance" = None ]; then
    echo "::notice::No running $INSTANCE_NAME — prod is stopped or destroyed, deploy skipped"
    exit 0
fi
echo "instance: $instance, tag: $TAG"

# run <action> → друкує вивід команди на сервері, повертає 0 лише при Success.
run() {
    local action="$1" id status deadline
    id="$(aws ssm send-command \
        --document-name dwellio-deploy \
        --instance-ids "$instance" \
        --parameters "{\"action\":[\"$action\"],\"tag\":[\"$TAG\"]}" \
        --comment "dwellio $action $TAG" \
        --query Command.CommandId --output text)"
    echo "==> $action: command $id"

    deadline=$((SECONDS + TIMEOUT))
    while :; do
        # Одразу після send-command виклик ще може відповісти InvocationDoesNotExist — це не помилка.
        status="$(aws ssm get-command-invocation --command-id "$id" --instance-id "$instance" \
            --query Status --output text 2>/dev/null || echo Pending)"
        case "$status" in
            Pending | InProgress | Delayed) ;;
            *) break ;;
        esac
        if [ "$SECONDS" -ge "$deadline" ]; then
            status=ClientTimeout
            break
        fi
        sleep 10
    done

    # SSM обрізає вивід до 24 000 символів — для deploy.sh цього досить (повний лог — на сервері в journald).
    aws ssm get-command-invocation --command-id "$id" --instance-id "$instance" \
        --query '[StandardOutputContent, StandardErrorContent]' --output text || true
    echo "==> $action: $status"
    [ "$status" = Success ]
}

if run deploy; then
    exit 0
fi

echo "::error::Deploy of $TAG failed — rolling back to the last successful release"
if run rollback; then
    echo "::warning::Rolled back. Prod runs the previous release; $TAG is NOT deployed"
else
    echo "::error::Rollback failed too — prod needs a human (docs/runbooks/first-deploy.md)"
fi
exit 1
