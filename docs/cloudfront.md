# About the CloudFront proxy

This applies to the AWS proxy, whether you deploy it with [CloudFormation](../infrastructure/templates/cloudformation/README.md) or [Terraform](../infrastructure/templates/terraform/README.md). Settings are given by their CloudFormation names, with the Terraform name where it differs.

- [Custom domain in Route 53](#custom-domain-in-route-53)
- [DNS outside Route 53](#dns-outside-route-53-bring-your-own-certificate)
- [Price class options](#price-class-options)
- [Streaming connection timeout](#streaming-connection-timeout)
- [What gets deployed](#what-gets-deployed)
- [Caching](#caching)

## Custom domain in Route 53

The custom domain must have a **public** Route 53 hosted zone in the same AWS account, and **Route 53 must be authoritative** for the domain (the domain's NS records at the registrar must point to Route 53 nameservers).

The stack or module then:

1. Looks up the hosted zone. CloudFormation uses the closest match for your domain in the account, such as `example.com` for `flags.example.com`. Terraform uses the domain without its first label. To choose the zone yourself, set `HostedZoneName` (Terraform: `hosted_zone_name`).
2. Requests an ACM certificate, and creates its DNS validation record in the zone.
3. Waits for ACM to validate the certificate.
4. Creates the CloudFront distribution with that certificate.
5. Creates an `A` record that points your domain at the distribution.

Only domains one level below the zone, such as `flags.example.com`, have been tested. Deeper ones, such as `my.flags.example.com`, may behave differently.

### Check that Route 53 is authoritative

ACM looks for the validation record in public DNS. If your domain's name servers are somewhere else, such as Cloudflare or GoDaddy, ACM never finds the record, and the certificate stays in `PENDING_VALIDATION`.

```bash
# The name servers public DNS uses for your domain
dig +short NS yourdomain.com

# The name servers of your Route 53 hosted zone
aws route53 get-hosted-zone --id YOUR_HOSTED_ZONE_ID \
  --query "DelegationSet.NameServers" --output table
```

If they don't match, [bring your own certificate](#dns-outside-route-53-bring-your-own-certificate) instead. You could also move the domain's DNS to Route 53, but that affects everything on the domain, not only the proxy.

## DNS outside Route 53 (bring your own certificate)

If your DNS isn't in Route 53 in the same account (Cloudflare, GoDaddy, an internal DNS, or another AWS account), bring the certificate yourself:

1. Request or import a certificate for the proxy domain in ACM in **us-east-1**, the only region CloudFront accepts certificates from, and validate it at your DNS provider.
2. Deploy with `UseCustomDomain=true`, `DomainName=flags.my-company-domain.com` and `CertificateArn=<certificate ARN>` (Terraform: `domain_name` and `certificate_arn`).
3. Create a CNAME from the domain to the distribution's domain: the `DnsRecord` output (Terraform: `dns_record`), such as `flags.my-company-domain.com CNAME d111111abcdef8.cloudfront.net`.

The proxy answers on the domain as soon as the CNAME resolves. The certificate stays yours: removing the proxy doesn't delete it. So does the CNAME, so delete that yourself.

## Price class options

The price class limits which CloudFront locations serve your traffic. It isn't a fixed fee: you pay for traffic, and some locations cost more. People outside the class can still use the proxy, but it may be slower for them.

- **PriceClass_100** (default, lowest cost): US, Canada, Mexico, Europe, Israel and Türkiye
- **PriceClass_200**: adds Japan, India, Hong Kong, Indonesia, Malaysia, the Philippines, Singapore, South Korea, Taiwan, Thailand and Vietnam
- **PriceClass_All**: adds South America, Australia, New Zealand, the Middle East and Africa

These groups come from [CloudFront pricing](https://aws.amazon.com/cloudfront/pricing/pay-as-you-go/). Google Cloud and Azure have no price class: Google's load balancer always uses its whole network, and the Azure gateway runs in the one region you choose.

## Streaming connection timeout

CloudFront closes an origin connection that sends nothing for longer than its origin response timeout (`OriginReadTimeout`). The default is **30 seconds**, which drops idle streaming connections between LaunchDarkly heartbeats. This proxy sets it to **120 seconds** on the streaming origins (`clientstream.launchdarkly.com` and `stream.launchdarkly.com`), the maximum without an AWS quota increase. The `StreamReadTimeout` parameter (Terraform: `stream_read_timeout`) changes it.

**Observed behavior** (October 2026, `clientstream.launchdarkly.com` through this proxy):
- Heartbeats arrived 61–90 seconds apart, inside the 120 second timeout
- A stream stayed open for the full 7 minute test with no reconnects
- With the 30 second default, the same stream closed after exactly 30 seconds

**If heartbeat gaps ever exceed 120 seconds:**
- Flag evaluations and updates continue to work correctly
- The LaunchDarkly SDK handles reconnection automatically
- Logs may show frequent connection retry events

**Workaround:** Request a quota increase for the CloudFront origin response timeout, then raise `StreamReadTimeout` (Terraform: `stream_read_timeout`) to match. This requires approval from AWS.

**Margin:** in December 2026, a client-side stream through this proxy stayed open for a full 5 minute test, with at most 89 seconds without a byte. Straight from LaunchDarkly over 10 minutes, the longest gap was 94 seconds. That leaves under 30 seconds of margin, and LaunchDarkly doesn't document its heartbeat interval. If your SDK logs show stream reconnects every 2 minutes, raise the timeout with an AWS quota increase, or use polling.

To check your own proxy, run the [stream drop test](testing.md#streaming-connection-drops).

## What gets deployed

- **CloudFront Distribution**
- **Cache Policies:**
  - Standard Cache Policy (5min default TTL, 10min max TTL) - for flag evaluations
  - No-Cache Policy (0-1s TTL) - for streaming endpoints
  - Polling Policy (0-1s TTL, compressed) - for RDN polling
- **Origin Request Policy** (forwards query strings and key headers)
- **Response Headers Policy** (CORS configuration for client-side SDKs)
- **Origin Request Policy** for the server-side and observability routes (every header except `Host`, no cookies)
- **CloudFront Function** that removes the `/observability` prefix for the session replay route

The client-side policies are created only with client-side routes on, the function only with observability routes on.

With a custom domain, also:
- **ACM certificate** for the domain, validated with a DNS record in your Route 53 hosted zone
- **Route 53 alias record** pointing the domain at the distribution
- **Hosted zone lookup** (CloudFormation only): a Lambda function, its IAM role and its log group, which find the hosted zone for your domain while the stack deploys. The role can only read hosted zones and certificates, delete the proxy domain's certificate validation record, and write the function's logs. With `CertificateArn`, none of this is created. The Terraform module looks the zone up directly and creates no IAM roles or Lambda functions.

The observability routes don't cache, and they pass through LaunchDarkly's own CORS headers. They forward every request header except `Host`, but no cookies. Every LaunchDarkly route forwards the `X-LaunchDarkly-*` headers the SDKs send (user agent, event schema, payload ID, wrapper, tags and instance ID). No route forwards cookies.

[Where requests go](../README.md#where-requests-go) lists the LaunchDarkly hosts.

## Caching

Streams and RDN polling are cached for at most 1 second, so updates arrive in real time. Server-side and observability routes are never cached.

Flag polling shows as `RefreshHit` rather than `Hit`: LaunchDarkly sends `Cache-Control: max-age=0` with an ETag, so CloudFront checks with LaunchDarkly on every request instead of serving a stored copy. This keeps flag values current.
