# Checks the proxy's routing and settings with a mocked AWS provider, so no AWS account is needed:
#   terraform init && terraform test

mock_provider "aws" {
  mock_data "aws_cloudfront_cache_policy" {
    defaults = { id = "4135ea2d-6df8-44a3-9df3-4b5a84be39ad", name = "Managed-CachingDisabled" }
  }
  mock_data "aws_region" {
    defaults = { endpoint = "ec2.us-east-1.amazonaws.com" }
  }
  mock_data "aws_route53_zone" {
    defaults = { zone_id = "Z0000000000000000000" }
  }
  # The provider checks ARN format, so generated values need to look like ARNs.
  mock_resource "aws_cloudfront_function" {
    defaults = { arn = "arn:aws:cloudfront::123456789012:function/ld-cloudfront-proxy-observability" }
  }
  mock_resource "aws_acm_certificate" {
    defaults = {
      arn = "arn:aws:acm:us-east-1:123456789012:certificate/00000000-0000-0000-0000-000000000000"
      domain_validation_options = [{
        domain_name           = "flags.example.com"
        resource_record_name  = "_abc.flags.example.com."
        resource_record_type  = "CNAME"
        resource_record_value = "_xyz.acm-validations.aws."
      }]
    }
  }
  mock_resource "aws_acm_certificate_validation" {
    defaults = { certificate_arn = "arn:aws:acm:us-east-1:123456789012:certificate/00000000-0000-0000-0000-000000000000" }
  }
}

run "cloudfront_domain" {
  command = apply

  assert {
    condition     = alltrue([for o in aws_cloudfront_distribution.this.origin : o.custom_origin_config[0].origin_read_timeout == 120 if contains(["LDClientStreamOrigin", "LDStreamOrigin"], o.origin_id)])
    error_message = "The streaming origins must have a 120s read timeout, or streams drop between heartbeats."
  }

  assert {
    condition     = alltrue([for o in aws_cloudfront_distribution.this.origin : o.custom_origin_config[0].origin_read_timeout == 30 if !contains(["LDClientStreamOrigin", "LDStreamOrigin"], o.origin_id)])
    error_message = "Only the streaming origins should change the 30s read timeout."
  }

  assert {
    condition     = [for b in aws_cloudfront_distribution.this.ordered_cache_behavior : b.path_pattern] == ["/v1/*", "/observability*", "/stream/eval/*", "/sdk/poll/eval*", "/sdk/stream/eval*", "/sdk/eval/users/*", "/eval/*", "/sdk/evalx/*", "/events/*", "/goals/*", "/sdk/*", "/stream/*", "/clientstream/*"]
    error_message = "By default, only the client-side and observability routes exist, in this order."
  }

  assert {
    condition     = aws_cloudfront_distribution.this.default_cache_behavior[0].target_origin_id == "LDClientSdkOrigin" && aws_cloudfront_distribution.this.default_cache_behavior[0].cache_policy_id == aws_cloudfront_cache_policy.standard[0].id
    error_message = "With client-side routes on, unmatched paths go to clientsdk.launchdarkly.com as before."
  }

  assert {
    condition = {
      for b in aws_cloudfront_distribution.this.ordered_cache_behavior : b.path_pattern => one([for o in aws_cloudfront_distribution.this.origin : o.domain_name if o.origin_id == b.target_origin_id])
      if startswith(b.path_pattern, "/sdk/") || b.path_pattern == "/eval/*"
      } == {
      "/sdk/poll/eval*"   = "clientsdk.launchdarkly.com"
      "/sdk/evalx/*"      = "clientsdk.launchdarkly.com"
      "/sdk/eval/users/*" = "clientsdk.launchdarkly.com"
      "/sdk/*"            = "clientsdk.launchdarkly.com"
      "/sdk/stream/eval*" = "clientstream.launchdarkly.com"
      "/eval/*"           = "clientstream.launchdarkly.com"
    }
    error_message = "Polling must go to clientsdk.launchdarkly.com and streaming to clientstream.launchdarkly.com."
  }

  assert {
    condition     = one([for b in aws_cloudfront_distribution.this.ordered_cache_behavior : b.cache_policy_id == aws_cloudfront_cache_policy.polling[0].id && b.compress if b.path_pattern == "/sdk/poll/eval*"])
    error_message = "RDN polling must be compressed and not cached."
  }

  assert {
    condition     = [for b in aws_cloudfront_distribution.this.ordered_cache_behavior : b.path_pattern if length(b.function_association) > 0] == ["/observability*"]
    error_message = "Only /observability* should run the path rewrite function."
  }

  assert {
    condition     = alltrue([for b in slice(aws_cloudfront_distribution.this.ordered_cache_behavior, 0, 2) : b.response_headers_policy_id == null || b.response_headers_policy_id == ""])
    error_message = "Observability routes must pass through the origins' CORS headers."
  }

  assert {
    condition     = contains(aws_cloudfront_response_headers_policy.cors[0].cors_config[0].access_control_expose_headers[0].items, "Date")
    error_message = "The CORS policy must expose the Date header."
  }

  assert {
    condition     = aws_cloudfront_distribution.this.viewer_certificate[0].cloudfront_default_certificate && length(aws_route53_record.proxy) == 0 && length(aws_acm_certificate.this) == 0
    error_message = "Without domain_name, the CloudFront certificate is used and no certificate or DNS record is created."
  }

  assert {
    condition     = output.proxy_url == "https://${aws_cloudfront_distribution.this.domain_name}"
    error_message = "proxy_url should be the CloudFront domain."
  }

  assert {
    condition     = output.dns_record == null
    error_message = "dns_record is only set for a certificate you bring."
  }
}

