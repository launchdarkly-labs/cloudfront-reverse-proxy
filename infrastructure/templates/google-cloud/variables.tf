variable "name" {
  description = "Prefix for resource names. Must be unique in the project (up to 50 characters)."
  type        = string
  default     = "ld-proxy"

  # The longest name is "<name>-clientstream", and Google Cloud allows 63 characters.
  validation {
    condition     = can(regex("^[a-z]([a-z0-9-]{0,48}[a-z0-9])?$", var.name))
    error_message = "name must be 1-50 lowercase letters, numbers or hyphens, start with a letter and not end with a hyphen."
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

variable "certificate_id" {
  description = "ID of an existing global Certificate Manager certificate that covers domain_name (projects/<project>/locations/global/certificates/<name>). The module never changes or deletes it. Leave empty to have the module create a managed certificate that renews itself."
  type        = string
  default     = ""

  validation {
    condition     = var.certificate_id == "" || can(regex("^projects/[^/]+/locations/global/certificates/[^/]+$", var.certificate_id))
    error_message = "certificate_id must look like projects/<project>/locations/global/certificates/<name>."
  }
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

variable "stream_max_duration" {
  description = "Longest a stream can stay open, in seconds. This limits the whole stream, not the silence in it, unlike stream_read_timeout in the AWS and Azure modules. SDKs reconnect on their own when it ends. 86400 (24 hours) is the most Google Cloud allows."
  type        = number
  default     = 86400

  validation {
    condition     = var.stream_max_duration >= 1 && var.stream_max_duration <= 86400 && floor(var.stream_max_duration) == var.stream_max_duration
    error_message = "stream_max_duration must be a whole number of seconds from 1 to 86400."
  }
}

variable "labels" {
  description = "Labels for the resources that support them. created-by = launchdarkly-proxy is always added."
  type        = map(string)
  default     = {}
}
