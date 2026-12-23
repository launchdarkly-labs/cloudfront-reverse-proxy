#!/usr/bin/env python3
"""Checks that the Google Cloud and Azure modules send every SDK path to the same LaunchDarkly URL as the AWS
module, for every combination of the route switches.

It plans each module with a mocked provider, so it needs no cloud account and creates nothing. The routes
come from what each module produces. The matching follows each cloud's documented rules: this shows the
modules agree, not that the clouds behave as documented.

    python3 .github/scripts/check-route-parity.py
"""
import json, re, shutil, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

MODULES = Path(__file__).resolve().parents[2] / "infrastructure/templates"
SWITCHES = ("client_side_routes", "server_side_routes", "observability_routes")
COMBOS = {"".join("cso"[i] if on else "-" for i, on in enumerate(c)): c
          for c in [(a, b, d) for a in (1, 0) for b in (1, 0) for d in (1, 0)] if c[0] or c[1]}

PATHS = [  # (what sends it, path)
    ("JS polling", "/sdk/evalx/acme-id/contexts/eyJr"), ("JS REPORT", "/sdk/evalx/acme-id/context"),
    ("JS goals", "/sdk/goals/acme-id"), ("JS streaming", "/eval/acme-id/eyJr"),
    ("JS events", "/events/bulk/acme-id"), ("JS diagnostics", "/events/diagnostic/acme-id"),
    ("RDN polling", "/sdk/poll/eval/eyJr"), ("RDN polling, usePost", "/sdk/poll/eval"),
    ("RDN streaming", "/sdk/stream/eval/eyJr"), ("RDN streaming, usePost", "/sdk/stream/eval"),
    ("Server polling", "/sdk/latest-all"), ("Server polling, FDv2", "/sdk/poll"),
    ("PHP flag", "/sdk/flags/new-checkout"), ("PHP segment", "/sdk/segments/beta"),
    ("Server streaming", "/all"), ("Server streaming, old", "/flags"), ("Server streaming, FDv2", "/sdk/stream"),
    ("Server events", "/bulk"), ("Server diagnostics", "/diagnostic"),
    ("Telemetry", "/v1/traces"), ("Session replay", "/observability"), ("Session replay, slash", "/observability/"),
    ("Unmatched", "/something-else"),
]
CERT = "https://acme.vault.azure.net/secrets/flags"
SUB = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/acme-ld-proxy/providers"
CLOUDS = {
    "AWS": ("terraform", "plan", '''mock_provider "aws" {
  mock_data "aws_region" { defaults = { endpoint = "ec2.us-east-1.amazonaws.com" } }
}''', ""),
    "Google Cloud": ("google-cloud", "apply", '''mock_provider "google" {
  mock_resource "google_compute_global_address" { defaults = { address = "203.0.113.10" } }
  mock_resource "google_certificate_manager_dns_authorization" {
    defaults = { dns_resource_record = [{ name = "_acme-challenge_abc123.flags.acme.com.", type = "CNAME", data = "xyz.authorize.certificatemanager.goog." }] }
  }
}''', 'domain_name = "flags.acme.com"'),
    "Azure": ("azure", "apply", f'''mock_provider "azurerm" {{
  mock_data "azurerm_resource_group" {{ defaults = {{ location = "eastus" }} }}
  mock_resource "azurerm_subnet" {{ defaults = {{ id = "{SUB}/Microsoft.Network/virtualNetworks/ld-proxy/subnets/gateway" }} }}
  mock_resource "azurerm_public_ip" {{ defaults = {{ id = "{SUB}/Microsoft.Network/publicIPAddresses/ld-proxy", ip_address = "203.0.113.20" }} }}
}}''', f'''domain_name = "flags.acme.com"
  resource_group_name = "acme-ld-proxy"
  key_vault_secret_id = "{CERT}"
  identity_id = "{SUB}/Microsoft.ManagedIdentity/userAssignedIdentities/ld-proxy"'''),
}


def run(cloud):
    folder, command, mock, extra = CLOUDS[cloud]
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp) / "m"
        shutil.copytree(MODULES / folder, work, ignore=shutil.ignore_patterns(".terraform", "tests", "examples", "*.tfstate*"))
        (work / "tests").mkdir()
        body = [mock]
        for name, combo in COMBOS.items():
            flags = "\n  ".join(f"{s} = {str(bool(v)).lower()}" for s, v in zip(SWITCHES, combo))
            body.append(f'run "r_{name.replace("-", "_")}" {{\n  command = {command}\n  variables {{\n  {flags}\n  {extra}\n  }}\n}}')
        (work / "tests/routes.tftest.hcl").write_text("\n".join(body))
        init = subprocess.run(["terraform", "init", "-input=false", "-no-color"], cwd=work, capture_output=True, text=True)
        if init.returncode:
            sys.exit(f"{cloud}: {init.stderr}")
        out = subprocess.run(["terraform", "test", "-json", "-verbose"], cwd=work, capture_output=True, text=True)
    states = {}
    for line in out.stdout.splitlines():
        m = json.loads(line)
        if m.get("type") == "diagnostic" and m["diagnostic"]["severity"] == "error":
            sys.exit(f"{cloud}: {json.dumps(m['diagnostic'], indent=1)}")
        doc = m.get("test_plan") or m.get("test_state")
        if doc:
            if "resource_changes" in doc:  # a plan
                resources = [r | {"values": r["change"]["after"]} for r in doc["resource_changes"]]
            else:  # the state after a mocked apply
                resources = (doc.get("root") or doc.get("root_module") or sys.exit(f"{cloud}: keys {list(doc)}"))["resources"]
            states[m["@testrun"][2:].replace("_", "-")] = {"resources": resources}
    if set(states) != set(COMBOS):
        sys.exit(f"{cloud}: expected {len(COMBOS)} results, got {sorted(states)}\n{out.stdout[-1500:]}{out.stderr}")
    return states


