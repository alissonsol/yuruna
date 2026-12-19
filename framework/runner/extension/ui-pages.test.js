// LICENSEURI https://yuruna.link/license
// Copyright (c) 2019-2026 by Alisson Sol et al.
// GUID: 427ca31b-5c50-48a7-98b1-d8ecd145303e
/*
  Every page of every extension service UI, loaded the way a browser loads it:
  the SDK's shared runtime, then the service's common.js, then the page's own
  script -- against a DOM stub built from that page's OWN ids. Run:
  node ui-pages.test.js (exit 0 = pass).

  This exists because the two failures it checks are invisible from the server
  side. A daemon serves the same bytes whether or not the browser can run them,
  so every Go test passes while the page renders as a shell: the header bar
  paints from static markup, the menu never opens because the script that wires
  it never ran, and every table stays empty because the rows are built in
  script. Nothing short of executing the scripts against real page ids
  distinguishes that from a working page.

  What this does NOT check is that a supported browser can parse these files.
  node is its own engine with its own syntax support, so a page passing here
  says the behavior is right, not that the engines the project supports accept
  the source. Nothing in this repository proves that half; it is read off the
  language level the assets are written to.

  So each page is asserted to:
    - load all three scripts without throwing, and without leaving a rejected
      promise behind;
    - open its menu when the menu button is clicked (the panel ships hidden and
      is revealed only by script);
    - fill its main region -- the rows of its table, the cards of the board --
      from the data its endpoints returned.

  The fetch stub answers every route these pages read with one plausible record,
  so "the table filled" means the render path ran end to end rather than that it
  short-circuited on an empty list.
*/
'use strict';
const fs = require('fs');
const vm = require('vm');
const assert = require('assert');
const path = require('path');

const EXT = __dirname;
const CORE = path.join(EXT, 'extension-sdk', 'webui', 'assets', 'yuruna.core.js');
const localeManifest=JSON.parse(fs.readFileSync(path.join(EXT, '../../localization/locale-manifest.json'),'utf8'));
const deliveredLocales=Object.keys(localeManifest.locales).filter(tag=>['supported','pseudo'].includes(localeManifest.locales[tag].status));

function webDir(service) {
  return path.join(EXT, service, 'server', 'internal', 'httpsrv', 'web');
}

// --- REGION: Pages and required content
const PAGES = [
  { service: 'pool-control-service', file: 'board.html', fills: 'cards', reveals: 'board' },
  { service: 'pool-control-service', file: 'hosts.html', fills: 'host-rows' },
  { service: 'pool-control-service', file: 'pools.html', fills: 'pool-rows' },
  { service: 'pool-control-service', file: 'scan.html', fills: 'host-rows' },
  { service: 'pool-control-service', file: 'diagnostics.html', fills: 'check-rows' },
  { service: 'stash-service', file: 'index.html', fills: 'rows' },
  { service: 'stash-service', file: 'stash.html', fills: 'detail' },
  { service: 'stash-service', file: 'new.html' },
  { service: 'download-agent-service', file: 'index.html', fills: 'image-rows' },
  { service: 'download-agent-service', file: 'diagnostics.html', fills: 'error-rows' },
];

// --- REGION: Fetch fixtures
const HOST = '426d17ef0b88426b922180dad1a9e921';

