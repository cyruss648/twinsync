import test from 'node:test';
import assert from 'node:assert/strict';
import { setImmediate as flush } from 'node:timers/promises';
import { createHash } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { fakeBridge, ids, scopes, target } from './fixtures.mjs';

for (const side of ['chrome', 'zen']) {
  test(side + ' manifest pins the native origin and does not request persistent site permissions', async () => {
    const source = new URL('../' + side + '/manifest.json', import.meta.url);
    const manifest = JSON.parse(await readFile(source, 'utf8'));
    assert.equal(manifest.manifest_version, 3);
    assert.deepEqual(manifest.permissions.sort(), ['activeTab','alarms','bookmarks','nativeMessaging','scripting','storage']);
    assert.equal(manifest.host_permissions, undefined);
    assert.equal(manifest.content_scripts, undefined);
    assert.equal(manifest.incognito, 'not_allowed');
    if (side === 'chrome') {
      const code = createHash('sha256').update(Buffer.from(manifest.key, 'base64')).digest('hex').slice(0, 32)
        .replace(/./g, n => 'abcdefghijklmnop'[parseInt(n, 16)]);
      assert.equal(code, ids.chrome);
      assert.equal(manifest.background.service_worker, 'background.js');
    } else {
      assert.equal(manifest.browser_specific_settings.gecko.id, ids.zen);
      assert.deepEqual(manifest.background.scripts, ['background.js']);
    }
    for (const [size, name] of Object.entries(manifest.icons)) {
      const image = await readFile(new URL('../shared/' + name, import.meta.url));
      assert.equal(image.readUInt32BE(16), Number(size));
      assert.equal(image.readUInt32BE(20), Number(size));
    }
  });

  test(side + ' handshake, strict unpaired gate, read, apply and stable reconnect ID', async () => {
    const { api, ports, clock, storage, popup, calls, queries, writes, alarms } = await fakeBridge(side);
    const [port] = ports;
    assert.equal(port.host, 'app.twinsync.local');
    assert.equal(alarms[0].options.periodInMinutes, 1);
    const [hello] = port.out;
    assert.equal(hello.side, side);
    assert.equal(hello.type, 'hello');
    assert.equal(hello.instance, storage.instance);
    assert.deepEqual(Object.keys(storage), ['instance']);
    assert(!JSON.stringify(hello).includes('example.test'));
    const read = { type: 'read', request: 'read', ...scopes[side] };
    const apply = { type: 'apply', request: 'apply', ...scopes[side], operations: [
      { id: 'new', side, kind: 'create', after: { id: '@new.n', parent: '@bar', title: '测试' } }
    ] };
    await port.pair(false);
    await port.send(read);
    await port.send({ ...apply, request: 'before-pairing' });
    await popup('manage');
    await popup('fill');
    api.bookmarks.onChanged.emit('7');
    await clock.advance(600);
    assert.deepEqual(port.out.map(m => m.type), ['hello', 'error', 'error']);
    assert(!calls.includes('tree'));
    assert.deepEqual(queries, []);
    assert.deepEqual(writes, []);
    await port.pair(true);
    await port.send(read);
    assert.equal(port.out.at(-1).type, 'snapshot');
    assert.equal(port.out.at(-1).snapshot.items.length, 3);
    assert.deepEqual(port.out.at(-1).snapshot.protectedFolders, ['4']);
    port.onMessage.emit(apply);
    await port.send(apply);
    await port.send(apply);
    assert.deepEqual(port.out.at(-1), { type: 'applied', request: 'apply', ids: { '@new.n': '100' } });
    assert.deepEqual(writes, ['create:100']);
    await clock.advance(500);
    assert.deepEqual(port.out.at(-1), { type: 'changed' });
    await popup('reconnect');
    await flush();
    assert(port.closed);
    assert.equal(ports.length, 2);
    assert.deepEqual(ports[1].out[0], hello);
    await port.send(apply);
    assert.deepEqual(writes, ['create:100']);
  });
}

