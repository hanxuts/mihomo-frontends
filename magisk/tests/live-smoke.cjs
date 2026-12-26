'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const artifactRoot = path.resolve(process.env.WEBUI_ROOT || path.join(__dirname, '../webui/build/dist/wasmJs/productionExecutable'));
const previewURL = new URL('http://127.0.0.1:8765/');
const nodeCount = 2000;
const connectionCount = 240;
const maxMountedNodes = 128;

function previewBackend(options) {
  const nodes = Array.from({ length: options.nodeCount }, (_, index) => `QA-NODE-${String(index).padStart(4, '0')}`);
  const proxies = { 'QA-SELECTOR': { name: 'QA-SELECTOR', type: 'Selector', now: nodes[0], all: nodes } };
  for (let group = 0; group < 3; group++) {
    const name = `QA-BALANCE-${group}`;
    proxies[name] = { name, type: 'LoadBalance', all: Array.from({ length: 4 }, (_, index) => `QA-LB-${group}-${index}`) };
  }
  const connections = Array.from({ length: options.connectionCount }, (_, index) => {
    const duplicate = index >= options.connectionCount - 8;
    return {
      id: index % 3 === 0 ? '' : duplicate ? 'duplicate-tail-id' : index % 3 === 1 ? 'duplicate-id' : `id-${index}`,
      start: duplicate ? '2026-01-01T00:00:00Z' : `2026-01-01T00:00:${String(index % 60).padStart(2, '0')}Z`,
      metadata: {
        network: 'tcp', sourceIP: '192.0.2.1', sourcePort: duplicate ? '45000' : String(40000 + index),
        destinationIP: '198.51.100.1', destinationPort: '443', host: `qa-conn-${String(index).padStart(4, '0')}.invalid`,
      },
      upload: index * 1024, download: index * 2048, chains: ['QA-SELECTOR'],
    };
  });
  const mock = window.__liveMock = { calls: [], writes: [], unexpected: [], pending: {}, hold: {}, failures: {}, reads: {} };
  mock.release = endpoint => {
    const resolve = mock.pending[endpoint];
    if (!resolve) throw new Error(`No pending request for ${endpoint}`);
    delete mock.pending[endpoint];
    resolve();
  };
  window.mihomoBridge = Object.freeze({ request: async (operation, raw = '{}') => {
    const payload = JSON.parse(raw);
    const call = { operation, payload, completed: false };
    mock.calls.push(call);
    let response;
    if (operation === 'controller') {
      const endpoint = payload.path;
      const method = payload.method || 'GET';
      if (method !== 'GET') {
        mock.writes.push({ operation, payload });
        response = { ok: false, error: 'Smoke test forbids controller writes' };
      } else if (['/proxies', '/providers/proxies', '/connections', '/version', '/connections/summary', '/overview', '/ebpf/summary', '/ebpf'].includes(endpoint)) {
        mock.reads[endpoint] = (mock.reads[endpoint] || 0) + 1;
        if (mock.hold[endpoint]) {
          delete mock.hold[endpoint];
          await new Promise(resolve => { mock.pending[endpoint] = resolve; });
        }
        if (options.legacy && ['/connections/summary', '/overview', '/ebpf/summary'].includes(endpoint)) {
          response = { ok: false, error: 'HTTP 404' };
        } else if (mock.failures[endpoint] > 0) {
          mock.failures[endpoint]--;
          response = { ok: false, error: `mock ${endpoint} refresh failed` };
        } else if (endpoint === '/proxies') {
          response = { ok: true, data: { proxies } };
        } else if (endpoint === '/providers/proxies') {
          response = { ok: true, data: { providers: {} } };
        } else if (endpoint === '/connections') {
          response = { ok: true, data: {
            connections: connections.map(connection => ({ ...connection, upload: connection.upload + mock.reads[endpoint] })),
            uploadTotal: 123456, downloadTotal: 789012,
          } };
        } else if (endpoint === '/connections/summary') {
          response = { ok: true, data: { connectionCount: options.connectionCount, uploadTotal: 123456, downloadTotal: 789012, memory: 12345678 } };
        } else if (endpoint === '/overview') {
          response = { ok: true, data: { exit: { chain: ['QA-SELECTOR', nodes[0]], smart: false }, providers: {} } };
        } else if (endpoint.startsWith('/ebpf')) {
          response = { ok: true, data: { inbounds: [{ id: 1, mode: 'local', local_data_plane: 'cgroup', self_bypass: 'mark', maintenance: [] }] } };
        } else response = { ok: true, data: { version: 'live-smoke' } };
      } else {
        mock.unexpected.push({ operation, payload });
        response = { ok: false, error: `Unmocked controller endpoint: ${endpoint}` };
      }
    } else if (operation === 'onboardingState') {
      response = { ok: true, has_config: true, completed: true };
    } else if (operation === 'status') {
      response = { ok: true, running: !!options.running, desired: options.running ? 'running' : 'stopped', allowed: true, current_ssid: '' };
    } else if (operation === 'coreInfo') {
      response = { ok: true, installed: true, version: 'live-smoke', can_rollback: false };
    } else if (operation === 'policyGet') {
      response = { ok: true, autostart: false, tethering: false, tethering_interfaces: 'ap0', bypass_packages: '', wifi_mode: 'off', wifi_ssids: '', allowed: true, current_ssid: '' };
    } else if (operation === 'configRead') {
      response = { ok: true, content: 'external-controller: 127.0.0.1:9090\nsecret: live-smoke\n' };
    } else {
      mock.unexpected.push({ operation, payload });
      mock.writes.push({ operation, payload });
      response = { ok: false, error: `Unmocked operation: ${operation}` };
    }
    call.completed = true;
    call.ok = response.ok;
    return JSON.stringify(response);
  } });
}

