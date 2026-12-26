'use strict';

const assert = require('node:assert/strict');
const { chromium } = require(process.env.PLAYWRIGHT_MODULE || 'playwright');

const webuiUrl = process.env.WEBUI_URL || 'http://127.0.0.1:8790/';
const origin = new URL(webuiUrl).origin;

function escapeRegExp(text) {
  return text.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

function duplicateNamePattern(name) {
  const escaped = escapeRegExp(name);
  return new RegExp(`^${escaped}(?:\\s+${escaped})*$`);
}

function titlePattern(title) {
  return new RegExp(`(?:^|\\s)${escapeRegExp(title)}(?=\\s|$)`);
}

async function until(check, description, timeout = 15000) {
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

async function waitForBox(page, locator, { bottom = 0, top = 0, timeout = 15000, description = 'element' } = {}) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    const found = await pickBox(page, locator, { bottom, top });
    if (found) return found;
    await page.waitForTimeout(100);
  }
  throw new Error(`Timed out waiting for visible ${description}`);
}

async function clickBox(page, box) {
  await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2);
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

async function floatingNavTop(page) {
  let top = Infinity;
  for (const name of ['首页', '代理', '连接', '设置', '更多']) {
    const found = await findNavigation(page, name);
    if (!found) continue;
    const viewport = page.viewportSize();
    if (found.box.y + found.box.height / 2 > viewport.height - 160) top = Math.min(top, found.box.y);
  }
  return top;
}

async function hasFloatingNav(page) {
  return Number.isFinite(await floatingNavTop(page));
}

async function goTab(page, name) {
  const target = await navigationTarget(page, name);
  await clickBox(page, target.box);
  await page.waitForTimeout(600);
}

async function findRow(page, title, bottom = 0) {
  const pattern = titlePattern(title);
  const candidates = [
    page.getByRole('button', { name: pattern }),
    page.getByRole('menu', { name: pattern }),
    page.getByText(pattern),
    page.getByText(title, { exact: true }),
  ];
  for (const candidate of candidates) {
    const found = await pickBox(page, candidate, { bottom });
    if (found) return found;
  }
  return null;
}

async function revealRow(page, title, timeout = 20000) {
  const viewport = page.viewportSize();
  await page.mouse.move(viewport.width / 2, viewport.height * 0.55);
  await page.mouse.wheel(0, -100000);
  await page.waitForTimeout(350);
  const bottom = await hasFloatingNav(page) ? 92 : 20;
  const deadline = Date.now() + timeout;
  let settleAttempts = 0;
  while (Date.now() < deadline) {
    const found = await findRow(page, title, bottom);
    if (found) return found;
    if (!(await findRow(page, title, 0)) && settleAttempts < 4) {
      settleAttempts++;
      await page.waitForTimeout(200);
      continue;
    }
    await page.mouse.wheel(0, 240);
    await page.waitForTimeout(250);
  }
  throw new Error(`Row not revealed: ${title}`);
}

async function clickRow(page, title) {
  await revealRow(page, title);
  const fresh = await findRow(page, title, await hasFloatingNav(page) ? 92 : 20);
  assert.ok(fresh, `row must remain visible before click: ${title}`);
  await clickBox(page, fresh.box);
  await page.waitForTimeout(600);
}

(async () => {
  const browser = await chromium.launch({ headless: true, executablePath: process.env.CHROME_PATH || undefined });
  try {
    const page = await browser.newPage({ viewport: { width: 430, height: 932 } });
    const errors = [];
    const external = [];
    page.on('pageerror', error => errors.push(error.message));
    page.on('console', message => {
      if (/(?:duplicate|already used|same key|key.*used)/i.test(message.text())) errors.push(message.text());
    });
    await page.route('**/*', async route => {
      const url = new URL(route.request().url());
      if (url.origin !== origin) {
        external.push(url.href);
        await route.abort();
        return;
      }
      if (url.pathname.endsWith('/backend.js')) {
        const response = await route.fetch();
        await route.fulfill({
          response,
          body: await response.text() + `
            (() => {
              const original = window.mihomoBridge.request;
              window.__loadingCalls = [];
              window.mihomoBridge = { request(operation, payload) {
                window.__loadingCalls.push(operation);
                if (['tailscaleRead', 'webuiSession'].includes(operation)) return new Promise(() => {});
                return original(operation, payload);
              } };
            })();
          `,
        });
        return;
      }
      await route.continue();
    });
    await page.goto(webuiUrl, { waitUntil: 'domcontentloaded' });
    await page.locator('#loading').waitFor({ state: 'detached', timeout: 60000 });
    await goTab(page, '更多');
    await clickRow(page, '网页管理');
    const refresh = page.getByRole('button', { name: '重新读取', exact: true });
    const refreshBox = await waitForBox(page, refresh, { description: 'refresh button' });
    await page.waitForFunction(() => window.__loadingCalls.includes('webuiStatus'));
    await waitForBox(page, page.getByText('服务状态', { exact: true }), {
      timeout: 10000,
      description: 'webui service status',
    });
    await page.waitForTimeout(600);
    assert.equal(await refreshBox.locator.isEnabled(), true, 'refresh must not wait for Tailscale or session loading');
    const previous = await page.evaluate(() => window.__loadingCalls.filter(operation => operation === 'webuiStatus').length);
    const currentRefresh = await waitForBox(page, refresh, { description: 'refresh button before click' });
    await clickBox(page, currentRefresh.box);
    await page.waitForFunction(count => window.__loadingCalls.filter(operation => operation === 'webuiStatus').length > count, previous);
    await page.waitForTimeout(600);
    await clickRow(page, '端口');
    const portInput = await waitForBox(page, page.locator('textarea, input:not([type="password"])'), {
      timeout: 10000,
      description: 'port dialog input',
    });
    await until(async () => (await portInput.locator.inputValue().catch(() => '')) === '9099', 'port dialog shows current port');
    const calls = await page.evaluate(() => window.__loadingCalls);
    assert.equal(calls.filter(operation => operation === 'tailscaleRead').length, 1, 'refresh must not duplicate a pending Tailscale request');
    assert.equal(calls.filter(operation => operation === 'webuiSession').length, 1, 'refresh must not duplicate a pending session request');
    assert.deepEqual(errors, []);
    assert.deepEqual(external, [], 'UI should load without external fonts or resources');
    console.log(JSON.stringify({ result: 'PASS', backend: 'mocked', blocked: ['tailscaleRead', 'webuiSession'], refresh: 'enabled', portDialog: 'opened', errors, external }));
  } finally {
    await browser.close();
  }
})().catch(error => { console.error(error); process.exitCode = 1; });
