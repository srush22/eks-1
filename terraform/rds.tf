# Amazon RDS for PostgreSQL: the orders system of record.
# - Lives in isolated database subnets; only EKS nodes can reach 5432.
# - Master password is generated and stored by RDS in Secrets Manager (manage_master_user_password),
#   so it never appears in Terraform code or state. External Secrets syncs it into Kubernetes.
# - TLS enforced (rds.force_ssl), slow queries (>500ms) logged to CloudWatch.

resource "aws_security_group" "rds" {
  name        = "${local.name}-rds"
  description = "PostgreSQL from EKS nodes only"
  vpc_id      = module.vpc.vpc_id

  ingress {
    description     = "PostgreSQL from EKS worker nodes"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [module.eks.node_security_group_id]
  }
}

resource "aws_db_parameter_group" "postgres" {
  name   = "${local.name}-postgres16"
  family = "postgres16"

  parameter {
    name  = "rds.force_ssl"
    value = "1"
  }
  parameter {
    name  = "log_min_duration_statement"
    value = "500"
  }
  parameter {
    name  = "log_connections"
    value = "1"
  }
}

resource "aws_cloudwatch_log_group" "rds" {
  name              = "/aws/rds/instance/${local.name}-postgres/postgresql"
  retention_in_days = 14
}

data "aws_iam_policy_document" "rds_monitoring_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["monitoring.rds.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "rds_monitoring" {
  name               = "${local.name}-rds-monitoring"
  assume_role_policy = data.aws_iam_policy_document.rds_monitoring_assume.json
}

resource "aws_iam_role_policy_attachment" "rds_monitoring" {
  role       = aws_iam_role.rds_monitoring.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonRDSEnhancedMonitoringRole"
}

resource "aws_db_instance" "postgres" {
  identifier     = "${local.name}-postgres"
  engine         = "postgres"
  engine_version = "16"
  instance_class = var.db_instance_class

  allocated_storage     = 20
  max_allocated_storage = 100 # storage autoscaling
  storage_type          = "gp3"
  storage_encrypted     = true

  db_name                     = "orders"
  username                    = "orders_admin"
  manage_master_user_password = true

  db_subnet_group_name   = module.vpc.database_subnet_group_name
  vpc_security_group_ids = [aws_security_group.rds.id]
  publicly_accessible    = false
  multi_az               = var.db_multi_az
  parameter_group_name   = aws_db_parameter_group.postgres.name

  backup_retention_period    = 7
  backup_window              = "19:00-20:00" # 00:30-01:30 IST
  maintenance_window         = "sun:20:30-sun:21:30"
  auto_minor_version_upgrade = true
  copy_tags_to_snapshot      = true
  deletion_protection        = var.db_deletion_protection
  skip_final_snapshot        = !var.db_deletion_protection
  final_snapshot_identifier  = "${local.name}-postgres-final"

  enabled_cloudwatch_logs_exports = ["postgresql", "upgrade"]
  monitoring_interval             = 60
  monitoring_role_arn             = aws_iam_role.rds_monitoring.arn

  depends_on = [aws_cloudwatch_log_group.rds]
}

# ---------- RDS observability ----------
resource "aws_cloudwatch_log_metric_filter" "slow_queries" {
  name           = "orders-postgres-slow-queries"
  log_group_name = aws_cloudwatch_log_group.rds.name
  pattern        = "\"duration:\""

  metric_transformation {
    name          = "SlowQueries"
    namespace     = "OrdersApi/Database"
    value         = "1"
    default_value = "0"
  }
}

locals {
  rds_alarms = {
    cpu = {
      metric = "CPUUtilization", stat = "Average", op = "GreaterThanThreshold", threshold = 80
      desc   = "RDS CPU above 80% for 15 minutes"
    }
    storage = {
      metric = "FreeStorageSpace", stat = "Minimum", op = "LessThanThreshold", threshold = 2 * 1024 * 1024 * 1024
      desc   = "RDS free storage below 2 GiB"
    }
    memory = {
      metric = "FreeableMemory", stat = "Minimum", op = "LessThanThreshold", threshold = 100 * 1024 * 1024
      desc   = "RDS freeable memory below 100 MiB"
    }
    connections = {
      metric = "DatabaseConnections", stat = "Maximum", op = "GreaterThanThreshold", threshold = 80
      desc   = "RDS connections above 80 (check pod count x pool size)"
    }
  }
}

resource "aws_cloudwatch_metric_alarm" "rds" {
  for_each            = local.rds_alarms
  alarm_name          = "orders-${var.environment}-rds-${each.key}"
  alarm_description   = each.value.desc
  namespace           = "AWS/RDS"
  metric_name         = each.value.metric
  dimensions          = { DBInstanceIdentifier = aws_db_instance.postgres.identifier }
  statistic           = each.value.stat
  period              = 300
  evaluation_periods  = 3
  threshold           = each.value.threshold
  comparison_operator = each.value.op
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "slow_queries" {
  alarm_name          = "orders-${var.environment}-rds-slow-queries"
  alarm_description   = "More than 50 queries slower than 500ms in 5 minutes"
  namespace           = "OrdersApi/Database"
  metric_name         = "SlowQueries"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 50
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
}

# ---------- IRSA role for the orders-api pods ----------
# External Secrets authenticates as the orders-api ServiceAccount and may only read the DB secret.
module "orders_api_irsa" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts-eks"
  version = "~> 5.46"

  role_name        = "${local.name}-orders-api"
  role_policy_arns = { db_secret = aws_iam_policy.orders_api_db_secret.arn }
  oidc_providers = {
    main = {
      provider_arn               = module.eks.oidc_provider_arn
      namespace_service_accounts = ["orders-prod:orders-api", "orders-dev:orders-api"]
    }
  }
}

resource "aws_iam_policy" "orders_api_db_secret" {
  name = "${local.name}-orders-api-db-secret"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
      Resource = aws_db_instance.postgres.master_user_secret[0].secret_arn
    }]
  })
}
