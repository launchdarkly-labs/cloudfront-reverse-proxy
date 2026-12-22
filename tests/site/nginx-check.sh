#!/usr/bin/env bash
# Generates the setup page's nginx config and checks it with nginx -t. Needs Docker and Node.
set -euo pipefail
cd "$(dirname "$0")/../.."

dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
mkdir "$dir/certs"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=flags.acme.com \
  -keyout "$dir/certs/privkey.pem" -out "$dir/certs/fullchain.pem" 2>/dev/null
generate='import("./site/generate.js").then((g) => console.log(g[process.argv[1]]?.({ domain: "flags.acme.com", resolver: "1.1.1.1" }) ?? g.NGINX_IMAGE))'
node -e "$generate" nginxConf > "$dir/nginx.conf"
docker run --rm -v "$dir/nginx.conf:/etc/nginx/nginx.conf:ro" -v "$dir/certs:/etc/nginx/certs:ro" \
  "$(node -e "$generate" image)" nginx -t