run "client_routes_forward_launchdarkly_headers" {
  command = apply

  assert {
    condition = alltrue([for h in [
      "X-LaunchDarkly-User-Agent", "X-LaunchDarkly-Event-Schema", "X-LaunchDarkly-Payload-ID",
      "X-LaunchDarkly-Wrapper", "X-LaunchDarkly-Tags", "X-LaunchDarkly-Instance-Id",
    ] : contains(aws_cloudfront_origin_request_policy.ld[0].headers_config[0].headers[0].items, h)])
    error_message = "The client-side origin request policy must forward the X-LaunchDarkly-* headers the SDKs send."
  }

  assert {
    condition     = length(aws_cloudfront_origin_request_policy.ld[0].headers_config[0].headers[0].items) <= 10
    error_message = "An origin request policy can list at most 10 headers without a quota increase."
  }

  assert {
    condition     = alltrue([for b in aws_cloudfront_distribution.this.ordered_cache_behavior : b.origin_request_policy_id == aws_cloudfront_origin_request_policy.ld[0].id if !contains(["/v1/*", "/observability*"], b.path_pattern)])
    error_message = "Every client-side route must use the origin request policy that forwards the X-LaunchDarkly-* headers."
  }
}

run "fdv2_client_stream_is_a_stream" {
  command = apply

  assert {
    condition = alltrue([for b in aws_cloudfront_distribution.this.ordered_cache_behavior : (
      b.target_origin_id == "LDClientStreamOrigin" && b.cache_policy_id == aws_cloudfront_cache_policy.no_cache[0].id && !b.compress && contains(b.allowed_methods, "POST")
    ) if b.path_pattern == "/sdk/stream/eval*"])
    error_message = "/sdk/stream/eval (FDv2 client streaming, GET and POST) must go to the streaming origin, uncached and uncompressed, not to /sdk/* with its 30s timeout."
  }
}

