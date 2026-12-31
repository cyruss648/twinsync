import test from 'node:test';
import assert from 'node:assert/strict';
import { setImmediate as flush } from 'node:timers/promises';
import { readFile } from 'node:fs/promises';
import { fakeTime, target } from './fixtures.mjs';

// A popup gets its own document and lifetime in each test. The simulated
// runtime records requests, but never opens a tab, a port or a network URL.
async function popup(t, tabReply) {
  const html = await readFile(new URL('../shared/popup.html', import.meta.url), 'utf8');
  const items = {};
  for (const [, id] of html.matchAll(/ id="([^"]+)"/g)) {
    items[id] = { dataset: {}, addEventListener(type, fn) { this[type] = fn; } };
  }
  const clock = fakeTime(), requests = [];
  const state = {
    side: 'chrome', phase: 'connected', paired: true, busy: false, pending: false, reloading: false,
    instance: '01234567', extensionVersion: '8.9.0', managed: true, detail: '已连接'
  };
  let poll, nextReply;
  const tab = { id: target.tabId, windowId: target.windowId, active: true, url: target.origin + '/private?q=test' };
  const mocks = {
    browser: {
      tabs: { async query() { return tabReply ?? [tab]; } },
      runtime: {
        getManifest() { return { version: '9.0.1' }; },
        async sendMessage(message) {
          requests.push(message);
          const reply = nextReply;
          nextReply = undefined;
          return reply || { ...state };
        }
      }
    },
    document: { getElementById: id => items[id] }, window: { addEventListener() {} },
    setInterval(fn) { poll = fn; return 1; },
    setTimeout: clock.setTimeout, clearTimeout: clock.clearTimeout
  };
  const previous = Object.getOwnPropertyDescriptors(globalThis);
  t.after(() => {
    for (const key of Object.keys(mocks)) {
      if (previous[key]) Object.defineProperty(globalThis, key, previous[key]);
      else delete globalThis[key];
    }
  });
  Object.assign(globalThis, mocks);
  await import('../shared/popup.js?view=' + crypto.randomUUID());
  await flush();
  return { items, requests, state, poll, clock, delay(reply) { nextReply = reply; } };
}

test('a stalled tab query cannot hide the version or block reconnect', async t => {
  const tab = Promise.withResolvers();
  const { items, requests, state, clock } = await popup(t, tab.promise);
  assert.match(items.extension.textContent, /8\.9\.0/);
  assert.equal(items.instance.textContent, state.instance);
  assert.equal(items.fill.disabled, true);
  assert.equal(items.reconnect.disabled, false);
  await items.reconnect.click();
  assert.deepEqual(requests.map(m => m.action), ['state', 'reconnect']);
  await clock.advance(4000);
  tab.resolve([{ id: 99, active: true, url: target.origin }]);
  await flush();
  assert.equal(items.site.textContent, '此页面无法使用密码库');
  assert.equal(items.manage.disabled, true);
  assert.equal(items.refresh.disabled, false);
});

test('popup distinguishes the running version and marker from a newly staged popup file', async t => {
  const { items, state, poll } = await popup(t);
  assert.match(items.extension.textContent, /8\.9\.0.*固定目录.*托管/);
  assert.equal(items.site.textContent, target.origin);
  assert.equal(items.instance.textContent, state.instance);
  state.managed = false;
  await poll();
  assert.match(items.extension.textContent, /8\.9\.0.*迁往固定目录/);
  assert.equal(items.manage.disabled, false);
  state.reloading = true;
  await poll();
  assert.match(items.message.textContent, /重载/);
  for (const id of ['manage', 'fill', 'refresh', 'reconnect']) assert.equal(items[id].disabled, true);
  // A legacy background reply has neither version nor managed fields.
  delete state.managed;
  delete state.extensionVersion;
  state.reloading = false;
  await poll();
  assert.match(items.extension.textContent, /9\.0\.1.*尚未确认/);
  assert.equal(items.reconnect.disabled, false);
});

test('an older delayed popup poll cannot overwrite a newer action response', async t => {
  const { items, requests, state, poll, delay } = await popup(t);
  const stale = Promise.withResolvers();
  delay(stale.promise);
  const pending = poll();
  await poll();
  state.notice = '已通知双栖刷新书签。';
  await items.refresh.click();
  stale.resolve({ ...state, notice: '过期', managed: false });
  await pending;
  assert.deepEqual(requests.map(m => m.action), ['state', 'state', 'refresh']);
  assert.equal(items.message.textContent, state.notice);
  assert.equal(items.extension.dataset.managed, 'true');
});

test('Zen popup separates browser updates, temporary use and unknown installs without asserting a signature', async t => {
  const { items, state, poll } = await popup(t);
  Object.assign(state, { side: 'zen', managed: false, installation: 'normal' });
  await poll();
  assert.equal(items.browser.textContent, 'Zen');
  assert.match(items.extension.textContent, /8\.9\.0.*正常安装.*浏览器管理/);
  assert.equal(items.extension.dataset.installation, 'normal');
  assert.doesNotMatch(items.extension.textContent, /签名|固定目录|临时|迁往/);
  for (const managed of [true, false]) {
    state.managed = managed;
    state.installation = 'development';
    await poll();
    assert.match(items.extension.textContent, /临时加载.*重启 Zen.*重新载入/);
    assert.equal(items.extension.textContent.includes('固定目录'), managed);
    for (const installation of [undefined, 'unknown', 'admin']) {
      state.installation = installation;
      await poll();
      assert.match(items.extension.textContent, /安装方式未确认/);
      assert.doesNotMatch(items.extension.textContent, /正常安装|签名|迁往|临时加载/);
    }
  }
});

test('a lost popup response resumes polling without resending the vault action', async t => {
  const { items, requests, state, poll, delay, clock } = await popup(t);
  const lost = Promise.withResolvers();
  delay(lost.promise);
  const pending = items.manage.click();
  await items.manage.click();
  await poll();
  assert.equal(items.manage.disabled, true);
  await clock.advance(5000);
  await pending;
  assert.equal(items.state.dataset.phase, 'offline');
  state.pending = true;
  await poll();
  assert.equal(items.state.dataset.phase, 'connected');
  assert.equal(items.manage.disabled, true);
  state.pending = false;
  await poll();
  lost.resolve({ ...state, pending: true });
  await flush();
  assert.equal(items.manage.disabled, false);
  assert.deepEqual(requests.map(m => m.action), ['state', 'manage', 'state', 'state']);
  assert.deepEqual(requests[1].context, target);
  assert(!JSON.stringify(requests).includes('private'));
});
