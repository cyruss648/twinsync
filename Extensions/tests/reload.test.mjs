import test from 'node:test';
import assert from 'node:assert/strict';
import { setImmediate as flush } from 'node:timers/promises';
import { readFile } from 'node:fs/promises';
import { fakeBridge, scopes, target } from './fixtures.mjs';

const marker = '{"managed":true}';
const request = (changes = {}) => ({
  type: 'reloadExtension', request: crypto.randomUUID(), fromVersion: '1.0.3', targetVersion: '1.0.4', ...changes
});

async function session(side = 'chrome', options = {}) {
  const data = await fakeBridge(side, false, { fetchResource: async () => new Response(marker), ...options });
  const reloads = [];
  data.api.runtime.reload = (...args) => reloads.push(args);
  return { ...data, reloads, port: data.ports[0] };
}

async function refused(port, message = request()) {
  const before = port.out.length;
  await port.send(message);
  assert.equal(port.out.length, before + 1);
  const result = port.out.at(-1);
  assert.equal(result.type, 'reloadResult');
  assert.equal(result.request, message.request);
  assert.equal(result.ok, false);
  return result;
}

for (const side of ['chrome', 'zen']) {
  test(side + ' reports its actual running version and reads only its own local marker', async () => {
    const manifest = JSON.parse(await readFile(new URL('../' + side + '/manifest.json', import.meta.url)));
    const version = manifest.version === '7.8.9' ? '2.1.0' : '7.8.9';
    const reads = [];
    const { port, api, popup, storage } = await session(side, {
      version, fetchResource: async (url, options) => {
        reads.push([url, options]);
        return new Response(marker);
      }
    });
    assert.equal(reads.length, 1);
    assert.equal(reads[0][0], api.runtime.getURL('twinsync-managed.json'));
    assert.equal(reads[0][1].redirect, 'error');
    assert.equal(reads[0][1].cache, 'no-store');
    const [hello] = port.out;
    assert.equal(hello.extensionVersion, version);
    assert.equal(hello.managed, true);
    assert.equal((await popup('state')).extensionVersion, version);
    assert.equal((await popup('state')).managed, true);
    assert.deepEqual(Object.keys(storage), ['instance']);
    await port.pair();
    await refused(port, request({ fromVersion: manifest.version }));
    await port.send(request({ fromVersion: version, targetVersion: manifest.version }));
    assert.equal(port.out.at(-1).ok, true);
  });

  test(side + ' allows an idle upgrade or rollback only once and waits for a fresh hello', async () => {
    for (const targetVersion of ['1.0.4', '1.0.2', '0.0.1', '65535.65535.65535']) {
      const { port, popup, storage, writes, injections, reloads, clock } = await session(side);
      await port.pair();
      const action = request({ targetVersion, request: crypto.randomUUID().toUpperCase() });
      await port.send(action);
      assert.deepEqual(port.out.at(-1), { type: 'reloadResult', request: action.request, ok: true });
      assert.deepEqual(reloads, [[]]);
      assert.equal((await popup('state')).reloading, true);
      assert.equal((await popup('state')).extensionVersion, '1.0.3');
      await port.send(action);
      await port.send({ ...action, request: action.request.toLowerCase() });
      await refused(port);
      await port.send({ type: 'read', request: 'during-reload', ...scopes[side] });
      assert.equal(port.out.at(-1).type, 'error');
      assert.equal(port.out.at(-1).request, 'during-reload');
      await popup('reconnect');
      await popup('fill');
      assert(!port.closed);
      assert.deepEqual(injections, []);
      assert.deepEqual(writes, []);
      assert.deepEqual(Object.keys(storage), ['instance']);
      // A browser that did not restart must not leave the popup blocked forever.
      await clock.advance(5000);
      assert.equal((await popup('state')).reloading, false);
      await port.send(action);
      assert.equal(reloads.length, 1);
    }
  });

  test(side + ' leaves older unmanaged installations fully usable without enabling reload', async () => {
    for (const fetchResource of [
      async () => new Response(marker, { status: 404 }),
      async () => { throw new Error('private path'); },
      async () => ({ ok: true, redirected: true, arrayBuffer: async () => new TextEncoder().encode(marker).buffer }),
      ...['', 'true', '{}', '{"managed":false}', '{"managed":"true"}', marker + '\n',
        '\uFEFF' + marker, '{"managed":true,"extra":1}'].map(body => async () => new Response(body))
    ]) {
      const { port, popup, reloads } = await session(side, { fetchResource });
      assert.equal(port.out[0].managed, false);
      assert.equal((await popup('state')).managed, false);
      await port.pair();
      await refused(port);
      await port.send({ type: 'read', request: 'legacy-read', ...scopes[side] });
      assert.equal(port.out.at(-1).type, 'snapshot');
      assert.deepEqual(reloads, []);
      assert(!JSON.stringify([port.out, await popup('state')]).includes('private path'));
    }
  });
}