// One record per collection, so a filled region proves the row-building path
// ran rather than that an empty list was rendered as an empty list.
const ROUTES = [
  ['/api/hostinfo', { ok: true, version: '1.2.3', localHostId: HOST, serverIps: '10.0.0.2', goBaseUrl: 'http://agg.test' }],
  ['/api/session', { ok: true, authed: true, labToken: true, configured: true }],
  ['/api/unlock-proof', { ok: true }],
  ['/api/login', { ok: true }],
  ['/api/state', {
    ok: true,
    pools: [{ poolID: 'default', poolGuid: HOST, displayName: 'Default', members: [HOST], configuredState: 'run', repositories: { frameworkUrl: 'https://f.test', projectUrl: 'https://p.test' } }]
  }],
  ['/api/board', {
    ok: true,
    cards: [{ poolID: 'default', displayName: 'Default', hostsTotal: 2, hostsReporting: 2, successPct: 100, total: 9, failed: 0, degraded: 2, quarantinedGuestCount: 3, frameworkUrl: 'https://f.test', projectUrl: 'https://p.test', blocked: [] }]
  }],
  ['/api/pool/host-control', { ok: true, pools: { default: { state: 'ready', hosts: [{ hostID: HOST, ok: true, state: 'ready' }] } } }],
  ['/api/hosts/facts', { ok: true, hosts: {} }],
  ['/api/hosts', {
    ok: true, pools: ['default'], targetPoolID: 'default', hostnamesVisible: true,
    hosts: [{ hostID: HOST, hostname: 'box', type: 'kvm', pool: 'default', control: 'ready', access: 'ok' }]
  }],
  ['/api/scan', {
    ok: true, defaultCidr: '192.168.7.0/24', maxAddresses: 1024, port: 8080, sweepSeconds: 300,
    scan: { running: false, cidr: '192.168.7.0/24', done: 254, total: 254, found: [], alreadyMonitored: 1, startedUtc: '2026-08-22T00:00:00Z', finishedUtc: '2026-08-22T00:01:00Z' },
    hosts: [{ address: '192.168.7.5', hostID: HOST, hostname: 'box', hostPlatform: 'kvm', baseUrl: 'http://192.168.7.5:8080', firstSeenUtc: '2026-08-22T00:00:00Z', lastSeenUtc: '2026-08-22T00:01:00Z' }]
  }],
  ['/api/diagnostics', {
    ok: true, version: '1.2.3', go: 'go1.25', collectedAt: '2026-08-22T00:00:00Z',
    checks: [{ name: 'configuration-read', ok: true, detail: 'fine', hint: '' }],
    configurationProbe: { argv: ['pwsh'], exitCode: 0, duration: '1s', stdout: '', stderr: '' },
    environment: {}, runtime: { os: 'linux', arch: 'amd64', pid: 1 }
  }],
  ['/api/v1/status', { ok: true, autoSeed: true, bestEffort: [{ imageKey: 'guest.windows.11', available: true }], totals: { bytes: 1024, images: 1, currentBytes: 1024 } }],
  ['/api/v1/images', {
    ok: true, asOfUtc: '2026-08-22T00:00:00Z', poolAvailable: true,
    totals: { images: 1, bytes: 1024, currentBytes: 1024, previousBytes: 0, byHostType: { kvm: 1024 } },
    images: [{ imageKey: 'guest.ubuntu.server.26', hostPlatform: 'kvm', arch: 'amd64', variant: 'server', state: 'fresh', supported: true, generation: 'g1', upstreamFilename: 'x.img', currentBytes: 1024, previousBytes: 0, checksumVerdict: 'match', sourceUrl: 'https://s.test/x.img', lastVerifiedAt: '2026-08-22T00:00:00Z', secondsToExpiry: 3600 }]
  }],
  ['/api/v1/diagnostics', {
    ok: true,
    diagnostics: {
      asOfUtc: '2026-08-22T00:00:00Z', os: 'linux', goos: 'linux', goarch: 'amd64', poolAvailable: true,
      bestEffort: [{ imageKey: 'guest.windows.11', available: true }],
      rememberedFailures: [{ arch: 'arm64', error: 'Sentinel refused', expiresUtc: '2026-08-22T01:00:00Z' }],
      interpreter: { version: '7.4', resolvedPath: '/usr/bin/pwsh' },
      script: { sha256: 'abc123def456', path: '/opt/fido.ps1', sizeBytes: 10 },
      recentErrors: [{ key: 'k', error: 'e', atUtc: '2026-08-22T00:00:00Z' }],
      lastFidoAttempt: null
    }
  }],
  ['/api/stashes', {
    ok: true, total: 1,
    stashes: [{ id: 'aaa', local: true, hostID: HOST, permalink: '/s/' + HOST + '/2026/08/22/aaa', originalFilename: 'a.txt', username: 'u', sizeBytes: 10, createdAt: '2026-08-22T00:00:00Z', status: 'complete', contentClass: 'text' }]
  }],
];

