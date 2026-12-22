# Google Cloud as a reverse proxy for LaunchDarkly SDKs

Researched 2026-12-22. It aims to match the routing in this repo's [Terraform module](../../infrastructure/templates/terraform/main.tf) with a Google Cloud load balancer, deployed with Terraform. For nginx, see [nginx-reverse-proxy.md](nginx-reverse-proxy.md).

- **Tested** means run locally on that date: Terraform 1.14.3 `validate`, `plan` and `test` with a fake token or a mocked provider, or a TLS handshake or DNS lookup against LaunchDarkly. No Google Cloud resources were created and no request went through a load balancer.
- **Not verified** means no primary source settled it. Those points are in the [test plan](#11-live-test-plan).
- **Search excerpt** means the claim comes from a search result, not the page itself.
- Google's pages were read through a tool that returns excerpts and summaries, so check the wording before quoting this file elsewhere.

## Summary

**The candidate design works on paper: a global external Application Load Balancer with one internet NEG for each LaunchDarkly host. Leave Cloud CDN off.** REPORT requests and unbuffered streaming still need a live test.

- **Streams have a total limit, not an idle limit.** The backend service timeout covers the whole response, even while data is flowing. Set it to 86,400 seconds (24 hours) on the streaming backends. The 30-second default would cut every stream at 30 seconds, whatever the heartbeats do.
- **Set the timeout on the backend service, not in the URL map.** The URL map timeout is ignored without a custom retry policy, and internet NEGs don't support retry policies.
- **Events aren't retried by the load balancer,** so it can't duplicate them.
- **Every CloudFront path pattern in the module can be expressed** with route rules. Path rules can't express all of them.
- **The `Host` header must be set on each backend service.** Google charges $0.75 per million requests for that.
- **Terraform can take over a customer's DNS record.** `google_dns_record_set` replaces an existing record with the same name and type, and destroy then deletes it. Guard against this, or leave DNS to the customer.
- **There is no default HTTPS hostname.** A custom domain is needed for real use.
- **Request logging is off by default** for a backend service. Set it off explicitly.
- Fixed cost is about $18 a month, plus traffic.

## 1. Streaming (SSE)

| Question | Answer |
|---|---|
| Is SSE supported? | Google names server-sent events as a streaming response that the backend service timeout [applies to][dist]. |
| Is the response buffered? | **Not verified.** No page found says whether the load balancer buffers responses. |
| HTTP version to LaunchDarkly | With protocol `HTTPS`, the load balancer uses [HTTP/1.1][dist]. `HTTP2` is [also allowed][neg] for internet NEGs. |
| HTTP version from clients | HTTP/1.0, 1.1, 2 or 3. HTTP/2 [can't be turned off][dist] on the load balancer. |
| Compression | `compression_mode` on the backend service [controls it][bs-api]. Leave it unset or `DISABLED`, so LaunchDarkly's own encoding should pass through. |

**Use `HTTPS` (HTTP/1.1) to LaunchDarkly.** With HTTP/2, Google warns of [many more TCP connections and no connection pooling][overview], and limits concurrent streams on a connection to 100. SSE doesn't need HTTP/2 on that side. All seven LaunchDarkly hosts accept both versions (tested).

**HTTP/3:** a QUIC session closes after the shorter of the client's idle timeout and [240 seconds][dist]. LaunchDarkly's heartbeats, [61-94 seconds apart](../../README.md#streaming-connection-timeout), fit inside Google's part of that. If the live test shows drops, set `quic_override = "DISABLE"` on the HTTPS proxy.

## 2. Timeouts and retries

### Which timeout applies

Google's [request distribution page][dist] does contradict itself:

1. The timeout section says that when `routeAction.timeout` is set, the backend service timeout is ignored.
2. The same section says that for global external load balancers without a custom retry policy, "each attempt is still limited by the backend service timeout."
3. The retries section says the load balancer "ignores the `routeAction.timeout` value if there is no custom retry policy."

Statements 2 and 3 are specific to global external load balancers, so they are read here as exceptions to statement 1. Internet NEGs [don't support retry policies][neg], so the exception always applies to this design. **The backend service timeout is the one that counts.** Don't set `routeAction.timeout`: if this reading is wrong, leaving it unset still gives the [backend service value][dist].

### What it measures

| Setting | Meaning | Value |
|---|---|---|
| `timeout_sec`, normal and SSE responses | **Total.** The backend must finish the whole response in this time, [even if it sends data continuously][dist] | Default 30s. Accepts up to 2,147,483,647, but the effective maximum is [86,400s][dist] |
| `timeout_sec`, gRPC bidirectional streams | Idle. This is the source of the "at least once per backend service timeout" sentence. [It doesn't cover SSE][dist] | Not used here |
| `timeout_sec`, WebSockets | Has [its own rules][dist] | Not used here |
| `maxStreamDuration` | [Only for `INTERNAL_SELF_MANAGED`][bs-api] | Not available |
| Client keepalive | Idle time [between requests][dist] on a client connection, not during a response | Default 610s, 5-1,200s |
| Backend keepalive | The same, on the LaunchDarkly side | [Fixed at 600s][dist] |

- **Recommended:** 86,400s for `clientstream` and `stream`, and 30s for the rest, matching the CloudFront module.
- No lower maximum for internet NEGs was found. **Not verified** live.
- No separate idle timeout for an open HTTP response was found. So unlike CloudFront's 120s limit, a longer heartbeat gap shouldn't drop a stream. The cost is that the load balancer may not notice a dead stream. The browser SDK has [its own 5-minute read timeout](nginx-reverse-proxy.md#2-streaming-sse).
- Google [doesn't guarantee][dist] that a TCP connection lasts for the full timeout, and tells clients to retry. SDKs already reconnect. How long streams last in practice is **not verified**.

### Retries

- Google's retry table lists internet NEGs as "No" for both the [default and custom retry policies][dist].
- For other backends, the default retry covers only requests without a body, and [`POST` isn't retried][dist].
- **So the load balancer won't resend an events `POST`.** SDKs may still retry themselves, and LaunchDarkly uses the payload ID header to remove duplicates. That header is forwarded.
- The downside is that a failed connection isn't retried either. A global internet NEG tries only the [first IP address in the DNS answer][neg] and returns 502 if it can't be reached, even when other addresses work. LaunchDarkly's hosts returned 2 to 8 addresses each (tested).

## 3. HTTP methods

| Method | Status |
|---|---|
| `GET`, `POST` | Used throughout Google's docs |
| `OPTIONS` | Forwarded like other requests when no CORS policy is set in the URL map. LaunchDarkly [answers CORS itself](nginx-reverse-proxy.md#5-cors), so don't set one |
| `REPORT` | **Not verified** |

No page found lists the accepted methods. The only method rule found is that requests are blocked when the [method doesn't allow a body but the request has one][dist], without saying which methods that means. `REPORT` always has a body here, so this is the risk. Until it's tested, document `usePost` with the Runtime Delivery Network (RDN) instead of `useReport`, as for CloudFront.

Don't restrict methods in the URL map. LaunchDarkly rejects the ones it doesn't support.

## 4. Requests to LaunchDarkly

### Host, SNI and certificates

- **`Host`:** the load balancer [keeps the client's `Host`][overview] unless told otherwise. Set `custom_request_headers = ["Host: clientsdk.launchdarkly.com"]` on each backend service. Changing it in the URL map is [not supported][neg], even though the API has a `hostRewrite` field. A custom `Host` can only replace the existing one and [can't use variables][headers].
- **SNI:** the configured hostname is [sent as SNI][neg]. This works only with `INTERNET_FQDN_PORT` endpoints.
- **Certificates:** always checked against public CAs, and the hostname [must match a SAN][neg]. All seven LaunchDarkly hosts have a publicly trusted certificate that lists the host (tested).

### Endpoints

- A global internet NEG holds [one endpoint, and a backend service holds one internet NEG][neg]. So each LaunchDarkly host needs its own NEG, endpoint and backend service: seven of each with every route group on.
- The hostname must resolve through [Google's public DNS][neg]. All seven do, to IPv4 addresses only (tested).
- Health checks [aren't supported][neg].

### Headers the load balancer adds

| Header | Behaviour |
|---|---|
| `X-Forwarded-For` | Appends the [client IP and the load balancer IP][overview]. Anything the client already sent is kept, unverified. |
| `X-Forwarded-Proto`, `Via: 1.1 google` | [Added][overview] |
| `X-Cloud-Trace-Context` | [Added if missing][overview] |
| Geographic headers | Only if you [configure them][headers] as custom headers |

- How LaunchDarkly uses `X-Forwarded-For` is **not verified**.
- **Cookies:** no CloudFront route forwards cookies. Match that with `request_headers_to_remove = ["Cookie"]` in the URL map. The API accepts [a list of header names][urlmap-api], and no rule against `Cookie` was found. It passes `plan` (tested), but its effect is **not verified**.
- `Authorization` isn't among the [headers the proxy removes][overview], so server-side SDK keys should reach LaunchDarkly.

## 5. Path routing

### Path rules or route rules

| | Path rules | Route rules |
|---|---|---|
| Order | [Longest match wins][urlmap] | [Lowest priority number first][urlmap], then stop |
| Wildcards | `*` only [at the end, after a `/`][urlmap] | None. `prefixMatch` matches any prefix and [treats `*` as a plain character][urlmap] |
| `/sdk/latest-*`, `/sdk/poll/eval*` | Can't be expressed | `prefixMatch: /sdk/latest-`, `/sdk/poll/eval` |
| Rewrites and header changes | Limited | Yes |

A path matcher can use one kind [but not both][urlmap]. **Use route rules.** CloudFront's `*` matches any characters, including `/`, so each pattern that ends in `*` becomes a `prefixMatch`, and each one without it becomes a `fullPathMatch`. Avoid regex, which is [limited to one per URL map][quotas] on this load balancer.

### Mapping

Only one rule per backend is needed where neighbouring rules agree. Unlisted paths fall through to the default.

| Priority | Switch | CloudFront pattern | Google match | Backend |
|---|---|---|---|---|
| 10 | `observability_routes` | `/v1/*` | prefix `/v1/` | `otel` |
| 20 | `observability_routes` | `/observability*` | prefix `/observability/`, rewritten to `/` | `pub` |
| 30 | `observability_routes` | `/observability*` | prefix `/observability`, rewritten to `/` | `pub` |
| 40 | `server_side_routes` | `/sdk/latest-*`, `/sdk/flags*`, `/sdk/segments*` | prefix `/sdk/latest-`, `/sdk/flags`, `/sdk/segments` | `sdk` |
| 40 | `server_side_routes` | `/sdk/poll` | exact | `sdk` |
| 50 | `server_side_routes` | `/sdk/stream`, `/all`, `/flags` | exact | `stream` |
| 60 | `server_side_routes` | `/bulk`, `/diagnostic` | exact | `events` |
| 70 | `client_side_routes` | `/sdk/stream/eval*` | prefix `/sdk/stream/eval` | `clientstream` |
| 70 | `client_side_routes` | `/eval/*`, `/stream/eval/*`, `/stream/*`, `/clientstream/*` | prefix `/eval/`, `/stream/`, `/clientstream/` | `clientstream` |
| 80 | `client_side_routes` | `/events/*` | prefix `/events/` | `events` |
| Default | `client_side_routes` | `/sdk/poll/eval*`, `/sdk/evalx/*`, `/sdk/eval/users/*`, `/sdk/*`, `/goals/*` | No rule needed | `clientsdk` |

**Tested:** a script compared this table with the CloudFront patterns for every valid combination of the three switches, using 98 sample paths. All 588 results chose the same host. This models the documented matching rules. It didn't run Google's matcher.

- **Unmatched paths:** keep the module's behaviour. Send them to `clientsdk` when client-side routes are on, otherwise to `sdk`. A URL map [needs a default][urlmap] anyway.
- **Extra routes to consider:** `/ping/*` belongs on `clientstream`, and mobile paths have no route. Both are [existing gaps](nginx-reverse-proxy.md#discrepancies-with-this-repo) in the CloudFront module, so fix them in every proxy together.
- **Rewrite:** Google recommends `pathPrefixRewrite` with `prefixMatch` and [advises against using it with `fullPathMatch`][traffic-setup]. Two rules are used because replacing only `/observability` would turn `/observability/` into `//`. A path such as `/observabilityfoo` becomes `/foo` here and `foo` on CloudFront. Neither is a real route.
- **Query strings:** not part of path matching. That `prefixMatch` routes and prefix rewrites pass them on unchanged is **not verified**. RDN needs `auth` and `basis`.
- **Limits:** [1,000 rules and 1,000 match conditions][quotas] in each path matcher. This design uses fewer than 20.

The URL map also accepts `test` blocks, which check the routing and rewrites [when it's deployed][provider-schema].

## 6. Cloud CDN

**Leave it off.** It would add risk and save almost nothing.

- **CloudFront barely caches today.** Only client-side flag routes use a caching policy, with a default of 300 seconds and a maximum of 600. LaunchDarkly sends `max-age=0` with an ETag, so CloudFront [revalidates every request](../../README.md#performance-testing). RDN polling and streams allow at most 1 second, and server-side and observability routes turn caching off.
- **Google advises against it here:** "Don't use Cloud CDN to cache [user-specific content][cdn-best]." Flag values are specific to one context.
- **It may break the `Host` header.** The overview table says custom headers on this load balancer are ["Not supported with Cloud CDN"][overview], and this design needs a custom `Host`.
- Only [`GET` responses are cached][cdn-cache], and requests with `Authorization` are cached only if the response explicitly allows it.

Browsers' own ETag requests should still work without a CDN.

**URL length:** the URL and all request headers together can be up to [60 KiB][quotas]. LaunchDarkly's own limit is lower: its polling hosts [rejected a 9,000-character context](nginx-reverse-proxy.md#6-client-data).

## 7. Domain, certificate and redirect

### Certificate options

| | Certificate Manager with DNS authorization | `google_compute_managed_ssl_certificate` | Bring your own |
|---|---|---|---|
| Validation | A `CNAME` record | The domain's A/AAAA records must [already point at the load balancer][managed-cert] | None |
| Ready before switching DNS? | [Yes][cm-auth] | No. Up to [60 minutes][managed-cert] after DNS changes, sometimes longer | Yes |
| Extra API and role | Yes | No | No |
| Labels | Yes | No | Not the module's resource |

**Recommended: Certificate Manager with DNS authorization**, attached through a certificate map.

- **Use `type = "PER_PROJECT_RECORD"`.** The other type, `FIXED_RECORD`, uses the plain [`_acme-challenge.<domain>`][cm-dns] name, which another certificate for that domain may already use. The per-project type adds a unique suffix. It works only with certificates from [Google Trust Services][cm-dns], so a CAA record must allow `pki.goog`.
- Keep the `CNAME`. Google uses it to [renew the certificate][cm-auth].
- **Bring your own:** accept the ID of an existing certificate or certificate map, not the key itself. The key then never enters Terraform state, and destroy can't delete the certificate.
- A certificate map can't be [detached from a proxy that has no other certificate][cm-maps]. Switching from a map to a direct certificate may need two applies. **Not verified.**

### DNS

Cloud DNS should be optional, with an existing zone given by name. Never create the customer's zone. Without one, output the `A` record and the authorization `CNAME` for the customer to create.

**Terraform can silently take over a record.** When `google_dns_record_set` is created, it [deletes any record set with the same name and type][dns-source] in the zone and puts its own in place. There is no `allow_overwrite` setting. Destroy then deletes the record, which breaks this repo's rule to [only delete what we deployed](../../CLAUDE.md). The Route 53 version of the module prevents this with `allow_overwrite = false`.

A precondition can block it:

```hcl
data "google_dns_record_sets" "existing" {
  managed_zone = var.dns_zone_name
  name         = "${var.domain_name}."
  type         = "A"
}

# In google_dns_record_set.proxy:
lifecycle {
  precondition {
    condition = alltrue([
      for r in data.google_dns_record_sets.existing.rrsets :
      r.rrdatas == tolist([google_compute_global_address.this.address])
    ])
    error_message = "An A record that this module didn't create already exists."
  }
}
```

**Tested** with a mocked provider: it passes with no record and with the module's own record, and fails with any other. The data source returns [an empty list][dns-list-source] when nothing matches. It's missing from provider 7.25.0 and present in 7.46.2 and 8.0.0. Limits: the check and the change aren't atomic, and replacing the IP address would trigger it. The `CNAME` needs the same check, because two deployments in one project for one domain may share it.

### Without a custom domain

The frontend is an IP address, and Google's guides test with [`https://IP_ADDRESS`][simple]. No default hostname was found, unlike `*.cloudfront.net`. Options:

| Option | Use |
|---|---|
| Self-signed certificate and `curl -k` or `curl --resolve` | Checking routes. Google says [testing only][self-managed]. Browsers and SDKs will reject it. |
| HTTP on port 80 | Only with made-up IDs. Contexts and SDK keys would be sent unencrypted. |
| A test subdomain | SDK, browser and long stream tests |

**Make `domain_name` required** unless a certificate is supplied.

### HTTP to HTTPS

A [second URL map, HTTP proxy and forwarding rule][redirect] on port 80, sharing the same IP address, return a 301. The redirect happens after the client has sent its request unencrypted, so SDK URLs must still use `https://`. Leaving port 80 closed is also reasonable, and simpler.

## 8. Terraform

### Provider version

| Provider | Result (tested) |
|---|---|
| 5.0.0 | Fails: no `labels` on the address, no `type` on the DNS authorization |
| 6.0.0, 7.0.0, 8.12.0 | `validate` and `plan` pass: 35 resources with every route on, 23 with server-side routes only |

**Require `>= 8.0, < 9.0`** if the module includes the DNS check, or `>= 6.0` without it. 8.12.0 was the latest release. Always set `load_balancing_scheme = "EXTERNAL_MANAGED"`: before 8.0 the default was [`EXTERNAL`][v8-guide], the classic load balancer.

### APIs

| API | Needed for |
|---|---|
| `compute.googleapis.com` | Always |
| `certificatemanager.googleapis.com` | Module-created certificate (search excerpt) |
| `dns.googleapis.com` | Optional Cloud DNS records |

**The module shouldn't enable APIs.** Put the `gcloud services enable` command in the README. If it ever uses `google_project_service`, set `disable_on_destroy = false` explicitly: the default was [`true` in 6.x][ps-v6] and [changed in 7.0][v7-guide]. Disabling an API the customer uses elsewhere can [delete or suspend their resources][disable-api].

### Labels

| Supports labels | Doesn't |
|---|---|
| Global address, global forwarding rule, all Certificate Manager resources, DNS managed zone | NEG, NEG endpoint, backend service, URL map, target proxies, SSL policy, Compute Engine certificates, DNS record set |

This is from the 8.12.0 provider schema (tested). Most of the load balancer can't be labelled. Give those resources a common name prefix and, where supported, a description. Google Cloud label keys and values are lowercase, so `created-by: launchdarkly-cloudfront-proxy` fits, though a name without "cloudfront" would be clearer. Labels only identify resources. Terraform state still decides what is deleted.

### IAM roles

| Role | For |
|---|---|
| `roles/compute.loadBalancerAdmin` | All Compute resources here. It [includes][iam-compute] NEGs, backend services, URL maps, proxies, addresses, forwarding rules, certificates and SSL policies. |
| `roles/certificatemanager.owner` | Module-created certificate. The [guides][cm-dns] say only Owner can delete, but the [permission list][iam-cm] shows delete under Editor too. Try Editor first. |
| `roles/dns.admin`, on the one zone | Optional DNS records. It can be [granted on a single zone][dns-iam]. |

These roles aren't limited to the proxy's resources. `loadBalancerAdmin` can delete any load balancer in the project. **A dedicated project is the cleanest limit.** Whether IAM conditions on resource names cover all these types is **not verified**.

### Deletion order

Terraform's references give the right order. Google documents the certificate order as [proxy, map entry, map, certificate, DNS authorization][cm-deploy]. Two points need care:

- Add `depends_on` from each backend service to its NEG endpoint. Nothing else links them, and without it traffic could arrive before the endpoint exists.
- Changing a NEG's name or type replaces it while a backend service still uses it. Avoid renaming, or use `create_before_destroy` with generated names.

## 9. Logging

- For new backend services, request logging is [off by default][logging]; the API default is [`false`][bs-api]. **Set `log_config { enable = false }` explicitly** on every backend service.
- If it's turned on, entries use the `httpRequest` structure, whose `requestUrl` includes the [path and query][log-entry]. That would record contexts and RDN `auth` values, with the client's IP address in `remoteIp`. No option to leave out only the URL was found.
- Offer logging as an opt-in with a warning, or suggest `usePost`, which moves contexts into the body.
- Redirects the load balancer issues itself [aren't logged][logging] (documented for 302; the 301 used here is **not verified**).
- An organization's own policies or tools could turn logging on later. Terraform would show that as drift.

## 10. Cost

US list prices, read 2026-12-22. Monthly figures use 730 hours.

| Fixed | Monthly |
|---|---|
| Forwarding rules: [first 5 cost $0.025 an hour together][lb-price] | $18.25 |
| IP address, [while used by a forwarding rule][net-price] | $0 |
| Certificate, [first 100][cm-price] | $0 |
| Existing Cloud DNS zone | $0 extra ([$0.20][dns-price] for a new zone) |
| **Total** | **About $18** |

| Usage | Price |
|---|---|
| Custom request headers (the `Host` override) | [$0.75 per million requests][lb-price] |
| Data processed | [$0.008 per GiB][lb-price], in and out |
| Internet data transfer out, North America | [$0.12 per GiB][net-price] for the first paid tier |

If the project already has forwarding rules, they share the first-5 price. Data sent to LaunchDarkly may also count as [internet egress][neg]. The amount is **not verified**.

## 11. Live test plan

Use a dedicated project, a test subdomain and one LaunchDarkly environment. In order of how much the result could change the design:

1. **Buffering:** open `/eval/...` and `/sdk/stream/eval`. The first event must arrive at once, and a flag change within seconds. Repeat over HTTP/1.1, HTTP/2 and HTTP/3.
2. **Stream length:** hold a client-side and a server-side stream for over 10 minutes, then for 24 hours. Record each disconnection and the longest silence. Set the timeout to 60s once to confirm that it's a total limit.
3. **`REPORT`:** send it with a body to `/sdk/evalx/{id}/context` and `/eval/{id}`. A LaunchDarkly 401 for a made-up ID means it was forwarded. A Google HTML error page means it was blocked.
4. **Headers:** send requests through a test backend that echoes headers. Check `Host`, that `Cookie` is gone, that `Authorization` and `X-LaunchDarkly-*` survive, and the final `X-Forwarded-For`.
5. **Query strings and rewrites:** check that `auth` and `basis` are unchanged, and that `POST /observability` and `/observability/` reach `/`.
6. **CORS:** check preflight, `Access-Control-Expose-Headers`, `Date` and `x-ld-*` on real responses, in a browser.
7. **Every route,** with each switch combination, compared with a direct request.
8. **Events:** confirm that one `POST` gives one delivery when the backend returns 502 or closes the connection.
9. **Logs:** confirm that Cloud Logging has no entries containing request URLs.
10. **Destroy:** put an unrelated load balancer, DNS record and certificate in the project first. Check that they survive, that no APIs were disabled, and that nothing of ours is left. Also check that an existing `A` record stops the apply.
11. **502 rate:** run steady traffic for a day, because only the first DNS address is tried.

## Recommended design

`each` means one for each LaunchDarkly host that the enabled route groups use.

| Resource | Count | Key settings |
|---|---|---|
| `google_compute_global_address` | 1 | IPv4, labels |
| `google_compute_global_network_endpoint_group` | each | `INTERNET_FQDN_PORT`, port 443 |
| `google_compute_global_network_endpoint` | each | `fqdn`, port 443 |
| `google_compute_backend_service` | each | `EXTERNAL_MANAGED`, `HTTPS`, custom `Host`, `timeout_sec` 86400 or 30, no CDN, logging off |
| `google_compute_url_map` | 1 | Route rules above, remove `Cookie`, no CORS policy, no route timeout |
| `google_compute_ssl_policy` | 1 | TLS 1.2 or later |
| `google_compute_target_https_proxy` | 1 | Certificate map or supplied certificate |
| `google_compute_global_forwarding_rule` | 1 or 2 | Port 443, and port 80 for the redirect |
| `google_compute_url_map`, `google_compute_target_http_proxy` | 0 or 1 | Redirect only |
| `google_certificate_manager_dns_authorization`, `_certificate`, `_certificate_map`, `_certificate_map_entry` | 0 or 1 | Not created with a supplied certificate |
| `google_dns_record_set` | 0 to 2 | Only with an existing Cloud DNS zone, with the takeover check |

Inputs to keep from the CloudFront module: `name`, `domain_name`, the three route switches and `stream_read_timeout` (renamed, because here it's a total: `stream_max_duration`, default 86400). Drop `price_class`. Names must be [lowercase and at most 63 characters][provider-schema], so limit the prefix.

## Open questions

1. Does the load balancer forward `REPORT`, and does it stream without buffering?
2. How long do streams really last, given that Google doesn't guarantee connections?
3. How does LaunchDarkly use `X-Forwarded-For`?
4. Should the module manage DNS at all, given the takeover behaviour? Printing the records to create is safer.
5. Is the port 80 redirect wanted?
6. Is trying only the first DNS address reliable enough for LaunchDarkly's hosts?
7. Should the proxy add IPv6? It needs a second address and forwarding rule.

[dist]: https://docs.cloud.google.com/load-balancing/docs/https/request-distribution
[neg]: https://docs.cloud.google.com/load-balancing/docs/negs/internet-neg-concepts
[overview]: https://docs.cloud.google.com/load-balancing/docs/https
[headers]: https://docs.cloud.google.com/load-balancing/docs/https/custom-headers-global
[urlmap]: https://docs.cloud.google.com/load-balancing/docs/url-map-concepts
[urlmap-api]: https://docs.cloud.google.com/compute/docs/reference/rest/v1/urlMaps
[bs-api]: https://docs.cloud.google.com/compute/docs/reference/rest/v1/backendServices
[traffic-setup]: https://docs.cloud.google.com/load-balancing/docs/https/setting-up-global-traffic-mgmt
[quotas]: https://docs.cloud.google.com/load-balancing/docs/quotas
[cdn-best]: https://docs.cloud.google.com/cdn/docs/best-practices
[cdn-cache]: https://docs.cloud.google.com/cdn/docs/caching
[managed-cert]: https://docs.cloud.google.com/load-balancing/docs/ssl-certificates/google-managed-certs
[self-managed]: https://docs.cloud.google.com/load-balancing/docs/ssl-certificates/self-managed-certs
[cm-auth]: https://docs.cloud.google.com/certificate-manager/docs/domain-authorization
[cm-dns]: https://docs.cloud.google.com/certificate-manager/docs/dns-authorizations
[cm-maps]: https://docs.cloud.google.com/certificate-manager/docs/maps
[cm-deploy]: https://docs.cloud.google.com/certificate-manager/docs/deploy-google-managed-dns-auth
[simple]: https://docs.cloud.google.com/load-balancing/docs/https/ext-https-lb-simple
[redirect]: https://docs.cloud.google.com/load-balancing/docs/https/setting-up-global-http-https-redirect
[logging]: https://docs.cloud.google.com/load-balancing/docs/https/https-logging-monitoring
[log-entry]: https://docs.cloud.google.com/logging/docs/reference/v2/rest/v2/LogEntry
[iam-compute]: https://docs.cloud.google.com/compute/docs/access/iam
[iam-cm]: https://docs.cloud.google.com/iam/docs/roles-permissions/certificatemanager
[dns-iam]: https://docs.cloud.google.com/dns/docs/access-control
[disable-api]: https://docs.cloud.google.com/service-usage/docs/enable-disable
[lb-price]: https://cloud.google.com/load-balancing/pricing
[net-price]: https://cloud.google.com/vpc/network-pricing
[cm-price]: https://cloud.google.com/certificate-manager/pricing
[dns-price]: https://cloud.google.com/dns/pricing
[provider-schema]: https://registry.terraform.io/providers/hashicorp/google/8.12.0/docs/resources/compute_url_map
[dns-source]: https://github.com/hashicorp/terraform-provider-google/blob/v8.12.0/google/services/dns/resource_dns_record_set.go
[dns-list-source]: https://github.com/hashicorp/terraform-provider-google/blob/v8.12.0/google/services/dns/data_source_dns_record_sets.go
[ps-v6]: https://github.com/hashicorp/terraform-provider-google/blob/v6.50.0/website/docs/r/google_project_service.html.markdown
[v7-guide]: https://github.com/hashicorp/terraform-provider-google/blob/main/website/docs/guides/version_7_upgrade.html.markdown
[v8-guide]: https://github.com/hashicorp/terraform-provider-google/blob/main/website/docs/guides/version_8_upgrade.html.markdown
