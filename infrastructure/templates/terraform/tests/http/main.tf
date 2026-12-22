# Sends requests through a deployed proxy, as the SDKs and observability plugins do. Used by
# integration.tftest.hcl. Each route group's checks run only when that group is on.

terraform {
  required_version = ">= 1.7"

  required_providers {
    http = {
      source  = "hashicorp/http"
      version = ">= 3.4"
    }
    external = {
      source  = "hashicorp/external"
      version = ">= 2.3"
    }
  }
}

variable "proxy_url" {
  type = string
}

variable "client_side_id" {
  type = string
}

variable "sdk_key" {
  description = "Server-side SDK key, for the server-side checks."
  type        = string
  default     = ""
  sensitive   = true
}

variable "context_key" {
  type = string
}

variable "client_side" {
  type    = bool
  default = true
}

variable "server_side" {
  type    = bool
  default = false
}

variable "observability" {
  type    = bool
  default = true
}

variable "stream_hold_seconds" {
  description = "How long to hold the /all and /eval streams open. Over 120 shows whether they outlive CloudFront's read timeout."
  type        = number
  default     = 300
}

variable "results_file" {
  description = "Optional file the stream probes append their timings to (no URLs or credentials)."
  type        = string
  default     = ""
}

locals {
  # The SDK sends the context as unpadded base64url.
  context = replace(replace(trimsuffix(base64encode(jsonencode({ kind = "user", key = var.context_key })), "="), "+", "-"), "/", "_")
  headers = { Origin = "https://proxy-test.example", Content-Type = "application/json" }
  # A new DNS name can take a minute to resolve everywhere, so retry before failing.
  retry = { attempts = 12, min_delay_ms = 10000 }

  client        = var.client_side ? 1 : 0
  server        = var.server_side ? 1 : 0
  observability = var.observability ? 1 : 0
}

# Client-side routes.

data "http" "poll" {
  count           = local.client
  url             = "${var.proxy_url}/sdk/evalx/${var.client_side_id}/contexts/${local.context}"
  request_headers = { Origin = local.headers.Origin }
  retry {
    attempts     = local.retry.attempts
    min_delay_ms = local.retry.min_delay_ms
  }
}

# Runtime Delivery Network (RDN, FDv2) polling.
data "http" "client_fdv2_poll" {
  count           = local.client
  url             = "${var.proxy_url}/sdk/poll/eval/${local.context}?auth=${var.client_side_id}"
  request_headers = { Origin = local.headers.Origin }
  depends_on      = [data.http.poll]
}

# The same with the SDK's usePost option: the context is in the body, not the URL.
data "http" "client_fdv2_poll_post" {
  count           = local.client
  url             = "${var.proxy_url}/sdk/poll/eval?auth=${var.client_side_id}"
  method          = "POST"
  request_headers = local.headers
  request_body    = jsonencode({ kind = "user", key = var.context_key })
  depends_on      = [data.http.poll]
}

data "http" "events" {
  count           = local.client
  url             = "${var.proxy_url}/events/bulk/${var.client_side_id}"
  method          = "POST"
  request_headers = local.headers
  request_body    = "[]"
  retry {
    attempts     = local.retry.attempts
    min_delay_ms = local.retry.min_delay_ms
  }
}

data "external" "client_stream" {
  count   = local.client
  program = ["python3", "${path.module}/sse_probe.py"]
  query = {
    url          = "${var.proxy_url}/eval/${var.client_side_id}/${local.context}"
    hold_seconds = tostring(var.stream_hold_seconds)
    label        = "client /eval"
    results_file = var.results_file
  }
  depends_on = [data.http.poll]
}

# FDv2 client-side streaming used to fall into /sdk/* and its 30s timeout. Held past 30s.
data "external" "client_fdv2_stream" {
  count   = local.client
  program = ["python3", "${path.module}/sse_probe.py"]
  query = {
    url          = "${var.proxy_url}/sdk/stream/eval/${local.context}?auth=${var.client_side_id}"
    hold_seconds = "45"
    label        = "client /sdk/stream/eval (FDv2)"
    results_file = var.results_file
  }
  depends_on = [data.http.poll]
}

# Server-side routes. The SDK key goes in Authorization, as the server-side SDKs send it.

data "http" "server_poll" {
  count           = local.server
  url             = "${var.proxy_url}/sdk/latest-all"
  request_headers = { Authorization = var.sdk_key, User-Agent = "GoClient/7.0.0", X-LaunchDarkly-Tags = "application-id/proxy-integration-test" }
  retry {
    attempts     = local.retry.attempts
    min_delay_ms = local.retry.min_delay_ms
  }
}

