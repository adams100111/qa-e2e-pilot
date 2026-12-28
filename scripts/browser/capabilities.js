'use strict';
/*
 * capabilities.js — one function per engine capability, translating the Playwright MCP argument names
 * the skills use into agent-browser commands. Each returns the text the agent reads. Capabilities
 * agent-browser cannot do are listed in FALLBACK and go to Playwright (playwright-attach.js).
 */
const fs = require('fs');
const path = require('path');
const vm = require('vm');
const { DriverError } = require('./session.js');

const refuse = (m) => { throw new DriverError(m, 2); };
const FALLBACK = new Set(['browser_drop']);
const STATIC = new Set(['image', 'font', 'stylesheet', 'media', 'manifest', 'script']);
const SECRET_HEADER = /^(cookie|set-cookie|authorization|proxy-authorization|x-api-key|x-auth-token|x-csrf-token|x-xsrf-token)$/i;
const SECRET_FIELD = /pass(word|wd|code|phrase)?|secret|token|api.?key|credential|one-time-code|otp|\bpin\b|cvv|cvc|cc-(number|csc)/i;

function str(v, name) { if (typeof v !== 'string' || v === '') refuse('"' + name + '" is required and must be text'); return v; }

function target(a, name) {
  let t = a[name || 'target'];
  if (t === undefined && !name) t = a.ref !== undefined ? a.ref : a.selector;
  str(t, name || 'target');
  if (/^@?e\d+$/.test(t)) return t[0] === '@' ? t : '@' + t;
  if (t[0] === '-') refuse('"' + t + '" is not a snapshot ref or a CSS selector');
  return t;
}

// text/value, or the name of an environment variable that holds it (for secrets)
function value(a, key) {
  const envKey = a[key + 'Env'];
  if (envKey !== undefined) {
    if (!process.env[envKey]) refuse('the environment variable ' + envKey + ' is not set');
    return { text: process.env[envKey], secret: true };
  }
  const v = a[key];
  if (typeof v !== 'string' && typeof v !== 'number' && typeof v !== 'boolean') refuse('"' + key + '" is required');
  return { text: String(v), secret: false };
}

const FIELD_ATTRS = ['type', 'name', 'id', 'autocomplete', 'aria-label', 'placeholder'];
// A snapshot ref does not say what a field is, so ask the page before anything is recorded.
function fieldIsSecret(s, sel) {
  return s.batch(FIELD_ATTRS.map((n) => ['get', 'attr', sel, n])).some((r) => r.success && r.result && SECRET_FIELD.test(String(r.result.value || '')));
}

function putText(s, verb, sel, v) {
  if (!v.secret) return s.send([verb, sel, '--', v.text]);
  const row = s.batch([[verb, sel, '--', v.text]])[0];
  if (!row || !row.success) throw new DriverError(String((row && row.error) || 'the field could not be filled').split(v.text).join('<redacted>'));
}

// What to run for a browser_evaluate payload: a function (called), an expression, or a function body.
function script(src, sel) {
  const parses = (code) => { try { new vm.Script(code); return true; } catch (e) { return false; } };
  const el = sel ? 'document.querySelector(' + JSON.stringify(sel) + ')' : 'undefined';
  if (parses('(' + src + '\n)')) return '((v) => typeof v === "function" ? v(' + el + ') : v)((' + src + '\n))';
  // A file whose value is its last statement (ux-detectors.js). A strict block keeps its names out of the page.
  const block = '"use strict";\n{\n' + src + '\n}';
  if (!sel && parses(block)) return block;
  if (parses('(function (element) {' + src + '\n})')) return '((element) => {' + src + '\n})(' + el + ')';
  if (parses('(async function (element) {' + src + '\n})')) return '(async (element) => {' + src + '\n})(' + el + ')';
  return refuse('the evaluate payload is not valid JavaScript');
}

const sleep = (ms) => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);

function requests(s) {
  const r = s.send(['network', 'requests']);
  return (r.data && Array.isArray(r.data.requests)) ? r.data.requests : [];
}

