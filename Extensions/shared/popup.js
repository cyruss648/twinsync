import { secureContext } from './fill.js';

const api = globalThis.browser ?? globalThis.chrome;
const version = api.runtime.getManifest().version;
const item = id => document.getElementById(id);
const phases = { linking: '连接中', connected: '已配对', pairing: '待配对', offline: '未连接' };
const buttons = ['fill', 'manage', 'refresh', 'reconnect'];
let context;
let latestState;
let waiting = false;
let polling = false;
let sequence = 0;

function draw(state) {
  latestState = state;
  const zen = state.side === 'zen' || (!state.side && api.runtime.id === 'twinsync@local.invalid');
  item('browser').textContent = zen ? 'Zen' : 'Chrome';
  item('instance').textContent = state.instance || '';
  let source;
  if (!zen) {
    source = state.managed === true ? '固定目录 · 双栖托管' :
      state.managed === false ? '未检测到托管标记，请在双栖中核对并迁往固定目录。' : '尚未确认加载目录';
  } else if (state.installation === 'normal') {
    source = '已正常安装 · 更新由浏览器管理';
  } else if (state.installation === 'development') {
    source = (state.managed ? '固定目录 · ' : '') + '临时加载，重启 Zen 后需重新载入。';
  } else {
    source = '安装方式未确认，请在 Zen 的附加组件管理器中核对。';
  }
  item('extension').textContent = `扩展 ${state.extensionVersion || version} · ${source}`;
  item('extension').dataset.managed = String(state.managed);
  item('extension').dataset.installation = state.installation || '';
  item('state').dataset.phase = state.phase;
  item('state').textContent = phases[state.phase] || '未连接';
  const text = state.reloading ? '已请求重载扩展，正在等待浏览器。' :
    state.notice || (state.pending ? '请在 Mac 上的双栖中继续。' : state.detail);
  if (item('message').textContent !== text) item('message').textContent = text;
  item('message').dataset.tone = state.tone || 'muted';
  item('fill').disabled = item('manage').disabled = !context || !state.paired || state.pending || state.reloading;
  item('refresh').disabled = !state.paired || state.busy || state.reloading;
  item('reconnect').disabled = state.pending || state.busy || state.reloading;
}

async function send(action) {
  if (waiting || (action === 'state' && polling)) return;
  if (action === 'state') polling = true;
  else {
    waiting = true;
    for (const id of buttons) item(id).disabled = true;
  }
  const n = ++sequence;
  let timer;
  try {
    const request = { type: 'popup', action };
    if (action === 'manage' || action === 'fill') request.context = context;
    // A background restart can strand a reply. Resume status polling without
    // reissuing the action or letting an older reply overwrite newer state.
    const timeout = new Promise((_, reject) => { timer = setTimeout(reject, 5000); });
    const state = await Promise.race([api.runtime.sendMessage(request), timeout]);
    if (n === sequence) draw(state);
  } catch {
    if (n === sequence) draw({ phase: 'offline', detail: '扩展未响应。请重新打开扩展面板。', tone: 'warn' });
  } finally {
    clearTimeout(timer);
    if (action === 'state') polling = false;
    if (n === sequence) waiting = false;
  }
}

async function readContext() {
  let timer;
  try {
    const timeout = new Promise((_, reject) => { timer = setTimeout(reject, 4000); });
    const [current] = await Promise.race([api.tabs.query({ active: true, currentWindow: true }), timeout]);
    context = secureContext(current);
  } catch { context = null; } finally { clearTimeout(timer); }
  // Never truncate the hostname or show a path containing private query data.
  item('site').textContent = context?.origin || '此页面无法使用密码库';
  if (!context) item('hint').textContent = '请在普通窗口打开一个 HTTPS 网站。';
  if (latestState && !waiting) draw(latestState);
}

function openPopup() {
  for (const id of buttons) item(id).addEventListener('click', () => send(id));
  // Version, pairing and reconnect must work even if the tab never replies.
  readContext();
  send('state');
  // The popup is destroyed when it loses focus. Reopening reads the latest
  // state from the background page, without retaining any credential.
  const timer = setInterval(() => send('state'), 1200);
  window.addEventListener('pagehide', () => clearInterval(timer), { once: true });
}

openPopup();
