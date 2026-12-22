# A root configuration that calls the proxy module. Copy this directory into your own repository and
# change source to "github.com/launchdarkly-labs/cloudfront-reverse-proxy//infrastructure/templates/terraform?ref=<tag>".

terraform {
  required_version = ">= 1.7"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.11, < 7.0"
    }
  }

  # Keep state somewhere shared and locked rather than on one machine. use_lockfile needs Terraform 1.10.
  # backend "s3" {
  #   bucket       = "my-terraform-state"
  #   key          = "ld-cloudfront-proxy/terraform.tfstate"
  #   region       = "us-east-1"
  #   use_lockfile = true
  # }
}

# CloudFront only accepts ACM certificates from us-east-1.
provider "aws" {
  region = "us-east-1"

  default_tags {
    tags = var.tags
  }
}

module "proxy" {
  source = "../.."

  name            = var.name
  domain_name     = var.domain_name
  certificate_arn = var.certificate_arn

  # Route groups. For server-side SDKs only, set client_side_routes = false and server_side_routes = true.
  client_side_routes   = var.client_side_routes
  server_side_routes   = var.server_side_routes
  observability_routes = var.observability_routes
}

variable "name" {
  description = "Prefix for resource names. Must be unique in the account."
  type        = string
  default     = "ld-cloudfront-proxy"
}

variable "domain_name" {
  description = "Custom domain for the proxy, or empty to use the CloudFront domain."
  type        = string
  default     = ""
}

variable "certificate_arn" {
  description = "ACM certificate in us-east-1 for domain_name, for DNS outside Route 53. Create the CNAME in the dns_record output yourself."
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

variable "tags" {
  description = "Tags for every resource that supports them."
  type        = map(string)
  default     = {}
}

output "proxy_url" {
  description = "URL to use in your LaunchDarkly SDK configuration"
  value       = module.proxy.proxy_url
}

output "dns_record" {
  description = "With certificate_arn, the CNAME to create at your DNS provider"
  value       = module.proxy.dns_record
}