// After an act: report a dialog, a new page, or wait for what the act started. agent-browser returns at
// once, so without this the next read can see the page before the reply arrived.
function settle(s, reply) {
  const notes = [];
  const open = (what) => { s.rec.dialog = true; return [what + '. Answer it with browser_handle_dialog.']; };
  // While a dialog is open every other command waits, so nothing else is asked once one is known.
  if (reply && reply.data && reply.data.dialogOpened) return open(String(reply.warning || 'A dialog is open').split(' — ')[0]);
  const d = s.send(['dialog', 'status']).data || {};
  if (d.hasDialog) return open('A ' + d.type + ' dialog is open: "' + d.message + '"');
  const max = Number(process.env.QA_BROWSER_SETTLE_MS === undefined ? 3000 : process.env.QA_BROWSER_SETTLE_MS);
  const until = Date.now() + max;
  if (max > 0) {
    let quiet = 0;
    while (Date.now() < until && quiet < 2) {
      const pending = requests(s).slice(s.rec.marks.act || 0).filter((r) => r.status === undefined && !r.error && /^(document|xhr|fetch)$/i.test(r.resourceType || ''));
      quiet = pending.length ? 0 : quiet + 1;
      if (quiet < 2) sleep(80);
    }
    if (quiet < 2) notes.push('Some requests were still running after ' + max + ' ms. Wait for the expected text before reading the result.');
  }
  const url = (s.send(['get', 'url']).data || {}).url;
  if (url && url !== s.rec.url) { s.rec.url = url; notes.push('Page: ' + url); }
  if (reply && reply.warning) notes.push(String(reply.warning));
  return notes;
}
function act(s, args) {
  s.rec.marks.act = requests(s).length;
  const r = s.send(args);
  return ['Done'].concat(settle(s, r)).join('\n');
}

const listLine = (r, i) => (i + 1) + '. [' + r.method + '] ' + r.url + ' => ' + (r.error ? '[FAILED] ' + r.error : '[' + (r.status === undefined ? 'pending' : r.status) + ']');

