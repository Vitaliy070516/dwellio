# Алерт на M3 (День 25). Межа least privilege з Дня 15: хто деплоїть — той може дістати секрети проду
# (user_data, новий інстанс із роллю сервера, trust ролі до чужого акаунта). IAM-ом це не закрити без
# AWS Organizations (SCP), тому — детективний контроль: кожна така дія = лист на alert_email.
#
# Як це працює без витрат:
#   - EventBridge отримує write-події CloudTrail (management events) на default bus лише за наявності trail
#     з логуванням (cloudtrail.tf, День 26: без нього правило мовчало). Перша копія management-подій —
#     безкоштовна; read-події (GetParameter) у правила зі станом ENABLED не потрапляють.
#   - IAM — глобальний сервіс: його події приходять лише в us-east-1, тому друге правило і другий топік там.
#   - SNS → email: 1 000 листів/міс у Free Tier; таких подій — одиниці на деплой.
#
# Чому тут, а не в envs/prod: bootstrap застосовує власник (dwellio-owner), а в deployer немає жодної дії
# events:* / sns:* — скомпрометований Terraform чи CI не вимкне алерт, що за ним стежить.
#
# Шум свідомо прийнятий: власний `make tf-apply` теж дає лист (RunInstances, PutRolePolicy). Лист має
# містити «хто і звідки», і читач порівнює з тим, чи деплоїв він сам. Неочікуваний лист → ранбук M3:
# відкликати сесії ролі (`aws iam put-role-policy … AWSRevokeOlderSessions`), перевірити trust і user_data.

provider "aws" {
  alias  = "us_east_1"
  region = "us-east-1"

  allowed_account_ids = [var.aws_account_id]

  default_tags {
    tags = {
      Project   = "dwellio"
      Stack     = "bootstrap"
      ManagedBy = "terraform"
    }
  }
}

locals {
  # Регіональні дії, через які deployer дістається до секретів або ролі сервера.
  m3_ec2_events = [
    "RunInstances",                         # новий інстанс із роллю сервера → читає SSM /dwellio/prod/*
    "ModifyInstanceAttribute",              # user_data наявного інстансу (і зміна типу — теж лист)
    "AssociateIamInstanceProfile",          # роль сервера на чужий інстанс
    "ReplaceIamInstanceProfileAssociation", # те саме через заміну
  ]

  # IAM (us-east-1): trust або права ролей, які переживуть відкликання сесії deployer.
  m3_iam_events = [
    "UpdateAssumeRolePolicy", # trust до чужого акаунта
    "CreateRole",
    "PutRolePolicy",
    "AttachRolePolicy",
    "AddRoleToInstanceProfile",
    "CreateOpenIDConnectProvider", # новий IdP = новий шлях у CI-роль
  ]

  # Читабельний лист замість сирого JSON події.
  m3_input_paths = {
    time   = "$.time"
    region = "$.region"
    event  = "$.detail.eventName"
    who    = "$.detail.userIdentity.arn"
    ip     = "$.detail.sourceIPAddress"
    agent  = "$.detail.userAgent"
    error  = "$.detail.errorCode"
  }
  m3_input_template = "\"[dwellio M3] <time> <event> (<region>) by <who> from <ip>, agent <agent>, errorCode <error>. Expected only during your own tf-apply or deploy. Otherwise: docs/runbooks/aws-account-setup.md, section M3.\""
}

# ---- Регіональна частина: EC2 ----

resource "aws_sns_topic" "security_alerts" {
  name = "dwellio-security-alerts"
}

resource "aws_sns_topic_subscription" "security_alerts_email" {
  topic_arn = aws_sns_topic.security_alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

resource "aws_cloudwatch_event_rule" "m3_ec2" {
  name        = "dwellio-m3-ec2"
  description = "M3: EC2 actions that give access to the server role and its secrets"

  event_pattern = jsonencode({
    source        = ["aws.ec2"]
    "detail-type" = ["AWS API Call via CloudTrail"]
    detail = {
      eventSource = ["ec2.amazonaws.com"]
      eventName   = local.m3_ec2_events
    }
  })
}

resource "aws_cloudwatch_event_target" "m3_ec2" {
  rule = aws_cloudwatch_event_rule.m3_ec2.name
  arn  = aws_sns_topic.security_alerts.arn

  input_transformer {
    input_paths    = local.m3_input_paths
    input_template = local.m3_input_template
  }
}

# Публікувати в топік може лише EventBridge і лише від нашого правила (aws:SourceArn).
data "aws_iam_policy_document" "security_alerts_publish" {
  statement {
    sid       = "EventBridgeM3Rule"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.security_alerts.arn]

    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com"]
    }

    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = [aws_cloudwatch_event_rule.m3_ec2.arn]
    }
  }
}

resource "aws_sns_topic_policy" "security_alerts" {
  arn    = aws_sns_topic.security_alerts.arn
  policy = data.aws_iam_policy_document.security_alerts_publish.json
}

# ---- Глобальна частина: IAM (події лише в us-east-1) ----
# Вимикається через var.m3_iam_alerts: в акаунті моделі «AWS Projects» (День 26) SCP керуючої організації AWS
# забороняє будь-які дії поза домашнім регіоном, зокрема в us-east-1 — тож правило на IAM-події там не створити.
# Регіональне правило EC2 вище працює; прогалину і компенсацію описано в docs/runbooks/aws-account-setup.md (M3).

locals {
  m3_iam_count = var.m3_iam_alerts ? 1 : 0
}


resource "aws_sns_topic" "security_alerts_global" {
  provider = aws.us_east_1
  count    = local.m3_iam_count
  name     = "dwellio-security-alerts"
}

resource "aws_sns_topic_subscription" "security_alerts_global_email" {
  provider  = aws.us_east_1
  count     = local.m3_iam_count
  topic_arn = aws_sns_topic.security_alerts_global[0].arn
  protocol  = "email"
  endpoint  = var.alert_email
}

resource "aws_cloudwatch_event_rule" "m3_iam" {
  provider    = aws.us_east_1
  count       = local.m3_iam_count
  name        = "dwellio-m3-iam"
  description = "M3: IAM changes to roles and trust that outlive a revoked deployer session"

  event_pattern = jsonencode({
    source        = ["aws.iam"]
    "detail-type" = ["AWS API Call via CloudTrail"]
    detail = {
      eventSource = ["iam.amazonaws.com"]
      eventName   = local.m3_iam_events
    }
  })
}

resource "aws_cloudwatch_event_target" "m3_iam" {
  provider = aws.us_east_1
  count    = local.m3_iam_count
  rule     = aws_cloudwatch_event_rule.m3_iam[0].name
  arn      = aws_sns_topic.security_alerts_global[0].arn

  input_transformer {
    input_paths    = local.m3_input_paths
    input_template = local.m3_input_template
  }
}

data "aws_iam_policy_document" "security_alerts_global_publish" {
  count = local.m3_iam_count

  statement {
    sid       = "EventBridgeM3Rule"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.security_alerts_global[0].arn]

    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com"]
    }

    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = [aws_cloudwatch_event_rule.m3_iam[0].arn]
    }
  }
}

resource "aws_sns_topic_policy" "security_alerts_global" {
  provider = aws.us_east_1
  count    = local.m3_iam_count
  arn      = aws_sns_topic.security_alerts_global[0].arn
  policy   = data.aws_iam_policy_document.security_alerts_global_publish[0].json
}