run "observability_routes_forward_no_cookies" {
  command = apply

  assert {
    condition     = alltrue([for b in slice(aws_cloudfront_distribution.this.ordered_cache_behavior, 0, 2) : b.origin_request_policy_id == aws_cloudfront_origin_request_policy.all_headers_no_cookies[0].id])
    error_message = "Observability routes must use the origin request policy that forwards no cookies."
  }

  assert {
    condition     = aws_cloudfront_origin_request_policy.all_headers_no_cookies[0].cookies_config[0].cookie_behavior == "none"
    error_message = "The observability routes' origin request policy must forward no cookies."
  }

  assert {
    condition     = aws_cloudfront_origin_request_policy.all_headers_no_cookies[0].headers_config[0].header_behavior == "allExcept" && aws_cloudfront_origin_request_policy.all_headers_no_cookies[0].headers_config[0].headers[0].items == toset(["Host"])
    error_message = "The observability routes must still forward every viewer header except Host."
  }

  assert {
    condition = alltrue(concat(
      [for p in aws_cloudfront_origin_request_policy.ld : p.cookies_config[0].cookie_behavior == "none"],
      [for p in aws_cloudfront_cache_policy.standard : p.parameters_in_cache_key_and_forwarded_to_origin[0].cookies_config[0].cookie_behavior == "none"],
      [for p in aws_cloudfront_cache_policy.no_cache : p.parameters_in_cache_key_and_forwarded_to_origin[0].cookies_config[0].cookie_behavior == "none"],
    ))
    error_message = "No route may forward cookies."
  }
}

run "server_side_routes" {
  command = apply

  variables {
    server_side_routes = true
  }

  assert {
    condition     = [for b in aws_cloudfront_distribution.this.ordered_cache_behavior : b.path_pattern] == ["/v1/*", "/observability*", "/sdk/latest-*", "/sdk/poll", "/sdk/flags*", "/sdk/segments*", "/sdk/stream", "/all", "/flags", "/bulk", "/diagnostic", "/stream/eval/*", "/sdk/poll/eval*", "/sdk/stream/eval*", "/sdk/eval/users/*", "/eval/*", "/sdk/evalx/*", "/events/*", "/goals/*", "/sdk/*", "/stream/*", "/clientstream/*"]
    error_message = "Server-side routes must come before the client-side /sdk/* route, or it takes their requests."
  }

  assert {
    condition = alltrue([for b in aws_cloudfront_distribution.this.ordered_cache_behavior : b.target_origin_id == lookup({
      "/sdk/latest-*" = "LDSdkOrigin", "/sdk/poll" = "LDSdkOrigin", "/sdk/flags*" = "LDSdkOrigin", "/sdk/segments*" = "LDSdkOrigin",
      "/sdk/stream"   = "LDStreamOrigin", "/all" = "LDStreamOrigin", "/flags" = "LDStreamOrigin",
      "/bulk"         = "LDEventsOrigin", "/diagnostic" = "LDEventsOrigin",
    }, b.path_pattern, b.target_origin_id)])
    error_message = "Server-side polling goes to sdk., streaming to stream. and events to events.launchdarkly.com."
  }

  # Server-side SDKs send the SDK key in Authorization. CloudFront drops it on GET unless a policy
  # forwards it, and a response must never be cached under an SDK key.
  assert {
    condition = alltrue([for b in slice(aws_cloudfront_distribution.this.ordered_cache_behavior, 2, 11) : (
      b.cache_policy_id == data.aws_cloudfront_cache_policy.caching_disabled.id &&
      b.origin_request_policy_id == aws_cloudfront_origin_request_policy.all_headers_no_cookies[0].id &&
      (b.response_headers_policy_id == null || b.response_headers_policy_id == "") &&
      !b.compress
    )])
    error_message = "Server-side routes must not cache, must forward Authorization and the X-LaunchDarkly-* headers, and must not compress."
  }

  assert {
    condition     = data.aws_cloudfront_cache_policy.caching_disabled.name == "Managed-CachingDisabled"
    error_message = "Server-side routes must use the managed CachingDisabled policy (TTL 0)."
  }

  assert {
    condition     = alltrue([for p in concat(aws_cloudfront_cache_policy.standard, aws_cloudfront_cache_policy.no_cache) : !contains(try(p.parameters_in_cache_key_and_forwarded_to_origin[0].headers_config[0].headers[0].items, []), "Authorization")])
    error_message = "No cache policy may key a cached response on Authorization."
  }

  assert {
    condition     = alltrue([for b in aws_cloudfront_distribution.this.ordered_cache_behavior : contains(b.allowed_methods, "POST") if contains(["/bulk", "/diagnostic"], b.path_pattern)])
    error_message = "Server-side event routes must allow POST."
  }

  assert {
    condition     = one([for o in aws_cloudfront_distribution.this.origin : o.domain_name if o.origin_id == "LDStreamOrigin"]) == "stream.launchdarkly.com" && one([for o in aws_cloudfront_distribution.this.origin : o.domain_name if o.origin_id == "LDSdkOrigin"]) == "sdk.launchdarkly.com"
    error_message = "The server-side origins are stream. and sdk.launchdarkly.com."
  }
}

