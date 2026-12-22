# CloudFront reverse proxy for LaunchDarkly SDKs (client-side, server-side), events, and observability.
# Mirrors ../cloudformation/cloudfront.yaml; keep the two in sync. .github/scripts/check-template-sync.py
# compares their routes, origins and timeouts, and runs in CI.

locals {
  use_custom_domain = var.domain_name != ""
  # With a certificate of your own, DNS can be anywhere: no Route 53 zone, certificate or record is made.
  own_certificate  = var.certificate_arn != ""
  manage_dns       = local.use_custom_domain && !local.own_certificate
  hosted_zone_name = var.hosted_zone_name != "" ? var.hosted_zone_name : join(".", slice(split(".", var.domain_name), 1, length(split(".", var.domain_name))))

  all_methods  = ["DELETE", "GET", "HEAD", "OPTIONS", "PATCH", "POST", "PUT"]
  read_methods = ["GET", "HEAD", "OPTIONS"]

  # Headers the client-side routes forward. The SDKs send the X-LaunchDarkly-* headers on every request:
  # the browser SDK's user agent, the event schema version and payload ID LaunchDarkly uses to read and
  # deduplicate event batches, and the wrapper, tags and instance ID. An origin request policy lists at
  # most 10 headers without a quota increase.
  client_side_headers = [
    "Origin", "Access-Control-Request-Method", "Access-Control-Request-Headers", "User-Agent",
    "X-LaunchDarkly-User-Agent", "X-LaunchDarkly-Event-Schema", "X-LaunchDarkly-Payload-ID",
    "X-LaunchDarkly-Wrapper", "X-LaunchDarkly-Tags", "X-LaunchDarkly-Instance-Id",
  ]

  # Server-side routes and the observability routes share one origin request policy.
  all_headers_policy = var.server_side_routes || var.observability_routes

  origins = {
    LDClientSdkOrigin = { domain = "clientsdk.launchdarkly.com", read_timeout = 30 }
    LDEventsOrigin    = { domain = "events.launchdarkly.com", read_timeout = 30 }
    LDSdkOrigin       = { domain = "sdk.launchdarkly.com", read_timeout = 30 }
    # SSE streams are idle between heartbeats, and the 30s default drops them. 120s is the most CloudFront
    # allows without a quota increase; LaunchDarkly's heartbeat must arrive inside it.
    LDClientStreamOrigin      = { domain = "clientstream.launchdarkly.com", read_timeout = var.stream_read_timeout }
    LDStreamOrigin            = { domain = "stream.launchdarkly.com", read_timeout = var.stream_read_timeout }
    LDObservabilityOtelOrigin = { domain = "otel.observability.app.launchdarkly.com", read_timeout = 30 }
    LDObservabilityPubOrigin  = { domain = "pub.observability.app.launchdarkly.com", read_timeout = 30 }
  }

  # How each kind of route is cached and what it forwards.
  route_kinds = {
    # Client-side flags: revalidated cache keyed on Origin and User-Agent, CORS from the proxy.
    flag = {
      cache_policy            = one(aws_cloudfront_cache_policy.standard[*].id)
      origin_request_policy   = one(aws_cloudfront_origin_request_policy.ld[*].id)
      response_headers_policy = one(aws_cloudfront_response_headers_policy.cors[*].id)
      cached                  = local.read_methods
      compress                = true
    }
    # Runtime Delivery Network (RDN) polling: like stream, but compressed.
    poll = {
      cache_policy            = one(aws_cloudfront_cache_policy.polling[*].id)
      origin_request_policy   = one(aws_cloudfront_origin_request_policy.ld[*].id)
      response_headers_policy = one(aws_cloudfront_response_headers_policy.cors[*].id)
      cached                  = ["GET", "HEAD"]
      compress                = true
    }
    # Client-side streams: not cached, not compressed.
    stream = {
      cache_policy            = one(aws_cloudfront_cache_policy.no_cache[*].id)
      origin_request_policy   = one(aws_cloudfront_origin_request_policy.ld[*].id)
      response_headers_policy = one(aws_cloudfront_response_headers_policy.cors[*].id)
      cached                  = ["GET", "HEAD"]
      compress                = false
    }
    # Server-side SDKs send the SDK key in Authorization. CloudFront drops it from GET requests unless a
    # policy forwards it, and a response must never be cached under an SDK key, so these routes don't
    # cache at all (Managed-CachingDisabled) and forward every viewer header except Host: Authorization,
    # User-Agent and the X-LaunchDarkly-* headers. No CORS: server-side SDKs don't run in browsers.
    server = {
      cache_policy            = data.aws_cloudfront_cache_policy.caching_disabled.id
      origin_request_policy   = one(aws_cloudfront_origin_request_policy.all_headers_no_cookies[*].id)
      response_headers_policy = null
      cached                  = ["GET", "HEAD"]
      compress                = false
    }
    # Observability and session replay. Both origins answer CORS themselves (otel echoes the Origin and
    # allows credentials), so no response headers policy overrides them. Every viewer header except Host
    # is forwarded, but no cookies: the customer's own cookies for the parent domain stay with the customer.
    observability = {
      cache_policy            = data.aws_cloudfront_cache_policy.caching_disabled.id
      origin_request_policy   = one(aws_cloudfront_origin_request_policy.all_headers_no_cookies[*].id)
      response_headers_policy = null
      cached                  = ["GET", "HEAD"]
      compress                = false
    }
  }

  # Order matters: CloudFront uses the first path pattern that matches. Server-side routes come before
  # the client-side /sdk/*, which would otherwise take /sdk/latest-all and /sdk/stream.
  routes = concat(
    var.observability_routes ? [
      { path = "/v1/*", origin = "LDObservabilityOtelOrigin", kind = "observability", methods = local.all_methods, rewrite = false },
      { path = "/observability*", origin = "LDObservabilityPubOrigin", kind = "observability", methods = local.all_methods, rewrite = true },
    ] : [],
    var.server_side_routes ? [
      # Polling: /sdk/latest-all (and the older latest-flags and latest-segments), FDv2 /sdk/poll, and the
      # PHP SDK's /sdk/flags/{key} and /sdk/segments/{key}.
      { path = "/sdk/latest-*", origin = "LDSdkOrigin", kind = "server", methods = local.read_methods, rewrite = false },
      { path = "/sdk/poll", origin = "LDSdkOrigin", kind = "server", methods = local.read_methods, rewrite = false },
      { path = "/sdk/flags*", origin = "LDSdkOrigin", kind = "server", methods = local.read_methods, rewrite = false },
      { path = "/sdk/segments*", origin = "LDSdkOrigin", kind = "server", methods = local.read_methods, rewrite = false },
      # Streaming: FDv2 /sdk/stream, /all, and the older flags-only /flags.
      { path = "/sdk/stream", origin = "LDStreamOrigin", kind = "server", methods = local.read_methods, rewrite = false },
      { path = "/all", origin = "LDStreamOrigin", kind = "server", methods = local.read_methods, rewrite = false },
      { path = "/flags", origin = "LDStreamOrigin", kind = "server", methods = local.read_methods, rewrite = false },
      # Events.
      { path = "/bulk", origin = "LDEventsOrigin", kind = "server", methods = local.all_methods, rewrite = false },
      { path = "/diagnostic", origin = "LDEventsOrigin", kind = "server", methods = local.all_methods, rewrite = false },
    ] : [],
    var.client_side_routes ? [
      { path = "/stream/eval/*", origin = "LDClientStreamOrigin", kind = "stream", methods = local.read_methods, rewrite = false },
      # The Runtime Delivery Network (RDN, FDv2), which SDKs opt in to, polls and streams on its own paths:
      # GET /sdk/poll/eval/{context} and /sdk/stream/eval/{context}, or POST without the context.
      { path = "/sdk/poll/eval*", origin = "LDClientSdkOrigin", kind = "poll", methods = local.all_methods, rewrite = false },
      { path = "/sdk/stream/eval*", origin = "LDClientStreamOrigin", kind = "stream", methods = local.all_methods, rewrite = false },
      { path = "/sdk/eval/users/*", origin = "LDClientSdkOrigin", kind = "flag", methods = local.all_methods, rewrite = false },
      { path = "/eval/*", origin = "LDClientStreamOrigin", kind = "stream", methods = local.read_methods, rewrite = false },
      { path = "/sdk/evalx/*", origin = "LDClientSdkOrigin", kind = "flag", methods = local.all_methods, rewrite = false },
      { path = "/events/*", origin = "LDEventsOrigin", kind = "flag", methods = local.all_methods, rewrite = false },
      { path = "/goals/*", origin = "LDClientSdkOrigin", kind = "flag", methods = local.all_methods, rewrite = false },
      { path = "/sdk/*", origin = "LDClientSdkOrigin", kind = "flag", methods = local.all_methods, rewrite = false },
      { path = "/stream/*", origin = "LDClientStreamOrigin", kind = "stream", methods = local.read_methods, rewrite = false },
      { path = "/clientstream/*", origin = "LDClientStreamOrigin", kind = "stream", methods = local.read_methods, rewrite = false },
    ] : [],
  )

  cache_behaviors = [for r in local.routes : merge(local.route_kinds[r.kind], r)]

  # Unmatched paths go to clientsdk.launchdarkly.com as before, or with client-side routes off, to
  # sdk.launchdarkly.com as a server-side request, so a server-side path this module doesn't know yet
  # still works.
  default_route = var.client_side_routes ? merge(local.route_kinds.flag, { origin = "LDClientSdkOrigin" }) : merge(local.route_kinds.server, { origin = "LDSdkOrigin" })
}

