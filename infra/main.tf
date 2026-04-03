terraform {
  required_version = ">= 1.5"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

locals {
  common_tags = {
    App        = var.app_name
    Env        = var.environment
    Owner      = var.owner
    CostCenter = var.cost_center
    ManagedBy  = "terraform"
  }
  name_prefix = "${var.app_name}-${var.environment}"
}

# ─────────────────────────────────────────
# KMS Customer Managed Key for S3
# ─────────────────────────────────────────
resource "aws_kms_key" "s3_cmk" {
  description             = "CMK for ${local.name_prefix} S3 buckets"
  deletion_window_in_days = 14
  enable_key_rotation     = true
  tags                    = merge(local.common_tags, { Name = "${local.name_prefix}-s3-cmk" })

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "AllowRootAccountFull"
        Effect = "Allow"
        Principal = { AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root" }
        Action   = "kms:*"
        Resource = "*"
      },
      {
        Sid    = "AllowDatabricksJobRoleEncryptDecrypt"
        Effect = "Allow"
        Principal = { AWS = aws_iam_role.databricks_job.arn }
        Action   = ["kms:GenerateDataKey", "kms:Decrypt"]
        Resource = "*"
      }
    ]
  })
}

resource "aws_kms_alias" "s3_cmk" {
  name          = "alias/${local.name_prefix}-s3"
  target_key_id = aws_kms_key.s3_cmk.key_id
}

# ─────────────────────────────────────────
# S3 — Landing bucket (raw CSVs)
# ─────────────────────────────────────────
resource "aws_s3_bucket" "landing" {
  bucket        = "${local.name_prefix}-landing-${data.aws_caller_identity.current.account_id}"
  force_destroy = false
  tags          = merge(local.common_tags, { Name = "${local.name_prefix}-landing", DataTier = "raw" })
}

resource "aws_s3_bucket_public_access_block" "landing" {
  bucket                  = aws_s3_bucket.landing.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "landing" {
  bucket = aws_s3_bucket.landing.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.s3_cmk.arn
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_versioning" "landing" {
  bucket = aws_s3_bucket.landing.id
  versioning_configuration { status = "Enabled" }
}

resource "aws_s3_bucket_lifecycle_configuration" "landing" {
  bucket = aws_s3_bucket.landing.id
  rule {
    id     = "transition-and-expire-raw"
    status = "Enabled"
    filter { prefix = "" }

    transition {
      days          = var.raw_retention_days
      storage_class = "STANDARD_IA"
    }
    expiration { days = var.raw_expire_days }

    noncurrent_version_expiration { noncurrent_days = 7 }
  }
}

resource "aws_s3_bucket_policy" "landing" {
  bucket = aws_s3_bucket.landing.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "DenyNonTLS"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource  = ["${aws_s3_bucket.landing.arn}", "${aws_s3_bucket.landing.arn}/*"]
        Condition = { Bool = { "aws:SecureTransport" = "false" } }
      },
      {
        Sid       = "AllowDatabricksJobRoleRead"
        Effect    = "Allow"
        Principal = { AWS = aws_iam_role.databricks_job.arn }
        Action    = ["s3:GetObject", "s3:ListBucket"]
        Resource  = ["${aws_s3_bucket.landing.arn}", "${aws_s3_bucket.landing.arn}/*"]
      }
    ]
  })
}

# ─────────────────────────────────────────
# S3 — Curated bucket (Delta/Parquet)
# ─────────────────────────────────────────
resource "aws_s3_bucket" "curated" {
  bucket        = "${local.name_prefix}-curated-${data.aws_caller_identity.current.account_id}"
  force_destroy = false
  tags          = merge(local.common_tags, { Name = "${local.name_prefix}-curated", DataTier = "curated" })
}

