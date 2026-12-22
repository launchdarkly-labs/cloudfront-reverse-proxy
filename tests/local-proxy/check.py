#!/usr/bin/env python3
"""Runs the Google Cloud and Azure modules' settings in Envoy, in Docker, against the real LaunchDarkly.

It reads the routes, hosts, timeouts and header rules each module produces (with a mocked provider, so no cloud
account), turns them into an Envoy config, and compares every response with a direct request to the host the AWS
module uses.

  - Google Cloud's load balancer is built on Envoy, so this is a close stand-in, but not Google Cloud itself.
  - Azure's Application Gateway can't run locally. For Azure this only checks our settings, not how Azure
    behaves: buffering, health probes, its certificate checks and HTTP/2 need a real gateway.

Needs Docker, Terraform and a client-side ID, which isn't secret. It sends no real SDK key and no events. Run it by
hand; it isn't part of CI. It takes about a minute.

    python3 tests/local-proxy/check.py --client-side-id <client-side ID> [--hold 45]
"""
import argparse, base64, http.client, importlib.util, json, re, socket, ssl, subprocess, sys, tempfile, time, uuid
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

IMAGE = "envoyproxy/envoy:distroless-v1.40.2"
SCRIPT = Path(__file__).resolve().parents[2] / ".github/scripts/check-route-parity.py"
spec = importlib.util.spec_from_file_location("parity", SCRIPT)
parity = importlib.util.module_from_spec(spec)
spec.loader.exec_module(parity)


# Each returns ([Envoy routes], {cluster: LaunchDarkly host}, [request headers to remove]).
def google(v):
    services = {s["id"]: s for s in parity.of(v, "google_compute_backend_service")}
    hosts = {e["key"]: e["fqdn"] for e in parity.of(v, "google_compute_global_network_endpoint")}
    url_map = parity.of(v, "google_compute_url_map")[0]
    matcher = url_map["path_matcher"][0]

    def action(service, rewrite=None):
        s = services[service]
        # The backend service timeout covers the whole response, as Envoy's route timeout does.
        return {"cluster": s["key"], "timeout": f"{s['timeout_sec']}s", "idle_timeout": "0s",
                "host_rewrite_literal": s["custom_request_headers"][0].removeprefix("Host: "),
                **({"prefix_rewrite": rewrite} if rewrite else {})}

    routes = []
    for r in sorted(matcher["route_rules"], key=lambda r: r["priority"]):
        rewrite = r["route_action"][0]["url_rewrite"][0]["path_prefix_rewrite"] if r["route_action"] else None
        for m in r["match_rules"]:
            match = {"path": m["full_path_match"]} if m["full_path_match"] else {"prefix": m["prefix_match"]}
            routes.append({"match": match, "route": action(r["service"], rewrite)})
    routes.append({"match": {"prefix": "/"}, "route": action(matcher["default_service"])})
    return routes, hosts, list(url_map["header_action"][0]["request_headers_to_remove"])


def azure(v):
    g = parity.of(v, "azurerm_application_gateway")[0]
    settings = {s["name"]: s for s in g["backend_http_settings"]}
    url_map = g["url_path_map"][0]

    def action(name, matched=""):
        s = settings[name]
        # Azure's request timeout is the longest silence, as Envoy's idle timeout is.
        a = {"cluster": name, "timeout": "0s", "idle_timeout": f"{s['request_timeout']}s", "host_rewrite_literal": s["host_name"]}
        if s["path"]:  # replaces the matched part of the path
            a["regex_rewrite"] = {"pattern": {"regex": f"^{re.escape(matched)}/?"}, "substitution": s["path"]}
        return a

    routes = []
    for r in url_map["path_rule"]:
        path = r["paths"][0]
        match = {"prefix": path[:-1]} if path.endswith("*") else {"path": path}
        routes.append({"match": match | {"case_sensitive": False}, "route": action(r["backend_http_settings_name"], path.rstrip("*"))})
    routes.append({"match": {"prefix": "/"}, "route": action(url_map["default_backend_http_settings_name"])})
    headers = g["rewrite_rule_set"][0]["rewrite_rule"][0]["request_header_configuration"]
    return routes, {p["name"]: list(p["fqdns"])[0] for p in g["backend_address_pool"]}, [h["header_name"] for h in headers if h["header_value"] == ""]


