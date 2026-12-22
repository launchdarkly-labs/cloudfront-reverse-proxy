# Deploys the proxy to a real AWS account with every route group on, sends requests through each route
# (and holds a client-side and a server-side stream open past CloudFront's 120s read timeout), switches
# to server-side routes only and checks again, then destroys everything, even when an assertion fails.
# Needs AWS credentials, a LaunchDarkly client-side ID and server-side SDK key for one environment, and
# Python 3 for the stream probe. Without domain_name it uses the CloudFront domain; with it, a public
# Route 53 hosted zone for the domain. It's kept out of tests/ so the offline tests still run on
# Terraform 1.7, which doesn't allow variable blocks in test files:
#
#   terraform init -test-directory=tests/integration
#   TF_VAR_sdk_key=<SDK key> terraform test -test-directory=tests/integration \
#     -var client_side_id=<id> -var run_id=<unique id> [-var domain_name=proxy-test.example.com]
#
# Pass the SDK key in the environment, not on the command line. Takes about 25 minutes: CloudFront
# deploying, updating and deleting the distribution, and the 5-minute stream holds.

variable "run_id" {
  description = "Unique ID for this run, added to every resource as the run-id tag."
  type        = string
}

variable "client_side_id" {
  description = "LaunchDarkly client-side ID"
  type        = string
}

variable "sdk_key" {
  description = "LaunchDarkly server-side SDK key for the same environment"
  type        = string
  sensitive   = true
}

variable "domain_name" {
  description = "Custom domain in a public Route 53 hosted zone, or empty for the CloudFront domain."
  type        = string
  default     = ""
}

variable "name_prefix" {
  description = "Prefix for the proxy name; a hash of run_id is added."
  type        = string
  default     = "ld-proxy-it"
}

variable "extra_tags" {
  description = "More tags for every resource, alongside run-id."
  type        = map(string)
  default     = {}
}

variable "stream_hold_seconds" {
  description = "How long to hold the streams open."
  type        = number
  default     = 300
}

variable "results_file" {
  description = "Optional file for the stream probes' timings."
  type        = string
  default     = ""
}

provider "aws" {
  region = "us-east-1"

  # Lets a cleanup check find anything this run leaves behind:
  #   aws resourcegroupstaggingapi get-resources --tag-filters Key=run-id,Values=<run_id>
  default_tags {
    tags = merge(var.extra_tags, { run-id = var.run_id })
  }
}

run "deploy" {
  command = apply

  variables {
    name               = "${var.name_prefix}-${substr(sha1(var.run_id), 0, 8)}"
    tags               = merge(var.extra_tags, { purpose = "integration-test" })
    server_side_routes = true
  }

  assert {
    condition     = output.proxy_url == (var.domain_name != "" ? "https://${var.domain_name}" : "https://${aws_cloudfront_distribution.this.domain_name}")
    error_message = "proxy_url should be the custom domain, or the CloudFront domain without one."
  }

  assert {
    condition     = one(aws_acm_certificate_validation.this[*].certificate_arn) == one(aws_acm_certificate.this[*].arn)
    error_message = "The certificate should be validated before the distribution uses it."
  }

  assert {
    condition     = aws_cloudfront_distribution.this.status == "Deployed"
    error_message = "The distribution should finish deploying."
  }
}