test('a stalled marker fetch or body cannot hold up hello or retroactively enable reload', async () => {
  for (const stage of ['fetch', 'body']) {
    const late = Promise.withResolvers();
    let signal;
    const { ports, popup, clock, reloads } = await session('chrome', {
      fetchResource: async (_, options) => {
        signal = options.signal;
        return stage === 'fetch' ? late.promise : { ok: true, arrayBuffer: () => late.promise };
      }
    });
    assert.equal(ports.length, 0);
    await clock.advance(250);
    assert(signal.aborted);
    assert.equal(ports[0].out[0].managed, false);
    late.resolve(stage === 'fetch' ? new Response(marker) : new TextEncoder().encode(marker).buffer);
    await flush();
    assert.equal((await popup('state')).managed, false);
    await ports[0].pair();
    await refused(ports[0]);
    assert.deepEqual(reloads, []);
  }
});

test('a changed marker is checked again on reconnect, and a non-extension URL is never fetched', async () => {
  const urls = [];
  const { api, popup, ports, reloads } = await session('zen', {
    fetchResource: async url => { urls.push(url); return new Response(marker); }
  });
  const getURL = api.runtime.getURL;
  api.runtime.getURL = path => path.endsWith('.json') ? 'https://outside.test/' + path : getURL(path);
  await popup('reconnect');
  await flush();
  assert.equal(ports[0].out[0].managed, true);
  assert.equal(ports[1].out[0].managed, false);
  assert.equal(urls.length, 1);
  await ports[1].pair();
  await refused(ports[1]);
  assert.deepEqual(reloads, []);
});

test('unpaired, repeated and stale port requests cannot be revived by pairing or reconnecting', async () => {
  const { port, ports, popup, reloads } = await session();
  const action = request();
  await refused(port, action);
  await port.pair(false);
  await refused(port);
  await port.pair(true);
  await port.send(action);
  await popup('reconnect');
  await flush();
  await ports[1].pair();
  await port.send(request());
  await ports[1].send(action);
  assert.deepEqual(reloads, []);
  await ports[1].send(request());
  assert.equal(reloads.length, 1);
});

test('only a UUID, matching source and distinct canonical destination can request a reload', async () => {
  const { port, reloads } = await session();
  await port.pair();
  for (const value of [null, 1, '', 'id', crypto.randomUUID() + '\n', 'X'.repeat(36)]) {
    await port.send(request({ request: value }));
  }
  await port.send({ type: 'reload', request: crypto.randomUUID() });
  await port.send({ type: 'reloadResult', request: crypto.randomUUID(), ok: true });
  assert.equal(port.out.length, 1);
  for (const value of [null, undefined, {}, 1, '', '1.0.3', '1.0', '1.0.0.1', '0.0.0', '0.0.00',
    '01.0.4', '1.00.4', '1.0.04', '1.0.65536', '-1.1.0', '1.0.4\n', ' 1.0.4', '1.0.4-beta']) {
    await refused(port, request({ targetVersion: value }));
  }
  for (const value of [null, '1.0.4', '1.0.03', ['1.0.3']]) {
    await refused(port, request({ fromVersion: value }));
  }
  assert.deepEqual(reloads, []);
});

test('bookmark import and debounce keep their notification and reject reload until delivery', async () => {
  const { api, clock, port, reloads } = await session();
  await port.pair();
  api.bookmarks.onImportBegan.emit();
  await refused(port);
  api.bookmarks.onChanged.emit();
  api.bookmarks.onImportEnded.emit();
  await clock.advance(449);
  const action = request();
  await refused(port, action);
  await clock.advance(1);
  assert.deepEqual(port.out.at(-1), { type: 'changed' });
  await port.send(action);
  assert.deepEqual(reloads, []);
  await port.send(request());
  assert.equal(reloads.length, 1);
});