// The stash detail page reads /api/stashes/<host>/<y>/<m>/<d>/<id>, which is a
// prefix of the list route above, so it is matched after the exact ones.
const STASH_DETAIL = {
  ok: true, inlineTextCap: 1024,
  stash: {
    id: 'aaa', local: true, hostID: HOST, permalink: '/s/' + HOST + '/2026/08/22/aaa',
    originalFilename: 'a.txt', username: 'u', sizeBytes: 10, createdAt: '2026-08-22T00:00:00Z',
    status: 'complete', contentClass: 'other', mimeType: 'application/octet-stream', source: 'web'
  }
};

function bodyFor(url, state) {
  const p = String(url).split('?')[0];
  for (const [route, body] of ROUTES) {
    if (p === route) {
      const copy = JSON.parse(JSON.stringify(body));
      if (state === 'slow-storage' && route === '/api/v1/images') copy.catalogPendingSeconds = 17;
      if (state === 'first-scan' && route === '/api/v1/images') {
        return {ok: false, reason: 'catalog-pending', error: 'Reading the image catalog from storage.'};
      }
      if (state === 'shared-images' && route === '/api/v1/images') {
        copy.agent = {imagesMode: 'nas', poolAvailable: true};
        copy.images[0].refreshInFlight = true;
        copy.images[0].backupEligibleAt = '2026-08-22T03:00:00Z';
        copy.images[0].previousBytes = 512;
      }
      if (state === 'image-timing' && route === '/api/v1/images') {
        const base = copy.images[0];
        copy.images = [
          {...base, state: 'downloading', refreshInFlight: true, phase: 'verifying', phaseElapsedMs: 35000,
            queueDurationMs: 35000, bytesTotal: 8192},
          {...base, hashPhase: 'verifying', hashDurationMs: 64000, hashBytes: 1048576, queueDurationMs: 900,
            adoptionHashDurationMs: 42000, hashCompletedAt: '2026-08-22T00:02:00Z'},
          {...base, hashPhase: 'adopting', hashDurationMs: 0, hashBytes: 4096, adoptionHashDurationMs: 0},
          base
        ];
      }
      if (state === 'empty') {
        for (const name of ['pools', 'hosts', 'cards', 'images', 'stashes', 'checks']) if (Array.isArray(copy[name])) copy[name] = [];
        if (copy.diagnostics) copy.diagnostics.recentErrors = [];
        if (copy.total) copy.total = 0;
      }
      if (state === 'hostile') {
        const attack = 'cafe\u0301-茶-😀-عربي-\u2069\u202e<img onerror=alert(1)>.txt';
        for (const rows of ['hosts', 'images', 'stashes', 'pools', 'cards']) {
          if (Array.isArray(copy[rows])) copy[rows].forEach(row => { if (!row || typeof row !== 'object') return; row.hostname=attack; row.originalFilename=attack; row.displayName=attack; });
        }
        if (Array.isArray(copy.images)) copy.images.forEach(row => {
          row.state = 'failed';
          row.lastError = 'origin https://fixture.test/<img onerror=alert(1)>/茶: HEAD reported 4096 byte(s), the download produced 7';
          row.lastErrorCode = 'download.refresh_size_mismatch';
          row.lastErrorArguments = {url: 'https://fixture.test/<img onerror=alert(1)>/茶', expected: 4096, actual: 7};
        });
      }
      return copy;
    }
  }
  if (p.indexOf('/api/stashes/') === 0) { return STASH_DETAIL; }
  return { ok: true };
}

// --- REGION: makeText
function makeText(s) { return { nodeType: 3, textContent: String(s), parentNode: null, children: [] }; }

