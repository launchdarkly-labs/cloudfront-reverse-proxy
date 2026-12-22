# Azure as a reverse proxy for LaunchDarkly SDKs

Researched 2026-12-22. The aim is an Azure version of this repo's [Terraform module](../../infrastructure/templates/terraform/main.tf), with the same routes. It compares Azure Front Door (Standard and Premium) with Application Gateway v2 on a public address.

How claims are labelled:

- A linked claim comes from the linked page, opened on that date.
- **Excerpt**: only a search excerpt was read, not the page.
- **Tested**: checked locally, or with unauthenticated requests to LaunchDarkly. No Azure resources were created. See [What was tested](#what-was-tested).
- **Not verified**: no source found, or background knowledge that wasn't checked.

## Summary

- **Use Application Gateway v2 (`Standard_v2`).** Microsoft [documents support][agw-sse] for Server-Sent Events (SSE), which LaunchDarkly streaming needs.
- **Front Door is ruled out for streaming.** Its current docs say: "[Front Door doesn't support Server-Sent Events (SSE)][afd-ws]." A Microsoft team hit the same limit in October 2026.
- Application Gateway ends a stream after a silence of at most **240 seconds**, because LaunchDarkly is an external backend. CloudFront's setting in this module is 120 seconds.
- The CloudFront route list carries over one to one, in the same order.
- Default health probes would mark every LaunchDarkly host unhealthy. The module must define its own.
- Compared with CloudFront, customers get one region instead of a global edge, must bring their own certificate, need a dedicated subnet, and pay about $150 a month before traffic.
- Nothing has been run on Azure. `REPORT`, long streams and HTTP/2 idle behavior need a [live test](#11-live-test-plan) first.

| | Front Door Standard/Premium | Application Gateway v2 |
|---|---|---|
| SSE | Not supported | Supported |
| Longest silence in a response | 240 s | 240 s (external backend) |
| Reach | Global edge | One region |
| Ordered route list | No, most specific wins | Yes, first match wins |
| Managed certificate | Yes | No |
| Default HTTPS hostname | Yes (`*.azurefd.net`) | No |
| Fixed cost per month | $35 / $330 | About $150 |

## 1. Streaming (SSE)

### Front Door

- The [WebSocket page][afd-ws], which covers Standard and Premium (updated 2026-12-16), has the sentence quoted above. It was [added on 2025-11-19][afd-commit].
- A [Microsoft Q&A question][afd-qa] from 2023-04-25 has an accepted answer dated 2023-04-27: "Currently AFD does not support Server Sent Events and I have filled a feedback item internally for this request." The author, ChaitanyaNaykodi-MSFT, is marked as a Microsoft employee and moderator. Follow-up questions through July 2025 have no answer.
- Microsoft's [aspire.dev repo][aspire] replaced SSE with WebSocket in October 2026. The origin sent its first event at 0.6 s. Through Front Door the client got "0 headers and 0 bytes, then 504 gateway timeout at ~220 s".
- No later announcement of support was found. The [FAQ][afd-faq] (updated 2026-12-08) doesn't mention SSE.

### Application Gateway

- "[Azure Application Gateway offers support for Server-sent events (SSE).][agw-sse]" The page lost its "Preview" label on [2025-09-15][agw-sse-commit]. A [2023 Q&A answer][agw-qa] saying the opposite is out of date.
- Response buffering must be off. It is [on by default][agw-buffers], applies to the whole gateway, and can't be changed in the portal. In Terraform it is `global { response_buffering_enabled = false }`.
- The request timeout must be longer than the gap between events. Otherwise the gateway [ends the connection][agw-sse].

## 2. Timeouts

LaunchDarkly doesn't document its heartbeat interval. The longest gaps this repo measured were 93 s through the proxy and 94 s direct (see the [README](../../README.md)). Older server-side SDK sources say 3 minutes.

| Limit | Front Door | Application Gateway v2 |
|---|---|---|
| Wait for the first byte | [16-240 s, default 60][limits] | Request timeout: [default 20 s, max 240 s external, 24 h private][agw-settings] |
| Pause inside a response | [Same setting. A longer pause cancels the response][limits] | Same setting ([SSE page][agw-sse]) |
| Total response time | None documented for HTTP | None documented |
| Client keep-alive | [90 s, fixed][limits] | [120 s on HTTP/1.1][agw-faq] |
| HTTP/2 client idle | Not found | [180 s, fixed][agw-faq] |
| Client TCP idle | Not found | [4 min by default, 4-30 min][agw-faq] |

- **Front Door's 90-second keep-alive.** The connection "[is terminated if the client doesn't send data for 90 seconds][limits]". The docs don't say whether this applies while a response is still open. **Not verified.** An SSE client sends nothing after its request, so this alone could end streams.
- **Application Gateway's 240-second cap.** It covers the measured gaps and a 3-minute heartbeat. The provider schema accepts up to 86,400, and a mocked plan with 600 passed (**Tested**), so the module needs its own check for 240 or less. How Azure treats a higher value is **Not verified**. The [502 troubleshooting page][agw-502] still gives a range of 1-86,400.
- **HTTP/2.** The 180-second idle limit is above the measured gaps but no longer than a 3-minute heartbeat. Whether data from the server resets it is **Not verified**.
- **What else ends a stream.** Configuration updates, scale-in and maintenance do, after [connection draining][agw-settings] of up to 3,600 s. Draining is off by default, which gives connections 30 s. The [limits page][limits] also gives 1,000 requests per HTTP/2 client connection.
- **Capacity.** One capacity unit covers [2,500 persistent connections][agw-pricing]. Scaling out takes [three to five minutes][agw-traffic], so set a minimum instance count for steady streaming traffic. Public backends also use SNAT ports ([guide][agw-waf-guide]). The number per instance wasn't found: **Not verified**, and it could limit open streams, because each one holds a backend connection.

## 3. Methods and retries

- `GET`, `POST` and `OPTIONS` work on both.
- **`REPORT` isn't documented on either.** Front Door's [access log reference][afd-monitor] lists `DELETE`, `GET`, `HEAD`, `OPTIONS`, `PATCH`, `POST` and `PUT`. Application Gateway returns 400 for an "[Invalid HTTP method][agw-codes]", with `GET123` as the example. Treat `useReport` as unsupported until tested, as with CloudFront. With the Runtime Delivery Network (RDN), `usePost` is the alternative.
- **Retries on Application Gateway.** After a timeout, "[the request is tried against a second backend pool member][agw-502]", then the client gets a 504. The page doesn't exclude `POST`, or say whether each IP address behind one hostname counts as a member. LaunchDarkly's streaming and events hosts resolve to several addresses (**Tested**).
- **Retries on Front Door.** No official statement was found.
- **Duplicate events.** SDKs send `X-LaunchDarkly-Payload-ID`, which LaunchDarkly uses to drop repeated event batches (see the comment in [main.tf](../../infrastructure/templates/terraform/main.tf)). Both services must pass it on, and neither documents removing it. Observability data has no such protection that we know of.

## 4. Connecting to LaunchDarkly

### Application Gateway

- **Host and SNI.** Set `host_name` on each backend setting. It sets the Host header and [the SNI name][agw-ssl].
- **Certificate check.** The gateway validates [the chain, expiry and name][agw-ssl] by default. That page describes the name check in terms of the CN; the [502 page][agw-502] says the SAN is used, and the CN only if there is no SAN. This matters: `clientstream` and `stream` present certificates whose CN is a different LaunchDarkly name, with the right host only in the SAN list (**Tested**). Check this first in a live test.
- **DNS.** The gateway [follows the record's TTL][agw-how] and keeps the last good address if a lookup fails.
- **Health probes can't be turned off.** The default probe sends `GET /` every 30 s and [expects 200-399][agw-probe]. LaunchDarkly's hosts returned 400, 404 or 499 for `/` (**Tested**), so every backend would be marked unhealthy and requests would fail.
  - Define one probe per host with `match { status_code = ["200-499"] }`.
  - `minimum_servers = 1` keeps a single-member pool [marked healthy][agw-probe]. It hides real outages in the health view, but there is no second backend to fail over to.
  - Each gateway instance [probes on its own][agw-probe], so use a long interval.
- **Added headers.** The gateway [adds][agw-how] `X-Forwarded-For` (as `IP:port`), `X-Forwarded-Proto`, `X-Forwarded-Port`, `X-Original-Host` and `X-Original-URL`. A rewrite with `{var_add_x_forwarded_for_proxy}` [removes the port][agw-rewrite]. Whether LaunchDarkly accepts the `IP:port` form is **Not verified**.
- **Cookies.** They are forwarded by default. A rewrite rule with an empty value for `Cookie` [deletes the header][tf-agw]. The CloudFront module forwards no cookies, so this should be on for every route.

### Front Door

- Set the [origin host header][afd-origin]. If it is left out through the API or Terraform, the client's host is sent.
- The certificate name must [match the origin hostname][afd-tls]. Keep `certificate_name_check_enabled = true`.
- Probes can be [turned off][afd-probes] when the group has one origin. If left on, only 200 counts as healthy.
- It adds [`Via`, `X-Forwarded-*` and several `X-Azure-*` headers][afd-headers].

### CORS

LaunchDarkly answers CORS requests itself (see the [nginx research](nginx-reverse-proxy.md)), so neither service needs CORS rules. The CloudFront module also exposes `ETag`, `Date` and the `X-LD-*` headers. On Application Gateway, a response rewrite can set `Access-Control-Expose-Headers`. Keep it off the server-side routes. Errors that the gateway creates itself have no CORS headers, so browsers report them as CORS failures.

## 5. Paths

### Rules

| | Front Door | Application Gateway |
|---|---|---|
| Wildcard | `*` [only at the end, and only after `/`][afd-match] | `*` [only at the end; `/images*` and `/images/*` both work][agw-paths] |
| Priority | [Exact, then most specific][afd-match] | [Listed order, first match][agw-paths] |
| No match | [404][afd-match] | [Default backend][agw-paths] |
| Limits | [100 patterns per route, 100 or 200 routes, 5,000 composite routes][limits] | [100 path rules per map][agw-paths] |

- Front Door's [composite route count][afd-composite] is domains times paths, for each protocol. This module would use well under 200 of the 5,000.
- Application Gateway matching [ignores case][agw-paths] and doesn't look at the query string. It also [decodes the path first][agw-v2], so `/abc%2Fdef` matches as `/abc/def`. Contexts in paths use URL-safe base64, so this shouldn't change them, but the live test should compare the path LaunchDarkly receives.

### Route mapping

Keep this order on Application Gateway. For Front Door, the last column shows the patterns needed; order doesn't matter there.

| Module path | Backend | Application Gateway | Front Door |
|---|---|---|---|
| **`observability_routes`** | | | |
| `/v1/*` | `otel.observability.app` | Same | Same |
| `/observability*` | `pub.observability.app`, prefix removed | Same, with backend path `/` | `/observability`, `/observability/*`, with origin path `/` |
| **`server_side_routes`** | | | |
| `/sdk/latest-*` | `sdk` | Same | `/sdk/latest-all`, `/sdk/latest-flags`, `/sdk/latest-segments` |
| `/sdk/poll` | `sdk` | Same | Same |
| `/sdk/flags*` | `sdk` | Same | `/sdk/flags`, `/sdk/flags/*` |
| `/sdk/segments*` | `sdk` | Same | `/sdk/segments`, `/sdk/segments/*` |
| `/sdk/stream`, `/all`, `/flags` | `stream` | Same, streaming | Same |
| `/bulk`, `/diagnostic` | `events` | Same | Same |
| **`client_side_routes`** | | | |
| `/stream/eval/*` | `clientstream` | Same, streaming | Same |
| `/sdk/poll/eval*` | `clientsdk` | Same | `/sdk/poll/eval`, `/sdk/poll/eval/*` |
| `/sdk/stream/eval*` | `clientstream` | Same, streaming | `/sdk/stream/eval`, `/sdk/stream/eval/*` |
| `/sdk/eval/users/*` | `clientsdk` | Same | Same |
| `/eval/*` | `clientstream` | Same, streaming | Same |
| `/sdk/evalx/*` | `clientsdk` | Same | Same |
| `/events/*` | `events` | Same | Same |
| `/goals/*` | `clientsdk` | Same | Same |
| `/sdk/*` | `clientsdk` | Same | Same |
| `/stream/*`, `/clientstream/*` | `clientstream` | Same, streaming | Same |
| **Anything else** | `clientsdk`, or `sdk` if client-side routes are off | Default backend | `/*` |

- With all three groups on, this is 22 path rules on Application Gateway. A mocked plan kept them in order (**Tested**).
- `/stream/eval/*`, `/sdk/eval/users/*`, `/goals/*`, `/stream/*` and `/clientstream/*` match no path that current SDKs use ([nginx research](nginx-reverse-proxy.md)). An Azure module could leave them out. That is a design choice for the spec.
- **Removing the prefix.** `path = "/"` on the backend setting [replaces the matched part][agw-settings] of the path. The bare `/observability` case needs a live test. The backend only serves `POST /`.
- **Methods.** CloudFront limits some routes to read methods. Application Gateway path rules can't, so LaunchDarkly rejects unsupported methods instead.
- **Unmatched paths.** Send them to the default backend, as CloudFront does.

## 6. Caching, compression and size limits

- **Caching.** The CloudFront module revalidates flag responses with LaunchDarkly on every request, because LaunchDarkly sends `max-age=0` with an `ETag`. No caching therefore gives the same freshness. Conditional requests still reach LaunchDarkly, which can answer 304.
  - Application Gateway has no response cache in the docs we read (**Not verified** as an explicit statement).
  - Front Door caching is off when a route has no `cache` block. Leave it off: Front Door [doesn't support ETag validation][afd-cache].
- **Authorization and query strings.** With caching off, neither service documents removing them.
- **Compression.** LaunchDarkly compresses its own responses when `Accept-Encoding` arrives. Front Door's compression needs caching on ([caching page][afd-cache], stated in its classic section).

| Limit | Front Door | Application Gateway v2 |
|---|---|---|
| URL | [8,192 bytes][limits] | [32 KB][limits] |
| Query string | [4,096 bytes][limits] | Part of the URL limit |
| Headers | [64 KB][limits] | [32 KB; on HTTP/2, 8 KB per field and 16 KB in total][limits] |

- LaunchDarkly's polling hosts accept a context of 8,100 characters and return 414 at 9,000 ([nginx research](nginx-reverse-proxy.md)). On HTTP/2 the path is a header field, so the gateway's 8 KB limit is probably close to that. **Not verified.**
- Front Door's query limit could affect RDN, which sends its resume state in `basis`.
- **Web Application Firewall (WAF).** Don't include one by default. The CloudFront module doesn't either.
  - The default rules include [911100, "Method isn't allowed by policy"][agw-waf-rules], which would probably block `REPORT` (**Not verified**).
  - Base64 contexts and session replay bodies are likely to cause false positives (**Not verified**). The default body limit is 128 KB.
  - Response buffering can still be [turned off][agw-buffers] with the WAF SKU. Request buffering can't.

## 7. Domain and TLS

| | Front Door | Application Gateway v2 |
|---|---|---|
| Managed certificate | [Yes, renewed automatically][afd-domain] | [No][agw-ssl] |
| Domain check | [TXT record at `_dnsauth.<subdomain>`][afd-domain] | None |
| Own certificate | [Key Vault][afd-domain] | [Key Vault or a PFX file][agw-kv] |
| Test without a domain | [`*.azurefd.net`, valid TLS][afd-domain] | `<label>.<region>.cloudapp.azure.com`, no certificate |
| HTTP to HTTPS | Built in | [Second listener with a permanent redirect][agw-redirect] |

For Application Gateway:

- "[Application gateway doesn't provide any capability to create a new certificate or send a certificate request to a certification authority.][agw-ssl]" The customer must supply one.
- **Prefer Key Vault to a PFX file.** A PFX and its password would be stored in the Terraform state. With a Key Vault secret ID that has no version, the gateway [checks for a new certificate every four hours][agw-kv].
- The gateway needs a [user-assigned identity][agw-kv] that can read the secret. If it loses access to the vault, the listener can be [disabled][agw-kv].
- **DNS.** The gateway's address is static. The module can optionally add an alias A record in an existing Azure DNS zone.
- **Test without a domain.** Use HTTP only, or a self-signed certificate. HTTP would send SDK keys unencrypted, so use throwaway keys, and never offer it as a production option.

## 8. Terraform

Checked against `hashicorp/azurerm` 5.16.0.

**Version.** Require `>= 5.0`. The `global` buffering block dates from [3.19.0][tf-changelog], so 4.x may work, but argument names differ between major versions and 4.x wasn't tested.

**Tags** (**Tested** against the provider schema)

| Supports tags | Doesn't |
|---|---|
| `application_gateway`, `public_ip`, `virtual_network`, `network_security_group`, `resource_group`, `user_assigned_identity`, `dns_a_record`, `cdn_frontdoor_profile`, `cdn_frontdoor_endpoint` | `subnet`, `subnet_network_security_group_association`, `role_assignment`, `monitor_diagnostic_setting`, and Front Door routes, origins, origin groups, custom domains and rules |

**Only delete what we deployed**

- **Resource group.** Accept an existing one by name, read it as a data source and never manage it. Deleting a group deletes everything in it, including resources other people added. If the module ever creates one, keep the provider's `prevent_deletion_if_contains_resources` at its [default of `true`][tf-features].
- **Key Vault, certificate, identity and DNS zone.** Accept IDs. Don't create or change them.
- **DNS record.** Point it at the public IP with `target_resource_id`. Terraform then deletes the record before the IP, and an [alias record][dns-alias] becomes empty rather than pointing at a released address.
- **DNS outside Azure.** After a destroy, the customer's own record still points at an address or name that [someone else could claim][takeover]. The module can't remove it. The docs and the destroy output must tell the customer to remove it first.
- **Existing DNS records.** Keep the provider's option to skip import checks and overwrite existing resources off, which is the default. Terraform then fails on an existing record instead of taking it over.
- **Subnet.** The gateway needs a [dedicated subnet][agw-infra], and Microsoft recommends `/24`. Create a small virtual network by default, and accept an existing subnet ID.

**Network rules.** If there is a network security group, it must [allow][agw-infra] inbound 65200-65535 from `GatewayManager`, the `AzureLoadBalancer` tag, and ports 80 and 443. Outbound internet access must stay open.

**Permissions**

- [Network Contributor][rbac] on the one resource group covers the gateway, IP, network and any DNS zone in that group. It also allows deleting other network resources there, so recommend a group used only for the proxy, or a custom role.
- DNS Zone Contributor on the one zone, if it is elsewhere.
- Permission to assign the supplied identity to the gateway, such as Managed Identity Operator on that identity (**Not verified**).
- Front Door would need [CDN Profile Contributor][rbac].

## 9. Logging

Neither service keeps access logs by default. Both need a diagnostic setting ([Application Gateway][agw-monitor], [Front Door][afd-monitor]).

If turned on, both record the full path and query string. Paths contain contexts, and RDN query strings contain the client-side ID. The module should create no diagnostic setting by default and should warn about this if it offers a switch. A customer's Azure Policy may also turn logging on without the module (**Not verified**).

## 10. Cost

East US list prices from the [Azure Retail Prices API][prices], checked 2026-12-22, for 730 hours. Traffic is extra.

| Item | Per month |
|---|---|
| Application Gateway `Standard_v2`, fixed ($0.20/h) | $146.00 |
| Public IP ($0.005/h) | $3.65 |
| **Total, no reserved instances** | **$149.65** |
| Each capacity unit ($0.008/h) | $5.84 |
| Each reserved instance (10 capacity units) | $58.40 |
| **Total with two reserved instances** | **$266.45** |
| Application Gateway `WAF_v2`, fixed | $262.80 |
| Front Door Standard / Premium, base | $35 / $330 |

- By connection count alone, 10,000 open streams need 4 capacity units, or $23.36 a month. Two reserved instances already include 20.
- Microsoft's [pricing explanation][agw-pricing] uses $0.246 an hour in its examples. The API figure is used here.
- The cheaper Basic SKU (about $16 a month, in preview) doesn't fit. It allows [five backend pools and no URL rewrite][agw-v2], and this module needs up to seven pools.

## 11. Live test plan

Use a throwaway LaunchDarkly environment and an empty resource group. Compare every result with a direct request.

**Front Door, only to confirm the ruling.** Use a Standard profile, its `*.azurefd.net` hostname, a 240-second origin timeout and no caching. Open `/all`, `/eval/{id}/{context}` and `/sdk/stream/eval/{context}` from at least two regions.

- **Pass**, all of: headers and the first event arrive within 2 s of the direct request; a flag change arrives within 2 s of direct; heartbeats arrive one at a time; the stream stays open for 30 minutes.
- **Fail**, any of: no bytes, a 503 or 504, events arriving in batches, or a close at 90 or 240 seconds.

A pass alone isn't enough to use Front Door while its docs say SSE isn't supported.

**Application Gateway, in this order**

1. All seven backends return LaunchDarkly's own responses. This proves the certificate check and probes.
2. The same stream test as above, for 60 minutes or more, on both HTTP/1.1 and HTTP/2.
3. A mock backend that goes silent for 100, 185, 235 and 250 seconds. Expect only the last to close, on both protocols. A close at 185 on HTTP/2 means HTTP/2 must be off by default.
4. A `request_timeout` above 240. Record whether Azure rejects or ignores it.
5. `REPORT` on polling and streaming paths.
6. A mock events backend that never answers. Count how many times one `POST` arrives.
7. An 8,100-character context on HTTP/1.1 and HTTP/2.
8. `POST /observability` and `POST /observability/`. The backend must receive `/`.
9. No `Cookie` header reaches the backend. The browser SDK can read `Date` and the `X-LD-*` headers.
10. Change a tag and then a route while streams are open. Record when they close.
11. Open several thousand streams and watch for backend connection failures. This checks the SNAT limit.
12. `terraform destroy`. The group must be empty apart from what was there before.

## Recommendation

**Build the module on Application Gateway `Standard_v2`.** It is the only one of the two with documented SSE support, its timeout is twice the CloudFront module's, and the routes carry over unchanged.

What would change this:

- **To Front Door:** Microsoft documents SSE support, and the test above passes. It would then be the better match for CloudFront: global, cheaper and with managed certificates.
- **Away from Application Gateway:** it fails test 1 or 2. Look at API Management next, which has an [SSE guide][apim-sse] (**Excerpt**). [Application Gateway for Containers][agc-sse] supports SSE but needs Kubernetes.
- **Splitting traffic** (Front Door for polling and events, Application Gateway for streams) would work on paper, but adds a second hostname, cost and complexity. It isn't recommended for a first version.

### Resources

| Resource | Notes |
|---|---|
| `data.azurerm_resource_group` | Supplied by the customer |
| `azurerm_virtual_network`, `azurerm_subnet` | Skipped if a subnet ID is supplied |
| `azurerm_network_security_group` and association | Optional |
| `azurerm_public_ip` | Standard, static, with a DNS label and `idle_timeout_in_minutes = 30` |
| `azurerm_application_gateway` | Response buffering off, HTTP/2 set by variable, one pool, setting and probe per host, one path map, one redirect, header rewrites, draining at 3,600 s |
| `azurerm_dns_a_record` | Optional alias to the public IP |

Supplied by the customer: the Key Vault secret ID and an identity that can read it.

## What was tested

- **Terraform:** a scratch configuration with the resources above, except DNS, HTTPS and the redirect, passed `terraform validate` and three mocked `terraform test` plans with Terraform 1.14.3 and azurerm 5.16.0. They covered route order, the server-side-only default backend, and that the provider accepts a 600-second timeout. Mocked plans don't show that Azure accepts the configuration.
- **LaunchDarkly hosts:** `GET /` returned 404 on `clientsdk`, `clientstream`, `sdk`, `stream` and `otel.observability.app`, 499 on `events`, and 400 on `pub.observability.app`. Every certificate lists its own host in the SAN.
- **Not tested:** anything on Azure.

## Open questions

1. Does the certificate check accept a host found only in the SAN list?
2. Does server-sent data reset the 180-second HTTP/2 idle limit?
3. Does `REPORT` pass through?
4. Can a timed-out `POST` be sent twice?
5. How many SNAT ports does each instance have, and is a NAT gateway supported on its subnet?
6. Is one region enough for customers, or is a multi-region option needed?
7. Is requiring customers to supply a certificate acceptable, given that CloudFront setups can use a free managed one?

[afd-ws]: https://learn.microsoft.com/en-us/azure/frontdoor/standard-premium/websocket
[afd-commit]: https://github.com/MicrosoftDocs/azure-docs/commit/89d6b89210819f6664fae4cbdfc4772770608f6d
[afd-qa]: https://learn.microsoft.com/en-us/answers/questions/1257674/
[afd-faq]: https://learn.microsoft.com/en-us/azure/frontdoor/front-door-faq
[afd-monitor]: https://learn.microsoft.com/en-us/azure/frontdoor/monitor-front-door
[afd-origin]: https://learn.microsoft.com/en-us/azure/frontdoor/origin
[afd-tls]: https://learn.microsoft.com/en-us/azure/frontdoor/end-to-end-tls
[afd-probes]: https://learn.microsoft.com/en-us/azure/frontdoor/health-probes
[afd-headers]: https://learn.microsoft.com/en-us/azure/frontdoor/front-door-http-headers-protocol
[afd-match]: https://learn.microsoft.com/en-us/azure/frontdoor/front-door-route-matching
[afd-composite]: https://learn.microsoft.com/en-us/azure/frontdoor/front-door-routing-limits
[afd-cache]: https://learn.microsoft.com/en-us/azure/frontdoor/front-door-caching
[afd-domain]: https://learn.microsoft.com/en-us/azure/frontdoor/domain
[aspire]: https://github.com/microsoft/aspire.dev/pull/1942
[limits]: https://learn.microsoft.com/en-us/azure/azure-resource-manager/management/azure-subscription-service-limits
[agw-sse]: https://learn.microsoft.com/en-us/azure/application-gateway/use-server-sent-events
[agw-sse-commit]: https://github.com/MicrosoftDocs/azure-docs/commit/ebdd4065
[agw-qa]: https://learn.microsoft.com/en-us/answers/questions/1409780/
[agw-buffers]: https://learn.microsoft.com/en-us/azure/application-gateway/proxy-buffers
[agw-settings]: https://learn.microsoft.com/en-us/azure/application-gateway/configuration-http-settings
[agw-faq]: https://learn.microsoft.com/en-us/azure/application-gateway/application-gateway-faq
[agw-502]: https://learn.microsoft.com/en-us/troubleshoot/azure/application-gateway/application-gateway-troubleshooting-502
[agw-codes]: https://learn.microsoft.com/en-us/troubleshoot/azure/application-gateway/http-response-codes
[agw-pricing]: https://learn.microsoft.com/en-us/azure/application-gateway/understanding-pricing
[agw-traffic]: https://learn.microsoft.com/en-us/azure/application-gateway/high-traffic-support
[agw-waf-guide]: https://learn.microsoft.com/en-us/azure/well-architected/service-guides/azure-application-gateway
[agw-ssl]: https://learn.microsoft.com/en-us/azure/application-gateway/ssl-overview
[agw-how]: https://learn.microsoft.com/en-us/azure/application-gateway/how-application-gateway-works
[agw-probe]: https://learn.microsoft.com/en-us/azure/application-gateway/application-gateway-probe-overview
[agw-rewrite]: https://learn.microsoft.com/en-us/azure/application-gateway/rewrite-http-headers-url
[agw-paths]: https://learn.microsoft.com/en-us/azure/application-gateway/url-route-overview
[agw-v2]: https://learn.microsoft.com/en-us/azure/application-gateway/overview-v2
[agw-waf-rules]: https://learn.microsoft.com/en-us/azure/web-application-firewall/ag/application-gateway-crs-rulegroups-rules
[agw-kv]: https://learn.microsoft.com/en-us/azure/application-gateway/key-vault-certs
[agw-redirect]: https://learn.microsoft.com/en-us/azure/application-gateway/redirect-overview
[agw-infra]: https://learn.microsoft.com/en-us/azure/application-gateway/configuration-infrastructure
[agw-monitor]: https://learn.microsoft.com/en-us/azure/application-gateway/monitor-application-gateway-reference
[agc-sse]: https://learn.microsoft.com/en-us/azure/application-gateway/for-containers/server-sent-events
[apim-sse]: https://learn.microsoft.com/en-us/azure/api-management/how-to-server-sent-events
[tf-agw]: https://registry.terraform.io/providers/hashicorp/azurerm/5.16.0/docs/resources/application_gateway
[tf-features]: https://registry.terraform.io/providers/hashicorp/azurerm/5.16.0/docs/guides/features-block
[tf-changelog]: https://github.com/hashicorp/terraform-provider-azurerm/blob/main/CHANGELOG-v3.md
[dns-alias]: https://learn.microsoft.com/en-us/azure/dns/dns-alias
[takeover]: https://learn.microsoft.com/en-us/azure/security/fundamentals/subdomain-takeover
[rbac]: https://learn.microsoft.com/en-us/azure/role-based-access-control/built-in-roles/networking
[prices]: https://prices.azure.com/api/retail/prices
