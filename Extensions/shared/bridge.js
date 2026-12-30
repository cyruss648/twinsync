import { applyOperations, BookmarkError, discoverRoots, readSnapshot, RootsChanged } from './bookmarks.js';
import { fillLogin, inspectLogin, stillCurrent } from './fill.js';

const HOST = 'app.twinsync.local';
const ALARM = 'twinsync.reconnect';
const CHROME_ID = 'cdepbemdkgnfbhidehjjnniallokpgdi';
const ZEN_ID = 'twinsync@local.invalid';
const TIMEOUT = 120_000;
const OFFLINE = '请打开 Mac 上的双栖，完成本机连接设置后重试。';
const WAIT = '请打开双栖，确认此浏览器的配对请求。';
const cleaned = text => typeof text === 'string' ? text.trim().slice(0, 160) : '';
const isRequest = msg => typeof msg?.request === 'string' && msg.request.length > 0 && msg.request.length <= 200;
const ignore = () => {};

async function saveInstance(local) {
  const id = crypto.randomUUID();
  await local.set({ instance: id });
  return id;
}

// The browser's timer methods require the original Window or ServiceWorkerGlobalScope
// receiver. Calling an unbound native method on a plain object fails in Gecko.
export function startBridge(api, clock = {
  setTimeout: globalThis.setTimeout.bind(globalThis),
  clearTimeout: globalThis.clearTimeout.bind(globalThis),
  now: Date.now
}) {
  const side = api.runtime.id === ZEN_ID ? 'zen' : api.runtime.id === CHROME_ID ? 'chrome' : null;
  if (!side) throw new Error('扩展编号不匹配，请重新安装双栖扩展。');
  const { runtime, bookmarks, alarms } = api;
  const browser = side === 'chrome' ? 'Chrome' : 'Zen';
  const unlock = `请在 ${browser} 中完成解锁，确认书签页可用后重新连接。`;
  let cachedID, savingID;
  let connection;
  let phase = 'linking';
  let detail;
  let notice;
  let pending;
  let importing = false;
  let retry;
  let retries = 0;
  let debounced;
  let dirty = false;

  const paired = c => !!c && c === connection && c.paired && !c.invalid;
  const popupState = () => ({
    side, phase, detail, paired: paired(connection), busy: !!connection?.jobs,
    notice: notice?.message || '', tone: notice?.tone || 'muted',
    pending: !!pending, instance: connection?.instance?.slice(0, 8) || ''
  });

  function badge() {
    const bad = phase === 'offline' || notice?.tone === 'warn';
    const text = bad ? '!' : pending ? '…' : phase === 'pairing' ? '?' : notice?.tone === 'ok' ? '✓' : '';
    const color = bad ? '#AE542A' : pending || phase === 'pairing' ? '#5C57BD' : '#087963';
    // No hostnames or account details in browser-level badge text or tooltips.
    Promise.resolve(api.action.setBadgeBackgroundColor({ color })).catch(ignore);
    Promise.resolve(api.action.setBadgeText({ text })).catch(ignore);
  }

  function inform(message = '', tone = 'muted') {
    clock.clearTimeout(notice?.timer);
    notice = message ? { message, tone } : null;
    if (notice) notice.timer = clock.setTimeout(() => inform(), 12_000);
    badge();
  }

  function endRequest() {
    clock.clearTimeout(pending?.timer);
    pending = null;
  }

  function reconnectLater() {
    clock.clearTimeout(retry);
    const delay = [1500, 4000, 10000, 30000, 60000][Math.min(retries++, 4)];
    retry = clock.setTimeout(connect, delay);
  }

  function disconnect(c, message = OFFLINE, again = true) {
    if (!c || connection !== c) return;
    connection = null;
    clock.clearTimeout(c.handshake);
    clock.clearTimeout(debounced);
    dirty = false;
    endRequest();
    try { c.port?.disconnect(); } catch { /* The browser may have closed it first. */ }
    phase = 'offline';
    detail = message;
    inform();
    if (again) reconnectLater();
  }

  function post(c, message) {
    if (connection !== c || !c.port || c.invalid) return false;
    try { c.port.postMessage(message); return true; }
    catch { disconnect(c); return false; }
  }

  function onDisconnect(c) {
    // Reading lastError acknowledges Chrome's error. Never display the native
    // error string, which can include installation paths.
    const reason = runtime.lastError?.message || c.port.error?.message || '';
    const hint = /not found|no such native application|forbidden|not allowed/i.test(reason)
      ? '请在双栖中安装或修复浏览器连接，再点“重新连接”。' : OFFLINE;
    disconnect(c, hint);
  }

  async function instanceID(c) {
    if (cachedID) return cachedID;
    const local = api.storage.local;
    // A stalled read belongs only to this attempt. A write may already be
    // durable, so concurrent retries must never generate a second identity.
    const { instance } = await local.get('instance');
    if (connection !== c) return;
    if (typeof instance === 'string' &&
        /^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/i.test(instance)) return instance;
    savingID ??= saveInstance(local).catch(error => { savingID = null; throw error; });
    return savingID;
  }

  function waitFor(c, progress, failure) {
    clock.clearTimeout(c.handshake);
    detail = progress;
    c.handshake = clock.setTimeout(() => disconnect(c, failure), 12_000);
  }

  async function connect() {
    if (connection) return;
    clock.clearTimeout(retry);
    const c = { paired: false, epoch: 0, queue: Promise.resolve(), jobs: 0, applied: new Set() };
    connection = c;
    phase = 'linking';
    let failure = '无法读取扩展存储。' + unlock;
    const reminder = retries ? unlock : '';
    waitFor(c, `正在读取 ${browser} 的扩展存储…` + reminder, failure);
    inform();
    try {
      const instance = await instanceID(c);
      if (connection !== c) return;
      cachedID = instance;
      failure = '无法读取书签目录。' + unlock;
      waitFor(c, `正在读取 ${browser} 的书签目录…` + reminder, failure);
      const roots = await discoverRoots(bookmarks, side);
      if (connection !== c) return;
      // The native host also has a deadline for hello. Open it only once
      // the browser has supplied everything needed for the first frame.
      failure = '无法建立连接。请确认扩展权限，并在双栖中检查连接设置。';
      c.port = runtime.connectNative(HOST);
      c.port.onDisconnect.addListener(() => onDisconnect(c));
      c.port.onMessage.addListener(message => receive(c, message));
      Object.assign(c, { instance, roots });
      if (post(c, { type: 'hello', side, instance, roots }) && connection === c && phase === 'linking') {
        waitFor(c, '正在连接本机双栖…', '本机双栖未响应，正在自动重连。');
      }
    } catch {
      disconnect(c, failure);
    }
  }

  function changed() {
    if (!paired(connection)) return;
    dirty = true;
    clock.clearTimeout(debounced);
    if (!importing && !connection.jobs) {
      debounced = clock.setTimeout(() => {
        if (!dirty || !paired(connection) || importing || connection.jobs) return;
        dirty = false;
        post(connection, { type: 'changed' });
      }, 450);
    }
  }

  async function bookmarkJob(c, message, epoch) {
    const authorize = () => {
      if (!paired(c) || c.epoch !== epoch) throw new BookmarkError(WAIT);
      if (importing) throw new BookmarkError('浏览器正在导入书签，请稍后再试。');
    };
    const { request } = message;
    try {
      authorize();
      if (message.type === 'read') {
        const snapshot = await readSnapshot(bookmarks, side, c.roots, message);
        authorize();
        const response = { type: 'snapshot', request, snapshot };
        // Keep a margin beneath the native host's 32 MiB input limit.
        if (new TextEncoder().encode(JSON.stringify(response)).length > 31 * 1024 * 1024) {
          throw new BookmarkError('书签数据超过单次读取上限，请缩小同步范围。');
        }
        post(c, response);
      } else {
        const ids = await applyOperations(bookmarks, side, c.roots, message, authorize);
        post(c, { type: 'applied', request, ids });
      }
    } catch (error) {
      const reason = error instanceof BookmarkError ? error.message : '浏览器无法完成书签操作，请重新预览。';
      if (!post(c, { type: 'error', request, message: reason })) return;
      inform(reason, 'warn');
      if (error instanceof RootsChanged) {
        c.invalid = true;
        c.paired = false;
        endRequest();
        // Let the error frame drain before negotiating the new root identities.
        clock.setTimeout(() => disconnect(c, reason), 100);
      }
    }
  }

  async function acceptCredential(c, message) {
    const flow = pending;
    if (!flow || flow.type !== 'fill' || !flow.sent || flow.finishing ||
        flow.request !== message.request || !paired(c)) return;
    flow.finishing = true; // Consume the request before the first await.
    const authorized = () => pending === flow && paired(c) && flow.expires > clock.now();
    let ok = false;
    try {
      if (authorized()) ok = await fillLogin(api, flow.target, message, authorized);
    } catch { /* Do not forward browser errors or credentials. */ }
    if (pending !== flow) return;
    endRequest();
    post(c, { type: 'filled', request: flow.request, ok });
    const multiline = [message.username, message.password].some(value =>
      typeof value === 'string' && /[\r\n]/.test(value));
    const reason = multiline ? '账号或密码含有换行，无法原样填入。请在双栖中核对。' : '页面或登录框已变化，没有填入。请重试。';
    inform(ok ? '已填入，请核对后自行登录。' : reason, ok ? 'ok' : 'warn');
  }

  function receive(c, message) {
    if (connection !== c || !c.instance || c.invalid || !message || typeof message !== 'object') return;
    if (message.type === 'status' && typeof message.paired === 'boolean') {
      clock.clearTimeout(c.handshake);
      retries = 0;
      if (message.paired !== c.paired) c.epoch++;
      c.paired = message.paired;
      if (!c.paired) { endRequest(); dirty = false; }
      phase = c.paired ? 'connected' : 'pairing';
      detail = cleaned(message.message) || (c.paired ? '已连接本机双栖。' : WAIT);
      badge();
      return;
    }
    if (!isRequest(message)) return;
    if (message.type === 'read' || message.type === 'apply') {
      // Suppress repeated recent write requests. If a receipt goes missing,
      // the native app must re-read the tree before offering a fresh plan.
      if (message.type === 'apply') {
        if (c.applied.has(message.request)) return;
        c.applied.add(message.request);
        if (c.applied.size > 1024) c.applied.delete(c.applied.values().next().value);
      }
      const epoch = c.epoch;
      c.jobs++;
      c.queue = c.queue.then(() => bookmarkJob(c, message, epoch)).catch(ignore).finally(() => {
        c.jobs--;
        if (c === connection && dirty) changed();
      });
    } else if (message.type === 'credential') {
      acceptCredential(c, message).catch(ignore);
    } else if (message.type === 'result' && pending?.request === message.request && !pending.finishing) {
      endRequest();
      inform(cleaned(message.message) || '双栖已处理本次请求。');
    }
  }

  async function requestVault(c, type, context) {
    if (pending) { inform('请先在双栖中完成上一次操作。'); return; }
    const flow = { type, request: crypto.randomUUID(), expires: clock.now() + TIMEOUT };
    pending = flow;
    const authorized = () => pending === flow && paired(c) && clock.now() < flow.expires;
    flow.timer = clock.setTimeout(() => {
      if (pending === flow) {
        endRequest();
        inform('操作已超时，请重新发起。', 'warn');
      }
    }, TIMEOUT);
    let warning = '标签页已变化，请返回要登录的 HTTPS 网站。';
    try {
      if (!await stillCurrent(api, context) || !authorized()) return;
      const target = { tabId: context.tabId, windowId: context.windowId, origin: context.origin };
      if (type === 'fill') {
        warning = '仅支持当前 HTTPS 页顶层的同源 POST 表单，且需有一个可见的登录密码框。';
        target.documentId = await inspectLogin(api, target);
        if (!target.documentId) return;
      }
      if (!authorized()) return;
      flow.target = target;
      flow.sent = true;
      if (post(c, { type, request: flow.request, origin: target.origin })) {
        inform('请在 Mac 上的双栖中继续。');
      }
    } catch { /* Deliberately use a stable message instead of the exception. */ }
    finally {
      if (pending === flow && !flow.sent) {
        endRequest();
        inform(warning, 'warn');
      }
    }
  }

  async function popup(message) {
    const c = connection;
    if (message.action === 'reconnect') {
      if (pending || c?.jobs) inform('当前操作完成后即可重连。');
      else {
        disconnect(c, OFFLINE, false);
        retries = 0;
        connect();
      }
    } else if (message.action !== 'state') {
      if (!paired(c)) inform(c ? WAIT : OFFLINE, 'warn');
      else if (message.action === 'refresh') {
        if (importing) inform('正在导入书签，请稍后刷新。');
        else if (post(c, { type: 'changed' })) inform('已通知双栖刷新书签。', 'ok');
      } else if (message.action === 'fill' || message.action === 'manage') {
        await requestVault(c, message.action, message.context);
      }
    }
    return popupState();
  }

  runtime.onMessage.addListener((message, sender, reply) => {
    if (message?.type !== 'popup' || sender?.id !== runtime.id ||
        sender.url !== runtime.getURL('popup.html') || sender.tab) return false;
    popup(message).then(reply, () => reply(popupState()));
    return true; // Asynchronous response supported by both Chrome and Gecko.
  });
  for (const event of [bookmarks.onChanged, bookmarks.onCreated, bookmarks.onMoved,
                       bookmarks.onRemoved, bookmarks.onChildrenReordered]) {
    event?.addListener(changed);
  }
  bookmarks.onImportBegan?.addListener(() => { importing = true; });
  bookmarks.onImportEnded?.addListener(() => { importing = false; changed(); });
  runtime.onStartup.addListener(connect);
  runtime.onInstalled.addListener(connect);
  alarms.onAlarm.addListener(alarm => { if (alarm.name === ALARM) connect(); });
  // Timers provide a short retry while alive. A browser alarm also wakes a
  // suspended service worker. Don't recreate the alarm on every wakeup.
  alarms.get(ALARM).then(alarm => {
    if (!alarm) return alarms.create(ALARM, { periodInMinutes: 1 });
  }).catch(ignore);
  connect();
}