// --- REGION: makeEl
function makeEl(tag) {
  const el = {
    nodeType: 1,
    tagName: String(tag || 'div').toUpperCase(),
    className: '', textContent: '', title: '', value: '', href: '', protocol: 'https:',
    checked: false, disabled: false, indeterminate: false, hidden: false, selected: false,
    rows: 1, tabIndex: -1, style: {}, attrs: {}, children: [], parentNode: null, listeners: {},
    files: { length: 0 },
    get firstChild() { return this.children[0] || null; },
    get firstElementChild() { return this.children.filter((c) => c.nodeType === 1)[0] || null; },
    get lastElementChild() { const e = this.children.filter((c) => c.nodeType === 1); return e[e.length - 1] || null; },
    setAttribute(k, v) { this.attrs[k] = String(v); if (k === 'disabled') { this.disabled = true; } },
    getAttribute(k) { return Object.prototype.hasOwnProperty.call(this.attrs, k) ? this.attrs[k] : null; },
    removeAttribute(k) { delete this.attrs[k]; },
    hasAttribute(k) { return Object.prototype.hasOwnProperty.call(this.attrs, k); },
    addEventListener(type, fn) { (this.listeners[type] = this.listeners[type] || []).push(fn); },
    removeEventListener() {},
    focus() {}, select() {}, scrollIntoView() {},
    appendChild(kid) {
      const node = (kid && kid.nodeType) ? kid : makeText(kid);
      node.parentNode = this;
      this.children.push(node);
      return node;
    },
    insertBefore(kid, ref) {
      const i = this.children.indexOf(ref);
      kid.parentNode = this;
      this.children.splice(i < 0 ? 0 : i, 0, kid);
      return kid;
    },
    removeChild(kid) {
      const i = this.children.indexOf(kid);
      if (i >= 0) { this.children.splice(i, 1); }
      kid.parentNode = null;
      return kid;
    },
    contains(node) {
      if (!node) { return false; }
      if (node === this) { return true; }
      return this.children.some((c) => c.nodeType === 1 && c.contains(node));
    },
    closest() { return null; },
    querySelector() { return null; },
    querySelectorAll() { return []; },
  };
  return el;
}

// Every id the page's own markup declares. Anything else resolves to null,
// which is how a page's optional furniture stays inert under the stub -- and
// how a script that reaches for an element the page does not have is caught.
function idsIn(html) {
  const out = [];
  const re = /\bid="([^"]+)"/g;
  let m;
  while ((m = re.exec(html)) !== null) { out.push(m[1]); }
  return out;
}

function scriptsIn(html) {
  const out = [];
  const re = /<script src="\/assets\/([^"]+)"><\/script>/g;
  let m;
  while ((m = re.exec(html)) !== null) { out.push(m[1]); }
  return out;
}

// Track real callbacks so an idle fixture does not wait through unused timer turns.
function createTimerQueue() {
  const pending = new Set();
  let activity = 0;
  return {
    setTimeout(fn) {
      activity++;
      const timer = setTimeout(function () {
        pending.delete(timer);
        activity++;
        fn.call(this);
      }, 0);
      pending.add(timer);
      return timer;
    },
    clearTimeout(timer) {
      if (pending.delete(timer)) activity++;
      clearTimeout(timer);
    },
    async settle(maxTurns = 25) {
      let quiet = 0;
      for (let turn = 0; turn < maxTurns; turn++) {
        const before = activity;
        await new Promise(resolve => setTimeout(resolve, 0));
        // Two quiet turns let initial promises and I/O enqueue their callbacks.
        quiet = pending.size === 0 && activity === before ? quiet + 1 : 0;
        if (quiet === 2) return;
      }
    },
  };
}

