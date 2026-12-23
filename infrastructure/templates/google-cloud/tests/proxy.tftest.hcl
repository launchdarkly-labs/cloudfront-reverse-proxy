# Checks the proxy's settings with a mocked Google Cloud provider, so no Google Cloud account is needed:
#   terraform init && terraform test
# .github/scripts/check-route-parity.py checks where each path goes.

mock_provider "google" {
  mock_resource "google_compute_global_address" {
    defaults = { address = "203.0.113.10" }
  }
  mock_resource "google_certificate_manager_dns_authorization" {
    defaults = {
      dns_resource_record = [{
        name = "_acme-challenge_abc123.flags.example.com."
        type = "CNAME"
        data = "xyz.authorize.certificatemanager.goog."
      }]
    }
  }
}

variables {
  domain_name = "flags.example.com"
}

run "defaults" {
  command = apply

  assert {
    condition     = google_compute_backend_service.ld["clientstream"].timeout_sec == 86400
    error_message = "The streaming backend must allow 24 hours: this timeout limits the whole stream."
  }

  assert {
    condition     = alltrue([for k, s in google_compute_backend_service.ld : s.timeout_sec == 30 if k != "clientstream"])
    error_message = "Only the streaming backend should change the 30s timeout."
  }

  assert {
    condition     = toset(keys(google_compute_backend_service.ld)) == toset(["clientsdk", "clientstream", "events", "otel", "pub"])
    error_message = "By default, only the client-side and observability hosts have backends."
  }

  assert {
    condition     = alltrue([for k, s in google_compute_backend_service.ld : s.custom_request_headers == toset(["Host: ${google_compute_global_network_endpoint.ld[k].fqdn}"])])
    error_message = "Each backend must send the Host header of the LaunchDarkly host it connects to."
  }

  assert {
    condition     = alltrue([for s in google_compute_backend_service.ld : s.protocol == "HTTPS" && s.load_balancing_scheme == "EXTERNAL_MANAGED"])
    error_message = "Backends must use HTTPS and the global external Application Load Balancer."
  }

  assert {
    condition     = alltrue([for s in google_compute_backend_service.ld : !s.enable_cdn && !s.log_config[0].enable])
    error_message = "Caching must be off, and so must request logs, because request URLs contain contexts."
  }

  assert {
    condition     = google_compute_url_map.this.header_action[0].request_headers_to_remove == tolist(["Cookie"])
    error_message = "No route may forward cookies."
  }

  assert {
    condition     = google_compute_global_forwarding_rule.https.port_range == "443" && google_compute_ssl_policy.this.min_tls_version == "TLS_1_2"
    error_message = "The proxy must only listen on 443, with TLS 1.2 or later."
  }

  assert {
    condition     = google_certificate_manager_dns_authorization.this[0].type == "PER_PROJECT_RECORD"
    error_message = "The validation record needs a unique name, so it can't clash with another certificate's record."
  }

  assert {
    condition = alltrue([for r in [
      google_compute_global_address.this, google_compute_global_forwarding_rule.https, google_certificate_manager_certificate_map.this,
      google_certificate_manager_certificate_map_entry.this, google_certificate_manager_certificate.this[0], google_certificate_manager_dns_authorization.this[0],
    ] : r.labels["created-by"] == "launchdarkly-proxy"])
    error_message = "Everything that supports labels must have the created-by label."
  }

  assert {
    condition     = output.proxy_url == "https://flags.example.com"
    error_message = "proxy_url should be the custom domain."
  }

  assert {
    condition = jsonencode(output.dns_records) == jsonencode([
      { name = "_acme-challenge_abc123.flags.example.com.", type = "CNAME", value = "xyz.authorize.certificatemanager.goog." },
      { name = "flags.example.com", type = "A", value = "203.0.113.10" },
    ])
    error_message = "dns_records should list the certificate's CNAME, then the A record."
  }
}

run "server_side_only" {
  command = apply

  variables {
    client_side_routes   = false
    server_side_routes   = true
    observability_routes = false
    stream_max_duration  = 3600
    labels               = { team = "platform", created-by = "someone-else" }
  }

  assert {
    condition     = toset(keys(google_compute_backend_service.ld)) == toset(["events", "sdk", "stream"])
    error_message = "Only the hosts in use should have backends."
  }

  assert {
    condition     = google_compute_backend_service.ld["stream"].timeout_sec == 3600
    error_message = "stream_max_duration should set the streaming backend's timeout."
  }

  assert {
    condition     = google_compute_url_map.this.default_service == google_compute_backend_service.ld["sdk"].id
    error_message = "With client-side routes off, unmatched paths go to sdk.launchdarkly.com."
  }

  assert {
    condition     = google_compute_global_address.this.labels == tomap({ team = "platform", created-by = "launchdarkly-proxy" })
    error_message = "Labels should be added, and created-by can't be changed."
  }
}

run "own_certificate" {
  command = apply

  variables {
    certificate_id = "projects/acme/locations/global/certificates/flags"
  }

  assert {
    condition     = length(google_certificate_manager_certificate.this) == 0 && length(google_certificate_manager_dns_authorization.this) == 0
    error_message = "With certificate_id, no certificate should be created."
  }

  assert {
    condition     = google_certificate_manager_certificate_map_entry.this.certificates == tolist(["projects/acme/locations/global/certificates/flags"])
    error_message = "The proxy should use the certificate it is given."
  }

  assert {
    condition     = [for r in output.dns_records : r.type] == ["A"]
    error_message = "With certificate_id, only the A record is needed."
  }
}

run "no_sdk_routes" {
  command = plan

  variables {
    client_side_routes = false
  }

  expect_failures = [google_compute_url_map.this]
}

run "bad_inputs" {
  command = plan

  variables {
    name                = "LD_Proxy"
    domain_name         = "https://flags.example.com"
    certificate_id      = "flags"
    stream_max_duration = 90000
  }

  expect_failures = [var.name, var.domain_name, var.certificate_id, var.stream_max_duration]
}
