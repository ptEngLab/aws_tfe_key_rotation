terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "5.81.0"
    }
  }
}
resource "aws_iam_role" "iam_for_lambda" {
  name                  = "lre_key_rotation_update_role"
  assume_role_policy    = data.aws_iam_policy_document.lambda_assume_role_policy.json
  force_detach_policies = true
  tags = { "Name" = "lre_key_rotation_update_role" }
}

resource "aws_iam_role_policy" "iam_role_policy_for_lambda" {
  name   = "lre_key_rotation_update_role_policy"
  role   = aws_iam_role.iam_for_lambda.name
  policy = data.aws_iam_policy_document.key_rotation_policy_iam_cw.json
}

data "aws_iam_policy" "lambda_vpc_access" {
  name = "AWSLambdaVPCAccessExecutionRole"
}

resource "aws_iam_role_policy_attachment" "iam_vpc_role_policy_for_lambda" {
  role       = aws_iam_role.iam_for_lambda.name
  policy_arn = data.aws_iam_policy.lambda_vpc_access.arn
}

resource "aws_ssm_parameter" "lre_client_id" {
  name  = "lre_client_id"
  type  = "String"
  value = var.lre_client_id
  tags = { "Environment" = "Prod", Application = "LRE" }
}

resource "aws_ssm_parameter" "lre_client_key" {
  name  = "lre_client_key"
  type  = "SecureString"
  value = var.lre_client_key
  tags = { "Environment" = "Prod", Application = "LRE" }
}

resource "aws_lambda_function" "lre_key_rotation_update" {
  filename         = "${path.module}/lre_key_rotation_update.zip"
  source_code_hash = data.archive_file.lre_key_rotation_update_zip.output_base64sha256
  function_name    = "iam_key_rotation_update_for_lre"
  description      = "Allows LRE to get updated access keys in every x days"
  role             = aws_iam_role.iam_for_lambda.arn
  handler          = "lre_key_rotation_update.lambda_handler"
  runtime          = "python3.13"
  timeout          = 60
  tags = { "Name" = "lre_key_rotation_update" }
  environment {
    variables = {
      iam_user_name    = var.lre_iam_user
      lre_hostname     = var.lre_hostname
      env1_create_key  = var.env1_create_key
      env2_disable_key = var.env2_disable_key
      env3_delete_key  = var.env3_delete_key
    }
  }
  layers = [aws_lambda_layer_version.lambda_requests_layer.arn]
  vpc_config {
    security_group_ids = [module.vpc-endpoints.vpc_endpoint_sg_id]
    subnet_ids = [for s in aws_subnet.lre_subnets : s.id]
  }
}

resource "aws_cloudwatch_event_rule" "cw_rule_iam_key_for_lre" {
  name        = "cw_rule_iam_key_rotation_for_lre"
  description = "Triggers the Lambda function everyday at 00:00 UTC to check if the access key needs to be rotated"
  schedule_expression = "cron(0 0 * * ? *)" # Every day at 00:00 UTC
  tags = { "Name" = "cw_rule_iam_key_for_lre" }
}

resource "aws_cloudwatch_event_target" "check_iam_key_for_lre" {
  arn  = aws_lambda_function.lre_key_rotation_update.arn
  rule = aws_cloudwatch_event_rule.cw_rule_iam_key_for_lre.name
}

resource "aws_lambda_permission" "allow_cloudwatch_to_invoke_lambda" {
  statement_id  = "AllowExecutionFromCloudWatch"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.lre_key_rotation_update.function_name
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.cw_rule_iam_key_for_lre.arn
}

resource "aws_lambda_layer_version" "lambda_requests_layer" {
  layer_name  = "requests_layer"
  compatible_runtimes = ["python3.13"]
  filename    = "${path.module}/lambda_layers/requests_layer.zip"
  source_code_hash = filebase64sha256("${path.module}/lambda_layers/requests_layer.zip")
  description = "A layer containing the requests library"
  compatible_architectures = ["x86_64", "arm64"]
}

variable "lre_hostname" {
  description = "The LRE hostname to be used in the Lambda function"
  type        = string
  default     = "api.linuxrewards.com"
}
variable "env1_create_key" {
  description = "Number of days after which a new access key is created"
  type        = string
  default     = "80"
}
variable "env2_disable_key" {
  description = "Number of days after which the old access key is disabled"
  type        = string
  default     = "85"
}
variable "env3_delete_key" {
  description = "Number of days after which the old access key is deleted"
  type        = string
  default     = "90"
}

variable "lre_client_id" {
  description = "The LRE client ID to be stored in SSM Parameter Store"
  type        = string
  default     = ""
}

variable "lre_client_key" {
  description = "The LRE client key to be stored in SSM Parameter Store"
  type        = string
  default     = ""
}

variable "lre_iam_user" {
  description = "The IAM user to be created for LRE and rotate keys"
  type        = string
  default     = "LRE"
}

data "aws_caller_identity" "current" {}

data "archive_file" "lre_key_rotation_update_zip" {
  type        = "zip"
  source_dir  = "${path.module}/lre_key_rotation_update/"
  output_path = "${path.module}/lre_key_rotation_update.zip"
}


data "aws_iam_policy_document" "key_rotation_policy_iam_cw" {
  statement {
    sid    = "AccessToIAMRoles"
    effect = "Allow"
    actions = [
      "iam:ListAccessKeys",
      "iam:DeleteAccessKey",
      "iam:CreateAccessKey",
      "iam:UpdateAccessKey",
      "iam:GetAccessKeyLastUsed"
    ]

    resources = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:user/${var.lre_iam_user}"]
  }

  statement {
    sid    = "AccessToSystemsManagerParameters"
    effect = "Allow"
    actions = [
      "ssm:GetParameter",
      "ssm:GetParameters",
      "ssm:GetParametersByPath"
    ]
    resources = [aws_ssm_parameter.lre_client_id.arn, aws_ssm_parameter.lre_client_key.arn]
  }
}


data "aws_iam_policy_document" "lambda_assume_role_policy" {
  statement {
    sid    = ""
    effect = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

