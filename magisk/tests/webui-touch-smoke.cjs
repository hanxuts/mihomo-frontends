'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { chromium } = require(process.env.PLAYWRIGHT_MODULE || 'playwright');

const webuiUrl = process.env.WEBUI_URL || 'http://127.0.0.1:8790/';
const output = path.resolve(__dirname, '../../dist/ui-review');

function escapeRegExp(text) { return text.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'); }
function duplicateNamePattern(name) {
  const escaped = escapeRegExp(name);
  return new RegExp(`^${escaped}(?:\\s+${escaped})*$`);
}
function titlePattern(title) { return new RegExp(`(?:^|\\s)${escapeRegExp(title)}(?=\\s|$)`); }
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));

async function until(check, description, timeout = 15000) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    if (await check()) return;
    await sleep(100);
  }
  throw new Error(`Timed out: ${description}`);
}

async function pickBox(page, locator, { bottom = 0 } = {}) {
  const viewport = page.viewportSize();
  const count = await locator.count().catch(() => 0);
  for (let index = 0; index < count; index++) {
    const item = locator.nth(index);
    if (!(await item.isVisible().catch(() => false))) continue;
    const box = await item.boundingBox().catch(() => null);
    if (!box || box.width <= 0 || box.height <= 0) continue;
    const visibleWidth = Math.min(box.x + box.width, viewport.width) - Math.max(box.x, 0);
    if (visibleWidth < Math.min(box.width, 8)) continue;
    if (box.y < 0 || box.y + box.height > viewport.height - bottom) continue;
    return { locator: item, box };
  }
  return null;
}

async function waitForBox(page, locator, { bottom = 0, timeout = 15000, description = 'element' } = {}) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    const found = await pickBox(page, locator, { bottom });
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
  for (const locator of [page.getByRole('tab', { name: pattern }), page.getByRole('button', { name: pattern })]) {
    const found = await pickNavBox(page, locator);
    if (found) return found;
  }
  const label = await pickNavBox(page, page.getByText(pattern));
  if (!label) return null;
  const ancestor = label.locator.locator('xpath=ancestor-or-self::*[@role="tab" or @role="button" or @tabindex][1]');
  if (await ancestor.count().catch(() => 0)) {
    const found = await pickNavBox(page, ancestor);
    if (found) return found;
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
  for (const name of ['首页', '代理', '连接', '设置', '更多']) {
    if (await findNavigation(page, name)) return true;
  }
  return false;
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
  const found = await revealRow(page, title);
  await page.waitForTimeout(200);
  const fresh = (await findRow(page, title, await hasFloatingNav(page) ? 92 : 20)) || found;
  assert.ok(fresh, `row must remain visible before click: ${title}`);
  await clickBox(page, fresh.box);
  await page.waitForTimeout(600);
}

async function openApp(page) {
  await page.goto(webuiUrl, { waitUntil: 'domcontentloaded' });
  await page.locator('#loading').waitFor({ state: 'detached', timeout: 60000 });
  await navigationTarget(page, '首页');
  await page.waitForTimeout(900);
}

async function touchDrag(page, client, from, to, steps = 16) {
  const point = (x, y) => ({ x, y, radiusX: 1, radiusY: 1, force: 1, id: 1 });
  await client.send('Input.dispatchTouchEvent', { type: 'touchStart', touchPoints: [point(from.x, from.y)] });
  for (let i = 1; i <= steps; i++) {
    const t = i / steps;
    await client.send('Input.dispatchTouchEvent', {
      type: 'touchMove',
      touchPoints: [point(from.x + (to.x - from.x) * t, from.y + (to.y - from.y) * t)],
    });
    await sleep(16);
  }
  await client.send('Input.dispatchTouchEvent', { type: 'touchEnd', touchPoints: [] });
  await sleep(350);
}

async function withTouchPage(browser, colorScheme, errors, test) {
  const context = await browser.newContext({
    viewport: { width: 393, height: 852 }, deviceScaleFactor: 1, colorScheme, hasTouch: true,
  });
  try {
    const page = await context.newPage();
    page.on('pageerror', error => errors.push(error.message));
    page.on('console', message => {
      if (/(?:duplicate|already used|same key|key.*used)/i.test(message.text())) errors.push(message.text());
    });
    const client = await context.newCDPSession(page);
    await test(page, client);
  } finally {
    await context.close();
  }
}