// --- REGION: Page checks
function runPage(page, locale, capabilityOff, state, options) {
  state = state || 'data';
  locale = locale || 'en-US';
  const dir = webDir(page.service);
  const html = fs.readFileSync(path.join(dir, page.file), 'utf8');
  const scripts = scriptsIn(html);
  assert.ok(scripts.length >= 2, `${page.service}/${page.file}: expected the runtime and at least one page script`);
  assert.strictEqual(scripts[0], 'yuruna.core.js',
    `${page.service}/${page.file}: the shared runtime must load first; it defines Y, which every page script calls`);

  const byId = {};
  for (const id of idsIn(html)) { byId[id] = makeEl('div'); }
  const body = makeEl('body');
  const documentElement = makeEl('html');
  documentElement.setAttribute('lang', locale);
  const failures = [];
  // Document-level listeners are captured rather than dropped: these scripts sit
  // at the end of <body>, so the document is still parsing when they run and
  // several of them do their first read from DOMContentLoaded. A stub that
  // swallowed that listener would report an empty table as the page's fault.
  const docListeners = {};
  const timers = createTimerQueue();
  const box = {
    performance: require('perf_hooks').performance,
    console: { log() {}, warn(message) { if (/Yuruna i18n:/.test(message)) failures.push(String(message)); }, error() {} },
    JSON, Math, Date, Number, String, Object, Array, RegExp, Promise, isNaN, parseInt, parseFloat,
    encodeURIComponent, decodeURIComponent,
    setTimeout: timers.setTimeout,
    clearTimeout: timers.clearTimeout,
    setInterval: () => 0,
    clearInterval() {},
    localStorage: { getItem: () => null, setItem() {}, removeItem() {} },
    location: { origin: 'https://svc.test', href: '', hash: '', pathname: '/s/' + HOST + '/2026/08/22/aaa', search: '', reload() {} },
    history: { replaceState() {} },
    addEventListener() {}, removeEventListener() {},
    navigator: { userAgent: 'baseline fixture' },
    YurunaMeasureRenders: true,
    confirm: () => true,
    alert() {},
    FormData: function () {},
    // The genuine constructor rather than a stub: Y.api puts the signal on
    // every request and aborts it when the bound expires, so a shape that only
    // answers `new` would let a broken bound pass here.
    AbortController,
    fetch(url) {
      if (state === 'error') return Promise.reject(new Error('Fixture transport refused'));
      const payload = bodyFor(url, state);
      return Promise.resolve({
        ok: true, status: 200, statusText: 'OK',
        json: () => Promise.resolve(payload),
        text: () => Promise.resolve(''),
      });
    },
    document: {
      // 'loading', because that is what it is while a script at the end of
      // <body> runs -- and it is the branch the runtime takes to defer its
      // chrome wiring.
      readyState: 'loading', hidden: false, title: 't', body, documentElement,
      activeElement: null,
      createElement: makeEl,
      createTextNode: makeText,
      getElementById: (id) => byId[id] || null,
      querySelector: () => null,
      querySelectorAll: () => [],
      addEventListener(type, fn) { (docListeners[type] = docListeners[type] || []).push(fn); },
      removeEventListener(type, fn) {
        const list = docListeners[type] || [];
        const i = list.indexOf(fn);
        if (i >= 0) { list.splice(i, 1); }
      },
    },
  };
  box.window = box;
  box.globalThis = box;
  // Capability off is the page with its optional text machinery withheld: no
  // Intl, no String.prototype.normalize. Everything the pages print -- numbers,
  // dates, plurals, sort keys, folded search text -- then has to come from the
  // compiled formatting kernel, which is the only way PowerShell, Go and the
  // browser produce the same bytes for the same value. A page that quietly fell
  // back to the engine's own formatters would pass a render check here and
  // disagree with the other two runtimes in the field.
  //
  // Transport is not part of this: fetch and AbortController are carried by
  // every browser the UI supports and Y.api uses both on every call, so
  // withholding them would model a browser that does not exist and would only
  // measure the stub standing in for it.
  if (capabilityOff) {
    box.Intl = undefined;
    // Dropped rather than overwritten, so the context falls back to its own
    // String intrinsic. Editing the one passed in here would reach through to
    // this process and strip normalize from the test runner itself.
    delete box.String;
  }
  vm.createContext(box);
  if (capabilityOff) vm.runInContext('String.prototype.normalize = undefined;', box);

  for (const name of scripts) {
    const file = name === 'yuruna.core.js' ? CORE : path.join(dir, 'assets', name);
    try {
      if (options && options.beforePage && name !== 'yuruna.core.js' && name !== 'common.js') options.beforePage(box, byId);
      vm.runInContext(fs.readFileSync(file, 'utf8'), box, { filename: name });
      if (name === 'common.js' && locale !== 'en-US') {
        const domain = { 'pool-control-service': 'pool', 'stash-service': 'stash', 'download-agent-service': 'download' }[page.service];
        const combined = ['status', domain].map(d => fs.readFileSync(path.join(EXT, '..', '..', 'localization', 'generated', 'browser', locale + '.' + d + '.js'), 'utf8')).join('\n');
        vm.runInContext(combined, box, { filename: 'selected-locale.js' });
      }
    } catch (e) {
      failures.push(`${page.service}/${page.file}: ${name} threw at load -- ${e && e.message}`);
    }
  }
  // The parser finishing, which is what releases every deferred first read.
  box.document.readyState = 'complete';
  for (const fn of (docListeners.DOMContentLoaded || []).slice()) {
    try { fn({ type: 'DOMContentLoaded' }); } catch (e) {
      failures.push(`${page.service}/${page.file}: DOMContentLoaded threw -- ${e && e.message}`);
    }
  }

  return { box, byId, body, failures, settle: timers.settle };
}

