import test from 'node:test';
import assert from 'node:assert/strict';
import { runInNewContext } from 'node:vm';
import { loginForm, secureContext } from '../shared/fill.js';
import { target } from './fixtures.mjs';

test('only an active normal HTTPS tab produces a context, with no path or query', () => {
  const tab = { id: target.tabId, windowId: target.windowId, active: true, url: target.origin + '/profile?a=1#private' };
  assert.deepEqual(secureContext(tab), target);
  for (const invalid of [{ active: false }, { incognito: true }, { discarded: true }, { url: 'chrome://extensions/' },
                         { url: 'https://user:pass@example.test' }, { url: 'http://example.test' },
                         { pendingUrl: 'https://example.org/' }, { id: -1 }]) {
    assert.equal(secureContext({ ...tab, ...invalid }), null);
  }
});

function fakeDocument() {
  const seen = [];
  const formAttrs = { method: 'post', action: '/auth' };
  const form = { getAttribute(key) { return formAttrs[key]; } };
  class Input {
    constructor(type, autocomplete) {
      Object.assign(this, { type, form, autocomplete, isConnected: true, hidden: false, name: '', id: '' });
    }
    matches() { return !!this.readOnly; }
    closest() { return null; }
    checkVisibility() { return !this.hidden; }
    getBoundingClientRect() { return { left: 1, right: 21, top: 1, bottom: 21, width: 20, height: 20 }; }
    get value() { throw new Error('The extension must never read form values'); }
    set value(value) { seen.push([this.type, value]); }
    dispatchEvent(event) { seen.push([this.type, event.type]); }
  }
  const location = new URL(target.origin + '/login');
  const inputs = [new Input('text', 'username'), new Input('password', 'current-password')];
  const controls = [];
  const submit = (attrs = {}, type = 'submit', owner = form) => {
    const button = { form: owner, type, getAttribute: key => attrs[key] ?? null };
    controls.push(button);
  };
  const document = {
    visibilityState: 'visible', baseURI: location.href,
    querySelectorAll: selector => selector === 'input' ? inputs : [...controls, ...inputs]
  };
  const window = { innerWidth: 900, innerHeight: 600 };
  window.top = window;
  const context = { window, document, URL, location, HTMLInputElement: Input, Event, origin: target.origin };
  function execute(account) {
    return runInNewContext('(' + loginForm.toString() + ')(origin, account)', { ...context, account });
  }
  return { seen, inputs, formAttrs, context, execute, submit };
}

const demo = { username: 'demo-account', password: 'FIXTURE-ONLY' };

test('the serialized isolated function only writes and emits field events, never submit', () => {
  const page = fakeDocument();
  assert.equal(page.execute(null), true);
  assert.deepEqual(page.seen, []);
  assert.equal(page.execute(demo), true);
  assert.deepEqual(page.seen, [
    ['text', demo.username], ['password', demo.password], ['text','input'], ['text','change'],
    ['password','input'], ['password','change']
  ]);
});

test('main-frame, same-origin, visible login form checks hold inside the isolated function', () => {
  for (const alter of [
    page => { page.context.window.top = {}; },
    page => { page.context.document.visibilityState = 'hidden'; },
    page => { page.context.location = new URL('https://example.test/'); },
    page => { page.formAttrs.action = 'https://other.test/login'; },
    page => { page.formAttrs.action = 'javascript:void(0)'; },
    page => { page.formAttrs.method = 'GET'; },
    page => { page.inputs[1].hidden = true; },
    page => { page.inputs[1].readOnly = true; },
    page => { page.inputs[1].autocomplete = 'new-password'; },
    page => { page.inputs.push(page.inputs[1]); },
    page => { page.inputs.push(page.inputs[0]); }
  ]) {
    const page = fakeDocument();
    alter(page);
    assert.equal(page.execute(demo), false);
    assert.deepEqual(page.seen, []);
  }
});

test('missing or invalid methods, missing form and a cross-origin base URI fail before any field is set', () => {
  for (const method of [null, undefined, '', ' GET ', 'post ', ' post', 'dialog', 'post\n', 'submit']) {
    const page = fakeDocument();
    page.formAttrs.method = method;
    assert.equal(page.execute(null), false);
    assert.equal(page.execute(demo), false);
    assert.deepEqual(page.seen, []);
  }
  const unowned = fakeDocument();
  unowned.inputs[1].form = null;
  assert.equal(unowned.execute(demo), false);
  const otherBase = fakeDocument();
  otherBase.context.document.baseURI = 'https://other.test/root/';
  assert.equal(otherBase.execute(demo), false);
});

test('every associated submitter, including image and external controls, must keep same-origin POST', () => {
  for (const type of ['submit', 'image']) {
    for (const attrs of [
      { formmethod: 'GET' }, { formmethod: '' }, { formmethod: 'INVALID' }, { formmethod: 'POST ' },
      { formaction: 'https://other.test/login' }, { formaction: '//login.example.test:9444/' },
      { formaction: 'javascript:void(0)' }, { formaction: 'https://alice@login.example.test:9443/' },
      { formmethod: 'POST', formaction: 'http://login.example.test:9443' }
    ]) {
      const page = fakeDocument();
      page.submit({});
      assert.equal(page.execute(null), true);
      page.submit(attrs, type);
      assert.equal(page.execute(demo), false);
      assert.deepEqual(page.seen, []);
    }
  }
  const page = fakeDocument();
  page.formAttrs.method = 'POST';
  page.submit({ formmethod: 'PoSt', formaction: '/alternative' }, 'image');
  page.submit({ formaction: '' });
  page.submit({ formmethod: 'GET' }, 'submit', {});
  page.submit({ formmethod: 'GET' }, 'button');
  assert.equal(page.execute(demo), true);
});

test('line breaks in either credential field are never silently discarded by the form', () => {
  for (const field of ['username', 'password']) {
    for (const linebreak of ['\n', '\r', '\r\n']) {
      const page = fakeDocument();
      assert.equal(page.execute({ ...demo, [field]: 'A' + linebreak + 'B' }), false);
      assert.deepEqual(page.seen, []);
    }
  }
});
