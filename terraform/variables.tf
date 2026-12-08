variable "project" {
  type    = string
  default = "orders"
}

variable "environment" {
  type    = string
  default = "prod"
}

variable "region" {
  type    = string
  default = "ap-south-1"
}

variable "vpc_cidr" {
  type    = string
  default = "10.20.0.0/16"
}

variable "cluster_version" {
  type    = string
  default = "1.30"
}

variable "node_instance_types" {
  type    = list(string)
  default = ["t3.medium"]
}

variable "alert_email" {
  description = "Optional e-mail subscribed to the alerts topic"
  type        = string
  default     = ""
}

variable "alb_arn_suffix" {
  description = "ARN suffix of the ALB created by the AWS Load Balancer Controller (app/k8s-.../abc). Set after the first deploy to enable ALB alarms."
  type        = string
  default     = ""
}

variable "ecr_keep_last" {
  type    = number
  default = 15
}

variable "ecr_cleanup_dry_run" {
  type    = bool
  default = true
}

# ---------- Database ----------
variable "db_instance_class" {
  type    = string
  default = "db.t4g.micro"
}

variable "db_multi_az" {
  description = "Standby replica in a second AZ with automatic failover (doubles RDS cost)"
  type        = bool
  default     = false
}

variable "db_deletion_protection" {
  description = "Keep true for anything real; false lets `terraform destroy` remove the DB in a practice account"
  type        = bool
  default     = false
}

# ---------- DNS / TLS ----------
variable "domain_name" {
  description = "Domain you own, e.g. example.com. Empty disables Route53, ACM and ExternalDNS resources."
  type        = string
  default     = ""
}

variable "create_hosted_zone" {
  description = "true = create a new public hosted zone; false = use the zone Route53 created when you registered the domain"
  type        = bool
  default     = false
}
