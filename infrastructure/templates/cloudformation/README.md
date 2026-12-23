# LaunchDarkly reverse proxy for AWS, with CloudFormation

A CloudFormation template that serves LaunchDarkly SDK traffic from your own domain, or from a CloudFront domain, through Amazon CloudFront. The [Terraform module](../terraform/README.md) creates the same proxy.

The [setup page](https://launchdarkly-labs.github.io/cloudfront-reverse-proxy/) fills in the console link and the commands below with your details.

## Before you start

You need an AWS account, and permission to create CloudFront, IAM, Lambda, ACM, Route 53 and CloudWatch Logs resources in it.

To use your own domain, you also need one of these:

- [A public Route 53 hosted zone](../../../docs/cloudfront.md#custom-domain-in-route-53) for it in the same account. The stack then creates the certificate and DNS record.
- [Your own certificate](../../../docs/cloudfront.md#dns-outside-route-53-bring-your-own-certificate), if your DNS is anywhere else.

For the AWS CLI, check that you're signed in with `aws sts get-caller-identity`. If your SSO session has expired, run `aws sso login --profile <profile>`.

## Deploy

Deploy in `us-east-1`. CloudFront is global whichever region the stack is in, and it only accepts certificates from `us-east-1`. Deployment takes about 15 to 20 minutes.

### From the AWS console

[![Launch Stack](https://s3.amazonaws.com/cloudformation-examples/cloudformation-launch-stack.png)](https://console.aws.amazon.com/cloudformation/home?region=us-east-1#/stacks/create/review?templateURL=https://ld-cloudfront-proxy-templates-09-25-25.s3.amazonaws.com/cloudfront.yaml&stackName=ld-cloudfront-proxy&param_UseCustomDomain=false&param_PriceClass=PriceClass_100&param_EnableLogging=false)

This opens the stack with the default settings, which use a CloudFront domain. For your own domain, set `UseCustomDomain` to `true` and fill in `DomainName` before you create it.

The template is at `https://ld-cloudfront-proxy-templates-09-25-25.s3.amazonaws.com/cloudfront.yaml`. It's updated whenever the template changes on `main`. For a fixed version, download `cloudfront.yaml` from a [release](https://github.com/launchdarkly-labs/cloudfront-reverse-proxy/releases).

### From the AWS CLI

Run these from the root of this repository. With your own domain:

```bash
aws cloudformation deploy \
  --template-file infrastructure/templates/cloudformation/cloudfront.yaml \
  --stack-name ld-cloudfront-proxy \
  --parameter-overrides \
    UseCustomDomain=true \
    DomainName=flags.my-company-domain.com \
  --capabilities CAPABILITY_IAM \
  --region us-east-1
```

With a CloudFront domain, leave out `--parameter-overrides` and the two lines below it.

### Get the proxy URL

```bash
aws cloudformation describe-stacks \
  --stack-name ld-cloudfront-proxy \
  --query "Stacks[0].Outputs[?OutputKey=='ProxyURL'].OutputValue" \
  --output text \
  --region us-east-1
```

It's your domain, or one like `https://d111111abcdef8.cloudfront.net`. Use it in your [SDK configuration](../../../README.md#sdk-configuration).

## Settings

| Parameter | Default | Options | Description |
|-----------|---------|---------|-------------|
| `UseCustomDomain` | `false` | `true`/`false` | Use your own domain instead of CloudFront default |
| `DomainName` | `""` | Your domain | Required if UseCustomDomain=true (e.g., `flags.my-company.com`) - will auto-create certificate and DNS records |
| `HostedZoneName` | `""` | Your hosted zone | Optional public Route 53 hosted zone for `DomainName` (e.g., `my-company.com`). Leave empty to use the closest match in the account |
| `PriceClass` | `PriceClass_100` | `PriceClass_100`/`200`/`All` | Which CloudFront locations serve your traffic. See [Price Class Options](../../../docs/cloudfront.md#price-class-options) |
| `EnableLogging` | `false` | `true`/`false` | Enable CloudFront access logging |
| `LoggingBucket` | `""` | S3 bucket name | Required if EnableLogging=true |
| `CertificateArn` | `""` | ACM certificate ARN in `us-east-1` | Bring your own certificate, for DNS outside Route 53. Needs `UseCustomDomain=true` and `DomainName`. No certificate, hosted zone lookup or DNS record is created: create a CNAME from `DomainName` to the `DistributionDomainName` output yourself. See [DNS outside Route 53](../../../docs/cloudfront.md#dns-outside-route-53-bring-your-own-certificate). |
| `EnableClientSideRoutes` | `true` | `true`/`false` | Routes for client-side JavaScript SDKs |
| `EnableServerSideRoutes` | `false` | `true`/`false` | Routes for server-side SDKs. Leave this off and use the [Relay Proxy](https://launchdarkly.com/docs/sdk/relay-proxy) instead |
| `EnableObservabilityRoutes` | `true` | `true`/`false` | Routes for the observability and session replay plugins |
| `StreamReadTimeout` | `120` | seconds | Origin response timeout for the streaming origins. Above 120 needs an AWS quota increase |
| `PermissionsBoundaryArn` | `""` | Managed policy ARN | Optional permissions boundary for the hosted zone lookup role. The **Deploy or destroy proxy** workflow sets it (see [Deploy from GitHub Actions](../../../docs/deploy-from-github-actions.md)). |

At least one of `EnableClientSideRoutes` and `EnableServerSideRoutes` must be `true`.

[About the CloudFront proxy](../../../docs/cloudfront.md) covers price classes, the streaming timeout, and everything the stack creates.

## Remove it

Point your SDKs away from the proxy first. Then run the cleanup stack, in the same region as the proxy stack:

[![Launch Stack](https://s3.amazonaws.com/cloudformation-examples/cloudformation-launch-stack.png)](https://console.aws.amazon.com/cloudformation/home?region=us-east-1#/stacks/create/review?templateURL=https://ld-cloudfront-proxy-templates-09-25-25.s3.amazonaws.com/remove-cloudfront.yaml&stackName=cleanup-ld-cloudfront&param_StackNameToDelete=ld-cloudfront-proxy)

Set `StackNameToDelete` to your proxy's stack name. If the proxy stack isn't in `us-east-1`, switch the console to its region first. Or use the AWS CLI:

```bash
aws cloudformation deploy \
  --template-file infrastructure/templates/cloudformation/remove-cloudfront.yaml \
  --stack-name cleanup-ld-cloudfront \
  --parameter-overrides StackNameToDelete=ld-cloudfront-proxy \
  --capabilities CAPABILITY_NAMED_IAM \
  --region us-east-1
```

This permanently deletes the proxy, and takes about 15 to 20 minutes.

Cleanup deletes only the proxy's own CloudFormation stack, so only what that stack created is removed: the distribution, its policies and function, the certificate, the `A` record, and the hosted zone lookup with its logs. It stops without deleting anything if the stack isn't a LaunchDarkly proxy.

The certificate's validation `CNAME` record is removed too, if the stack created it and no other certificate in your account needs it. Otherwise it stays in Route 53, and the cleanup stack's `CleanupStatus` output names it. Stacks first deployed before 1.2.0 always leave it, and also the log group `/aws/lambda/<stack name>-hosted-zone-lookup`, if they used a custom domain.

Keep the cleanup stack until the proxy stack is gone, then delete it.

To see what a CloudFormation deployment created, look at the stack's **Resources** tab. Every resource that supports tags is also tagged `created-by: launchdarkly-cloudfront-proxy`. Route 53 records and CloudFront policies can't be tagged, so the stack tracks those itself.

## Troubleshoot

If the stack fails or seems stuck, look at its events:

```bash
aws cloudformation describe-stack-events --stack-name ld-cloudfront-proxy --region us-east-1 --output table
```

If it waits on the certificate for more than a few minutes, Route 53 probably isn't authoritative for your domain. See [Custom domain in Route 53](../../../docs/cloudfront.md#custom-domain-in-route-53).

If streams drop, see [Streaming connection timeout](../../../docs/cloudfront.md#streaming-connection-timeout).