async function testComposeTouchAndMaterial(browser, errors) {
  await withTouchPage(browser, 'dark', errors, async (page, client) => {
    await openApp(page);
    assert.equal(await hasFloatingNav(page), true, 'bottom navigation should start visible');
    await touchDrag(page, client, { x: 196, y: 560 }, { x: 196, y: 300 });
    await sleep(1000);
    assert.equal(await hasFloatingNav(page), false, 'touch swipe on Compose canvas must scroll and hide bottom navigation');
    await touchDrag(page, client, { x: 196, y: 360 }, { x: 196, y: 560 });
    await sleep(1000);
    assert.equal(await hasFloatingNav(page), true, 'reverse touch swipe must restore bottom navigation');

    const viewport = page.viewportSize();
    const clip = { x: 0, y: viewport.height - 170, width: viewport.width, height: 170 };
    const rest = await page.screenshot({ clip });
    const target = await navigationTarget(page, '设置');
    const point = { x: target.box.x + target.box.width / 2, y: target.box.y + target.box.height / 2 };
    await client.send('Input.dispatchTouchEvent', {
      type: 'touchStart', touchPoints: [{ x: point.x, y: point.y, radiusX: 1, radiusY: 1, force: 1, id: 1 }],
    });
    await sleep(700);
    const pressed = await page.screenshot({ clip });
    await client.send('Input.dispatchTouchEvent', { type: 'touchEnd', touchPoints: [] });
    fs.writeFileSync(path.join(output, 'touch-material-rest.png'), rest);
    fs.writeFileSync(path.join(output, 'touch-material-pressed.png'), pressed);
    const feedback = await page.evaluate(async ({ restB64, pressedB64 }) => {
      async function pixels(b64) {
        const img = new Image();
        img.src = 'data:image/png;base64,' + b64;
        await img.decode();
        const canvas = document.createElement('canvas');
        canvas.width = img.width;
        canvas.height = img.height;
        const ctx = canvas.getContext('2d');
        ctx.drawImage(img, 0, 0);
        return { width: img.width, height: img.height, data: ctx.getImageData(0, 0, img.width, img.height).data };
      }
      const a = await pixels(restB64);
      const b = await pixels(pressedB64);
      let changed = 0;
      let brightened = 0;
      for (let i = 0; i < a.data.length; i += 4) {
        const diff = Math.abs(b.data[i] - a.data[i]) + Math.abs(b.data[i + 1] - a.data[i + 1]) + Math.abs(b.data[i + 2] - a.data[i + 2]);
        if (diff > 12) changed++;
        const lumA = 0.299 * a.data[i] + 0.587 * a.data[i + 1] + 0.114 * a.data[i + 2];
        const lumB = 0.299 * b.data[i] + 0.587 * b.data[i + 1] + 0.114 * b.data[i + 2];
        if (lumB - lumA > 20) brightened++;
      }
      return { changed, brightened };
    }, { restB64: rest.toString('base64'), pressedB64: pressed.toString('base64') });
    assert.ok(feedback.changed > 10000, `material press must repaint the capsule (changed=${feedback.changed})`);
    assert.ok(feedback.brightened > 5000, `material press must brighten the capsule in dark theme (brightened=${feedback.brightened})`);
  });
}

async function testLongTextareaTouchScroll(browser, errors) {
  await withTouchPage(browser, 'light', errors, async (page, client) => {
    await openApp(page);
    await goTab(page, '更多');
    await clickRow(page, '网页管理');
    await clickRow(page, '允许局域网访问');
    const cidr = await waitForBox(page, page.getByRole('button', { name: titlePattern('允许的网段') }), {
      timeout: 10000, description: 'CIDR row after enabling LAN',
    });
    await clickBox(page, cidr.box);
    const ta = await waitForBox(page, page.locator('textarea'), { timeout: 10000, description: 'CIDR textarea' });
    await ta.locator.fill(Array.from({ length: 40 }, (_, i) => `10.0.${i}.0/24`).join('\n'));
    await until(async () => ta.locator.evaluate(el =>
      getComputedStyle(el).overflowY === 'auto' && el.scrollHeight > el.clientHeight + 10), 'long textarea must overflow');
    await ta.locator.evaluate(el => { el.scrollTop = 0; });
    await sleep(200);
    const initial = await ta.locator.evaluate(el => {
      const app = document.getElementById('composeApp');
      const host = app.querySelector('.mh-compose-surface');
      const rect = el.getBoundingClientRect();
      return {
        scrollTop: el.scrollTop, scrollHeight: el.scrollHeight, clientHeight: el.clientHeight,
        touchAction: getComputedStyle(el).touchAction, appTouchAction: getComputedStyle(app).touchAction,
        hostTouchAction: host ? getComputedStyle(host).touchAction : null,
        box: { x: rect.x, y: rect.y, width: rect.width, height: rect.height },
      };
    });
    assert.equal(initial.scrollTop, 0);
    assert.ok(initial.scrollHeight > initial.clientHeight + 10, 'long textarea must overflow');
    assert.equal(initial.touchAction, 'pan-x pan-y', 'textarea must allow native panning');
    assert.equal(initial.appTouchAction, 'auto', 'root container must not block native input panning');
    assert.equal(initial.hostTouchAction, 'none', 'Compose surface must keep touch-action:none');
    const from = { x: initial.box.x + initial.box.width / 2, y: initial.box.y + initial.box.height - 30 };
    const to = { x: from.x, y: initial.box.y + 30 };
    await touchDrag(page, client, from, to);
    await sleep(500);
    const after = await ta.locator.evaluate(el => el.scrollTop);
    await page.screenshot({ path: path.join(output, 'touch-textarea.png') });
    assert.ok(after > 20, `touch swipe must scroll long textarea (scrollTop=${after})`);
    await touchDrag(page, client, to, from);
    await sleep(500);
    const back = await ta.locator.evaluate(el => el.scrollTop);
    assert.ok(back < after - 20, `reverse touch swipe must scroll textarea back (scrollTop=${back})`);
  });
}

