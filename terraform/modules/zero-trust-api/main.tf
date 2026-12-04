variable "region" {
  type = string
}

variable "project_prefix" {
  type    = string
  default = "aegisvault"
}

variable "kms_key_arn" {
  type = string
}

variable "security_mode" {
  type    = string
  default = "vulnerable"
}

data "aws_caller_identity" "current" {}

# 1. KMS-Encrypted Runtime Secret
resource "aws_secretsmanager_secret" "api_secret" {
  name                    = "${var.project_prefix}/api-signing-secret-${substr(data.aws_caller_identity.current.account_id, 0, 6)}"
  kms_key_id              = var.kms_key_arn
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret_version" "api_secret_val" {
  secret_id     = aws_secretsmanager_secret.api_secret.id
  secret_string = jsonencode({ api_signing_key = "aegis-runtime-hmac-key-2026" })
}

# 2. Encrypted DynamoDB Table
resource "aws_dynamodb_table" "orders" {
  name         = "${var.project_prefix}-orders"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "order_id"

  attribute {
    name = "order_id"
    type = "S"
  }

  server_side_encryption {
    enabled     = true
    kms_key_arn = var.kms_key_arn
  }
}

# 3. Least-Privilege IAM Role for API Lambda
resource "aws_iam_role" "api_lambda_role" {
  name = "${var.project_prefix}-api-lambda-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "api_lambda_least_priv" {
  name = "${var.project_prefix}-api-least-privilege"
  role = aws_iam_role.api_lambda_role.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "CloudWatchLogsOnly"
        Effect   = "Allow"
        Action   = ["logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "arn:aws:logs:${var.region}:${data.aws_caller_identity.current.account_id}:log-group:/aws/lambda/${var.project_prefix}-orders-api:*"
      },
      {
        Sid      = "ScopedSecretReadOnly"
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue"]
        Resource = [aws_secretsmanager_secret.api_secret.arn]
      },
      {
        Sid      = "ScopedKmsDecryptOnly"
        Effect   = "Allow"
        Action   = ["kms:Decrypt", "kms:GenerateDataKey"]
        Resource = [var.kms_key_arn]
      },
      {
        Sid      = "ScopedDynamoOrdersOnly"
        Effect   = "Allow"
        Action   = ["dynamodb:GetItem", "dynamodb:PutItem"]
        Resource = [aws_dynamodb_table.orders.arn]
      }
    ]
  })
}

data "archive_file" "api_zip" {
  type        = "zip"
  source_file = "${path.module}/lambda_api.py"
  output_path = "${path.module}/lambda_api.zip"
}

resource "aws_lambda_function" "orders_api" {
  function_name    = "${var.project_prefix}-orders-api"
  role             = aws_iam_role.api_lambda_role.arn
  handler          = "lambda_api.handler"
  runtime          = "python3.12"
  filename         = data.archive_file.api_zip.output_path
  source_code_hash = data.archive_file.api_zip.output_base64sha256

  environment {
    variables = {
      ORDERS_TABLE   = aws_dynamodb_table.orders.name
      API_SECRET_ARN = aws_secretsmanager_secret.api_secret.arn
      SECURITY_MODE  = var.security_mode
    }
  }
}

# 4. API Gateway REST API + Edge WAFv2
resource "aws_api_gateway_rest_api" "api" {
  endpoint_configuration {
    types = ["REGIONAL"]
  }

  name = "${var.project_prefix}-zero-trust-api"
}

resource "aws_api_gateway_resource" "orders" {
  rest_api_id = aws_api_gateway_rest_api.api.id
  parent_id   = aws_api_gateway_rest_api.api.root_resource_id
  path_part   = "orders"
}

resource "aws_api_gateway_method" "get_orders" {
  rest_api_id   = aws_api_gateway_rest_api.api.id
  resource_id   = aws_api_gateway_resource.orders.id
  http_method   = "GET"
  authorization = "NONE"
}

resource "aws_api_gateway_integration" "lambda_int" {
  rest_api_id             = aws_api_gateway_rest_api.api.id
  resource_id             = aws_api_gateway_resource.orders.id
  http_method             = aws_api_gateway_method.get_orders.http_method
  integration_http_method = "POST"
  type                    = "AWS_PROXY"
  uri                     = aws_lambda_function.orders_api.invoke_arn
}

resource "aws_lambda_permission" "apigw_invoke" {
  statement_id  = "AllowAPIGatewayInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.orders_api.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_api_gateway_rest_api.api.execution_arn}/*/*"
}

resource "aws_api_gateway_deployment" "prod" {
  rest_api_id = aws_api_gateway_rest_api.api.id
  triggers = {
    redeployment = sha1(jsonencode([
      aws_api_gateway_resource.orders.id,
      aws_api_gateway_method.get_orders.id,
      aws_api_gateway_integration.lambda_int.id
    ]))
  }
  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_api_gateway_stage" "prod" {
  deployment_id = aws_api_gateway_deployment.prod.id
  rest_api_id   = aws_api_gateway_rest_api.api.id
  stage_name    = "prod"
}

resource "aws_wafv2_web_acl" "api_waf" {
  name  = "${var.project_prefix}-api-waf"
  scope = "REGIONAL"

  default_action {
    allow {}
  }

  rule {
    name     = "RateLimitBurstProtection"
    priority = 1
    action {
      block {}
    }
    statement {
      rate_based_statement {
        limit              = 100
        aggregate_key_type = "IP"
      }
    }
    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "AegisRateLimit"
      sampled_requests_enabled   = true
    }
  }

  visibility_config {
    cloudwatch_metrics_enabled = true
    metric_name                = "AegisApiWaf"
    sampled_requests_enabled   = true
  }
}

resource "aws_wafv2_web_acl_association" "api_waf_assoc" {
  resource_arn = aws_api_gateway_stage.prod.arn
  web_acl_arn  = aws_wafv2_web_acl.api_waf.arn
}

output "api_invoke_url" {
  value = "${aws_api_gateway_stage.prod.invoke_url}/orders"
}
output "api_lambda_role_arn" { value = aws_iam_role.api_lambda_role.arn }