resource "aws_s3_bucket_public_access_block" "curated" {
  bucket                  = aws_s3_bucket.curated.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "curated" {
  bucket = aws_s3_bucket.curated.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.s3_cmk.arn
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_versioning" "curated" {
  bucket = aws_s3_bucket.curated.id
  versioning_configuration { status = "Enabled" }
}

resource "aws_s3_bucket_lifecycle_configuration" "curated" {
  bucket = aws_s3_bucket.curated.id
  rule {
    id     = "ia-after-90-days"
    status = "Enabled"
    filter { prefix = "" }
    transition {
      days          = 90
      storage_class = "STANDARD_IA"
    }
    noncurrent_version_expiration { noncurrent_days = 30 }
  }
}

resource "aws_s3_bucket_policy" "curated" {
  bucket = aws_s3_bucket.curated.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "DenyNonTLS"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource  = ["${aws_s3_bucket.curated.arn}", "${aws_s3_bucket.curated.arn}/*"]
        Condition = { Bool = { "aws:SecureTransport" = "false" } }
      },
      {
        Sid       = "AllowDatabricksJobRoleWrite"
        Effect    = "Allow"
        Principal = { AWS = aws_iam_role.databricks_job.arn }
        Action    = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:ListBucket"]
        Resource  = ["${aws_s3_bucket.curated.arn}", "${aws_s3_bucket.curated.arn}/*"]
      }
    ]
  })
}

# ─────────────────────────────────────────
# IAM — Databricks Job Role (least privilege)
# ─────────────────────────────────────────
resource "aws_iam_role" "databricks_job" {
  name = "${local.name_prefix}-databricks-job-role"
  tags = local.common_tags

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_policy" "databricks_job" {
  name        = "${local.name_prefix}-databricks-job-policy"
  description = "Read raw landing, write curated, use KMS CMK"
  tags        = local.common_tags

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ReadLanding"
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:ListBucket"]
        Resource = [aws_s3_bucket.landing.arn, "${aws_s3_bucket.landing.arn}/*"]
      },
      {
        Sid      = "WriteCurated"
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:ListBucket"]
        Resource = [aws_s3_bucket.curated.arn, "${aws_s3_bucket.curated.arn}/*"]
      },
      {
        Sid      = "UseKMSCMK"
        Effect   = "Allow"
        Action   = ["kms:GenerateDataKey", "kms:Decrypt"]
        Resource = aws_kms_key.s3_cmk.arn
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "databricks_job" {
  role       = aws_iam_role.databricks_job.name
  policy_arn = aws_iam_policy.databricks_job.arn
}

resource "aws_iam_instance_profile" "databricks_job" {
  name = "${local.name_prefix}-databricks-job-instance-profile"
  role = aws_iam_role.databricks_job.name
  tags = local.common_tags
}

# ─────────────────────────────────────────
# IAM — CI/CD Role (plan/apply, no wildcard)
# ─────────────────────────────────────────
resource "aws_iam_role" "cicd" {
  name = "${local.name_prefix}-cicd-role"
  tags = local.common_tags

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:oidc-provider/token.actions.githubusercontent.com" }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringLike = { "token.actions.githubusercontent.com:sub" = "repo:r-varshney/sony-takehome:*" }
      }
    }]
  })
}