async function installRoutes(context, external, missing, backendOptions = {}) {
  const mime = {
    '.html': 'text/html; charset=utf-8', '.js': 'application/javascript', '.mjs': 'application/javascript',
    '.wasm': 'application/wasm', '.css': 'text/css', '.json': 'application/json', '.yaml': 'text/plain',
    '.otf': 'font/otf', '.ttf': 'font/ttf', '.woff': 'font/woff', '.woff2': 'font/woff2',
    '.png': 'image/png', '.svg': 'image/svg+xml', '.ico': 'image/x-icon', '.map': 'application/json',
  };
  await context.route('**/*', async route => {
    const request = route.request();
    const url = new URL(request.url());
    if (url.origin !== previewURL.origin || request.method() !== 'GET') {
      external.push(`${request.method()} ${url.href}`);
      return route.abort();
    }
    if (url.pathname === '/backend.js') {
      return route.fulfill({ contentType: mime['.js'], body: `(${previewBackend.toString()})(${JSON.stringify({ nodeCount, connectionCount, ...backendOptions })});` });
    }
    const relative = decodeURIComponent(url.pathname).replace(/^\/+/, '') || 'index.html';
    const filename = path.resolve(artifactRoot, relative);
    const withinRoot = path.relative(artifactRoot, filename);
    if (withinRoot.startsWith('..') || path.isAbsolute(withinRoot)) return route.abort();
    try {
      return await route.fulfill({ contentType: mime[path.extname(filename)] || 'application/octet-stream', body: await fs.promises.readFile(filename) });
    } catch {
      missing.push(relative);
      return route.fulfill({ status: 404, body: 'Missing prebuilt WebUI asset; build outside this smoke test.' });
    }
  });
  if (typeof context.routeWebSocket === 'function') {
    await context.routeWebSocket('**/*', socket => { external.push(socket.url()); socket.close(); });
  } else {
    await context.addInitScript(() => {
      window.WebSocket = class { constructor() { throw new Error('WebSocket disabled by live smoke'); } };
    });
  }
}