def envoy_config(routes, hosts, remove):
    def cluster(name, host):
        return {
            "name": name, "type": "LOGICAL_DNS", "dns_lookup_family": "V4_ONLY", "connect_timeout": "10s",
            "load_assignment": {"cluster_name": name, "endpoints": [{"lb_endpoints": [{"endpoint": {"address": {"socket_address": {"address": host, "port_value": 443}}}}]}]},
            "transport_socket": {"name": "tls", "typed_config": {
                "@type": "type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.UpstreamTlsContext", "sni": host,
                "common_tls_context": {"validation_context": {
                    "trusted_ca": {"filename": "/etc/ssl/certs/ca-certificates.crt"},
                    "match_typed_subject_alt_names": [{"san_type": "DNS", "matcher": {"exact": host}}]}}}},
        }
    log = {k: f"%REQ({h})%" for k, h in {"id": "x-check-id", "host": ":authority", "path": ":path", "cookie": "cookie", "authorization": "authorization"}.items()}
    manager = {
        "@type": "type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager",
        "stat_prefix": "proxy", "stream_idle_timeout": "0s",
        "access_log": [{"name": "stdout", "typed_config": {"@type": "type.googleapis.com/envoy.extensions.access_loggers.stream.v3.StdoutAccessLog", "log_format": {"json_format": log}}}],
        "http_filters": [{"name": "router", "typed_config": {"@type": "type.googleapis.com/envoy.extensions.filters.http.router.v3.Router"}}],
        "route_config": {"request_headers_to_remove": remove, "virtual_hosts": [{"name": "proxy", "domains": ["*"], "routes": routes}]},
    }
    # The proxy is only reachable from this machine, so plain HTTP is enough here. The modules only accept HTTPS.
    return {"static_resources": {
        "listeners": [{"address": {"socket_address": {"address": "0.0.0.0", "port_value": 8080}},
                       "filter_chains": [{"filters": [{"name": "http", "typed_config": manager}]}]}],
        "clusters": [cluster(n, h) for n, h in hosts.items()]}}


def request(target, method, path, headers, timeout=20):
    """target is a LaunchDarkly host name, or a local port."""
    conn = (http.client.HTTPConnection("127.0.0.1", target, timeout=timeout) if isinstance(target, int)
            else http.client.HTTPSConnection(target, timeout=timeout, context=ssl.create_default_context()))
    conn.request(method, path, body=b"" if method == "POST" else None, headers=headers)
    return conn, conn.getresponse()


def first_bytes(target, method, path, headers):
    """Status, content type and the body, or the first event of a stream."""
    conn, r = request(target, method, path, headers)
    kind = (r.getheader("content-type") or "").split(";")[0]
    body = b""
    if kind == "text/event-stream" and r.status == 200:
        while not body.endswith(b"\n\n"):
            line = r.readline()
            if not line:
                break
            body += line
    else:
        body = r.read()
    conn.close()
    return r.status, kind, body


def hold(port, path, seconds):
    """Opens a stream. Returns (seconds to the first event, seconds open, what ended it)."""
    start = time.monotonic()
    conn, r = request(port, "GET", path, {"Accept": "text/event-stream"}, timeout=5)
    if r.status != 200:
        return None, 0, f"HTTP {r.status}"
    r.readline()
    first = time.monotonic() - start
    sock = r.fp.raw._sock
    while (open_for := time.monotonic() - start) < seconds:
        sock.settimeout(max(0.1, seconds - open_for))
        try:
            if not r.read1(65536):
                return first, time.monotonic() - start, "closed"
        except (socket.timeout, TimeoutError):
            break
        except (OSError, http.client.HTTPException) as e:
            return first, time.monotonic() - start, f"cut off ({type(e).__name__})"
    conn.close()
    return first, time.monotonic() - start, "still open"


