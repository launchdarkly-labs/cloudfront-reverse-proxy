output "proxy_url" {
  description = "URL to use in your LaunchDarkly SDK configuration"
  value       = "https://${var.domain_name}"
}

# The module never touches DNS: google_dns_record_set replaces an existing record without warning, and
# deletes it on destroy.
output "dns_records" {
  description = "DNS records to create at your DNS provider. Create the CNAME first and keep it: Google uses it to issue and renew the certificate. The A record sends traffic to the proxy."
  value = concat(
    [for a in google_certificate_manager_dns_authorization.this : {
      name  = a.dns_resource_record[0].name
      type  = a.dns_resource_record[0].type
      value = a.dns_resource_record[0].data
    }],
    [{ name = var.domain_name, type = "A", value = google_compute_global_address.this.address }],
  )
}
