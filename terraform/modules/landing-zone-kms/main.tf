data "aws_caller_identity" "current" {}

variable "project_prefix" {
  type    = string
  default = "aegisvault"
}

variable "extra_decrypt_arns" {
  type    = list(string)
  default = []
}

resource "aws_iam_role" "kms_admin" {
  name = "${var.project_prefix}-kms-admin-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role" "workload_role" {
  name = "${var.project_prefix}-workload-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_kms_key" "aegis_cmk" {
  description             = "AegisVault CMK enforcing Key Admin vs Workload Decrypt separation"
  deletion_window_in_days = 7
  enable_key_rotation     = true

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "AllowRootRecoveryOnly"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
      {
        Sid       = "AllowKeyAdministrationOnly"
        Effect    = "Allow"
        Principal = { AWS = aws_iam_role.kms_admin.arn }
        Action = [
          "kms:Create*", "kms:Describe*", "kms:Enable*", "kms:List*",
          "kms:Put*", "kms:Update*", "kms:Revoke*", "kms:Disable*",
          "kms:Get*", "kms:Delete*", "kms:ScheduleKeyDeletion", "kms:CancelKeyDeletion"
        ]
        Resource = "*"
      },
      {
        Sid       = "DenyKeyAdminFromDecryptingData"
        Effect    = "Deny"
        Principal = { AWS = aws_iam_role.kms_admin.arn }
        Action    = ["kms:Encrypt", "kms:Decrypt", "kms:ReEncrypt*", "kms:GenerateDataKey*"]
        Resource  = "*"
      },
      {
        Sid       = "AllowWorkloadCryptographicUseOnly"
        Effect    = "Allow"
        Principal = { AWS = concat([aws_iam_role.workload_role.arn], var.extra_decrypt_arns) }
        Action    = ["kms:Encrypt", "kms:Decrypt", "kms:ReEncrypt*", "kms:GenerateDataKey*", "kms:DescribeKey"]
        Resource  = "*"
      },
      {
        Sid       = "AllowCloudTrailEncryptLogs"
        Effect    = "Allow"
        Principal = { Service = "cloudtrail.amazonaws.com" }
        Action    = ["kms:GenerateDataKey*", "kms:DescribeKey"]
        Resource  = "*"
      }
    ]
  })
}

resource "aws_kms_alias" "aegis_cmk_alias" {
  name          = "alias/${var.project_prefix}-master-key"
  target_key_id = aws_kms_key.aegis_cmk.key_id
}

resource "aws_s3_bucket" "audit_vault" {
  bucket        = "${var.project_prefix}-audit-vault-${data.aws_caller_identity.current.account_id}"
  force_destroy = true
}

resource "aws_s3_bucket_versioning" "audit_vault_ver" {
  bucket = aws_s3_bucket.audit_vault.id
  versioning_configuration { status = "Enabled" }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "audit_vault_sse" {
  bucket = aws_s3_bucket.audit_vault.id
  rule {
    apply_server_side_encryption_by_default {
      kms_master_key_id = aws_kms_key.aegis_cmk.arn
      sse_algorithm     = "aws:kms"
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "audit_vault_pab" {
  bucket                  = aws_s3_bucket.audit_vault.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

output "kms_key_id" { value = aws_kms_key.aegis_cmk.key_id }
output "kms_key_arn" { value = aws_kms_key.aegis_cmk.arn }
output "audit_bucket_name" { value = aws_s3_bucket.audit_vault.bucket }
output "audit_bucket_arn" { value = aws_s3_bucket.audit_vault.arn }
