// Checks the setup page's output against the templates in this repo: node --test tests/site/
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { validate, deploy, sdkCode, requests, nginxConf, PRICE_CLASSES, TEMPLATE_URL, MODULE_VERSION } from '../../site/generate.js';

const read = (path) => readFileSync(new URL(`../../${path}`, import.meta.url), 'utf8');
const template = read('infrastructure/templates/cloudformation/cloudfront.yaml');
const module = read('infrastructure/templates/terraform/main.tf');
const variables = read('infrastructure/templates/terraform/variables.tf');

const acme = {
  type: 'cloudformation', domain: 'flags.acme.com', name: 'ld-cloudfront-proxy', priceClass: 'PriceClass_100',
  loggingBucket: 'acme-logs', hostedZone: 'acme.com', resolver: '1.1.1.1',
  proxyName: 'ld-proxy', project: 'acme-ld-proxy', resourceGroup: 'acme-ld-proxy', secretId: 'https://acme.vault.azure.net/secrets/flags',
  identity: '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/acme-ld-proxy/providers/Microsoft.ManagedIdentity/userAssignedIdentities/ld-proxy',
};
const code = (c) => deploy(c).blocks.map((b) => b.code).join('\n');

test('the default Acme details are valid for every proxy', () => {
  for (const type of ['cloudformation', 'terraform', 'google', 'azure', 'nginx']) assert.deepEqual(validate({ ...acme, type }), []);
  // The zone apex works when its hosted zone is given.
  for (const type of ['cloudformation', 'terraform']) assert.deepEqual(validate({ ...acme, type, domain: 'acme.com' }), []);
});

test('unsafe or malformed values are rejected', () => {
  const bad = [
    { domain: 'flags.acme.com; rm -rf /' }, { domain: 'https://flags.acme.com' }, { domain: 'acme.com', hostedZone: '' },
    { name: 'a$(id)' }, { name: '' }, { priceClass: 'x' }, { loggingBucket: 's3://acme-logs' },
    { hostedZone: '"${x}"' }, { hostedZone: 'other.com' },
    { type: 'google', domain: '' }, { type: 'google', project: 'acme; ls' }, { type: 'google', proxyName: 'LD_Proxy' },
    { type: 'azure', domain: '' }, { type: 'azure', resourceGroup: 'a"b' }, { type: 'azure', identity: 'ld-proxy' },
    { type: 'azure', secretId: 'https://acme.vault.azure.net/secrets/flags/0123456789abcdef' },
    { type: 'nginx', domain: '' }, { type: 'nginx', resolver: '1.1.1.1; }' }, { type: 'nginx', resolver: '1.1.1.999' },
  ];
  for (const change of bad) assert.notDeepEqual(validate({ ...acme, ...change }), [], JSON.stringify(change));
});

test('CloudFormation output only uses parameters the template has', () => {
  const parameters = template.split('\nParameters:')[1].split('\nConditions:')[0];
  const used = [...code(acme).matchAll(/^ {4}(\w+)=/gm)].map((m) => m[1]);
  assert.equal(used.length, 6);
  for (const name of used) assert.match(parameters, new RegExp(`^  ${name}:`, 'm'));
  const query = new URLSearchParams(deploy(acme).link.url.split('/review?')[1]);
  for (const name of used) assert.ok(query.has(`param_${name}`), name);
  assert.match(template, /^  ProxyURL:/m);
  assert.ok(read('README.md').includes(TEMPLATE_URL));
});

