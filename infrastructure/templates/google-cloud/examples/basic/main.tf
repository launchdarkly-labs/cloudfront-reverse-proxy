# A root configuration that calls the proxy module. Copy this directory into your own repository and change
# source to "github.com/launchdarkly-labs/cloudfront-reverse-proxy//infrastructure/templates/google-cloud?ref=<tag>".

terraform {
  required_version = ">= 1.7"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 6.0, < 9.0"
    }
  }

  # Keep state somewhere shared and locked rather than on one machine.
  # backend "gcs" {
  #   bucket = "my-terraform-state"
  #   prefix = "ld-proxy"
  # }
}

provider "google" {
  project = var.project_id
}

module "proxy" {
  source = "../.."

  name           = var.name
  domain_name    = var.domain_name
  certificate_id = var.certificate_id

  # Route groups. For server-side SDKs only, set client_side_routes = false and server_side_routes = true.
  client_side_routes   = var.client_side_routes
  server_side_routes   = var.server_side_routes
  observability_routes = var.observability_routes
}

variable "project_id" {
  description = "Google Cloud project to deploy to."
  type        = string
}

variable "name" {
  description = "Prefix for resource names. Must be unique in the project."
  type        = string
  default     = "ld-proxy"
}

variable "domain_name" {
  description = "Domain for the proxy, such as flags.example.com."
  type        = string
}

variable "certificate_id" {
  description = "Existing Certificate Manager certificate, or empty to create a managed one."
  type        = string
  default     = ""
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
  description = "DNS records to create at your DNS provider"
  value       = module.proxy.dns_records
}