function escapeRegExp(text) {
  return text.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

function duplicateNamePattern(name) {
  const escaped = escapeRegExp(name);
  return new RegExp(`^${escaped}(?:\\s+${escaped})*$`);
}

function qaNamePattern(name) {
  return new RegExp(`(?:^|\\s)${escapeRegExp(name)}(?=\\s|$)`);
}

const button = (page, name) => page.getByRole('button', { name, exact: true });
// 列表行可能可点击（Role.Button）也可能只读/禁用（纯文本）：统一按唯一 QA 名称找真实行，不依赖头像首字母 Q。
// Compose 会把多段文本拼进同一个语义节点的 textContent（如 "QQA-SELECTOR手动…"），所以角色名优先、文本兜底不用空白边界。
const node = (page, name) => page.getByRole('button', { name: qaNamePattern(name) })
  .or(page.getByText(new RegExp(escapeRegExp(name))));
const connection = (page, index) => page.getByText(qaNamePattern(`qa-conn-${String(index).padStart(4, '0')}.invalid:443`));

async function until(check, description, timeout = 12000) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    if (await check()) return;
    await new Promise(resolve => setTimeout(resolve, 100));
  }
  throw new Error(`Timed out: ${description}`);
}

async function pickBox(page, locator, { bottom = 0, top = 0 } = {}) {
  const viewport = page.viewportSize();
  const count = await locator.count().catch(() => 0);
  for (let index = 0; index < count; index++) {
    const item = locator.nth(index);
    if (!(await item.isVisible().catch(() => false))) continue;
    const box = await item.boundingBox().catch(() => null);
    if (!box || box.width <= 0 || box.height <= 0) continue;
    const visibleWidth = Math.min(box.x + box.width, viewport.width) - Math.max(box.x, 0);
    if (visibleWidth < Math.min(box.width, 8)) continue;
    if (box.y < top || box.y + box.height > viewport.height - bottom) continue;
    return { locator: item, box };
  }
  return null;
}

async function waitForBox(page, locator, { bottom = 0, top = 0, timeout = 12000, description = 'element' } = {}) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    const found = await pickBox(page, locator, { bottom, top });
    if (found) return found;
    await page.waitForTimeout(100);
  }
  throw new Error(`Timed out waiting for visible ${description}`);
}

async function pickNavBox(page, locator) {
  const viewport = page.viewportSize();
  const count = await locator.count().catch(() => 0);
  for (let index = 0; index < count; index++) {
    const item = locator.nth(index);
    if (!(await item.isVisible().catch(() => false))) continue;
    const box = await item.boundingBox().catch(() => null);
    if (!box || box.width <= 0 || box.height <= 0) continue;
    const centerX = box.x + box.width / 2;
    const centerY = box.y + box.height / 2;
    if (centerX < 0 || centerX > viewport.width) continue;
    if (centerY <= viewport.height - 150 || centerY > viewport.height) continue;
    return { locator: item, box };
  }
  return null;
}

async function findNavigation(page, name) {
  const pattern = duplicateNamePattern(name);
  const selected = await pickNavBox(page, page.getByRole('tab', { name: pattern }));
  if (selected) return selected;
  const clickable = await pickNavBox(page, page.getByRole('button', { name: pattern }));
  if (clickable) return clickable;
  const label = await pickNavBox(page, page.getByText(pattern));
  if (!label) return null;
  const ancestor = label.locator.locator('xpath=ancestor-or-self::*[@role="tab" or @role="button" or @tabindex][1]');
  if (await ancestor.count().catch(() => 0)) {
    const clickableAncestor = await pickNavBox(page, ancestor);
    if (clickableAncestor) return clickableAncestor;
  }
  return label;
}