// --- REGION: fire
function fire(el, type) {
  const ev = {
    type, currentTarget: el, target: el, key: '', keyCode: 0,
    preventDefault() {}, stopPropagation() {},
  };
  for (const fn of (el.listeners[type] || [])) { fn(ev); }
}


async function checkTimerQueue() {
  const timers = createTimerQueue();
  const callbacks = [];
  const canceled = timers.setTimeout(() => callbacks.push('canceled'));
  timers.clearTimeout(canceled);
  setImmediate(() => timers.setTimeout(() => {
    callbacks.push('outer');
    Promise.resolve().then(() => timers.setTimeout(() => callbacks.push('nested')));
  }));
  await timers.settle();
  assert.deepStrictEqual(callbacks, ['outer', 'nested'], 'settling waits for nested real callbacks and honors cancellation');
}

async function checkSharedImagesPage(page) {
  const fixture = runPage(page, 'en-US', true, 'shared-images');
  await fixture.settle();
  assert.deepStrictEqual(fixture.failures, [], 'shared download page must render');
  assert.strictEqual(fixture.byId['ag-lease-card'].hidden, true, 'shared mode has no store-wide lease');
  const labels = [];
  function visit(node) {
    if (node.textContent) labels.push(node.textContent);
    (node.children || []).forEach(visit);
  }
  visit(fixture.byId['image-rows']);
  const t = fixture.box.YurunaI18n.t;
  const cutoff = bodyFor('/api/v1/images', 'shared-images').images[0].backupEligibleAt;
  assert.ok(labels.includes(t('download.backup_eligible_at', {time: fixture.box.Y.stamp(cutoff)})), 'shared mode shows the backup cutoff');
  assert.ok(labels.includes(t('download.force_refresh')), 'shared mode still allows refresh');
  assert.ok(!labels.includes(t('download.delete')), 'shared mode has no Delete action');
  assert.ok(!labels.includes(t('download.prune_previous')), 'shared mode has no Prune action');
}

async function checkImageTiming(page) {
  function labels(node) {
    return [node.textContent || ''].concat((node.children || []).map(labels)).join(' ');
  }
  for (const locale of deliveredLocales) {
    const {box, byId, failures, settle} = runPage(page, locale, true, 'image-timing');
    await settle();
    assert.deepStrictEqual(failures, []);
    const rows = byId['image-rows'].children;
    const waiting = labels(rows[0]);
    const [shared, local, unmeasured] = rows.slice(1).map(row => labels(row.children[6]));
    const Y = box.Y;
    const queue = box.YurunaI18n.t('download.verification_queue');
    assert.ok(waiting.includes(Y.displayState('verifying') + ' ' + Y.duration(35)), locale + ' live phase duration');
    assert.ok(waiting.includes(queue + ' ' + Y.duration(35)), locale + ' live queue duration');
    assert.ok(!waiting.includes('NaN') && !waiting.includes('SHA-256'), 'no bytes have been hashed yet');
    assert.ok(shared.includes(queue + ' 900 ms'), locale + ' completed queue duration');
    assert.ok(shared.includes(Y.displayState('adopting') + ' ' + Y.duration(42)), locale + ' manual source hash time');
    assert.ok(shared.includes(Y.displayState('verifying') + ' ' + Y.duration(64)), locale + ' shared readback time');
    assert.ok(shared.includes(Y.stamp('2026-08-22T00:02:00Z')), locale + ' original measurement time');
    assert.ok(shared.includes(Y.bytes(1048576)) && shared.includes(Y.bytes(1048576 / 64) + '/s'));
    assert.strictEqual(local.split(Y.displayState('adopting')).length, 2, 'one local hash, no duplicate readback');
    assert.ok(local.includes('0 ms') && !local.includes('/s') && !local.includes('Infinity'));
    assert.ok(!unmeasured.includes('SHA-256') && !unmeasured.includes(queue), 'no fabricated sample');
  }
}

