# A LaunchDarkly reverse proxy on Application Gateway v2, with the same routes as the CloudFront module in
# ../terraform. Not Front Door, which doesn't support Server-Sent Events, LaunchDarkly's streaming protocol.
# Sources for the choices here: docs/research/azure-reverse-proxy.md.

locals {
  tags = merge(var.tags, { created-by = "launchdarkly-proxy" })

  own_subnet = var.subnet_id != ""
  subnet_id  = local.own_subnet ? var.subnet_id : azurerm_subnet.this[0].id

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

  # The same routes as the AWS module, in the same order; .github/scripts/check-route-parity.py compares
  # them. The first match wins, as in CloudFront.
  routes = concat(
    var.observability_routes ? [
      { path = "/v1/*", to = "otel" },
      { path = "/observability*", to = "pub" },
    ] : [],
    var.server_side_routes ? [
      { path = "/sdk/latest-*", to = "sdk" },
      { path = "/sdk/poll", to = "sdk" },
      { path = "/sdk/flags*", to = "sdk" },
      { path = "/sdk/segments*", to = "sdk" },
      { path = "/sdk/stream", to = "stream" },
      { path = "/all", to = "stream" },
      { path = "/flags", to = "stream" },
      { path = "/bulk", to = "events" },
      { path = "/diagnostic", to = "events" },
    ] : [],
    var.client_side_routes ? [
      { path = "/stream/eval/*", to = "clientstream" },
      { path = "/sdk/poll/eval*", to = "clientsdk" },
      { path = "/sdk/stream/eval*", to = "clientstream" },
      { path = "/sdk/eval/users/*", to = "clientsdk" },
      { path = "/eval/*", to = "clientstream" },
      { path = "/sdk/evalx/*", to = "clientsdk" },
      { path = "/events/*", to = "events" },
      { path = "/goals/*", to = "clientsdk" },
      { path = "/sdk/*", to = "clientsdk" },
      { path = "/stream/*", to = "clientstream" },
      { path = "/clientstream/*", to = "clientstream" },
    ] : [],
  )
}

# Read, never managed: deleting a resource group deletes everything in it.
data "azurerm_resource_group" "this" {
  name = var.resource_group_name
}

# The gateway needs a subnet of its own.
resource "azurerm_virtual_network" "this" {
  count = local.own_subnet ? 0 : 1

  name                = var.name
  location            = data.azurerm_resource_group.this.location
  resource_group_name = data.azurerm_resource_group.this.name
  address_space       = ["10.250.0.0/24"]
  tags                = local.tags
}

resource "azurerm_subnet" "this" {
  count = local.own_subnet ? 0 : 1

  name                 = "gateway"
  resource_group_name  = data.azurerm_resource_group.this.name
  virtual_network_name = azurerm_virtual_network.this[0].name
  address_prefixes     = ["10.250.0.0/24"]
}

resource "azurerm_public_ip" "this" {
  name                    = var.name
  location                = data.azurerm_resource_group.this.location
  resource_group_name     = data.azurerm_resource_group.this.name
  allocation_method       = "Static"
  sku                     = "Standard"
  idle_timeout_in_minutes = 30
  tags                    = local.tags
}

resource "azurerm_application_gateway" "this" {
  name                = var.name
  location            = data.azurerm_resource_group.this.location
  resource_group_name = data.azurerm_resource_group.this.name
  http2_enabled       = var.http2_enabled
  tags                = local.tags

  lifecycle {
    precondition {
      condition     = var.client_side_routes || var.server_side_routes
      error_message = "Turn on client_side_routes, server_side_routes or both: the proxy needs SDK routes."
    }
    precondition {
      condition     = var.min_capacity <= var.max_capacity
      error_message = "min_capacity can't be more than max_capacity."
    }
  }

  sku {
    name = "Standard_v2"
    tier = "Standard_v2"
  }
  autoscale_configuration {
    min_capacity = var.min_capacity
    max_capacity = var.max_capacity
  }
  # Streams need response buffering off. It's on by default and applies to the whole gateway.
  global {
    request_buffering_enabled  = true
    response_buffering_enabled = false
  }
  identity {
    type         = "UserAssigned"
    identity_ids = [var.identity_id]
  }
  ssl_certificate {
    name                = "proxy"
    key_vault_secret_id = var.key_vault_secret_id
  }
  ssl_policy {
    policy_type = "Predefined"
    policy_name = "AppGwSslPolicy20220101"
  }
  gateway_ip_configuration {
    name      = "gateway"
    subnet_id = local.subnet_id
  }
  frontend_ip_configuration {
    name                 = "public"
    public_ip_address_id = azurerm_public_ip.this.id
  }
  frontend_port {
    name = "https"
    port = 443
  }
  # HTTPS only. A redirect on port 80 would answer after contexts and SDK keys were already sent unencrypted.
  http_listener {
    name                           = "https"
    frontend_ip_configuration_name = "public"
    frontend_port_name             = "https"
    protocol                       = "Https"
    ssl_certificate_name           = "proxy"
  }

  dynamic "backend_address_pool" {
    for_each = local.hosts
    content {
      name  = backend_address_pool.key
      fqdns = [backend_address_pool.value.fqdn]
    }
  }
  # LaunchDarkly answers GET / with 400, 404 or 499, so the default probe would mark every host unhealthy.
  dynamic "probe" {
    for_each = local.hosts
    content {
      name                = probe.key
      host                = probe.value.fqdn
      protocol            = "Https"
      path                = "/"
      interval            = 300
      timeout             = 30
      unhealthy_threshold = 3
      minimum_servers     = 1
      match {
        status_code = ["200-499"]
      }
    }
  }
  dynamic "backend_http_settings" {
    for_each = local.hosts
    content {
      name                  = backend_http_settings.key
      host_name             = backend_http_settings.value.fqdn
      protocol              = "Https"
      port                  = 443
      cookie_based_affinity = "Disabled"
      request_timeout       = backend_http_settings.value.stream ? var.stream_read_timeout : 30
      path                  = backend_http_settings.key == "pub" ? "/" : null # removes /observability
      probe_name            = backend_http_settings.key
      connection_draining {
        enabled           = true
        drain_timeout_sec = 3600
      }
    }
  }
  rewrite_rule_set {
    name = "headers"
    rewrite_rule {
      name          = "headers"
      rule_sequence = 100
      request_header_configuration {
        header_name  = "Cookie"
        header_value = "" # removes it, so the customer's own cookies stay with the customer
      }
      request_header_configuration {
        header_name  = "X-Forwarded-For"
        header_value = "{var_add_x_forwarded_for_proxy}" # without the client's port
      }
    }
  }
  url_path_map {
    name                               = "routes"
    default_backend_address_pool_name  = local.default
    default_backend_http_settings_name = local.default
    default_rewrite_rule_set_name      = "headers"
    dynamic "path_rule" {
      for_each = local.routes
      content {
        name                       = format("r%02d", path_rule.key)
        paths                      = [path_rule.value.path]
        backend_address_pool_name  = path_rule.value.to
        backend_http_settings_name = path_rule.value.to
        rewrite_rule_set_name      = "headers"
      }
    }
  }
  request_routing_rule {
    name               = "routes"
    priority           = 100
    rule_type          = "PathBasedRouting"
    http_listener_name = "https"
    url_path_map_name  = "routes"
  }
}
