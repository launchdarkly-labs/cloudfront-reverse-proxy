# Checks the proxy's settings with a mocked Azure provider, so no Azure account is needed:
#   terraform init && terraform test
# .github/scripts/check-route-parity.py checks where each path goes.

mock_provider "azurerm" {
  mock_data "azurerm_resource_group" {
    defaults = { location = "eastus" }
  }
  # The provider checks ID format, so generated values need to look like IDs.
  mock_resource "azurerm_subnet" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/acme/providers/Microsoft.Network/virtualNetworks/ld-proxy/subnets/gateway" }
  }
  mock_resource "azurerm_public_ip" {
    defaults = {
      id         = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/acme/providers/Microsoft.Network/publicIPAddresses/ld-proxy"
      ip_address = "203.0.113.20"
    }
  }
}

variables {
  domain_name         = "flags.example.com"
  resource_group_name = "acme"
  key_vault_secret_id = "https://acme.vault.azure.net/secrets/flags"
  identity_id         = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/acme/providers/Microsoft.ManagedIdentity/userAssignedIdentities/ld-proxy"
}

run "defaults" {
  command = apply

  assert {
    condition     = !azurerm_application_gateway.this.global[0].response_buffering_enabled
    error_message = "Response buffering must be off, or streams don't work."
  }

  assert {
    condition     = alltrue([for s in azurerm_application_gateway.this.backend_http_settings : s.request_timeout == (s.name == "clientstream" ? 240 : 30)])
    error_message = "The streaming backend should allow 240s of silence, and the others 30s."
  }

  assert {
    condition     = toset([for p in azurerm_application_gateway.this.backend_address_pool : p.name]) == toset(["clientsdk", "clientstream", "events", "otel", "pub"])
    error_message = "By default, only the client-side and observability hosts have backends."
  }

  assert {
    condition = {
      for s in azurerm_application_gateway.this.backend_http_settings : s.name => s.host_name if s.protocol == "Https" && s.port == 443
      } == {
      for p in azurerm_application_gateway.this.backend_address_pool : p.name => one(p.fqdns)
    }
    error_message = "Each backend must use HTTPS and send the Host header of the LaunchDarkly host it connects to."
  }

  assert {
    condition = alltrue([for s in azurerm_application_gateway.this.backend_http_settings : one([
      for p in azurerm_application_gateway.this.probe : p.host == s.host_name && p.match[0].status_code == tolist(["200-499"]) if p.name == s.probe_name
    ])])
    error_message = "Each backend needs a probe that accepts 200-499, or Azure marks LaunchDarkly's hosts unhealthy."
  }

  assert {
    condition = one([for h in one(azurerm_application_gateway.this.rewrite_rule_set).rewrite_rule[0].request_header_configuration : h.header_value if h.header_name == "Cookie"]) == "" && alltrue(concat(
      [one(azurerm_application_gateway.this.url_path_map).default_rewrite_rule_set_name == "headers"],
      [for r in one(azurerm_application_gateway.this.url_path_map).path_rule : r.rewrite_rule_set_name == "headers"],
    ))
    error_message = "Every route must remove the Cookie header."
  }

  assert {
    condition     = one(azurerm_application_gateway.this.http_listener).protocol == "Https" && one(azurerm_application_gateway.this.frontend_port).port == 443
    error_message = "The proxy must only listen on 443, over HTTPS."
  }

  assert {
    condition     = one(azurerm_application_gateway.this.ssl_certificate).key_vault_secret_id == var.key_vault_secret_id && !azurerm_application_gateway.this.http2_enabled
    error_message = "The listener should use the Key Vault certificate, with HTTP/2 off."
  }

  assert {
    condition     = alltrue([for r in [azurerm_application_gateway.this, azurerm_public_ip.this, azurerm_virtual_network.this[0]] : r.tags["created-by"] == "launchdarkly-proxy"])
    error_message = "Everything that supports tags must have the created-by tag."
  }

  assert {
    condition     = output.proxy_url == "https://flags.example.com" && jsonencode(output.dns_records) == jsonencode([{ name = "flags.example.com", type = "A", value = "203.0.113.20" }])
    error_message = "The outputs should give the proxy URL and its A record."
  }
}

run "server_side_only" {
  command = apply

  variables {
    client_side_routes   = false
    server_side_routes   = true
    observability_routes = false
    stream_read_timeout  = 200
    http2_enabled        = true
    min_capacity         = 0
    max_capacity         = 4
    tags                 = { team = "platform", created-by = "someone-else" }
  }

  assert {
    condition     = toset([for p in azurerm_application_gateway.this.backend_address_pool : p.name]) == toset(["events", "sdk", "stream"])
    error_message = "Only the hosts in use should have backends."
  }

  assert {
    condition     = one([for s in azurerm_application_gateway.this.backend_http_settings : s.request_timeout if s.name == "stream"]) == 200
    error_message = "stream_read_timeout should set the streaming backend's timeout."
  }

  assert {
    condition     = one(azurerm_application_gateway.this.url_path_map).default_backend_address_pool_name == "sdk"
    error_message = "With client-side routes off, unmatched paths go to sdk.launchdarkly.com."
  }

  assert {
    condition     = azurerm_application_gateway.this.http2_enabled && azurerm_application_gateway.this.autoscale_configuration[0].min_capacity == 0 && azurerm_application_gateway.this.autoscale_configuration[0].max_capacity == 4
    error_message = "HTTP/2 and capacity should follow their inputs."
  }

  assert {
    condition     = azurerm_public_ip.this.tags == tomap({ team = "platform", created-by = "launchdarkly-proxy" })
    error_message = "Tags should be added, and created-by can't be changed."
  }
}

run "own_subnet" {
  command = apply

  variables {
    subnet_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/network/providers/Microsoft.Network/virtualNetworks/acme/subnets/ld-proxy"
  }

  assert {
    condition     = length(azurerm_virtual_network.this) == 0 && length(azurerm_subnet.this) == 0
    error_message = "With subnet_id, no network should be created."
  }

  assert {
    condition     = one(azurerm_application_gateway.this.gateway_ip_configuration).subnet_id == var.subnet_id
    error_message = "The gateway should use the subnet it is given."
  }
}

run "no_sdk_routes" {
  command = plan

  variables {
    client_side_routes = false
  }

  expect_failures = [azurerm_application_gateway.this]
}

run "capacity_range" {
  command = plan

  variables {
    min_capacity = 5
    max_capacity = 3
  }

  expect_failures = [azurerm_application_gateway.this]
}

run "bad_inputs" {
  command = plan

  variables {
    name                = "ld_proxy"
    domain_name         = "flags"
    key_vault_secret_id = "https://acme.vault.azure.net/secrets/flags/0123456789abcdef"
    stream_read_timeout = 600
    max_capacity        = 1
  }

  expect_failures = [var.name, var.domain_name, var.key_vault_secret_id, var.stream_read_timeout, var.max_capacity]
}
