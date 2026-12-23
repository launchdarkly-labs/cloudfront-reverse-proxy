## Only delete what we deployed

Cleanup must only ever remove resources this repo's templates created in that deployment. Never touch anything else in a customer's account. This applies to every template, script, workflow, test and command.

- Delete through the owner: the CloudFormation stack or the Terraform state. Don't search for resources by name, domain, tag pattern or record type and delete the matches.
- Clean up everything we created. If the owner doesn't track a resource, record at deploy time that we created it, so cleanup can find it.
- Tag everything CloudFormation creates that supports tags with `created-by: launchdarkly-cloudfront-proxy`. Tags help people identify resources; the stack or state still decides what gets deleted.
- Confirm the stack or state is a LaunchDarkly proxy before deleting it.
- If something else depends on a resource, or it isn't certain that we created it, leave it and tell the user what was left.
- Limit cleanup permissions so that code can't delete anything else.

## Check whether Azure Front Door supports SSE

The Azure module uses Application Gateway, which runs in one region, only because Front Door doesn't support Server-Sent Events (SSE), which LaunchDarkly streaming needs. Front Door is global and a better match for CloudFront, so we should use it once it supports SSE.

- Before changing the Azure module or its docs, read [Microsoft's Front Door page](https://learn.microsoft.com/en-us/azure/frontdoor/standard-premium/websocket). On 2026-12-22 it said "Front Door doesn't support Server-Sent Events (SSE)."
- If it still says that, keep Application Gateway.
- If it now says SSE is supported, tell the user and recommend moving the module to Front Door. Don't switch without their approval: it replaces the resources of anyone already using the module.
- `docs/research/azure-reverse-proxy.md` has the Front Door routes, limits and streaming test.

## Agent skills

### Issue tracker

Issues and specs are tracked in GitHub Issues for `launchdarkly-labs/cloudfront-reverse-proxy`, via the `gh` CLI. See `docs/agents/issue-tracker.md`.

### Triage labels

The five default labels: `needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`, `wontfix`. See `docs/agents/triage-labels.md`.

### Domain docs

Single-context: one `GLOSSARY.md` and `docs/adr/` at the repo root. See `docs/agents/domain.md`.