const caps = {
  browser_navigate(s, a) {
    const url = str(a.url, 'url');
    if (!/^(https?:|about:|data:|file:)/i.test(url)) refuse('"url" must be a full address, such as http://localhost:3000/');
    if (s.rec.open) s.rec.marks = { net: requests(s).length, console: count(s, 'console', 'messages'), errors: count(s, 'errors', 'errors') };
    const r = s.open(url);
    return 'Page: ' + s.rec.url + '\nTitle: ' + ((r.data && r.data.title) || '');
  },
  browser_navigate_back(s) {
    s.send(['back']);
    s.rec.url = (s.send(['get', 'url']).data || {}).url || s.rec.url;
    return 'Page: ' + s.rec.url;
  },
  browser_snapshot(s, a) {
    if (a.interactive || a.observe || a.compact) refuse('interactive, compact and observe snapshots are not allowed: they hide validation errors, record details and totals. Pass "target" with the region\'s CSS selector instead.');
    const args = ['snapshot'];
    const t = a.target !== undefined ? a.target : a.selector;
    if (t !== undefined) {
      if (/^@?e\d+$/.test(t)) refuse('a snapshot is limited by a CSS selector, not by a ref');
      args.push('-s', target({ target: t }));
    }
    if (a.depth !== undefined) args.push('-d', String(Number(a.depth)));
    return (s.send(args).data || {}).snapshot || '';
  },
  browser_click(s, a) {
    const args = [a.doubleClick ? 'dblclick' : 'click', target(a)];
    if (a.button) args.push('--button', str(a.button, 'button'));
    if (Array.isArray(a.modifiers) && a.modifiers.length) args.push('--modifiers', a.modifiers.join(',').toLowerCase().replace('controlormeta', process.platform === 'darwin' ? 'meta' : 'control'));
    return act(s, args);
  },
  browser_type(s, a) {
    const sel = target(a), v = value(a, 'text');
    if (fieldIsSecret(s, sel)) v.secret = true;
    if (v.secret) a.__secret = true;
    s.rec.marks.act = requests(s).length;
    putText(s, a.slowly ? 'type' : 'fill', sel, v);
    if (a.submit) s.send(['press', '--', 'Enter'].filter((x) => x !== '--'));
    return ['Done'].concat(settle(s)).join('\n');
  },
  browser_fill_form(s, a) {
    if (!Array.isArray(a.fields) || !a.fields.length) refuse('"fields" must be a list');
    const plan = a.fields.map((f) => ({ f, sel: target(f), v: value(f, 'value'), type: f.type || 'textbox' }));
    s.rec.marks.act = requests(s).length;
    for (const p of plan) {
      if (p.type === 'checkbox' || p.type === 'radio') s.send([/^(true|1|on|yes|checked)$/i.test(p.v.text) ? 'check' : 'uncheck', p.sel]);
      else if (p.type === 'combobox') s.send(['select', '--', p.sel, p.v.text]);
      else {
        if (fieldIsSecret(s, p.sel)) p.v.secret = true;
        if (p.v.secret) p.f.__secret = true;
        putText(s, 'fill', p.sel, p.v);
      }
    }
    return ['Filled ' + plan.length + ' field(s)'].concat(settle(s)).join('\n');
  },
  browser_press_key(s, a) {
    const k = str(a.key, 'key');
    return act(s, k[0] === '-' ? ['press', '--', k] : ['press', k]);
  },
  browser_select_option(s, a) {
    if (!Array.isArray(a.values) || !a.values.length) refuse('"values" must be a list');
    return act(s, ['select', '--', target(a)].concat(a.values.map(String)));
  },
  browser_hover(s, a) { return act(s, ['hover', target(a)]); },
  browser_drag(s, a) {
    const from = a.startTarget !== undefined ? 'startTarget' : 'startRef', to = a.endTarget !== undefined ? 'endTarget' : 'endRef';
    return act(s, ['drag', target(a, from), target(a, to)]);
  },
  browser_file_upload(s, a) {
    if (!Array.isArray(a.paths) || !a.paths.length) refuse('"paths" must be a list of files');
    if (a.target === undefined && a.ref === undefined && a.selector === undefined) refuse('"target" is required: the ref or selector of the file input');
    return act(s, ['upload', '--', target(a)].concat(a.paths.map(String)));
  },
  browser_handle_dialog(s, a) {
    if (typeof a.accept !== 'boolean') refuse('"accept" must be true or false');
    if (a.accept) s.send(a.promptText === undefined ? ['dialog', 'accept'] : ['dialog', 'accept', '--', String(a.promptText)]);
    else s.send(['dialog', 'dismiss']);
    s.rec.dialog = false;
    return [a.accept ? 'Accepted' : 'Dismissed'].concat(settle(s)).join('\n');
  },
  browser_evaluate(s, a) {
    if (a.filename !== undefined) refuse('"filename" could not be read');
    const src = str(a.function !== undefined ? a.function : (a.code !== undefined ? a.code : a.expression), 'function');
    const t = a.target !== undefined ? a.target : (a.ref !== undefined ? a.ref : a.selector);
    if (t !== undefined && /^@?e\d+$/.test(t)) refuse('evaluate takes a CSS selector as its target, not a ref');
    const r = s.send(['eval', '--stdin'], { input: script(src, t === undefined ? '' : target({ target: t })), payload: src });
    const v = r.data ? r.data.result : undefined;
    return v === undefined ? 'undefined' : JSON.stringify(v);
  },
  browser_wait_for(s, a) {
    const ms = (n) => String(Math.round(Number(n) * 1000));
    if (a.time !== undefined) { if (!(Number(a.time) >= 0)) refuse('"time" is a number of seconds'); s.send(['wait', ms(a.time)], { timeout: Number(a.time) * 1000 + 30000 }); }
    if (a.text !== undefined) s.send(['wait', '--text', str(a.text, 'text')]);
    if (a.textGone !== undefined) s.send(['wait', '--fn', '!document.body.innerText.includes(' + JSON.stringify(str(a.textGone, 'textGone')) + ')']);
    if (a.target !== undefined) s.send(['wait', target(a)].concat(a.state ? ['--state', String(a.state)] : []));
    if (a.time === undefined && a.text === undefined && a.textGone === undefined && a.target === undefined) refuse('one of time, text, textGone or target is required');
    return 'Done';
  },
  browser_console_messages(s, a) {
    const order = { error: 0, warning: 1, info: 2, debug: 3 };
    const max = order[a.level === 'warn' ? 'warning' : (a.level || 'info')];
    if (max === undefined) refuse('"level" is error, warning, info or debug');
    const lvl = (t) => (t === 'error' || t === 'assert' ? 'error' : /^warn/.test(t) ? 'warning' : t === 'debug' ? 'debug' : 'info');
    const msgs = since(s, a, 'console', 'messages', 'console').filter((m) => order[lvl(m.type)] <= max).map((m) => '[' + lvl(m.type).toUpperCase() + '] ' + m.text);
    const errs = since(s, a, 'errors', 'errors', 'errors').map((e) => '[ERROR] Uncaught ' + e.text + (e.url ? ' @ ' + e.url + ':' + e.line : ''));
    const all = errs.concat(msgs);
    return all.length ? all.join('\n') : 'No console messages' + (a.all ? '' : ' since the last browser_navigate');
  },
  browser_network_requests(s, a) {
    const all = requests(s), from = a.all || (s.rec.marks.net || 0) > all.length ? 0 : (s.rec.marks.net || 0);
    let re = null;
    if (a.filter) { try { re = new RegExp(a.filter); } catch (e) { refuse('"filter" is not a valid pattern'); } }
    const lines = [];
    all.forEach((r, i) => {
      if (i < from || (re && !re.test(r.url))) return;
      const good = !r.error && r.status !== undefined && r.status < 400;
      if (!a.static && good && STATIC.has(String(r.resourceType || '').toLowerCase())) return;
      lines.push(listLine(r, i));
    });
    return lines.length ? lines.join('\n') : 'No requests' + (a.all ? '' : ' since the last browser_navigate');
  },
  browser_network_request(s, a) {
    const r = requests(s)[Number(a.index) - 1];
    if (!r) refuse('"index" must be a number from the browser_network_requests list');
    const d = s.send(['network', 'request', r.requestId]).data || {};
    const heads = (h) => Object.keys(h || {}).map((k) => '  ' + k + ': ' + (SECRET_HEADER.test(k) ? '<redacted>' : h[k])).join('\n');
    return [listLine(Object.assign({}, r, { status: d.status === undefined ? r.status : d.status }), Number(a.index) - 1),
      'Request headers', heads(d.headers), 'Request body', d.postData === undefined ? '' : d.postData,
      'Response headers', heads(d.responseHeaders), 'Response body', typeof d.responseBody === 'string' ? d.responseBody : JSON.stringify(d.responseBody === undefined ? '' : d.responseBody)].join('\n');
  },
  browser_resize(s, a) {
    if (!(Number(a.width) > 0 && Number(a.height) > 0)) refuse('"width" and "height" are required');
    s.send(['set', 'viewport', String(Number(a.width)), String(Number(a.height))]);
    return 'Viewport ' + a.width + 'x' + a.height;
  },
  browser_emulate_media(s, a) {
    const args = ['set', 'media'];
    if (a.colorScheme === 'dark' || a.colorScheme === 'light') args.push(a.colorScheme);
    else if (a.colorScheme !== undefined) refuse('"colorScheme" is dark or light');
    if (a.reducedMotion === 'reduce') args.push('reduced-motion');
    if (args.length === 2) refuse('"colorScheme" (dark or light) or "reducedMotion":"reduce" is required');
    s.send(args);
    return 'Done';
  },
  browser_take_screenshot(s, a) {
    const jpeg = a.type === 'jpeg';
    const file = a.filename ? str(a.filename, 'filename') : path.join(s.dir, 'screenshots', 'page-' + Date.now() + (jpeg ? '.jpeg' : '.png'));
    fs.mkdirSync(path.dirname(path.resolve(file)), { recursive: true });
    const args = ['screenshot'];
    if (a.fullPage) args.push('--full');
    if (jpeg || /\.jpe?g$/i.test(file)) args.push('--screenshot-format', 'jpeg');
    args.push('--');
    if (a.target !== undefined || a.ref !== undefined) args.push(target(a));
    args.push(path.resolve(file));
    s.send(args);
    if (!fs.existsSync(path.resolve(file))) throw new DriverError('agent-browser reported a screenshot but wrote no file at ' + file);
    a.filename = file;
    return '[Screenshot](' + file + ')';
  },
  browser_tabs(s, a) {
    const tabs = () => (s.send(['tab', 'list']).data || {}).tabs || [];
    const pick = () => { const t = tabs()[Number(a.index)]; if (!t) refuse('"index" must be a tab from the list'); return t.tabId; };
    if (a.action === 'new') s.send(a.url ? ['tab', 'new', '--', String(a.url)] : ['tab', 'new']);
    else if (a.action === 'close') s.send(a.index === undefined ? ['tab', 'close'] : ['tab', 'close', pick()]);
    else if (a.action === 'select') s.send(['tab', pick()]);
    else if (a.action !== 'list') refuse('"action" is list, new, close or select');
    const now = tabs(), cur = now.find((t) => t.active);
    if (cur && cur.url) s.rec.url = cur.url;
    return now.map((t, i) => i + ': ' + (t.active ? '(current) ' : '') + '[' + (t.title || '') + '](' + t.url + ')').join('\n');
  },
  browser_close(s) { return s.close() ? 'Closed' : 'No open session'; }
};

function buffer(s, cmd, key) { const r = s.send([cmd]); return (r.data && Array.isArray(r.data[key])) ? r.data[key] : []; }
function count(s, cmd, key) { return buffer(s, cmd, key).length; }
// Entries since the last navigation. agent-browser keeps the newest 1,000 entries; once it is full the
// old position means nothing, so everything is returned rather than something missed.
function since(s, a, cmd, key, mark) {
  const all = buffer(s, cmd, key), from = s.rec.marks[mark] || 0;
  return a.all || from > all.length || all.length >= 1000 ? all : all.slice(from);
}

module.exports = { caps, FALLBACK, settle, target, requests };