async function checkSlowCatalog(page) {
  const first = runPage(page, 'en-US', true, 'first-scan');
  await first.settle();
  assert.strictEqual(first.byId.notice.className, 'notice warn', 'a pending first scan is retried');
  assert.ok(first.byId.notice.textContent.includes('image catalog'));
  assert.strictEqual(first.byId['image-rows'].children.length, 0, 'do not claim the pool is empty');
  for (const locale of deliveredLocales) {
    const {box, byId, failures, settle} = runPage(page, locale, true, 'slow-storage');
    await settle();
    assert.ok(byId['image-rows'].children.length > 0, 'keep the last completed catalog visible');
    assert.strictEqual(byId.notice.className, 'notice warn');
    const time = box.Y.stamp(bodyFor('/api/v1/images', 'slow-storage').asOfUtc);
    assert.strictEqual(byId.notice.textContent, box.YurunaI18n.t('download.catalog_refresh_pending', {seconds: 17, time}));
    box.fetch = url => Promise.resolve({ok: true, status: 200, json: () => Promise.resolve(bodyFor(url, 'data'))});
    fire(byId['refresh-view'], 'click');
    await settle();
    assert.strictEqual(byId.notice.textContent, '', 'the next complete catalog clears the delay notice');
    assert.deepStrictEqual(failures, []);
  }
}

