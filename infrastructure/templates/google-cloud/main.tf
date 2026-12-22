# A LaunchDarkly reverse proxy on a global external Application Load Balancer, with the same routes as the
# CloudFront module in ../terraform. Sources for the choices here: docs/research/google-cloud-reverse-proxy.md.

locals {
  labels = merge(var.labels, { created-by = "launchdarkly-proxy" })

  own_certificate = var.certificate_id != ""
  certificate_id  = local.own_certificate ? var.certificate_id : google_certificate_manager_certificate.this[0].id

  # Unmatched paths go here, as in the AWS module.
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

  # The same routes as the AWS module; .github/scripts/check-route-parity.py compares them. The first match
  # wins, and paths that need no rule go to the default host. A CloudFront "x*" becomes prefix "x"; a path
  # without "*" becomes exact.
  rules = concat(
    var.observability_routes ? [
      { prefix = ["/v1/"], exact = [], to = "otel", rewrite = null },
      # Two rules, because replacing only "/observability" would turn "/observability/" into "//".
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

# timeout_sec limits the whole response, even while data is flowing, so the 30s default would end every
# stream at 30 seconds. LaunchDarkly picks the site from the Host header, so each service sets its own.
resource "google_compute_backend_service" "ld" {
  for_each               = local.hosts
  name                   = "${var.name}-${each.key}"
  load_balancing_scheme  = "EXTERNAL_MANAGED"
  protocol               = "HTTPS"
  timeout_sec            = each.value.stream ? var.stream_max_duration : 30
  enable_cdn             = false
  custom_request_headers = ["Host: ${each.value.fqdn}"]

  # Request URLs contain contexts.
  log_config {
    enable = false
  }

  backend {
    group = google_compute_global_network_endpoint_group.ld[each.key].id
  }

  # Nothing else links the two, and without it traffic could arrive before the endpoint exists.
  depends_on = [google_compute_global_network_endpoint.ld]
}

resource "google_compute_url_map" "this" {
  name            = var.name
  default_service = google_compute_backend_service.ld[local.default].id

  # The customer's own cookies for the parent domain stay with the customer.
  header_action {
    request_headers_to_remove = ["Cookie"]
  }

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
          content {
            prefix_match = match_rules.value
          }
        }
        dynamic "match_rules" {
          for_each = route_rules.value.exact
          content {
            full_path_match = match_rules.value
          }
        }
        dynamic "route_action" {
          for_each = route_rules.value.rewrite == null ? [] : [1]
          content {
            url_rewrite {
              path_prefix_rewrite = route_rules.value.rewrite
            }
          }
        }
      }
    }
  }
}

# A managed certificate, validated by a CNAME, so it can be ready before DNS points at the proxy.
# PER_PROJECT_RECORD gives the CNAME a unique name that no other certificate uses.
resource "google_certificate_manager_dns_authorization" "this" {
  count = local.own_certificate ? 0 : 1

  name   = var.name
  domain = var.domain_name
  type   = "PER_PROJECT_RECORD"
  labels = local.labels
}

resource "google_certificate_manager_certificate" "this" {
  count = local.own_certificate ? 0 : 1

  name   = var.name
  labels = local.labels
  managed {
    domains            = [var.domain_name]
    dns_authorizations = [google_certificate_manager_dns_authorization.this[0].id]
  }
}

resource "google_certificate_manager_certificate_map" "this" {
  name   = var.name
  labels = local.labels
}

resource "google_certificate_manager_certificate_map_entry" "this" {
  name         = var.name
  map          = google_certificate_manager_certificate_map.this.name
  certificates = [local.certificate_id]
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

# HTTPS only. A redirect on port 80 would answer after contexts and SDK keys were already sent unencrypted.
resource "google_compute_global_forwarding_rule" "https" {
  name                  = var.name
  load_balancing_scheme = "EXTERNAL_MANAGED"
  ip_address            = google_compute_global_address.this.id
  port_range            = "443"
  target                = google_compute_target_https_proxy.this.id
  labels                = local.labels
}
