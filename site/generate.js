// Builds everything the page shows. No DOM access, so tests/site can run it in Node.

const REPO = 'launchdarkly-labs/cloudfront-reverse-proxy';
// The release the generated Terraform modules are pinned to.
export const MODULE_VERSION = 'v1.3.0';
export const TEMPLATE_URL = 'https://ld-cloudfront-proxy-templates-09-25-25.s3.amazonaws.com/cloudfront.yaml';
export const NGINX_IMAGE = 'nginx:1.30.9-alpine';
export const PRICE_CLASSES = ['PriceClass_100', 'PriceClass_200', 'PriceClass_All'];

const DOMAIN = /^(?=.{1,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$/;
const IPV4 = /^((25[0-5]|2[0-4]\d|1?\d?\d)(\.(?!$)|$)){4}$/;

// Values are pasted into shell commands and config files, so only accept known-safe formats.
export function validate(c) {
  const errors = [];
  if (c.type === 'nginx') {
    if (!DOMAIN.test(c.domain)) errors.push('Enter a proxy domain, such as flags.acme.com.');
    if (!IPV4.test(c.resolver)) errors.push('Enter the DNS resolver as an IPv4 address, such as 1.1.1.1.');
    return errors;
  }
  if (c.type === 'google' || c.type === 'azure') {
    if (!DOMAIN.test(c.domain)) errors.push('Enter a proxy domain, such as flags.acme.com.');
    if (!/^[a-z]([a-z0-9-]{0,48}[a-z0-9])?$/.test(c.proxyName)) errors.push('Enter a name of up to 50 lowercase letters, numbers and hyphens that starts with a letter.');
    if (c.type === 'google') {
      if (!/^([a-z0-9.-]+:)?[a-z][a-z0-9-]{4,28}[a-z0-9]$/.test(c.project)) errors.push('Enter a Google Cloud project ID, such as acme-ld-proxy.');
      return errors;
    }
    if (!/^[\w().-]{0,89}[\w()-]$/.test(c.resourceGroup)) errors.push('Enter a resource group name, such as acme-ld-proxy.');
    if (!/^https:\/\/[a-z0-9-]+\.vault\.[a-z.]+\/secrets\/[A-Za-z0-9-]+$/.test(c.secretId)) errors.push('Enter the certificate as a Key Vault secret ID without a version, such as https://acme.vault.azure.net/secrets/flags.');
    if (!/^\/subscriptions\/[0-9a-f-]{36}\/resourceGroups\/[\w().-]+\/providers\/Microsoft\.ManagedIdentity\/userAssignedIdentities\/[\w-]+$/i.test(c.identity)) errors.push("Enter the managed identity's full resource ID, starting with /subscriptions/.");
    return errors;
  }
  if (c.domain && !DOMAIN.test(c.domain)) errors.push('Enter a proxy domain, such as flags.acme.com, or leave it empty.');
  if (c.domain && c.domain.split('.').length < 3 && !c.hostedZone) {
    errors.push(`Use a subdomain, such as flags.${c.domain}.`);
  }
  // A CloudFormation stack name must start with a letter and can't contain underscores.
  if (!/^[A-Za-z][A-Za-z0-9-]{0,49}$/.test(c.name)) errors.push('Enter a name of up to 50 letters, numbers and hyphens that starts with a letter.');
  if (!PRICE_CLASSES.includes(c.priceClass)) errors.push('Choose a price class.');
  if (c.loggingBucket && !/^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$/.test(c.loggingBucket)) errors.push('Enter the log bucket as a bucket name only, without s3://.');
  if (c.hostedZone && !DOMAIN.test(c.hostedZone)) errors.push('Enter a hosted zone, such as acme.com, or leave it empty.');
  else if (c.domain && c.hostedZone && !`.${c.domain}`.endsWith(`.${c.hostedZone}`)) errors.push(`${c.domain} isn't in the hosted zone ${c.hostedZone}.`);
  return errors;
}

export const proxyHost = (c) => c.domain || 'YOUR-DISTRIBUTION.cloudfront.net';

export function deploy(c) {
  return { cloudformation, terraform, google, azure, nginx }[c.type](c);
}

function cloudformation(c) {
  const params = {
    UseCustomDomain: c.domain ? 'true' : 'false',
    ...(c.domain && { DomainName: c.domain }),
    ...(c.domain && c.hostedZone && { HostedZoneName: c.hostedZone }),
    PriceClass: c.priceClass,
    EnableLogging: c.loggingBucket ? 'true' : 'false',
    ...(c.loggingBucket && { LoggingBucket: c.loggingBucket }),
  };
  const query = new URLSearchParams({ templateURL: TEMPLATE_URL, stackName: c.name });
  for (const [k, v] of Object.entries(params)) query.set(`param_${k}`, v);
  return {
    intro: 'Open the stack in the AWS console with your details filled in, or deploy it with the AWS CLI. It takes about 15 to 20 minutes.',
    link: { text: 'Open in AWS console', url: `https://console.aws.amazon.com/cloudformation/home?region=us-east-1#/stacks/create/review?${query}` },
    blocks: [
      {
        title: 'Terminal',
        code: `git clone https://github.com/${REPO}.git
cd cloudfront-reverse-proxy
aws cloudformation deploy \\
  --template-file infrastructure/templates/cloudformation/cloudfront.yaml \\
  --stack-name ${c.name} \\
  --parameter-overrides \\
${Object.entries(params).map(([k, v]) => `    ${k}=${v} \\`).join('\n')}
  --capabilities CAPABILITY_IAM \\
  --region us-east-1`,
      },
      {
        title: 'Get the proxy URL',
        code: `aws cloudformation describe-stacks \\
  --stack-name ${c.name} \\
  --query "Stacks[0].Outputs[?OutputKey=='ProxyURL'].OutputValue" \\
  --output text \\
  --region us-east-1`,
      },
    ],
  };
}

function terraform(c) {
  const inputs = [
    ['name', c.name],
    ['domain_name', c.domain],
    ['hosted_zone_name', c.domain && c.hostedZone],
    ['price_class', c.priceClass],
    ['logging_bucket', c.loggingBucket],
  ].filter(([, v]) => v);
  const width = Math.max(...inputs.map(([k]) => k.length));
  return {
    intro: 'Save this as main.tf in an empty directory, then apply it. For a shared proxy, also set up a remote state backend.',
    blocks: [
      {
        title: 'main.tf',
        code: `terraform {
  required_version = ">= 1.7"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.11, < 7.0"
    }
  }
}

# CloudFront only accepts certificates from us-east-1.
provider "aws" {
  region = "us-east-1"
}

module "proxy" {
  source = "github.com/${REPO}//infrastructure/templates/terraform?ref=${MODULE_VERSION}"

${inputs.map(([k, v]) => `  ${k.padEnd(width)} = "${v}"`).join('\n')}
}

output "proxy_url" {
  value = module.proxy.proxy_url
}`,
      },
      { title: 'Terminal', code: 'terraform init\nterraform apply\nterraform output proxy_url' },
    ],
  };
}

// Google Cloud and Azure: the same main.tf apart from the provider and the module's inputs.
function cloudModule({ folder, source, version, provider, inputs }) {
  const width = Math.max(...inputs.map(([k]) => k.length));
  return {
    title: 'main.tf',
    code: `terraform {
  required_version = ">= 1.7"

  required_providers {
    ${source} = {
      source  = "hashicorp/${source}"
      version = "${version}"
    }
  }
}

provider "${source}" {
  ${provider}
}

module "proxy" {
  source = "github.com/${REPO}//infrastructure/templates/${folder}?ref=${MODULE_VERSION}"

${inputs.map(([k, v]) => `  ${k.padEnd(width)} = "${v}"`).join('\n')}
}

output "proxy_url" {
  value = module.proxy.proxy_url
}

output "dns_records" {
  value = module.proxy.dns_records
}`,
  };
}

const readme = (folder) => ({ text: 'Read the setup guide', url: `https://github.com/${REPO}/tree/main/infrastructure/templates/${folder}#readme` });

function google(c) {
  return {
    intro: "Preview: this module hasn't run on a live Google Cloud project yet, so test it before you send production traffic through it. Save this as main.tf in an empty directory, apply it, then create the DNS records it prints. The setup guide has the roles you need and how to test it.",
    link: readme('google-cloud'),
    blocks: [
      cloudModule({
        folder: 'google-cloud', source: 'google', version: '>= 6.0, < 9.0', provider: `project = "${c.project}"`,
        inputs: [['name', c.proxyName], ['domain_name', c.domain]],
      }),
      {
        title: 'Terminal',
        code: `gcloud services enable compute.googleapis.com certificatemanager.googleapis.com --project ${c.project}
terraform init
terraform apply
terraform output dns_records`,
      },
    ],
  };
}

function azure(c) {
  return {
    intro: "Preview: this module hasn't run on a live Azure subscription yet, so test it before you send production traffic through it. Save this as main.tf in an empty directory, apply it, then create the DNS record it prints. The setup guide has the permissions you need and how to test it.",
    link: readme('azure'),
    blocks: [
      cloudModule({
        folder: 'azure', source: 'azurerm', version: '>= 5.0, < 6.0', provider: 'features {}',
        inputs: [
          ['name', c.proxyName], ['domain_name', c.domain], ['resource_group_name', c.resourceGroup],
          ['key_vault_secret_id', c.secretId], ['identity_id', c.identity],
        ],
      }),
      {
        title: 'Terminal',
        code: `export ARM_SUBSCRIPTION_ID=$(az account show --query id -o tsv)
terraform init
terraform apply
terraform output dns_records`,
      },
    ],
  };
}

function nginx(c) {
  return {
    intro: `Save this as nginx.conf. Put your TLS certificate in certs/fullchain.pem and its private key in certs/privkey.pem, then start nginx. If you don't use Docker, you need nginx 1.27.3 or later.`,
    blocks: [
      { title: 'nginx.conf', code: nginxConf(c) },
      {
        title: 'Terminal',
        code: `docker run -d --name ld-proxy --restart unless-stopped -p 80:80 -p 443:443 \\
  -v "$PWD/nginx.conf:/etc/nginx/nginx.conf:ro" \\
  -v "$PWD/certs:/etc/nginx/certs:ro" \\
  ${NGINX_IMAGE}`,
      },
    ],
  };
}

// Explained and sourced in docs/research/nginx-reverse-proxy.md.
export function nginxConf(c) {
  return `worker_processes auto;
worker_rlimit_nofile 32768;
# error-level lines include the full request URL, which can contain a context.
error_log /dev/stderr crit;

events {
    worker_connections 16384;    # each open stream uses two: SDK side and LaunchDarkly side
}

http {
    resolver ${c.resolver} valid=60s ipv6=off;

    # Each upstream is named after its host, so $proxy_host, SNI and certificate checks use the real name.
    upstream clientsdk.launchdarkly.com    { zone clientsdk 64k;    server clientsdk.launchdarkly.com:443 resolve; }
    upstream clientstream.launchdarkly.com { zone clientstream 64k; server clientstream.launchdarkly.com:443 resolve; }
    upstream events.launchdarkly.com       { zone events 64k;       server events.launchdarkly.com:443 resolve; }
    upstream mobile.launchdarkly.com       { zone mobile 64k;       server mobile.launchdarkly.com:443 resolve; }
    upstream otel.observability.app.launchdarkly.com { zone otel 64k; server otel.observability.app.launchdarkly.com:443 resolve; }
    upstream pub.observability.app.launchdarkly.com  { zone pub 64k;  server pub.observability.app.launchdarkly.com:443 resolve; }

    # Log only the first path segment: URLs contain base64 contexts.
    map $uri $log_path { "~^(?<first>/[^/]*)" $first; }
    log_format ld '$remote_addr [$time_local] $request_method $log_path $status '
                  '$body_bytes_sent $request_time $proxy_host $upstream_status';
    access_log /dev/stdout ld;

    large_client_header_buffers 4 16k;    # GET URLs carry the context; the default is 8k
    client_max_body_size 10m;             # events and session replay

    proxy_http_version 1.1;
    proxy_set_header Host $proxy_host;
    proxy_set_header Connection "";
    proxy_set_header Cookie "";
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_pass_header Date;               # the SDK reads LaunchDarkly's clock from event responses
    proxy_ssl_server_name on;
    proxy_ssl_verify on;
    proxy_ssl_trusted_certificate /etc/ssl/certs/ca-certificates.crt;

    server {
        listen 80;
        server_name ${c.domain};
        return 301 https://$host$request_uri;
    }

    server {
        listen 443 ssl;
        http2 on;
        server_name ${c.domain};
        ssl_certificate     /etc/nginx/certs/fullchain.pem;
        ssl_certificate_key /etc/nginx/certs/privkey.pem;

        # Polling, for web and mobile, with or without the Runtime Delivery Network (RDN)
        location / { proxy_pass https://clientsdk.launchdarkly.com; }

        # Streaming (server-sent events). /sdk/stream is RDN.
        location ~ ^/(eval|ping|meval|mping|sdk/stream)(/|$) {
            proxy_pass https://clientstream.launchdarkly.com;
            proxy_buffering off;
            proxy_read_timeout 360s;      # longer than the SDK's own 5 minute read timeout
        }

        # Events
        location ~ ^/events(/|$) { proxy_pass https://events.launchdarkly.com; }
        location ~ ^/mobile(/|$) { proxy_pass https://mobile.launchdarkly.com; }

        # Observability and session replay (optional)
        location /v1/ { proxy_pass https://otel.observability.app.launchdarkly.com; }
        location /observability {
            rewrite ^/observability/?(.*)$ /$1 break;
            proxy_pass https://pub.observability.app.launchdarkly.com;
        }
    }
}`;
}

export const supportsRdn = (sdk) => sdk !== 'legacy';

export function sdkCode(c, sdk, rdn) {
  const url = `https://${proxyHost(c)}`;
  const context = `{ kind: 'user', key: 'acme-user-1' }`;
  const options = (indent) => [
    `baseUri: '${url}',   // polling`,
    `streamUri: '${url}', // streaming`,
    `eventsUri: '${url}', // events`,
    ...(rdn ? ['dataSystem: {}, // use the Runtime Delivery Network'] : []),
  ].map((line) => indent + line).join('\n');

  if (sdk === 'legacy') {
    return `import { asyncWithLDProvider } from 'launchdarkly-react-client-sdk';

const LDProvider = await asyncWithLDProvider({
  clientSideID: 'your-client-side-id',
  context: ${context},
  options: {
    baseUrl: '${url}',   // polling
    streamUrl: '${url}', // streaming
    eventsUrl: '${url}', // events
  },
});`;
  }
  if (sdk === 'js') {
    return `import { createClient } from '@launchdarkly/js-client-sdk';

const context = ${context};

const client = createClient('your-client-side-id', context, {
${options('  ')}
});

await client.start();`;
  }
  return `import { createLDReactProvider } from '@launchdarkly/react-sdk';

const context = ${context};

export const LDProvider = createLDReactProvider('your-client-side-id', context, {
  ldOptions: {
${options('    ')}
  },
});`;
}

// The requests an SDK sends, and where each one goes.
export function requests(c, sdk, rdn) {
  const id = 'your-client-side-id';
  const context = btoa(JSON.stringify({ kind: 'user', key: 'acme-user-1' })).replace(/=+$/, '');
  return [
    ['Get flags (polling)', 'GET', sdk === 'legacy' ? 'app' : 'clientsdk', rdn ? `/sdk/poll/eval/${context}?auth=${id}` : `/sdk/evalx/${id}/contexts/${context}`],
    ['Listen for flag changes (streaming)', 'GET', 'clientstream', rdn ? `/sdk/stream/eval/${context}?auth=${id}` : `/eval/${id}/${context}`],
    ['Send events', 'POST', 'events', `/events/bulk/${id}`],
  ].map(([name, method, host, path]) => ({
    name,
    // The 3.x SDK polls app by default, but the proxy sends all polling to clientsdk.
    host: `${host === 'app' ? 'clientsdk' : host}.launchdarkly.com`,
    direct: `${method} https://${host}.launchdarkly.com${path}`,
    proxied: `${method} https://${proxyHost(c)}${path}`,
  }));
}
