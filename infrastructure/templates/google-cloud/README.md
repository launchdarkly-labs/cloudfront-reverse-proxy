# LaunchDarkly reverse proxy for Google Cloud (preview)

> **Preview:** this module hasn't been deployed to Google Cloud yet. Its settings pass unit tests, and its routes work in Envoy, the proxy Google's load balancer is built on, against the real LaunchDarkly. [Check it](#check-it) before you send production traffic through it, and please [report what you find](https://github.com/launchdarkly-labs/cloudfront-reverse-proxy/issues).

A Terraform module that serves LaunchDarkly SDK traffic from your own domain, through a global external Application Load Balancer. It has the same routes as the [CloudFront proxy](../../../README.md).

## Before you start

You need:

- A domain for the proxy, such as `flags.example.com`, and access to its DNS
- A Google Cloud project with billing on
- The **Compute Load Balancer Admin** and **Certificate Manager Owner** roles in that project. They cover every load balancer and certificate in it, so a project used only for the proxy is safest.
- These APIs turned on:

```bash
gcloud services enable compute.googleapis.com certificatemanager.googleapis.com --project <project>
```

If your domain has a CAA record, it must allow `pki.goog`.

## Deploy

```bash
cd infrastructure/templates/google-cloud/examples/basic
terraform init
terraform apply -var project_id=<project> -var domain_name=flags.example.com
terraform output dns_records
```

1. Create the `CNAME` record from `dns_records`, and keep it. Google uses it to issue and renew the certificate.
2. Wait until the certificate's state is `ACTIVE`: `gcloud certificate-manager certificates describe ld-proxy --project <project>`.
3. Create the `A` record.
4. Use the `proxy_url` output in your [SDK configuration](../../../README.md#sdk-configuration).

The module never creates or changes DNS records.

## Check it

Use a client-side ID, which isn't secret:

```bash
CONTEXT=$(printf '{"kind":"user","key":"proxy-check"}' | base64 | tr '+/' '-_' | tr -d '=\n')

# Flags: prints your flags as JSON
curl "https://flags.example.com/sdk/evalx/<client-side ID>/contexts/$CONTEXT"

# Streaming: the first event must appear at once, and the stream must stay open for longer than 30 seconds.
# Change a flag while it runs. The change should appear within seconds.
curl -N "https://flags.example.com/eval/<client-side ID>/$CONTEXT"
```

## Know the limits

- **Streams end after 24 hours at most.** Google Cloud limits a stream's total length, not the silence in it. SDKs reconnect on their own.
- **`useReport` isn't supported.** Google doesn't document the `REPORT` method, and we haven't tested it. Use [`usePost`](../../../README.md#react-sdk-react-applications) with the RDN instead.
- **Mobile SDKs aren't supported,** as with the CloudFront proxy.
- **HTTPS only.** Port 80 is closed.
- **Request logs are off,** because request URLs contain contexts.

It costs about $18 a month before traffic (US list prices, December 2026).

The [research notes](../../../docs/research/google-cloud-reverse-proxy.md) have the reasons and sources.

## Remove it

1. Point your SDKs away from the proxy.
2. Delete the `A` record, so your domain doesn't point at an address that Google can give to someone else.
3. Run `terraform destroy` with the same variables. It deletes only what the module created.
4. Delete the `CNAME` record.

## Settings

<!-- BEGIN_TF_DOCS -->
### Requirements

| Name | Version |
| ---- | ------- |
| terraform | >= 1.7 |
| google | >= 6.0, < 9.0 |

### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| certificate\_id | ID of an existing global Certificate Manager certificate that covers domain\_name (projects/<project>/locations/global/certificates/<name>). The module never changes or deletes it. Leave empty to have the module create a managed certificate that renews itself. | `string` | `""` | no |
| client\_side\_routes | Routes for client-side JavaScript SDKs (flags, streaming and events at clientsdk., clientstream. and events.launchdarkly.com). | `bool` | `true` | no |
| domain\_name | Domain for the proxy, in lowercase (e.g. flags.example.com). Create the DNS records in the dns\_records output yourself. | `string` | n/a | yes |
| labels | Labels for the resources that support them. created-by = launchdarkly-proxy is always added. | `map(string)` | `{}` | no |
| name | Prefix for resource names. Must be unique in the project (up to 50 characters). | `string` | `"ld-proxy"` | no |
| observability\_routes | Routes for the LaunchDarkly observability and session replay browser plugins (/v1/* and /observability). | `bool` | `true` | no |
| server\_side\_routes | Routes for server-side SDKs: polling (sdk.launchdarkly.com), streaming (stream.launchdarkly.com) and events (events.launchdarkly.com). | `bool` | `false` | no |
| stream\_max\_duration | Longest a stream can stay open, in seconds. This limits the whole stream, not the silence in it, unlike stream\_read\_timeout in the AWS and Azure modules. SDKs reconnect on their own when it ends. 86400 (24 hours) is the most Google Cloud allows. | `number` | `86400` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| dns\_records | DNS records to create at your DNS provider. Create the CNAME first and keep it: Google uses it to issue and renew the certificate. The A record sends traffic to the proxy. |
| proxy\_url | URL to use in your LaunchDarkly SDK configuration |
<!-- END_TF_DOCS -->

## Test the module

Neither command needs a Google Cloud account. Run them from this directory:

```bash
terraform init && terraform test
python3 ../../../.github/scripts/check-route-parity.py   # every path goes to the same place as on AWS
```

With Docker, you can also [run the module's settings locally](../../../CONTRIBUTING.md#google-cloud-and-azure-modules) against LaunchDarkly.
