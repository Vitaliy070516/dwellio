# Роль, під якою людина запускає terraform/envs/prod (День 21, замість IAM-користувача dwellio-tf).
#
# Чому роль, а не користувач: акаунт створено в новій моделі AWS «Projects». Людина входить через
# AWS Builder ID (MFA) і отримує в консолі роль managed/AccountFullAccessRole. Акаунт входить до
# організації, якою керує AWS, і її SCP забороняє IAM-користувачам консольний пароль
# (iam:GetLoginProfile → explicit deny). Тому `aws login` під IAM-користувачем неможливий, а access keys
# ми свідомо не створюємо. Схема:
#   Builder ID + MFA → `aws login` (profile dwellio-owner, повні права, лише bootstrap)
#     → sts:AssumeRole → dwellio-terraform-deployer (least privilege, profile dwellio-tf, щодня).
# Ключі тимчасові на кожному кроці, постійних облікових даних немає ніде.

data "aws_iam_policy_document" "deployer_trust" {
  statement {
    sid     = "OperatorOnly"
    actions = ["sts:AssumeRole"]

    # Принципал — свій акаунт, а звужує його умова на конкретну роль. Не пишемо роль прямо в Principal:
    # якщо AWS перестворить managed-роль, trust policy з ARN у Principal «зламається» в unique ID.
    principals {
      type        = "AWS"
      identifiers = ["arn:${local.partition}:iam::${local.account}:root"]
    }

    condition {
      test     = "ArnEquals"
      variable = "aws:PrincipalArn"
      values   = [var.operator_role_arn]
    }
  }

  # CloudTrail бачить, хто саме з людей узяв роль (ім'я сесії = sts:RoleSessionName з профілю CLI).
  statement {
    sid     = "SessionTagsForAudit"
    actions = ["sts:TagSession"]

    principals {
      type        = "AWS"
      identifiers = ["arn:${local.partition}:iam::${local.account}:root"]
    }

    condition {
      test     = "ArnEquals"
      variable = "aws:PrincipalArn"
      values   = [var.operator_role_arn]
    }
  }
}

resource "aws_iam_role" "deployer" {
  name                 = "dwellio-terraform-deployer"
  description          = "Least-privilege role for terraform/envs/prod, assumed from the operator (Builder ID) session"
  assume_role_policy   = data.aws_iam_policy_document.deployer_trust.json
  max_session_duration = 3600 # role chaining усе одно обмежує сесію годиною
}

resource "aws_iam_role_policy_attachment" "deployer" {
  role       = aws_iam_role.deployer.name
  policy_arn = aws_iam_policy.deployer.arn
}

resource "aws_iam_role_policy_attachment" "deployer_iam" {
  role       = aws_iam_role.deployer.name
  policy_arn = aws_iam_policy.deployer_iam.arn
}