test('native disconnection uses backoff and a wake alarm, with one live port', async () => {
  const { api, ports, clock, popup, alarms } = await fakeBridge();
  await ports[0].pair();
  ports[0].onDisconnect.emit();
  assert.equal((await popup('state')).phase, 'offline');
  await clock.advance(1499);
  assert.equal(ports.length, 1);
  await clock.advance(1);
  assert.equal(ports.length, 2);
  api.runtime.onStartup.emit();
  api.runtime.onInstalled.emit();
  api.alarms.onAlarm.emit(alarms[0]);
  assert.equal(ports.length, 2);
  await clock.advance(12000);
  assert(ports[1].closed);
  api.alarms.onAlarm.emit(alarms[0]);
  await flush();
  assert.equal(ports.length, 3);
  await ports[2].pair();
  assert.equal((await popup('state')).phase, 'connected');
});

test('bookmark events debounce, bulk import pauses, manual refresh sends no private data', async () => {
  const { api, ports, clock, popup } = await fakeBridge();
  const [port] = ports;
  await port.pair();
  const { bookmarks } = api;
  bookmarks.onChanged.emit();
  bookmarks.onCreated.emit();
  bookmarks.onRemoved.emit();
  await clock.advance(449);
  assert.equal(port.out.length, 1);
  await clock.advance(1);
  assert.deepEqual(port.out.at(-1), { type: 'changed' });
  bookmarks.onImportBegan.emit();
  bookmarks.onChanged.emit();
  await clock.advance(1000);
  assert.equal(port.out.length, 2);
  await port.send({ type: 'read', request: 'during-import', ...scopes.chrome });
  assert.equal(port.out.at(-1).type, 'error');
  bookmarks.onImportEnded.emit();
  await clock.advance(500);
  await popup('refresh');
  assert.deepEqual(port.out.slice(-2), [{ type: 'changed' }, { type: 'changed' }]);
});

test('switched roots return an error then negotiate a fresh handshake', async () => {
  const { ports, nodes, clock } = await fakeBridge();
  await ports[0].pair();
  nodes.get('1').syncing = true;
  await ports[0].send({ type: 'read', request: 'new-roots', ...scopes.chrome });
  assert.equal(ports[0].out.at(-1).type, 'error');
  await clock.advance(1600);
  assert(ports[0].closed);
  assert.equal(ports[1].out[0].roots[0].syncing, true);
});

test('revoking pairing during a slow read discards the entire snapshot', async () => {
  const { api, ports } = await fakeBridge();
  const [port] = ports;
  await port.pair();
  const original = api.bookmarks.getTree;
  let finish;
  api.bookmarks.getTree = () => new Promise(resolve => { finish = resolve; });
  port.onMessage.emit({ type: 'read', request: 'slow', ...scopes.chrome });
  await flush();
  await port.pair(false);
  await port.pair(true);
  finish(await original());
  await flush();
  assert.equal(port.out.at(-1).type, 'error');
  assert(!port.out.some(m => m.type === 'snapshot'));
});

test('browser exceptions and their private URLs never reach the host or popup', async () => {
  const { ports, popup } = await fakeBridge();
  await ports[0].pair();
  await ports[0].send({ type: 'apply', request: 'bad', ...scopes.chrome, operations: [{
    id: 'unknown', side: 'chrome', kind: 'update',
    before: { id: '404', parent: '@bar', title: 'private' },
    after: { id: '404', parent: '@bar', title: 'new' }
  }] });
  const response = ports[0].out.at(-1);
  assert.equal(response.type, 'error');
  assert(!JSON.stringify([response, await popup('state')]).includes('do-not-leak.test'));
});

test('only the extension popup can initiate vault actions', async () => {
  const { api, ports, sender, injections, popup } = await fakeBridge();
  const [port] = ports;
  await port.pair();
  for (const wrong of [{ ...sender, id: 'other' }, { ...sender, url: 'https://example.test' }, { ...sender, tab: {} }]) {
    const accepted = api.runtime.onMessage.emit({ type: 'popup', action: 'fill', context: target }, wrong, assert.fail);
    assert.deepEqual(accepted, [false]);
  }
  await port.send({ type: 'credential', request: 'unsolicited', origin: target.origin, username: 'test', password: 'fake' });
  assert.equal(injections.length, 0);
  assert.equal(port.out.length, 1);
  await popup('manage');
  const vault = port.out.at(-1);
  assert.equal(vault.type, 'manage');
  assert.equal(vault.origin, target.origin);
  assert(!JSON.stringify(vault).includes('?secret'));
  assert.deepEqual(Object.keys(vault).sort(), ['origin','request','type']);
  await port.send({ type: 'credential', request: vault.request, origin: target.origin, username: 'test', password: 'fake' });
  assert.equal(injections.length, 0);
  await port.send({ type: 'result', request: vault.request, message: '已取消' });
  assert.equal((await popup('state')).pending, false);
});