async function navigationTarget(page, name, timeout = 20000) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    const found = await findNavigation(page, name);
    if (found) return found;
    await page.waitForTimeout(100);
  }
  throw new Error(`Navigation item not found: ${name}`);
}

async function hasFloatingNav(page) {
  const viewport = page.viewportSize();
  const tabs = page.getByRole('tab');
  const count = await tabs.count().catch(() => 0);
  for (let index = 0; index < count; index++) {
    const item = tabs.nth(index);
    if (!(await item.isVisible().catch(() => false))) continue;
    const box = await item.boundingBox().catch(() => null);
    if (box && box.width > 0 && box.height > 0 && box.y + box.height / 2 > viewport.height - 160) return true;
  }
  for (const name of ['首页', '代理', '连接', '设置', '更多']) {
    const found = await findNavigation(page, name);
    if (found && found.box.y + found.box.height / 2 > viewport.height - 160) return true;
  }
  return false;
}

async function safeBottom(page, fallback = 0) {
  return await hasFloatingNav(page) ? 90 : fallback;
}

async function clickBox(page, box) {
  await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2);
}

async function click(page, target) {
  const deadline = Date.now() + 12000;
  while (Date.now() < deadline) {
    const found = await pickBox(page, target, { bottom: await safeBottom(page) });
    if (found) {
      await clickBox(page, found.box);
      await page.waitForTimeout(180);
      return;
    }
    await page.waitForTimeout(100);
  }
  throw new Error(`Click target not visible in current page: ${target}`);
}

async function go(page, name) {
  const target = await navigationTarget(page, name);
  await clickBox(page, target.box);
  await page.waitForTimeout(300);
}

async function wheel(page, amount) {
  await page.mouse.move(195, 560);
  await page.mouse.wheel(0, amount);
  await page.waitForTimeout(250);
}

async function seek(page, target, amount, attempts = 12) {
  const bottom = await safeBottom(page);
  for (let attempt = 0; attempt < attempts; attempt++) {
    const found = await pickBox(page, target, { bottom });
    if (found) return found;
    await wheel(page, amount);
  }
  throw new Error(`Scroll target not in viewport: ${target}`);
}

async function waitForText(page, text, timeout = 12000) {
  return waitForBox(page, page.getByText(text, { exact: true }), {
    bottom: await safeBottom(page),
    timeout,
    description: text,
  });
}

async function assertNoWrites(page) {
  assert.deepEqual(await page.evaluate(() => window.__liveMock.writes), [], 'read-only/disabled controls must not call write APIs');
}

async function tryDisabled(page, target, bottom) {
  const found = await waitForBox(page, target, {
    bottom: bottom ?? await safeBottom(page),
    timeout: 5000,
    description: 'disabled control',
  }).catch(() => null);
  assert.ok(found && found.box.width > 0 && found.box.height > 0, 'disabled control must remain rendered');
  await clickBox(page, found.box);
  await page.waitForTimeout(150);
  await assertNoWrites(page);
}

async function nodeActionable(page, name) {
  const matches = page.getByRole('button', { name: qaNamePattern(name) });
  const roleMatch = await pickBox(page, matches, { bottom: 0 });
  if (roleMatch) return (await roleMatch.locator.getAttribute('aria-disabled')) !== 'true';
  const text = page.getByText(new RegExp(escapeRegExp(name)));
  const found = await pickBox(page, text, { bottom: 0 });
  if (!found) return false;
  const clickable = found.locator.locator('xpath=ancestor-or-self::*[@role="button" or @role="tab"][1]');
  if (!(await clickable.count().catch(() => 0))) return false;
  const clickableBox = await pickBox(page, clickable, { bottom: 0 });
  return !!clickableBox && (await clickable.getAttribute('aria-disabled')) !== 'true';
}