async function testCodeEditorTouchScroll(browser, errors) {
  await withTouchPage(browser, 'light', errors, async (page, client) => {
    await openApp(page);
    await goTab(page, '更多');
    await clickRow(page, '配置文件与备份');
    await clickRow(page, '编辑原文');
    const ta = page.locator('textarea.mh-code-ta');
    await ta.waitFor({ state: 'attached', timeout: 10000 });
    await sleep(800);
    const longText = Array.from({ length: 80 }, (_, i) => `long-key-${i}: ${'x'.repeat(160)}`).join('\n');
    await ta.evaluate((el, value) => { el.value = value; el.dispatchEvent(new Event('input', { bubbles: true })); }, longText);
    await sleep(800);
    const measure = () => ta.evaluate(el => {
      let root = el.parentElement;
      while (root && !/(auto|scroll)/.test(getComputedStyle(root).overflowY)) root = root.parentElement;
      const touchAction = getComputedStyle(el).touchAction;
      if (!root) return { touchAction, root: null };
      const rect = root.getBoundingClientRect();
      return {
        touchAction,
        root: {
          clientWidth: root.clientWidth, scrollWidth: root.scrollWidth, clientHeight: root.clientHeight,
          scrollHeight: root.scrollHeight, scrollTop: root.scrollTop, scrollLeft: root.scrollLeft,
          box: { x: rect.x, y: rect.y, width: rect.width, height: rect.height },
        },
      };
    });
    const initial = await measure();
    assert.ok(initial.root, 'code editor must have a scroll container');
    assert.equal(initial.touchAction, 'pan-x pan-y', 'code editor textarea must allow both pan axes');
    assert.ok(initial.root.scrollHeight > initial.root.clientHeight + 20, 'code editor must overflow vertically');
    assert.ok(initial.root.scrollWidth > initial.root.clientWidth + 20, 'code editor must overflow horizontally');
    const cx = initial.root.box.x + initial.root.box.width / 2;
    const cy = initial.root.box.y + initial.root.box.height / 2;
    await touchDrag(page, client, { x: cx, y: cy + 120 }, { x: cx, y: cy - 120 });
    await sleep(400);
    const afterVertical = await measure();
    await touchDrag(page, client, { x: cx + 120, y: cy }, { x: cx - 120, y: cy });
    await sleep(400);
    const afterHorizontal = await measure();
    assert.ok(afterVertical.root.scrollTop > 20, `code editor must scroll vertically by touch (scrollTop=${afterVertical.root.scrollTop})`);
    assert.ok(afterHorizontal.root.scrollLeft > 20, `code editor must scroll horizontally by touch (scrollLeft=${afterHorizontal.root.scrollLeft})`);
  });
}

(async () => {
  fs.mkdirSync(output, { recursive: true });
  const errors = [];
  const browser = await chromium.launch({ headless: true, executablePath: process.env.CHROME_PATH || undefined });
  try {
    await testComposeTouchAndMaterial(browser, errors);
    await testLongTextareaTouchScroll(browser, errors);
    await testCodeEditorTouchScroll(browser, errors);
    assert.deepEqual(errors, []);
    console.log(JSON.stringify({
      result: 'PASS',
      checks: ['compose-canvas-touch-scroll', 'material-press-feedback', 'long-textarea-touch-scroll', 'code-editor-touch-scroll'],
      screenshots: output,
      errors,
    }, null, 2));
  } finally {
    await browser.close();
  }
})().catch(error => { console.error(error); process.exitCode = 1; });
