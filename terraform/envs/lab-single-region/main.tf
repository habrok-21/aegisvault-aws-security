terraform {
  required_version = ">= 1.5.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.0"
    }
  }

  # Remote state in S3 + DynamoDB locking, so a whole team shares one state
  # file and two simultaneous `terraform apply` runs can't corrupt it.
  # Run scripts/bootstrap_state.sh once per account, then:
  #   terraform init -backend-config=backend.hcl
  # (add -migrate-state the first time if you have a local terraform.tfstate)
  # CI uses `terraform init -backend=false`, which works with this empty block.
  backend "s3" {}
}

variable "region" {
  type    = string
  default = "ap-south-1"

  validation {
    condition     = can(regex("^[a-z]{2}-[a-z]+-[0-9]$", var.region))
    error_message = "Use a region name like ap-south-1, eu-west-1, or us-east-1."
  }
}

provider "aws" {
  region = var.region
}

variable "api_security_mode" {
  type    = string
  default = "hardened"
}

# Prefix for every resource name. Keep the default ("aegisvault") for the
# first stack. If you deploy a second stack in the SAME account (e.g. another
# region), give it a unique prefix like "aegisvault-eu" — S3 bucket names and
# IAM role names are global, so a second stack with the default prefix would
# collide with the first. The posture scanner reads the same value from the
# AEGISVAULT_PREFIX environment variable.
variable "name_prefix" {
  type    = string
  default = "aegisvault"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{2,30}$", var.name_prefix))
    error_message = "Use 3-30 lowercase letters, digits and hyphens (e.g. aegisvault-eu)."
  }
}

data "aws_caller_identity" "current" {}

module "landing_zone_kms" {
  source         = "../../modules/landing-zone-kms"
  project_prefix = var.name_prefix
}

module "zero_trust_api" {
  source         = "../../modules/zero-trust-api"
  project_prefix = var.name_prefix
  kms_key_arn    = module.landing_zone_kms.kms_key_arn
  security_mode  = var.api_security_mode
  region         = var.region
}

module "incident_response" {
  source            = "../../modules/incident-response"
  project_prefix    = var.name_prefix
  audit_bucket_name = module.landing_zone_kms.audit_bucket_name
  audit_bucket_arn  = module.landing_zone_kms.audit_bucket_arn
  kms_key_arn       = module.landing_zone_kms.kms_key_arn
  region            = var.region
}

# The full key policy lives here, NOT inside aws_kms_key, so Terraform can only
# write it AFTER every role it names already exists. This is what makes a fresh
# one-shot `terraform apply` succeed instead of failing with:
#   MalformedPolicyDocumentException: Policy contains one or more invalid principals
resource "aws_kms_key_policy" "aegis_full" {
  key_id = module.landing_zone_kms.kms_key_id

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
        Principal = { AWS = module.landing_zone_kms.kms_admin_role_arn }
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
        Principal = { AWS = module.landing_zone_kms.kms_admin_role_arn }
        Action    = ["kms:Encrypt", "kms:Decrypt", "kms:ReEncrypt*", "kms:GenerateDataKey*"]
        Resource  = "*"
      },
      {
        Sid    = "AllowWorkloadCryptographicUseOnly"
        Effect = "Allow"
        Principal = { AWS = [
          module.landing_zone_kms.workload_role_arn,
          module.zero_trust_api.api_lambda_role_arn,
          module.incident_response.ir_lambda_role_arn
        ] }
        Action   = ["kms:Encrypt", "kms:Decrypt", "kms:ReEncrypt*", "kms:GenerateDataKey*", "kms:DescribeKey"]
        Resource = "*"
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

output "kms_key_id" { value = module.landing_zone_kms.kms_key_id }
output "audit_bucket_name" { value = module.landing_zone_kms.audit_bucket_name }
output "api_invoke_url" { value = module.zero_trust_api.api_invoke_url }
output "compromised_test_role_arn" { value = module.incident_response.compromised_test_role_arn }
output "ir_dlq_url" { value = module.incident_response.ir_dlq_url }
output "ir_dlq_arn" { value = module.incident_response.ir_dlq_arn }
