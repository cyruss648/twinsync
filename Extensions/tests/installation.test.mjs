import test from 'node:test';
import assert from 'node:assert/strict';
import { setImmediate as flush } from 'node:timers/promises';
import { readFile } from 'node:fs/promises';
import { fakeBridge, ids, scopes } from './fixtures.mjs';

const manifest = JSON.parse(await readFile(new URL('../zen/manifest.json', import.meta.url)));
const version = manifest.version;
const management = installType => ({ async getSelf() { return { id: ids.zen, installType }; } });
const reload = () => ({
  type: 'reloadExtension', request: crypto.randomUUID(), fromVersion: version,
  targetVersion: version === '1.0.3' ? '1.0.4' : '1.0.3'
});

async function zen(options = {}) {
  const reads = [];
  const data = await fakeBridge('zen', false, {
    version, fetchResource: async url => {
      reads.push(url);
      return new Response('{"managed":true}');
    }, ...options
  });
  const reloads = [];
  data.api.runtime.reload = (...args) => reloads.push(args);
  return { ...data, reads, reloads };
}

test('only Zen declares the stable browser update feed, without management permissions', async () => {
  const chrome = JSON.parse(await readFile(new URL('../chrome/manifest.json', import.meta.url)));
  assert.equal(chrome.update_url, undefined);
  assert.equal(chrome.browser_specific_settings, undefined);
  assert.deepEqual(manifest.browser_specific_settings.gecko, {
    id: ids.zen, strict_min_version: '153.0',
    update_url: 'https://github.com/cyruss648/twinsync/releases/latest/download/zen-updates.json',
    data_collection_permissions: { required: ['bookmarksInfo', 'authenticationInfo'] }
  });
  for (const item of [chrome, manifest]) {
    assert(!item.permissions.includes('management'));
    assert.equal(item.optional_permissions, undefined);
  }
});

test('Chrome never queries the installation type and retains its original managed handshake', async () => {
  let calls = 0;
  const { ports: [port], popup } = await fakeBridge('chrome', false, {
    version, management: { async getSelf() { calls++; return { installType: 'normal' }; } },
    installed: { temporary: true }, fetchResource: async () => new Response('{"managed":true}')
  });
  assert.equal(calls, 0);
  assert.equal(Object.hasOwn(port.out[0], 'installation'), false);
  assert.equal(Object.hasOwn(await popup('state'), 'installation'), false);
  assert.equal(port.out[0].managed, true);
});

test('a normal Zen install never reads the marker or takes an application reload request', async () => {
  const { ports: [port], reads, reloads, popup, storage } = await zen({ management: management('normal') });
  assert.deepEqual(reads, []);
  assert.equal(port.out[0].extensionVersion, version);
  assert.equal(port.out[0].managed, false);
  assert.equal(port.out[0].installation, 'normal');
  assert.equal((await popup('state')).installation, 'normal');
  await port.pair();
  const request = reload();
  await port.send(request);
  const result = port.out.at(-1);
  assert.equal(result.type, 'reloadResult');
  assert.equal(result.request, request.request);
  assert.equal(result.ok, false);
  assert.match(result.message, /附加组件管理器/);
  assert.deepEqual(reloads, []);
  // An older app still sends the same status and read frames.
  await port.send({ type: 'read', request: 'legacy', ...scopes.zen });
  assert.equal(port.out.at(-1).type, 'snapshot');
  assert.deepEqual(Object.keys(storage), ['instance']);
});

test('Zen startup, extension upgrade and native disconnection reconnect one port with the same instance', async () => {
  const storage = {};
  const first = await zen({ storage, management: management('normal'), installed: { reason: 'install', temporary: false } });
  const hello = first.ports[0].out[0];
  assert.equal(first.ports.length, 1);
  assert.equal(hello.instance, storage.instance);
  assert.equal(hello.installation, 'normal');
  for (const event of [{ startup: true }, { installed: { reason: 'update', temporary: false } }]) {
    const { api, ports, clock, reads, popup } = await zen({ storage, management: management('normal'), ...event });
    assert.equal(ports.length, 1);
    assert.deepEqual(ports[0].out, [hello]);
    await ports[0].pair();
    ports[0].onDisconnect.emit();
    await clock.advance(1499);
    assert.equal(ports.length, 1);
    await clock.advance(1);
    api.runtime.onStartup.emit();
    assert.equal(ports.length, 2);
    assert.deepEqual(ports[1].out, [hello]);
    await ports[1].pair();
    assert.equal((await popup('state')).paired, true);
    assert.deepEqual(reads, []);
  }
});

