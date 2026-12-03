terraform {
  required_version = ">= 1.5.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = "ap-south-1"
}

variable "api_security_mode" {
  type    = string
  default = "hardened"
}

data "aws_caller_identity" "current" {}

module "landing_zone_kms" {
  source = "../../modules/landing-zone-kms"
  extra_decrypt_arns = [
    "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/aegisvault-api-lambda-role",
    "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/aegisvault-ir-responder-role"
  ]
}

module "zero_trust_api" {
  source        = "../../modules/zero-trust-api"
  kms_key_arn   = module.landing_zone_kms.kms_key_arn
  security_mode = var.api_security_mode
}

module "incident_response" {
  source            = "../../modules/incident-response"
  audit_bucket_name = module.landing_zone_kms.audit_bucket_name
  audit_bucket_arn  = module.landing_zone_kms.audit_bucket_arn
  kms_key_arn       = module.landing_zone_kms.kms_key_arn
}

output "kms_key_id" { value = module.landing_zone_kms.kms_key_id }
output "audit_bucket_name" { value = module.landing_zone_kms.audit_bucket_name }
output "api_invoke_url" { value = module.zero_trust_api.api_invoke_url }
output "compromised_test_role_arn" { value = module.incident_response.compromised_test_role_arn }
