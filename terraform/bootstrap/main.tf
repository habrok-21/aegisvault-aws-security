# One-time, account-level bootstrap: remote Terraform state.
#
# This root has NO backend of its own — it runs with local state on purpose,
# so it can create the very first S3 bucket your other stacks will lock into.
# Run it once per account with scripts/bootstrap_state.sh (or by hand).
terraform {
  required_version = ">= 1.5.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

variable "region" {
  type        = string
  default     = "ap-south-1"
  description = "Region for the state bucket and lock table. The bucket region must match the `region` value in backend.hcl."
}

provider "aws" {
  region = var.region
}

data "aws_caller_identity" "current" {}

# ---------------------------------------------------------------------------
# 1. State bucket: versioned, encrypted, private, TLS-only.
#    force_destroy = false so a stray `terraform destroy` can never eat state.
# ---------------------------------------------------------------------------
resource "aws_s3_bucket" "tfstate" {
  bucket        = "aegisvault-tfstate-${data.aws_caller_identity.current.account_id}"
  force_destroy = false
}

resource "aws_s3_bucket_versioning" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "tfstate" {
  bucket                  = aws_s3_bucket.tfstate.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_policy" "tfstate_tls_only" {
  bucket = aws_s3_bucket.tfstate.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenyInsecureTransport"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource = [
        aws_s3_bucket.tfstate.arn,
        "${aws_s3_bucket.tfstate.arn}/*"
      ]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })
}

# ---------------------------------------------------------------------------
# 2. Lock table: two people running `terraform apply` at the same time →
#    the second one waits instead of corrupting state.
#    PAY_PER_REQUEST + free tier covers a lab/team indefinitely.
# ---------------------------------------------------------------------------
resource "aws_dynamodb_table" "tflocks" {
  name         = "aegisvault-tf-locks"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "LockID"

  attribute {
    name = "LockID"
    type = "S"
  }
}

output "state_bucket_name" {
  value = aws_s3_bucket.tfstate.bucket
}

output "lock_table_name" {
  value = aws_dynamodb_table.tflocks.name
}
