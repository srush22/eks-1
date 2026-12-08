output "cluster_name" { value = module.eks.cluster_name }
output "vpc_id" { value = module.vpc.vpc_id }
output "ecr_repository_url" { value = aws_ecr_repository.orders_api.repository_url }
output "redis_endpoint" { value = aws_elasticache_replication_group.redis.primary_endpoint_address }
output "alerts_topic_arn" { value = aws_sns_topic.alerts.arn }
output "jenkins_agent_role_arn" { value = module.jenkins_agent_irsa.iam_role_arn }
output "lb_controller_role_arn" { value = module.lb_controller_irsa.iam_role_arn }
output "dashboard_url" {
  value = "https://${var.region}.console.aws.amazon.com/cloudwatch/home?region=${var.region}#dashboards:name=${aws_cloudwatch_dashboard.orders.dashboard_name}"
}
output "configure_kubectl" {
  value = "aws eks update-kubeconfig --name ${module.eks.cluster_name} --region ${var.region}"
}

# ---------- Database ----------
output "rds_address" { value = aws_db_instance.postgres.address }
output "rds_secret_arn" { value = aws_db_instance.postgres.master_user_secret[0].secret_arn }
output "orders_api_role_arn" { value = module.orders_api_irsa.iam_role_arn }

# ---------- DNS / TLS ----------
output "acm_certificate_arn" {
  value = one(aws_acm_certificate_validation.main[*].certificate_arn)
}
output "external_dns_role_arn" {
  value = one(module.external_dns_irsa[*].iam_role_arn)
}
output "hosted_zone_id" { value = local.zone_id }
output "hosted_zone_name_servers" {
  description = "Only for a newly created zone: set these as the domain's name servers at your registrar"
  value       = try(aws_route53_zone.main[0].name_servers, [])
}
output "api_url" { value = local.dns_enabled ? "https://${local.api_fqdn}" : "" }
output "jenkins_url" { value = local.dns_enabled ? "https://${local.jenkins_fqdn}" : "" }
