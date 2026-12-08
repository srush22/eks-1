locals {
  app_log_group = "/aws/containerinsights/${local.cluster_name}/application"
  alb_enabled   = var.alb_arn_suffix != ""
  alarm_actions = [aws_sns_topic.alerts.arn]
}

# Container Insights writes here; managing it in Terraform lets us set retention.
resource "aws_cloudwatch_log_group" "application" {
  name              = local.app_log_group
  retention_in_days = 14
}

# ---------------- Log-based metrics ----------------
# App lines are JSON, Fluent Bit wraps them as {"log": "<json line>", "kubernetes": {...}}
resource "aws_cloudwatch_log_metric_filter" "app_errors" {
  name           = "orders-api-error-logs"
  log_group_name = aws_cloudwatch_log_group.application.name
  pattern        = "{ $.kubernetes.container_name = \"orders-api\" && $.log = \"*\\\"level\\\": \\\"ERROR\\\"*\" }"

  metric_transformation {
    name          = "AppErrorLogs"
    namespace     = "OrdersApi/App"
    value         = "1"
    default_value = "0"
  }
}

resource "aws_cloudwatch_log_metric_filter" "redis_unreachable" {
  name           = "orders-api-redis-unreachable"
  log_group_name = aws_cloudwatch_log_group.application.name
  pattern        = "{ $.kubernetes.container_name = \"orders-api\" && $.log = \"*redis not reachable*\" }"

  metric_transformation {
    name          = "RedisUnreachable"
    namespace     = "OrdersApi/App"
    value         = "1"
    default_value = "0"
  }
}