# What the Relay Proxy builder deploys: server-side SDKs only.
run "server_side_only" {
  command = apply

  variables {
    client_side_routes = false
    server_side_routes = true
  }

  assert {
    condition     = [for b in aws_cloudfront_distribution.this.ordered_cache_behavior : b.path_pattern] == ["/v1/*", "/observability*", "/sdk/latest-*", "/sdk/poll", "/sdk/flags*", "/sdk/segments*", "/sdk/stream", "/all", "/flags", "/bulk", "/diagnostic"]
    error_message = "With client-side routes off, no client-side route may exist."
  }

  assert {
    condition = (
      aws_cloudfront_distribution.this.default_cache_behavior[0].target_origin_id == "LDSdkOrigin" &&
      aws_cloudfront_distribution.this.default_cache_behavior[0].cache_policy_id == data.aws_cloudfront_cache_policy.caching_disabled.id &&
      aws_cloudfront_distribution.this.default_cache_behavior[0].origin_request_policy_id == aws_cloudfront_origin_request_policy.all_headers_no_cookies[0].id &&
      (aws_cloudfront_distribution.this.default_cache_behavior[0].response_headers_policy_id == null || aws_cloudfront_distribution.this.default_cache_behavior[0].response_headers_policy_id == "")
    )
    error_message = "With client-side routes off, unmatched paths go to sdk.launchdarkly.com, uncached, with Authorization."
  }

  assert {
    condition     = length(aws_cloudfront_cache_policy.standard) == 0 && length(aws_cloudfront_cache_policy.no_cache) == 0 && length(aws_cloudfront_origin_request_policy.ld) == 0 && length(aws_cloudfront_response_headers_policy.cors) == 0
    error_message = "With client-side routes off, the client-side policies aren't created (each account has a quota of 20 of each)."
  }

  assert {
    condition     = length(aws_cloudfront_function.observability_path_rewrite) == 1
    error_message = "The observability routes stay on unless turned off."
  }
}

run "no_observability" {
  command = apply

  variables {
    observability_routes = false
  }

  assert {
    condition     = length([for b in aws_cloudfront_distribution.this.ordered_cache_behavior : b if contains(["/v1/*", "/observability*"], b.path_pattern)]) == 0
    error_message = "With observability_routes off, there are no observability routes."
  }

  assert {
    condition     = length(aws_cloudfront_function.observability_path_rewrite) == 0 && length(aws_cloudfront_origin_request_policy.all_headers_no_cookies) == 0
    error_message = "With observability and server-side routes off, the function and the all-headers policy aren't created."
  }
}

run "no_sdk_routes" {
  command = plan

  variables {
    client_side_routes = false
    server_side_routes = false
  }

  expect_failures = [aws_cloudfront_distribution.this]
}

run "stream_read_timeout" {
  command = apply

  variables {
    server_side_routes  = true
    stream_read_timeout = 180
  }

  assert {
    condition     = [for o in aws_cloudfront_distribution.this.origin : o.custom_origin_config[0].origin_read_timeout if contains(["LDClientStreamOrigin", "LDStreamOrigin"], o.origin_id)] == [180, 180]
    error_message = "stream_read_timeout sets the read timeout of both streaming origins."
  }
}

run "stream_read_timeout_too_low" {
  command = plan

  variables {
    stream_read_timeout = 0
  }

  expect_failures = [var.stream_read_timeout]
}

