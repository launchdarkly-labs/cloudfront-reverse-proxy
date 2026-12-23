output "proxy_url" {
  description = "URL to use in your LaunchDarkly SDK configuration"
  value       = "https://${var.domain_name}"
}

output "dns_records" {
  description = "DNS record to create at your DNS provider. Delete it before you destroy the proxy, because Azure can give the address to someone else."
  value       = [{ name = var.domain_name, type = "A", value = azurerm_public_ip.this.ip_address }]
}
