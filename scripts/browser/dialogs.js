'use strict';
/*
 * dialogs.js — page dialogs (alert, confirm, prompt, "leave this page?") without the 30 second wait.
 *
 * With the step log on, agent-browser asks the page for its address around every command. A page that
 * shows a dialog does not answer, so each command waits until its 30 seconds are over: opening, checking
 * and answering one dialog took two minutes. Chrome lets a second connection see and answer the dialog,
 * and then the waiting command goes on at once. Two facts of Chrome shape this file (measured): only a
 * connection that was already listening when the dialog opened can answer it, and when that connection
 * ends, Chrome dismisses the dialog. So a keeper process stays connected for as long as the browser runs.
 *
 *   Keeper    what session.js uses: start it, see the open dialog, answer it
 *   run()     runs one agent-browser command and stops waiting when a dialog opens; the command itself
 *             goes on, and its reply is read once the dialog is answered
 *   main      the keeper process:  node dialogs.js <dir>   (the dir is private to this user and is
 *             removed when the browser ends)
 *
 * The keeper only looks at dialogs. In a person's own browser (drivers[].cdpEndpoint) it watches the tab
 * of the session and the pages that tab opens, never the person's other tabs.
 */
const fs = require('fs'), os = require('os'), path = require('path');
const { spawn } = require('child_process');
const { Worker, isMainThread, parentPort, workerData } = require('worker_threads');

const pause = (ms) => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
const read = (f) => { try { return JSON.parse(fs.readFileSync(f, 'utf8')); } catch (e) { return null; } };
const write = (f, v) => { const tmp = f + '.' + process.pid; fs.writeFileSync(tmp, JSON.stringify(v), { mode: 0o600 }); fs.renameSync(tmp, f); };
const remove = (dir) => fs.rmSync(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 20 });
const running = (pid) => { try { process.kill(pid, 0); return true; } catch (e) { return e.code === 'EPERM'; } };

class Keeper {
  constructor(rec) { this.rec = rec; }                 // {dir, pid}, kept in the session record
  static possible() { return typeof WebSocket !== 'undefined'; } // Node 22, which agent-browser needs too
  // Connects to the browser. Returns null when that fails: commands then wait as they did before.
  static start(ws, target) {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'qa-dialogs-'));
    write(path.join(dir, 'config.json'), { ws, target });
    const env = {}; for (const k of ['PATH', 'HOME', 'TMPDIR', 'SystemRoot']) if (process.env[k] !== undefined) env[k] = process.env[k];
    const p = spawn(process.execPath, [__filename, dir], { detached: true, stdio: 'ignore', env, cwd: os.tmpdir() });
    p.on('error', () => {}); p.unref();
    for (const until = Date.now() + 10000; p.pid && Date.now() < until; pause(5)) {
      const s = read(path.join(dir, 'state.json'));
      if (s && s.ready) return { dir, pid: p.pid };
      if (s && s.error) break;
    }
    if (p.pid) { try { process.kill(p.pid); } catch (e) { /* ended */ } }
    fs.rmSync(dir, { recursive: true, force: true });
    return null;
  }
  state() { return read(path.join(this.rec.dir, 'state.json')); }
  // After a restart the pid can belong to any other program, so the keeper also shows that it is at work: it
  // renews the time of its file twice a second. After a pause of the machine it gets a moment to do so.
  alive() {
    const age = () => { try { return Date.now() - fs.statSync(path.join(this.rec.dir, 'state.json')).mtimeMs; } catch (e) { return Infinity; } };
    const s = this.state(); if (!s || s.pid !== this.rec.pid) return false;
    for (const until = Date.now() + 3000; running(this.rec.pid); pause(50)) { if (age() < 15000) return true; if (Date.now() > until) return false; }
    return false;
  }
  // The dialog to answer now: the last one that opened.
  open() { const s = this.state(); return s && s.dialogs.length ? s.dialogs[s.dialogs.length - 1] : null; }
  tell(cmd) {
    const n = ((this.state() || {}).done || 0) + 1;
    write(path.join(this.rec.dir, 'cmd.json'), Object.assign({ n }, cmd));
    for (const until = Date.now() + 10000; Date.now() < until; pause(5)) {
      const s = this.state(); if (!s) return 'the browser ended';
      if (s.done >= n) return s.failed || '';
    }
    return 'the dialog was not answered in time';
  }
  answer(dialog, accept, text) { return this.tell({ do: 'answer', id: dialog.id, accept, text }); }
  watch(target) { return this.tell({ do: 'watch', target }); }
  // It ends by itself as soon as its folder is gone. Nothing is ever killed by a remembered number.
  stop() {
    const ours = this.alive();
    remove(this.rec.dir);
    for (const until = Date.now() + 3000; ours && running(this.rec.pid) && Date.now() < until; pause(5));
  }
}

