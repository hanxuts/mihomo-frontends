'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const { chromium } = require(process.env.PLAYWRIGHT_MODULE || 'playwright');

const webuiUrl = process.env.WEBUI_URL || 'http://127.0.0.1:8790/';
const origin = new URL(webuiUrl).origin;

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

async function seek(page, target, amount = 500, attempts = 24) {
  for (let attempt = 0; attempt < attempts; attempt++) {
    const found = await pickBox(page, target, { bottom: 16 });
    if (found) {
      // COUI 的滚轮惯性会在事件结束后继续滑行；等目标位置稳定再交给鼠标点击。
      await page.waitForTimeout(150);
      const stable = await pickBox(page, target, { bottom: 16 });
      if (stable && Math.abs(stable.box.y - found.box.y) < 1 && Math.abs(stable.box.x - found.box.x) < 1) return stable;
      continue;
    }
    const viewport = page.viewportSize();
    await page.mouse.move(viewport.width * 0.7, viewport.height * 0.7);
    await page.mouse.wheel(0, amount);
    await page.waitForTimeout(250);
  }
  throw new Error(`Scroll target not in viewport: ${target}`);
}

const button = (page, name) => page.getByRole('button', { name, exact: true });

async function click(page, target) {
  const deadline = Date.now() + 15000;
  while (Date.now() < deadline) {
    const found = await pickBox(page, target, { bottom: 16 });
    if (found) {
      await page.waitForTimeout(180);
      const stable = await pickBox(page, target, { bottom: 16 });
      if (stable && Math.abs(stable.box.y - found.box.y) < 1 && Math.abs(stable.box.x - found.box.x) < 1) {
        await clickBox(page, stable.box);
        await page.waitForTimeout(300);
        return;
      }
    } else {
      await page.waitForTimeout(100);
    }
  }
  throw new Error(`Timed out waiting for clickable ${target}`);
}

async function until(page, check, description, timeout = 5000) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    if (await check()) return;
    await page.waitForTimeout(100);
  }
  throw new Error(`Timed out: ${description}`);
}

async function waitForPassword(page) {
  return waitForBox(page, page.locator('input[type="password"]'), {
    bottom: 16,
    description: 'visible password input',
  });
}

async function enhancedScenario(browser, width) {
  const page = await browser.newPage({ viewport: { width, height: 1000 } });
  page.setDefaultTimeout(15000);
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
    } else {
      await route.continue();
    }
  });
  try {
    await page.goto(webuiUrl + '?enhanced=1&remote=1&public=1#enhanced');
    await page.locator('#loading').waitFor({ state: 'detached', timeout: 60000 });
    const password = await waitForPassword(page);
    await click(page, page.locator('input[type="password"]'));
    await page.keyboard.type('operation-password', { delay: 20 });
    await page.waitForTimeout(300);
    await click(page, button(page, '解锁'));
    await waitForBox(page, button(page, '读取电量'), {
      bottom: 16,
      timeout: 10000,
      description: 'unlocked battery control',
    });
    const battery = await seek(page, button(page, '读取电量'));
    const calls = await page.evaluate(() => window.__previewCalls);
    const premature = calls.filter(call => call.operation === 'enhanced' && !['status', 'unlock', 'hotspot'].includes(call.payload.action));
    assert.deepEqual(premature, [], 'battery, SMS, terminal and mutations must wait for explicit actions');
    await click(page, button(page, '读取电量'));
    await until(page, async () => /73%/.test(await page.locator('body').ariaSnapshot()), 'battery percentage');
    await seek(page, button(page, '读取最近短信'));
    await click(page, button(page, '读取最近短信'));
    await seek(page, page.getByText('QA-SMS-NOT-A-REAL-MESSAGE', { exact: true }));
    assert.match(await page.locator('body').ariaSnapshot(), /QA-SMS-NOT-A-REAL-MESSAGE/);
    await seek(page, button(page, '清除显示'), -450);
    await click(page, button(page, '清除显示'));
    await until(page, async () => !(await page.locator('body').ariaSnapshot()).includes('QA-SMS-NOT-A-REAL-MESSAGE'), 'cleared SMS disappears');
    await seek(page, page.locator('textarea').first());
    await click(page, page.locator('textarea').first());
    await page.keyboard.type('printf QA', { delay: 20 });
    await page.waitForTimeout(300);
    await seek(page, button(page, '执行命令'));
    await click(page, button(page, '执行命令'));
    await click(page, button(page, '执行'));
    await page.waitForFunction(() => window.__previewCalls.some(call => call.payload.action === 'terminal'));
    const terminalCall = await page.evaluate(() => window.__previewCalls.find(call => call.payload.action === 'terminal'));
    assert.deepEqual(terminalCall.payload.payload, { command: 'printf QA', timeout: 15 });
    await page.mouse.move(width * 0.7, 650);
    await page.mouse.wheel(0, 300);
    await page.waitForTimeout(500);
    await page.screenshot({ path: `dist/enhanced-terminal-${width}.png` });
    await seek(page, button(page, '立即锁定'), -1000000);
    await click(page, button(page, '立即锁定'));
    await page.waitForFunction(() => window.__previewCalls.some(call => call.payload.action === 'lock'));
    await page.waitForTimeout(400);
    await waitForPassword(page);
    assert.deepEqual(errors, []);
    assert.deepEqual(external, [], 'UI should load without external fonts or resources');
    await page.screenshot({ path: `dist/enhanced-locked-${width}.png` });
    return { width, onDemand: true, passwordGate: true, terminal: 'mocked', locked: true, displayVerification: 'screenshots and live interaction' };
  } catch (failure) {
    console.error(JSON.stringify({ width, accessibility: await page.locator('body').ariaSnapshot(), calls: await page.evaluate(() => window.__previewCalls) }));
    throw failure;
  } finally { await page.close(); }
}

(async () => {
  fs.mkdirSync('dist', { recursive: true });
  const browser = await chromium.launch({ headless: true, executablePath: process.env.CHROME_PATH || undefined });
  try {
    const results = [];
    for (const width of [1440, 393]) results.push(await enhancedScenario(browser, width));
    console.log(JSON.stringify({ result: 'PASS', backend: 'mocked', results }));
  } finally { await browser.close(); }
})().catch(failure => { console.error(failure); process.exitCode = 1; });