data "aws_cloudfront_cache_policy" "caching_disabled" {
  name = "Managed-CachingDisabled"
}

# Custom domain: certificate, DNS validation and alias record, unless certificate_arn is given.

data "aws_region" "current" {}

data "aws_route53_zone" "this" {
  count        = local.manage_dns ? 1 : 0
  name         = local.hosted_zone_name
  private_zone = false

  lifecycle {
    precondition {
      condition     = length(split(".", var.domain_name)) > 2 || var.hosted_zone_name != ""
      error_message = "domain_name \"${var.domain_name}\" has no parent zone to default to. Set hosted_zone_name to its hosted zone (for the zone apex, the same name)."
    }
  }
}

resource "aws_acm_certificate" "this" {
  count             = local.manage_dns ? 1 : 0
  domain_name       = var.domain_name
  validation_method = "DNS"
  tags              = merge(var.tags, { Name = "${var.name}-certificate" })

  lifecycle {
    create_before_destroy = true

    precondition {
      # endpoint is the one region attribute that is in provider 5.x and not deprecated in 6.x.
      condition     = strcontains(data.aws_region.current.endpoint, ".us-east-1.")
      error_message = "CloudFront only accepts certificates from us-east-1, but the AWS provider's endpoint is ${data.aws_region.current.endpoint}. Pass this module a provider in us-east-1."
    }
  }
}

