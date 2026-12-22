# nginx as a reverse proxy for LaunchDarkly client-side SDKs

Researched 2026-12-22 for an example host, `flags.acme.com` (Acme Corporation). It aims to match the routing in this repo's [CloudFront template](../../infrastructure/templates/cloudformation/cloudfront.yaml) and [Terraform module](../../infrastructure/templates/terraform/main.tf), except where that routing doesn't match the SDKs (see [Discrepancies](#discrepancies-with-this-repo)).

"Probed" means an unauthenticated request sent on that date. "Tested" means run through nginx 1.30.9 in Docker. See [What was tested](#what-was-tested).

## Summary

- One nginx server with prefix and regex locations covers polling, streaming, events, goals, mobile, RDN and observability.
- Streams need `proxy_read_timeout` above the 60s default. This file uses 360s.
- LaunchDarkly already sends CORS headers. Don't add any in nginx.
- Don't cache, and don't log request URLs: they contain contexts.
- Use nginx 1.27.3 or later, so open source nginx can re-resolve upstream DNS.

## 1. Path routing

| Traffic | Method and path | Upstream | Source |
|---|---|---|---|
| Polling (JS, React) | `GET /sdk/evalx/{id}/contexts/{base64}`, `REPORT /sdk/evalx/{id}/context` | `clientsdk` or `app` | [paths][endpoints], [hosts][domains] |
| Goals | `GET /sdk/goals/{id}` | `clientsdk` or `app` | [GoalManager.ts][goals]; both hosts probed |
| Streaming | `GET /eval/{id}/{base64}`, `REPORT /eval/{id}`, `GET /ping/{id}` | `clientstream` | [paths][endpoints], [hosts][relay] |
| Events | `POST /events/bulk/{id}`, `POST /events/diagnostic/{id}` | `events` | [BrowserClient.ts][browser], [hosts][relay] |
| RDN polling | `GET /sdk/poll/eval/{base64}`, `POST /sdk/poll/eval` | `clientsdk` | [paths][endpoints], [hosts][relay] |
| RDN streaming | `GET /sdk/stream/eval/{base64}`, `POST /sdk/stream/eval` | `clientstream` | [paths][endpoints], [hosts][relay] |
| Mobile polling | `GET /msdk/evalx/contexts/{base64}`, `REPORT /msdk/evalx/context` | `clientsdk` | [Android][android], [hosts][relay] |
| Mobile streaming | `GET /meval/{base64}`, `REPORT /meval`, `GET /mping` | `clientstream` | [paths][endpoints], [hosts][relay] |
| Mobile events | `POST /mobile`, `/mobile/events/bulk`, `/mobile/events/diagnostic` | `events` | [Android][android], [hosts][relay] |
| Observability | `/v1/*`; `/observability` (prefix removed) | `otel.observability.app`; `pub.observability.app` | [repo README](../../README.md#observability-and-session-replay-optional), [hosts][domains] |

All upstreams are under `launchdarkly.com`. For the EU or federal instance, use the hosts in the [domain list][domains].

- The current JS SDK polls `clientsdk` [by default][config-ts]; the older 3.x SDK polls [`app`][old-config]. The docs list [both][domains]. The config sends `/sdk/evalx/` and `/sdk/goals/` to `app`, like this repo.
- Mobile SDKs send events to `mobile.launchdarkly.com` [by default][domains]. The Relay Proxy docs list the same paths [under `events`][relay], and both hosts gave the same status codes when probed.
- nginx picks the longest matching prefix, then lets a matching regex [override it][location]. CloudFront uses the first match in order, so the two route lists can't be copied across line by line.

### Runtime Delivery Network (RDN)

RDN is opt-in through the SDK's [`dataSystem` option][rdn] (JavaScript SDK 4.9 or later). For the proxy:

- **The two paths go to different hosts.** When probed, `/sdk/stream/eval` returned 401 on `clientstream` but 404 on both `clientsdk` and `app`.
- **Query strings must survive.** Browsers send the client-side ID as [`auth`][fdv2-manager] and the resume state as [`basis`][fdv2-requestor]. `proxy_pass` without a URI forwards the request URI [as the client sent it][proxy_pass].
- **Response headers must survive.** The SDK reads [`x-ld-fd-fallback`, `x-ld-fd-fallback-ttl`][fallback] and [`x-ld-envid`][pollingbase]. nginx passes them on. Browser code can only read them if LaunchDarkly also lists them in `Access-Control-Expose-Headers`. **Not verified**: LaunchDarkly's 401 responses don't list them, and no valid ID was available to check a 200.
- **Compression:** nginx forwards `Accept-Encoding` and passes compressed responses through unchanged.
- **`usePost`** moves the context [from the URL to the body][rdn]. Streaming over POST also needs a custom `eventSource`.

## 2. Streaming (SSE)

| Setting | Why |
|---|---|
| `proxy_buffering off` | Responses are passed on [as they are received][proxy_buffering]. |
| `proxy_http_version 1.1` and `Connection ""` | Needed for upstream keepalive [before 1.29.7][keepalive]; the default since. |
| `proxy_read_timeout 360s` | nginx closes the connection if the upstream is silent for [60s by default][proxy_read_timeout]. |
| gzip | nginx's `gzip` is [off by default][gzip]. Leave it off. |
| `http2 on` | [Available since 1.25.1][http2]. Lets a stream share one browser connection with other requests. |

This repo measured heartbeats [61-90 seconds apart](../../README.md#streaming-connection-timeout), so the 60s default drops streams. LaunchDarkly's SDK sets its own read timeout to 5 minutes, described as [slightly longer than the expected heartbeat interval][stream-js]. 360s lets the SDK, not nginx, decide that a stream is dead. LaunchDarkly's docs don't appear to publish a heartbeat interval.

## 3. TLS to LaunchDarkly

- `Host` defaults to [`$proxy_host`][proxy_set_header]. Don't forward `flags.acme.com`.
- SNI is [off by default][proxy_ssl_server_name], and so is [certificate verification][proxy_ssl_verify]. Turn both on.
- `proxy_ssl_name`, used for SNI and verification, defaults to the [host in `proxy_pass`][proxy_ssl_name]. Naming each `upstream` block after its real host makes `Host`, SNI and verification correct with no per-route settings.
- The CA bundle is `/etc/ssl/certs/ca-certificates.crt` in the Debian, Alpine and Alpine slim official images (checked in all three). The [Debian][df-debian] and [Alpine][df-alpine] Dockerfiles install `ca-certificates`.

## 4. DNS

LaunchDarkly's IPs can change, and nginx resolves a plain upstream name only at startup or reload. Two fixes:

1. **`resolve` on the `server` line** (used here). It needs a shared memory `zone` and a `resolver`. It was [commercial-only before 1.27.3][resolve].
2. **A variable in `proxy_pass`**, which is [resolved at run time][proxy_pass]. Two traps, both reproduced:
   - If the directive includes a URI, even `/`, it [replaces the whole request URI][proxy_pass]. `proxy_pass https://$h/;` sent every request to `/` and returned 404.
   - `rewrite ... break` [stops later `set` directives][rewrite], so `set` must come first. Otherwise nginx returns 500.

`resolver` takes your DNS server. nginx recommends [a trusted local one][resolver]. In the official image, `NGINX_ENTRYPOINT_LOCAL_RESOLVERS=1` makes the container's own resolvers available [to config templates][local-resolvers].

## 5. CORS

- LaunchDarkly answers CORS itself. Polling, streaming, events and RDN return `Access-Control-Allow-Origin: *`; `otel` echoes the origin (probed). Mobile endpoints return none and need none.
- `OPTIONS` is also answered by LaunchDarkly, so nginx only forwards it.
- **Don't use `add_header` for CORS.** It [adds][add_header] a header rather than replacing LaunchDarkly's, and two values fail the browser's [CORS check][cors-check]. To override, use `proxy_hide_header` first.
- Errors nginx generates itself (413, 414, 502) have no CORS headers, so browsers report them as CORS errors. Check nginx's log first.
- The SDK reads the [`Date` header][eventsender] of event responses. nginx [replaces it with its own][proxy_hide_header] by default, so the config passes LaunchDarkly's through.

## 6. Client data

- **Client IP:** `X-Forwarded-For` is set, as [CloudFront does][cf-behavior]. How LaunchDarkly uses it is **not verified**.
- **Cookies:** a page on `acme.com` can have cookies that also match `flags.acme.com`. The config removes them, and so do all of this repo's CloudFront routes.
- **Body size:** the default is [1 MB][client_max_body_size]. The config allows 10 MB, a judgement call; no published limit for SDK events was found.
- **URL length:** nginx returns 414 when the request line exceeds [one 8k buffer][large_client_header_buffers]. The config allows 16k. LaunchDarkly's polling hosts accepted an 8,100-character context and rejected a 9,000-character one with 414 (probed), so a larger buffer doesn't help polling. For large contexts use [`useReport`][context-size], or `usePost` with RDN.
- **Logs:** the context is in the URL, base64-encoded but not encrypted. LaunchDarkly's docs also warn that [path parameters are often logged][user-data].
  - Access log: the config records only the first path segment (such as `/sdk`) and the upstream.
  - Error log: `error`-level lines include the full request URL (tested), so the config logs `crit` and above. Upstream failures then show only as 502 or 504 in the access log. Lower the level briefly to debug.

## 7. Caching

Don't cache. `proxy_cache` is off unless configured. This repo found that LaunchDarkly sends `Cache-Control: max-age=0` with an ETag, so CloudFront [revalidates every request](../../README.md#performance-testing) anyway. Responses are also specific to one context, so few requests would share a cache entry. Browsers' own ETag requests still work through nginx.

## 8. Trade-offs against CloudFront

| | nginx | CloudFront |
|---|---|---|
| Operation | You run, patch, scale and monitor it, and renew certificates | Managed |
| Location | Wherever you host it | Edge locations |
| Stream timeout | Any value | 120s without a quota increase ([repo README](../../README.md#streaming-connection-timeout)) |
| `REPORT` requests | Forwarded | Not among the [supported methods][cf-behavior] |

- **Patching matters.** The [1.31.11 release][changes] (9 December 2026) alone fixed six CVEs. Pin a version and update it.
- **Connections:** `worker_connections` counts [both sides of each stream][worker_connections], so 16,384 is about 8,000 streams per worker. It can't exceed the open file limit.
- **Ports:** Linux has about [28,000 ephemeral ports][ip-sysctl] for each destination address. Large deployments need several nginx instances.
- **Reloads:** old workers [keep running until their clients finish][control], which for streams can be hours. [`worker_shutdown_timeout`][worker_shutdown_timeout] caps this; SDKs reconnect.

## Discrepancies with this repo

These come from reading the templates, the SDK source and AWS docs, plus probes of LaunchDarkly's hosts. No CloudFront distribution was deployed or tested. They describe version 1.1.0. Version 1.2.0 fixes items 1 and 5.

1. **RDN streaming is broken.** `/sdk/*` sends `/sdk/stream/eval` to `app`, which returns 404. It should go to `clientstream`, uncached. `/sdk/poll/eval` works on `app`, but the documented host is `clientsdk`, and the route uses the caching policy. The repo's CORS override also replaces the exposed-header list, which would hide any `x-ld-*` headers LaunchDarkly exposes.
2. **Mobile SDKs are listed as supported but have no routes.** `/meval`, `/mping` and `/mobile/*` fall through to `clientsdk`, where `/meval` returned 404. The default behavior also doesn't allow `POST`. `/msdk/*` reaches the right host, but CloudFront [removes `Authorization` from GET requests][cf-behavior] unless configured to forward it, and the policies don't include it.
3. **`/ping/{id}` goes to `clientsdk`**, which returned 404. The SDK uses it for streaming when `useReport` is on without a [custom EventSource][stream-js].
4. **`useReport` can't work** through CloudFront, because `REPORT` isn't supported.
5. **SDK headers may be dropped on events.** The origin request policy forwards four named headers, and CloudFront [leaves out others by default][cf-origin]. That would remove `X-LaunchDarkly-Event-Schema` and `X-LaunchDarkly-Payload-ID`, which [the SDK sends][eventsender]. The effect is **not verified**.
6. **Unused routes:** `/goals/*`, `/stream/*`, `/clientstream/*` and `/sdk/eval/users/*` match no path in the SDK source checked, and all returned 404 at their upstreams. The real goals path is `/sdk/goals/{id}`. The nginx config leaves them out.

## Configuration

Save as `nginx.conf`. Replace `flags.acme.com` and the `resolver` address.

```nginx
worker_processes auto;
worker_rlimit_nofile 32768;
# error-level lines include the full request URL, which can contain a context.
error_log /dev/stderr crit;

events {
    worker_connections 16384;    # each open stream uses two: SDK side and LaunchDarkly side
}

http {
    resolver 1.1.1.1 valid=60s ipv6=off;

    # Each upstream is named after its host, so $proxy_host, SNI and certificate checks use the real name.
    upstream clientsdk.launchdarkly.com    { zone clientsdk 64k;    server clientsdk.launchdarkly.com:443 resolve; }
    upstream clientstream.launchdarkly.com { zone clientstream 64k; server clientstream.launchdarkly.com:443 resolve; }
    upstream events.launchdarkly.com       { zone events 64k;       server events.launchdarkly.com:443 resolve; }
    upstream mobile.launchdarkly.com       { zone mobile 64k;       server mobile.launchdarkly.com:443 resolve; }
    upstream otel.observability.app.launchdarkly.com { zone otel 64k; server otel.observability.app.launchdarkly.com:443 resolve; }
    upstream pub.observability.app.launchdarkly.com  { zone pub 64k;  server pub.observability.app.launchdarkly.com:443 resolve; }

    # Log only the first path segment: URLs contain base64 contexts.
    map $uri $log_path { "~^(?<first>/[^/]*)" $first; }
    log_format ld '$remote_addr [$time_local] $request_method $log_path $status '
                  '$body_bytes_sent $request_time $proxy_host $upstream_status';
    access_log /dev/stdout ld;

    large_client_header_buffers 4 16k;    # GET URLs carry the context; the default is 8k
    client_max_body_size 10m;             # events and session replay

    proxy_http_version 1.1;
    proxy_set_header Host $proxy_host;
    proxy_set_header Connection "";
    proxy_set_header Cookie "";
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_pass_header Date;               # the SDK reads LaunchDarkly's clock from event responses
    proxy_ssl_server_name on;
    proxy_ssl_verify on;
    proxy_ssl_trusted_certificate /etc/ssl/certs/ca-certificates.crt;

    server {
        listen 80;
        server_name flags.acme.com;
        return 301 https://$host$request_uri;
    }

    server {
        listen 443 ssl;
        http2 on;
        server_name flags.acme.com;
        ssl_certificate     /etc/nginx/certs/fullchain.pem;
        ssl_certificate_key /etc/nginx/certs/privkey.pem;

        # Polling, for web and mobile, with or without the Runtime Delivery Network (RDN)
        location / { proxy_pass https://clientsdk.launchdarkly.com; }

        # Streaming (server-sent events). /sdk/stream is RDN.
        location ~ ^/(eval|ping|meval|mping|sdk/stream)(/|$) {
            proxy_pass https://clientstream.launchdarkly.com;
            proxy_buffering off;
            proxy_read_timeout 360s;      # longer than the SDK's own 5 minute read timeout
        }

        # Events
        location ~ ^/events(/|$) { proxy_pass https://events.launchdarkly.com; }
        location ~ ^/mobile(/|$) { proxy_pass https://mobile.launchdarkly.com; }

        # Observability and session replay (optional)
        location /v1/ { proxy_pass https://otel.observability.app.launchdarkly.com; }
        location /observability {
            rewrite ^/observability/?(.*)$ /$1 break;
            proxy_pass https://pub.observability.app.launchdarkly.com;
        }
    }
}
```

## Run it

Put `fullchain.pem` and `privkey.pem` for `flags.acme.com` in `./certs`, then:

```bash
docker run -d --name ld-proxy --restart unless-stopped -p 80:80 -p 443:443 \
  -v "$PWD/nginx.conf:/etc/nginx/nginx.conf:ro" \
  -v "$PWD/certs:/etc/nginx/certs:ro" \
  nginx:1.30.9-alpine
```

Check it. A made-up client-side ID should return LaunchDarkly's own 401:

```bash
curl -i 'https://flags.acme.com/sdk/stream/eval?auth=000000000000000000000000' \
  -H 'Content-Type: application/json' -d '{"kind":"user","key":"test"}'
# HTTP/2 401 ... {"message":"Authentication failure"}
```

## What was tested

Docker on macOS, `nginx:stable-alpine` and `nginx:stable` (both 1.30.9), with a self-signed certificate and ports 18080 and 18443.

**Against LaunchDarkly, final config, both images:**

| Request | Result |
|---|---|
| `nginx -t` | Passed |
| All four RDN requests, with a dummy ID | 401 `{"message":"Authentication failure"}`, same as direct |
| `GET` and `REPORT` for `/sdk/evalx` and `/eval`; `GET /ping`, `/msdk`, `/meval`; `POST /mobile/events/bulk` | 401 from LaunchDarkly |
| `/sdk/goals/x`, `POST /events/bulk/x` | 404, same as direct |
| `OPTIONS /events/bulk/x` | 204 with LaunchDarkly's CORS headers |
| `POST /v1/traces`; `POST /observability` | 200; 400 GraphQL error for an empty query |

**One image, or an earlier revision with the same directives:** HTTP redirects to HTTPS (301); event responses have one `Access-Control-Allow-Origin` and one `Date`; a 2 MB body reached LaunchDarkly and an 11 MB body got 413; an unreachable resolver gave 502 without CORS headers.

**Against a local mock upstream over TLS**, because a real stream needs a valid ID:

- With `proxy_read_timeout 360s`, a stream with 90-second heartbeats stayed open for its full 3 minutes. With the 60s default, it was cut at 60 seconds.
- With `proxy_buffering on`, the mock's small events still arrived on time. `off` follows the nginx docs; this test didn't show a difference.
- SNI and `Host` were the real LaunchDarkly name, cookies were removed, and an untrusted certificate gave 502.
- RDN polling kept `auth` and `basis` unchanged, passed gzip through, and passed the three `x-ld-*` headers.

**Not tested:** a valid client-side ID, real flag data or a real LaunchDarkly stream; an SDK in a browser; mobile SDKs; load; DNS changes while running; a publicly trusted certificate; the `docker run` command on ports 80 and 443 (the same command was run on 18080 and 18443, with the `nginx:1.30.9-alpine` tag, and gave the 401 shown).

[endpoints]: https://github.com/launchdarkly/js-core/blob/76787b64b19c48413fafb94c0167ef62aa0ac927/packages/shared/sdk-client/src/datasource/Endpoints.ts
[goals]: https://github.com/launchdarkly/js-core/blob/76787b64b19c48413fafb94c0167ef62aa0ac927/packages/sdk/browser/src/goals/GoalManager.ts#L26
[browser]: https://github.com/launchdarkly/js-core/blob/76787b64b19c48413fafb94c0167ef62aa0ac927/packages/sdk/browser/src/BrowserClient.ts#L142
[config-ts]: https://github.com/launchdarkly/js-core/blob/76787b64b19c48413fafb94c0167ef62aa0ac927/packages/shared/sdk-client/src/configuration/Configuration.ts#L86
[fdv2-manager]: https://github.com/launchdarkly/js-core/blob/76787b64b19c48413fafb94c0167ef62aa0ac927/packages/shared/sdk-client/src/datasource/FDv2DataManagerBase.ts#L65
[fdv2-requestor]: https://github.com/launchdarkly/js-core/blob/76787b64b19c48413fafb94c0167ef62aa0ac927/packages/shared/sdk-client/src/datasource/fdv2/FDv2Requestor.ts#L80
[fallback]: https://github.com/launchdarkly/js-core/blob/76787b64b19c48413fafb94c0167ef62aa0ac927/packages/shared/common/src/internal/fdv2/fallbackDirective.ts#L70
[pollingbase]: https://github.com/launchdarkly/js-core/blob/76787b64b19c48413fafb94c0167ef62aa0ac927/packages/shared/sdk-client/src/datasource/fdv2/PollingBase.ts#L19
[old-config]: https://github.com/launchdarkly/js-sdk-common/blob/c4249572190be41edff4684c2823f47a0861dd39/src/configuration.js#L16
[stream-js]: https://github.com/launchdarkly/js-sdk-common/blob/c4249572190be41edff4684c2823f47a0861dd39/src/Stream.js#L16
[eventsender]: https://github.com/launchdarkly/js-sdk-common/blob/c4249572190be41edff4684c2823f47a0861dd39/src/EventSender.js#L12
[android]: https://github.com/launchdarkly/android-client-sdk/blob/cbc6ef9d06358bd7277204478c740390d5e7c469/launchdarkly-android-client-sdk/src/main/java/com/launchdarkly/sdk/android/StandardEndpoints.java
[relay]: https://github.com/launchdarkly/ld-relay/blob/296335cce6f827eb99a659e71231020c703ce5ab/docs/endpoints.md
[domains]: https://launchdarkly.com/docs/sdk/concepts/domain-list
[rdn]: https://launchdarkly.com/docs/sdk/features/runtime-delivery-network
[context-size]: https://launchdarkly.com/docs/sdk/features/context-config#about-context-size
[user-data]: https://launchdarkly.com/docs/guides/account/user-data#use-report-in-the-javascript-sdk
[proxy_pass]: https://nginx.org/en/docs/http/ngx_http_proxy_module.html#proxy_pass
[proxy_buffering]: https://nginx.org/en/docs/http/ngx_http_proxy_module.html#proxy_buffering
[proxy_read_timeout]: https://nginx.org/en/docs/http/ngx_http_proxy_module.html#proxy_read_timeout
[proxy_set_header]: https://nginx.org/en/docs/http/ngx_http_proxy_module.html#proxy_set_header
[proxy_hide_header]: https://nginx.org/en/docs/http/ngx_http_proxy_module.html#proxy_hide_header
[proxy_ssl_server_name]: https://nginx.org/en/docs/http/ngx_http_proxy_module.html#proxy_ssl_server_name
[proxy_ssl_verify]: https://nginx.org/en/docs/http/ngx_http_proxy_module.html#proxy_ssl_verify
[proxy_ssl_name]: https://nginx.org/en/docs/http/ngx_http_proxy_module.html#proxy_ssl_name
[keepalive]: https://nginx.org/en/docs/http/ngx_http_upstream_module.html#keepalive
[resolve]: https://nginx.org/en/docs/http/ngx_http_upstream_module.html#resolve
[resolver]: https://nginx.org/en/docs/http/ngx_http_core_module.html#resolver
[location]: https://nginx.org/en/docs/http/ngx_http_core_module.html#location
[client_max_body_size]: https://nginx.org/en/docs/http/ngx_http_core_module.html#client_max_body_size
[large_client_header_buffers]: https://nginx.org/en/docs/http/ngx_http_core_module.html#large_client_header_buffers
[rewrite]: https://nginx.org/en/docs/http/ngx_http_rewrite_module.html#break
[add_header]: https://nginx.org/en/docs/http/ngx_http_headers_module.html#add_header
[gzip]: https://nginx.org/en/docs/http/ngx_http_gzip_module.html#gzip
[http2]: https://nginx.org/en/docs/http/ngx_http_v2_module.html#http2
[worker_connections]: https://nginx.org/en/docs/ngx_core_module.html#worker_connections
[worker_shutdown_timeout]: https://nginx.org/en/docs/ngx_core_module.html#worker_shutdown_timeout
[control]: https://nginx.org/en/docs/control.html
[changes]: https://nginx.org/en/CHANGES
[df-debian]: https://github.com/nginx/docker-nginx/blob/master/stable/debian/Dockerfile
[df-alpine]: https://github.com/nginx/docker-nginx/blob/master/stable/alpine/Dockerfile
[local-resolvers]: https://github.com/nginx/docker-nginx/blob/master/stable/alpine-slim/15-local-resolvers.envsh
[cors-check]: https://fetch.spec.whatwg.org/#concept-cors-check
[cf-behavior]: https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/RequestAndResponseBehaviorCustomOrigin.html
[cf-origin]: https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/controlling-origin-requests.html
[ip-sysctl]: https://www.kernel.org/doc/html/latest/networking/ip-sysctl.html

## Changes for the setup page

The config above is what the setup page (`site/`) generates. It differs from the first version tested in this file in two ways, to match [issue #10](https://github.com/launchdarkly-labs/cloudfront-reverse-proxy/issues/10): `/sdk/*` goes to `clientsdk.launchdarkly.com` instead of `app.launchdarkly.com`, and `/mobile` goes to `mobile.launchdarkly.com`, the mobile events host in the [domain list](https://launchdarkly.com/docs/sdk/concepts/domain-list).

It was retested with a dummy ID on nginx 1.30.9: five new containers, 165 requests, all with the expected LaunchDarkly response.

**Open question:** in one earlier run, three requests to `clientsdk` returned 502 a few seconds after nginx started, while `clientstream` worked. It didn't happen again, and the cause wasn't found. A slow first DNS lookup is a possible cause, because nginx looks up `resolve` upstreams after it starts.
