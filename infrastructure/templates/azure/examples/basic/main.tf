# A root configuration that calls the proxy module. Copy this directory into your own repository and change
# source to "github.com/launchdarkly-labs/cloudfront-reverse-proxy//infrastructure/templates/azure?ref=<tag>".

terraform {
  required_version = ">= 1.7"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = ">= 5.0, < 6.0"
    }
  }

  # Keep state somewhere shared and locked rather than on one machine.
  # backend "azurerm" {
  #   resource_group_name  = "my-terraform-state"
  #   storage_account_name = "myterraformstate"
  #   container_name       = "tfstate"
  #   key                  = "ld-proxy.tfstate"
  # }
}

# Set the subscription in the ARM_SUBSCRIPTION_ID environment variable.
provider "azurerm" {
  features {}
}

module "proxy" {
  source = "../.."

  name                = var.name
  domain_name         = var.domain_name
  resource_group_name = var.resource_group_name
  key_vault_secret_id = var.key_vault_secret_id
  identity_id         = var.identity_id

  # Route groups. For server-side SDKs only, set client_side_routes = false and server_side_routes = true.
  client_side_routes   = var.client_side_routes
  server_side_routes   = var.server_side_routes
  observability_routes = var.observability_routes
}

variable "name" {
  description = "Name for the resources. Must be unique in the resource group."
  type        = string
  default     = "ld-proxy"
}

variable "domain_name" {
  description = "Domain for the proxy, such as flags.example.com."
  type        = string
}

variable "resource_group_name" {
  description = "Existing resource group for the proxy."
  type        = string
}

variable "key_vault_secret_id" {
  description = "Key Vault secret ID of the certificate for domain_name, without a version."
  type        = string
}

variable "identity_id" {
  description = "Resource ID of a user-assigned managed identity that can read the certificate's secret."
  type        = string
}

variable "client_side_routes" {
  description = "Routes for client-side JavaScript SDKs."
  type        = bool
  default     = true
}

variable "server_side_routes" {
  description = "Routes for server-side SDKs."
  type        = bool
  default     = false
}

variable "observability_routes" {
  description = "Routes for the observability and session replay plugins."
  type        = bool
  default     = true
}

output "proxy_url" {
  description = "URL to use in your LaunchDarkly SDK configuration"
  value       = module.proxy.proxy_url
}

output "dns_records" {
  description = "DNS record to create at your DNS provider"
  value       = module.proxy.dns_records
}
