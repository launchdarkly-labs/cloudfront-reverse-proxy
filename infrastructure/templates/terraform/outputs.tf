output "distribution_id" {
  description = "CloudFront distribution ID"
  value       = aws_cloudfront_distribution.this.id
}

output "distribution_domain_name" {
  description = "CloudFront domain name"
  value       = aws_cloudfront_distribution.this.domain_name
}

output "certificate_arn" {
  description = "ACM certificate ARN (custom domain only): the one created, or certificate_arn"
  value       = local.own_certificate ? var.certificate_arn : (local.manage_dns ? aws_acm_certificate.this[0].arn : null)
}

output "hosted_zone_id" {
  description = "Route 53 hosted zone ID used (custom domain without certificate_arn only)"
  value       = local.manage_dns ? data.aws_route53_zone.this[0].zone_id : null
}

output "dns_record" {
  description = "With certificate_arn: the DNS record to create at your DNS provider, a CNAME from domain_name to the distribution. Null otherwise."
  value       = local.own_certificate ? { name = var.domain_name, type = "CNAME", value = aws_cloudfront_distribution.this.domain_name } : null
}

output "proxy_url" {
  description = "URL to use in your LaunchDarkly SDK configuration"
  value       = local.use_custom_domain ? "https://${var.domain_name}" : "https://${aws_cloudfront_distribution.this.domain_name}"
}