resource "aws_route53_record" "certificate_validation" {
  # The certificate covers one domain, so it has one validation record.
  count = local.manage_dns && var.create_validation_record ? 1 : 0

  zone_id = data.aws_route53_zone.this[0].zone_id
  name    = one(aws_acm_certificate.this[0].domain_validation_options).resource_record_name
  type    = one(aws_acm_certificate.this[0].domain_validation_options).resource_record_type
  records = [one(aws_acm_certificate.this[0].domain_validation_options).resource_record_value]
  ttl     = 300
  # Never take over a record this module didn't create: destroy would delete it.
  allow_overwrite = false
}

resource "aws_acm_certificate_validation" "this" {
  count                   = local.manage_dns ? 1 : 0
  certificate_arn         = aws_acm_certificate.this[0].arn
  validation_record_fqdns = var.create_validation_record ? [aws_route53_record.certificate_validation[0].fqdn] : null
}

resource "aws_route53_record" "proxy" {
  count   = local.manage_dns ? 1 : 0
  zone_id = data.aws_route53_zone.this[0].zone_id
  name    = var.domain_name
  type    = "A"

  alias {
    name                   = aws_cloudfront_distribution.this.domain_name
    zone_id                = aws_cloudfront_distribution.this.hosted_zone_id
    evaluate_target_health = false
  }

  # When domain_name changes, keep the old record until the distribution answers on the new name;
  # otherwise the old name stops resolving several minutes before the new one works.
  lifecycle {
    create_before_destroy = true
  }
}

# CloudFront policies and function. The client-side policies exist only with client-side routes, so a
# server-side-only proxy uses fewer of the account's 20 custom policies of each type.

# These resources gained a count; the moved blocks keep existing deployments from replacing them.
moved {
  from = aws_cloudfront_response_headers_policy.cors
  to   = aws_cloudfront_response_headers_policy.cors[0]
}

moved {
  from = aws_cloudfront_origin_request_policy.ld
  to   = aws_cloudfront_origin_request_policy.ld[0]
}

moved {
  from = aws_cloudfront_cache_policy.standard
  to   = aws_cloudfront_cache_policy.standard[0]
}

moved {
  from = aws_cloudfront_cache_policy.no_cache
  to   = aws_cloudfront_cache_policy.no_cache[0]
}

moved {
  from = aws_cloudfront_function.observability_path_rewrite
  to   = aws_cloudfront_function.observability_path_rewrite[0]
}

