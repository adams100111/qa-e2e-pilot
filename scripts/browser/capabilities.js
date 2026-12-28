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
const { isSecret, maskUrl, maskBody } = require('./mask.js');
const secrets = require('./secrets.js');

const refuse = (m) => { throw new DriverError(m, 2); };
const FALLBACK = new Set(['browser_drop']);
const STATIC = new Set(['image', 'font', 'stylesheet', 'media', 'manifest', 'script']);
const SECRET_HEADER = /^(cookie|set-cookie|authorization|proxy-authorization|x-api-key|x-auth-token|x-csrf-token|x-xsrf-token)$/i;

function str(v, name) { if (typeof v !== 'string' || v === '') refuse('"' + name + '" is required and must be text'); return v; }

function target(a, name) {
  let t = a[name || 'target'];
  if (t === undefined && !name) t = a.ref !== undefined ? a.ref : a.selector;
  str(t, name || 'target');
  if (/^@?e\d+$/.test(t)) return t[0] === '@' ? t : '@' + t;
  if (t[0] === '-') refuse('"' + t + '" is not a snapshot ref or a CSS selector');
  return t;
}

// text/value, or for secrets the name of an environment variable or a file that holds it
function value(a, key) {
  const file = a[key + 'File'];
  if (file !== undefined) {
    let text; try { text = fs.readFileSync(str(file, key + 'File'), 'utf8').replace(/\r?\n$/, ''); } catch (e) { if (e instanceof DriverError) throw e; refuse('"' + key + 'File" could not be read: ' + e.message); }
    if (!text) refuse('the file ' + file + ' is empty');
    return { text, secret: true };
  }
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
  return s.batch(FIELD_ATTRS.map((n) => ['get', 'attr', sel, n])).some((r) => r.success && r.result && isSecret(r.result.value || ''));
}

// What is recorded about a typed value: nothing when it is a secret or came through standard input,
// where nobody can say what it is. It is remembered first, so it cannot reach the record another way.
function keepOut(s, holder, v) {
  if (!v.secret && !s.stdin) return;
  holder.__secret = true;
  if (!v.text) return;
  try { s.remember(() => secrets.learn(s.dir, [v.text], v.secret ? 'secret' : 'typed')); } catch (e) { throw new DriverError('nothing was typed: the value could not be kept out of the record (' + e.message + ')'); }
  v.hidden = true;
}
// Only the act itself may say that it was done when a dialog stops it: the reads around it may not.
function reading(fn) { try { return fn(); } catch (e) { e.acted = false; throw e; } }
function putText(s, verb, sel, v) { return put(s, verb === 'select' ? ['select', '--', sel, v.text] : [verb, sel, '--', v.text], v); }
function put(s, cmd, v) {
  if (!v.hidden) return s.send(cmd);
  const row = s.batch([cmd])[0];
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

// A place in the request list. agent-browser keeps the newest 1,000 requests, so a position alone would
// point past everything new once the list is full: the last request's own id is kept, and how many
// rows carried it (a redirect adds a row with the same id).
function mark(list) {
  if (!list.length) return null;
  const id = list[list.length - 1].requestId;
  return { id, n: list.filter((r) => r.requestId === id).length };
}
function startOf(list, m) {
  if (!m) return 0;
  let seen = 0;
  for (let i = 0; i < list.length; i++) if (list[i].requestId === m.id && ++seen === m.n) return i + 1;
  return 0; // pushed out of the list: show everything rather than miss something
}
const failKey = (r) => [r.requestId, r.status, r.error ? 'x' : '', r.url].join(' ');
// Failed requests on this page that no recorded read has shown yet.
function unseenFailures(s, list) {
  const seen = new Set(s.rec.failSeen || []);
  return list.slice(startOf(list, s.rec.marks.net)).filter((r) => (r.error || r.status >= 400) && !seen.has(failKey(r)));
}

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
  if (s.keeper()) { if (s.keeper().open()) return [s.dialogOpened().message]; } else {
    const d = s.send(['dialog', 'status']).data || {};
    if (d.hasDialog) return open('A ' + d.type + ' dialog is open: "' + d.message + '"');
  }
  const max = Number(process.env.QA_BROWSER_SETTLE_MS === undefined ? 3000 : process.env.QA_BROWSER_SETTLE_MS);
  const until = Date.now() + max;
  if (max > 0) {
    let quiet = 0;
    while (Date.now() < until && quiet < 2) {
      const pending = ((l) => l.slice(startOf(l, s.rec.marks.act)))(requests(s)).filter((r) => r.status === undefined && !r.error && /^(document|xhr|fetch)$/i.test(r.resourceType || ''));
      quiet = pending.length ? 0 : quiet + 1;
      if (quiet < 2) sleep(80);
    }
    if (quiet < 2) notes.push('Some requests were still running after ' + max + ' ms. Wait for the expected text before reading the result.');
  }
  const url = maskUrl((s.send(['get', 'url']).data || {}).url || '');
  if (url && url !== s.rec.url) { s.rec.url = url; notes.push('Page: ' + url); }
  if (reply && reply.warning) notes.push(String(reply.warning));
  return notes;
}
// Once an act was sent it happened, and it is recorded, even when the page cannot be read right after.
function after(s, first, reply) {
  let notes;
  try { notes = settle(s, reply); } catch (e) { notes = e.dialogOpened ? [e.message] : ['It was done, but the page could not be read afterwards (' + e.message + '). Look at the page before going on, and do not repeat the act.']; }
  return [first].concat(notes).join('\n');
}
function act(s, args) {
  s.rec.marks.act = mark(requests(s));
  let r;
  try { r = s.send(args); } catch (e) { if (e.acted) return 'Done\n' + e.message; throw e; }
  return after(s, 'Done', r);
}
// Part of a form was filled before a field failed: keep what was done so it can be recorded.
function partly(e, done) { const err = new DriverError(e.message, e.exit); err.done = done; return err; }

