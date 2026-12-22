#!/usr/bin/env python3
"""Checks that the CloudFormation template and the Terraform module build the same proxy.

The two are kept in sync by hand. This compares what can drift: origins and their read timeouts, the
cache behaviors (path, order, origin, methods, how each is cached and forwarded, which route group
turns it on), the default behavior, the headers the client-side routes forward, and the defaults of
the route group, timeout and certificate inputs.

The Terraform side is read with `terraform console`, which needs `terraform init` in the module
directory but no AWS credentials. Needs PyYAML.

  python3 .github/scripts/check-template-sync.py
"""

import json
import os
import subprocess
import sys

import yaml

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
TF_DIR = os.path.join(ROOT, "infrastructure", "templates", "terraform")
CFN_FILE = os.path.join(ROOT, "infrastructure", "templates", "cloudformation", "cloudfront.yaml")

CACHING_DISABLED = "4135ea2d-6df8-44a3-9df3-4b5a84be39ad"  # Managed-CachingDisabled
TIMEOUT_SENTINEL = 7777  # stands in for the stream read timeout input on the Terraform side
GROUP_CONDITIONS = {"ClientSide": "client_side", "ServerSide": "server_side", "Observability": "observability"}


class Tag:
    """A CloudFormation intrinsic function, such as !Ref X, kept as data."""

    def __init__(self, name, value):
        self.name, self.value = name, value

    def __eq__(self, other):
        return isinstance(other, Tag) and (self.name, self.value) == (other.name, other.value)

    def __repr__(self):
        return f"!{self.name} {self.value!r}"


class Loader(yaml.SafeLoader):
    pass


def _tag(loader, suffix, node):
    if isinstance(node, yaml.ScalarNode):
        value = loader.construct_scalar(node)
    elif isinstance(node, yaml.SequenceNode):
        value = loader.construct_sequence(node, deep=True)
    else:
        value = loader.construct_mapping(node, deep=True)
    return Tag(suffix, value)


Loader.add_multi_constructor("!", _tag)


def terraform(expression, **variables):
    args = ["terraform", "console"] + [f"-var={k}={json.dumps(v) if not isinstance(v, str) else v}" for k, v in variables.items()]
    out = subprocess.run(args, cwd=TF_DIR, input=f"jsonencode({expression})\n", capture_output=True, text=True, check=True).stdout
    return json.loads(json.loads(out.strip()))


def is_ref(value, name):
    return value == Tag("Ref", name)


def cfn_kind(behavior, group):
    cache = behavior.get("CachePolicyId")
    if is_ref(cache, "CfCachePolicy"):
        return "flag"
    if is_ref(cache, "CfNoCachePolicy"):
        return "stream"
    if is_ref(cache, "CfPollingCachePolicy"):
        return "poll"
    if cache == CACHING_DISABLED:
        return "observability" if group == "observability" else "server"
    return f"unknown cache policy {cache!r}"


# What each kind of route uses in the CloudFormation template; route_kinds in main.tf.
CFN_KIND_POLICIES = {
    "flag": (Tag("Ref", "CfOriginRequestPolicy"), Tag("Ref", "CfResponseHeadersPolicy")),
    "stream": (Tag("Ref", "CfOriginRequestPolicy"), Tag("Ref", "CfResponseHeadersPolicy")),
    "poll": (Tag("Ref", "CfOriginRequestPolicy"), Tag("Ref", "CfResponseHeadersPolicy")),
    "server": (Tag("Ref", "CfAllHeadersNoCookiesPolicy"), None),
    "observability": (Tag("Ref", "CfAllHeadersNoCookiesPolicy"), None),
}


