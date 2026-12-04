variable "region" {
  type = string
}

variable "project_prefix" {
  type    = string
  default = "aegisvault"
}

variable "audit_bucket_name" {
  type = string
}

variable "audit_bucket_arn" {
  type = string
}

variable "kms_key_arn" {
  type = string
}

data "aws_caller_identity" "current" {}

# 1. Simulated Workload Role (Used to simulate credential compromise & privilege escalation)
resource "aws_iam_role" "compromised_test_role" {
  name = "${var.project_prefix}-compromised-test-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root" }
      Action    = "sts:AssumeRole"
    }]
  })
}

# Initial read-only S3 list permission (to prove role works BEFORE quarantine, and fails AFTER)
resource "aws_iam_role_policy" "test_role_baseline" {
  name = "${var.project_prefix}-baseline-access"
  role = aws_iam_role.compromised_test_role.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["s3:ListAllMyBuckets", "sts:GetCallerIdentity"]
      Resource = "*"
    }]
  })
}

# 2. Bucket Policy Allowing CloudTrail to Write Management Logs
resource "aws_s3_bucket_policy" "cloudtrail_audit_policy" {
  bucket = var.audit_bucket_name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "DenyInsecureHTTPRequests"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource  = [var.audit_bucket_arn, "${var.audit_bucket_arn}/*"]
        Condition = { Bool = { "aws:SecureTransport" = "false" } }
      },
      {
        Sid       = "AWSCloudTrailAclCheck"
        Effect    = "Allow"
        Principal = { Service = "cloudtrail.amazonaws.com" }
        Action    = "s3:GetBucketAcl"
        Resource  = var.audit_bucket_arn
      },
      {
        Sid       = "AWSCloudTrailWrite"
        Effect    = "Allow"
        Principal = { Service = "cloudtrail.amazonaws.com" }
        Action    = "s3:PutObject"
        Resource  = "${var.audit_bucket_arn}/cloudtrail/AWSLogs/${data.aws_caller_identity.current.account_id}/*"
        Condition = { StringEquals = { "s3:x-amz-acl" = "bucket-owner-full-control" } }
      }
    ]
  })
}

# 3. CloudTrail Trail Capturing Global IAM + Regional Control Plane Events
resource "aws_cloudtrail" "aegis_trail" {
  name                          = "${var.project_prefix}-control-plane-trail"
  s3_bucket_name                = var.audit_bucket_name
  s3_key_prefix                 = "cloudtrail"
  include_global_service_events = true
  is_multi_region_trail         = false
  enable_log_file_validation    = true
  depends_on                    = [aws_s3_bucket_policy.cloudtrail_audit_policy]
}

# 4. Incident Response Responder Lambda & Least-Privilege Quarantine Role
resource "aws_iam_role" "ir_lambda_role" {
  name = "${var.project_prefix}-ir-responder-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

# Dead-letter queue: EventBridge invokes this Lambda asynchronously, so if
# containment ever fails on every retry, the event lands here instead of
# vanishing. (SQS-managed encryption — free, no KMS key needed.)
resource "aws_sqs_queue" "ir_dlq" {
  name                      = "${var.project_prefix}-ir-dlq"
  message_retention_seconds = 1209600 # 14 days
  sqs_managed_sse_enabled   = true
}

resource "aws_iam_role_policy" "ir_lambda_policy" {
  name = "${var.project_prefix}-ir-containment-policy"
  role = aws_iam_role.ir_lambda_role.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "CloudWatchLogs"
        Effect   = "Allow"
        Action   = ["logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "arn:aws:logs:${var.region}:${data.aws_caller_identity.current.account_id}:log-group:/aws/lambda/${var.project_prefix}-ir-responder:*"
      },
      {
        Sid      = "SendFailedInvocationsToDLQ"
        Effect   = "Allow"
        Action   = ["sqs:SendMessage"]
        Resource = aws_sqs_queue.ir_dlq.arn
      },
      {
        Sid      = "QuarantineCompromisedRoleOnly"
        Effect   = "Allow"
        Action   = ["iam:PutRolePolicy"]
        Resource = aws_iam_role.compromised_test_role.arn
      },
      {
        Sid      = "WriteForensicsToAuditVault"
        Effect   = "Allow"
        Action   = ["s3:PutObject"]
        Resource = "${var.audit_bucket_arn}/forensics/*"
      },
      {
        Sid      = "EncryptForensicsWithCMK"
        Effect   = "Allow"
        Action   = ["kms:GenerateDataKey", "kms:Decrypt"]
        Resource = var.kms_key_arn
      }
    ]
  })
}

data "archive_file" "ir_zip" {
  type        = "zip"
  source_file = "${path.module}/ir_responder.py"
  output_path = "${path.module}/ir_responder.zip"
}

resource "aws_lambda_function" "ir_responder" {
  function_name    = "${var.project_prefix}-ir-responder"
  role             = aws_iam_role.ir_lambda_role.arn
  handler          = "ir_responder.handler"
  runtime          = "python3.12"
  timeout          = 15
  filename         = data.archive_file.ir_zip.output_path
  source_code_hash = data.archive_file.ir_zip.output_base64sha256

  environment {
    variables = {
      AUDIT_BUCKET        = var.audit_bucket_name
      MONITORED_ROLE_NAME = aws_iam_role.compromised_test_role.name
    }
  }

  # Asynchronous (EventBridge) invocations only: failed events go to the DLQ
  # after Lambda's 2 retries. depends_on is required because Lambda validates
  # the role's sqs:SendMessage permission when the function config is saved —
  # without it a fresh apply can fail with AccessDeniedException.
  dead_letter_config {
    target_arn = aws_sqs_queue.ir_dlq.arn
  }

  depends_on = [aws_iam_role_policy.ir_lambda_policy]
}

# 5. EventBridge Detection Rule for High-Risk IAM Privilege Escalation / Recon
resource "aws_cloudwatch_event_rule" "iam_escalation_rule" {
  name        = "${var.project_prefix}-detect-iam-escalation"
  description = "Triggers automated quarantine when monitored role attempts IAM privilege escalation or recon"

  event_pattern = jsonencode({
    source      = ["aws.iam"]
    detail-type = ["AWS API Call via CloudTrail"]
    detail = {
      eventSource = ["iam.amazonaws.com"]
      eventName   = ["AttachRolePolicy", "PutRolePolicy", "CreateAccessKey", "CreateUser", "ListUsers"]
    }
  })
}

resource "aws_cloudwatch_event_target" "ir_lambda_target" {
  rule      = aws_cloudwatch_event_rule.iam_escalation_rule.name
  target_id = "TriggerAegisIRLambda"
  arn       = aws_lambda_function.ir_responder.arn
}

resource "aws_lambda_permission" "allow_eventbridge" {
  statement_id  = "AllowExecutionFromEventBridge"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.ir_responder.function_name
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.iam_escalation_rule.arn
}

output "compromised_test_role_arn" { value = aws_iam_role.compromised_test_role.arn }
output "ir_lambda_name" { value = aws_lambda_function.ir_responder.function_name }
output "ir_lambda_role_arn" { value = aws_iam_role.ir_lambda_role.arn }
output "ir_dlq_url" { value = aws_sqs_queue.ir_dlq.url }
output "ir_dlq_arn" { value = aws_sqs_queue.ir_dlq.arn }