resource "aws_cloudfront_response_headers_policy" "cors" {
  count = var.client_side_routes ? 1 : 0

  # checkov:skip=CKV_AWS_259:Matches cloudfront.yaml. The SDKs only call the proxy over HTTPS, and viewers are redirected to HTTPS, so HSTS adds nothing here.
  name    = "${var.name}-LDClientsdkCORS"
  comment = "CORS for LD client SDK proxy"

  cors_config {
    access_control_allow_credentials = false
    origin_override                  = true

    access_control_allow_headers {
      items = ["*"]
    }
    access_control_allow_methods {
      items = ["GET", "HEAD", "POST", "OPTIONS"]
    }
    access_control_allow_origins {
      items = ["*"]
    }
    # Date is what LaunchDarkly's events endpoint exposes; the browser SDK reads it from event responses.
    # It reads the X-LD headers from RDN responses.
    access_control_expose_headers {
      items = ["ETag", "Cache-Control", "Content-Type", "Date", "X-LD-FD-Fallback", "X-LD-FD-Fallback-TTL", "X-LD-EnvID"]
    }
  }
}

resource "aws_cloudfront_origin_request_policy" "ld" {
  count   = var.client_side_routes ? 1 : 0
  name    = "${var.name}-LDClientsdkOriginRequest"
  comment = "Forward all query strings, preflight headers and the X-LaunchDarkly-* headers"

  cookies_config {
    cookie_behavior = "none"
  }
  headers_config {
    header_behavior = "whitelist"
    headers {
      items = local.client_side_headers
    }
  }
  query_strings_config {
    query_string_behavior = "all"
  }
}

# Every viewer header except Host (so Authorization, User-Agent and every X-LaunchDarkly-* header,
# including ones SDKs add later), all query strings, and no cookies. Used by the server-side routes and
# the observability routes. Replaces Managed-AllViewerExceptHostHeader, which forwards all cookies.
resource "aws_cloudfront_origin_request_policy" "all_headers_no_cookies" {
  count   = local.all_headers_policy ? 1 : 0
  name    = "${var.name}-LDAllHeadersNoCookies"
  comment = "Forward all viewer headers except Host and all query strings, but no cookies"

  cookies_config {
    cookie_behavior = "none"
  }
  headers_config {
    header_behavior = "allExcept"
    headers {
      items = ["Host"]
    }
  }
  query_strings_config {
    query_string_behavior = "all"
  }
}

resource "aws_cloudfront_cache_policy" "standard" {
  count       = var.client_side_routes ? 1 : 0
  name        = "${var.name}-LDClientsdkCache"
  default_ttl = 300
  max_ttl     = 600
  min_ttl     = 0

  parameters_in_cache_key_and_forwarded_to_origin {
    enable_accept_encoding_brotli = true
    enable_accept_encoding_gzip   = true

    cookies_config {
      cookie_behavior = "none"
    }
    headers_config {
      header_behavior = "whitelist"
      headers {
        items = ["Origin", "User-Agent"]
      }
    }
    query_strings_config {
      query_string_behavior = "all"
    }
  }
}

# Like no_cache, but compressed.
resource "aws_cloudfront_cache_policy" "polling" {
  count       = var.client_side_routes ? 1 : 0
  name        = "${var.name}-LDPollingNoCache"
  comment     = "No caching for RDN polling endpoints, with compression"
  default_ttl = 0
  max_ttl     = 1
  min_ttl     = 0

  parameters_in_cache_key_and_forwarded_to_origin {
    enable_accept_encoding_brotli = true
    enable_accept_encoding_gzip   = true

    cookies_config {
      cookie_behavior = "none"
    }
    headers_config {
      header_behavior = "none"
    }
    query_strings_config {
      query_string_behavior = "all"
    }
  }
}

resource "aws_cloudfront_cache_policy" "no_cache" {
  count       = var.client_side_routes ? 1 : 0
  name        = "${var.name}-LDStreamingNoCache"
  comment     = "Minimal cache policy for SSE streaming endpoints"
  default_ttl = 0
  max_ttl     = 1
  min_ttl     = 0

  parameters_in_cache_key_and_forwarded_to_origin {
    enable_accept_encoding_brotli = false
    enable_accept_encoding_gzip   = false

    cookies_config {
      cookie_behavior = "none"
    }
    headers_config {
      header_behavior = "none"
    }
    query_strings_config {
      query_string_behavior = "all"
    }
  }
}

