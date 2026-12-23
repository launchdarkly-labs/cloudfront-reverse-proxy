# AWS CloudFront Proxy for LaunchDarkly

An AWS CloudFront distribution that acts as a reverse proxy for LaunchDarkly's SDK and events APIs: client-side JavaScript SDKs, server-side SDKs (opt-in), and the observability plugins. For when network calls need to come from a specific URL instead of LaunchDarkly.

> **⚠️ Disclaimer:** This is not an officially supported solution by LaunchDarkly.

> **Note:** All streaming endpoints use **no-cache policies** for real-time updates.

## Set Up Your Proxy

**[Open the setup page](https://launchdarkly-labs.github.io/cloudfront-reverse-proxy/)** to choose a proxy (CloudFront with CloudFormation or Terraform, Google Cloud, Azure, or nginx), fill in your details, and copy the deployment commands and SDK configuration. It also shows how your app's requests change. Everything runs in your browser; nothing you enter is sent anywhere.

[![The setup page: choose a proxy, enter your details, and copy the commands to deploy it](docs/images/setup-page.png)](https://launchdarkly-labs.github.io/cloudfront-reverse-proxy/)

For nginx, see also the [nginx research notes](docs/research/nginx-reverse-proxy.md). The rest of this README covers CloudFront.

### Google Cloud and Azure (preview)

Terraform modules with the same routes as the CloudFront proxy. **Neither has been deployed to a live cloud yet,** so follow the checks in its README before you send production traffic through it.

| | CloudFront | [Google Cloud](infrastructure/templates/google-cloud/README.md) | [Azure](infrastructure/templates/azure/README.md) |
|---|---|---|---|
| Built on | CloudFront | Global external Application Load Balancer | Application Gateway v2 |
| Reach | Global | Global | One region |
| Certificate | Created for you | Created for you | You supply one |
| Works without your own domain | Yes | No | No |
| DNS records | Created for you in Route 53 | You create them | You create them |
| Streams close after | 120 seconds of silence | 24 hours in total | 240 seconds of silence |
| Fixed cost per month | None | About $18 | About $150 to $266 |

**Why Azure runs in one region:** Azure's global service, Front Door, is the closest match to CloudFront, but Microsoft says it [doesn't support Server-Sent Events (SSE)](https://learn.microsoft.com/en-us/azure/frontdoor/standard-premium/websocket), which LaunchDarkly streaming needs. The module uses Application Gateway instead, so people far from its region get their first flags more slowly, and the proxy goes down if that region does. If your users are worldwide, consider the CloudFront proxy: it works with apps hosted on any cloud. If Front Door adds SSE support, we plan to switch to it.

## Quick Start

### Prerequisites

1. **AWS CLI configured** with appropriate permissions
2. **AWS SSO login** (if using SSO)

### Check AWS Authentication

```bash
# Check if you're logged in
aws sts get-caller-identity

# If you get "Token has expired and refresh failed", re-login:
aws sso login --profile YOUR-PROFILE
```

## 🚀 One-Click Deploy

Deploy the CloudFront reverse proxy directly from the AWS Console with pre-configured settings.

| Region | Launch Stack | Console Link |
|--------|--------------|--------------|
| **US East (N. Virginia)** | [![Launch Stack](https://s3.amazonaws.com/cloudformation-examples/cloudformation-launch-stack.png)](https://console.aws.amazon.com/cloudformation/home?region=us-east-1#/stacks/create/review?templateURL=https://ld-cloudfront-proxy-templates-09-25-25.s3.amazonaws.com/cloudfront.yaml&stackName=ld-cloudfront-proxy&param_UseCustomDomain=false&param_PriceClass=PriceClass_100&param_EnableLogging=false) | [Text Link](https://console.aws.amazon.com/cloudformation/home?region=us-east-1#/stacks/create/review?templateURL=https://ld-cloudfront-proxy-templates-09-25-25.s3.amazonaws.com/cloudfront.yaml&stackName=ld-cloudfront-proxy&param_UseCustomDomain=false&param_PriceClass=PriceClass_100&param_EnableLogging=false) |
| **US East (Ohio)** | [![Launch Stack](https://s3.amazonaws.com/cloudformation-examples/cloudformation-launch-stack.png)](https://console.aws.amazon.com/cloudformation/home?region=us-east-2#/stacks/create/review?templateURL=https://ld-cloudfront-proxy-templates-09-25-25.s3.amazonaws.com/cloudfront.yaml&stackName=ld-cloudfront-proxy&param_UseCustomDomain=false&param_PriceClass=PriceClass_100&param_EnableLogging=false) | [Text Link](https://console.aws.amazon.com/cloudformation/home?region=us-east-2#/stacks/create/review?templateURL=https://ld-cloudfront-proxy-templates-09-25-25.s3.amazonaws.com/cloudfront.yaml&stackName=ld-cloudfront-proxy&param_UseCustomDomain=false&param_PriceClass=PriceClass_100&param_EnableLogging=false) |
| **US West (Oregon)** | [![Launch Stack](https://s3.amazonaws.com/cloudformation-examples/cloudformation-launch-stack.png)](https://console.aws.amazon.com/cloudformation/home?region=us-west-2#/stacks/create/review?templateURL=https://ld-cloudfront-proxy-templates-09-25-25.s3.amazonaws.com/cloudfront.yaml&stackName=ld-cloudfront-proxy&param_UseCustomDomain=false&param_PriceClass=PriceClass_100&param_EnableLogging=false) | [Text Link](https://console.aws.amazon.com/cloudformation/home?region=us-west-2#/stacks/create/review?templateURL=https://ld-cloudfront-proxy-templates-09-25-25.s3.amazonaws.com/cloudfront.yaml&stackName=ld-cloudfront-proxy&param_UseCustomDomain=false&param_PriceClass=PriceClass_100&param_EnableLogging=false) |
| **EU West (Ireland)** | [![Launch Stack](https://s3.amazonaws.com/cloudformation-examples/cloudformation-launch-stack.png)](https://console.aws.amazon.com/cloudformation/home?region=eu-west-1#/stacks/create/review?templateURL=https://ld-cloudfront-proxy-templates-09-25-25.s3.amazonaws.com/cloudfront.yaml&stackName=ld-cloudfront-proxy&param_UseCustomDomain=false&param_PriceClass=PriceClass_100&param_EnableLogging=false) | [Text Link](https://console.aws.amazon.com/cloudformation/home?region=eu-west-1#/stacks/create/review?templateURL=https://ld-cloudfront-proxy-templates-09-25-25.s3.amazonaws.com/cloudfront.yaml&stackName=ld-cloudfront-proxy&param_UseCustomDomain=false&param_PriceClass=PriceClass_100&param_EnableLogging=false) |

You can deploy to any AWS region by changing `region=us-east-1` in the URL to your preferred region (e.g., `region=ap-southeast-1`).

**Template URL:** `https://ld-cloudfront-proxy-templates-09-25-25.s3.amazonaws.com/cloudfront.yaml`

The templates are automatically updated via GitHub Actions when changes to `infrastructure/templates/cloudformation/cloudfront.yaml` or `infrastructure/templates/cloudformation/remove-cloudfront.yaml` are merged to main

## Prerequisites for Custom Domain

When using a custom domain (`UseCustomDomain=true`), ensure the following prerequisites are met:

### Route 53 Hosted Zone

The custom domain must have a **public** Route 53 hosted zone in the same AWS account, and **Route 53 must be authoritative** for the domain (the domain's NS records at the registrar must point to Route 53 nameservers).

**What happens automatically:**
1. The template looks up the hosted zone for your domain (e.g., `example.com` for `flags.example.com`), or the one you set in `HostedZoneName`
2. ACM creates an SSL certificate with DNS validation
3. ACM automatically creates DNS validation CNAME records in Route 53
4. CloudFormation waits for certificate validation to complete
5. CloudFront distribution is created with the validated certificate
6. DNS A record is created pointing to the CloudFront distribution

**Why DNS delegation matters:**
- ACM creates validation CNAME records in your Route 53 hosted zone
- For validation to succeed, public DNS queries must resolve to Route 53 (not CloudFlare, GoDaddy, etc.)
- If the domain is delegated elsewhere, ACM cannot see its own validation records and the certificate remains in `PENDING_VALIDATION` indefinitely

**Verify Route 53 is authoritative for your domain:**
```bash
# Check public DNS nameservers for your domain
dig +short NS yourdomain.com

# Get your Route 53 nameservers
aws route53 get-hosted-zone --id YOUR_HOSTED_ZONE_ID \
  --query "DelegationSet.NameServers" --output table

# These should match!
```

**If they don't match: this will not work!**
Alternatively, you may update your domain registrar's NS records to point to the Route 53 nameservers shown in the above command.  WARNING! This is a much larger change and should not be performed without understanding the full impact.

## Configuration Options

| Parameter | Default | Options | Description |
|-----------|---------|---------|-------------|
| `UseCustomDomain` | `false` | `true`/`false` | Use your own domain instead of CloudFront default |
| `DomainName` | `""` | Your domain | Required if UseCustomDomain=true (e.g., `flags.my-company.com`) - will auto-create certificate and DNS records |
| `HostedZoneName` | `""` | Your hosted zone | Optional public Route 53 hosted zone for `DomainName` (e.g., `my-company.com`). Leave empty to use the closest match in the account |
| `PriceClass` | `PriceClass_100` | `PriceClass_100`/`200`/`All` | Which CloudFront locations serve your traffic. See [Price Class Options](#price-class-options) |
| `EnableLogging` | `false` | `true`/`false` | Enable CloudFront access logging |
| `LoggingBucket` | `""` | S3 bucket name | Required if EnableLogging=true |
| `CertificateArn` | `""` | ACM certificate ARN in `us-east-1` | Bring your own certificate, for DNS outside Route 53. Needs `UseCustomDomain=true` and `DomainName`. No certificate, hosted zone lookup or DNS record is created: create a CNAME from `DomainName` to the `DistributionDomainName` output yourself. See [DNS outside Route 53](#dns-outside-route-53-bring-your-own-certificate). |
| `EnableClientSideRoutes` | `true` | `true`/`false` | Routes for client-side JavaScript SDKs |
| `EnableServerSideRoutes` | `false` | `true`/`false` | Routes for server-side SDKs. See [Server-side SDKs](#server-side-sdks) |
| `EnableObservabilityRoutes` | `true` | `true`/`false` | Routes for the observability and session replay plugins |
| `StreamReadTimeout` | `120` | seconds | Origin response timeout for the streaming origins. Above 120 needs an AWS quota increase |
| `PermissionsBoundaryArn` | `""` | Managed policy ARN | Optional permissions boundary for the hosted zone lookup role. The **Deploy or destroy proxy** workflow sets it (see [Option 4](#option-4-deploy-from-github-actions-in-your-fork)). |

At least one of `EnableClientSideRoutes` and `EnableServerSideRoutes` must be `true`.

### DNS outside Route 53 (bring your own certificate)

If your DNS isn't in Route 53 in the same account (Cloudflare, GoDaddy, an internal DNS, or another AWS account), bring the certificate yourself:

1. Request or import a certificate for the proxy domain in ACM in **us-east-1**, the only region CloudFront accepts certificates from, and validate it at your DNS provider.
2. Deploy with `UseCustomDomain=true`, `DomainName=flags.my-company-domain.com` and `CertificateArn=<certificate ARN>` (Terraform: `domain_name` and `certificate_arn`).
3. Create a CNAME from the domain to the distribution's domain: the `DnsRecord` output (Terraform: `dns_record`), such as `flags.my-company-domain.com CNAME d111111abcdef8.cloudfront.net`.

The proxy answers on the domain as soon as the CNAME resolves. The certificate stays yours: removing the proxy doesn't delete it. So does the CNAME, so delete that yourself.

### Price Class Options

The price class limits which CloudFront locations serve your traffic. It isn't a fixed fee: you pay for traffic, and some locations cost more. People outside the class can still use the proxy, but it may be slower for them.

- **PriceClass_100** (default, lowest cost): US, Canada, Mexico, Europe, Israel and Türkiye
- **PriceClass_200**: adds Japan, India, Hong Kong, Indonesia, Malaysia, the Philippines, Singapore, South Korea, Taiwan, Thailand and Vietnam
- **PriceClass_All**: adds South America, Australia, New Zealand, the Middle East and Africa

These groups come from [CloudFront pricing](https://aws.amazon.com/cloudfront/pricing/pay-as-you-go/). Google Cloud and Azure have no price class. Google's load balancer always uses its whole network, and the Azure gateway runs in the one region you choose.

### Limitations

> **Note:** Only one sub-domain address was tested (e.g., `flags.mydomain.com`). Behavior may be different or not work if you're trying to use multiple sub-domains such as `my.flags.mydomain.com`.

## Known Limitations

### Streaming Connection Timeout

> **⚠️ Important:** CloudFront closes an origin connection that sends nothing for longer than its origin response timeout (`OriginReadTimeout`). The default is **30 seconds**, which drops idle streaming connections between LaunchDarkly heartbeats. This template sets it to **120 seconds** on the streaming origins (`clientstream.launchdarkly.com` and `stream.launchdarkly.com`), the maximum without an AWS quota increase. The `StreamReadTimeout` parameter (Terraform: `stream_read_timeout`) changes it.

**Observed behavior** (October 2026, `clientstream.launchdarkly.com` through this proxy):
- Heartbeats arrived 61–90 seconds apart, inside the 120 second timeout
- A stream stayed open for the full 7 minute test with no reconnects
- With the 30 second default, the same stream closed after exactly 30 seconds

**If heartbeat gaps ever exceed 120 seconds:**
- Flag evaluations and updates continue to work correctly
- The LaunchDarkly SDK handles reconnection automatically
- Logs may show frequent connection retry events

**Workaround:** Request a quota increase for the CloudFront origin response timeout, then raise `StreamReadTimeout` (Terraform: `stream_read_timeout`) to match. This requires approval from AWS.

**Server-side streams** (`stream.launchdarkly.com/all`) go through the same 120 second timeout. Observed in December 2026 through this proxy, by the integration test: a server-side stream and a client-side stream each stayed open for the full 5 minute hold with no reconnect, with 3 heartbeats each and at most 93 seconds (server-side) and 89 seconds (client-side) without a byte. Straight from LaunchDarkly over 10 minutes, the longest gaps were 90 seconds (`stream.launchdarkly.com`) and 94 seconds (`clientstream.launchdarkly.com`). That leaves under 30 seconds of margin. LaunchDarkly doesn't document its heartbeat interval, and older server-side SDK sources say it's 3 minutes; if it ever goes above 120 seconds again, server-side streams reconnect every 120 seconds. The SDKs reconnect on their own and keep serving the flags they have, but each reconnect fetches the full flag set again. If your SDK logs show stream reconnects every 2 minutes, raise the timeout with an AWS quota increase, or use polling.


### Option 1: AWS CloudFront Reverse proxy with Custom DNS

**Deployment time:** ~15-20 minutes (CloudFront global propagation)

```bash
aws cloudformation deploy \
  --template-file infrastructure/templates/cloudformation/cloudfront.yaml \
  --stack-name ld-cloudfront-proxy \
  --parameter-overrides \
    UseCustomDomain=true \
    DomainName=flags.my-company-domain.com \
    PriceClass=PriceClass_100 \
  --capabilities CAPABILITY_IAM \
  --region us-east-1
```

Your reverse proxy URL will be the DomainName specified in the above command, but you can also run the below command to get it:
### Get Your Proxy URL

```bash
aws cloudformation describe-stacks \
  --stack-name ld-cloudfront-proxy \
  --query 'Stacks[0].Outputs' \
  --output table
```

This will return your CloudFront domain (e.g., `flags.my-company-domain.com`)


### Option 2: AWS CloudFront Reverse proxy with generic DNS

**Deployment time:** ~15-20 minutes (CloudFront global propagation)

```bash
aws cloudformation deploy \
  --template-file infrastructure/templates/cloudformation/cloudfront.yaml \
  --stack-name ld-cloudfront-proxy \
  --parameter-overrides \
    UseCustomDomain=false \
    PriceClass=PriceClass_100 \
    EnableLogging=false \
  --region us-east-1
```

### Get Your Proxy URL

```bash
aws cloudformation describe-stacks \
  --stack-name ld-cloudfront-proxy \
  --query 'Stacks[0].Outputs' \
  --output table
```

This will return your CloudFront domain: `d4a2b1c1d5e6f9.cloudfront.net`

### Option 3: Terraform

`infrastructure/templates/terraform` is a Terraform module that creates the same proxy as the CloudFormation template, without the Lambda functions: the Route 53 hosted zone is looked up directly. `examples/basic` is a root configuration that calls it.

```bash
cd infrastructure/templates/terraform/examples/basic
terraform init
terraform apply -var name=ld-cloudfront-proxy -var domain_name=flags.my-company-domain.com
terraform output proxy_url
```

To remove the proxy, run `terraform destroy` with the same variables. It deletes only what the module created.

If the certificate's validation record already exists, for example because another certificate covers the same domain, `terraform apply` stops with an error instead of taking it over. Set `create_validation_record = false` to use the existing record and leave it alone. Set it before destroying, too, if another certificate has come to rely on the module's record: first run `terraform state rm` on `aws_route53_record.certificate_validation`, so Terraform forgets the record instead of deleting it.

To call the module from your own configuration, copy `examples/basic`: it sets `source`, the provider, and a commented-out S3 backend. The module has no provider block of its own, so it uses your credentials and works with `count`, `for_each` and `depends_on`. Its AWS provider must be in `us-east-1`, the only region CloudFront accepts certificates from; the module stops with an error before creating a certificate anywhere else. Keep the state in a shared, locked backend such as S3 with `use_lockfile = true` rather than on one machine.

If `domain_name` is the zone apex (for example `example.com`), set `hosted_zone_name` to the same name; there is no parent zone to default to. If your DNS isn't in Route 53 in the same account, set `certificate_arn` too and create the CNAME yourself; see [DNS outside Route 53](#dns-outside-route-53-bring-your-own-certificate).

The route groups are switches: `client_side_routes` and `observability_routes` default to `true`, `server_side_routes` to `false`. For server-side SDKs only:

```hcl
module "proxy" {
  source = "github.com/launchdarkly-labs/cloudfront-reverse-proxy//infrastructure/templates/terraform?ref=<tag>"

  name               = "ld-server-sdk-proxy"
  client_side_routes = false
  server_side_routes = true
}
```

With `client_side_routes = false`, requests that match no route go to `sdk.launchdarkly.com` uncached, as server-side requests, instead of to `clientsdk.launchdarkly.com`. The client-side cache, origin request and CORS policies aren't created then, which matters because an account has a quota of 20 custom policies of each type.

Upgrading from 1.1.0 keeps your proxy: the policies and function that now have a `count` are moved in state, not replaced. The observability routes switch from the managed `Managed-AllViewerExceptHostHeader` policy to a new `<name>-LDAllHeadersNoCookies` policy, which is the same without cookies.

Changing `domain_name` on a running proxy creates and validates the new certificate first, switches the distribution to it, creates the new DNS record, and only then removes the old record and certificate. The proxy is unreachable for about 3 minutes while CloudFront deploys the switch: the old name stops working when the deployment starts, and the new one works when it finishes. Resolvers that looked up the new name before it existed can keep the failed lookup cached for the zone's negative TTL (15 minutes in a default Route 53 zone). To change domains without downtime, deploy a second proxy with a different `name` and move your SDKs to it.

The Terraform and provider versions below are the ones the tests pass on: Terraform 1.7.0 and 1.17.3, and the AWS provider 5.11.0, 5.100.0 and 6.75.0. The AWS provider before 5.11 can't create the `cloudfront-js-2.0` function.

<!-- BEGIN_TF_DOCS -->
##### Requirements

| Name | Version |
| ---- | ------- |
| terraform | >= 1.7 |
| aws | >= 5.11, < 7.0 |

##### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| certificate\_arn | ARN of an existing ACM certificate in us-east-1 that covers domain\_name, for DNS outside Route 53. The module then creates no certificate, hosted zone lookup or DNS record: create a CNAME from domain\_name to the dns\_record output yourself. Leave empty to have the module create and validate a certificate in Route 53. | `string` | `""` | no |
| client\_side\_routes | Routes for client-side JavaScript SDKs (flags, streaming and events at clientsdk., clientstream. and events.launchdarkly.com). | `bool` | `true` | no |
| create\_validation\_record | Create the certificate's DNS validation record, and delete it on destroy. Set to false if the record already exists, or if other certificates for domain\_name rely on it. Not used with certificate\_arn. | `bool` | `true` | no |
| domain\_name | Custom domain for the proxy (e.g. flags.example.com). Creates an ACM certificate and Route 53 record, unless certificate\_arn is set. Leave empty to use the CloudFront domain. | `string` | `""` | no |
| hosted\_zone\_name | Public Route 53 hosted zone for domain\_name. Defaults to domain\_name without its first label (flags.example.com -> example.com). Required when domain\_name is the zone apex. | `string` | `""` | no |
| logging\_bucket | Optional S3 bucket for CloudFront access logs (name only, no s3://). Leave empty to disable logging. | `string` | `""` | no |
| name | Prefix for resource names, like the CloudFormation stack name. Must be unique in the account (up to 50 characters). | `string` | `"ld-cloudfront-proxy"` | no |
| observability\_routes | Routes for the LaunchDarkly observability and session replay browser plugins (/v1/* and /observability). No cookies are forwarded. | `bool` | `true` | no |
| price\_class | CloudFront price class. | `string` | `"PriceClass_100"` | no |
| server\_side\_routes | Routes for server-side SDKs: polling (sdk.launchdarkly.com), streaming (stream.launchdarkly.com) and events (events.launchdarkly.com). Never cached; the SDK key in the Authorization header is forwarded. | `bool` | `false` | no |
| stream\_read\_timeout | Origin response timeout, in seconds, for the streaming origins (clientstream. and stream.launchdarkly.com). CloudFront closes a stream that is silent for longer, so it must exceed LaunchDarkly's heartbeat interval. 120 is the most CloudFront allows without a quota increase; raise it only after AWS raises your account's origin response timeout quota. | `number` | `120` | no |
| tags | Tags for the distribution and certificate. To tag everything that supports tags, use the provider's default\_tags instead (see examples/basic). | `map(string)` | `{}` | no |

##### Outputs

| Name | Description |
| ---- | ----------- |
| certificate\_arn | ACM certificate ARN (custom domain only): the one created, or certificate\_arn |
| distribution\_domain\_name | CloudFront domain name |
| distribution\_id | CloudFront distribution ID |
| dns\_record | With certificate\_arn: the DNS record to create at your DNS provider, a CNAME from domain\_name to the distribution. Null otherwise. |
| hosted\_zone\_id | Route 53 hosted zone ID used (custom domain without certificate\_arn only) |
| proxy\_url | URL to use in your LaunchDarkly SDK configuration |
<!-- END_TF_DOCS -->

#### Testing the Terraform module

The offline tests check the routing (route groups and order, the streaming timeouts, which routes cache and what each forwards, the `X-LaunchDarkly-*` headers, no cookies on any route, the observability routes and CORS, certificate and DNS settings, including your own certificate) and the input checks against a mocked AWS provider, so they need no credentials:

```bash
cd infrastructure/templates/terraform
terraform init
terraform test
```

Pull requests also run these linters, which you can run locally from the same directory. CI pins tflint v0.66.0, Trivy v0.77.0 and terraform-docs v0.25.1:

```bash
tflint --init && tflint --recursive   # includes tflint-ruleset-aws, see .tflint.hcl
trivy config --exit-code 1 .          # suppressions are inline in main.tf, each with its reason
terraform-docs .                      # regenerates the tables above; commit any change to README.md
```

From the repository root, the CloudFormation checks. CI pins cfn-lint 1.64.0:

```bash
cfn-lint                                     # settings and ignored checks are in .cfnlintrc
python3 .github/scripts/check-template-sync.py   # needs PyYAML and `terraform init` in the module
```

The CloudFormation template and the Terraform module are kept in sync by hand. `check-template-sync.py` compares their origins, timeouts, cache behaviors, default behavior, forwarded headers and input defaults, and fails if they differ.

The integration test deploys the proxy to a real AWS account with every route group on and checks each route: client-side flags, events and streams (including the RDN's `/sdk/poll/eval` and `/sdk/stream/eval`), server-side polling (`/sdk/latest-all` and FDv2 `/sdk/poll`), events (`/bulk`) and streams (`/all` and FDv2 `/sdk/stream`), that server-side responses are never served from cache or without the SDK key, and `/v1/traces` and `/observability`. It holds a client-side and a server-side stream open for 5 minutes, past CloudFront's 120 second read timeout. Then it redeploys with server-side routes only, checks again, and destroys everything, even when a check fails.

It needs AWS credentials, a client-side ID and server-side SDK key for one LaunchDarkly environment, Python 3, a Terraform version that allows `variable` blocks in test files (tested on 1.14.3, 1.16.6 and 1.17.3), and takes about 25 minutes. Without `domain_name` it uses the CloudFront domain; with it, the account needs a public Route 53 hosted zone for the domain. Pass the SDK key in the environment, not on the command line:

```bash
terraform init -test-directory=tests/integration
TF_VAR_sdk_key=<SDK key> terraform test -test-directory=tests/integration \
  -var client_side_id=<client-side ID> \
  -var run_id=<unique ID> \
  [-var domain_name=proxy-test.my-company-domain.com] \
  [-var results_file=$PWD/streams.jsonl]   # each stream's duration, heartbeats and longest silence
```

To deploy from GitHub Actions in your own fork instead, see [Option 4](#option-4-deploy-from-github-actions-in-your-fork). Every resource that supports tags gets a `run-id` tag, so you can confirm nothing is left behind with `aws resourcegroupstaggingapi get-resources --tag-filters Key=run-id,Values=<unique ID>`. Route 53 records and CloudFront policies can't be tagged, so check those by name.

### Option 4: Deploy from GitHub Actions in your fork

Fork this repository, and the **Deploy or destroy proxy** workflow (`.github/workflows/deploy.yml`) deploys or destroys the proxy in your AWS account with Terraform or CloudFormation. In your fork, anyone with write access can run it. In `launchdarkly-labs/cloudfront-reverse-proxy` itself, only repository admins can.

The workflow signs in to AWS with GitHub's OpenID Connect (OIDC) tokens, so no AWS keys are stored in GitHub. Each run gets credentials that expire after an hour, and only if the role's trust policy accepts the run. The policies in `.github/iam` limit the role to the proxy's own resources:

| File | Attach it when | What it allows |
|---|---|---|
| `deploy-trust-policy.json` | Always, as the trust policy | Runs from the `deploy` environment, on `main`, in your fork (checked by repository and owner ID, which can't be reused after a rename) |
| `deploy-permissions-policy.json` | Always | The CloudFront distribution, cache policies and function; certificates for the proxy domain only; DNS changes only to the proxy's record and its certificate validation record, in one hosted zone |
| `deploy-terraform-state-policy.json` | You deploy with Terraform | The proxy's state and lock files in the state bucket |
| `deploy-cloudformation-policy.json` | You deploy with CloudFormation | The proxy's stack, and its hosted zone lookup function and role. The role can only be created with the boundary below attached, and the deploy role can't remove or change the boundary. |
| `hosted-zone-lookup-boundary-policy.json` | You deploy with CloudFormation, as a managed policy named `LDProxyHostedZoneLookupBoundary` | The most the lookup role can do: read hosted zones and certificates, delete the proxy domain's certificate validation record, and write its own logs. If you created this policy from an earlier version, update it, or the function can't write logs and the validation record is left behind when the stack is deleted. |

In every file, replace `ACCOUNT_ID`, `HOSTED_ZONE_ID`, `PROXY_NAME`, `PROXY_DOMAIN`, `TF_STATE_BUCKET`, `OWNER/REPO`, `REPOSITORY_ID` and `REPOSITORY_OWNER_ID`. Get the two IDs with `gh api repos/OWNER/REPO --jq '.id, .owner.id'`.

1. If the account doesn't have an IAM OIDC identity provider for `token.actions.githubusercontent.com` yet, [create one](https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_providers_create_oidc.html) with the audience `sts.amazonaws.com`.
2. To deploy with Terraform, create a state bucket that blocks public access, keeps old versions of the state, and refuses unencrypted connections:

   ```bash
   aws s3api create-bucket --bucket "$TF_STATE_BUCKET" --region us-east-1
   aws s3api put-public-access-block --bucket "$TF_STATE_BUCKET" --public-access-block-configuration \
     BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
   aws s3api put-bucket-versioning --bucket "$TF_STATE_BUCKET" --versioning-configuration Status=Enabled
   aws s3api put-bucket-policy --bucket "$TF_STATE_BUCKET" --policy "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"s3:*\",\"Resource\":[\"arn:aws:s3:::${TF_STATE_BUCKET}\",\"arn:aws:s3:::${TF_STATE_BUCKET}/*\"],\"Condition\":{\"Bool\":{\"aws:SecureTransport\":\"false\"}}}]}"
   ```

3. To deploy with CloudFormation, create the boundary policy:

   ```bash
   aws iam create-policy --policy-name LDProxyHostedZoneLookupBoundary \
     --policy-document file://.github/iam/hosted-zone-lookup-boundary-policy.json
   ```

4. Create the role, and attach the policies for the tools you use:

   ```bash
   aws iam create-role --role-name GitHubActions-LDProxyDeploy \
     --assume-role-policy-document file://.github/iam/deploy-trust-policy.json
   aws iam put-role-policy --role-name GitHubActions-LDProxyDeploy --policy-name deploy \
     --policy-document file://.github/iam/deploy-permissions-policy.json
   aws iam put-role-policy --role-name GitHubActions-LDProxyDeploy --policy-name terraform-state \
     --policy-document file://.github/iam/deploy-terraform-state-policy.json
   aws iam put-role-policy --role-name GitHubActions-LDProxyDeploy --policy-name cloudformation \
     --policy-document file://.github/iam/deploy-cloudformation-policy.json
   ```

5. In your fork, go to **Settings** > **Environments** and create an environment named `deploy`:
   - Under **Deployment branches and tags**, choose **Selected branches and tags** and add only `main`. The trust policy also requires `main`, so a workflow edited on another branch gets neither the secrets nor AWS credentials.
   - Under **Required reviewers**, add the people who must approve each run before it gets credentials.
   - Add these secrets and variables:

   | Name | Kind | Value |
   |---|---|---|
   | `AWS_DEPLOY_ROLE_ARN` | Secret | The role from step 4 |
   | `PROXY_DOMAIN_NAME` | Secret, optional | Custom domain in the hosted zone, such as `flags.my-company-domain.com`, matching `PROXY_DOMAIN` in the policies. Leave it unset to use the CloudFront domain. It's a secret so GitHub masks it in the logs. |
   | `PROXY_NAME` | Variable, optional | Stack name and resource name prefix, matching `PROXY_NAME` in the policies. Defaults to `ld-cloudfront-proxy`. |
   | `TF_STATE_BUCKET` | Variable, Terraform only | The bucket from step 2. The state is stored at `<PROXY_NAME>/terraform.tfstate`. |

6. Protect `main` with a branch ruleset that requires an approved pull request, so a workflow change has to be reviewed before it can deploy.
7. Go to **Actions** > **Deploy or destroy proxy** > **Run workflow**, and choose `terraform` or `cloudformation` and `deploy`. The proxy URL is printed in the log of the deploy step.

To remove the proxy, run the workflow with the same tool, choose `destroy`, and type the proxy name in `confirm_destroy`. Use one tool per domain, because Terraform and CloudFormation don't know about each other's resources.

## SDK Configuration

Once deployed, configure your LaunchDarkly SDKs to use your CloudFront proxy by specifying the options with the reverse proxy URL.

Set all three URLs. If you leave one out, the SDK sends that traffic straight to LaunchDarkly. The [setup page](https://launchdarkly-labs.github.io/cloudfront-reverse-proxy/) fills these examples in with your domain.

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

The proxy needs no changes for this. `usePost` replaces `useReport`, which CloudFront can't support.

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

NOTE: You may need to restart your application.

### Server-side SDKs

Deploy with server-side routes on (`EnableServerSideRoutes=true`, Terraform: `server_side_routes = true`), then set all three service endpoints to the proxy URL. The proxy sends each request to the LaunchDarkly host the SDK would have used by default, so the same URL works for all three:

| Endpoint | Set to | LaunchDarkly default | Paths the proxy routes |
|---|---|---|---|
| Polling (base) URI | `https://flags.my-company-domain.com` | `https://sdk.launchdarkly.com` | `/sdk/latest-all`, `/sdk/latest-flags*`, `/sdk/latest-segments*`, `/sdk/poll` (FDv2), `/sdk/flags*`, `/sdk/segments*` (PHP) |
| Streaming URI | `https://flags.my-company-domain.com` | `https://stream.launchdarkly.com` | `/all`, `/flags`, `/sdk/stream` (FDv2) |
| Events URI | `https://flags.my-company-domain.com` | `https://events.launchdarkly.com` | `/bulk`, `/diagnostic` |

For example, in the Node.js server-side SDK:

```javascript
const client = LaunchDarkly.init(sdkKey, {
  baseUri: 'https://flags.my-company-domain.com',
  streamUri: 'https://flags.my-company-domain.com',
  eventsUri: 'https://flags.my-company-domain.com',
});
```

And in Go, `ldcomponents.RelayProxyEndpoints("https://flags.my-company-domain.com")` sets all three, or `ServiceEndpoints: interfaces.ServiceEndpoints{Streaming: ..., Polling: ..., Events: ...}`. Other SDKs: [service endpoint configuration](https://launchdarkly.com/docs/sdk/features/service-endpoint-configuration).

Server-side SDKs send the SDK key in the `Authorization` header. The server-side routes forward it, with every other request header except `Host` and no cookies, and never cache: a response is never stored under an SDK key or served to another request. They don't compress or add CORS headers either.

The SDK key is a secret. Anyone who has it can use the proxy as they could use LaunchDarkly directly; the proxy adds no access control of its own. Put a WAF or an IP allow list in front of the distribution if it should only be reachable from your servers.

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

## What Gets Deployed

### Infrastructure Resources
- **CloudFront Distribution** with 400+ global edge locations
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

### LaunchDarkly Origins
- **`sdk.launchdarkly.com`** - Server-side polling (server-side routes only)
- **`stream.launchdarkly.com`** - Server-side streaming (server-side routes only)
- **`clientsdk.launchdarkly.com`** - Flag polling, with or without the Runtime Delivery Network (RDN), and goals
- **`clientstream.launchdarkly.com`** - Real-time streaming, SSE endpoints  
- **`events.launchdarkly.com`** - Event tracking and analytics, client-side (`/events/*`) and server-side (`/bulk`, `/diagnostic`)
- **`otel.observability.app.launchdarkly.com`** - Observability traces, metrics and logs (`/v1/*`)
- **`pub.observability.app.launchdarkly.com`** - Observability sessions and session replay (`/observability`), through a CloudFront Function that removes the `/observability` prefix

The observability routes don't cache, forward every request header except `Host` but no cookies, and pass through LaunchDarkly's own CORS headers. Every LaunchDarkly route forwards the `X-LaunchDarkly-*` headers the SDKs send (user agent, event schema, payload ID, wrapper, tags and instance ID). No route forwards cookies.

## Cleanup

### Automated Cleanup (Recommended)
```bash
aws cloudformation deploy \
  --template-file infrastructure/templates/cloudformation/remove-cloudfront.yaml \
  --stack-name cleanup-ld-cloudfront \
  --capabilities CAPABILITY_NAMED_IAM \
  --parameter-overrides \
    StackNameToDelete=ld-cloudfront-proxy \
  --region us-east-1
```

Cleanup deletes only the proxy's own CloudFormation stack, so only what that stack created is removed: the distribution, its policies and function, the certificate, the `A` record, and the hosted zone lookup with its logs. It stops without deleting anything if the stack isn't a LaunchDarkly proxy.

The certificate's validation `CNAME` record is removed too, if the stack created it and no other certificate in your account needs it. Otherwise it stays in Route 53, and the cleanup stack's `CleanupStatus` output names it. Stacks first deployed before 1.2.0 always leave it, and also the log group `/aws/lambda/<stack name>-hosted-zone-lookup`, if they used a custom domain.

Keep the cleanup stack until the proxy stack is gone, then delete it.

To see what a CloudFormation deployment created, look at the stack's **Resources** tab. Every resource that supports tags is also tagged `created-by: launchdarkly-cloudfront-proxy`. Route 53 records and CloudFront policies can't be tagged, so the stack tracks those itself.

**Deletion time:** ~15-20 minutes (CloudFront global propagation)

## Monitoring & Troubleshooting

### Check Stack Status
```bash
aws cloudformation describe-stack-events --stack-name ld-cloudfront-proxy --output table
```

### Verify AWS Configuration
```bash
# Check current region
aws configure get region

# List AWS profiles  
aws configure list-profiles

# Test connectivity
aws cloudformation list-stacks --stack-status-filter CREATE_COMPLETE UPDATE_COMPLETE --output table
```

### Test for Streaming Connection Drops

If streaming connections are closed early, browser dev tools show the `eventsource` request ending in `(failed) net::ERR_HTTP2_PROTOCOL_ERROR`, and the SDK logs a stream error and reconnects. `tests/stream-drop` checks for this: it runs the LaunchDarkly React SDK in headless Chromium against your proxy, holds the stream open, and fails if the connection is ever closed and reopened. A second stream records each heartbeat, so a drop can be compared with the time since the last data.

```bash
cd tests/stream-drop
npm install
npx playwright install chromium
PROXY_URL=https://flags.my-company-domain.com CLIENT_SIDE_ID=your-client-side-id DURATION_SECONDS=480 npm test
```

The test exits `0` on pass and `1` on fail. Changing a flag during the run is optional; each update is logged.

### Performance Testing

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

Flag polling shows as `RefreshHit` rather than `Hit`: LaunchDarkly sends `Cache-Control: max-age=0` with an ETag, so CloudFront checks with LaunchDarkly on every request instead of serving a stored copy. This keeps flag values current.

## SDK Compatibility

| SDK Type | Supported | Notes |
|----------|-----------|--------|
| **Client-side JavaScript SDKs** | ✅ Yes | JavaScript, React (browser). Don't turn on `useReport`: CloudFront doesn't accept the `REPORT` method. Use [`usePost`](#react-sdk-react-applications) with the RDN instead |
| **Server-side SDKs** | ✅ Yes, opt-in | Go, Java, .NET, Python, Node.js (server-side), Ruby, PHP and the others. Turn on the server-side routes; see [Server-side SDKs](#server-side-sdks) |
| **Mobile SDKs** | ❌ No | iOS, Android, Flutter and React Native use `/meval`, `/msdk` and `mobile.launchdarkly.com`, which the proxy doesn't route |
| **Event Tracking** | ✅ Yes | From client-side JavaScript and server-side SDKs |


## Multi-Project Usage

Different LaunchDarkly projects within the same organization can use different configurations:

- **Project A**: Uses CloudFront proxy (this reverse proxy setup)
- **Project B**: Connects directly to LaunchDarkly
- **Project C**: Uses a different proxy or region

Each project configures its SDK independently using different SDK keys and base URLs.

## GitHub Actions Workflows

| Workflow | Runs | What it does |
|---|---|---|
| **Terraform checks** (`terraform.yml`) | On pull requests | Offline checks for the AWS, Google Cloud and Azure modules: Terraform fmt, validate, tests, tflint, Trivy and the docs tables; cfn-lint; and that every template and module routes the same way. No cloud access. |
| **Setup page** (`pages.yml`) | On pull requests and merges to `main` that change the page or the templates | Tests the [setup page](https://launchdarkly-labs.github.io/cloudfront-reverse-proxy/) in `site/`, and publishes it to GitHub Pages from `main` |
| **Deploy CloudFormation Template to S3** (`deploy-template-to-s3-bucket.yml`) | When the templates change on `main`, or by hand | Uploads the templates behind the one-click deploy buttons |
| **Deploy or destroy proxy** (`deploy.yml`) | By hand | Deploys or destroys the proxy in your AWS account. See [Option 4](#option-4-deploy-from-github-actions-in-your-fork). |
| **Terraform integration test** (`terraform-integration.yml`) | By hand, before merging changes to the proxy | Deploys the Terraform module to AWS, checks every route, and destroys it. See [CONTRIBUTING.md](CONTRIBUTING.md#terraform-integration-test-in-github-actions). |
| **Release** (`release.yml`) | By hand, with the version to release | Tags `main` and publishes a GitHub release. See [CONTRIBUTING.md](CONTRIBUTING.md#releasing). |

The workflows that use AWS sign in with GitHub OIDC, so no AWS keys are stored in GitHub. In `launchdarkly-labs/cloudfront-reverse-proxy`, only repository admins can run them by hand. Forks don't have this restriction.

## One-Click Cleanup

Remove your CloudFront proxy deployment and the resources it created. Nothing else in your account is changed. See [Cleanup](#cleanup) for what is removed.

### Cleanup Options

| Region | Launch Cleanup Stack | Console Link |
|--------|---------------------|--------------|
| **US East (N. Virginia)** | [![Launch Stack](https://s3.amazonaws.com/cloudformation-examples/cloudformation-launch-stack.png)](https://console.aws.amazon.com/cloudformation/home?region=us-east-1#/stacks/create/review?templateURL=https://ld-cloudfront-proxy-templates-09-25-25.s3.amazonaws.com/remove-cloudfront.yaml&stackName=cleanup-ld-cloudfront&param_StackNameToDelete=ld-cloudfront-proxy) | [Text Link](https://console.aws.amazon.com/cloudformation/home?region=us-east-1#/stacks/create/review?templateURL=https://ld-cloudfront-proxy-templates-09-25-25.s3.amazonaws.com/remove-cloudfront.yaml&stackName=cleanup-ld-cloudfront&param_StackNameToDelete=ld-cloudfront-proxy) |
| **US East (Ohio)** | [![Launch Stack](https://s3.amazonaws.com/cloudformation-examples/cloudformation-launch-stack.png)](https://console.aws.amazon.com/cloudformation/home?region=us-east-2#/stacks/create/review?templateURL=https://ld-cloudfront-proxy-templates-09-25-25.s3.amazonaws.com/remove-cloudfront.yaml&stackName=cleanup-ld-cloudfront&param_StackNameToDelete=ld-cloudfront-proxy) | [Text Link](https://console.aws.amazon.com/cloudformation/home?region=us-east-2#/stacks/create/review?templateURL=https://ld-cloudfront-proxy-templates-09-25-25.s3.amazonaws.com/remove-cloudfront.yaml&stackName=cleanup-ld-cloudfront&param_StackNameToDelete=ld-cloudfront-proxy) |
| **US West (Oregon)** | [![Launch Stack](https://s3.amazonaws.com/cloudformation-examples/cloudformation-launch-stack.png)](https://console.aws.amazon.com/cloudformation/home?region=us-west-2#/stacks/create/review?templateURL=https://ld-cloudfront-proxy-templates-09-25-25.s3.amazonaws.com/remove-cloudfront.yaml&stackName=cleanup-ld-cloudfront&param_StackNameToDelete=ld-cloudfront-proxy) | [Text Link](https://console.aws.amazon.com/cloudformation/home?region=us-west-2#/stacks/create/review?templateURL=https://ld-cloudfront-proxy-templates-09-25-25.s3.amazonaws.com/remove-cloudfront.yaml&stackName=cleanup-ld-cloudfront&param_StackNameToDelete=ld-cloudfront-proxy) |
| **EU West (Ireland)** | [![Launch Stack](https://s3.amazonaws.com/cloudformation-examples/cloudformation-launch-stack.png)](https://console.aws.amazon.com/cloudformation/home?region=eu-west-1#/stacks/create/review?templateURL=https://ld-cloudfront-proxy-templates-09-25-25.s3.amazonaws.com/remove-cloudfront.yaml&stackName=cleanup-ld-cloudfront&param_StackNameToDelete=ld-cloudfront-proxy) | [Text Link](https://console.aws.amazon.com/cloudformation/home?region=eu-west-1#/stacks/create/review?templateURL=https://ld-cloudfront-proxy-templates-09-25-25.s3.amazonaws.com/remove-cloudfront.yaml&stackName=cleanup-ld-cloudfront&param_StackNameToDelete=ld-cloudfront-proxy) |

### Required Parameters

Before clicking cleanup, you'll need to provide:

- **StackNameToDelete**: Name of your CloudFront stack (default: `ld-cloudfront-proxy`)

> **⚠️ Warning:** This will permanently delete your CloudFront proxy and the resources it created. Make sure you're ready before proceeding!

## License

This project is licensed under the Apache License 2.0 - see the [LICENSE](LICENSE) file for details.