// --- REGION: Test run
async function runMatrix() {
  const problems = [];
  let menusOpened = 0;
  let regionsFilled = 0;

  const states = ['data', 'empty', 'error', 'hostile'];
  const selectedPages = PAGES.filter(page => !process.env.YURUNA_UI_DOMAIN || page.service.indexOf(process.env.YURUNA_UI_DOMAIN) === 0);
  assert.ok(selectedPages.length, 'matrix discovered no page');
  for (const state of states) {
  for (const locale of deliveredLocales) {
  for (const page of selectedPages) {
    const where = `${page.service}/${page.file}/${locale}/${state}`;
    const { box, byId, failures, settle } = runPage(page, locale, true, state);
    problems.push(...failures);
    if (failures.length) { continue; }

    assert.ok(box.Y && typeof box.Y.el === 'function', `${where}: the runtime did not attach Y`);
    assert.strictEqual(box.YurunaI18n.locale(), locale, `${where}: selected locale did not reach the runtime`);
    assert.strictEqual(box.document.documentElement.getAttribute('dir'), localeManifest.locales[locale].direction);

    // (1) The menu. It ships hidden in the markup and is revealed only by
    // script, so a page whose scripts did not run shows a header bar with a
    // button that does nothing -- which is exactly how the failure presents.
    const button = byId['menu-button'];
    const panel = byId['menu-panel'];
    if (!button || !panel) {
      problems.push(`${where}: has no menu button/panel`);
    } else if (panel.hidden !== true) {
      problems.push(`${where}: the menu panel is not hidden before the button is pressed`);
    } else {
      fire(button, 'click');
      if (panel.hidden !== false) { problems.push(`${where}: pressing the menu button did not open the panel`); }
      else if (button.getAttribute('aria-expanded') !== 'true') { problems.push(`${where}: the menu opened without announcing it`); }
      else { menusOpened++; }
    }

    // Let every load-time read and its render settle.
    await settle();
    problems.push(...failures);

    if (page.service === 'download-agent-service' && page.file === 'diagnostics.html' && state === 'data') {
      const t = box.YurunaI18n.t;
      const failure = bodyFor('/api/v1/diagnostics', state).diagnostics.rememberedFailures[0];
      const detail = byId['dg-family-sub'].textContent;
      assert.strictEqual(byId['dg-family'].textContent, t('download.value1_of_value2_available', {value1: 1, value2: 2}), where);
      assert.ok(detail.includes('ARM64') && detail.includes(failure.error), where);
      assert.ok(detail.includes(t('download.retries_after', {time: box.Y.stamp(failure.expiresUtc)})), where);
      assert.ok(detail.includes('AMD64') && detail.includes(t('download.available')), where);
    }

    if (page.service === 'download-agent-service' && page.file === 'index.html' && state === 'hostile') {
      const failure = bodyFor('/api/v1/images', state).images[0];
      const expected = box.YurunaI18n.t(failure.lastErrorCode, failure.lastErrorArguments);
      const errorNodes = [];
      function visit(node) {
        if (String(node.className || '').split(' ').includes('err-line')) errorNodes.push(node);
        (node.children || []).forEach(visit);
      }
      visit(byId['image-rows']);
      assert.strictEqual(errorNodes.length, 1, `${where}: failed download has no explanatory row`);
      assert.strictEqual(errorNodes[0].textContent, expected, `${where}: typed failure did not reach localized text sink`);
      assert.ok(errorNodes[0].textContent.includes('<img onerror=alert(1)>'), `${where}: diagnostic URL was lost`);
      assert.strictEqual(errorNodes[0].children.length, 0, `${where}: untrusted diagnostic URL became markup`);
      if (locale.indexOf('qps-') === 0) assert.ok(!expected.includes('HEAD reported'), `${where}: failure prose remained English`);
    }

    // (2) The main region. Rows are built in script from what the endpoints
    // returned, so an empty one is the second half of the same failure.
    if (page.fills && (state === 'data' || state === 'hostile')) {
      const host = byId[page.fills];
      if (!host) { problems.push(`${where}: has no #${page.fills}`); }
      else if (host.children.length === 0) { problems.push(`${where}: #${page.fills} is still empty after its data arrived`); }
      else {
        regionsFilled++;
        if (page.file === 'board.html' && state === 'data') {
          const children = host.children[0].children;
          assert.ok(children.some(el => el.className === 'hero warn'), 'partial coverage cannot read as all green');
          assert.ok(children.some(el => el.textContent === box.YurunaI18n.t('pool.partial_coverage', {count: 2})));
          assert.ok(children.some(el => el.textContent === box.YurunaI18n.t('pool.quarantine_skips', {count: 3})));
        }
      }
    }
    if (page.reveals && (state === 'data' || state === 'hostile')) {
      const main = byId[page.reveals];
      if (!main) { problems.push(`${where}: has no #${page.reveals}`); }
      else if (main.hidden !== false) { problems.push(`${where}: #${page.reveals} is still hidden, so the page renders as a shell`); }
    }
  }
  }

  }

  assert.deepStrictEqual(problems, [], 'every page must run, open its menu and fill its region');
  // Guards against a harness that quietly stops exercising anything.
  assert.strictEqual(menusOpened, selectedPages.length * deliveredLocales.length * states.length, 'every locale must exercise every menu');
  assert.strictEqual(regionsFilled, selectedPages.filter(page => page.fills).length * deliveredLocales.length * 2, 'every locale must exercise every populated region');

  const downloadPage = selectedPages.find(page => page.service === 'download-agent-service' && page.file === 'index.html');
  if (downloadPage) await checkSharedImagesPage(downloadPage);
  if (downloadPage) await checkImageTiming(downloadPage);
  if (downloadPage) await checkSlowCatalog(downloadPage);

  console.log(`PASS: ${PAGES.length} pages in English, expanded and mirrored locales with Intl and normalization unavailable, data/empty/error/hostile states; ${menusOpened} menus, ${regionsFilled} populated regions`);
}
module.exports = {makeEl, idsIn, runPage, fire, createTimerQueue};
if (require.main === module) Promise.resolve().then(checkTimerQueue).then(runMatrix).catch(function (e) { console.error(e && e.stack || e); process.exit(1); });
