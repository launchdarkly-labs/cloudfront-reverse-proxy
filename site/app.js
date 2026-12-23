import { validate, deploy, sdkCode, requests, proxyHost, supportsRdn } from './generate.js';

const $ = (selector) => document.querySelector(selector);
const form = $('#config');

function el(tag, props = {}, ...children) {
  const node = Object.assign(document.createElement(tag), props);
  node.append(...children);
  return node;
}

function codeBlock({ title, code }) {
  const button = el('button', { type: 'button', textContent: 'Copy' });
  button.setAttribute('aria-label', `Copy ${title}`);
  button.addEventListener('click', async () => {
    try {
      await navigator.clipboard.writeText(`${code}\n`);
      button.textContent = 'Copied';
    } catch {
      button.textContent = 'Copy failed';
    }
    setTimeout(() => { button.textContent = 'Copy'; }, 2000);
  });
  return el('div', { className: 'code' },
    el('div', {}, title, button),
    el('pre', { tabIndex: 0 }, el('code', { textContent: code })));
}

function row(label, value, className = '') {
  return [el('dt', { textContent: label }), el('dd', { className }, el('code', { textContent: value }))];
}

function rdnNote(sdk, rdn) {
  if (!supportsRdn(sdk)) return ["This SDK version doesn't support the RDN. To use it, upgrade to @launchdarkly/react-sdk 4.2 or later."];
  const docs = el('a', { href: 'https://launchdarkly.com/docs/sdk/features/runtime-delivery-network', textContent: 'Read the docs' });
  return rdn
    ? [el('strong', { textContent: 'RDN on. ' }), 'dataSystem turns it on in the SDK. The proxy configuration stays the same. To send the context in the request body instead of the URL, also set usePost; the proxy supports it. Not available for iOS yet. ', docs]
    : [el('strong', { textContent: 'RDN off, the SDK default. ' }), 'We recommend turning it on, for resiliency and a smaller initial payload. Not available for iOS yet. ', docs];
}

function render() {
  const c = Object.fromEntries([...new FormData(form)].map(([k, v]) => [k, v.trim()]));
  c.type = c.tool === 'terraform' ? c.cloud : c.tool;
  c.domain = c.domain.toLowerCase();
  c.hostedZone = c.hostedZone.toLowerCase();

  for (const node of document.querySelectorAll('[data-for]')) {
    node.hidden = !node.dataset.for.split(' ').includes(c.type);
  }

  const errors = validate(c);
  $('#errors').textContent = errors.join('\n');
  $('#results').hidden = errors.length > 0;
  if (errors.length) return;

  const { intro, link, blocks } = deploy(c);
  $('#deploy').replaceChildren(
    el('p', { textContent: intro }),
    ...(link ? [el('a', { className: 'button', href: link.url, target: '_blank', rel: 'noopener', textContent: link.text })] : []),
    ...blocks.map(codeBlock));

  const sdk = $('#sdk').value;
  $('#rdn').hidden = !supportsRdn(sdk);
  const rdn = supportsRdn(sdk) && $('#rdn [value=on]').checked;
  $('#rdn-note').replaceChildren(...rdnNote(sdk, rdn));
  $('#sdk-code').replaceChildren(codeBlock({ title: 'SDK configuration', code: sdkCode(c, sdk, rdn) }));

  $('#flow').replaceChildren(el('ol', {}, ...requests(c, sdk, rdn).map((r) => el('li', {},
    el('strong', { textContent: r.name }),
    el('dl', {},
      ...row('Without the proxy', r.direct),
      ...row('With the proxy', r.proxied, 'via'),
      ...row('Proxy forwards to', r.host))))));
  for (const node of document.querySelectorAll('.proxy-host')) node.textContent = proxyHost(c);
}

form.addEventListener('input', render);
form.addEventListener('submit', (event) => event.preventDefault());
$('#sdk').addEventListener('change', render);
$('#rdn').addEventListener('change', render);
render();