async function mountedNodes(page) {
  return page.getByText(/QA-NODE-\d{4}/).evaluateAll(elements => {
    const names = new Set();
    for (const element of elements) {
      const rect = element.getBoundingClientRect();
      if (rect.width <= 0 || rect.height <= 0 || rect.right <= 0 || rect.left >= window.innerWidth) continue;
      const label = `${element.getAttribute('aria-label') || ''} ${element.textContent || ''}`;
      for (const match of label.matchAll(/QA-NODE-\d{4}/g)) names.add(match[0]);
    }
    return [...names];
  });
}

async function mountedConnections(page) {
  return page.getByText(/qa-conn-\d{4}\.invalid:443/).evaluateAll(elements => {
    const names = new Set();
    for (const element of elements) {
      const rect = element.getBoundingClientRect();
      if (rect.width <= 0 || rect.height <= 0 || rect.right <= 0 || rect.left >= window.innerWidth) continue;
      const label = `${element.getAttribute('aria-label') || ''} ${element.textContent || ''}`;
      for (const match of label.matchAll(/qa-conn-\d{4}\.invalid:443/g)) names.add(match[0]);
    }
    return names.size;
  });
}

async function boundedNodes(page) {
  const names = await mountedNodes(page);
  assert.ok(names.length > 0 && names.length < maxMountedNodes, `Expected < ${maxMountedNodes} mounted node semantics for ${nodeCount} nodes; got ${names.length}`);
  return names;
}

async function holdFailure(page, endpoint) {
  await page.evaluate(endpoint => {
    window.__liveMock.hold[endpoint] = true;
    window.__liveMock.failures[endpoint] = 1;
  }, endpoint);
}

async function awaitPending(page, endpoint) {
  await page.waitForFunction(endpoint => typeof window.__liveMock.pending[endpoint] === 'function', endpoint);
}

async function releaseFailure(page, endpoint) {
  await page.evaluate(endpoint => window.__liveMock.release(endpoint), endpoint);
  await wheel(page, -1000000);
  await waitForText(page, '快照已过期 · 请刷新后操作');
}

async function proxyScenario(page) {
  const started = Date.now();
  await go(page, '代理');
  await click(page, node(page, 'QA-SELECTOR'));
  await waitForBox(page, node(page, 'QA-NODE-0001'), {
    bottom: await safeBottom(page),
    description: 'QA-NODE-0001 row',
  });
  await until(() => nodeActionable(page, 'QA-NODE-0001'), 'fresh proxy snapshot writable');
  const initial = await boundedNodes(page);
  const firstReadyMs = Date.now() - started;
  await wheel(page, 2400);
  await until(async () => {
    const current = await mountedNodes(page);
    return current.some(name => !initial.includes(name)) && initial.some(name => !current.includes(name));
  }, 'scroll composes different nodes and unmounts offscreen nodes');
  const scrolled = await boundedNodes(page);
  assert.ok(initial.some(name => !scrolled.includes(name)), 'offscreen node semantics must leave the mounted set');
  const scrollMax = Math.max(...scrolled.map(name => Number(name.match(/QA-NODE-(\d{4})/)[1])));
  assert.ok(scrollMax > 10, 'scroll must reveal nodes beyond the initial rows');
  await seek(page, node(page, 'QA-SELECTOR'), -1000000);
  await holdFailure(page, '/proxies');
  await click(page, button(page, '刷新'));
  await awaitPending(page, '/proxies');
  await wheel(page, -1000000);
  await waitForText(page, '刷新中 · 显示上次快照');
  await tryDisabled(page, node(page, 'QA-NODE-0001'));
  assert.equal(await nodeActionable(page, 'QA-NODE-0001'), false, 'refresh failure must disable node selection');
  await releaseFailure(page, '/proxies');
  await tryDisabled(page, node(page, 'QA-NODE-0001'));
  assert.equal(await nodeActionable(page, 'QA-NODE-0001'), false, 'stale snapshot must remain read-only');
  await boundedNodes(page);
  await click(page, button(page, '刷新'));
  await until(() => nodeActionable(page, 'QA-NODE-0001'), 'successful retry restores proxy writes');
  await click(page, node(page, 'QA-SELECTOR'));
  await seek(page, node(page, 'QA-BALANCE-2'), 450);
  await click(page, node(page, 'QA-BALANCE-2'));
  await seek(page, node(page, 'QA-LB-2-3'), 1000000);
  await tryDisabled(page, node(page, 'QA-LB-2-3'));
  assert.equal(await nodeActionable(page, 'QA-LB-2-3'), false, 'LoadBalance group nodes must stay read-only');
  await assertNoWrites(page);
  return { firstReadyMs, nodeCount, initialMountedNodeSemantics: initial.length, scrolledMountedNodeSemantics: scrolled.length, scrollMax, loadBalanceReadOnly: true };
}

