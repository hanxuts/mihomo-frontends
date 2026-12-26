'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { chromium } = require(process.env.PLAYWRIGHT_MODULE || 'playwright');
const output = path.resolve(__dirname, '../../dist/ui-review');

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

async function pickBox(page, locator, { bottom = 0, top = 0, last = false } = {}) {
  const viewport = page.viewportSize();
  const count = await locator.count().catch(() => 0);
  for (let step = 0; step < count; step++) {
    const index = last ? count - 1 - step : step;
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

async function waitForBox(page, locator, { bottom = 0, top = 0, last = false, timeout = 15000, description = 'element' } = {}) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    const found = await pickBox(page, locator, { bottom, top, last });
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
  const roleTab = page.getByRole('tab', { name: pattern });
  const selected = await pickNavBox(page, roleTab);
  if (selected) return selected;
  const roleButton = page.getByRole('button', { name: pattern });
  const clickable = await pickNavBox(page, roleButton);
  if (clickable) return clickable;
  const text = page.getByText(pattern);
  const label = await pickNavBox(page, text);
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
  for (const name of ['首页', '代理', '连接', '设置']) {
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

function rowCandidates(page, title) {
  const pattern = titlePattern(title);
  return [
    page.getByRole('button', { name: pattern }),
    page.getByRole('menu', { name: pattern }),
    page.getByText(pattern),
    page.getByText(title, { exact: true }),
  ];
}

async function findRow(page, title, bottom = 0) {
  for (const candidate of rowCandidates(page, title)) {
    const found = await pickBox(page, candidate, { bottom });
    if (found) return found;
  }
  return null;
}

async function visibleRow(page, title) {
  return findRow(page, title, await hasFloatingNav(page) ? 92 : 20);
}

async function revealRow(page, title, timeout = 20000) {
  const viewport = page.viewportSize();
  await page.mouse.move(viewport.width / 2, viewport.height * 0.55);
  const current = await visibleRow(page, title);
  if (current) return current;
  await page.mouse.wheel(0, -100000);
  await page.waitForTimeout(350);
  const deadline = Date.now() + timeout;
  let settleAttempts = 0;
  while (Date.now() < deadline) {
    const found = await visibleRow(page, title);
    if (found) return found;
    if (!(await findRow(page, title, 0)) && settleAttempts < 4) {
      settleAttempts++;
      await page.waitForTimeout(200);
      continue;
    }
    await page.mouse.wheel(0, 240);
    await page.waitForTimeout(300);
  }
  throw new Error(`Row not revealed: ${title}`);
}

async function clickRow(page, title) {
  for (let attempt = 0; attempt < 2; attempt++) {
    await revealRow(page, title);
    await page.waitForTimeout(200);
    const fresh = await visibleRow(page, title);
    if (fresh) {
      await clickBox(page, fresh.box);
      await page.waitForTimeout(600);
      return;
    }
  }
  assert.fail(`row must remain visible before click: ${title}`);
}

async function browserBack(page) {
  await page.evaluate(() => history.back());
  await page.waitForTimeout(500);
}

async function scrollTop(page) {
  const viewport = page.viewportSize();
  await page.mouse.move(viewport.width / 2, viewport.height * 0.55);
  await page.mouse.wheel(0, -100000);
  await page.waitForTimeout(350);
}

async function firstVisibleInput(page, selector = 'textarea, input:not([type="password"])') {
  return waitForBox(page, page.locator(selector), { bottom: 0, description: `input ${selector}` });
}

async function clearDraftWithUndo(page) {
  const save = page.getByRole('button', { name: '保存', exact: true });
  const undo = page.getByRole('button', { name: '撤销', exact: true });
  const undoBox = await waitForBox(page, undo, { description: 'undo button' });
  const saveBox = await waitForBox(page, save, { description: 'save button' });
  const navTop = await floatingNavTop(page);
  assert.ok(Number.isFinite(navTop), 'floating navigation bar must be visible');
  assert.ok(saveBox.box.y + saveBox.box.height <= navTop, `保存 must be above the floating navigation bar (save bottom=${saveBox.box.y + saveBox.box.height}, nav top=${navTop})`);
  assert.ok(undoBox.box.y + undoBox.box.height <= navTop, `撤销 must be above the floating navigation bar (undo bottom=${undoBox.box.y + undoBox.box.height}, nav top=${navTop})`);
  assert.equal(await undoBox.locator.isEnabled(), true, '撤销 must be enabled');
  assert.equal(await saveBox.locator.isEnabled(), true, '保存 must be enabled');
  await clickBox(page, undoBox.box);
  await until(async () => !(await pickBox(page, save)), 'undo clears the save bar');
  await page.waitForTimeout(400);
}

async function selectWifiOnly(page) {
  await clickRow(page, '运行条件');
  const option = await waitForBox(page, page.getByText('仅在所列 Wi-Fi', { exact: true }), {
    last: true,
    timeout: 10000,
    description: '仅在所列 Wi-Fi option',
  });
  await clickBox(page, option.box);
  await page.waitForTimeout(500);
  await waitForBox(page, page.getByRole('button', { name: '保存', exact: true }), {
    timeout: 5000,
    description: 'save button after Wi-Fi condition change',
  });
}

(async () => {
  fs.mkdirSync(output, { recursive: true });
  const browser = await chromium.launch({ headless: true, executablePath: process.env.CHROME_PATH || undefined });
  try {
    const context = await browser.newContext({ viewport: { width: 393, height: 852 }, deviceScaleFactor: 1, colorScheme: 'light' });
    const external = [];
    await context.route('**/*', async route => {
      const url = new URL(route.request().url());
      if (url.origin !== origin) {
        external.push(url.href);
        await route.abort();
      } else {
        await route.continue();
      }
    });
    const page = await context.newPage();
    const errors = [];
    page.on('pageerror', error => errors.push(error.message));
    page.on('console', message => {
      if (/(?:duplicate|already used|same key|key.*used)/i.test(message.text())) errors.push(message.text());
    });
    await page.goto(webuiUrl, { waitUntil: 'domcontentloaded' });
    await page.locator('#loading').waitFor({ state: 'detached', timeout: 60000 });
    assert.equal(await page.title(), 'Mihomo eBPF', 'document title must use the module brand');
    await waitForBox(page, page.getByText('Mihomo eBPF', { exact: true }), {
      timeout: 10000,
      description: 'home brand title',
    });
    await navigationTarget(page, '首页');
    for (const name of ['首页', '代理', '连接', '设置']) {
      assert.ok(await findNavigation(page, name), `primary navigation must include ${name}`);
    }
    assert.equal(await findNavigation(page, '更多'), null, '更多 must not remain a primary tab');
    assert.equal(await findNavigation(page, '设备'), null, '设备 must not remain a primary tab');
    for (const name of ['连接', '日志', '内核配置']) {
      await waitForBox(page, page.getByText(name, { exact: true }), {
        timeout: 10000,
        description: `home shortcut ${name}`,
      });
    }
    assert.equal(await page.getByText('面板', { exact: true }).count(), 0, 'home must not keep a panel shortcut');
    await page.waitForTimeout(900);
    await page.screenshot({ path: path.join(output, 'overview-light.png') });
    await page.mouse.move(196, 500);
    await page.mouse.wheel(0, 500);
    await page.waitForTimeout(1000);
    assert.equal(await hasFloatingNav(page), false, 'scrolling down must hide the bottom navigation');
    await page.mouse.wheel(0, -250);
    await page.waitForTimeout(1200);
    assert.equal(await hasFloatingNav(page), true, 'scrolling up must restore the bottom navigation');
    await scrollTop(page);

    const initialNav = await navigationTarget(page, '首页');
    await page.evaluate(() => document.documentElement.style.setProperty('--safe-area-inset-bottom', '44px'));
    await until(async () => {
      const current = await navigationTarget(page, '首页');
      return current && Math.abs(current.box.y - (initialNav.box.y - 44)) <= 1;
    }, 'bottom navigation must follow the injected safe-area inset');
    const insetNav = await navigationTarget(page, '首页');
    const composeBottom = await page.locator('#composeApp').evaluate(el => el.getBoundingClientRect().bottom);
    assert.ok(insetNav.box.y + insetNav.box.height <= composeBottom, 'bottom navigation must stay inside the safe viewport');
    await page.evaluate(() => document.documentElement.style.setProperty('--safe-area-inset-bottom', '0px'));
    await until(async () => {
      const current = await navigationTarget(page, '首页');
      return current && Math.abs(current.box.y - initialNav.box.y) <= 1;
    }, 'bottom navigation must restore after clearing the safe-area inset');

    await goTab(page, '设置');
    await page.waitForTimeout(400);
    for (const title of ['设备', 'Tailscale', '共享高级设置', '内核配置', '更新', 'Sub-Store', '配置文件与备份', '网页管理', '设备控制', '日志', '重新运行向导']) {
      await revealRow(page, title);
    }
    await scrollTop(page);
    assert.equal(await page.getByText(/zashboard/i).count(), 0, 'settings page must not expose the zashboard launcher');
    await page.screenshot({ path: path.join(output, 'settings-entries-light.png') });
    await clickRow(page, '更新');
    await waitForBox(page, page.getByText('程序', { exact: true }), {
      timeout: 10000,
      description: 'updates program group',
    });
    await clickRow(page, '面板');
    await waitForBox(page, page.getByText('面板已更新，浏览器里刷新一下即可', { exact: true }), {
      timeout: 10000,
      description: 'panel upgrade result',
    });
    assert.equal(await page.evaluate(() => window.__dashboardUpgradeCount), 1, 'panel update must call dashboardUpgrade once');
    await page.waitForTimeout(300);
    await page.screenshot({ path: path.join(output, 'updates-light.png') });
    await browserBack(page);
    await page.waitForTimeout(600);
    await waitForBox(page, page.getByText('配置与内核', { exact: true }), {
      timeout: 10000,
      description: 'settings page after returning from updates',
    });
    await clickRow(page, '内核配置');
    await waitForBox(page, page.getByText('高级设置', { exact: true }), {
      timeout: 10000,
      description: 'profile advanced settings',
    });
    await page.waitForTimeout(300);
    await page.screenshot({ path: path.join(output, 'profile-light.png') });
    await browserBack(page);
    await page.waitForTimeout(600);
    await waitForBox(page, page.getByText('配置与内核', { exact: true }), {
      timeout: 10000,
      description: 'settings page after returning from profile',
    });
    await clickRow(page, '设备');
    await clickRow(page, '共享网卡');
    for (const choice of ['全部网卡', '仅所选', '排除所选']) {
      await waitForBox(page, page.getByText(choice, { exact: true }), {
        timeout: 10000,
        description: `shared interface segment ${choice}`,
      });
    }
    await page.waitForTimeout(500);
    await browserBack(page);
    await page.waitForTimeout(600);
    await browserBack(page);
    await page.waitForTimeout(600);
    await waitForBox(page, page.getByText('设备与网络', { exact: true }), {
      timeout: 10000,
      description: 'settings page after returning from devices',
    });

    await scrollTop(page);
    await waitForBox(page, page.getByText('启动', { exact: true }), {
      timeout: 10000,
      description: 'settings content',
    });
    await scrollTop(page);
    await page.screenshot({ path: path.join(output, 'settings-light.png') });
    const wifiRow = await findRow(page, '运行条件', await hasFloatingNav(page) ? 92 : 20);
    assert.ok(wifiRow, 'Wi-Fi condition row should be visible before opening the app picker');

    await clickRow(page, '不走代理的应用');
    const search = await firstVisibleInput(page);
    await search.locator.click({ force: true });
    await page.keyboard.type('music', { delay: 20 });
    await waitForBox(page, page.getByText(/com\.example\.music/), {
      timeout: 10000,
      description: 'music app row',
    });
    await until(async () => !(await pickBox(page, page.getByText(/com\.android\.settings/))), 'app search filters other packages');
    await page.waitForTimeout(300);
    await page.screenshot({ path: path.join(output, 'apps-light.png') });
    await browserBack(page);
    await page.waitForTimeout(600);

    await selectWifiOnly(page);
    assert.equal(await page.evaluate(() => window.__previewCalls.filter(call => call.operation === 'policySet').length), 0, 'editing Wi-Fi condition must not save before 保存');
    await clearDraftWithUndo(page);
    assert.equal(await page.evaluate(() => window.__previewCalls.filter(call => call.operation === 'policySet').length), 0, '撤销 must not send policySet');

    await selectWifiOnly(page);
    const save = await waitForBox(page, page.getByRole('button', { name: '保存', exact: true }), {
      timeout: 5000,
      description: 'save button',
    });
    const navTop = await floatingNavTop(page);
    assert.ok(Number.isFinite(navTop), 'floating navigation bar must be visible');
    assert.ok(save.box.y + save.box.height <= navTop, `保存 must be above the floating navigation bar (save bottom=${save.box.y + save.box.height}, nav top=${navTop})`);
    assert.equal(await save.locator.isEnabled(), true, '保存 must be enabled');
    await clickBox(page, save.box);
    await page.waitForFunction(() => window.__previewCalls.some(call => call.operation === 'policySet'));
    await page.waitForTimeout(500);
    await until(async () => !(await pickBox(page, page.getByRole('button', { name: '保存', exact: true }))), 'save bar closes after saving');
    const policyCalls = await page.evaluate(() => window.__previewCalls.filter(call => call.operation === 'policySet'));
    assert.equal(policyCalls.length, 1, '保存 must send policySet once');
    const saved = policyCalls[0].payload;
    assert.equal(saved.wifi_mode, 'only');
    assert.equal(saved.wifi_ssids, '家庭 Wi-Fi');
    assert.equal(saved.bypass_packages, 'com.android.settings\ncom.example.music');

    await scrollTop(page);
    await page.emulateMedia({ colorScheme: 'dark' });
    await page.waitForTimeout(700);
    await page.screenshot({ path: path.join(output, 'settings-dark.png') });

    await page.setViewportSize({ width: 320, height: 740 });
    await page.waitForTimeout(700);
    await scrollTop(page);
    for (const name of ['首页', '代理', '连接', '设置']) {
      const target = await navigationTarget(page, name);
      assert.ok(target.box.y + target.box.height / 2 > 740 - 150, `${name} must stay in the bottom bar at 320px`);
    }
    assert.equal(await findNavigation(page, '更多'), null, '320px navigation must not include 更多');
    await page.screenshot({ path: path.join(output, 'settings-320.png') });

    await page.setViewportSize({ width: 1440, height: 1000 });
    await page.waitForTimeout(900);
    await scrollTop(page);
    const wideSettings = await navigationTarget(page, '设置');
    assert.equal(await findNavigation(page, '更多'), null, 'wide navigation must not include 更多');
    assert.ok(wideSettings.box.y + wideSettings.box.height / 2 > 1000 - 150, 'wide navigation must be in the bottom bar');
    assert.ok(wideSettings.box.x + wideSettings.box.width / 2 > 130, 'wide navigation must not be in a left rail');
    await page.waitForTimeout(400);
    await page.screenshot({ path: path.join(output, 'wide-navigation.png') });
    await page.waitForTimeout(500);
    await page.screenshot({ path: path.join(output, 'wide-settings.png') });
    await goTab(page, '首页');
    await page.mouse.move(720, 500);
    await page.mouse.wheel(0, 500);
    await page.waitForTimeout(1000);
    assert.equal(await hasFloatingNav(page), false, 'landscape scrolling down must hide the bottom navigation');
    await page.mouse.wheel(0, -250);
    await page.waitForTimeout(1200);
    assert.equal(await hasFloatingNav(page), true, 'landscape scrolling up must restore the bottom navigation');
    await scrollTop(page);
    await goTab(page, '设置');
    await page.waitForTimeout(500);
    await clickRow(page, '日志');
    assert.equal(await findNavigation(page, '首页'), null, 'bottom navigation must be hidden on subpages');
    await browserBack(page);
    await page.waitForTimeout(600);
    const wideHome = await navigationTarget(page, '首页');
    assert.ok(wideHome.box.y + wideHome.box.height / 2 > 1000 - 150, 'landscape bottom navigation must return after leaving a subpage');

    assert.deepEqual(errors, []);
    assert.deepEqual(external, [], 'UI should load without external fonts or resources');
    console.log(JSON.stringify({ result: 'PASS', screenshots: output, backend: 'preview-server', errors, external }, null, 2));
  } finally {
    await browser.close();
  }
})().catch(error => { console.error(error); process.exitCode = 1; });