// ── one command that can be left waiting ────────────────────────────────────
let worker = null, count = 0;
// Returns {status, stdout, stderr}, {timedOut}, {error} or, when a dialog opened, {waiting}.
function run(keeper, bin, argv, opts) {
  if (!worker) { worker = new Worker(__filename, { workerData: 'runner' }); worker.unref(); }
  const dir = keeper.rec.dir, base = path.join(dir, 'c' + process.pid + '-' + ++count), sab = new SharedArrayBuffer(12), flag = new Int32Array(sab);
  const before = keeper.state() || { dialogs: [] }, known = new Set(before.dialogs.map((d) => d.id));
  worker.postMessage({ bin, argv, env: opts.env, input: opts.input, base, sab });
  for (const until = Date.now() + opts.timeout; ;) {
    Atomics.wait(flag, 0, 0, 10);
    if (Atomics.load(flag, 0) === 1) return finished(base, Atomics.load(flag, 1));
    if (Atomics.load(flag, 0) === 2) { const message = fs.readFileSync(base + '.err', 'utf8'); clear(base); return { error: { message } }; }
    const s = keeper.state(), pid = Atomics.load(flag, 2);
    if (pid && s && s.dialogs.some((d) => !known.has(d.id))) return { waiting: { base, pid, input: before.input } };
    if (Date.now() > until) { if (pid) { try { process.kill(pid); } catch (e) { /* ended */ } } clear(base); return { timedOut: true }; }
  }
}
function clear(base) { for (const x of ['.out', '.err']) fs.rmSync(base + x, { force: true }); }
function finished(base, status) {
  if (!fs.existsSync(base + '.out')) return { status, stdout: '', stderr: 'the browser ended while this command ran' };
  const get = (x) => { try { return fs.readFileSync(base + x, 'utf8'); } catch (e) { return ''; } };
  const r = { status, stdout: get('.out'), stderr: get('.err') }; clear(base); return r;
}
// The reply of a command that was left waiting, or null while it still waits.
function reply(waiting) {
  // A complete reply counts too: in a container an ended process can stay listed for ever.
  let done = !running(waiting.pid);
  if (!done) { try { JSON.parse(fs.readFileSync(waiting.base + '.out', 'utf8').trim().split('\n').pop()); done = true; } catch (e) { /* not yet */ } }
  return done ? finished(waiting.base, 0) : null;
}
function end() { if (worker) { worker.terminate(); worker = null; } }

function runner() {
  parentPort.on('message', ({ bin, argv, env, input, base, sab }) => {
    const flag = new Int32Array(sab), done = (kind, code) => { Atomics.store(flag, 1, code); Atomics.store(flag, 0, kind); Atomics.notify(flag, 0); };
    const out = fs.openSync(base + '.out', 'w', 0o600), err = fs.openSync(base + '.err', 'w', 0o600);
    const p = spawn(bin, argv, { env, detached: true, stdio: ['pipe', out, err] }); // it outlives this process when a dialog opens
    fs.closeSync(out); fs.closeSync(err);
    p.on('error', (e) => { fs.writeFileSync(base + '.err', e.message); done(2, 0); });
    p.on('exit', (code) => done(1, code === null ? 1 : code));
    p.stdin.on('error', () => {}); p.stdin.end(input);
    if (p.pid) Atomics.store(flag, 2, p.pid);
  });
}

