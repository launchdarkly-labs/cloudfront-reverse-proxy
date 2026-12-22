#!/usr/bin/env python3
"""Opens a server-sent events stream through the proxy, holds it, and reports what happened.

Called by the external data source in main.tf, which sends a JSON object on stdin:
  url            stream URL
  authorization  optional Authorization header (an SDK key); never printed or written
  hold_seconds   how long to keep the stream open before closing it
  label          name for this probe in the results file
  results_file   optional file to append a JSON summary to (no URL, no credentials)

Prints a JSON object of strings, as the external data source requires:
  status         HTTP status, or "error"
  first_event    name of the first SSE event, such as "put", or ""
  seconds_open   how long the stream stayed open
  closed_by      "probe" if it was still open after hold_seconds, "server" if it ended first, or "error: ..."
  heartbeats     number of comment lines (":"), LaunchDarkly's heartbeats
  max_silence    longest time, in seconds, with no bytes from the proxy
"""

import http.client
import json
import socket
import ssl
import sys
import time
import urllib.parse


def probe(url, authorization, hold):
    parts = urllib.parse.urlsplit(url)
    path = parts.path + ("?" + parts.query if parts.query else "")
    headers = {"Accept": "text/event-stream", "User-Agent": "cloudfront-reverse-proxy-integration-test"}
    if authorization:
        headers["Authorization"] = authorization

    result = {"status": "error", "first_event": "", "seconds_open": "0", "closed_by": "", "heartbeats": "0", "max_silence": "0"}
    start = time.monotonic()
    last = start
    max_silence = 0.0
    heartbeats = 0
    conn = http.client.HTTPSConnection(parts.hostname, parts.port or 443, timeout=30, context=ssl.create_default_context())
    try:
        conn.request("GET", path, headers=headers)
        resp = conn.getresponse()
        result["status"] = str(resp.status)
        if resp.status != 200:
            result["closed_by"] = "status"
            return result
        while True:
            remaining = hold - (time.monotonic() - start)
            if remaining <= 0:
                result["closed_by"] = "probe"
                break
            conn.sock.settimeout(remaining)
            try:
                line = resp.fp.readline()
            except (socket.timeout, TimeoutError):
                result["closed_by"] = "probe"
                break
            now = time.monotonic()
            if not line:
                result["closed_by"] = "server"
                break
            max_silence = max(max_silence, now - last)
            last = now
            text = line.decode("utf-8", "replace").rstrip("\r\n")
            if text.startswith(":"):
                heartbeats += 1
            elif text.startswith("event:") and not result["first_event"]:
                result["first_event"] = text[len("event:"):].strip()
    except Exception as e:  # report, don't fail: the test's assertions decide
        result["closed_by"] = f"error: {type(e).__name__}"
    finally:
        end = time.monotonic()
        max_silence = max(max_silence, end - last)
        result["seconds_open"] = f"{end - start:.1f}"
        result["heartbeats"] = str(heartbeats)
        result["max_silence"] = f"{max_silence:.1f}"
        conn.close()
    return result


def main():
    query = json.load(sys.stdin)
    result = probe(query["url"], query.get("authorization", ""), float(query["hold_seconds"]))
    if query.get("results_file"):
        with open(query["results_file"], "a") as f:
            f.write(json.dumps(dict(result, label=query.get("label", ""), hold_seconds=query["hold_seconds"])) + "\n")
    json.dump(result, sys.stdout)


if __name__ == "__main__":
    main()