async function connectionScenario(page) {
  await go(page, '连接');
  const newest = connection(page, 239);
  await waitForBox(page, newest, { bottom: await safeBottom(page), description: 'newest connection row' });
  const mounted = await mountedConnections(page);
  assert.ok(mounted > 0 && mounted < 40, `connection list must virtualize rows; mounted ${mounted}`);
  await seek(page, connection(page, 40), 1000000);
  assert.equal(await connection(page, 39).count(), 0, 'only latest 200 of 240 records are rendered');
  await wheel(page, -1000000);
  await page.waitForTimeout(500);
  await waitForBox(page, newest, { bottom: await safeBottom(page), description: 'newest connection row after scrolling back' });
  await holdFailure(page, '/connections');
  await click(page, button(page, '刷新连接'));
  await awaitPending(page, '/connections');
  await waitForBox(page, newest, { bottom: await safeBottom(page), description: 'newest connection row while refreshing' });
  await tryDisabled(page, page.locator('[aria-label="断开全部"]').first());
  await releaseFailure(page, '/connections');
  await waitForBox(page, newest, { bottom: await safeBottom(page), description: 'newest connection row after failed refresh' });
  await tryDisabled(page, page.locator('[aria-label="断开全部"]').first());
  const readsBefore = await page.evaluate(() => window.__liveMock.reads['/connections'] || 0);
  await click(page, button(page, '刷新连接'));
  await page.waitForFunction(count => (window.__liveMock.reads['/connections'] || 0) > count, readsBefore);
  await page.waitForTimeout(300);
  await waitForBox(page, newest, { bottom: await safeBottom(page), description: 'newest connection row after retry' });
  await click(page, button(page, '断开全部'));
  await waitForBox(page, button(page, '断开'), { description: 'disconnect confirmation after retry' });
  const cancel = await waitForBox(page, button(page, '取消'), { description: 'cancel disconnect confirmation' });
  await clickBox(page, cancel.box);
  await page.waitForTimeout(300);
  await assertNoWrites(page);
  await page.reload();
  await page.locator('#loading').waitFor({ state: 'detached', timeout: 60000 });
  await go(page, '连接');
  await click(page, connection(page, 237));
  await tryDisabled(page, button(page, '断开此连接'), 0);
  await page.reload();
  await page.locator('#loading').waitFor({ state: 'detached', timeout: 60000 });
  await go(page, '连接');
  await click(page, connection(page, 238));
  const disconnect = await waitForBox(page, button(page, '断开此连接'), { description: 'disconnect this connection' });
  await clickBox(page, disconnect.box);
  await page.waitForTimeout(300);
  const writes = await page.evaluate(() => window.__liveMock.writes);
  assert.equal(writes.length, 1);
  assert.ok(writes[0].payload.path.includes('duplicate'), 'duplicate-ID row must trigger disconnect write');
  await page.evaluate(() => { window.__liveMock.writes.length = 0; });
  return { connectionCount, displayedLimit: 200, mounted, duplicateAndEmptyIds: true, retainedOnFailure: true };
}

