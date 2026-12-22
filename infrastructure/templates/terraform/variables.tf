variable "name" {
  description = "Prefix for resource names, like the CloudFormation stack name. Must be unique in the account (up to 50 characters)."
  type        = string
  default     = "ld-cloudfront-proxy"

  # The CloudFront Function name is "<name>-observability" and is limited to 64 characters.
  validation {
    condition     = can(regex("^[A-Za-z0-9_-]{1,50}$", var.name))
    error_message = "name must be 1-50 letters, numbers, hyphens or underscores."
  }
}

variable "domain_name" {
  description = "Custom domain for the proxy (e.g. flags.example.com). Creates an ACM certificate and Route 53 record, unless certificate_arn is set. Leave empty to use the CloudFront domain."
  type        = string
  default     = ""
}

variable "hosted_zone_name" {
  description = "Public Route 53 hosted zone for domain_name. Defaults to domain_name without its first label (flags.example.com -> example.com). Required when domain_name is the zone apex."
  type        = string
  default     = ""
}

variable "create_validation_record" {
  description = "Create the certificate's DNS validation record, and delete it on destroy. Set to false if the record already exists, or if other certificates for domain_name rely on it. Not used with certificate_arn."
  type        = bool
  default     = true
}

variable "certificate_arn" {
  description = "ARN of an existing ACM certificate in us-east-1 that covers domain_name, for DNS outside Route 53. The module then creates no certificate, hosted zone lookup or DNS record: create a CNAME from domain_name to the dns_record output yourself. Leave empty to have the module create and validate a certificate in Route 53."
  type        = string
  default     = ""

  validation {
    condition     = var.certificate_arn == "" || can(regex("^arn:aws[a-z-]*:acm:us-east-1:[0-9]{12}:certificate/[A-Za-z0-9-]+$", var.certificate_arn))
    error_message = "certificate_arn must be an ACM certificate ARN in us-east-1, the only region CloudFront accepts certificates from."
  }
}

variable "client_side_routes" {
  description = "Routes for client-side JavaScript SDKs (flags, streaming and events at clientsdk., clientstream. and events.launchdarkly.com)."
  type        = bool
  default     = true
}

variable "server_side_routes" {
  description = "Routes for server-side SDKs: polling (sdk.launchdarkly.com), streaming (stream.launchdarkly.com) and events (events.launchdarkly.com). Never cached; the SDK key in the Authorization header is forwarded."
  type        = bool
  default     = false
}

variable "observability_routes" {
  description = "Routes for the LaunchDarkly observability and session replay browser plugins (/v1/* and /observability). No cookies are forwarded."
  type        = bool
  default     = true
}

variable "stream_read_timeout" {
  description = "Origin response timeout, in seconds, for the streaming origins (clientstream. and stream.launchdarkly.com). CloudFront closes a stream that is silent for longer, so it must exceed LaunchDarkly's heartbeat interval. 120 is the most CloudFront allows without a quota increase; raise it only after AWS raises your account's origin response timeout quota."
  type        = number
  default     = 120

  validation {
    condition     = var.stream_read_timeout >= 1 && floor(var.stream_read_timeout) == var.stream_read_timeout
    error_message = "stream_read_timeout must be a whole number of seconds, at least 1."
  }
}

variable "price_class" {
  description = "CloudFront price class."
  type        = string
  default     = "PriceClass_100"

  validation {
    condition     = contains(["PriceClass_All", "PriceClass_200", "PriceClass_100"], var.price_class)
    error_message = "price_class must be PriceClass_All, PriceClass_200 or PriceClass_100."
  }
}

variable "logging_bucket" {
  description = "Optional S3 bucket for CloudFront access logs (name only, no s3://). Leave empty to disable logging."
  type        = string
  default     = ""
}

variable "tags" {
  description = "Tags for the distribution and certificate. To tag everything that supports tags, use the provider's default_tags instead (see examples/basic)."
  type        = map(string)
  default     = {}
}