test('one credential response fills only the original top document and never persists or echoes a secret', async () => {
  const { ports, popup, queries, storage, injections } = await fakeBridge();
  const [port] = ports;
  await port.pair();
  await popup('fill');
  const flow = port.out.at(-1);
  assert.equal(flow.type, 'fill');
  assert.deepEqual(injections[0].target, { tabId: 42, frameIds: [0] });
  assert.deepEqual(injections[0].args, [target.origin, null]);
  const reply = { type: 'credential', request: flow.request, origin: target.origin, username: 'dummy-user', password: 'TEST_ONLY' };
  port.onMessage.emit(reply);
  port.onMessage.emit(reply);
  await flush();
  assert.deepEqual(queries, [42,42]);
  assert.equal(injections.length, 2);
  assert.deepEqual(injections[1].target, { tabId: 42, documentIds: ['original-document'] });
  assert.equal(injections[1].world, 'ISOLATED');
  assert.deepEqual(port.out.at(-1), { type: 'filled', request: flow.request, ok: true });
  assert(!JSON.stringify([await popup('state'), storage, port.out]).match(/TEST_ONLY|dummy-user|secret=fake/));
});

test('reject stale origin, changed tab, inactive window, closed pairing, expired or invalid requests', async () => {
  for (const reason of ['origin', 'tab', 'new-url', 'inactive', 'window', 'unpaired', 'expired', 'wrong-request']) {
    const { ports, popup, current, injections, clock } = await fakeBridge();
    const [port] = ports;
    await port.pair();
    await popup('fill');
    const { request } = port.out.at(-1);
    const response = { type: 'credential', request, origin: target.origin, username: 'dummy', password: 'test' };
    if (reason === 'origin') response.origin = 'https://other.example.test';
    if (reason === 'tab') current.id++;
    if (reason === 'new-url') current.url = 'https://login.example.test:9555/';
    if (reason === 'inactive') current.active = false;
    if (reason === 'window') current.windowId++;
    if (reason === 'unpaired') await port.pair(false);
    if (reason === 'expired') await clock.advance(120001);
    if (reason === 'wrong-request') response.request = 'other';
    await port.send(response);
    assert.equal(injections.length, 1, reason);
    assert(!port.out.some(m => m.type === 'filled' && m.ok));
  }
});

test('a multiline username or password is refused before transmitting any account data to the tab', async () => {
  for (const field of ['username', 'password']) {
    for (const newline of ['\r', '\n', '\r\n']) {
      const { ports: [port], popup, injections, storage } = await fakeBridge();
      await port.pair();
      await popup('fill');
      const { request } = port.out.at(-1);
      const response = { type: 'credential', request, origin: target.origin, username: 'dummy', password: 'test' };
      response[field] = 'private-first' + newline + 'private-second';
      await port.send(response);
      assert.equal(injections.length, 1);
      assert.deepEqual(injections[0].args, [target.origin, null]);
      assert.deepEqual(port.out.at(-1), { type: 'filled', request, ok: false });
      const notice = await popup('state');
      assert.match(notice.notice, /换行/);
      assert(!JSON.stringify([port.out, notice, storage]).includes('private-first'));
    }
  }
});

test('default browser timers preserve the Window or ServiceWorkerGlobalScope receiver', async () => {
  const set = globalThis.setTimeout;
  const clear = globalThis.clearTimeout;
  const calls = [];
  try {
    globalThis.setTimeout = function (...args) {
      assert.equal(this, globalThis);
      calls.push('set');
      return set(...args);
    };
    globalThis.clearTimeout = function (...args) {
      assert.equal(this, globalThis);
      calls.push('clear');
      return clear(...args);
    };
    for (const side of ['chrome', 'zen']) {
      const { ports } = await fakeBridge(side, true);
      assert.equal(ports[0].out[0].type, 'hello');
      await ports[0].pair();
    }
    assert(calls.includes('set') && calls.includes('clear'));
  } finally {
    globalThis.setTimeout = set;
    globalThis.clearTimeout = clear;
  }
});
