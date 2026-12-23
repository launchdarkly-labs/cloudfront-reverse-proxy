# Test your proxy

These tests run against a proxy you've already deployed. They need Node.js, the proxy's URL and a client-side ID, which isn't secret. To test changes to this repository, see [CONTRIBUTING.md](../CONTRIBUTING.md#testing).

## Streaming connection drops

If streaming connections are closed early, browser dev tools show the `eventsource` request ending in `(failed) net::ERR_HTTP2_PROTOCOL_ERROR`, and the SDK logs a stream error and reconnects. `tests/stream-drop` checks for this: it runs the LaunchDarkly React SDK in headless Chromium against your proxy, holds the stream open, and fails if the connection is ever closed and reopened. A second stream records each heartbeat, so a drop can be compared with the time since the last data.

```bash
cd tests/stream-drop
npm install
npx playwright install chromium
PROXY_URL=https://flags.my-company-domain.com CLIENT_SIDE_ID=your-client-side-id DURATION_SECONDS=480 npm test
```

The test exits `0` on pass and `1` on fail. Changing a flag during the run is optional; each update is logged.

## Performance

`tests/perf` measures how much latency the proxy adds by sending the same traffic through the proxy and directly to LaunchDarkly, and comparing the two.

- `npm run http`: requests each proxied route (flag polling, streaming, events, observability traces and sessions) at a fixed concurrency, and reports p50/p90/p99 latency, errors, and CloudFront's cache status. The request bodies are empty, so no data is created in LaunchDarkly.
- `npm run sdk`: loads the LaunchDarkly React SDK in headless Chromium, alternating between the proxy and LaunchDarkly's default URLs, and reports how long each page takes to have flags. With `OBSERVABILITY=1` it also loads the observability and session replay plugins and times their requests. This creates real sessions, from service `proxy-perf-test`, in your project.

```bash
cd tests/perf
npm install
npx playwright install chromium
export PROXY_URL=https://flags.my-company-domain.com CLIENT_SIDE_ID=your-client-side-id
npm run http                     # REQUESTS=200 CONCURRENCY=10 STREAM_REQUESTS=30 by default
RUNS=10 OBSERVABILITY=1 npm run sdk
```

Both fail if any request through the proxy fails. Set `MAX_OVERHEAD_MS` to also fail `npm run http` when the proxy's median is that much slower than direct on any route.

On CloudFront, flag polling shows as `RefreshHit`. See [Caching](cloudfront.md#caching).
