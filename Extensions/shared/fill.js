// These functions intentionally never read a password or username from a page.
// The popup sends only the original tab/window IDs and the normalized origin.
export function secureContext(tab) {
  try {
    if (!tab?.active || tab.incognito || tab.discarded || tab.pendingUrl ||
        !Number.isInteger(tab.id) || tab.id < 0 || !Number.isInteger(tab.windowId)) return null;
    const url = new URL(tab.url);
    if (url.protocol !== 'https:' || !url.hostname || url.username || url.password) return null;
    return { tabId: tab.id, windowId: tab.windowId, origin: url.origin };
  } catch { return null; }
}

export async function stillCurrent(api, target) {
  if (!Number.isInteger(target?.tabId) || target.tabId < 0) return false;
  try {
    const tab = secureContext(await api.tabs.get(target.tabId));
    return !!tab && tab.tabId === target.tabId && tab.windowId === target.windowId &&
      tab.origin === target.origin;
  } catch { return false; }
}

// Serialized into the browser's ISOLATED world, with no closure or network access.
// The first invocation is a form-only check. The second runs just once in that
// exact document, after the native app has authenticated the user.
export function loginForm(origin, account) {
  if (window !== window.top || location.protocol !== 'https:' ||
      location.origin !== origin || document.visibilityState !== 'visible') return false;
  const visible = element => {
    if (!element.isConnected || element.matches(':disabled, [readonly]') ||
        element.closest('[inert], [aria-hidden="true"]') ||
        !element.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true })) return false;
    const rect = element.getBoundingClientRect();
    return rect.width > 0 && rect.height > 0 && rect.right > 0 && rect.bottom > 0 &&
      rect.left < window.innerWidth && rect.top < window.innerHeight;
  };
  const inputs = Array.from(document.querySelectorAll('input'));
  const passwords = inputs.filter(field => field.type === 'password' && visible(field));
  if (passwords.length !== 1) return false;
  const password = passwords[0];
  if (/\b(new-password|one-time-code)\b/i.test(password.autocomplete)) return false;
  const form = password.form;
  if (!form) return false;
  try {
    // The missing and invalid defaults are GET. Check the raw spelling without
    // trimming: whitespace around the method is itself an invalid value.
    const post = method => typeof method === 'string' && method.toLowerCase() === 'post';
    const sameOrigin = action => {
      const target = new URL(action || location.href, document.baseURI);
      return target.protocol === 'https:' && target.origin === origin && !target.username && !target.password;
    };
    if (!post(form.getAttribute('method')) || !sameOrigin(form.getAttribute('action'))) return false;
    // A submitter outside the form can be associated via form="…". Query the
    // whole document because form.elements also omits input[type=image].
    for (const control of document.querySelectorAll('button,input')) {
      if (control.form !== form || (control.type !== 'submit' && control.type !== 'image')) continue;
      const method = control.getAttribute('formmethod');
      const action = control.getAttribute('formaction');
      if ((method != null && !post(method)) || (action != null && !sameOrigin(action))) return false;
    }
  } catch { return false; }
  // Don't guess at a different form, a search box, or a verification code.
  const candidates = inputs.filter(field => field.form === form &&
    ['text', 'tel', 'email'].includes(field.type) &&
    !/\b(one-time-code|new-password|current-password)\b/i.test(field.autocomplete) &&
    visible(field));
  const named = candidates.filter(field => /\b(username|email)\b/i.test(field.autocomplete));
  const likely = candidates.filter(field => field.type === 'email' ||
    /(?:user|email|login|account|phone)/i.test(field.name + ' ' + field.id));
  const selected = named.length ? named : likely.length ? likely : candidates;
  if (selected.length > 1) return false;
  const username = selected[0];
  if (account === null) return true;
  if (typeof account?.password !== 'string' || !account.password || typeof account.username !== 'string' ||
      /[\r\n]/.test(account.password) || /[\r\n]/.test(account.username)) return false;
  const assign = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set;
  if (username && account.username) assign.call(username, account.username);
  assign.call(password, account.password);
  // Notify frameworks of input. No button clicks, keyboard events, or submits.
  for (const field of [username && account.username ? username : null, password]) {
    if (field) {
      field.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
      field.dispatchEvent(new Event('change', { bubbles: true }));
    }
  }
  return true;
}

export async function inspectLogin(api, target) {
  const results = await api.scripting.executeScript({
    target: { tabId: target.tabId, frameIds: [0] },
    world: 'ISOLATED', func: loginForm, args: [target.origin, null]
  });
  const top = results?.[0];
  if (results?.length !== 1 || top?.frameId !== 0 || top.error || top.result !== true ||
      typeof top.documentId !== 'string' || !top.documentId) return null;
  return top.documentId;
}

export async function fillLogin(api, target, message, authorized) {
  if (!target.documentId || target.origin !== message.origin ||
      typeof message.username !== 'string' || typeof message.password !== 'string' ||
      !message.password || /[\r\n]/.test(message.username) || /[\r\n]/.test(message.password) ||
      !await stillCurrent(api, target) || !authorized()) return false;
  const results = await api.scripting.executeScript({
    target: { tabId: target.tabId, documentIds: [target.documentId] },
    world: 'ISOLATED', func: loginForm,
    args: [target.origin, { username: message.username, password: message.password }]
  });
  const top = results?.[0];
  return results?.length === 1 && top?.frameId === 0 &&
    top.documentId === target.documentId && !top.error && top.result === true;
}
