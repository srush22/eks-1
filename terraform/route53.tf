# DNS + TLS for the public endpoints (enabled when var.domain_name is set):
#   api.<domain>      -> ALB -> orders-api   (record created by ExternalDNS from the Ingress host)
#   jenkins.<domain>  -> ALB -> Jenkins
# ACM issues one certificate for both names, validated through Route53 DNS records.

locals {
  dns_enabled = var.domain_name != ""
  # exactly one of these lists has an element when DNS is enabled; null otherwise
  zone_id      = one(concat(aws_route53_zone.main[*].zone_id, data.aws_route53_zone.main[*].zone_id))
  api_fqdn     = "api.${var.domain_name}"
  jenkins_fqdn = "jenkins.${var.domain_name}"
}

resource "aws_route53_zone" "main" {
  count = local.dns_enabled && var.create_hosted_zone ? 1 : 0
  name  = var.domain_name
}

data "aws_route53_zone" "main" {
  count        = local.dns_enabled && !var.create_hosted_zone ? 1 : 0
  name         = var.domain_name
  private_zone = false
}

resource "aws_acm_certificate" "main" {
  count                     = local.dns_enabled ? 1 : 0
  domain_name               = local.api_fqdn
  subject_alternative_names = [local.jenkins_fqdn]
  validation_method         = "DNS"

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_route53_record" "cert_validation" {
  for_each = local.dns_enabled ? {
    for dvo in aws_acm_certificate.main[0].domain_validation_options : dvo.domain_name => {
      name   = dvo.resource_record_name
      type   = dvo.resource_record_type
      record = dvo.resource_record_value
    }
  } : {}

  zone_id         = local.zone_id
  name            = each.value.name
  type            = each.value.type
  records         = [each.value.record]
  ttl             = 60
  allow_overwrite = true
}

resource "aws_acm_certificate_validation" "main" {
  count                   = local.dns_enabled ? 1 : 0
  certificate_arn         = aws_acm_certificate.main[0].arn
  validation_record_fqdns = [for r in aws_route53_record.cert_validation : r.fqdn]
}

# ExternalDNS watches Ingresses and creates/updates Route53 records for their hosts.
module "external_dns_irsa" {
  count   = local.dns_enabled ? 1 : 0
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts-eks"
  version = "~> 5.46"

  role_name                     = "${local.name}-external-dns"
  attach_external_dns_policy    = true
  external_dns_hosted_zone_arns = ["arn:aws:route53:::hostedzone/${local.zone_id}"]
  oidc_providers = {
    main = {
      provider_arn               = module.eks.oidc_provider_arn
      namespace_service_accounts = ["external-dns:external-dns"]
    }
  }
}