# ---------------- Alarms ----------------
resource "aws_cloudwatch_metric_alarm" "app_error_logs" {
  alarm_name          = "orders-api-${var.environment}-error-logs"
  alarm_description   = "More than 20 ERROR log lines in 5 minutes"
  namespace           = "OrdersApi/App"
  metric_name         = "AppErrorLogs"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 20
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "pod_restarts" {
  alarm_name          = "orders-api-${var.environment}-pod-restarts"
  alarm_description   = "orders-api containers are restarting (crash loop / OOM)"
  namespace           = "ContainerInsights"
  metric_name         = "pod_number_of_container_restarts"
  dimensions          = { ClusterName = local.cluster_name, Namespace = "orders-${var.environment}", PodName = "orders-api" }
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 3
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "node_cpu" {
  alarm_name          = "${local.cluster_name}-node-cpu-high"
  alarm_description   = "Cluster node CPU above 80% for 15 minutes; check HPA/Cluster capacity"
  namespace           = "ContainerInsights"
  metric_name         = "node_cpu_utilization"
  dimensions          = { ClusterName = local.cluster_name }
  statistic           = "Average"
  period              = 300
  evaluation_periods  = 3
  threshold           = 80
  comparison_operator = "GreaterThanThreshold"
  alarm_actions       = local.alarm_actions
}

# 5xx error RATE using metric math (count alone is misleading at different traffic levels).
# Tagged remediation=rollback: the alarm_notifier Lambda triggers the Jenkins rollback job.
resource "aws_cloudwatch_metric_alarm" "alb_5xx_rate" {
  count               = local.alb_enabled ? 1 : 0
  alarm_name          = "orders-api-${var.environment}-5xx-rate"
  alarm_description   = "Target 5xx rate above 5% for 3 of 5 minutes"
  evaluation_periods  = 5
  datapoints_to_alarm = 3
  threshold           = 5
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
  tags                = { remediation = "rollback" }

  metric_query {
    id          = "rate"
    expression  = "IF(requests > 20, 100 * errors / requests, 0)"
    label       = "5xx error rate (%)"
    return_data = true
  }
  metric_query {
    id = "errors"
    metric {
      namespace   = "AWS/ApplicationELB"
      metric_name = "HTTPCode_Target_5XX_Count"
      dimensions  = { LoadBalancer = var.alb_arn_suffix }
      period      = 60
      stat        = "Sum"
    }
  }
  metric_query {
    id = "requests"
    metric {
      namespace   = "AWS/ApplicationELB"
      metric_name = "RequestCount"
      dimensions  = { LoadBalancer = var.alb_arn_suffix }
      period      = 60
      stat        = "Sum"
    }
  }
}

resource "aws_cloudwatch_metric_alarm" "alb_latency_p95" {
  count               = local.alb_enabled ? 1 : 0
  alarm_name          = "orders-api-${var.environment}-latency-p95"
  alarm_description   = "p95 target response time above 800ms"
  namespace           = "AWS/ApplicationELB"
  metric_name         = "TargetResponseTime"
  dimensions          = { LoadBalancer = var.alb_arn_suffix }
  extended_statistic  = "p95"
  period              = 60
  evaluation_periods  = 5
  datapoints_to_alarm = 3
  threshold           = 0.8
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
}

# Page only when users are really affected: errors AND slowness together.
resource "aws_cloudwatch_composite_alarm" "service_degraded" {
  count             = local.alb_enabled ? 1 : 0
  alarm_name        = "orders-api-${var.environment}-service-degraded"
  alarm_description = "High 5xx rate and high latency at the same time"
  alarm_rule        = "ALARM(\"${aws_cloudwatch_metric_alarm.alb_5xx_rate[0].alarm_name}\") AND ALARM(\"${aws_cloudwatch_metric_alarm.alb_latency_p95[0].alarm_name}\")"
  alarm_actions     = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "lambda_errors" {
  for_each = {
    alarm_notifier = aws_lambda_function.alarm_notifier.function_name
    ecr_cleanup    = aws_lambda_function.ecr_cleanup.function_name
  }
  alarm_name          = "${each.value}-errors"
  alarm_description   = "Lambda ${each.value} is failing"
  namespace           = "AWS/Lambda"
  metric_name         = "Errors"
  dimensions          = { FunctionName = each.value }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
}

# ---------------- Logs Insights saved queries ----------------
resource "aws_cloudwatch_query_definition" "slow_requests" {
  name            = "orders-api/slowest-requests"
  log_group_names = [aws_cloudwatch_log_group.application.name]
  query_string    = <<-EOQ
    fields @timestamp, kubernetes.pod_name, log
    | filter kubernetes.container_name = "orders-api"
    | parse log '"path": "*", "status": *, "latency_ms": *}' as path, status, latency_ms
    | filter ispresent(latency_ms)
    | sort latency_ms desc
    | limit 50
  EOQ
}

resource "aws_cloudwatch_query_definition" "errors_by_path" {
  name            = "orders-api/5xx-by-path"
  log_group_names = [aws_cloudwatch_log_group.application.name]
  query_string    = <<-EOQ
    fields @timestamp, log
    | filter kubernetes.container_name = "orders-api"
    | parse log '"path": "*", "status": *,' as path, status
    | filter status >= 500
    | stats count(*) as errors by path, bin(5m)
  EOQ
}

# ---------------- Dashboard ----------------
resource "aws_cloudwatch_dashboard" "orders" {
  dashboard_name = "orders-api-${var.environment}"
  dashboard_body = jsonencode({
    widgets = concat(
      [for w in [
        {
          type = "metric", x = 0, y = 0, width = 12, height = 6
          properties = {
            title = "Requests and 5xx", region = var.region, stat = "Sum", period = 60
            metrics = [
              ["AWS/ApplicationELB", "RequestCount", "LoadBalancer", var.alb_arn_suffix],
              [".", "HTTPCode_Target_5XX_Count", ".", ".", { color = "#d62728" }],
            ]
          }
        },
        {
          type = "metric", x = 12, y = 0, width = 12, height = 6
          properties = {
            title = "Latency p50 / p95 / p99", region = var.region, period = 60
            metrics = [
              ["AWS/ApplicationELB", "TargetResponseTime", "LoadBalancer", var.alb_arn_suffix, { stat = "p50" }],
              ["...", { stat = "p95" }],
              ["...", { stat = "p99" }],
            ]
          }
        },
      ] : w if local.alb_enabled],
      [
        {
          type = "metric", x = 0, y = 6, width = 8, height = 6
          properties = {
            title = "Pod CPU / memory (%)", region = var.region, stat = "Average", period = 60
            metrics = [
              ["ContainerInsights", "pod_cpu_utilization", "ClusterName", local.cluster_name, "Namespace", "orders-${var.environment}", "PodName", "orders-api"],
              [".", "pod_memory_utilization", ".", ".", ".", ".", ".", "."],
            ]
          }
        },
        {
          type = "metric", x = 8, y = 6, width = 8, height = 6
          properties = {
            title   = "Running pods (HPA)", region = var.region, stat = "Average", period = 60
            metrics = [["ContainerInsights", "service_number_of_running_pods", "ClusterName", local.cluster_name, "Namespace", "orders-${var.environment}", "Service", "orders-api"]]
          }
        },
        {
          type = "metric", x = 16, y = 6, width = 8, height = 6
          properties = {
            title = "App error logs / Redis failures", region = var.region, stat = "Sum", period = 300
            metrics = [
              ["OrdersApi/App", "AppErrorLogs"],
              [".", "RedisUnreachable"],
              ["OrdersApi/Platform", "EcrImagesDeleted"],
            ]
          }
        },
        {
          type = "log", x = 0, y = 12, width = 24, height = 6
          properties = {
            title = "Recent errors", region = var.region
            query = "SOURCE '${local.app_log_group}' | fields @timestamp, kubernetes.pod_name, log | filter kubernetes.container_name = 'orders-api' and log like /ERROR/ | sort @timestamp desc | limit 20"
            view  = "table"
          }
        },
        {
          type = "metric", x = 0, y = 18, width = 8, height = 6
          properties = {
            title = "RDS CPU (%) / connections", region = var.region, stat = "Average", period = 60
            metrics = [
              ["AWS/RDS", "CPUUtilization", "DBInstanceIdentifier", aws_db_instance.postgres.identifier],
              [".", "DatabaseConnections", ".", ".", { yAxis = "right" }],
            ]
          }
        },
        {
          type = "metric", x = 8, y = 18, width = 8, height = 6
          properties = {
            title = "RDS read/write latency (s)", region = var.region, stat = "Average", period = 60
            metrics = [
              ["AWS/RDS", "ReadLatency", "DBInstanceIdentifier", aws_db_instance.postgres.identifier],
              [".", "WriteLatency", ".", "."],
            ]
          }
        },
        {
          type = "metric", x = 16, y = 18, width = 8, height = 6
          properties = {
            title   = "Slow queries (>500ms)", region = var.region, stat = "Sum", period = 300
            metrics = [["OrdersApi/Database", "SlowQueries"]]
          }
        },
        {
          type = "alarm", x = 0, y = 24, width = 24, height = 4
          properties = {
            title = "Alarm status"
            alarms = concat(
              [aws_cloudwatch_metric_alarm.app_error_logs.arn, aws_cloudwatch_metric_alarm.pod_restarts.arn, aws_cloudwatch_metric_alarm.node_cpu.arn],
              [for a in aws_cloudwatch_metric_alarm.alb_5xx_rate : a.arn],
              [for a in aws_cloudwatch_metric_alarm.alb_latency_p95 : a.arn],
              [for a in aws_cloudwatch_metric_alarm.rds : a.arn],
            )
          }
        },
      ]
    )
  })
}