// ── the keeper process ──────────────────────────────────────────────────────
// When a dialog is open, agent-browser says "clicked" both for the click that opened it and for one that a
// timer's dialog swallowed (measured). So the keeper counts the input that did reach the page, from a script
// world of its own that the page cannot see. The count arrives before the page's own handler runs.
const WORLD = 'qa-input', INPUTS = ['click', 'dblclick', 'auxclick', 'contextmenu', 'mouseup', 'drop', 'keydown'];
const INPUT = 'for (const t of ' + JSON.stringify(INPUTS) + ') addEventListener(t, (e) => { if (e.isTrusted) __qaInput(t); }, { capture: true, passive: true });';
function keep(dir) {
  const { ws: url, target } = read(path.join(dir, 'config.json')), state = { pid: process.pid, ready: false, done: 0, failed: '', dialogs: [], input: {} };
  const save = () => { try { write(path.join(dir, 'state.json'), state); } catch (e) { process.exit(0); } }; // the dir is gone: nobody needs it
  const quit = (why) => { if (!state.ready) { state.error = why; save(); } else fs.rmSync(dir, { recursive: true, force: true }); process.exit(0); };
  const ws = new WebSocket(url), calls = new Map(), owned = new Set(), pages = new Map(); let id = 0, dialogs = 0;
  const call = (method, params, sessionId) => new Promise((ok, no) => { calls.set(++id, { ok, no }); ws.send(JSON.stringify({ id, method, params: params || {}, sessionId })); });
  const own = async (t) => { if (owned.has(t)) return; owned.add(t); await call('Target.attachToTarget', { targetId: t, flatten: true }).catch(() => owned.delete(t)); };
  const drop = (session) => { const left = state.dialogs.filter((d) => d.session !== session); if (left.length !== state.dialogs.length) { state.dialogs = left; save(); } };
  const on = {
    'Target.attachedToTarget': (p) => {
      pages.set(p.sessionId, p.targetInfo.targetId);
      for (const [m, a] of [['Page.enable'], ['Runtime.enable'], ['Runtime.addBinding', { name: '__qaInput', executionContextName: WORLD }], ['Page.addScriptToEvaluateOnNewDocument', { source: INPUT, worldName: WORLD, runImmediately: true }]]) call(m, a, p.sessionId).catch(() => {});
    },
    'Runtime.bindingCalled': (p) => { if (p.name === '__qaInput' && INPUTS.includes(p.payload)) { state.input[p.payload] = (state.input[p.payload] || 0) + 1; save(); } },
    'Target.detachedFromTarget': (p) => { owned.delete(pages.get(p.sessionId)); pages.delete(p.sessionId); drop(p.sessionId); },
    'Target.targetCreated': (p) => { if (p.targetInfo.type === 'page' && owned.has(p.targetInfo.openerId)) own(p.targetInfo.targetId); },
    'Page.javascriptDialogOpening': (p, session) => { state.dialogs.push({ id: ++dialogs, session, type: p.type, message: String(p.message || '').slice(0, 2000) }); save(); },
    'Page.javascriptDialogClosed': (p, session) => drop(session)
  };
  let at = 0;
  const look = async () => {
    const c = read(path.join(dir, 'cmd.json')); if (!c || !(c.n > at)) return;
    at = c.n; fs.rmSync(path.join(dir, 'cmd.json'), { force: true }); state.failed = '';
    try {
      if (c.do === 'watch') await own(c.target);
      const d = c.do === 'answer' && state.dialogs.find((x) => x.id === c.id);
      if (c.do === 'answer' && !d) throw new Error('No dialog is open');
      if (d) { await call('Page.handleJavaScriptDialog', c.text === undefined ? { accept: c.accept } : { accept: c.accept, promptText: c.text }, d.session); state.dialogs = state.dialogs.filter((x) => x !== d); }
    } catch (e) { state.failed = e.message; if (c.do === 'answer') state.dialogs = state.dialogs.filter((x) => x.id !== c.id); }
    state.done = c.n; save();
  };
  ws.onmessage = (m) => {
    const d = JSON.parse(m.data);
    if (d.id) { const c = calls.get(d.id); calls.delete(d.id); if (d.error) c.no(new Error(d.error.message)); else c.ok(d.result); } else if (on[d.method]) on[d.method](d.params, d.sessionId);
  };
  ws.onerror = () => quit('could not connect'); ws.onclose = () => quit('closed');
  ws.onopen = async () => {
    try {
      if (target) { await call('Target.setDiscoverTargets', { discover: true }); await own(target); } else await call('Target.setAutoAttach', { autoAttach: true, waitForDebuggerOnStart: false, flatten: true, filter: [{ type: 'page' }] });
      await call('Browser.getVersion');                // what was sent before this has been handled
      state.ready = true; save();
      const tick = () => (fs.existsSync(dir) ? look() : process.exit(0)), beat = () => { const now = new Date(); try { fs.utimesSync(path.join(dir, 'state.json'), now, now); } catch (e) { /* tick ends it */ } tick(); };
      fs.watch(dir, tick).on('error', tick); setInterval(beat, 500);
    } catch (e) { quit(e.message); }
  };
}

module.exports = { Keeper, run, reply, end };
if (!isMainThread && workerData === 'runner') runner();
else if (require.main === module) keep(process.argv[2]);
