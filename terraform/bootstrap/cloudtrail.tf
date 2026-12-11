# Trail для алерту M3 (День 26). Без trail EventBridge НЕ отримує події «AWS API Call via CloudTrail»:
# «To record events with one of the CloudTrail detail-type values, you must enable a CloudTrail trail
# with logging» (EventBridge User Guide). Припущення Дня 25 «write-події йдуть у default bus без trail»
# виявилось хибним — наживо правило dwellio-m3-ec2 не спрацювало жодного разу (метрика TriggeredRules порожня).
#
# FinOps: перша копія management-подій у trail безкоштовна; платимо лише за S3 (кілька КБ на день,
# ≈ 300 PUT/день — у межах центів), тому лише регіон стеку, лише write-події, lifecycle 30 днів.
#
# Межі:
#   - Single-region: multi-region trail і глобальні події IAM живуть у us-east-1, а його блокує SCP керуючої
#     організації (акаунт «AWS Projects», ADR-007) — див. m3_iam_alerts.
#   - Бакет поза маскою dwellio-backups-*, на яку має права deployer, а дій cloudtrail:* у deployer немає:
#     скомпрометований Terraform/CI не вимкне trail і не зітре логи.

locals {
  audit_bucket = "dwellio-audit-${local.account}"
  trail_name   = "dwellio-audit"
  trail_arn    = "arn:${local.partition}:cloudtrail:${var.region}:${local.account}:trail/${local.trail_name}"
}

resource "aws_s3_bucket" "audit" {
  bucket = local.audit_bucket
}

resource "aws_s3_bucket_public_access_block" "audit" {
  bucket = aws_s3_bucket.audit.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "audit" {
  bucket = aws_s3_bucket.audit.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "audit" {
  bucket = aws_s3_bucket.audit.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "audit" {
  bucket = aws_s3_bucket.audit.id

  rule {
    id     = "expire-30d"
    status = "Enabled"

    filter {}

    expiration {
      days = 30
    }
  }
}

# Писати може лише сервіс CloudTrail і лише від нашого trail (aws:SourceArn — захист від confused deputy).
data "aws_iam_policy_document" "audit_bucket" {
  statement {
    sid       = "CloudTrailAclCheck"
    actions   = ["s3:GetBucketAcl"]
    resources = [aws_s3_bucket.audit.arn]

    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceArn"
      values   = [local.trail_arn]
    }
  }

  statement {
    sid       = "CloudTrailWrite"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.audit.arn}/AWSLogs/${local.account}/*"]

    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceArn"
      values   = [local.trail_arn]
    }
  }

  statement {
    sid       = "TlsOnly"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.audit.arn, "${aws_s3_bucket.audit.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "audit" {
  bucket = aws_s3_bucket.audit.id
  policy = data.aws_iam_policy_document.audit_bucket.json

  depends_on = [aws_s3_bucket_public_access_block.audit]
}

resource "aws_cloudtrail" "audit" {
  name           = local.trail_name
  s3_bucket_name = aws_s3_bucket.audit.id

  is_multi_region_trail         = false
  include_global_service_events = false
  enable_log_file_validation    = true # дайджести: видно, якщо хтось підмінив або видалив файл логу

  event_selector {
    read_write_type           = "WriteOnly"
    include_management_events = true
  }

  depends_on = [aws_s3_bucket_policy.audit]
}