test('queued reads and writes reject reload before execution and until the last changed event', async () => {
  const { api, port, reloads, clock, writes } = await session();
  await port.pair();
  const gate = Promise.withResolvers(), getTree = api.bookmarks.getTree;
  api.bookmarks.getTree = () => gate.promise;
  port.onMessage.emit({ type: 'read', request: 'read', ...scopes.chrome });
  port.onMessage.emit({ type: 'apply', request: 'apply', ...scopes.chrome, operations: [
    { id: 'new', side: 'chrome', kind: 'create', after: { id: '@new.n', parent: '@bar', title: '测试' } }
  ] });
  await refused(port);
  await refused(port);
  gate.resolve(await getTree());
  await flush();
  assert.deepEqual(writes, ['create:100']);
  assert.equal(port.out.at(-1).type, 'applied');
  await refused(port);
  await clock.advance(450);
  assert.equal(port.out.at(-1).type, 'changed');
  assert.deepEqual(reloads, []);
});

test('a read started on a disconnected port must settle before reloading a new connection', async () => {
  const { api, port, ports, reloads, clock } = await session();
  await port.pair();
  const gate = Promise.withResolvers(), getTree = api.bookmarks.getTree;
  api.bookmarks.getTree = () => gate.promise;
  await port.send({ type: 'read', request: 'first-port', ...scopes.chrome });
  port.onDisconnect.emit();
  await clock.advance(1500);
  await ports[1].pair();
  await refused(ports[1]);
  gate.resolve(await getTree());
  await flush();
  assert.deepEqual(reloads, []);
  await ports[1].send(request());
  assert.equal(reloads.length, 1);
});

test('vault authorization and fill are independent from reload receipts and unrelated replies', async () => {
  for (const action of ['manage', 'fill']) {
    const { popup, port, reloads } = await session();
    await port.pair();
    await popup(action);
    const flow = port.out.at(-1);
    assert.equal(flow.type, action);
    await refused(port, request({ request: flow.request }));
    await port.send({ type: 'reloadResult', request: flow.request, ok: false });
    await port.send({ type: 'result', request: crypto.randomUUID() });
    assert.equal((await popup('state')).pending, true);
    await refused(port);
    await port.send({ type: 'result', request: flow.request, message: '已取消' });
    assert.equal((await popup('state')).pending, false);
    assert.deepEqual(reloads, []);
    await port.send(request());
    assert.equal(reloads.length, 1);
  }
});

test('even after a vault timeout, an outstanding tab check or fill cannot be interrupted', async () => {
  for (const stage of ['inspect', 'fill']) {
    const { api, popup, port, clock, reloads, current } = await session('zen');
    await port.pair();
    const gate = Promise.withResolvers();
    let reply;
    if (stage === 'inspect') {
      api.tabs.get = () => gate.promise;
      reply = popup('fill');
    } else {
      await popup('fill');
      const flow = port.out.at(-1);
      api.scripting.executeScript = () => gate.promise;
      await port.send({ type: 'credential', request: flow.request, origin: target.origin,
        username: 'test', password: 'SYNTHETIC' });
    }
    await refused(port);
    await clock.advance(120000);
    assert.equal((await popup('state')).pending, false);
    await refused(port);
    gate.resolve(stage === 'inspect' ? current : []);
    await reply;
    await flush();
    assert.deepEqual(reloads, []);
    await port.send(request());
    assert.equal(reloads.length, 1);
  }
});

test('reload exceptions are generic, keep the connection alive and allow a fresh request', async () => {
  const { port, api, popup, reloads } = await session();
  await port.pair();
  const reload = api.runtime.reload;
  api.runtime.reload = () => { throw new Error('private path'); };
  const action = request();
  const result = await refused(port, action);
  assert(!JSON.stringify(result).includes('private path'));
  assert.equal((await popup('state')).paired, true);
  assert.equal((await popup('state')).reloading, false);
  api.runtime.reload = reload;
  await port.send(action);
  assert.deepEqual(reloads, []);
  await port.send(request());
  assert.equal(reloads.length, 1);
});

test('losing the reload receipt still allows backoff and a fresh hello without changing the identity', async () => {
  const { api, ports, port, clock } = await session('zen');
  await port.pair();
  api.runtime.reload = () => port.onDisconnect.emit();
  await port.send(request());
  assert.equal(port.out.length, 1);
  await clock.advance(1500);
  assert.deepEqual(ports[1].out, port.out);
  await ports[1].pair();
  await ports[1].send({ type: 'read', request: 'legacy', ...scopes.zen });
  assert.equal(ports[1].out.at(-1).type, 'snapshot');
});
