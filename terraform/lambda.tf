# ---------- packaging ----------
data "archive_file" "alarm_notifier" {
  type        = "zip"
  source_dir  = "${path.module}/../lambdas/alarm_notifier"
  output_path = "${path.module}/.build/alarm_notifier.zip"
}

data "archive_file" "ecr_cleanup" {
  type        = "zip"
  source_dir  = "${path.module}/../lambdas/ecr_cleanup"
  output_path = "${path.module}/.build/ecr_cleanup.zip"
}

data "aws_iam_policy_document" "lambda_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

# ---------- alarm_notifier ----------
resource "aws_iam_role" "alarm_notifier" {
  name               = "${local.name}-alarm-notifier"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json
}

resource "aws_iam_role_policy_attachment" "alarm_notifier_logs" {
  role       = aws_iam_role.alarm_notifier.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_iam_role_policy" "alarm_notifier" {
  role = aws_iam_role.alarm_notifier.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["secretsmanager:GetSecretValue"], Resource = aws_secretsmanager_secret.alerting.arn },
      { Effect = "Allow", Action = ["dynamodb:PutItem"], Resource = aws_dynamodb_table.remediation_locks.arn },
      { Effect = "Allow", Action = ["cloudwatch:ListTagsForResource"], Resource = "*" },
      { Effect = "Allow", Action = ["sqs:SendMessage"], Resource = aws_sqs_queue.lambda_dlq.arn },
    ]
  })
}

resource "aws_sqs_queue" "lambda_dlq" {
  name                      = "${local.name}-lambda-dlq"
  message_retention_seconds = 1209600
  sqs_managed_sse_enabled   = true
}

resource "aws_lambda_function" "alarm_notifier" {
  function_name    = "${local.name}-alarm-notifier"
  role             = aws_iam_role.alarm_notifier.arn
  runtime          = "python3.12"
  handler          = "handler.lambda_handler"
  filename         = data.archive_file.alarm_notifier.output_path
  source_code_hash = data.archive_file.alarm_notifier.output_base64sha256
  timeout          = 30
  memory_size      = 128

  environment {
    variables = {
      SECRET_ID        = aws_secretsmanager_secret.alerting.name
      DEDUP_TABLE      = aws_dynamodb_table.remediation_locks.name
      COOLDOWN_SECONDS = "900"
    }
  }

  dead_letter_config { target_arn = aws_sqs_queue.lambda_dlq.arn }
  tracing_config { mode = "Active" }
}

resource "aws_cloudwatch_log_group" "alarm_notifier" {
  name              = "/aws/lambda/${aws_lambda_function.alarm_notifier.function_name}"
  retention_in_days = 30
}

resource "aws_lambda_permission" "sns" {
  statement_id  = "AllowSNSInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.alarm_notifier.function_name
  principal     = "sns.amazonaws.com"
  source_arn    = aws_sns_topic.alerts.arn
}

resource "aws_sns_topic_subscription" "alarm_notifier" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "lambda"
  endpoint  = aws_lambda_function.alarm_notifier.arn
}

# ---------- ecr_cleanup ----------
resource "aws_iam_role" "ecr_cleanup" {
  name               = "${local.name}-ecr-cleanup"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json
}

resource "aws_iam_role_policy_attachment" "ecr_cleanup_logs" {
  role       = aws_iam_role.ecr_cleanup.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_iam_role_policy" "ecr_cleanup" {
  role = aws_iam_role.ecr_cleanup.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["ecr:DescribeImages", "ecr:BatchDeleteImage"], Resource = aws_ecr_repository.orders_api.arn },
      {
        Effect   = "Allow"
        Action   = ["ssm:GetParametersByPath"]
        Resource = "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter/orders-api*"
      },
      {
        Effect    = "Allow"
        Action    = ["cloudwatch:PutMetricData"]
        Resource  = "*"
        Condition = { StringEquals = { "cloudwatch:namespace" = "OrdersApi/Platform" } }
      },
    ]
  })
}

resource "aws_lambda_function" "ecr_cleanup" {
  function_name    = "${local.name}-ecr-cleanup"
  role             = aws_iam_role.ecr_cleanup.arn
  runtime          = "python3.12"
  handler          = "handler.lambda_handler"
  filename         = data.archive_file.ecr_cleanup.output_path
  source_code_hash = data.archive_file.ecr_cleanup.output_base64sha256
  timeout          = 120
  memory_size      = 256

  environment {
    variables = {
      REPOSITORIES            = aws_ecr_repository.orders_api.name
      KEEP_LAST               = tostring(var.ecr_keep_last)
      DRY_RUN                 = tostring(var.ecr_cleanup_dry_run)
      DEPLOYED_TAG_PARAM_PATH = "/orders-api/"
    }
  }
  tracing_config { mode = "Active" }
}

resource "aws_cloudwatch_log_group" "ecr_cleanup" {
  name              = "/aws/lambda/${aws_lambda_function.ecr_cleanup.function_name}"
  retention_in_days = 30
}

# Every day at 02:30 IST (21:00 UTC)
resource "aws_cloudwatch_event_rule" "ecr_cleanup" {
  name                = "${local.name}-ecr-cleanup"
  schedule_expression = "cron(0 21 * * ? *)"
}

resource "aws_cloudwatch_event_target" "ecr_cleanup" {
  rule = aws_cloudwatch_event_rule.ecr_cleanup.name
  arn  = aws_lambda_function.ecr_cleanup.arn
}

resource "aws_lambda_permission" "events" {
  statement_id  = "AllowEventBridgeInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.ecr_cleanup.function_name
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.ecr_cleanup.arn
}
