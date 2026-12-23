# LaunchDarkly Reverse Proxy

Serve LaunchDarkly from a domain you own, so your apps' SDK requests go to a URL such as `flags.my-company-domain.com` instead of LaunchDarkly. Run the proxy on AWS CloudFront, Google Cloud or Azure, or host it yourself with nginx.

It works with client-side JavaScript SDKs, and the observability and session replay plugins.

> **⚠️ Disclaimer:** This is not an officially supported solution by LaunchDarkly.

![A browser sends flag, streaming and event requests to flags.acme.com, and the proxy sends each one to a different LaunchDarkly host based on its path](site/routing.gif)

## Set up your proxy

**[Open the setup page](https://launchdarkly-labs.github.io/cloudfront-reverse-proxy/)** to choose a proxy, fill in your details, and copy the deployment commands and SDK configuration. Everything runs in your browser; nothing you enter is sent anywhere.

[![The first two steps of the setup page: choose a proxy, then enter your details](docs/images/setup-page.png)](https://launchdarkly-labs.github.io/cloudfront-reverse-proxy/)

To try the AWS proxy with its default settings and no domain, launch it from the AWS console:

[![Launch Stack](https://s3.amazonaws.com/cloudformation-examples/cloudformation-launch-stack.png)](https://console.aws.amazon.com/cloudformation/home?region=us-east-1#/stacks/create/review?templateURL=https://ld-cloudfront-proxy-templates-09-25-25.s3.amazonaws.com/cloudfront.yaml&stackName=ld-cloudfront-proxy&param_UseCustomDomain=false&param_PriceClass=PriceClass_100&param_EnableLogging=false)

## Choose a proxy

| | AWS CloudFront | Google Cloud (preview) | Azure (preview) | nginx |
|---|---|---|---|---|
| Guide | [CloudFormation](infrastructure/templates/cloudformation/README.md) or [Terraform](infrastructure/templates/terraform/README.md) | [Terraform](infrastructure/templates/google-cloud/README.md) | [Terraform](infrastructure/templates/azure/README.md) | [Setup page](https://launchdarkly-labs.github.io/cloudfront-reverse-proxy/) and [notes](docs/research/nginx-reverse-proxy.md) |
| Built on | CloudFront | Global external Application Load Balancer | Application Gateway v2 | nginx, on servers you run |
| Reach | Global | Global | One region | Wherever you run it |
| Certificate | Created for you | Created for you | You supply one | You supply one |
| Works without your own domain | Yes | No | No | No |
| DNS records | Created for you in Route 53 | You create them | You create them | You create them |
| Streams close after | 120 seconds of silence | 24 hours in total | 240 seconds of silence | 360 seconds of silence |
| Fixed cost per month | None | About $18 | About $150 to $266 | Your servers |

You don't have to match the cloud your app runs on: any of these works with apps hosted anywhere.

**Google Cloud and Azure are previews.** Neither has been deployed to a live cloud yet, so follow the checks in its guide before you send production traffic through it.

**Why Azure runs in one region:** Azure's global service, Front Door, is the closest match to CloudFront, but Microsoft says it [doesn't support Server-Sent Events (SSE)](https://learn.microsoft.com/en-us/azure/frontdoor/standard-premium/websocket), which LaunchDarkly streaming needs. The module uses Application Gateway instead, so people far from its region get their first flags more slowly, and the proxy goes down if that region does. If your users are worldwide, consider the CloudFront proxy: it works with apps hosted on any cloud. If Front Door adds SSE support, we plan to switch to it.

For CloudFront's custom domains, price classes and streaming timeout, see [About the CloudFront proxy](docs/cloudfront.md).

## SDK Configuration

This is the same for every proxy. Set all three URLs to the proxy's URL: the SDK adds a different path for each kind of traffic, and the proxy uses the path to pick the LaunchDarkly host. If you leave one out, the SDK sends that traffic straight to LaunchDarkly. The [setup page](https://launchdarkly-labs.github.io/cloudfront-reverse-proxy/) fills these examples in with your domain.

### React SDK (React Applications)

`@launchdarkly/react-sdk` 4.2 or later. The JavaScript SDK (`@launchdarkly/js-client-sdk` 4.9 or later) takes the same options.

```javascript
import { createLDReactProvider } from '@launchdarkly/react-sdk';

const context = { kind: 'user', key: 'example-user-key' };

export const LDProvider = createLDReactProvider('your-client-side-id', context, {
  ldOptions: {
    baseUri: 'https://flags.my-company-domain.com',   // polling
    streamUri: 'https://flags.my-company-domain.com', // streaming
    eventsUri: 'https://flags.my-company-domain.com', // events
    dataSystem: {}, // Optional: turns on the Runtime Delivery Network (RDN)
  },
});
```

The [Runtime Delivery Network](https://launchdarkly.com/docs/sdk/features/runtime-delivery-network) (RDN) is an SDK setting, and it's off unless you add `dataSystem`. We recommend it for resiliency and a smaller initial payload. The proxy supports both: the RDN polls `/sdk/poll/eval` and streams from `/sdk/stream/eval`. Not available for iOS yet.

By default the SDK puts the context, base64-encoded but not encrypted, in the request URL, so it can end up in access logs. To [send it in the request body](https://launchdarkly.com/docs/sdk/features/runtime-delivery-network#send-the-context-in-the-request-body) instead, set `usePost` with the RDN on. The browser's own `EventSource` can't send `POST`, so streaming also needs the one LaunchDarkly provides in `@launchdarkly/js-client-sdk` 4.14 or later:

```javascript
import { fetchBrowserEventSource } from '@launchdarkly/js-client-sdk/fetch-eventsource';

// Add to the options above:
dataSystem: {},
usePost: true,
eventSource: fetchBrowserEventSource,
```

The proxy needs no changes for this. `usePost` replaces `useReport`, which none of the managed proxies support.

With `launchdarkly-react-client-sdk` 3.x, which doesn't support the RDN:

```javascript
const LDProvider = await asyncWithLDProvider({
  clientSideID: 'your-client-side-id',
  context: { kind: 'user', key: 'example-user-key' },
  options: {
    baseUrl: 'https://flags.my-company-domain.com',
    streamUrl: 'https://flags.my-company-domain.com',
    eventsUrl: 'https://flags.my-company-domain.com',
  },
});
```

### Observability and Session Replay (Optional)

If you use the LaunchDarkly observability or session replay browser plugins, point them at the proxy too. These settings are client-side only and are optional: if you leave them out, the plugins send data directly to LaunchDarkly and the proxy's observability routes go unused.

```javascript
import Observability from '@launchdarkly/observability';
import SessionReplay from '@launchdarkly/session-replay';

// Add to the SDK options above
plugins: [
  new Observability({
    backendUrl: 'https://flags.my-company-domain.com/observability',
    otel: { otlpEndpoint: 'https://flags.my-company-domain.com' },
  }),
  new SessionReplay({
    backendUrl: 'https://flags.my-company-domain.com/observability',
  }),
]
```

| Plugin option | Proxy URL | LaunchDarkly URL |
|---|---|---|
| `otel.otlpEndpoint` | `https://<proxy>/v1/*` | `https://otel.observability.app.launchdarkly.com/v1/*` |
| `backendUrl` (both plugins) | `https://<proxy>/observability` | `https://pub.observability.app.launchdarkly.com/` |

Set `otlpEndpoint` to the proxy URL alone; the plugin adds `/v1/traces`, `/v1/metrics` and `/v1/logs`. Set `backendUrl` including `/observability`; the proxy removes that prefix before forwarding. Session replay has no separate URL: replay data is sent to `backendUrl`.

## SDK compatibility

| SDK type | Supported | Notes |
|----------|-----------|--------|
| **Client-side JavaScript SDKs** | ✅ Yes | JavaScript, React (browser). Don't turn on `useReport`: CloudFront doesn't accept the `REPORT` method, and it's untested on Google Cloud and Azure. Use [`usePost`](#react-sdk-react-applications) with the RDN instead |
| **Server-side SDKs** | ❌ Use the Relay Proxy | A reverse proxy doesn't help server-side SDKs. Use the [Relay Proxy](https://launchdarkly.com/docs/sdk/relay-proxy) instead |
| **Mobile SDKs** | ❌ Not on AWS, Google Cloud or Azure | iOS, Android, Flutter and React Native use their own paths (`/msdk`, `/meval` and `/mobile`), which these proxies don't route yet. The nginx configuration has the routes, but they haven't been tested with a mobile SDK |

Each application sets its own SDK URLs, so some of your LaunchDarkly projects can use the proxy while others connect directly.

## Where requests go

| LaunchDarkly host | What it serves |
|---|---|
| `clientsdk.launchdarkly.com` | Client-side flags, with or without the RDN, and goals |
| `clientstream.launchdarkly.com` | Client-side streaming |
| `events.launchdarkly.com` | Events (`/events/*`) |
| `otel.observability.app.launchdarkly.com` | Observability traces, metrics and logs (`/v1/*`) |
| `pub.observability.app.launchdarkly.com` | Observability sessions and session replay (`/observability`) |

## Test your proxy

To check it, open your app and look in the browser's Network tab. SDK requests should go to your proxy, and none to `launchdarkly.com`.

[Test your proxy](docs/testing.md) has scripts that check for dropped streams and measure how much latency the proxy adds.

## Remove your proxy

Point your SDKs away from the proxy first, then follow the "Remove it" steps for [CloudFormation](infrastructure/templates/cloudformation/README.md#remove-it), [Terraform on AWS](infrastructure/templates/terraform/README.md#remove-it), [Google Cloud](infrastructure/templates/google-cloud/README.md#remove-it) or [Azure](infrastructure/templates/azure/README.md#remove-it). Each one deletes only what it created, and nothing else in your account.

## GitHub Actions workflows

| Workflow | Runs | What it does |
|---|---|---|
| **Terraform checks** (`terraform.yml`) | On pull requests | Offline checks for the AWS, Google Cloud and Azure modules: Terraform fmt, validate, tests, tflint, Trivy and the docs tables; cfn-lint; and that every template and module routes the same way. No cloud access. |
| **Setup page** (`pages.yml`) | On pull requests and merges to `main` that change the page or the templates | Tests the [setup page](https://launchdarkly-labs.github.io/cloudfront-reverse-proxy/) in `site/`, and publishes it to GitHub Pages from `main` |
| **Deploy CloudFormation Template to S3** (`deploy-template-to-s3-bucket.yml`) | When the templates change on `main`, or by hand | Uploads the templates behind the one-click deploy buttons |
| **Deploy or destroy proxy** (`deploy.yml`) | By hand | Deploys or destroys the proxy in your AWS account. See [Deploy from GitHub Actions](docs/deploy-from-github-actions.md). |
| **Terraform integration test** (`terraform-integration.yml`) | By hand, before merging changes to the proxy | Deploys the Terraform module to AWS, checks every route, and destroys it. See [CONTRIBUTING.md](CONTRIBUTING.md#terraform-integration-test-in-github-actions). |
| **Release** (`release.yml`) | By hand, with the version to release | Tags `main` and publishes a GitHub release. See [CONTRIBUTING.md](CONTRIBUTING.md#releasing). |

The workflows that use AWS sign in with GitHub OIDC, so no AWS keys are stored in GitHub. In `launchdarkly-labs/cloudfront-reverse-proxy`, only repository admins can run them by hand. Forks don't have this restriction.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for how to test changes and publish a release.

## License

This project is licensed under the Apache License 2.0 - see the [LICENSE](LICENSE) file for details.
