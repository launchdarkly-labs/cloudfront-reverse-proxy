# PROTOTYPE - throwaway code for issue #12. Not for deployment: it has never run on Google Cloud.
# Question: can a Google Cloud load balancer send every SDK path to the same LaunchDarkly host as the AWS
# module, with streams that last? Run ../PROTOTYPE-routes.py to see the answer.
terraform {
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 8.0, < 9.0"
    }
  }
}

variable "name" {
  type    = string
  default = "ld-proxy"
}
variable "domain_name" { type = string }
variable "client_side_routes" {
  type    = bool
  default = true
}
variable "server_side_routes" {
  type    = bool
  default = false
}
variable "observability_routes" {
  type    = bool
  default = true
}
# The WHOLE life of a stream, not the longest silence as on AWS and Azure. 86400 is the effective maximum.
variable "stream_max_duration" {
  type    = number
  default = 86400
  validation {
    condition     = var.stream_max_duration >= 1 && var.stream_max_duration <= 86400
    error_message = "stream_max_duration must be 1 to 86400 seconds."
  }
}

locals {
  labels  = { created-by = "launchdarkly-proxy" }
  default = var.client_side_routes ? "clientsdk" : "sdk"

  hosts = { for k, h in {
    clientsdk    = { fqdn = "clientsdk.launchdarkly.com", stream = false, on = var.client_side_routes }
    clientstream = { fqdn = "clientstream.launchdarkly.com", stream = true, on = var.client_side_routes }
    events       = { fqdn = "events.launchdarkly.com", stream = false, on = true }
    sdk          = { fqdn = "sdk.launchdarkly.com", stream = false, on = var.server_side_routes }
    stream       = { fqdn = "stream.launchdarkly.com", stream = true, on = var.server_side_routes }
    otel         = { fqdn = "otel.observability.app.launchdarkly.com", stream = false, on = var.observability_routes }
    pub          = { fqdn = "pub.observability.app.launchdarkly.com", stream = false, on = var.observability_routes }
  } : k => h if h.on }

  # First match wins. A CloudFront "x*" becomes prefix "x"; a path without "*" becomes exact.
  rules = concat(
    var.observability_routes ? [
      { prefix = ["/v1/"], exact = [], to = "otel", rewrite = null },
      { prefix = ["/observability/"], exact = [], to = "pub", rewrite = "/" },
      { prefix = ["/observability"], exact = [], to = "pub", rewrite = "/" },
    ] : [],
    var.server_side_routes ? [
      { prefix = ["/sdk/latest-", "/sdk/flags", "/sdk/segments"], exact = ["/sdk/poll"], to = "sdk", rewrite = null },
      { prefix = [], exact = ["/sdk/stream", "/all", "/flags"], to = "stream", rewrite = null },
      { prefix = [], exact = ["/bulk", "/diagnostic"], to = "events", rewrite = null },
    ] : [],
    var.client_side_routes ? [
      { prefix = ["/sdk/stream/eval", "/eval/", "/stream/", "/clientstream/"], exact = [], to = "clientstream", rewrite = null },
      { prefix = ["/events/"], exact = [], to = "events", rewrite = null },
    ] : [],
  )
}

resource "google_compute_global_address" "this" {
  name   = var.name
  labels = local.labels
}

# A global internet NEG holds one endpoint, so each LaunchDarkly host needs its own NEG and backend service.
resource "google_compute_global_network_endpoint_group" "ld" {
  for_each              = local.hosts
  name                  = "${var.name}-${each.key}"
  network_endpoint_type = "INTERNET_FQDN_PORT"
  default_port          = 443
}

resource "google_compute_global_network_endpoint" "ld" {
  for_each                      = local.hosts
  global_network_endpoint_group = google_compute_global_network_endpoint_group.ld[each.key].id
  fqdn                          = each.value.fqdn
  port                          = 443
}