def of(values, kind):
    return [r["values"] | {"key": r.get("index")} for r in values["resources"]
            if r["type"] == kind and r["mode"] == "managed"]


# Each returns (LaunchDarkly URL, timeout in seconds) for one request path.
def aws(v, path):
    d = of(v, "aws_cloudfront_distribution")[0]
    origins = {o["origin_id"]: o for o in d["origin"]}
    b = next((b for b in d["ordered_cache_behavior"]
              if re.fullmatch(re.escape(b["path_pattern"]).replace(r"\*", ".*"), path)), d["default_cache_behavior"][0])
    o = origins[b["target_origin_id"]]
    if b["function_association"]:
        path = path.removeprefix("/observability") or "/"
    return o["domain_name"] + path, o["custom_origin_config"][0]["origin_read_timeout"]


def google(v, path):
    services = {s["id"]: s for s in of(v, "google_compute_backend_service")}
    fqdn = {e["key"]: e["fqdn"] for e in of(v, "google_compute_global_network_endpoint")}
    m = of(v, "google_compute_url_map")[0]["path_matcher"][0]
    target = m["default_service"]
    for r in sorted(m["route_rules"], key=lambda r: r["priority"]):
        hit = next((x for x in r["match_rules"] if x["full_path_match"] == path or
                    (x["prefix_match"] and path.startswith(x["prefix_match"]))), None)
        if hit:
            target = r["service"]
            for a in r["route_action"]:
                path = a["url_rewrite"][0]["path_prefix_rewrite"] + path[len(hit["prefix_match"]):]
            break
    s = services[target]
    assert s["custom_request_headers"] == [f"Host: {fqdn[s['key']]}"], "Host header and endpoint differ"
    return fqdn[s["key"]] + path, s["timeout_sec"]


def azure(v, path):
    g = of(v, "azurerm_application_gateway")[0]
    pools = {p["name"]: p["fqdns"] for p in g["backend_address_pool"]}
    settings = {s["name"]: s for s in g["backend_http_settings"]}
    m = g["url_path_map"][0]
    pool, setting, matched = m["default_backend_address_pool_name"], m["default_backend_http_settings_name"], ""
    for r in m["path_rule"]:
        p = r["paths"][0].lower()
        if path.lower() == p or (p.endswith("*") and path.lower().startswith(p[:-1])):
            pool, setting, matched = r["backend_address_pool_name"], r["backend_http_settings_name"], p.rstrip("*")
            break
    s = settings[setting]
    assert list(pools[pool]) == [s["host_name"]], "Host header and backend differ"
    if s["path"]:  # replaces the matched part; assumed to leave one slash, which Azure doesn't document
        path = s["path"] + path[len(matched):].lstrip("/")
    return s["host_name"] + path, s["request_timeout"]


ROUTE = {"AWS": aws, "Google Cloud": google, "Azure": azure}


def main():
    with ThreadPoolExecutor() as pool:
        results = dict(zip(CLOUDS, pool.map(run, CLOUDS)))
    different = 0
    for combo in COMBOS:
        for _, path in PATHS:
            want = aws(results["AWS"][combo], path)[0]
            for cloud in ("Google Cloud", "Azure"):
                got = ROUTE[cloud](results[cloud][combo], path)[0]
                if got != want:
                    different += 1
                    print(f"DIFFERENT  switches={combo}  {path}\n  AWS: {want}\n  {cloud}: {got}")

    print("With every route group on. The timeouts limit silence on AWS and Azure, and the whole response on Google Cloud.\n")
    print(f"{'Sent by':<24}{'Proxy path':<36}{'LaunchDarkly URL':<62}{'AWS':>6}{'Google':>8}{'Azure':>7}")
    for who, path in PATHS:
        r = {c: ROUTE[c](results[c]["cso"], path) for c in CLOUDS}
        print(f"{who:<24}{path:<36}{r['AWS'][0]:<62}{r['AWS'][1]:>5}s{r['Google Cloud'][1]:>7}s{r['Azure'][1]:>6}s")

    total = len(COMBOS) * len(PATHS) * 2
    print(f"\n{total - different} of {total} comparisons match AWS "
          f"({len(PATHS)} paths, {len(COMBOS)} switch combinations, 2 clouds).")
    return bool(different)


if __name__ == "__main__":
    sys.exit(main())