const scenarios = [
  { name: 'proxies-2000-lazy-refresh-loadbalance', run: proxyScenario },
  { name: 'connections-240-duplicate-ids-refresh', run: connectionScenario },
];

async function main() {
  assert.ok(fs.existsSync(path.join(artifactRoot, 'mihomo.js')), 'Prebuilt WebUI missing: set WEBUI_ROOT; this smoke test never runs Gradle or starts a server.');
  const { chromium } = require(process.env.PLAYWRIGHT_MODULE || 'playwright');
  const selected = scenarios.filter(scenario => !process.env.LIVE_SCENARIOS || new RegExp(process.env.LIVE_SCENARIOS).test(scenario.name));
  assert.ok(selected.length, 'LIVE_SCENARIOS matched no scenarios');
  const browser = await chromium.launch({ headless: true, executablePath: process.env.CHROME_PATH || undefined, args: ['--disable-background-networking'] });
  const results = [];
  try {
    for (const scenario of selected) {
      const context = await browser.newContext({ viewport: { width: 393, height: 852 }, deviceScaleFactor: 1, colorScheme: 'light', serviceWorkers: 'block' });
      const errors = [];
      const warnings = [];
      const external = [];
      const missing = [];
      let page;
      try {
        context.setDefaultTimeout(20000);
        await installRoutes(context, external, missing);
        page = await context.newPage();
        page.on('pageerror', error => errors.push(error.message));
        page.on('console', message => {
          if (message.text().startsWith('Accessing `memory` via `wasmExports` is deprecated.')) {
            warnings.push(message.text());
            return;
          }
          if (message.type() === 'error' || /(?:duplicate|already used|same key|key.*used)/i.test(message.text())) errors.push(message.text());
        });
        await page.goto(previewURL.href, { waitUntil: 'domcontentloaded', timeout: 30000 });
        await page.locator('#loading').waitFor({ state: 'detached', timeout: 60000 });
        await navigationTarget(page, '代理');
        const metrics = await scenario.run(page);
        await assertNoWrites(page);
        assert.deepEqual(await page.evaluate(() => window.__liveMock.unexpected), []);
        assert.equal(await page.evaluate(() => typeof window.ksu), 'undefined');
        assert.deepEqual(missing, []);
        assert.deepEqual(external, []);
        assert.deepEqual(errors, [], 'no runtime or duplicate-key errors');
        results.push({ name: scenario.name, result: 'PASS', ...metrics, warnings });
      } catch (error) {
        const observed = page && !page.isClosed() ? await page.evaluate(() => ({
          calls: window.__liveMock?.calls, writes: window.__liveMock?.writes,
          text: document.body.innerText.slice(-5000),
          semantics: Array.from(document.querySelectorAll('[role]')).slice(0, 40).map(element => ({
            role: element.getAttribute('role'), label: element.getAttribute('aria-label'), text: element.textContent,
          })),
        })).catch(() => null) : null;
        const accessibility = page && !page.isClosed() ? await page.locator('body').ariaSnapshot().catch(() => '') : '';
        results.push({ name: scenario.name, result: 'FAIL', error: error.message, errors, warnings, external, missing, observed, accessibility });
      } finally {
        await context.close();
      }
      console.log(JSON.stringify(results.at(-1)));
    }
  } finally {
    await browser.close();
  }
  const failed = results.filter(result => result.result === 'FAIL').length;
  console.log(JSON.stringify({ result: failed ? 'FAIL' : 'PASS', passed: results.length - failed, failed,
    artifacts: artifactRoot, backend: 'mocked', server: 'none', network: 'external-aborted',
    virtualizationEvidence: 'mounted node row semantics by unique QA name; not an instrumented Compose recomposition counter',
  }));
  process.exit(failed ? 1 : 0);
}

if (require.main === module) main().catch(error => { console.error(error); process.exitCode = 1; });

module.exports = { previewBackend, scenarios, installRoutes };