resource "google_compute_backend_service" "ld" {
  for_each               = local.hosts
  name                   = "${var.name}-${each.key}"
  load_balancing_scheme  = "EXTERNAL_MANAGED"
  protocol               = "HTTPS"
  timeout_sec            = each.value.stream ? var.stream_max_duration : 30
  enable_cdn             = false
  custom_request_headers = ["Host: ${each.value.fqdn}"]
  log_config { enable = false } # request URLs contain contexts
  backend { group = google_compute_global_network_endpoint_group.ld[each.key].id }
  depends_on = [google_compute_global_network_endpoint.ld]
}

resource "google_compute_url_map" "this" {
  name            = var.name
  default_service = google_compute_backend_service.ld[local.default].id
  header_action { request_headers_to_remove = ["Cookie"] }

  lifecycle {
    precondition {
      condition     = var.client_side_routes || var.server_side_routes
      error_message = "Turn on client_side_routes, server_side_routes or both: the proxy needs SDK routes."
    }
  }

  host_rule {
    hosts        = ["*"]
    path_matcher = "routes"
  }
  path_matcher {
    name            = "routes"
    default_service = google_compute_backend_service.ld[local.default].id
    dynamic "route_rules" {
      for_each = local.rules
      content {
        priority = (route_rules.key + 1) * 10
        service  = google_compute_backend_service.ld[route_rules.value.to].id
        dynamic "match_rules" {
          for_each = route_rules.value.prefix
          content { prefix_match = match_rules.value }
        }
        dynamic "match_rules" {
          for_each = route_rules.value.exact
          content { full_path_match = match_rules.value }
        }
        dynamic "route_action" {
          for_each = route_rules.value.rewrite == null ? [] : [1]
          content {
            url_rewrite { path_prefix_rewrite = route_rules.value.rewrite }
          }
        }
      }
    }
  }
}

# Managed certificate, validated by a CNAME before DNS is switched over.
resource "google_certificate_manager_dns_authorization" "this" {
  name   = var.name
  domain = var.domain_name
  type   = "PER_PROJECT_RECORD"
  labels = local.labels
}

resource "google_certificate_manager_certificate" "this" {
  name   = var.name
  labels = local.labels
  managed {
    domains            = [var.domain_name]
    dns_authorizations = [google_certificate_manager_dns_authorization.this.id]
  }
}

resource "google_certificate_manager_certificate_map" "this" {
  name   = var.name
  labels = local.labels
}

resource "google_certificate_manager_certificate_map_entry" "this" {
  name         = var.name
  map          = google_certificate_manager_certificate_map.this.name
  certificates = [google_certificate_manager_certificate.this.id]
  matcher      = "PRIMARY"
  labels       = local.labels
}

resource "google_compute_ssl_policy" "this" {
  name            = var.name
  profile         = "MODERN"
  min_tls_version = "TLS_1_2"
}

resource "google_compute_target_https_proxy" "this" {
  name            = var.name
  url_map         = google_compute_url_map.this.id
  certificate_map = "//certificatemanager.googleapis.com/${google_certificate_manager_certificate_map.this.id}"
  ssl_policy      = google_compute_ssl_policy.this.id
  depends_on      = [google_certificate_manager_certificate_map_entry.this]
}

resource "google_compute_global_forwarding_rule" "https" {
  name                  = var.name
  load_balancing_scheme = "EXTERNAL_MANAGED"
  ip_address            = google_compute_global_address.this.id
  port_range            = "443"
  target                = google_compute_target_https_proxy.this.id
  labels                = local.labels
}

output "proxy_url" { value = "https://${var.domain_name}" }

# The customer creates these. The module never touches DNS: google_dns_record_set would replace an existing
# record without warning, and delete it on destroy.
output "dns_records" {
  value = [
    { name = var.domain_name, type = "A", value = google_compute_global_address.this.address },
    {
      name  = google_certificate_manager_dns_authorization.this.dns_resource_record[0].name
      type  = google_certificate_manager_dns_authorization.this.dns_resource_record[0].type
      value = google_certificate_manager_dns_authorization.this.dns_resource_record[0].data
    },
  ]
}
