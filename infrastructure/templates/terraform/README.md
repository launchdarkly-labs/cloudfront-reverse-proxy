# LaunchDarkly reverse proxy for AWS, with Terraform

A Terraform module that serves LaunchDarkly SDK traffic from your own domain, or from a CloudFront domain, through Amazon CloudFront. It creates the same proxy as the [CloudFormation template](../cloudformation/README.md), without the Lambda function: it looks up the Route 53 hosted zone directly.

The [setup page](https://launchdarkly-labs.github.io/cloudfront-reverse-proxy/) writes a `main.tf` with your details.

## Before you start

You need Terraform 1.7 or later, and AWS credentials that can create CloudFront, ACM and Route 53 resources.

To use your own domain, you also need one of these:

- [A public Route 53 hosted zone](../../../docs/cloudfront.md#custom-domain-in-route-53) for it in the same account. The module then creates the certificate and DNS record.
- [Your own certificate](../../../docs/cloudfront.md#dns-outside-route-53-bring-your-own-certificate), if your DNS is anywhere else.

## Deploy

```bash
cd infrastructure/templates/terraform/examples/basic
terraform init
terraform apply -var name=ld-cloudfront-proxy -var domain_name=flags.my-company-domain.com
terraform output proxy_url
```

Leave out `domain_name` to use a CloudFront domain. Deployment takes about 15 to 20 minutes. Use the `proxy_url` output in your [SDK configuration](../../../README.md#sdk-configuration).

If the certificate's validation record already exists, for example because another certificate covers the same domain, `terraform apply` stops with an error instead of taking it over. Set `create_validation_record = false` to use the existing record and leave it alone.

To run it from GitHub Actions, see [Deploy from GitHub Actions](../../../docs/deploy-from-github-actions.md).

### Call the module from your own configuration

Copy `examples/basic`: it sets `source`, the provider, and a commented-out S3 backend. The module has no provider block of its own, so it uses your credentials and works with `count`, `for_each` and `depends_on`. Its AWS provider must be in `us-east-1`, the only region CloudFront accepts certificates from; the module stops with an error before creating a certificate anywhere else. Keep the state in a shared, locked backend such as S3 with `use_lockfile = true` rather than on one machine.

If `domain_name` is the zone apex (for example `example.com`), set `hosted_zone_name` to the same name; there is no parent zone to default to. If your DNS isn't in Route 53 in the same account, set `certificate_arn` too and create the CNAME yourself; see [DNS outside Route 53](../../../docs/cloudfront.md#dns-outside-route-53-bring-your-own-certificate).

### Choose the routes

`client_side_routes` and `observability_routes` are on by default. If you don't use the observability or session replay plugins, you can set `observability_routes = false`.

Leave `server_side_routes` off. A reverse proxy doesn't help server-side SDKs; use the [Relay Proxy](https://launchdarkly.com/docs/sdk/relay-proxy) instead.

## Change or upgrade it

Upgrading from 1.1.0 keeps your proxy: the policies and function that now have a `count` are moved in state, not replaced. The observability routes switch from the managed `Managed-AllViewerExceptHostHeader` policy to a new `<name>-LDAllHeadersNoCookies` policy, which is the same without cookies.

Changing `domain_name` on a running proxy creates and validates the new certificate first, switches the distribution to it, creates the new DNS record, and only then removes the old record and certificate. The proxy is unreachable for about 3 minutes while CloudFront deploys the switch: the old name stops working when the deployment starts, and the new one works when it finishes. Resolvers that looked up the new name before it existed can keep the failed lookup cached for the zone's negative TTL (15 minutes in a default Route 53 zone). To change domains without downtime, deploy a second proxy with a different `name` and move your SDKs to it.

## Remove it

Point your SDKs away from the proxy, then run `terraform destroy` with the same variables. It deletes only what the module created.

If another certificate has come to rely on the module's validation record, keep the record: before destroying, run `terraform state rm` on `aws_route53_record.certificate_validation`, so Terraform forgets it instead of deleting it, and set `create_validation_record = false`.

## Settings

The Terraform and provider versions below are the ones the tests pass on: Terraform 1.7.0 and 1.17.3, and the AWS provider 5.11.0, 5.100.0 and 6.75.0. The AWS provider before 5.11 can't create the `cloudfront-js-2.0` function.

[About the CloudFront proxy](../../../docs/cloudfront.md) covers price classes, the streaming timeout, and everything the module creates.

<!-- BEGIN_TF_DOCS -->
### Requirements

| Name | Version |
| ---- | ------- |
| terraform | >= 1.7 |
| aws | >= 5.11, < 7.0 |

### Inputs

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

### Outputs

| Name | Description |
| ---- | ----------- |
| certificate\_arn | ACM certificate ARN (custom domain only): the one created, or certificate\_arn |
| distribution\_domain\_name | CloudFront domain name |
| distribution\_id | CloudFront distribution ID |
| dns\_record | With certificate\_arn: the DNS record to create at your DNS provider, a CNAME from domain\_name to the distribution. Null otherwise. |
| hosted\_zone\_id | Route 53 hosted zone ID used (custom domain without certificate\_arn only) |
| proxy\_url | URL to use in your LaunchDarkly SDK configuration |
<!-- END_TF_DOCS -->

## Test the module

### Offline tests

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

### Integration test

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

Every resource that supports tags gets a `run-id` tag, so you can confirm nothing is left behind with `aws resourcegroupstaggingapi get-resources --tag-filters Key=run-id,Values=<unique ID>`. Route 53 records and CloudFront policies can't be tagged, so check those by name.