run "own_certificate" {
  command = apply

  variables {
    domain_name     = "flags.example.org"
    certificate_arn = "arn:aws:acm:us-east-1:123456789012:certificate/11111111-1111-1111-1111-111111111111"
  }

  assert {
    condition     = length(data.aws_route53_zone.this) == 0 && length(aws_acm_certificate.this) == 0 && length(aws_route53_record.certificate_validation) == 0 && length(aws_route53_record.proxy) == 0
    error_message = "With certificate_arn, no Route 53 zone is needed and no certificate or DNS record is created."
  }

  assert {
    condition     = aws_cloudfront_distribution.this.viewer_certificate[0].acm_certificate_arn == var.certificate_arn && aws_cloudfront_distribution.this.viewer_certificate[0].ssl_support_method == "sni-only" && aws_cloudfront_distribution.this.viewer_certificate[0].minimum_protocol_version == "TLSv1.2_2021"
    error_message = "The distribution should use the certificate it is given, over SNI with TLS 1.2."
  }

  assert {
    condition     = aws_cloudfront_distribution.this.aliases == toset(["flags.example.org"])
    error_message = "The distribution should answer on the custom domain."
  }

  assert {
    condition     = output.dns_record == { name = "flags.example.org", type = "CNAME", value = aws_cloudfront_distribution.this.domain_name }
    error_message = "dns_record should tell the customer which CNAME to create."
  }

  assert {
    condition     = output.certificate_arn == var.certificate_arn && output.hosted_zone_id == null && output.proxy_url == "https://flags.example.org"
    error_message = "Outputs should reflect the certificate given and no hosted zone."
  }
}

run "own_certificate_without_domain" {
  command = plan

  variables {
    certificate_arn = "arn:aws:acm:us-east-1:123456789012:certificate/11111111-1111-1111-1111-111111111111"
  }

  expect_failures = [aws_cloudfront_distribution.this]
}

run "own_certificate_outside_us_east_1" {
  command = plan

  variables {
    domain_name     = "flags.example.org"
    certificate_arn = "arn:aws:acm:eu-west-1:123456789012:certificate/11111111-1111-1111-1111-111111111111"
  }

  expect_failures = [var.certificate_arn]
}

run "custom_domain" {
  command = apply

  variables {
    domain_name = "flags.example.com"
  }

  assert {
    condition     = local.hosted_zone_name == "example.com"
    error_message = "The hosted zone should default to the parent domain."
  }

  assert {
    condition     = aws_cloudfront_distribution.this.aliases == toset(["flags.example.com"])
    error_message = "The distribution should use the custom domain."
  }

  assert {
    condition     = aws_cloudfront_distribution.this.viewer_certificate[0].ssl_support_method == "sni-only" && aws_cloudfront_distribution.this.viewer_certificate[0].minimum_protocol_version == "TLSv1.2_2021"
    error_message = "The custom domain should use the ACM certificate over SNI with TLS 1.2."
  }

  assert {
    condition     = aws_route53_record.certificate_validation[0].allow_overwrite == false
    error_message = "The module must not take over a validation record it didn't create."
  }

  assert {
    condition     = aws_route53_record.proxy[0].name == "flags.example.com" && aws_route53_record.proxy[0].type == "A"
    error_message = "An alias record should point the custom domain at the distribution."
  }

  assert {
    condition     = output.proxy_url == "https://flags.example.com"
    error_message = "proxy_url should be the custom domain."
  }
}

run "existing_validation_record" {
  command = apply

  variables {
    domain_name              = "flags.example.com"
    create_validation_record = false
  }

  assert {
    condition     = length(aws_route53_record.certificate_validation) == 0
    error_message = "A validation record the module didn't create must stay out of its state, or destroy would delete it."
  }
}

run "name_too_long" {
  command = plan

  variables {
    name = "a-name-that-is-much-too-long-for-a-cloudfront-function"
  }

  expect_failures = [var.name]
}

run "apex_domain_without_zone" {
  command = plan

  variables {
    domain_name = "example.com"
  }

  expect_failures = [data.aws_route53_zone.this]
}

run "apex_domain_with_zone" {
  command = plan

  variables {
    domain_name      = "example.com"
    hosted_zone_name = "example.com"
  }

  assert {
    condition     = local.hosted_zone_name == "example.com"
    error_message = "An apex domain should use the hosted_zone_name it is given."
  }
}

run "provider_outside_us_east_1" {
  command = plan

  override_data {
    target = data.aws_region.current
    values = { endpoint = "ec2.eu-west-1.amazonaws.com" }
  }

  variables {
    domain_name = "flags.example.com"
  }

  expect_failures = [aws_acm_certificate.this]
}
