# LaunchDarkly reverse proxy for Azure (preview)

> **Preview:** this module hasn't been deployed to Azure yet. Its settings pass unit tests, and its routes reach the right LaunchDarkly hosts in a local stand-in, but nothing here shows how Application Gateway itself behaves. [Check it](#check-it) before you send production traffic through it, and please [report what you find](https://github.com/launchdarkly-labs/cloudfront-reverse-proxy/issues).

A Terraform module that serves LaunchDarkly SDK traffic from your own domain, through Application Gateway v2. It has the same routes as the [CloudFront proxy](../../../README.md).

It doesn't use Azure Front Door, Azure's global service, because Microsoft says it [doesn't support Server-Sent Events (SSE)](https://learn.microsoft.com/en-us/azure/frontdoor/standard-premium/websocket), which LaunchDarkly streaming needs. If that changes, we plan to switch to it.

## Before you start

You need:

- A domain for the proxy, such as `flags.example.com`, and access to its DNS
- A resource group. The proxy runs in its region.
- A certificate for the domain in Key Vault. Application Gateway can't create one.
- A user-assigned managed identity that can read that certificate's secret, for example with the **Key Vault Secrets User** role
- **Network Contributor** on the resource group, and permission to assign the identity, such as **Managed Identity Operator** on it. Network Contributor covers every network resource in the group, so a group used only for the proxy is safest.

The module never changes or deletes the resource group, certificate or identity.

## Deploy

```bash
cd infrastructure/templates/azure/examples/basic
export ARM_SUBSCRIPTION_ID=$(az account show --query id -o tsv)
terraform init
terraform apply \
  -var domain_name=flags.example.com \
  -var resource_group_name=<resource group> \
  -var key_vault_secret_id=https://<vault>.vault.azure.net/secrets/<certificate> \
  -var identity_id=<identity resource ID>
terraform output dns_records
```

1. In the Azure portal, open the gateway's **Backend health** page. Every backend must be healthy. If one isn't, the gateway may be rejecting LaunchDarkly's certificate: please [open an issue](https://github.com/launchdarkly-labs/cloudfront-reverse-proxy/issues).
2. Create the `A` record from `dns_records`. The module never creates or changes DNS records.
3. Use the `proxy_url` output in your [SDK configuration](../../../README.md#sdk-configuration).

## Check it

Use a client-side ID, which isn't secret:

```bash
CONTEXT=$(printf '{"kind":"user","key":"proxy-check"}' | base64 | tr '+/' '-_' | tr -d '=\n')

# Flags: prints your flags as JSON
curl "https://flags.example.com/sdk/evalx/<client-side ID>/contexts/$CONTEXT"

# Streaming: the first event must appear at once, and the stream must stay open for longer than 5 minutes.
# Change a flag while it runs. The change should appear within seconds.
curl -N "https://flags.example.com/eval/<client-side ID>/$CONTEXT"
```

## Know the limits

- **One region.** People far from it get their first flags more slowly, and the proxy goes down if the region does. If your users are worldwide, consider the [CloudFront proxy](../../../README.md), which works with apps hosted on any cloud.
- **Streams close after 240 seconds of silence,** the most Azure allows. LaunchDarkly's heartbeats arrive well inside that, and SDKs reconnect on their own.
- **HTTP/2 is off,** because its 180-second idle limit might end streams. Browsers then allow about 6 connections to the proxy at once, across all tabs, and each tab with streaming on uses one. If your users keep many tabs open, set `http2_enabled = true` and check that streams stay open.
- **Changes can end streams.** Azure closes open connections up to an hour after you change the gateway.
- **`useReport` isn't supported.** Azure doesn't document the `REPORT` method, and we haven't tested it. Use [`usePost`](../../../README.md#react-sdk-react-applications) with the RDN instead.
- **Mobile SDKs aren't supported,** as with the CloudFront proxy.
- **HTTPS only.** Port 80 is closed.
- **Request logs are off,** because request URLs contain contexts. An Azure Policy in your organization can still turn them on.

It costs about $266 a month before traffic with the default of two instances always running, or about $150 with `min_capacity = 0` (East US list prices, December 2026).

The [research notes](../../../docs/research/azure-reverse-proxy.md) have the reasons and sources.

## Remove it

1. Point your SDKs away from the proxy.
2. Delete the `A` record, so your domain doesn't point at an address that Azure can give to someone else.
3. Run `terraform destroy` with the same variables. It deletes only what the module created.

## Settings

<!-- BEGIN_TF_DOCS -->
### Requirements

| Name | Version |
| ---- | ------- |
| terraform | >= 1.7 |
| azurerm | >= 5.0, < 6.0 |

### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| client\_side\_routes | Routes for client-side JavaScript SDKs (flags, streaming and events at clientsdk., clientstream. and events.launchdarkly.com). | `bool` | `true` | no |
| domain\_name | Domain for the proxy, in lowercase (e.g. flags.example.com). Create the DNS records in the dns\_records output yourself. | `string` | n/a | yes |
| http2\_enabled | Accept HTTP/2 from SDKs. Off by default, because Azure closes HTTP/2 connections after 180 seconds idle, and its docs don't say whether a quiet stream counts as idle. With it off, browsers allow about 6 connections to the proxy at once, across all tabs. | `bool` | `false` | no |
| identity\_id | Resource ID of an existing user-assigned managed identity that can read the certificate's secret. The module never changes or deletes it. | `string` | n/a | yes |
| key\_vault\_secret\_id | Key Vault secret ID of the certificate for domain\_name, without a version (https://<vault>.vault.azure.net/secrets/<name>), so the gateway picks up renewals. The module never changes or deletes it. | `string` | n/a | yes |
| max\_capacity | Most gateway instances to scale out to. | `number` | `10` | no |
| min\_capacity | Fewest gateway instances to keep running. 2 keeps the proxy up if one instance fails; 0 costs less. | `number` | `2` | no |
| name | Name for the resources. Must be unique in the resource group (up to 50 characters). | `string` | `"ld-proxy"` | no |
| observability\_routes | Routes for the LaunchDarkly observability and session replay browser plugins (/v1/* and /observability). | `bool` | `true` | no |
| resource\_group\_name | Existing resource group for the proxy. The proxy uses its region. The module never changes or deletes the group. | `string` | n/a | yes |
| server\_side\_routes | Routes for server-side SDKs: polling (sdk.launchdarkly.com), streaming (stream.launchdarkly.com) and events (events.launchdarkly.com). | `bool` | `false` | no |
| stream\_read\_timeout | Longest a stream can be silent, in seconds, before the gateway closes it. It must exceed LaunchDarkly's heartbeat interval. 240 is the most Azure allows for backends outside its network. | `number` | `240` | no |
| subnet\_id | Resource ID of an existing subnet used only for Application Gateway, in the resource group's region. Leave empty to have the module create a virtual network (10.250.0.0/24) and subnet. | `string` | `""` | no |
| tags | Tags for the resources that support them. created-by = launchdarkly-proxy is always added. | `map(string)` | `{}` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| dns\_records | DNS record to create at your DNS provider. Delete it before you destroy the proxy, because Azure can give the address to someone else. |
| proxy\_url | URL to use in your LaunchDarkly SDK configuration |
<!-- END_TF_DOCS -->

## Test the module

Neither command needs an Azure account. Run them from this directory:

```bash
terraform init && terraform test
python3 ../../../.github/scripts/check-route-parity.py   # every path goes to the same place as on AWS
```

With Docker, you can also [run the module's settings locally](../../../CONTRIBUTING.md#google-cloud-and-azure-modules) against LaunchDarkly.