def check(cloud, convert, aws, args):
    lines, bad = [], 0

    def report(ok, text):
        nonlocal bad
        bad += not ok
        lines.append(f"  {'ok  ' if ok else 'FAIL'}  {text}")

    values = parity.run(cloud)["cso"]
    context = base64.urlsafe_b64encode(b'{"kind":"user","key":"local-proxy-check"}').decode().rstrip("=")
    paths = [(who, p.replace("acme-id", args.client_side_id).replace("eyJr", context)) for who, p in parity.PATHS]
    name = f"ld-proxy-check-{uuid.uuid4().hex[:8]}"
    with tempfile.TemporaryDirectory(dir=Path.home() / ".cache" if (Path.home() / ".cache").is_dir() else None) as tmp:
        config = Path(tmp) / "envoy.json"
        config.write_text(json.dumps(envoy_config(*convert(values))))
        Path(tmp).chmod(0o755)
        config.chmod(0o644)
        subprocess.run(["docker", "run", "-d", "--name", name, "-p", "127.0.0.1::8080", "-v", f"{config}:/envoy.json:ro", IMAGE,
                        "-c", "/envoy.json", "--log-level", "error"], check=True, capture_output=True)
        try:
            out = subprocess.run(["docker", "port", name, "8080"], capture_output=True, text=True).stdout
            if not out:
                sys.exit(f"{cloud}: Envoy didn't start.\n{subprocess.run(['docker', 'logs', name], capture_output=True, text=True).stderr[-1500:]}")
            port = int(out.split(":")[-1])
            for _ in range(50):
                try:
                    request(port, "GET", "/", {}, timeout=5)[0].close()
                    break
                except OSError:
                    time.sleep(0.2)

            def compare(item):
                index, (who, path) = item
                # Bodies are empty and the SDK key is made up, so nothing is recorded in LaunchDarkly.
                method = "POST" if "events" in who.lower() or "diagnostics" in who.lower() or "usePost" in who or who.startswith(("Telemetry", "Session")) else "GET"
                full = path + (f"?auth={args.client_side_id}" if who.startswith("RDN") else "")
                headers = {"X-Check-Id": f"{index}-", "Cookie": "session=secret", "Authorization": "sdk-made-up"}
                if who.startswith(("JS", "RDN")):
                    del headers["Authorization"]
                expected = parity.aws(aws, path)[0]  # the AWS module is the reference
                host, _, rest = expected.partition("/")
                direct = first_bytes(host, method, "/" + rest + full[len(path):], headers)
                proxied = first_bytes(port, method, full, headers)
                return index, who, path, method, host, "/" + rest + full[len(path):], headers, direct, proxied

            stream_path = f"/eval/{args.client_side_id}/{context}"
            with ThreadPoolExecutor(8) as pool:
                held = pool.submit(hold, port, stream_path, args.hold)
                results = list(pool.map(compare, enumerate(paths)))
                first, open_for, end = held.result()
            time.sleep(1.5)
            logs = {}
            for line in subprocess.run(["docker", "logs", name], capture_output=True, text=True).stdout.splitlines():
                if line.startswith("{"):
                    entry = json.loads(line)
                    logs[entry.get("id")] = entry
        finally:
            subprocess.run(["docker", "rm", "-f", name], capture_output=True)

    for index, who, path, method, host, sent, headers, direct, proxied in results:
        log = logs.get(f"{index}-", {})
        problems = []
        if direct[:2] != proxied[:2]:
            problems.append(f"direct gave {direct[:2]}, the proxy {proxied[:2]}")
        if (log.get("host"), log.get("path")) != (host, sent):
            problems.append(f"sent to {log.get('host')}{log.get('path')}, not {host}{sent}")
        if log.get("cookie"):
            problems.append("the cookie was forwarded")
        if log.get("authorization") != headers.get("Authorization"):
            problems.append("Authorization changed")
        shown = path.replace(context, "<context>").replace(args.client_side_id, "<id>")
        report(not problems, f"{who:<24}{method:<5}{shown:<38}{host:<42}{proxied[0]}  {'; '.join(problems)}")
    flags = json.loads(results[0][8][2]) if results[0][8][0] == 200 else {}
    report(bool(flags) and flags.keys() == json.loads(results[0][7][2]).keys(), f"the flags are the same as directly from LaunchDarkly ({len(flags)} flags)")
    report(first is not None and first < 5 and end == "still open",
           f"a stream sent its first event after {first if first is None else round(first, 2)}s and was {end} after {open_for:.0f}s")
    return cloud, lines, bad


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--client-side-id", required=True)
    parser.add_argument("--hold", type=int, default=45, help="seconds to hold a stream open; more than the clouds' 30 second default (default: 45)")
    args = parser.parse_args()
    subprocess.run(["docker", "pull", "-q", IMAGE], check=True, capture_output=True)
    failures = 0
    with ThreadPoolExecutor() as pool:
        aws = parity.run("AWS")["cso"]
        for cloud, lines, bad in pool.map(lambda c: check(*c, aws, args), [("Google Cloud", google), ("Azure", azure)]):
            print(f"\n{cloud} settings in Envoy: {'all checks passed' if not bad else f'{bad} failed'}")
            print("\n".join(lines))
            failures += bad
    sys.exit(bool(failures))
