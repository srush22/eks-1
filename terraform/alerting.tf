# Alarm -> SNS -> alarm_notifier Lambda -> Slack (+ Jenkins rollback for tagged alarms)

resource "aws_sns_topic" "alerts" {
  name              = "${local.name}-alerts"
  kms_master_key_id = "alias/aws/sns"
}

resource "aws_sns_topic_subscription" "email" {
  count     = var.alert_email == "" ? 0 : 1
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

# Slack webhook + Jenkins API token. Value is set out-of-band, never in Terraform state:
#   aws secretsmanager put-secret-value --secret-id orders-api/alerting --secret-string file://secret.json
resource "aws_secretsmanager_secret" "alerting" {
  name                    = "orders-api/alerting"
  recovery_window_in_days = 7
}

# Cooldown locks so a flapping alarm can't trigger repeated rollbacks
resource "aws_dynamodb_table" "remediation_locks" {
  name         = "orders-api-remediation-locks"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "alarm_name"

  attribute {
    name = "alarm_name"
    type = "S"
  }

  ttl {
    attribute_name = "expires_at"
    enabled        = true
  }

  point_in_time_recovery { enabled = true }
}