# The same request again: it must reach LaunchDarkly again, not come from CloudFront's cache.
data "http" "server_poll_again" {
  count           = local.server
  url             = "${var.proxy_url}/sdk/latest-all"
  request_headers = { Authorization = var.sdk_key }
  depends_on      = [data.http.server_poll]
}

# Without the SDK key, the same URL must be refused, not served from a cached copy.
data "http" "server_poll_no_auth" {
  count      = local.server
  url        = "${var.proxy_url}/sdk/latest-all"
  depends_on = [data.http.server_poll_again]
}

data "http" "server_fdv2_poll" {
  count           = local.server
  url             = "${var.proxy_url}/sdk/poll"
  request_headers = { Authorization = var.sdk_key }
  depends_on      = [data.http.server_poll]
}

data "http" "server_events" {
  count           = local.server
  url             = "${var.proxy_url}/bulk"
  method          = "POST"
  request_headers = { Authorization = var.sdk_key, Content-Type = "application/json", X-LaunchDarkly-Event-Schema = "4", X-LaunchDarkly-Payload-ID = uuid() }
  request_body    = "[]"
  depends_on      = [data.http.server_poll]
}

data "external" "server_stream" {
  count   = local.server
  program = ["python3", "${path.module}/sse_probe.py"]
  query = {
    url           = "${var.proxy_url}/all"
    authorization = var.sdk_key
    hold_seconds  = tostring(var.stream_hold_seconds)
    label         = "server /all"
    results_file  = var.results_file
  }
  depends_on = [data.http.server_poll]
}

data "external" "server_fdv2_stream" {
  count   = local.server
  program = ["python3", "${path.module}/sse_probe.py"]
  query = {
    url           = "${var.proxy_url}/sdk/stream"
    authorization = var.sdk_key
    hold_seconds  = "45"
    label         = "server /sdk/stream (FDv2)"
    results_file  = var.results_file
  }
  depends_on = [data.http.server_poll]
}

# Observability routes.

data "http" "otlp" {
  count           = local.observability
  url             = "${var.proxy_url}/v1/traces"
  method          = "POST"
  request_headers = local.headers
  request_body    = jsonencode({ resourceSpans = [] })
  retry {
    attempts     = local.retry.attempts
    min_delay_ms = local.retry.min_delay_ms
  }
}

data "http" "observability" {
  count           = local.observability
  url             = "${var.proxy_url}/observability"
  method          = "POST"
  request_headers = local.headers
  request_body    = jsonencode({ query = "{ __typename }" })
  retry {
    attempts     = local.retry.attempts
    min_delay_ms = local.retry.min_delay_ms
  }
}

output "poll" {
  value = one([for d in data.http.poll : { status = d.status_code, headers = d.response_headers, body = d.response_body }])
}

output "client_fdv2_poll" {
  value = one([for d in data.http.client_fdv2_poll : { status = d.status_code }])
}

output "client_fdv2_poll_post" {
  value = one([for d in data.http.client_fdv2_poll_post : { status = d.status_code }])
}

output "events" {
  value = one([for d in data.http.events : { status = d.status_code, headers = d.response_headers }])
}

output "client_stream" {
  value = one(data.external.client_stream[*].result)
}

output "client_fdv2_stream" {
  value = one(data.external.client_fdv2_stream[*].result)
}

output "server_poll" {
  value = one([for d in data.http.server_poll : { status = d.status_code, x_cache = lookup(d.response_headers, "X-Cache", ""), has_flags = can(jsondecode(d.response_body).flags) }])
}

output "server_poll_again" {
  value = one([for d in data.http.server_poll_again : { status = d.status_code, x_cache = lookup(d.response_headers, "X-Cache", "") }])
}

output "server_poll_no_auth" {
  value = one([for d in data.http.server_poll_no_auth : { status = d.status_code, x_cache = lookup(d.response_headers, "X-Cache", "") }])
}

output "server_fdv2_poll" {
  value = one([for d in data.http.server_fdv2_poll : { status = d.status_code }])
}

output "server_events" {
  value = one([for d in data.http.server_events : { status = d.status_code }])
}

output "server_stream" {
  value = one(data.external.server_stream[*].result)
}

output "server_fdv2_stream" {
  value = one(data.external.server_fdv2_stream[*].result)
}

output "otlp" {
  value = one([for d in data.http.otlp : { status = d.status_code, headers = d.response_headers }])
}

output "observability" {
  value = one([for d in data.http.observability : { status = d.status_code, headers = d.response_headers, body = d.response_body }])
}
