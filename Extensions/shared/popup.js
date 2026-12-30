import { secureContext } from './fill.js';

const api = globalThis.browser ?? globalThis.chrome;
const item = id => document.getElementById(id);
const phases = { linking: '连接中', connected: '已配对', pairing: '待配对', offline: '未连接' };
const buttons = ['fill', 'manage', 'refresh', 'reconnect'];
let context;
let waiting = false;
let sequence = 0;

function draw(state) {
  item('browser').textContent = state.side === 'zen' ? 'Zen' : 'Chrome';
  item('instance').textContent = state.instance || '';
  item('state').dataset.phase = state.phase;
  item('state').textContent = phases[state.phase] || '未连接';
  const text = state.notice || (state.pending ? '请在 Mac 上的双栖中继续。' : state.detail);
  if (item('message').textContent !== text) item('message').textContent = text;
  item('message').dataset.tone = state.tone || 'muted';
  item('fill').disabled = item('manage').disabled = !context || !state.paired || state.pending;
  item('refresh').disabled = !state.paired || state.busy;
  item('reconnect').disabled = state.pending || state.busy;
}

async function send(action) {
  if (waiting) return;
  if (action !== 'state') {
    waiting = true;
    for (const id of buttons) item(id).disabled = true;
  }
  const n = ++sequence;
  try {
    const request = { type: 'popup', action };
    if (action === 'manage' || action === 'fill') request.context = context;
    const state = await api.runtime.sendMessage(request);
    if (n === sequence) draw(state);
  } catch {
    if (n === sequence) draw({ phase: 'offline', detail: '扩展未响应。请重新打开扩展面板。', tone: 'warn' });
  } finally {
    if (n === sequence) waiting = false;
  }
}

async function openPopup() {
  try {
    const [current] = await api.tabs.query({ active: true, currentWindow: true });
    context = secureContext(current);
  } catch { context = null; }
  // Never truncate the hostname or show a path containing private query data.
  item('site').textContent = context?.origin || '此页面无法使用密码库';
  if (!context) item('hint').textContent = '请在普通窗口打开一个 HTTPS 网站。';
  for (const id of buttons) item(id).addEventListener('click', () => send(id));
  await send('state');
  // The popup is destroyed when it loses focus. Reopening reads the latest
  // state from the background page, without retaining any credential.
  const timer = setInterval(() => send('state'), 1200);
  window.addEventListener('pagehide', () => clearInterval(timer), { once: true });
}

openPopup();