def main():
    errors = []
    with open(CFN_FILE) as f:
        cfn = yaml.load(f, Loader=Loader)
    params = cfn["Parameters"]
    dist = cfn["Resources"]["CfDistribution"]["Properties"]["DistributionConfig"]

    # Origins and read timeouts.
    tf_origins = terraform("local.origins", stream_read_timeout=TIMEOUT_SENTINEL)
    cfn_origins = {}
    for o in dist["Origins"]:
        timeout = o["CustomOriginConfig"].get("OriginReadTimeout", 30)
        cfn_origins[o["Id"]] = {"domain": o["DomainName"], "read_timeout": TIMEOUT_SENTINEL if is_ref(timeout, "StreamReadTimeout") else timeout}
    if tf_origins != cfn_origins:
        errors.append(f"Origins differ.\n  terraform:      {tf_origins}\n  cloudformation: {cfn_origins}")

    # Cache behaviors, with the route group each belongs to.
    route_fields = "[for r in local.routes : {path = r.path, origin = r.origin, kind = r.kind, methods = r.methods, rewrite = r.rewrite}]"
    everything = terraform(route_fields, client_side_routes=True, server_side_routes=True, observability_routes=True)
    client = terraform(route_fields, client_side_routes=True, server_side_routes=False, observability_routes=False)
    server = terraform(route_fields, client_side_routes=False, server_side_routes=True, observability_routes=False)
    groups = {r["path"]: "client_side" for r in client}
    groups.update({r["path"]: "server_side" for r in server})
    tf_routes = [dict(r, group=groups.get(r["path"], "observability")) for r in everything]

    tf_kinds = terraform("{for k, v in local.route_kinds : k => {cached = v.cached, compress = v.compress}}")
    cfn_routes = []
    for item in dist["CacheBehaviors"]:
        if not (isinstance(item, Tag) and item.name == "If" and is_ref(item.value[2], "AWS::NoValue")):
            errors.append(f"Cache behavior {item!r} isn't wrapped in !If [<route group>, {{...}}, !Ref AWS::NoValue].")
            continue
        condition, b, _ = item.value
        group = GROUP_CONDITIONS.get(condition, f"unknown condition {condition}")
        kind = cfn_kind(b, group)
        cfn_routes.append({
            "path": b["PathPattern"], "origin": b["TargetOriginId"], "kind": kind, "methods": b["AllowedMethods"],
            "rewrite": "FunctionAssociations" in b, "group": group,
        })
        expected = CFN_KIND_POLICIES.get(kind)
        if expected and (b.get("OriginRequestPolicyId"), b.get("ResponseHeadersPolicyId")) != expected:
            errors.append(f"{b['PathPattern']}: a {kind} route should use origin request policy {expected[0]} and response headers policy {expected[1]}.")
        if kind in tf_kinds and (b.get("CachedMethods"), b.get("Compress")) != (tf_kinds[kind]["cached"], tf_kinds[kind]["compress"]):
            errors.append(f"{b['PathPattern']}: CachedMethods/Compress {b.get('CachedMethods')}/{b.get('Compress')} differ from Terraform's {kind} routes {tf_kinds[kind]}.")
    if tf_routes != cfn_routes:
        errors.append("Cache behaviors differ.\n" + "\n".join(
            f"  terraform:      {t}\n  cloudformation: {c}" for t, c in zip(tf_routes + [None] * len(cfn_routes), cfn_routes + [None] * len(tf_routes)) if t != c))

    # Default behavior, with client-side routes on and off.
    default = dist["DefaultCacheBehavior"]
    if not (isinstance(default, Tag) and default.name == "If" and default.value[0] == "ClientSide"):
        errors.append("DefaultCacheBehavior should be !If [ClientSide, <client-side default>, <server-side default>].")
    else:
        for client_on, b in ((True, default.value[1]), (False, default.value[2])):
            tf_default = terraform("{origin = local.default_route.origin, cached = local.default_route.cached, compress = local.default_route.compress}",
                                   client_side_routes=client_on, server_side_routes=True)
            kind = cfn_kind(b, "server_side")
            cfn_default = {"origin": b["TargetOriginId"], "cached": b["CachedMethods"], "compress": b["Compress"]}
            if tf_default != cfn_default or kind != ("flag" if client_on else "server"):
                errors.append(f"Default behavior with client-side routes {'on' if client_on else 'off'} differs.\n  terraform:      {tf_default}\n  cloudformation: {cfn_default} ({kind})")

    # Headers forwarded by the client-side routes.
    tf_headers = terraform("local.client_side_headers")
    cfn_policy = cfn["Resources"]["CfOriginRequestPolicy"]["Properties"]["OriginRequestPolicyConfig"]
    if tf_headers != cfn_policy["HeadersConfig"]["Headers"]:
        errors.append(f"Client-side forwarded headers differ.\n  terraform:      {tf_headers}\n  cloudformation: {cfn_policy['HeadersConfig']['Headers']}")
    all_headers = cfn["Resources"]["CfAllHeadersNoCookiesPolicy"]["Properties"]["OriginRequestPolicyConfig"]
    if (all_headers["HeadersConfig"]["HeaderBehavior"], all_headers["HeadersConfig"]["Headers"], all_headers["CookiesConfig"]["CookieBehavior"]) != ("allExcept", ["Host"], "none"):
        errors.append("CfAllHeadersNoCookiesPolicy should forward all headers except Host and no cookies, as all_headers_no_cookies does.")

    # Input defaults.
    tf_defaults = terraform("{client = var.client_side_routes, server = var.server_side_routes, observability = var.observability_routes, timeout = var.stream_read_timeout, certificate = var.certificate_arn}")
    cfn_defaults = {
        "client": params["EnableClientSideRoutes"]["Default"] == "true",
        "server": params["EnableServerSideRoutes"]["Default"] == "true",
        "observability": params["EnableObservabilityRoutes"]["Default"] == "true",
        "timeout": params["StreamReadTimeout"]["Default"],
        "certificate": params["CertificateArn"]["Default"],
    }
    if tf_defaults != cfn_defaults:
        errors.append(f"Input defaults differ.\n  terraform:      {tf_defaults}\n  cloudformation: {cfn_defaults}")

    if errors:
        print("The CloudFormation template and the Terraform module are out of sync:\n", file=sys.stderr)
        print("\n\n".join(errors), file=sys.stderr)
        return 1
    print(f"In sync: {len(cfn_origins)} origins, {len(cfn_routes)} cache behaviors, the default behavior, forwarded headers and input defaults.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