const listLine = (r, i) => (i + 1) + '. [' + r.method + '] ' + maskUrl(r.url) + ' => ' + (r.error ? '[FAILED] ' + r.error : '[' + (r.status === undefined ? 'pending' : r.status) + ']');

const caps = {
  browser_navigate(s, a) {
    const url = str(a.url, 'url');
    if (!/^(https?:|about:|data:|file:)/i.test(url)) refuse('"url" must be a full address, such as http://localhost:3000/');
    if (s.rec.open) s.rec.marks = { net: mark(s.leaving || requests(s)), console: count(s, 'console', 'messages'), errors: count(s, 'errors', 'errors') };
    s.rec.failSeen = []; s.rec.errSeen = 0;
    const r = s.open(url);
    s.rec.url = maskUrl(s.rec.url);
    return 'Page: ' + s.rec.url + (r.dialog ? '\n' + r.dialog : '\nTitle: ' + ((r.data && r.data.title) || ''));
  },
  browser_navigate_back(s) {
    try { s.send(['back']); } catch (e) { if (e.acted) return 'Done\n' + e.message; throw e; }
    s.rec.url = maskUrl((s.send(['get', 'url']).data || {}).url || s.rec.url);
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
    if (reading(() => fieldIsSecret(s, sel))) v.secret = true;
    keepOut(s, a, v);
    s.rec.marks.act = mark(requests(s));
    try { putText(s, a.slowly ? 'type' : 'fill', sel, v); } catch (e) {
      if (!e.acted) throw e;
      if (a.submit) throw partly(new DriverError('the text was typed, but Enter was not pressed. ' + e.message), Object.assign({}, a, { submit: false }));
      return 'Done\n' + e.message;
    }
    let r;
    if (a.submit) { try { r = s.send(['press', 'Enter']); } catch (e) { if (e.acted) return 'Done\n' + e.message; throw partly(e, Object.assign({}, a, { submit: false })); } }
    return after(s, 'Done', r);
  },
  browser_fill_form(s, a) {
    if (!Array.isArray(a.fields) || !a.fields.length) refuse('"fields" must be a list');
    const plan = a.fields.map((f) => ({ f, sel: target(f), v: value(f, 'value'), type: f.type || 'textbox' }));
    s.rec.marks.act = mark(requests(s));
    const filled = [];
    for (const p of plan) { try {
      if (p.type === 'checkbox' || p.type === 'radio') s.send([/^(true|1|on|yes|checked)$/i.test(p.v.text) ? 'check' : 'uncheck', p.sel]);
      else if (p.type === 'combobox') { keepOut(s, p.f, p.v); putText(s, 'select', p.sel, p.v); }
      else {
        if (reading(() => fieldIsSecret(s, p.sel))) p.v.secret = true;
        keepOut(s, p.f, p.v);
        putText(s, 'fill', p.sel, p.v);
      }
      filled.push(p.f);
    } catch (e) {
      if (e.acted) {
        filled.push(p.f);
        if (filled.length === plan.length) return 'Filled ' + plan.length + ' field(s)\n' + e.message;
        throw partly(new DriverError('the ' + filled.length + ' field(s) up to ' + (p.f.name || p.sel) + ' are filled and recorded, the others are not. ' + e.message), Object.assign({}, a, { fields: filled }));
      }
      if (!filled.length) throw e;
      e.message = 'field ' + (filled.length + 1) + ' (' + (p.f.name || p.sel) + ') failed: ' + e.message + '. The ' + filled.length + ' field(s) before it are filled and recorded.';
      throw partly(e, Object.assign({}, a, { fields: filled }));
    } }
    return after(s, 'Filled ' + plan.length + ' field(s)');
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
    const first = a.accept ? 'Accepted' : 'Dismissed';
    let note = null;
    try { note = s.answer(a.accept, a.accept && a.promptText !== undefined ? String(a.promptText) : undefined); } catch (e) {
      if (e.dialogOpened) return first + '\n' + e.message;
      throw e;
    }
    if (note !== null) return after(s, first + (note ? '\nThe act that opened it reported: ' + note : ''));
    try {
      if (a.accept) s.send(a.promptText === undefined ? ['dialog', 'accept'] : ['dialog', 'accept', '--', String(a.promptText)]);
      else s.send(['dialog', 'dismiss']);
    } catch (e) {
      // It can close by itself, for example when the page moves on.
      if (!(s.send(['dialog', 'status']).data || {}).hasDialog) s.rec.dialog = false;
      throw e;
    }
    s.rec.dialog = false;
    return after(s, first);
  },
  browser_evaluate(s, a) {
    if (a.filename !== undefined) refuse('"filename" could not be read');
    const src = str(a.function !== undefined ? a.function : (a.code !== undefined ? a.code : a.expression), 'function');
    const t = a.target !== undefined ? a.target : (a.ref !== undefined ? a.ref : a.selector);
    if (t !== undefined && /^@?e\d+$/.test(t)) refuse('evaluate takes a CSS selector as its target, not a ref');
    let r;
    try { r = s.send(['eval', '--stdin'], { input: script(src, t === undefined ? '' : target({ target: t })), payload: src }); } catch (e) {
      if (e.acted) return 'undefined\nThe script has not finished, so its result is not known. ' + e.message; throw e;
    }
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
    s.rec.errSeen = Math.max(s.rec.errSeen || 0, errs.length);
    const all = errs.concat(msgs);
    return all.length ? all.join('\n') : 'No console messages' + (a.all ? '' : ' since the last browser_navigate');
  },
  browser_network_requests(s, a, list) {
    const all = list || requests(s), from = a.all ? 0 : startOf(all, s.rec.marks.net);
    let re = null;
    if (a.filter) { try { re = new RegExp(a.filter); } catch (e) { refuse('"filter" is not a valid pattern'); } }
    const lines = [];
    const seen = new Set(s.rec.failSeen || []);
    s.rec.listed = {};
    all.forEach((r, i) => {
      if (i < from || (re && !re.test(r.url))) return;
      const good = !r.error && r.status !== undefined && r.status < 400;
      if (!a.static && good && STATIC.has(String(r.resourceType || '').toLowerCase())) return;
      lines.push(listLine(r, i));
      s.rec.listed[i + 1] = r.requestId;
      if (r.error || r.status >= 400) seen.add(failKey(r));
    });
    s.rec.failSeen = [...seen].slice(-2000);
    return lines.length ? lines.join('\n') : 'No requests' + (a.all ? '' : ' since the last browser_navigate');
  },
  browser_network_request(s, a) {
    const list = requests(s), known = (s.rec.listed || {})[Number(a.index)]; // numbers move once the list is full
    const r = known === undefined ? list[Number(a.index) - 1] : list.filter((x) => x.requestId === known).pop();
    if (!r) refuse('"index" must be a number from the browser_network_requests list');
    const d = s.send(['network', 'request', r.requestId]).data || {};
    const heads = (h) => Object.keys(h || {}).map((k) => '  ' + k + ': ' + (SECRET_HEADER.test(k) ? '<redacted>' : maskUrl(h[k]))).join('\n');
    return [listLine(Object.assign({}, r, { status: d.status === undefined ? r.status : d.status }), Number(a.index) - 1),
      'Request headers', heads(d.headers), 'Request body', maskBody(d.postData),
      'Response headers', heads(d.responseHeaders), 'Response body', maskBody(d.responseBody)].join('\n');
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
    const pick = () => reading(() => { const t = tabs()[Number(a.index)]; if (!t) refuse('"index" must be a tab from the list'); return t.tabId; });
    try {
    if (a.action === 'new') { s.send(a.url ? ['tab', 'new', '--', String(a.url)] : ['tab', 'new']); s.watch(); }
    else if (a.action === 'close') s.send(a.index === undefined ? ['tab', 'close'] : ['tab', 'close', pick()]);
    else if (a.action === 'select') s.send(['tab', pick()]);
    else if (a.action !== 'list') refuse('"action" is list, new, close or select');
    } catch (e) { if (e.acted) return 'Done\n' + e.message; throw e; }
    const now = tabs(), cur = now.find((t) => t.active);
    if (cur && cur.url) s.rec.url = maskUrl(cur.url);
    return now.map((t, i) => i + ': ' + (t.active ? '(current) ' : '') + '[' + (t.title || '') + '](' + maskUrl(t.url) + ')').join('\n');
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

// Uncaught errors on this page that no recorded console read has shown yet.
function unseenErrors(s) { return since(s, {}, 'errors', 'errors', 'errors').length > (s.rec.errSeen || 0); }

module.exports = { caps, FALLBACK, after, target, requests, unseenFailures, unseenErrors };
