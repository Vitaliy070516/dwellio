# CD (День 21): CI деплоїть через SSM Run Command — без SSH, без відкритого порту 22 і без жодного
# секрету в GitHub/GitLab. Облікові дані CI отримує через OIDC: короткоживучий токен від GitHub/GitLab
# обмінюється в STS на ключі ролі на ≤ 1 год.
#
# Чому тут, а не в envs/prod: OIDC-провайдер і ролі для CI — рівень акаунта (deployer не має права
# створювати ні провайдерів, ні ролей поза префіксом dwellio-prod-*), і вони мають пережити `destroy`
# прод-стеку: після нового `apply` CI одразу деплоїть без ручних кроків.
#
# Що може CI: запустити ОДИН SSM-документ (dwellio-deploy) на ОДНОМУ інстансі (тег Name) і прочитати
# результат. Довільну команду на сервері CI виконати не може — на відміну від AWS-RunShellScript.

locals {
  # owner@id/repo@id, якщо ID задано; інакше — старий формат owner/repo.
  github_sub_repository = var.github_repository_ids == null ? var.github_repository : format(
    "%s@%d/%s@%d",
    split("/", var.github_repository)[0], var.github_repository_ids.owner,
    split("/", var.github_repository)[1], var.github_repository_ids.repo,
  )
  deploy_instance_name = "${var.name_prefix}-app"
  deploy_document_arn  = "arn:${local.partition}:ssm:${var.region}:${local.account}:document/dwellio-deploy"
  oidc_audience        = "sts.amazonaws.com"
}

# ---------------------------------------------------------------------------------------------------
# SSM-документ: єдина «кнопка», яку CI може натиснути на сервері
# ---------------------------------------------------------------------------------------------------
resource "aws_ssm_document" "deploy" {
  name            = "dwellio-deploy"
  document_type   = "Command"
  document_format = "YAML"

  # allowedPattern — захист від ін'єкції: значення параметра підставляється в shell як є.
  content = <<-YAML
    schemaVersion: '2.2'
    description: Deploy a git SHA of Dwellio, or roll back to the last successful deploy
    parameters:
      action:
        type: String
        allowedValues: [deploy, rollback]
        default: deploy
      tag:
        type: String
        description: Full or short git SHA (image tag in GHCR)
        allowedPattern: '^[0-9a-f]{7,40}$'
        default: '0000000'
    mainSteps:
      - action: aws:runShellScript
        name: deploy
        inputs:
          timeoutSeconds: '900'
          workingDirectory: /opt/dwellio
          runCommand:
            - set -eu
            - if [ "{{ action }}" = rollback ]; then exec scripts/rollback.sh; fi
            # Спершу код потрібної версії, потім ЙОГО deploy.sh: bash читає скрипт по ходу виконання,
            # і checkout посеред роботи старого deploy.sh підмінив би йому решту файлу.
            - git fetch --quiet origin
            - git checkout --quiet --detach "{{ tag }}"
            - exec scripts/deploy.sh "{{ tag }}"
  YAML
}

# ---------------------------------------------------------------------------------------------------
# Права CI: ті самі для GitHub і GitLab
# ---------------------------------------------------------------------------------------------------
data "aws_iam_policy_document" "ci_deploy" {
  statement {
    sid       = "RunDeployDocument"
    actions   = ["ssm:SendCommand"]
    resources = [aws_ssm_document.deploy.arn]
  }

  # Інстанс — лише прод-сервер за тегом Name (ID змінюється з кожним `apply`, тег — ні).
  statement {
    sid       = "OnProdInstanceOnly"
    actions   = ["ssm:SendCommand"]
    resources = ["arn:${local.partition}:ec2:${var.region}:${local.account}:instance/*"]

    condition {
      test     = "StringEquals"
      variable = "ssm:resourceTag/Name"
      values   = [local.deploy_instance_name]
    }
  }

  # Читання результату й пошук інстансу. Ці дії не підтримують обмеження за ресурсом.
  statement {
    sid = "ReadResults"
    actions = [
      "ssm:GetCommandInvocation",
      "ssm:ListCommandInvocations",
      "ec2:DescribeInstances",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_policy" "ci_deploy" {
  name        = "dwellio-ci-deploy"
  description = "CI: run only the dwellio-deploy SSM document on the prod instance"
  policy      = data.aws_iam_policy_document.ci_deploy.json
}

# ---------------------------------------------------------------------------------------------------
# GitHub Actions
# ---------------------------------------------------------------------------------------------------
resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = [local.oidc_audience]
  # thumbprint_list не потрібен: для GitHub AWS перевіряє сертифікат через довірені CA.
}

data "aws_iam_policy_document" "github_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = [local.oidc_audience]
    }

    # Лише push у main цього репозиторію: ні PR (навіть з форку), ні інші гілки, ні інші репозиторії.
    # День 26 (наживо): GitHub видає sub з незмінними ID — repo:Owner@<id>/repo@<id>:ref:… — і старий формат
    # без ID STS відхиляв (AccessDenied у CloudTrail, userName показує справжній sub). ID захищають від
    # «воскресіння» імені: видалений і заново створений репозиторій з тим самим ім'ям має інший repo_id.
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${local.github_sub_repository}:ref:refs/heads/main"]
    }
  }
}

resource "aws_iam_role" "ci_github" {
  name                 = "dwellio-ci-github"
  description          = "GitHub Actions (main) deploys via SSM Run Command"
  assume_role_policy   = data.aws_iam_policy_document.github_trust.json
  max_session_duration = 3600
}

resource "aws_iam_role_policy_attachment" "ci_github" {
  role       = aws_iam_role.ci_github.name
  policy_arn = aws_iam_policy.ci_deploy.arn
}

# ---------------------------------------------------------------------------------------------------
# GitLab CI (опційно: лише коли задано gitlab_project_path)
# ---------------------------------------------------------------------------------------------------
resource "aws_iam_openid_connect_provider" "gitlab" {
  count = var.gitlab_project_path == null ? 0 : 1

  url            = "https://gitlab.com"
  client_id_list = [local.oidc_audience]
}

data "aws_iam_policy_document" "gitlab_trust" {
  count = var.gitlab_project_path == null ? 0 : 1

  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.gitlab[0].arn]
    }

    condition {
      test     = "StringEquals"
      variable = "gitlab.com:aud"
      values   = [local.oidc_audience]
    }

    condition {
      test     = "StringEquals"
      variable = "gitlab.com:sub"
      values   = ["project_path:${var.gitlab_project_path}:ref_type:branch:ref:main"]
    }
  }
}

resource "aws_iam_role" "ci_gitlab" {
  count = var.gitlab_project_path == null ? 0 : 1

  name                 = "dwellio-ci-gitlab"
  description          = "GitLab CI (main, manual job) deploys via SSM Run Command"
  assume_role_policy   = data.aws_iam_policy_document.gitlab_trust[0].json
  max_session_duration = 3600
}

resource "aws_iam_role_policy_attachment" "ci_gitlab" {
  count = var.gitlab_project_path == null ? 0 : 1

  role       = aws_iam_role.ci_gitlab[0].name
  policy_arn = aws_iam_policy.ci_deploy.arn
}