# pub.observability.app.launchdarkly.com only serves POST /, so its traffic is sent to the proxy under
# /observability and the prefix is stripped before it reaches the origin.
resource "aws_cloudfront_function" "observability_path_rewrite" {
  count   = var.observability_routes ? 1 : 0
  name    = "${var.name}-observability"
  comment = "Strip the /observability prefix for pub.observability.app.launchdarkly.com"
  runtime = "cloudfront-js-2.0"
  publish = true
  code    = <<-EOT
    function handler(event) {
      var request = event.request;
      request.uri = request.uri.replace(/^\/observability/, '') || '/';
      return request;
    }
  EOT
}

# Scanner findings that don't apply to an SDK proxy, each with the reason:
#trivy:ignore:AVD-AWS-0010 Logging is optional; set logging_bucket to turn it on.
#trivy:ignore:AVD-AWS-0011 No WAF: this proxy only forwards to LaunchDarkly. Attach one outside the module if you need it.
resource "aws_cloudfront_distribution" "this" {
  # checkov:skip=CKV_AWS_68:No WAF: this proxy only forwards to LaunchDarkly. Attach one outside the module if you need it.
  # checkov:skip=CKV2_AWS_47:No WAF, so no WAF rule set to check.
  # checkov:skip=CKV_AWS_174:With domain_name the minimum is TLSv1.2_2021. Without it, CloudFront's default certificate can't be restricted.
  # checkov:skip=CKV_AWS_310:LaunchDarkly has no second origin to fail over to.
  # checkov:skip=CKV_AWS_305:An API proxy has no root page.
  # checkov:skip=CKV_AWS_374:SDKs connect from every country; geo restriction would block them.
  enabled             = true
  comment             = "${var.name} - LaunchDarkly SDK and events proxy"
  aliases             = local.use_custom_domain ? [var.domain_name] : []
  default_root_object = ""
  price_class         = var.price_class
  http_version        = "http2"
  is_ipv6_enabled     = true
  tags                = var.tags

  dynamic "origin" {
    for_each = local.origins
    content {
      origin_id   = origin.key
      domain_name = origin.value.domain

      custom_origin_config {
        http_port              = 80
        https_port             = 443
        origin_protocol_policy = "https-only"
        origin_ssl_protocols   = ["TLSv1.2"]
        origin_read_timeout    = origin.value.read_timeout
      }
    }
  }

  default_cache_behavior {
    target_origin_id           = local.default_route.origin
    viewer_protocol_policy     = "redirect-to-https"
    allowed_methods            = local.read_methods
    cached_methods             = local.default_route.cached
    cache_policy_id            = local.default_route.cache_policy
    origin_request_policy_id   = local.default_route.origin_request_policy
    response_headers_policy_id = local.default_route.response_headers_policy
    compress                   = local.default_route.compress
  }

  dynamic "ordered_cache_behavior" {
    for_each = local.cache_behaviors
    iterator = b
    content {
      path_pattern               = b.value.path
      target_origin_id           = b.value.origin
      viewer_protocol_policy     = "redirect-to-https"
      allowed_methods            = b.value.methods
      cached_methods             = b.value.cached
      cache_policy_id            = b.value.cache_policy
      origin_request_policy_id   = b.value.origin_request_policy
      response_headers_policy_id = b.value.response_headers_policy
      compress                   = b.value.compress

      dynamic "function_association" {
        for_each = b.value.rewrite ? [1] : []
        content {
          event_type   = "viewer-request"
          function_arn = aws_cloudfront_function.observability_path_rewrite[0].arn
        }
      }
    }
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    cloudfront_default_certificate = !local.use_custom_domain
    acm_certificate_arn            = local.own_certificate ? var.certificate_arn : (local.manage_dns ? aws_acm_certificate_validation.this[0].certificate_arn : null)
    ssl_support_method             = local.use_custom_domain ? "sni-only" : null
    # CloudFront's default certificate only reports TLSv1, so asking for more causes a permanent diff.
    minimum_protocol_version = local.use_custom_domain ? "TLSv1.2_2021" : "TLSv1"
  }

  lifecycle {
    precondition {
      condition     = var.client_side_routes || var.server_side_routes
      error_message = "Turn on client_side_routes, server_side_routes or both: the proxy needs SDK routes."
    }

    precondition {
      condition     = !local.own_certificate || local.use_custom_domain
      error_message = "certificate_arn needs domain_name: the domain the certificate covers and that you point at the distribution."
    }
  }

  dynamic "logging_config" {
    for_each = var.logging_bucket != "" ? [1] : []
    content {
      bucket          = "${var.logging_bucket}.s3.amazonaws.com"
      include_cookies = false
      prefix          = "cloudfront-logs/"
    }
  }
}