resource "aws_iam_policy" "cicd" {
  name        = "${local.name_prefix}-cicd-policy"
  description = "Minimal permissions for Terraform plan/apply in CI"
  tags        = local.common_tags

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "S3TerraformState"
        Effect = "Allow"
        Action = ["s3:GetObject", "s3:PutObject", "s3:ListBucket", "s3:DeleteObject"]
        Resource = [
          "arn:aws:s3:::${local.name_prefix}-tf-state",
          "arn:aws:s3:::${local.name_prefix}-tf-state/*"
        ]
      },
      {
        Sid    = "ManageDataPlatformResources"
        Effect = "Allow"
        Action = [
          "s3:CreateBucket", "s3:DeleteBucket", "s3:PutBucketPolicy", "s3:GetBucketPolicy",
          "s3:PutBucketVersioning", "s3:PutLifecycleConfiguration", "s3:PutEncryptionConfiguration",
          "s3:PutPublicAccessBlock", "s3:GetBucketTagging", "s3:PutBucketTagging",
          "kms:CreateKey", "kms:DescribeKey", "kms:GetKeyPolicy", "kms:PutKeyPolicy",
          "kms:CreateAlias", "kms:EnableKeyRotation", "kms:ScheduleKeyDeletion",
          "iam:CreateRole", "iam:DeleteRole", "iam:PutRolePolicy", "iam:AttachRolePolicy",
          "iam:DetachRolePolicy", "iam:GetRole", "iam:PassRole",
          "iam:CreateInstanceProfile", "iam:DeleteInstanceProfile",
          "iam:AddRoleToInstanceProfile", "iam:RemoveRoleFromInstanceProfile",
          "iam:CreatePolicy", "iam:DeletePolicy", "iam:GetPolicy", "iam:GetPolicyVersion",
          "budgets:ModifyBudget", "budgets:ViewBudget",
          "config:PutConfigRule", "config:DeleteConfigRule", "config:DescribeConfigRules"
        ]
        Resource = "*"
        Condition = {
          StringEquals = { "aws:RequestedRegion" = var.aws_region }
        }
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "cicd" {
  role       = aws_iam_role.cicd.name
  policy_arn = aws_iam_policy.cicd.arn
}

# ─────────────────────────────────────────
# AWS Budgets — alert at 80% of monthly threshold
# ─────────────────────────────────────────
resource "aws_budgets_budget" "monthly" {
  name         = "${local.name_prefix}-monthly-budget"
  budget_type  = "COST"
  limit_amount = tostring(var.monthly_budget_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  cost_filter {
    name   = "TagKeyValue"
    values = ["user:App$${var.app_name}"]
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 80
    threshold_type             = "PERCENTAGE"
    notification_type          = "FORECASTED"
    subscriber_email_addresses = [var.budget_alert_email]
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = [var.budget_alert_email]
  }
}

# ─────────────────────────────────────────
# AWS Config — guardrail: no public S3 buckets
# ─────────────────────────────────────────
resource "aws_config_config_rule" "s3_no_public_access" {
  name        = "${local.name_prefix}-s3-no-public-access"
  description = "Ensures S3 buckets have public access blocked"

  source {
    owner             = "AWS"
    source_identifier = "S3_BUCKET_PUBLIC_READ_PROHIBITED"
  }

  tags = local.common_tags
}

resource "aws_config_config_rule" "s3_no_public_write" {
  name        = "${local.name_prefix}-s3-no-public-write"
  description = "Ensures S3 buckets are not publicly writable"

  source {
    owner             = "AWS"
    source_identifier = "S3_BUCKET_PUBLIC_WRITE_PROHIBITED"
  }

  tags = local.common_tags
}

# ─────────────────────────────────────────
# Data sources
# ─────────────────────────────────────────
data "aws_caller_identity" "current" {}

# ─────────────────────────────────────────
# Outputs
# ─────────────────────────────────────────
output "landing_bucket_name" { value = aws_s3_bucket.landing.id }
output "curated_bucket_name" { value = aws_s3_bucket.curated.id }
output "kms_key_arn"         { value = aws_kms_key.s3_cmk.arn }
output "databricks_job_role_arn" { value = aws_iam_role.databricks_job.arn }
output "cicd_role_arn"       { value = aws_iam_role.cicd.arn }

# ─────────────────────────────────────────
# AWS Config — REQUIRED_TAGS guardrail
# Catches resources created outside Terraform that are missing mandatory tags
# ─────────────────────────────────────────
resource "aws_config_config_rule" "required_tags" {
  name        = "${local.name_prefix}-required-tags"
  description = "Ensures all S3 buckets and EC2 instances carry mandatory cost tags"

  source {
    owner             = "AWS"
    source_identifier = "REQUIRED_TAGS"
  }

  input_parameters = jsonencode({
    tag1Key   = "App"
    tag2Key   = "Env"
    tag3Key   = "Owner"
    tag4Key   = "CostCenter"
  })

  scope {
    compliance_resource_types = [
      "AWS::S3::Bucket",
      "AWS::EC2::Instance",
      "AWS::EC2::Volume"
    ]
  }

  tags = local.common_tags
}
