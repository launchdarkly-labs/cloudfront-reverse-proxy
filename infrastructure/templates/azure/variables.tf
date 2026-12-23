variable "name" {
  description = "Name for the resources. Must be unique in the resource group (up to 50 characters)."
  type        = string
  default     = "ld-proxy"

  validation {
    condition     = can(regex("^[A-Za-z0-9]([A-Za-z0-9-]{0,48}[A-Za-z0-9])?$", var.name))
    error_message = "name must be 1-50 letters, numbers or hyphens, and start and end with a letter or number."
  }
}

variable "domain_name" {
  description = "Domain for the proxy, in lowercase (e.g. flags.example.com). Create the DNS records in the dns_records output yourself."
  type        = string

  validation {
    condition     = length(var.domain_name) <= 253 && can(regex("^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z][a-z0-9-]{0,61}[a-z0-9]$", var.domain_name))
    error_message = "domain_name must be a lowercase domain without https://, such as flags.example.com."
  }
}

variable "resource_group_name" {
  description = "Existing resource group for the proxy. The proxy uses its region. The module never changes or deletes the group."
  type        = string
}

variable "key_vault_secret_id" {
  description = "Key Vault secret ID of the certificate for domain_name, without a version (https://<vault>.vault.azure.net/secrets/<name>), so the gateway picks up renewals. The module never changes or deletes it."
  type        = string

  validation {
    condition     = can(regex("^https://[^/]+/secrets/[^/]+/?$", var.key_vault_secret_id))
    error_message = "key_vault_secret_id must be the certificate's secret ID without a version, such as https://example.vault.azure.net/secrets/flags."
  }
}

variable "identity_id" {
  description = "Resource ID of an existing user-assigned managed identity that can read the certificate's secret. The module never changes or deletes it."
  type        = string
}

variable "subnet_id" {
  description = "Resource ID of an existing subnet used only for Application Gateway, in the resource group's region. Leave empty to have the module create a virtual network (10.250.0.0/24) and subnet."
  type        = string
  default     = ""
}

variable "client_side_routes" {
  description = "Routes for client-side JavaScript SDKs (flags, streaming and events at clientsdk., clientstream. and events.launchdarkly.com)."
  type        = bool
  default     = true
}

variable "server_side_routes" {
  description = "Routes for server-side SDKs: polling (sdk.launchdarkly.com), streaming (stream.launchdarkly.com) and events (events.launchdarkly.com)."
  type        = bool
  default     = false
}

variable "observability_routes" {
  description = "Routes for the LaunchDarkly observability and session replay browser plugins (/v1/* and /observability)."
  type        = bool
  default     = true
}

variable "stream_read_timeout" {
  description = "Longest a stream can be silent, in seconds, before the gateway closes it. It must exceed LaunchDarkly's heartbeat interval. 240 is the most Azure allows for backends outside its network."
  type        = number
  default     = 240

  # The provider accepts more than Azure does.
  validation {
    condition     = var.stream_read_timeout >= 1 && var.stream_read_timeout <= 240 && floor(var.stream_read_timeout) == var.stream_read_timeout
    error_message = "stream_read_timeout must be a whole number of seconds from 1 to 240, Azure's limit for backends outside its network."
  }
}

variable "http2_enabled" {
  description = "Accept HTTP/2 from SDKs. Off by default, because Azure closes HTTP/2 connections after 180 seconds idle, and its docs don't say whether a quiet stream counts as idle. With it off, browsers allow about 6 connections to the proxy at once, across all tabs."
  type        = bool
  default     = false
}

variable "min_capacity" {
  description = "Fewest gateway instances to keep running. 2 keeps the proxy up if one instance fails; 0 costs less."
  type        = number
  default     = 2

  validation {
    condition     = var.min_capacity >= 0 && var.min_capacity <= 100 && floor(var.min_capacity) == var.min_capacity
    error_message = "min_capacity must be a whole number from 0 to 100."
  }
}

variable "max_capacity" {
  description = "Most gateway instances to scale out to."
  type        = number
  default     = 10

  validation {
    condition     = var.max_capacity >= 2 && var.max_capacity <= 125 && floor(var.max_capacity) == var.max_capacity
    error_message = "max_capacity must be a whole number from 2 to 125."
  }
}

variable "tags" {
  description = "Tags for the resources that support them. created-by = launchdarkly-proxy is always added."
  type        = map(string)
  default     = {}
}
