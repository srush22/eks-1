output "cluster_name" { value = module.eks.cluster_name }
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