test('Terraform output only uses variables the module has', () => {
  const used = [...code({ ...acme, type: 'terraform' }).matchAll(/^  (\w+) += "(?!>=|us-east-1|github)/gm)].map((m) => m[1]);
  assert.deepEqual(used, ['name', 'domain_name', 'hosted_zone_name', 'price_class', 'logging_bucket']);
  for (const name of used) assert.ok(variables.includes(`variable "${name}"`), name);
});

test('Google Cloud and Azure output matches their modules', () => {
  for (const [type, folder, provider] of [['google', 'google-cloud', 'google'], ['azure', 'azure', 'azurerm']]) {
    const main = deploy({ ...acme, type }).blocks[0].code;
    const inputs = read(`infrastructure/templates/${folder}/variables.tf`);
    const declared = [...inputs.matchAll(/variable "(\w+)" \{([\s\S]*?)\n\}/g)].map(([, name, body]) => ({ name, required: !/^  default /m.test(body) }));
    const used = [...main.split('module "proxy"')[1].split('\n}')[0].matchAll(/^  (\w+) +=/gm)].map((m) => m[1]).filter((k) => k !== 'source');
    for (const name of used) assert.ok(declared.some((d) => d.name === name), `${folder} has no ${name}`);
    for (const d of declared.filter((x) => x.required)) assert.ok(used.includes(d.name), `${folder} needs ${d.name}`);
    assert.ok(main.includes(`//infrastructure/templates/${folder}?ref=${MODULE_VERSION}"`));
    assert.ok(main.includes(read(`infrastructure/templates/${folder}/versions.tf`).match(new RegExp(`hashicorp/${provider}"\\s+version = "([^"]+)"`))[1]));
    for (const output of ['proxy_url', 'dns_records']) assert.ok(read(`infrastructure/templates/${folder}/outputs.tf`).includes(`output "${output}"`));
  }
});

test('the page offers every proxy, with valid defaults', () => {
  const html = read('site/index.html');
  for (const tool of ['cloudformation', 'terraform', 'nginx']) assert.ok(html.includes(`name="tool" value="${tool}"`), tool);
  for (const cloud of ['terraform', 'google', 'azure']) assert.ok(html.includes(`name="cloud" value="${cloud}"`), cloud);
  for (const field of ['proxyName', 'project', 'resourceGroup', 'secretId', 'identity']) assert.ok(html.includes(`name="${field}" value="${acme[field]}"`), field);
});

test('the Terraform example uses the version in the templates', () => {
  assert.ok(template.includes(`Version: '${MODULE_VERSION.slice(1)}'`));
});

test('price classes match the templates', () => {
  for (const value of PRICE_CLASSES) {
    assert.ok(template.includes(value) && variables.includes(value), value);
    assert.ok(read('site/index.html').includes(`value="${value}"`), value);
  }
});

test('the custom domain is optional for CloudFront', () => {
  const c = { ...acme, domain: '', loggingBucket: '' };
  assert.deepEqual(validate(c), []);
  assert.match(code(c), /UseCustomDomain=false/);
  assert.doesNotMatch(code(c), /DomainName|HostedZoneName|LoggingBucket/);
  assert.match(sdkCode(c, 'js', false), /cloudfront\.net/);
});

test('every SDK example sends polling, streaming and events to the proxy', () => {
  for (const sdk of ['react', 'js', 'legacy']) {
    assert.equal(sdkCode(acme, sdk, false).match(/https:\/\/flags\.acme\.com'/g).length, 3, sdk);
  }
});

test('the RDN is opt-in, and changes the request paths', () => {
  for (const sdk of ['react', 'js']) {
    assert.doesNotMatch(sdkCode(acme, sdk, false), /dataSystem/);
    assert.match(sdkCode(acme, sdk, true), /dataSystem: \{\}/);
  }
  assert.doesNotMatch(sdkCode(acme, 'legacy', true), /dataSystem/);
  const [poll, stream] = requests(acme, 'react', true);
  assert.match(poll.direct, /clientsdk\.launchdarkly\.com\/sdk\/poll\/eval\//);
  assert.match(stream.direct, /clientstream\.launchdarkly\.com\/sdk\/stream\/eval\//);
});

test('proxied requests never name a LaunchDarkly host', () => {
  for (const rdn of [true, false]) {
    for (const r of requests(acme, 'react', rdn)) assert.match(r.proxied, /^(GET|POST) https:\/\/flags\.acme\.com\//);
  }
});

test('nginx reaches every LaunchDarkly host the examples use', () => {
  for (const r of requests(acme, 'react', true)) assert.ok(nginxConf(acme).includes(`proxy_pass https://${r.host};`), r.host);
});

test('CloudFormation and Terraform send the same paths to the same LaunchDarkly hosts', () => {
  const routes = (source, path, origins) => {
    const hosts = Object.fromEntries([...source.matchAll(origins)].map((m) => [m[1], m[2]]));
    return [...source.matchAll(path)].map((m) => [m[1], hosts[m[2]]]);
  };
  const cloudformation = routes(template, /PathPattern: "([^"]+)"\n\s+TargetOriginId: (\w+)/g, /- Id: (\w+)\n\s+DomainName: (\S+)/g);
  const terraform = routes(module, /path = "([^"]+)", origin = "(\w+)"/g, /(\w+) += \{ domain = "([^"]+)"/g);
  assert.deepEqual(cloudformation, terraform);

  // The page's examples must reach the host it says they do. First match wins, as in CloudFront.
  for (const rdn of [true, false]) {
    for (const r of requests(acme, 'react', rdn)) {
      const path = new URL(r.proxied.split(' ')[1]).pathname;
      const [, host] = terraform.find(([pattern]) => (pattern.endsWith('*') ? path.startsWith(pattern.slice(0, -1)) : path === pattern));
      assert.equal(host, r.host, path);
    }
  }
});
