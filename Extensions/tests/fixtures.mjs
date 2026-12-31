import { setImmediate as flush } from 'node:timers/promises';
import { startBridge } from '../shared/bridge.js';

export const ids = { chrome: 'cdepbemdkgnfbhidehjjnniallokpgdi', zen: 'twinsync@local.invalid' };
export const scopes = { chrome: { bar: '1', other: '2' }, zen: { bar: 'toolbar_____', other: 'unfiled_____' } };
export const target = { tabId: 42, windowId: 6, origin: 'https://login.example.test:9443' };

export function event() {
  const listeners = [];
  return {
    listeners,
    addListener(listener) { listeners.push(listener); },
    emit(...args) { return listeners.map(listener => listener(...args)); }
  };
}

export function fixture(side = 'chrome') {
  const isChrome = side === 'chrome';
  const id = isChrome ? '0' : 'root________';
  const { bar, other } = scopes[side];
  const folder = (id, title, children, folderType) => ({
    id, title, children, ...(isChrome ? (folderType ? { folderType } : {}) : { type: 'folder' })
  });
  const page = (id, title, url) => ({ id, title, url, ...(isChrome ? {} : { type: 'bookmark' }) });
  const roots = [
    folder(bar, '工具栏', [
      folder('4', '站点', [
        page('5', '本地测试', 'https://example.test/path#label'),
        page('6', '特殊协议', 'about:blank')
      ]),
      page('7', '公开网页', 'http://example.test/'),
      page('8', '排除 URL 内账号', 'https://alice@example.test/'),
      ...(isChrome ? [] : [{ id: '9', title: '', type: 'separator', url: 'data:' }])
    ], 'bookmarks-bar'),
    folder(other, '其他', [], 'other'),
    folder(isChrome ? '3' : 'menu________', '未同步菜单', [
      page('10', '仅保留编号', 'https://local-only.example.test/')
    ], 'mobile')
  ];
  if (isChrome) {
    roots.push({ ...folder('11', '书签栏', [], 'bookmarks-bar'), syncing: true });
    roots.push({ ...folder('12', '托管', [page('13', '托管网址', 'https://managed.test/')], 'managed'),
      unmodifiable: 'managed' });
  }
  const tree = folder(id, '', roots);
  const nodes = new Map();
  function insert(node, parent) {
    if (parent) node.parentId = parent.id;
    nodes.set(node.id, node);
    for (const child of node.children || []) insert(child, node);
  }
  insert(tree);
  let serial = 100;
  const writes = [];
  const calls = [];
  const bare = ({ children, ...node }) => structuredClone(node);
  function find(id) {
    if (!nodes.has(id)) throw new Error('Browser failure with private URL https://do-not-leak.test/');
    return nodes.get(id);
  }
  function detach(node) {
    const folder = find(node.parentId);
    folder.children.splice(folder.children.indexOf(node), 1);
  }
  const bookmarks = {
    onCreated: event(), onChanged: event(), onMoved: event(), onRemoved: event(),
    onImportBegan: event(), onImportEnded: event(), onChildrenReordered: event(),
    async getTree() { calls.push('tree'); return [structuredClone(tree)]; },
    async getSubTree(id) { calls.push('subtree:' + id); return [structuredClone(find(id))]; },
    async getChildren(id) { calls.push('children:' + id); return find(id).children.map(bare); },
    async get(id) { calls.push('get:' + id); return [bare(find(id))]; },
    async create(details) {
      const { title, parentId, url } = details;
      const id = String(serial++);
      const node = url == null ? folder(id, title, []) : page(id, title, url);
      const parent = find(parentId);
      parent.children.push(node);
      insert(node, parent);
      writes.push('create:' + id);
      bookmarks.onCreated.emit(id, bare(node));
      return bare(node);
    },
    async move(id, { parentId }) {
      const node = find(id);
      detach(node);
      node.parentId = parentId;
      find(parentId).children.push(node);
      writes.push('move:' + id);
      bookmarks.onMoved.emit(id);
      return bare(node);
    },
    async update(id, changes) {
      const node = Object.assign(find(id), changes);
      writes.push('update:' + id);
      bookmarks.onChanged.emit(id);
      return bare(node);
    },
    async remove(id) {
      const node = find(id);
      if (node.children?.length) throw new Error('Nonempty');
      detach(node);
      nodes.delete(id);
      writes.push('delete:' + id);
      bookmarks.onRemoved.emit(id);
    }
  };
  return { tree, roots, nodes, writes, calls, bookmarks };
}

export function fakeTime() {
  let next = 1, now = 0;
  const timers = new Map();
  return {
    setTimeout(fn, delay) { timers.set(next, { at: now + delay, fn }); return next++; },
    clearTimeout(id) { timers.delete(id); },
    now() { return now; },
    async advance(ms) {
      const end = now + ms;
      for (;;) {
        const first = [...timers.entries()].sort((a, b) => a[1].at - b[1].at)[0];
        if (!first || first[1].at > end) break;
        now = first[1].at;
        timers.delete(first[0]);
        first[1].fn();
        await flush();
      }
      now = end;
      await flush();
    }
  };
}

export async function fakeBridge(side = 'chrome', nativeTimers = false, options = {}) {
  const data = fixture(side);
  const storage = options.storage ?? {};
  const ports = [];
  const badges = [];
  const injections = [];
  const queries = [];
  const alarms = [];
  const current = { id: target.tabId, windowId: target.windowId, active: true, url: target.origin + '/login?secret=fake' };
  const clock = fakeTime();
  const runtime = {
    id: ids[side], getManifest: () => ({ version: options.version ?? '1.0.3' }),
    getURL: path => (side === 'chrome' ? 'chrome-extension://' : 'moz-extension://') + 'local/' + path,
    onStartup: event(), onInstalled: event(), onMessage: event(),
    connectNative(host) {
      const port = {
        host, onDisconnect: event(), onMessage: event(), out: [], closed: false,
        postMessage(message) { if (port.closed) throw new Error('Detached'); port.out.push(structuredClone(message)); },
        disconnect() { port.closed = true; },
        async send(message) { port.onMessage.emit(message); await flush(); },
        async pair(value = true) { await port.send({ type: 'status', paired: value }); }
      };
      ports.push(port);
      return port;
    }
  };
  const api = {
    runtime, bookmarks: data.bookmarks, management: options.management,
    storage: { local: { async get() { return structuredClone(storage); }, async set(value) { Object.assign(storage, value); } } },
    alarms: { onAlarm: event(), async get() {}, async create(name, options) { alarms.push({ name, options }); } },
    action: { async setBadgeBackgroundColor() {}, async setBadgeText({ text }) { badges.push(text); } },
    tabs: { async get(id) { queries.push(id); return { ...current }; } },
    scripting: {
      async executeScript(params) {
        injections.push(params);
        return [{ frameId: 0, documentId: 'original-document', result: true }];
      }
    }
  };
  startBridge(api, nativeTimers ? undefined : clock, options.fetchResource ?? (async () => ({ ok: false })));
  if (options.installed) runtime.onInstalled.emit(options.installed);
  if (options.startup) runtime.onStartup.emit();
  await flush();
  const sender = { id: runtime.id, url: runtime.getURL('popup.html') };
  const popup = (action, context = target) => new Promise(resolve => {
    const [accepted] = runtime.onMessage.emit({ type: 'popup', action, context }, sender, resolve);
    if (!accepted) resolve(null);
  });
  return { ...data, api, clock, storage, ports, badges, alarms, injections, queries, current, sender, popup };
}