run "routes" {
  command = apply

  module {
    source = "./tests/http"
  }

  variables {
    proxy_url   = run.deploy.proxy_url
    context_key = "tf-integration-${var.run_id}"
    server_side = true
  }

  assert {
    condition     = output.poll.status == 200 && can(jsondecode(output.poll.body))
    error_message = "Flag polling through the proxy returned HTTP ${output.poll.status}."
  }

  assert {
    condition     = output.client_fdv2_poll.status == 200
    error_message = "RDN polling (/sdk/poll/eval) through the proxy returned HTTP ${output.client_fdv2_poll.status}."
  }

  assert {
    condition     = output.client_fdv2_poll_post.status == 200
    error_message = "RDN polling with usePost (POST /sdk/poll/eval) through the proxy returned HTTP ${output.client_fdv2_poll_post.status}."
  }

  assert {
    condition     = output.poll.headers["Access-Control-Allow-Origin"] == "*"
    error_message = "Flag routes should answer with the proxy's CORS policy."
  }

  assert {
    condition     = output.events.status == 202
    error_message = "Events through the proxy returned HTTP ${output.events.status}."
  }

  assert {
    condition     = output.otlp.status == 200
    error_message = "OTLP traces through the proxy (/v1/traces) returned HTTP ${output.otlp.status}."
  }

  assert {
    condition     = output.observability.status == 200 && strcontains(output.observability.body, "__typename")
    error_message = "Session GraphQL through the proxy (/observability) returned HTTP ${output.observability.status}."
  }

  # The proxy's own CORS policy answers "*" without credentials, so an echoed Origin with credentials
  # can only have come from the otel origin.
  assert {
    condition     = output.otlp.headers["Access-Control-Allow-Origin"] == "https://proxy-test.example" && output.otlp.headers["Access-Control-Allow-Credentials"] == "true"
    error_message = "Observability routes should pass through the origin's CORS headers instead of the proxy's policy."
  }

  assert {
    condition     = output.client_stream.status == "200" && output.client_stream.first_event == "put"
    error_message = "The client-side stream (/eval) returned HTTP ${output.client_stream.status}, first event \"${output.client_stream.first_event}\"."
  }

  assert {
    condition     = output.client_stream.closed_by == "probe"
    error_message = "The client-side stream closed after ${output.client_stream.seconds_open}s (${output.client_stream.closed_by}); the longest silence was ${output.client_stream.max_silence}s."
  }

  assert {
    condition     = output.client_fdv2_stream.status == "200" && output.client_fdv2_stream.closed_by == "probe"
    error_message = "The FDv2 client-side stream (/sdk/stream/eval) returned HTTP ${output.client_fdv2_stream.status} and closed after ${output.client_fdv2_stream.seconds_open}s (${output.client_fdv2_stream.closed_by})."
  }

  # Server-side SDKs.

  assert {
    condition     = output.server_poll.status == 200 && output.server_poll.has_flags
    error_message = "Server-side polling (/sdk/latest-all) returned HTTP ${output.server_poll.status}, or no flags: the SDK key in Authorization may not reach LaunchDarkly."
  }

  assert {
    condition     = output.server_poll_again.status == 200 && !startswith(output.server_poll_again.x_cache, "Hit")
    error_message = "A second server-side poll was answered from CloudFront's cache (X-Cache: ${output.server_poll_again.x_cache})."
  }

  assert {
    condition     = output.server_poll_no_auth.status == 401 && !startswith(output.server_poll_no_auth.x_cache, "Hit")
    error_message = "A server-side poll without the SDK key returned HTTP ${output.server_poll_no_auth.status} (X-Cache: ${output.server_poll_no_auth.x_cache}); it must be refused, never served from cache."
  }

  assert {
    condition     = output.server_fdv2_poll.status == 200
    error_message = "FDv2 server-side polling (/sdk/poll) returned HTTP ${output.server_fdv2_poll.status}."
  }

  assert {
    condition     = output.server_events.status == 202
    error_message = "Server-side events (/bulk) returned HTTP ${output.server_events.status}."
  }

  assert {
    condition     = output.server_stream.status == "200" && output.server_stream.first_event == "put"
    error_message = "The server-side stream (/all) returned HTTP ${output.server_stream.status}, first event \"${output.server_stream.first_event}\"."
  }

  assert {
    condition     = output.server_stream.closed_by == "probe"
    error_message = "The server-side stream closed after ${output.server_stream.seconds_open}s (${output.server_stream.closed_by}); the longest silence was ${output.server_stream.max_silence}s."
  }

  assert {
    condition     = output.server_fdv2_stream.status == "200" && output.server_fdv2_stream.closed_by == "probe"
    error_message = "The FDv2 server-side stream (/sdk/stream) returned HTTP ${output.server_fdv2_stream.status} and closed after ${output.server_fdv2_stream.seconds_open}s (${output.server_fdv2_stream.closed_by})."
  }
}

# What the Relay Proxy builder deploys: server-side routes only. Unmatched paths go to sdk.launchdarkly.com.
run "server_side_only" {
  command = apply

  variables {
    name               = "${var.name_prefix}-${substr(sha1(var.run_id), 0, 8)}"
    tags               = merge(var.extra_tags, { purpose = "integration-test" })
    client_side_routes = false
    server_side_routes = true
  }

  assert {
    condition     = aws_cloudfront_distribution.this.status == "Deployed" && length(aws_cloudfront_cache_policy.standard) == 0
    error_message = "The distribution should redeploy without the client-side routes and policies."
  }
}

run "server_side_only_routes" {
  command = apply

  module {
    source = "./tests/http"
  }

  variables {
    proxy_url           = run.server_side_only.proxy_url
    context_key         = "tf-integration-${var.run_id}"
    client_side         = false
    server_side         = true
    stream_hold_seconds = 30
  }

  assert {
    condition     = output.server_poll.status == 200 && output.server_poll.has_flags
    error_message = "Server-side polling with client-side routes off returned HTTP ${output.server_poll.status}."
  }

  assert {
    condition     = output.server_poll_no_auth.status == 401
    error_message = "A server-side poll without the SDK key returned HTTP ${output.server_poll_no_auth.status}."
  }

  assert {
    condition     = output.server_events.status == 202
    error_message = "Server-side events with client-side routes off returned HTTP ${output.server_events.status}."
  }

  assert {
    condition     = output.server_stream.status == "200" && output.server_stream.first_event == "put"
    error_message = "The server-side stream with client-side routes off returned HTTP ${output.server_stream.status}."
  }

  assert {
    condition     = output.otlp.status == 200
    error_message = "Observability routes should still work with client-side routes off."
  }
}