test('a temporary extension can still reload the fixed directory, with or without an install event', async () => {
  for (const options of [{ management: management('development') },
    { installed: { temporary: true } }, { management: management('normal'), installed: { temporary: true } }]) {
    const { ports: [port], reads, api, popup, reloads } = await zen(options);
    assert.deepEqual(reads, [api.runtime.getURL('twinsync-managed.json')]);
    assert.equal(port.out[0].installation, 'development');
    assert.equal(port.out[0].managed, true);
    assert.equal((await popup('state')).installation, 'development');
    await port.pair();
    await port.send(reload());
    assert.deepEqual(reloads, [[]]);
  }
});

test('a temporary installation hint does not survive a change to a normal Zen installation', async () => {
  const first = await zen({ installed: { temporary: true } });
  const second = await zen({ management: management('normal'), storage: first.storage, startup: true });
  assert.equal(second.ports[0].out[0].instance, first.ports[0].out[0].instance);
  assert.equal(second.ports[0].out[0].installation, 'normal');
  assert.deepEqual(second.reads, []);
});

test('a late temporary event leaves the current hello and pending action intact until reconnect', async () => {
  for (const management of [undefined, { getSelf: () => new Promise(() => {}) }]) {
    const { api, clock, popup, ports } = await zen({ management });
    if (management) await clock.advance(250);
    const first = ports[0];
    const hello = first.out[0];
    assert.equal(hello.installation, 'unknown');
    await first.pair();
    assert.equal((await popup('manage')).pending, true);
    const action = first.out.at(-1);
    assert.equal(action.type, 'manage');
    api.runtime.onInstalled.emit({ reason: 'install', temporary: true });
    await flush();
    const current = await popup('state');
    assert.equal(current.installation, hello.installation);
    assert.equal(current.pending, true);
    assert.equal(current.paired, true);
    assert.equal(first.closed, false);
    assert.equal(ports.length, 1);
    assert.deepEqual(first.out, [hello, action]);
    await first.send({ type: 'result', request: action.request });
    assert.equal((await popup('state')).pending, false);
    await popup('reconnect');
    await flush();
    assert.equal(ports.length, 2);
    assert.deepEqual(ports[1].out, [{ ...hello, installation: 'development' }]);
    assert.equal((await popup('state')).installation, 'development');
  }
});

test('missing, unexpected or rejected getSelf results never imply a normal installation', async () => {
  for (const value of [undefined, {}, management('admin'), management('other'), management('sideload'),
    management('NORMAL'), management(null), { getSelf() { throw new Error('PRIVATE'); } },
    { async getSelf() { throw new Error('PRIVATE'); } }]) {
    const { ports: [port], popup, reads } = await zen({ management: value, installed: { temporary: false } });
    assert.equal(port.out[0].installation, 'unknown');
    assert.equal(port.out[0].managed, true);
    assert.equal(reads.length, 1);
    assert(!JSON.stringify([port.out, await popup('state')]).includes('PRIVATE'));
  }
});

test('an unmarked Zen package with unknown installation can pair but cannot be reloaded', async () => {
  const { ports: [port], popup, reloads } = await zen({
    installed: { reason: 'install', temporary: false },
    fetchResource: async () => new Response('', { status: 404 })
  });
  assert.equal(port.out[0].installation, 'unknown');
  assert.equal(port.out[0].managed, false);
  await port.pair();
  assert.equal((await popup('state')).paired, true);
  await port.send(reload());
  assert.equal(port.out.at(-1).ok, false);
  assert.deepEqual(reloads, []);
});

test('a stalled getSelf falls back once, without late reclassification, and retries on reconnect', async () => {
  const late = Promise.withResolvers();
  const { clock, ports, reads, api, popup } = await zen({ management: { getSelf: () => late.promise } });
  assert.equal(ports.length, 0);
  await clock.advance(250);
  assert.equal(ports[0].out[0].installation, 'unknown');
  assert.equal(ports[0].out[0].managed, true);
  late.resolve({ installType: 'normal' });
  await flush();
  assert.equal((await popup('state')).installation, 'unknown');
  api.management = management('normal');
  await popup('reconnect');
  await flush();
  assert.equal(ports[1].out[0].installation, 'normal');
  assert.equal(ports[1].out[0].managed, false);
  assert.equal(reads.length, 1);
});

test('a pending identification from a closed session cannot change a new Zen connection', async () => {
  const late = Promise.withResolvers();
  const { api, popup, ports, reads } = await zen({ management: { getSelf: () => late.promise } });
  api.management = management('normal');
  await popup('reconnect');
  await flush();
  late.resolve({ installType: 'development' });
  await flush();
  assert.equal(ports.length, 1);
  assert.equal((await popup('state')).installation, 'normal');
  assert.deepEqual(reads, []);
});
